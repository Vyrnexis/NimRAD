## Named build and run profiles: stable IDs, isolated outputs and nimcaches,
## structured arguments (no shell), favourite pinning, and fingerprinting to
## detect edits between runs.
##
## Every project has two built-in profiles (`"debug"` and `"release"`) plus any
## number of user-defined custom profiles. Each profile builds to its own
## isolated output folder and nimcache directory so switching profiles never
## clobbers another profile's executable or compiler cache.

import std/[json, parseopt, strutils]
import ./[fileio]

const
  DefaultProfileId* = "debug"
  ReleaseProfileId* = "release"
  BuiltinProfileIds* = [DefaultProfileId, ReleaseProfileId]
  ProfileKeys* = ["id", "name", "buildMode", "outputDir", "nimcacheDir",
                  "compilerArgs", "runArgs", "workingDir", "favourite"]

type
  BuildMode* = enum
    bmDebug = "debug"
    bmRelease = "release"
    bmCustom = "custom"

  BuildProfile* = object
    id*: string                ## stable ID: "debug", "release", or sanitized slug
    name*: string              ## display name
    builtin*: bool             ## true for built-in Debug / Release (cannot be deleted)
    buildMode*: BuildMode      ## bmDebug, bmRelease (-d:release), bmCustom
    outputDir*: string         ## "" = auto-isolated `<project.outputDir>/<id>`, else path relative to project (or abs)
    nimcacheDir*: string       ## "" = auto-isolated `<profileOutputPath>/nimcache`, else path relative to project (or abs)
    compilerArgs*: seq[string] ## structured compiler flags (passed directly, never via shell)
    runArgs*: seq[string]      ## structured program arguments (passed directly, never via shell)
    workingDir*: string        ## "" = project dir, else path relative to project (or abs)
    favourite*: bool           ## pinned for quick switching
    extra*: JsonNode           ## unknown JSON keys preserved on save

func isBuiltinProfileId*(id: string): bool =
  id == DefaultProfileId or id == ReleaseProfileId

func defaultDebugProfile*(): BuildProfile =
  BuildProfile(
    id: DefaultProfileId,
    name: "Debug",
    builtin: true,
    buildMode: bmDebug
  )

func defaultReleaseProfile*(): BuildProfile =
  BuildProfile(
    id: ReleaseProfileId,
    name: "Release",
    builtin: true,
    buildMode: bmRelease
  )

func defaultBuildProfiles*(): seq[BuildProfile] =
  @[defaultDebugProfile(), defaultReleaseProfile()]

func parseBuildMode*(s: string): BuildMode =
  case s.strip.toLowerAscii
  of "release": bmRelease
  of "custom": bmCustom
  else: bmDebug

func buildModeLabel*(m: BuildMode): string =
  case m
  of bmDebug: "Debug"
  of bmRelease: "Release"
  of bmCustom: "Custom"

func slugifyProfileId*(name: string): string =
  ## Deterministic, filesystem-safe, lowercase ASCII slug for a profile ID.
  result = ""
  var prevDash = false
  for c in name.strip.toLowerAscii:
    if c in {'a' .. 'z', '0' .. '9'}:
      result.add c
      prevDash = false
    elif c in {'-', '_', ' ', '.', '/', '\\'} and result.len > 0 and not prevDash:
      result.add '-'
      prevDash = true
  while result.len > 0 and result[^1] == '-':
    result.setLen(result.len - 1)
  if result.len == 0:
    result = "profile"

func isValidProfileId*(id: string): bool =
  ## Non-empty slug containing only safe ASCII characters (no path separators or `..`).
  if id.len == 0 or id == "." or id == "..": return false
  for c in id:
    if c notin {'a' .. 'z', 'A' .. 'Z', '0' .. '9', '-', '_'}:
      return false
  true

proc hasProfileId(existing: openArray[BuildProfile], retired: openArray[string],
                  candidate: string): bool =
  if isBuiltinProfileId(candidate) or candidate in retired: return true
  for p in existing:
    if p.id == candidate: return true
  false

proc nextProfileId*(existing: openArray[BuildProfile], name: string,
                    retired: openArray[string] = []): string =
  ## Generates a stable ID from `name` that collides with neither a built-in ID,
  ## a profile in `existing`, nor an ID in `retired` (profiles that were deleted:
  ## their IDs are never handed out again, so a remembered last-run ID can never
  ## resolve to an unrelated profile).
  var base = slugifyProfileId(name)
  if isBuiltinProfileId(base):
    base = "custom-" & base
  if not existing.hasProfileId(retired, base): return base
  var n = 2
  while existing.hasProfileId(retired, base & "-" & $n): inc n
  base & "-" & $n

