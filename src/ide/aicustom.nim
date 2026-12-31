## Fixed-schema local preferences and explicit Markdown selections. No command
## here dispatches a tool, changes a grant, or evaluates project metadata.
import std/[atomics, os, strutils]
from std/unicode import validateUtf8
import ./[aihistory, aipaths, apiprotocol, fileio, ideconfig, projlock]

type
  ProfileField* = enum
    pfProvider, pfUrl, pfSource, pfModel, pfEffort, pfMode, pfInput, pfOutput, pfLimit, pfBudget,
    pfSkill, pfTools
  Profile* = array[ProfileField, string]
  Custom* = object
    profile*: Profile
    name*, revision*, routes*, directory*, source*: string
  Route* = object
    ## Work of kind `task` goes to a saved profile. The only source of models for routing.
    task*, name*: string
    profile*: Profile

func validName*(name: string): bool =
  result = name.len in 1..48 and name.allCharsInSet(Letters + Digits + {'-', '_'}) and
    redactContext(name) == name

func require(ok: bool) =
  if not ok: raise newException(ValueError, "Invalid or unavailable AI preference or instruction")

proc validate(p: Profile) =
  require(p[pfTools] in ["off", "read"] and
    (p[pfSkill].len == 0 or validName(p[pfSkill])))
  require(p[pfProvider] in ["0", "1", "2", "3", "4", "5"] and
    p[pfMode] in ["0", "1", "2", "3", "4"] and p[pfSource] in ["0", "1", "2"])
  if p[pfProvider] in ["1", "2", "3"]:
    require(parseEndpoint(p[pfUrl]).ok)
  else: require(p[pfUrl].len == 0)
  for field in [pfModel, pfEffort]:
    let value = p[field]
    require(value.len <= 256 and value.allCharsInSet({'!'..'~'}))
  for field in [pfInput, pfOutput, pfBudget]:
    if field == pfBudget or p[field].len > 0: require(parseAmount(p[field]) >= 0)
  let limit = p[pfLimit]
  require(limit.len in 1..6 and limit.allCharsInSet(Digits) and parseInt(limit) >= 256)
  for value in p: require(redactContext(value) == value)

proc encode(p: Profile): string =
  p.validate()
  result = "(profile"
  for value in p: result.add(" " & nifString(value))
  result.add(")\n")
  require(result.len <= 8192)

proc decode(text: string): Profile =
  result = default(Profile)
  var pos = "(profile ".len
  for field in ProfileField:
    result[field] = readString(text, pos)
    inc pos
  require(encode(result) == text)

proc readNote*(path: string): string =
  ## User-owned regular files only, including after manual edits.
  let info = getFileInfo(path, followSymlink = false)
  if info.kind != pcFile or info.linkCount != 1 or not isRegularFile(path) or
      not isOwn(path) or info.size > 8192:
    raise newException(ValueError, "Unsafe or oversized file")
  var f = open(path)
  defer: f.close()
  result = newString(8193)
  result.setLen(f.readBuffer(addr result[0], result.len))
  if result.len > 8192 or '\0' in result or validateUtf8(result) >= 0: raise newException(ValueError, "Invalid file")

proc update(path, previous, body: string, cancelled: var Atomic[bool]) =
  let dir = path.parentDir()
  privateStore(dir, 2)
  var lock = lockStore(dir)
  defer: lock.release()
  if cancelled.load(): return
  if previous.len == 0:
    if writeNewPrivateFile(path, body): return
  elif readNote(path) == previous:
    writePrivateFile(path, body)
    return
  raise newException(ValueError, "Already exists or changed. Load the latest version first.")

func parseRoutes(text: string): seq[tuple[task, name: string]] =
  result = @[]
  for line in text.splitLines():
    if line.len == 0: continue
    var pos = "(route ".len
    let task = readString(line, pos)
    inc pos
    let name = readString(line, pos)
    require(line == "(route " & nifString(task) & " " & nifString(name) & ")" and
      validName(task) and validName(name))
    result.add((task, name))

func routesFile*(root: string): string =
  result = root / "preferences" / "routes.nif"

proc loadRoutes*(root: string): seq[Route] =
  ## Empty without preferences. A broken or missing profile fails as a whole, so
  ## work never falls through to a model the user did not choose for it.
  result = @[]
  let path = routesFile(root)
  require(linkFree(path, 2) and not symlinkExists(root / "profiles"))
  if not fileExists(path): return
  for (task, name) in parseRoutes(readNote(path)):
    let file = root / "profiles" / (name & ".nif")
    if not fileExists(file):
      raise newException(ValueError, "Route " & task & " needs the missing profile " & name)
    result.add(Route(task: task, name: name, profile: decode(readNote(file))))

proc editRoutes(c: var Custom, root, arg: string, edit: bool, cancelled: var Atomic[bool]): string =
  let path = routesFile(root)
  require(linkFree(path, 2))
  let fields = arg.splitWhitespace()
  if edit: require(fields.len == 2 and validName(fields[0]) and validName(fields[1]))
  var body = ""
  result = "/route task profile · use - to remove\n"
  proc add(task, profile: string, body, display: var string) =
    body.add("(route " & nifString(task) & " " & nifString(profile) & ")\n")
    display.add(task & " → " & profile & "\n")
  let before = if fileExists(path): readNote(path) else: ""
  if edit and c.routes != before: raise newException(ValueError, "Read /routes before editing")
  for (task, profile) in parseRoutes(before):
    if not edit or task != fields[0]: add(task, profile, body, result)
  if edit:
    if fields[1] != "-": add(fields[0], fields[1], body, result)
    require(body.len <= 8192)
    update(path, before, if body.len == 0: "\n" else: body, cancelled)
  c.routes = if not edit: before elif body.len == 0: "\n" else: body