proc removedProfileIds*(before, after: openArray[BuildProfile]): seq[string] =
  ## IDs of custom profiles in `before` that `after` no longer has.
  result = @[]
  for p in before:
    if isBuiltinProfileId(p.id): continue
    var kept = false
    for q in after:
      if q.id == p.id:
        kept = true
        break
    if not kept: result.add p.id

proc hasProfileName(existing: openArray[BuildProfile], candidate: string): bool =
  for p in existing:
    if cmpIgnoreCase(p.name, candidate) == 0: return true
  false

proc nextProfileName*(existing: openArray[BuildProfile], baseName: string): string =
  ## Generates a unique display name starting from `baseName`.
  let clean = if baseName.strip.len > 0: baseName.strip else: "Custom"
  if not existing.hasProfileName(clean): return clean
  var n = 2
  while existing.hasProfileName(clean & " " & $n): inc n
  clean & " " & $n

type NimOption* = tuple[key, val: string]
  ## One option as the compiler reads it: `key` normalized (case and underscores
  ## do not matter), `val` as written after the separator.

proc parseNimOptions*(flag: string): seq[NimOption] =
  ## The options one command-line argument holds, read the way `nim` reads
  ## them (`std/parseopt`, as in the compiler): `-`/`--` prefixes, `:` or `=`
  ## with whitespace around it, and short options in a cluster (`-fd:release`
  ## is `-f` and `-d:release`). Nothing for an argument that is not an option.
  let f = flag.strip
  if not f.startsWith("-"): return @[]
  result = @[]
  var p = initOptParser(@[f])
  while true:
    p.next()
    case p.kind
    of cmdEnd: break
    of cmdShortOption, cmdLongOption:
      result.add (p.key.normalize, p.val.strip)
    of cmdArgument: discard

const SplitProbe = "\0value"

proc joinsNextArg(token: string): bool =
  ## Whether the compiler reads the argument after `token` as the value of the
  ## option `token` ends with: a long option whose separator closes it
  ## (`--define:`, `--nimcache=`, `--out :`). Short options never take it
  ## (`-d:` followed by `release` is an error). Asked of the parser itself.
  let t = token.strip
  if not t.startsWith("--"): return false
  var p = initOptParser(@[t, SplitProbe])
  while true:
    p.next()
    case p.kind
    of cmdEnd: break
    of cmdShortOption, cmdLongOption:
      if p.val == SplitProbe: return true
    of cmdArgument: discard
  false

proc optionGroups*(flags: openArray[string]): seq[seq[string]] =
  ## `flags` as the compiler groups them: an option that ends in its separator
  ## and the argument it takes (`["--define:", "release"]`, which is
  ## `--define:release`) are one group, every other argument is a group of its own.
  result = @[]
  var i = 0
  while i < flags.len:
    if i + 1 < flags.len and flags[i].joinsNextArg:
      result.add @[flags[i], flags[i + 1]]
      i += 2
    else:
      result.add @[flags[i]]
      inc i

func joined*(group: openArray[string]): string =
  ## The option a group of `optionGroups` is, as one argument.
  group.join("")

proc joinedOptions*(flags: openArray[string]): seq[string] =
  ## `flags` with every split option written as one argument.
  result = @[]
  for g in flags.optionGroups: result.add g.joined

proc danglingOption*(flags: openArray[string]): string =
  ## The last argument when it is an option that ends in its separator (so it
  ## would take whatever argument follows the list, e.g. the project file), else "".
  if flags.len > 0 and flags[^1].joinsNextArg: flags[^1] else: ""

proc danglingOptionError*(flags: openArray[string], where = "the compiler flags"): string =
  ## Message for a last argument that is an option waiting for its value
  ## (`--define:`): it would take the argument after the list.
  let d = flags.danglingOption
  if d.len == 0: return ""
  "The last of " & where & " ('" & d.strip & "') has no value: the compiler would take the " &
    "argument that follows as its value. Write the option and its value as one " &
    "argument or remove it."

proc strayWord*(flags: openArray[string]): string =
  ## The first argument that is neither an option nor the value of one, else "".
  for g in flags.optionGroups:
    if g.len == 1 and not g[0].strip.startsWith("-"): return g[0]
  ""

func strayWordError*(word, where: string): string =
  ## Message for a `strayWord`; `where` as in "The compiler flags contain".
  where & " '" & word & "', which is not an option: the compiler would take it as " &
    "the project file. Remove it."

func defineName(val: string): string =
  ## The symbol a `-d:` value defines (`release:true` and `release=0` define
  ## `release`), normalized: Nim ignores case and underscores in it.
  val.split({':', '='}, maxsplit = 1)[0].strip.normalize

proc isOutputFlag*(flag: string): bool =
  ## Options that redirect the output, bypass linking or launch outside the IDE.
  for (key, val) in parseNimOptions(flag):
    if key.startsWith("dump"): return true
    case key
    of "version", "v", "help", "h", "advanced", "fullhelp", "eval": return true
    of "warnings", "w", "hints":
      if val.normalize == "list": return true
    of "o", "out", "outdir", "usenimcache": return true
    of "r", "run", "c", "compileonly", "nolinking", "genscript":
      if val.len == 0 or val.normalize notin ["off", "false", "0"]: return true
    else: discard
  false

proc isNimcacheFlag*(flag: string): bool =
  ## Compiler options that override `--nimcache`, which would bypass a profile's
  ## isolated cache folder.
  for (key, _) in parseNimOptions(flag):
    if key == "nimcache": return true
  false

proc conflictingNimcacheFlag*(flags: openArray[string]): string =
  ## First `--nimcache` flag in `flags`, or "" when none is present.
  for f in flags.joinedOptions:
    if isNimcacheFlag(f): return f
  ""

type ModeFlagKind* = enum
  mfNone       ## not a build-mode flag
  mfRelease    ## selects a release build (`-d:release`, `-d:danger`)
  mfDebug      ## selects a debug build (`-d:debug`)
  mfOptimize   ## sets the optimisation only (`--opt:speed|size|none`): `release` stays undefined

proc modeFlagKind*(flag: string): ModeFlagKind =
  ## Whether `flag` selects the build mode or the optimisation (so it belongs to
  ## a profile, not the project). A release define wins over a debug one in the
  ## same argument; `--opt:` never selects a mode (Nim leaves `defined(release)`
  ## false for it).
  result = mfNone
  for (key, val) in parseNimOptions(flag):
    if key in ["d", "define"]:
      case defineName(val)
      of "release", "danger": return mfRelease
      of "debug": result = mfDebug
      else: discard
    elif key == "opt" and result == mfNone and val.normalize in ["speed", "size", "none"]:
      result = mfOptimize

proc selectsReleaseBuild*(flag: string): bool =
  ## `-d:release` / `-d:danger` (any spelling): the program is built in release mode.
  modeFlagKind(flag) == mfRelease

proc isReleaseDefine*(flag: string): bool =
  ## `-d:release` itself (not `danger`): what a Release profile adds on its own.
  for (key, val) in parseNimOptions(flag):
    if key in ["d", "define"] and defineName(val) == "release": return true
  false

proc definesRelease(flags: openArray[string]): bool =
  for f in flags.joinedOptions:
    if f.selectsReleaseBuild: return true
  false

proc modeFlagError*(flags: openArray[string]): string =
  ## Non-empty message for the first project-level flag that selects the build
  ## mode or the optimisation: it would apply to every profile, so Debug could
  ## silently build in release (or be optimised away).
  for f in flags.joinedOptions:
    case modeFlagKind(f)
    of mfNone: discard
    of mfOptimize:
      return "Move '" & f.strip & "' from the project flags to a build profile " &
             "(Project > Build Profiles): a project-wide optimisation flag would apply to " &
             "every profile, including Debug."
    of mfRelease, mfDebug:
      return "Move '" & f.strip & "' from the project flags to a build profile " &
             "(Project > Build Profiles): a project-wide build-mode flag would apply to " &
             "every profile, including Debug."
  ""

proc splitModeFlags*(flags: openArray[string]): tuple[kept, release, debug, optimize: seq[string]] =
  ## Partitions `flags` into the ones that are not about the build mode, the
  ## release and debug defines and the optimisation-only ones (order kept).
  result = (kept: @[], release: @[], debug: @[], optimize: @[])
  for g in flags.optionGroups:
    let f = g.joined
    case modeFlagKind(f)
    of mfNone: result.kept.add g       # untouched, split options included
    of mfRelease: result.release.add f
    of mfDebug: result.debug.add f
    of mfOptimize: result.optimize.add f