proc customize*(c: var Custom, root, project, cmd, arg: string,
                trust: seq[FolderTrust], cancelled: var Atomic[bool]): string =
  ## Called only on a trusted project's local worker. Project files are data.
  result = ""
  let policy = Settings(folderTrust: trust)
  c.source = ""
  let profiles = root / "profiles"
  require(not symlinkExists(profiles))
  case cmd
  of "/route", "/routes": return c.editRoutes(root, arg, cmd == "/route", cancelled)
  of "/profiles":
    result = "/save-profile name · /profile name · /routes\n" & profiles & "\n"
    for kind, path in walkDir(profiles):
      if kind == pcFile and path.endsWith(".nif"): result.add(path.splitFile().name & "\n")
      if result.len >= 4096: break
    return
  of "/profile", "/save-profile":
    let fields = arg.splitWhitespace()
    require(fields.len in 1..2 and validName(fields[0]) and
      (cmd == "/save-profile" or fields.len == 1))
    let name = fields[0]
    let path = profiles / (name & ".nif")
    if cmd == "/profile":
      c.revision = readNote(path)
      c.profile = decode(c.revision)
      result = "Loaded " & name & ". Connect to check available models. Grants stay off."
      if c.profile[pfTools] == "read": result.add(" Read tools preferred. Enable them in Settings.")
      if c.profile[pfSkill].len > 0: result.add(" Preferred skill · /skill " & c.profile[pfSkill])
      let note = profiles / (name & ".md")
      if fileExists(note):
        c.source = note
        result = redactContext(readNote(note))
    else:
      if fields.len == 2: c.profile[pfSkill] = fields[1]
      let body = encode(c.profile)
      update(path, if c.name == name: c.revision else: "", body, cancelled)
      c.revision = body
      result = "Saved " & path
    c.name = name
    return
  of "/skills-dir":
    require(arg.isAbsolute() and dirExists(arg) and not symlinkExists(arg))
    c.directory = canonicalPath(arg)
    require(not isInside(c.directory, project) and policy.trustOf(c.directory) != tsRestricted)
    return "User skill directory for this project session · " & c.directory
  else: discard

  let user = if c.directory.len > 0: c.directory else: root / "skills"
  let skills = cmd in ["/skills", "/skill"]
  let list = cmd in ["/skills", "/commands"]
  if list:
    result = if skills: "/agents · /skill project/name or user/name · /unskill\n"
             else: "/name arguments · /command user/name arguments\n"
  if skills and list and readContextFile(project, "AGENTS.md").len > 0:
    result.add("AGENTS.md\n")
  if cmd == "/agents":
    c.source = project / "AGENTS.md"
    result = readContextFile(project, "AGENTS.md")
  else:
    let args = arg.splitWhitespace(maxsplit = 1)
    let explicit = cmd in ["/skill", "/command"]
    if explicit: require(args.len > 0)
    let wanted = if list: "" elif explicit: args[0] else: cmd[1..^1]
    let values = if not explicit: arg elif args.len > 1: args[1] else: ""
    var names: seq[string] = @[]
    for scope in ["project", "user"]:
      let local = scope == "project"
      let base = if local: project elif skills: user else: root / "commands"
      let folder = if not local: base elif skills: project / ".agents" / "skills"
                   else: project / ".nimrad" / "commands"
      if symlinkExists(base) or policy.trustOf(folder) == tsRestricted or
          (local and not allowedPath(base, folder)): continue
      if list:
        result.add(scope & " · " & folder & "\n")
        for kind, path in walkDir(folder):
          if cancelled.load() or names.len >= 128: break
          if skills and kind != pcDir: continue
          if not skills and (kind != pcFile or not path.endsWith(".md")): continue
          let name = if skills: path.extractFilename() else: path.splitFile().name
          if not validName(name): continue
          let file = if skills: path / "SKILL.md" else: path
          if policy.trustOf(file.parentDir()) == tsRestricted or
              not allowedPath(base, file) or not fileExists(file): continue
          result.add(scope & "/" & name & (if name in names: " · conflict" else: "") & "\n")
          names.add(name)
      else:
        var name = wanted
        name.removePrefix(scope & "/")
        if not validName(name): continue
        let path = if skills: folder / name / "SKILL.md" else: folder / (name & ".md")
        if policy.trustOf(path.parentDir()) == tsRestricted: continue
        let text = readContextFile(base, path)
        if text.len == 0: continue
        if c.source.len > 0: raise newException(ValueError, "Conflict. Specify project/ or user/")
        c.source = path
        require(text.len <= 8192 and text.count("$ARGUMENTS") <= 8)
        result = text.replace("$ARGUMENTS", values)
        if values.len > 0 and "$ARGUMENTS" notin text: result.add("\n" & values)
  if not list:
    require(result.len in 1..8192 and '\0' notin result and validateUtf8(result) < 0)
    result = redactContext(result)