proc profileModeFlags*(mode: BuildMode, existingFlags: openArray[string] = @[]): seq[string] =
  ## Implicit compiler flags implied by `mode` (omitting `-d:release` if already present).
  case mode
  of bmRelease:
    if not definesRelease(existingFlags): @["-d:release"] else: @[]
  of bmDebug, bmCustom:
    @[]

func profileFingerprint*(prof: BuildProfile): string =
  ## Deterministic signature of `prof`'s build and run configuration (excluding
  ## `favourite` and unknown `extra` metadata). Changes whenever any build/run
  ## setting or name is edited.
  let j = %*{
    "id": prof.id,
    "name": prof.name,
    "buildMode": $prof.buildMode,
    "outputDir": toPosixPath(prof.outputDir.strip),
    "nimcacheDir": toPosixPath(prof.nimcacheDir.strip),
    "compilerArgs": prof.compilerArgs,
    "runArgs": prof.runArgs,
    "workingDir": toPosixPath(prof.workingDir.strip)
  }
  $j

func sameProfileConfig*(a, b: BuildProfile): bool =
  a.id == b.id and a.name == b.name and a.builtin == b.builtin and
    a.buildMode == b.buildMode and a.outputDir == b.outputDir and
    a.nimcacheDir == b.nimcacheDir and a.compilerArgs == b.compilerArgs and
    a.runArgs == b.runArgs and a.workingDir == b.workingDir and
    a.favourite == b.favourite and
    (a.extra == nil and b.extra == nil or
     (a.extra != nil and b.extra != nil and $a.extra == $b.extra))

func isDefaultProfileSet*(profiles: openArray[BuildProfile]): bool =
  ## True when `profiles` is empty or holds only the unmodified built-in Debug
  ## and Release profiles, so untouched `.nimproj` files stay minimal.
  if profiles.len == 0: return true
  if profiles.len != 2: return false
  sameProfileConfig(profiles[0], defaultDebugProfile()) and
    sameProfileConfig(profiles[1], defaultReleaseProfile())

proc orderedProfiles*(profiles: openArray[BuildProfile]): seq[BuildProfile] =
  ## Favourites first (preserving relative order), then the remaining profiles.
  result = newSeqOfCap[BuildProfile](profiles.len)
  for p in profiles:
    if p.favourite: result.add p
  for p in profiles:
    if not p.favourite: result.add p

proc duplicateProfile*(existing: openArray[BuildProfile], source: BuildProfile,
                       retired: openArray[string] = []): BuildProfile =
  ## Creates a custom copy of `source` with a new unique name and stable ID.
  ## Explicit `outputDir` / `nimcacheDir` are cleared so the duplicate auto-isolates
  ## to its own output and cache directories rather than colliding with `source`.
  let name = nextProfileName(existing, source.name & " Copy")
  let id = nextProfileId(existing, name, retired)
  BuildProfile(
    id: id,
    name: name,
    builtin: false,
    buildMode: source.buildMode,
    outputDir: "",
    nimcacheDir: "",
    compilerArgs: source.compilerArgs,
    runArgs: source.runArgs,
    workingDir: source.workingDir,
    favourite: false
  )

proc sanitizeProfilePaths*(prof: BuildProfile): BuildProfile =
  result = prof
  result.name = prof.name.strip
  result.outputDir = toPosixPath(prof.outputDir.strip)
  result.nimcacheDir = toPosixPath(prof.nimcacheDir.strip)
  result.workingDir = toPosixPath(prof.workingDir.strip)
  result.builtin = isBuiltinProfileId(result.id)

proc normalizeBuildProfiles*(raw: seq[BuildProfile]): seq[BuildProfile] =
  ## Ensures built-in `"debug"` and `"release"` always exist with `builtin = true`,
  ## deduplicates IDs, and normalizes path separators.
  var dbg = defaultDebugProfile()
  var rel = defaultReleaseProfile()
  var hasDbg, hasRel = false
  var customs: seq[BuildProfile] = @[]
  var seen: seq[string] = @[]
  for item in raw:
    var p = sanitizeProfilePaths(item)
    if not isValidProfileId(p.id): continue
    if p.id in seen: continue
    seen.add p.id
    if p.name.len == 0:
      p.name = if p.id == DefaultProfileId: "Debug"
               elif p.id == ReleaseProfileId: "Release"
               else: p.id
    if p.id == DefaultProfileId:
      p.builtin = true
      dbg = p
      hasDbg = true
    elif p.id == ReleaseProfileId:
      p.builtin = true
      rel = p
      hasRel = true
    else:
      p.builtin = false
      customs.add p
  discard hasDbg
  discard hasRel
  result = @[dbg, rel] & customs

proc profileToJson*(prof: BuildProfile): JsonNode =
  let p = sanitizeProfilePaths(prof)
  result = %*{
    "id": p.id,
    "name": p.name,
    "buildMode": $p.buildMode
  }
  if p.outputDir.len > 0: result["outputDir"] = %p.outputDir
  if p.nimcacheDir.len > 0: result["nimcacheDir"] = %p.nimcacheDir
  if p.compilerArgs.len > 0: result["compilerArgs"] = %p.compilerArgs
  if p.runArgs.len > 0: result["runArgs"] = %p.runArgs
  if p.workingDir.len > 0: result["workingDir"] = %p.workingDir
  if p.favourite: result["favourite"] = %true
  if p.extra != nil:
    for k, v in p.extra:
      if not result.hasKey(k): result[k] = v

const IgnoredEntryKey* = "nimradIgnored"
  ## Written into a `buildProfiles` entry that is usable on its own but was set
  ## aside when the project was opened (a repeated or deleted ID), with the
  ## reason as its value. An entry that carries it stays unused whatever the
  ## rest of the file says, so it cannot become a live profile later by itself
  ## (when the profile it repeated is removed by hand, say). Remove the field
  ## to use the entry.

const BuildModeNames = ["debug", "release", "custom"]

proc profileFromJson*(j: JsonNode): tuple[ok: bool, prof: BuildProfile, reason: string] =
  ## Reads one `buildProfiles` entry. Nothing is guessed: a known field of the
  ## wrong type, an unknown build mode, or a list with something other than text
  ## in it makes the whole entry unusable (`reason` says why), so that saving
  ## the project never turns it into a different profile.
  proc bad(reason: string): tuple[ok: bool, prof: BuildProfile, reason: string] =
    (false, BuildProfile(), reason)
  if j == nil or j.kind != JObject: return bad("it is not an object")
  for k in ["id", "name", "buildMode", "outputDir", "nimcacheDir", "workingDir"]:
    if j.hasKey(k) and j[k].kind != JString:
      return bad("the field '" & k & "' is not text")
  for k in ["compilerArgs", "runArgs"]:
    if j.hasKey(k):
      if j[k].kind != JArray: return bad("the field '" & k & "' is not a list")
      for e in j[k]:
        if e.kind != JString: return bad("the field '" & k & "' has an entry that is not text")
  if j.hasKey("favourite") and j["favourite"].kind != JBool:
    return bad("the field 'favourite' is not true or false")
  proc getStrField(k: string, def = ""): string =
    if j.hasKey(k): j[k].getStr else: def
  proc getStrSeq(k: string): seq[string] =
    result = @[]
    if j.hasKey(k):
      for e in j[k]: result.add e.getStr
  var id = getStrField("id").strip
  let name = getStrField("name").strip
  if id.len == 0 and name.len > 0:
    id = slugifyProfileId(name)
  if id.len == 0 and name.len == 0: return bad("no usable ID or name")
  if not isValidProfileId(id): return bad("ID '" & id & "' is not a valid profile ID")
  let modeDefault = if id == ReleaseProfileId: bmRelease
                    elif id == DefaultProfileId: bmDebug
                    else: bmCustom
  var mode = modeDefault
  if j.hasKey("buildMode"):
    let m = j["buildMode"].getStr.strip.toLowerAscii
    if m notin BuildModeNames:
      return bad("the build mode '" & j["buildMode"].getStr & "' is not debug, release or custom")
    mode = parseBuildMode(m)
  var extra: JsonNode = nil
  for k, v in j:
    if k notin ProfileKeys:
      if extra == nil: extra = newJObject()
      extra[k] = v
  let prof = BuildProfile(
    id: id,
    name: if name.len > 0: name else: id,
    builtin: isBuiltinProfileId(id),
    buildMode: mode,
    outputDir: toPosixPath(getStrField("outputDir").strip),
    nimcacheDir: toPosixPath(getStrField("nimcacheDir").strip),
    compilerArgs: getStrSeq("compilerArgs"),
    runArgs: getStrSeq("runArgs"),
    workingDir: toPosixPath(getStrField("workingDir").strip),
    favourite: j.hasKey("favourite") and j["favourite"].getBool,
    extra: extra
  )
  (true, prof, "")
