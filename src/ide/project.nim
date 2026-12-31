## The project model: a `.nimproj` file plus the units it lists.
##
## ## File format
##
## JSON (chosen over key=value because units are a list of records and flags
## are lists of strings; it is easy to read, diff and extend):
##
## ```json
## {
##   "formatVersion": 1,
##   "name": "hello",
##   "mainFile": "hello.nim",
##   "units": [
##     {"name": "unit1", "nim": "unit1.nim", "nfm": "unit1.nif",
##      "isForm": true, "formType": "Form1"},
##     {"name": "unit2", "nim": "unit2.nim", "nfm": "unit2.nif",
##      "isForm": true, "formType": "Form2", "ancestor": "unit1"}
##   ],
##   "fonts": [{"file": "fonts/Foo-Regular.ttf", "family": "Foo", "style": "regular"}],
##   "outputDir": "build",
##   "nimFlags": ["-d:release"],
##   "defines": ["useFoo", "level=2"],
##   "title": "My App",
##   "version": "1.0.0",
##   "runArgs": [],
##   "nimvclPath": "",
##   "autoImports": true,
##   "importAll": true,
##   "classImports": {"Gauge": "mylib/gauge"}
## }
## ```
##
## * `formatVersion` is the version of this file format (missing: 1); a file with
##   a larger one was made by a newer IDE and is refused. `version` is the version
##   of the application.
## * `nfm` names the unit's form file (`.nif`); the key keeps its name so older
##   projects load unchanged. Such a project may still name `.nfm` files (the
##   retired format): they cannot be loaded, `convertFormsToNif` converts them.
## * `ancestor` (form units only) is the unit whose form this one inherits
##   from (File > New Inherited Form); the form file names the ancestor file too
##   (`(ancestor "unit1.nif")`), the project keeps the unit name for the IDE.
## * `fonts` lists the font files copied into `<project>/fonts/` (`Project >
##   Add Font File...`); `style` is `regular`, `bold`, `italic` or `bolditalic`.
##   The main file registers them at startup, embedded at compile time.
## * Every path is stored relative to the folder of the `.nimproj`
##   (forward slashes); `resolve` gives the absolute path. Absolute paths that
##   are given to the API are converted on the way in.
## * `outputDir` defaults to `build`.
## * `nimvclPath` is the nimvcl `src` folder; empty means "detect"
##   (`detectNimvclPath`: `$NIMVCL_SRC`, then the folder the IDE was compiled
##   against, then `nimble path nimvcl`).
## * `autoImports` (Project > Options > "Add missing nimvcl imports automatically")
##   and `importAll` ("Import all of nimvcl") are written only when on.
## * `classImports` (optional) maps a component class that is not nimvcl's to the
##   module a unit imports for it (`import mylib/gauge`), for classes from
##   outside the project. A class a unit of the project declares or registers
##   needs no entry: see `userClassImports`.
## * Missing fields take their defaults when loading; unknown fields are kept
##   and written back unchanged.
##
## Files of a new project come from `templates/` (read at compile time) with
## `${placeholder}` substitution.

import std/[algorithm, json, os, sets, strutils, sequtils, tables, times]
import nimvcl/graphics/[font, context]
import nimvcl/dsl/[nfmsyntax, nifform, props]
import ./[buildprofiles, codegen, fileio, folderproject, formfile, mainfile, nimsource, nimvclpath, sdllink, unitimports]
export buildprofiles, folderproject.MainFileSource, folderproject.MainFileResolution

const
  ProjectExt* = ".nimproj"
  FormatVersion* = 1          ## of the `.nimproj` file
  KnownKeys = ["formatVersion", "name", "mainFile", "units", "fonts", "outputDir", "nimFlags",
               "defines", "title", "version", "runArgs", "nimvclPath", "autoImports", "importAll",
               "classImports", "buildProfiles", "activeProfile", "lastRunProfile",
               "retiredProfileIds", "defaultProfile", "mainAlias"]
  UnitKeys = ["name", "nim", "nfm", "isForm", "formType", "ancestor"]
  FontKeys = ["file", "family", "style"]
  tmplMain = staticRead("../../templates/main.nim.tmpl")
  tmplUnit = staticRead("../../templates/unit.nim.tmpl")
  tmplForm = staticRead("../../templates/unit.nif.tmpl")
  tmplCfg = staticRead("../../templates/nim.cfg.tmpl")
  tmplInhNim = staticRead("../../templates/inherited.nim.tmpl")
  tmplInhForm = staticRead("../../templates/inherited.nif.tmpl")
  tmplFrame = "(.nif27)\n(form :${form} Frame\n  (width 320)\n  (height 240))\n"
  tmplDataModule = "(.nif27)\n(form :${form} DataModule\n  (width 320)\n  (height 240))\n"

type
  UnusedProfileEntry = tuple[after: string, node: JsonNode, why: string]
    ## `after`: ID of the usable profile before the entry in the file ("" = first).
    ## `why`: for an entry that would be a valid profile on its own, why it is not
    ## used; written into it as `IgnoredEntryKey` ("" for a malformed entry)

  ProjectError* = object of CatchableError
  ProjectConflict* = object of ProjectError

  ProjectUnit* = object
    name*: string        ## module name, `unit1`
    nimPath*: string     ## relative to the project folder
    nfmPath*: string     ## "" for a plain unit
    isForm*: bool
    formType*: string    ## `Form1` for a form unit
    ancestor*: string    ## unit of the ancestor form when this form is inherited, else ""
    extra: JsonNode      ## the keys of the record this version does not know, kept for `save`

  ClassScan = object
    size: int64
    mtime: Time
    classes: seq[tuple[name, parent: string]]

  ProjectFont* = object
    file*: string        ## relative to the project folder, `fonts/Foo-Regular.ttf`
    family*: string      ## name used in `FontSpec.family`
    style*: string       ## "regular", "bold", "italic" or "bolditalic"
    extra: JsonNode      ## the keys of the record this version does not know, kept for `save`

  ProjectKind* = enum
    pkNimproj, pkFolder

  Project* = ref object
    kind*: ProjectKind   ## pkNimproj (default) or pkFolder
    rootDir*: string     ## canonical absolute directory for folder projects
    filePath*: string    ## absolute path of the .nimproj ("" for folder projects)
    folderIndex*: FolderIndex  ## discovered directory tree for folder projects
    savedBytes: string   ## exact last read/write, including unknown fields and formatting
    savedModel: string   ## normalized model at that point, for close without saving
    outputs: Table[string, string]  ## path -> the bytes the project edits wrote since the last `takeSnapshot`
    name*: string
    mainFile*: string
    mainFileSource*: MainFileSource
    mainAlias: string    ## separate editor and recovery key for a legacy name collision
    unitNameWarning*: string
    units*: seq[ProjectUnit]
    fonts*: seq[ProjectFont]
    outputDir*: string
    nimFlags*: seq[string]
    defines*: seq[string]  ## conditional defines, passed as `-d:<entry>`
    title*: string         ## application title, passed as `-d:appTitle=<title>`
    version*: string       ## version info, passed as `-d:appVersion=<version>`
    runArgs*: seq[string]
    nimvclPath*: string  ## "" = detect
    autoImports*: bool   ## add a missing `import nimvcl/...` by itself when a build fails for it
    importAll*: bool     ## units and the program import `nimvcl` (slower builds), not the prelude and the control imports
    classImports*: seq[(string, string)]  ## (class, module) of classes from outside the project
    buildProfiles*: seq[BuildProfile]     ## named build/run profiles (empty = built-in Debug & Release defaults)
    activeProfile*: string                ## stable ID of the active profile ("" = DefaultProfileId); personal, kept in the user settings (not the `.nimproj`)
    lastRunProfile*: string               ## stable ID of the last-run profile ("" = none yet); personal, kept in the user settings
    retiredProfileIds*: seq[string]       ## IDs of deleted custom profiles: never handed out again
    approvedDestinations*: seq[string]    ## resolved output/nimcache folders outside the project this user allowed; personal, kept in the user settings (not the `.nimproj`)
    unusedProfileEntries: seq[UnusedProfileEntry] ## buildProfiles entries that could not be used: reported on load and written back untouched, after the profile they followed
    rawBuildProfiles: JsonNode            ## a `buildProfiles` value that is not a list: kept and written back as it is (nil otherwise)
    defaultProfile*: string               ## shared: the profile a user with no state of their own starts with ("" = Debug)
    migratedActiveProfile*: string        ## set by loadProject: profile that keeps the legacy effective mode (until the user chooses one)
    profileWarning*: string               ## problems found with the profiles when the project was opened (reported by the IDE)
    classScan: Table[string, ClassScan]   ## the classes each unit file provides, by path
    extra: JsonNode      ## the fields of the file this version does not know, kept for `save`

# ------------------------------------------------------------------- helpers

proc expand*(tmpl: string, vars: openArray[(string, string)]): string =
  ## Replaces `${key}`; a key that is not in `vars` raises `ProjectError`.
  result = ""
  var i = 0
  while i < tmpl.len:
    if tmpl[i] == '$' and i + 1 < tmpl.len and tmpl[i + 1] == '{':
      let e = tmpl.find('}', i)
      if e < 0: raise newException(ProjectError, "unterminated placeholder")
      let key = tmpl[i + 2 ..< e]
      var found = false
      for (k, v) in vars:
        if k == key:
          result.add v
          found = true
          break
      if not found: raise newException(ProjectError, "unknown placeholder ${" & key & "}")
      i = e + 1
    else:
      result.add tmpl[i]
      inc i

proc validName*(s: string): bool =
  ## Project and unit names: valid Nim identifiers (see `isValidIdent`).
  isValidIdent(s)

proc isFolder*(p: Project): bool =
  ## True when `p` is a folder-backed workspace without a `.nimproj` manifest.
  p.kind == pkFolder

proc projectKeyPath*(p: Project): string =
  ## Stable canonical identity path for settings, sessions, locks, and history.
  if p.isFolder(): p.rootDir else: p.filePath

proc hasMainFile*(p: Project): bool =
  ## True when `p` has a configured or resolved main file.
  p.mainFile.len > 0

proc dir*(p: Project): string =
  if p.isFolder(): p.rootDir else: parentDir(p.filePath)

proc resolve*(p: Project, rel: string): string =
  ## Absolute path of a stored path.
  if rel.isAbsolute: normalizedPath(rel) else: normalizedPath(p.dir() / rel)

proc relativeTo(p: Project, path: string): string =
  ## `path` as stored in the project: relative to its folder, both sides
  ## canonical (a file named through a symlink still gets the right path).
  let abs = canonicalPath(if path.isAbsolute: path else: p.dir() / path)
  relPosix(abs, canonicalPath(p.dir()))

proc usesNimvcl*(p: Project): bool =
  ## True for `.nimproj` projects (preserving existing behavior). For folder
  ## projects, true only when explicit evidence of nimvcl usage exists (a
  ## recognized paired `.nif` form or explicit `import nimvcl` / `from nimvcl`
  ## in Nim source outside comments, string literals, and example directories).
  if not p.isFolder(): return true
  var nimFiles: seq[string] = @[]
  if p.folderIndex.nimFiles.len > 0:
    nimFiles = p.folderIndex.nimFiles
  else:
    for u in p.units:
      if u.nimPath.len > 0 and isNimFilePath(u.nimPath):
        nimFiles.add u.nimPath
  folderUsesNimvcl(p.rootDir, nimFiles, p.mainFile)

proc detectNimvclPath*(): string =
  ## The nimvcl `src` folder, or "" when none is found (see `nimvclpath`).
  detectNimvclSrc()

proc nimvclSrc*(p: Project): string =
  ## The folder passed to `--path` (resolved from the project, else detected).
  ## Returns "" for plain folder projects that do not use nimvcl.
  if p.isFolder() and not p.usesNimvcl(): return ""
  if p.nimvclPath.len > 0: p.resolve(p.nimvclPath) else: detectNimvclPath()

proc mainPath*(p: Project): string =
  if not p.hasMainFile(): "" else: p.resolve(p.mainFile)

# ------------------------------------------------------------------ profiles

proc profiles*(p: Project): seq[BuildProfile] =
  ## All build profiles of `p` (built-in Debug and Release always included).
  if p.buildProfiles.len == 0: defaultBuildProfiles()
  else: p.buildProfiles

proc ensureProfiles*(p: Project) =
  ## Materializes and normalizes `p.buildProfiles` so built-in Debug and
  ## Release always exist before mutating profiles.
  if p.buildProfiles.len == 0:
    p.buildProfiles = defaultBuildProfiles()
  else:
    p.buildProfiles = normalizeBuildProfiles(p.buildProfiles)

proc findProfile*(p: Project, id: string): int =
  ## Index of profile `id` in `p.profiles`, or -1.
  if id.len == 0: return -1
  for i, prof in p.profiles:
    if prof.id == id: return i
  -1

proc profileById*(p: Project, id: string): tuple[found: bool, prof: BuildProfile] =
  let list = p.profiles
  for prof in list:
    if prof.id == id: return (true, prof)
  (false, BuildProfile())

proc activeProfileId*(p: Project): string =
  ## Stable ID of the active build profile (defaults to `DefaultProfileId`).
  let wanted = if p.activeProfile.len > 0: p.activeProfile else: DefaultProfileId
  if p.findProfile(wanted) >= 0: wanted else: DefaultProfileId

proc activeBuildProfile*(p: Project): BuildProfile =
  ## Active `BuildProfile` of `p` (falls back to built-in Debug).
  let id = p.activeProfileId
  let got = p.profileById(id)
  if got.found: got.prof else: defaultDebugProfile()

proc baseOutputPath*(p: Project): string =
  ## The project's base output directory (`p.outputDir`).
  p.resolve(p.outputDir)

proc rawDestination(p: Project, rel: string): string =
  ## A stored path made absolute without `..` being folded away (a symlink in
  ## front of it would make that wrong); see `fileio.resolveDestination`.
  if rel.isAbsolute or p.dir.len == 0: rel
  else: p.dir & "/" & rel      # `/` would fold `link/..` lexically

proc destinationOutput(p: Project, prof: BuildProfile): string =
  resolveDestination(
    if prof.outputDir.len > 0: p.rawDestination(prof.outputDir)
    else: p.rawDestination(p.outputDir) & "/" & prof.id)

proc destinationNimcache(p: Project, prof: BuildProfile): string =
  resolveDestination(
    if prof.nimcacheDir.len > 0: p.rawDestination(prof.nimcacheDir)
    else: p.destinationOutput(prof) / "nimcache")

proc profileOutputPath*(p: Project, prof: BuildProfile): string =
  ## Isolated output directory for `prof`: the one resolved destination (links
  ## followed) that validation checks and the compiler is told to use.
  p.destinationOutput(prof)

proc profileNimcachePath*(p: Project, prof: BuildProfile): string =
  ## Isolated nimcache directory for `prof` (the same resolved destination
  ## that validation checks).
  p.destinationNimcache(prof)

proc profileExePath*(p: Project, prof: BuildProfile): string =
  ## Exact target executable path for `prof`, or "" when no main file is resolved.
  if not p.hasMainFile(): return ""
  p.profileOutputPath(prof) / (p.mainFile.splitFile.name.addFileExt(ExeExt))

proc profileWorkingDir*(p: Project, prof: BuildProfile): string =
  ## Working directory used when running `prof`.
  if prof.workingDir.len > 0: p.resolve(prof.workingDir)
  else: p.dir

proc profileRunArgs*(p: Project, prof: BuildProfile): seq[string] =
  ## Combined structured arguments passed to the executable for `prof`
  ## (project-level `runArgs` followed by profile-specific `runArgs`).
  p.runArgs & prof.runArgs

proc profileDisplayExe*(p: Project, prof: BuildProfile): string =
  ## Target executable path formatted for UI display: relative to the project
  ## folder (with `/` separators) when inside it, else the full normalized path.
  let exe = p.profileExePath(prof)
  if exe.len == 0: return ""
  let root = canonicalPath(p.dir())       # same spelling as the target (Windows long names)
  if p.dir().len > 0:
    try:
      let rel = relPosix(canonicalPath(exe), root)
      if rel.len > 0 and not rel.startsWith(".."):
        return rel
    except ValueError, OSError:
      discard
  toPosixPath(exe)

proc allProfileIgnoredDirs*(p: Project): seq[string] =
  ## Base output directory plus every profile's output and nimcache directories
  ## so building one profile never invalidates another profile's up-to-date stamp.
  proc addUnique(acc: var seq[string], path: string) =
    if path.len == 0: return
    let np = normalizedPath(path)
    for existing in acc:
      if sameDestination(existing, np): return
    acc.add np
  result = @[]
  addUnique(result, p.baseOutputPath)
  for prof in p.profiles:
    addUnique(result, p.profileOutputPath(prof))
    addUnique(result, p.profileNimcachePath(prof))

proc isApprovedDestination(p: Project, path: string, extra: openArray[string]): bool =
  for a in p.approvedDestinations:
    if sameDestination(a, path): return true
  for a in extra:
    if sameDestination(a, path): return true
  false

type OutsideDestination* = tuple[path, profile, what: string]
  ## A resolved output or nimcache folder of a profile that is outside the project.

proc outsideDestinations*(p: Project, list: openArray[BuildProfile],
                          includeApproved = false): seq[OutsideDestination] =
  ## The resolved output and nimcache folders of `list` that lie outside the
  ## project and that this user has not approved (every one with
  ## `includeApproved`), each folder once.
  let projDir = resolveDestination(p.dir)
  result = @[]
  for raw in list:
    let prof = sanitizeProfilePaths(raw)
    for (path, what) in [(p.destinationOutput(prof), "output folder"),
                         (p.destinationNimcache(prof), "nimcache folder")]:
      if insideDestination(path, projDir): continue
      if not includeApproved and p.isApprovedDestination(path, []): continue
      if result.anyIt(sameDestination(it.path, path)): continue
      result.add (path, prof.name, what)

proc pruneApprovedDestinations*(p: Project, list: openArray[BuildProfile], keepStale: int) =
  ## Drops the oldest approved folders that `list` does not build into until at
  ## most `keepStale` remain in all. A folder `list` uses is always kept: a cap
  ## on those would block the build and ask for the same approval for ever.
  let needed = p.outsideDestinations(list, includeApproved = true).mapIt(it.path)
  var room = max(0, keepStale - needed.len)      # stale ones that may stay
  var kept: seq[string] = @[]
  for i in countdown(p.approvedDestinations.high, 0):      # newest first
    let a = p.approvedDestinations[i]
    if needed.anyIt(sameDestination(it, a)):
      kept.add a
    elif room > 0:
      kept.add a
      dec room
  kept.reverse
  p.approvedDestinations = kept

proc validateProjectProfiles*(p: Project, list: openArray[BuildProfile],
                              extraApproved: openArray[string] = [],
                              allowedRetired: openArray[string] = []): string =
  ## Validates a set of profiles for `p`. Returns "" when valid, or an
  ## actionable error message explaining what needs to be fixed. Folders are
  ## compared after symlinks are resolved, so two spellings (or a link) of one
  ## folder count as the same folder; every output and nimcache folder of every
  ## profile must be its own, and inside the project unless this user approved
  ## that resolved folder (`approvedDestinations`, or `extraApproved` to ask
  ## what would be valid once they are). `allowedRetired` names IDs of deleted
  ## profiles that may still appear (the snapshot of a build in progress).
  if list.len == 0:
    return "At least one build profile is required."
  if p.rawBuildProfiles != nil and not isDefaultProfileSet(list):
    return "The buildProfiles field of " & p.filePath.extractFilename & " is not a list, so the " &
           "profiles cannot be changed. Fix it in the file and reopen the project."
  var seenIds: seq[string] = @[]
  var seenNames: seq[string] = @[]
  type Dest = tuple[path, profile, what: string]
  var dests: seq[Dest] = @[]
  let projDir = resolveDestination(p.dir())
  var sources: seq[string] = @[]
  if p.hasMainFile():
    sources.add resolveDestination(p.mainPath())      # a destination may not hold these
  for u in p.units:
    if u.nimPath.len > 0: sources.add resolveDestination(p.resolve(u.nimPath))
  for raw in list:
    let prof = sanitizeProfilePaths(raw)
    if not isValidProfileId(prof.id):
      return "Build profile '" & prof.name & "' has an invalid ID '" & prof.id & "'."
    if prof.id in seenIds:
      return "Duplicate build profile ID '" & prof.id & "'."
    if prof.id in p.retiredProfileIds and prof.id notin allowedRetired:
      return "Build profile ID '" & prof.id & "' belonged to a deleted profile and cannot be " &
             "used again. Give the profile another name."
    seenIds.add prof.id
    if prof.name.len == 0:
      return "Build profile '" & prof.id & "' must have a non-empty name."
    for prev in seenNames:
      if cmpIgnoreCase(prev, prof.name) == 0:
        return "Duplicate build profile name '" & prof.name & "'."
    seenNames.add prof.name
    if prof.buildMode == bmDebug:
      for f in prof.compilerArgs.joinedOptions:
        if selectsReleaseBuild(f):
          return "Profile '" & prof.name & "' is a Debug profile but its flag '" & f &
                 "' builds in release mode. Set the profile's build mode to Release or Custom, " &
                 "or remove the flag."
    let dangling = danglingOptionError(prof.compilerArgs, "the compiler flags of profile '" & prof.name & "'")
    if dangling.len > 0: return dangling
    let stray = strayWord(prof.compilerArgs)
    if stray.len > 0:
      return strayWordError(stray, "The compiler flags of profile '" & prof.name & "' contain")
    for f in prof.compilerArgs.joinedOptions:
      if isOutputFlag(f):
        return "Remove '" & f & "' from profile '" & prof.name &
               "' compiler flags. NimRAD must compile a linked executable and launch it separately."
      if isNimcacheFlag(f):
        return "Remove '" & f & "' from profile '" & prof.name &
               "' compiler flags. Set the profile's Nimcache folder instead."
    for (path, what) in [(p.destinationOutput(prof), "output folder"),
                         (p.destinationNimcache(prof), "nimcache folder")]:
      if sameDestination(path, projDir) or sources.anyIt(insideDestination(it, path)):
        return "The " & what & " of profile '" & prof.name & "' (" & toPosixPath(path) &
               ") is the project folder or holds the project's sources. Use a folder of " &
               "its own, such as build/" & prof.id & "."
      if not insideDestination(path, projDir) and not p.isApprovedDestination(path, extraApproved):
        let derived = (what == "output folder" and prof.outputDir.len == 0) or
                      (what == "nimcache folder" and prof.nimcacheDir.len == 0)
        return "The " & what & " of profile '" & prof.name & "' (" & toPosixPath(path) &
               ") is outside the project folder. " &
               (if derived: "Use an output folder inside the project (Project > Options), "
                else: "Use a folder inside the project, ") &
               "or allow this folder when Compile or Run asks (your own choice, kept in your settings; " &
               "NimRAD asks again if the folder resolves somewhere else)."
      dests.add (path, prof.name, what)
  for i in 0 ..< dests.len:
    for j in i + 1 ..< dests.len:
      if not sameDestination(dests[i].path, dests[j].path): continue
      let (a, b) = (dests[i], dests[j])
      if a.profile == b.profile:
        return "Profile '" & a.profile & "' uses the same folder (" & toPosixPath(a.path) &
               ") for its output and its nimcache. They need separate folders."
      if a.what == b.what:
        return "Profile '" & b.profile & "' shares its " & b.what & " with '" & a.profile &
               "' (" & toPosixPath(a.path) & "). Each profile needs its own isolated " & b.what & "."
      return "The " & a.what & " of profile '" & a.profile & "' and the " & b.what &
             " of profile '" & b.profile & "' are the same folder (" & toPosixPath(a.path) &
             "). Each profile needs its own isolated output and nimcache folders."
  ""

proc effectiveProfiles*(p: Project, prof: BuildProfile): seq[BuildProfile] =
  ## The profiles a build of `prof` really goes by: the project's, with the
  ## entry of `prof`'s ID replaced by `prof` itself (a snapshot taken when the
  ## build started, or an explicit profile), or `prof` added when the project
  ## no longer has it (deleted while the build ran). Validation has to look at
  ## this set, not at the project's list alone.
  result = @[]
  var found = false
  for q in p.profiles:
    if q.id == prof.id:
      result.add prof
      found = true
    else:
      result.add q
  if not found:
    var extra = prof
    extra.name = nextProfileName(result, prof.name)    # a new name of someone else must not block it
    result.add extra

const BlockedPrefix = "Builds are blocked until this is fixed: "

proc refreshBlockedNotice*(p: Project) =
  ## Brings the "builds are blocked" line of `profileWarning` up to date with
  ## the profiles as they validate now (also after this user's approvals are known).
  var lines: seq[string] = @[]
  for l in p.profileWarning.splitLines:
    if l.len > 0 and not l.startsWith(BlockedPrefix): lines.add l
  let invalid = p.validateProjectProfiles(p.profiles)
  if invalid.len > 0: lines.add BlockedPrefix & invalid
  p.profileWarning = lines.join("\n")

proc setActiveProfile*(p: Project, id: string): bool =
  ## Switches the active profile to `id`. Returns false if `id` does not exist.
  if p.findProfile(id) < 0: return false
  p.ensureProfiles()
  p.activeProfile = id
  true

proc addBuildProfile*(p: Project, name: string, buildMode = bmCustom,
                      outputDir = "", nimcacheDir = "",
                      compilerArgs: seq[string] = @[],
                      runArgs: seq[string] = @[],
                      workingDir = "", favourite = false,
                      id = ""): BuildProfile =
  ## Adds a custom build profile with a stable unique ID and isolated paths.
  ## Raises `ProjectError` when validation fails.
  p.ensureProfiles()
  let cleanName = name.strip
  if id.strip in p.retiredProfileIds:
    raise newException(ProjectError, "Build profile ID '" & id.strip &
                       "' belonged to a deleted profile and cannot be reused.")
  let profId = if id.len > 0: id.strip
               else: nextProfileId(p.buildProfiles, cleanName, p.retiredProfileIds)
  result = sanitizeProfilePaths(BuildProfile(
    id: profId,
    name: cleanName,
    builtin: false,
    buildMode: buildMode,
    outputDir: outputDir,
    nimcacheDir: nimcacheDir,
    compilerArgs: compilerArgs,
    runArgs: runArgs,
    workingDir: workingDir,
    favourite: favourite
  ))
  var next = p.buildProfiles
  next.add result
  let err = p.validateProjectProfiles(next)
  if err.len > 0: raise newException(ProjectError, err)
  p.buildProfiles = next

proc updateBuildProfile*(p: Project, prof: BuildProfile): bool =
  ## Updates an existing profile matching `prof.id` (preserving its stable ID).
  ## Raises `ProjectError` when validation fails.
  p.ensureProfiles()
  let idx = p.findProfile(prof.id)
  if idx < 0: return false
  var updated = sanitizeProfilePaths(prof)
  updated.builtin = isBuiltinProfileId(updated.id)
  var next = p.buildProfiles
  next[idx] = updated
  let err = p.validateProjectProfiles(next)
  if err.len > 0: raise newException(ProjectError, err)
  p.buildProfiles = next
  true

proc retireProfileIds*(p: Project, ids: openArray[string]) =
  ## Remembers deleted profile IDs so `nextProfileId` never reuses them.
  for id in ids:
    if id.len > 0 and not isBuiltinProfileId(id) and id notin p.retiredProfileIds:
      p.retiredProfileIds.add id

proc deleteBuildProfile*(p: Project, id: string): tuple[deleted, wasActive: bool, removedName: string] =
  ## Deletes custom profile `id` (built-in Debug/Release cannot be deleted).
  ## If `id` was the active profile, falls back cleanly to `DefaultProfileId`.
  if isBuiltinProfileId(id): return (false, false, "")
  p.ensureProfiles()
  let idx = p.findProfile(id)
  if idx < 0: return (false, false, "")
  let removedName = p.buildProfiles[idx].name
  let wasActive = p.activeProfileId == id
  p.retireProfileIds([id])
  p.buildProfiles.delete(idx)
  if wasActive:
    p.activeProfile = DefaultProfileId
  (true, wasActive, removedName)

proc toggleProfileFavourite*(p: Project, id: string): tuple[ok, favourite: bool] =
  ## Toggles the favourite pin of profile `id`.
  p.ensureProfiles()
  let idx = p.findProfile(id)
  if idx < 0: return (false, false)
  p.buildProfiles[idx].favourite = not p.buildProfiles[idx].favourite
  (true, p.buildProfiles[idx].favourite)

proc addUniqueFlags(args: var seq[string], flags: seq[string], skipPlainRelease: bool) =
  for f in flags:
    if skipPlainRelease and f.isReleaseDefine: continue
    if f notin args: args.add f

proc migrateModeFlags*(p: Project): string =
  ## Moves build-mode flags (`-d:release`, `-d:danger`, `-d:debug`) and
  ## optimisation flags (`--opt:*`) out of the project-wide `nimFlags`, where
  ## they would apply to every profile (a Debug build silently compiling in
  ## release): release defines go to the Release profile, debug defines to the
  ## Debug profile. Only a release define makes a legacy project a release
  ## build (`--opt:speed` leaves `defined(release)` false), so it keeps doing
  ## so by default: Release becomes the profile in use until the user chooses
  ## one (`migratedActiveProfile`). `--opt:*` stays an optimisation setting on
  ## the profile the legacy builds now run as (Release when it was a release
  ## build, else Debug), without any mode change.
  ## Returns the notice for the user ("" when nothing moved).
  var parts = splitModeFlags(p.nimFlags)
  # the conditional defines are flags too: `release` there would also hit every profile
  var keptDefines: seq[string] = @[]
  for d in p.defines:
    case modeFlagKind("-d:" & d)
    of mfRelease: parts.release.add "-d:" & d
    of mfDebug: parts.debug.add "-d:" & d
    of mfOptimize, mfNone: keptDefines.add d
  if parts.release.len == 0 and parts.debug.len == 0 and parts.optimize.len == 0: return ""
  p.ensureProfiles()
  p.nimFlags = parts.kept
  p.defines = keptDefines
  let ri = p.findProfile(ReleaseProfileId)
  let di = p.findProfile(DefaultProfileId)
  let optId = if parts.release.len > 0: ReleaseProfileId else: DefaultProfileId
  if parts.release.len > 0:
    p.buildProfiles[ri].compilerArgs.addUniqueFlags(parts.release,
      skipPlainRelease = p.buildProfiles[ri].buildMode == bmRelease)
    p.migratedActiveProfile = ReleaseProfileId
    p.defaultProfile = ReleaseProfileId      # saved with the project: every user starts with it
  if parts.debug.len > 0:
    p.buildProfiles[di].compilerArgs.addUniqueFlags(parts.debug, skipPlainRelease = false)
  if parts.optimize.len > 0:
    let oi = p.findProfile(optId)
    p.buildProfiles[oi].compilerArgs.addUniqueFlags(parts.optimize, skipPlainRelease = false)
  var moved: seq[string] = @[]
  if parts.release.len > 0: moved.add "'" & parts.release.join(" ") & "' to Release"
  if parts.debug.len > 0: moved.add "'" & parts.debug.join(" ") & "' to Debug"
  if parts.optimize.len > 0:
    moved.add "'" & parts.optimize.join(" ") & "' to " & (if optId == ReleaseProfileId: "Release" else: "Debug") &
              " (an optimisation setting: it does not make the profile a release build)"
  result = "Build-mode flags moved from the project flags to the build profiles: " &
           moved.join(" and ") & ". "
  if parts.release.len > 0:
    result.add "Release is the active profile so Run keeps building as before"
    if parts.debug.len > 0:
      result.add " (the project had both release and debug flags: release took effect, " &
                 "the debug flags now apply to Debug only)"
    result.add "; Debug builds in debug mode. "
  result.add "Save the project to keep this change."

proc outputPath*(p: Project): string = p.profileOutputPath(p.activeBuildProfile)
proc nimcachePath*(p: Project): string = p.profileNimcachePath(p.activeBuildProfile)
proc exePath*(p: Project): string =
  ## Where `nim c` puts the program for the active build profile.
  p.profileExePath(p.activeBuildProfile)
proc nimPathOf*(p: Project, u: ProjectUnit): string = p.resolve(u.nimPath)
proc nfmPathOf*(p: Project, u: ProjectUnit): string =
  if u.nfmPath.len > 0: p.resolve(u.nfmPath) else: ""

proc findUnit*(p: Project, name: string): int =
  for i, u in p.units:
    if u.name == name: return i
  -1

proc fileClash*(p: Project, nimPath: string): string =
  ## What the unit file `nimPath` already is in the project, compared by file
  ## identity (symlinks, spelling and case-insensitive systems included, not by
  ## name): "the program file", the name of the unit that uses it, or "".
  let key = fileKey(p.resolve(nimPath))
  if p.hasMainFile() and fileKey(p.mainPath()) == key: return "the program file"
  for u in p.units:
    if fileKey(p.nimPathOf(u)) == key: return "the file of unit " & u.name
  ""

proc styleClash(p: Project, name: string, ignore = -1): int =
  ## The unit (other than number `ignore`) whose name is the same identifier to Nim as
  ## `name` (`unit1`, `unit_1`), or -1. `loadProject` refuses such a pair.
  for i, u in p.units:
    if i != ignore and u.name.styleKey == name.styleKey: return i
  -1

proc mainEditorName*(p: Project): string =
  ## Normally the project name. The alias also keys sessions, history and recovery,
  ## so it survives removal or rename of the conflicting unit and reopening.
  ## For folder projects, the main file is an ordinary unit keyed by its relative path.
  if p.isFolder(): return p.mainFile
  if p.mainAlias.len > 0: p.mainAlias else: p.name

proc reserveProgramName(p: Project, name: string) =
  ## Reserve the program's editor name for new units. Older projects with a
  ## collision still load using a separate editor name for the program.
  if p.name.len > 0 and name.styleKey == p.name.styleKey:
    raise newException(ProjectError, "the name " & name & " is the project's name (the program); " &
                       "choose another unit name")

proc taken(p: Project, i: int, name: string): ref ProjectError =
  let o = p.units[i].name
  newException(ProjectError, "unit " & name & " already exists" &
               (if o == name: "" else: " as " & o & ", the same name to Nim"))

proc unitOfFile*(p: Project, file: string): string =
  ## The unit whose `.nim` is `file` ("" when none is); the program file gives
  ## the program's editor name. Paths are compared as text;
  ## only a file that is not found that way is compared by `fileKey`.
  proc find(f: string): string =
    for u in p.units:
      if p.nimPathOf(u) == f: return u.name
    if p.hasMainFile() and p.mainPath() == f: return p.mainEditorName()
    ""
  if file.len == 0: return ""
  result = find(normalizedPath(absolutePath(file)))
  if result.len == 0:
    let key = fileKey(file)
    for u in p.units:
      if fileKey(p.nimPathOf(u)) == key: return u.name
    if p.hasMainFile() and fileKey(p.mainPath()) == key: return p.mainEditorName()

proc unitOfFormFile*(p: Project, file: string): string =
  ## The form unit whose form file is `file` ("" when none is). Compared like
  ## `unitOfFile`: as text first, then through symlinks (a compiler may print
  ## `/private/var/...` for a project opened as `/var/...`, as on macOS).
  if file.len == 0: return ""
  let f = normalizedPath(absolutePath(file))
  for u in p.units:
    if u.isForm and u.nfmPath.len > 0 and p.nfmPathOf(u) == f: return u.name
  let cf = canonicalPath(file)
  for u in p.units:
    if u.isForm and u.nfmPath.len > 0 and canonicalPath(p.nfmPathOf(u)) == cf: return u.name
  ""

# --------------------------------------------------------------- load / save

proc str(j: JsonNode, key, default: string): string =
  if j.kind == JObject and j.hasKey(key) and j[key].kind == JString: j[key].getStr else: default

proc strs(j: JsonNode, key: string): seq[string] =
  result = @[]
  if j.kind == JObject and j.hasKey(key) and j[key].kind == JArray:
    for e in j[key]:
      if e.kind == JString: result.add e.getStr

proc unknownKeys(j: JsonNode, known: openArray[string]): JsonNode =
  ## The keys of the record `j` that are not in `known` (nil when there are none).
  result = nil
  for k, v in j:
    if k notin known:
      if result == nil: result = newJObject()
      result[k] = v

proc addExtra(rec, extra: JsonNode) =
  if extra != nil:
    for k, v in extra:
      if not rec.hasKey(k): rec[k] = v

proc written(e: UnusedProfileEntry): JsonNode =
  ## The entry as saved: as it was, plus the note that it was set aside.
  if e.why.len == 0 or e.node.kind != JObject or e.node.hasKey(IgnoredEntryKey): return e.node
  result = e.node.copy
  result[IgnoredEntryKey] = %e.why

proc toJson*(p: Project): JsonNode =
  var us = newJArray()
  for u in p.units:
    var rec = %*{"name": u.name, "nim": u.nimPath, "nfm": u.nfmPath,
                 "isForm": u.isForm, "formType": u.formType}
    if u.ancestor.len > 0: rec["ancestor"] = %u.ancestor
    rec.addExtra u.extra
    us.add rec
  var fs = newJArray()
  for f in p.fonts:
    var rec = %*{"file": f.file, "family": f.family, "style": f.style}
    rec.addExtra f.extra
    fs.add rec
  result = %*{"formatVersion": FormatVersion, "name": p.name, "mainFile": p.mainFile,
     "units": us, "fonts": fs, "outputDir": p.outputDir, "nimFlags": p.nimFlags,
     "defines": p.defines, "title": p.title, "version": p.version, "runArgs": p.runArgs,
     "nimvclPath": p.nimvclPath}
  if p.mainAlias.len > 0: result["mainAlias"] = %p.mainAlias
  if p.classImports.len > 0:
    var ci = newJObject()
    for (c, m) in p.classImports: ci[c] = %m
    result["classImports"] = ci
  if p.autoImports: result["autoImports"] = %true
  if p.importAll: result["importAll"] = %true
  if p.defaultProfile.len > 0 and p.defaultProfile != DefaultProfileId:
    result["defaultProfile"] = %p.defaultProfile
  if p.retiredProfileIds.len > 0:
    result["retiredProfileIds"] = %p.retiredProfileIds
  if p.rawBuildProfiles != nil:
    result["buildProfiles"] = p.rawBuildProfiles    # not a list: the file's own value, as it was
  elif not isDefaultProfileSet(p.buildProfiles) or p.unusedProfileEntries.len > 0:
    var ps = newJArray()
    var placed = newSeq[bool](p.unusedProfileEntries.len)
    proc placeAfter(id: string) =
      for i, e in p.unusedProfileEntries:
        if not placed[i] and e.after == id:
          placed[i] = true
          ps.add e.written                 # kept as it was, where it was, so saving never loses it
    placeAfter("")
    for prof in p.profiles:
      ps.add profileToJson(prof)
      placeAfter(prof.id)
    for i, e in p.unusedProfileEntries:    # the profile it followed is gone
      if not placed[i]: ps.add e.written
    result["buildProfiles"] = ps
  result.addExtra p.extra

proc projectModified*(p: Project): bool =
  if p.isFolder(): return false
  p.toJson.pretty & "\n" != p.savedModel

proc diskProject(p: Project): tuple[exists: bool, text: string] =
  if p.isFolder() or p.filePath.len == 0: return (false, "")
  if fileExists(p.filePath): (true, readFile(p.filePath))
  else: (false, "")

proc projectChangedOnDisk*(p: Project): bool =
  if p.isFolder(): return false
  p.diskProject != (p.savedBytes.len > 0, p.savedBytes)

proc save*(p: Project, confirmOverwrite: proc(): bool = nil) =
  ## Direct callers cannot silently replace metadata from another editor.
  if p.isFolder():
    raise newException(ProjectError, "Folder workspaces cannot be saved as .nimproj files.")
  let text = p.toJson.pretty & "\n"
  let disk = p.diskProject
  if disk.text != text:
    if disk != (p.savedBytes.len > 0, p.savedBytes):
      if confirmOverwrite == nil or not confirmOverwrite() or p.diskProject != disk:
        raise newException(ProjectConflict, p.filePath.extractFilename &
          " changed on disk. Reopen the project to load the changes.")
    writeFileAtomic(p.filePath, text)
  p.savedBytes = text
  p.savedModel = text

proc loadProject*(path: string): Project =
  ## Raises `ProjectError` when the file is missing or not a project. The
  ## project's path is stored canonical, so the paths of the files in it agree
  ## with the ones the compiler prints.
  let abs = canonicalPath(path)
  var j: JsonNode = nil
  var raw = ""
  try:
    raw = readFile(abs)
    j = parseJson(raw)
  except CatchableError as e:
    raise newException(ProjectError, "cannot read project " & abs & ": " & e.msg)
  if j.kind != JObject:
    raise newException(ProjectError, abs & " is not a project file")
  if j.hasKey("formatVersion") and j["formatVersion"].kind == JInt and
     j["formatVersion"].getInt > FormatVersion:
    raise newException(ProjectError, abs & " was made by a newer version of the IDE " &
                       "(file format " & $j["formatVersion"].getInt & ")")
  result = Project(filePath: abs, name: j.str("name", abs.splitFile.name),
                   mainFile: toPosixPath(j.str("mainFile", "")), outputDir: toPosixPath(j.str("outputDir", "build")),
                   nimFlags: j.strs("nimFlags"), defines: j.strs("defines"),
                   title: j.str("title", ""), version: j.str("version", ""),
                   runArgs: j.strs("runArgs"),
                   nimvclPath: j.str("nimvclPath", ""))
  result.extra = j.unknownKeys(KnownKeys)
  for (key, field) in [("autoImports", addr result.autoImports), ("importAll", addr result.importAll)]:
    if j.hasKey(key) and j[key].kind == JBool: field[] = j[key].getBool
  if result.mainFile.len == 0: result.mainFile = result.name & ".nim"
  if result.outputDir.len == 0: result.outputDir = "build"
  if j.hasKey("units") and j["units"].kind == JArray:
    for e in j["units"]:
      if e.kind != JObject: continue
      # Paths are stored with '/'; a file written by hand on Windows may use '\'.
      var u = ProjectUnit(name: e.str("name", ""), nimPath: toPosixPath(e.str("nim", "")),
                          nfmPath: toPosixPath(e.str("nfm", "")), formType: e.str("formType", ""),
                          ancestor: toPosixPath(e.str("ancestor", "")),
                          extra: e.unknownKeys(UnitKeys))
      u.isForm = e.hasKey("isForm") and e["isForm"].kind == JBool and e["isForm"].getBool
      if u.name.len > 0 and u.nimPath.len > 0:
        let clash = result.styleClash(u.name)
        if clash >= 0:
          let o = result.units[clash]
          raise newException(ProjectError, abs & " lists the unit " & u.name &
                             (if o.name == u.name: " twice" else: " and " & o.name & ", the same name to Nim"))
        let fileIs = result.fileClash(u.nimPath)
        if fileIs.len > 0:
          raise newException(ProjectError, abs & " lists " & u.nimPath & " as the unit " & u.name &
                             ", but that file is already " & fileIs)
        result.units.add u
  let programClash = result.styleClash(result.name)
  if programClash >= 0:
    let unit = result.units[programClash]
    result.unitNameWarning = "Unit " & unit.name & " shares the project name. Rename the unit " &
      "to avoid ambiguity. View Source opens " & result.mainFile & "."
  # Accept only aliases the IDE generates, including extra dashes used to
  # avoid hand-written unit names. A new unit identifier cannot contain a dash.
  let prefix = result.name & "-main"
  let alias = j.str("mainAlias", "")
  if alias.startsWith(prefix) and alias.strip(trailing = true, leading = false, chars = {'-'}) == prefix:
    result.mainAlias = alias
  elif programClash >= 0:
    result.mainAlias = prefix
  if result.mainAlias.len > 0:
    while result.findUnit(result.mainAlias) >= 0: result.mainAlias.add '-'
  if j.hasKey("classImports") and j["classImports"].kind == JObject:
    for c, m in j["classImports"]:
      if m.kind == JString and c.len > 0 and m.getStr.len > 0: result.classImports.add (c, m.getStr)
  if j.hasKey("fonts") and j["fonts"].kind == JArray:
    for e in j["fonts"]:
      if e.kind != JObject: continue
      let f = ProjectFont(file: toPosixPath(e.str("file", "")), family: e.str("family", ""),
                          style: e.str("style", "regular"), extra: e.unknownKeys(FontKeys))
      if f.file.len > 0 and f.family.len > 0: result.fonts.add f
  if j.hasKey("retiredProfileIds") and j["retiredProfileIds"].kind == JArray:
    for e in j["retiredProfileIds"]:
      if e.kind == JString and isValidProfileId(e.getStr.strip):
        result.retireProfileIds([e.getStr.strip])
  if j.hasKey("defaultProfile") and j["defaultProfile"].kind == JString:
    result.defaultProfile = j["defaultProfile"].getStr.strip
  var profileIssues: seq[string] = @[]
  if j.hasKey("buildProfiles") and j["buildProfiles"].kind == JArray:
    var loadedProfiles: seq[BuildProfile] = @[]
    var seenIds: seq[string] = @[]
    var lastUsed = ""
    var n = 0
    for e in j["buildProfiles"]:
      inc n
      let parsed = profileFromJson(e)
      var issue = ""
      var why = ""
      if not parsed.ok:
        issue = "is malformed (" & parsed.reason & "); it is ignored and kept in the file as it is."
      elif parsed.prof.id in result.retiredProfileIds:
        why = "uses the ID of a deleted profile"
        issue = "uses the ID '" & parsed.prof.id & "' of a deleted profile; it is ignored and " &
                "kept in the file as it is."
      elif parsed.prof.id in seenIds:
        why = "repeats the ID of an earlier entry"
        issue = "repeats the ID '" & parsed.prof.id & "'; the first entry is used and this one " &
                "is kept in the file as it is."
      elif e.hasKey(IgnoredEntryKey):
        # set aside by an earlier save (its duplicate or deleted twin may be gone since):
        # it stays unused until the note is removed from the file
        why = if e[IgnoredEntryKey].kind == JString and e[IgnoredEntryKey].getStr.len > 0:
                e[IgnoredEntryKey].getStr
              else: "set aside earlier"
        issue = "was set aside (" & why & "); it is ignored and kept in the file as it is. " &
                "Remove its field '" & IgnoredEntryKey & "' to use it."
      if issue.len > 0:
        profileIssues.add "Build profile entry " & $n & " " & issue
        result.unusedProfileEntries.add (lastUsed, e, why)
      else:
        seenIds.add parsed.prof.id
        lastUsed = parsed.prof.id
        loadedProfiles.add parsed.prof
    result.buildProfiles = normalizeBuildProfiles(loadedProfiles)
  elif j.hasKey("buildProfiles"):
    profileIssues.add "The buildProfiles field is not a list; it is ignored and kept in the file as it is. " &
      "Fix it in the file (and reopen the project) before editing the build profiles."
    result.rawBuildProfiles = j["buildProfiles"]
  result.savedBytes = raw
  result.savedModel = result.toJson.pretty & "\n"
  # after savedModel: the project counts as modified until the migrated flags are saved
  let migrated = result.migrateModeFlags()
  if migrated.len > 0: profileIssues.add migrated
  # the folders the profiles build into must be usable as they stand: say so now,
  # not when the first build fails (a build is refused until this is fixed)
  result.profileWarning = profileIssues.join("\n")
  result.refreshBlockedNotice()

# ------------------------------------------------------------------- editing

proc addUnit*(p: Project, name, nimPath: string, nfmPath = "", isForm = false,
              formType = "", ancestor = ""): ProjectUnit =
  ## Registers a unit (paths absolute or relative to the project folder).
  p.reserveProgramName(name)
  let clash = p.styleClash(name)
  if clash >= 0: raise p.taken(clash, name)
  let fileIs = p.fileClash(nimPath)
  if fileIs.len > 0:
    raise newException(ProjectError, nimPath & " is already " & fileIs)
  if nfmPath.len > 0:
    let key = fileKey(p.resolve(nfmPath))
    for u in p.units:
      if u.nfmPath.len > 0 and fileKey(p.nfmPathOf(u)) == key:
        raise newException(ProjectError, nfmPath & " is already the form file of unit " & u.name)
  result = ProjectUnit(name: name, nimPath: p.relativeTo(nimPath),
                       nfmPath: (if nfmPath.len > 0: p.relativeTo(nfmPath) else: ""),
                       isForm: isForm or nfmPath.len > 0, formType: formType,
                       ancestor: ancestor)
  p.units.add result

proc ancestorUnitOf*(p: Project, nfmPath: string): string =
  ## For the form file `nfmPath` that starts with `inherited`, the project unit
  ## whose form file it names as `ancestor`; "" otherwise.
  result = ""
  try:
    let root = parseFormText(readFile(nfmPath), nfmPath)
    if not root.inherited: return ""
    let target = normalizedPath(if root.ancestor.isAbsolute: root.ancestor
                                else: nfmPath.parentDir / root.ancestor)
    for u in p.units:
      if u.nfmPath.len > 0 and normalizedPath(p.nfmPathOf(u)) == target: return u.name
  except CatchableError: discard

proc formTypeOfNfm*(nfmPath: string): string =
  ## `object Form1: Form` -> "Form1" (`inherited Form2: Form2` -> "Form2"); ""
  ## when the file cannot be read.
  try: parseFormText(readFile(nfmPath), nfmPath).name
  except CatchableError: ""

proc descendantsOf*(p: Project, unitName: string): seq[string] =
  ## Units whose form inherits (directly or through others) from `unitName`'s.
  result = @[]
  var todo = @[unitName]
  while todo.len > 0:
    let a = todo.pop()
    for u in p.units:
      if u.ancestor == a and u.name notin result:
        result.add u.name
        todo.add u.name

proc hasInheritedObject(n: NfmNode, name: string): bool =
  for c in n.children:
    if (c.inherited and c.name == name) or c.hasInheritedObject(name): return true
  false

type
  LiveForm* = tuple[open: bool, nfm, code: string]
    ## What an open editor holds for a unit (saved or not); `nfm` is "" when it
    ## has no designer.
  DescendantLookup* = proc(unitName: string): LiveForm

proc descendantDependencies*(p: Project, unitName, component: string,
                             live: DescendantLookup = nil): tuple[users, unreadable: seq[string]] =
  ## The forms inheriting from `unitName`'s form that depend on its component
  ## `component`: they list it as an `inherited` object or use it in their code.
  ## An open descendant is read from its editor (`live`: unsaved text, pending
  ## form text and design changes first), else from disk. `unreadable` lists the
  ## ones that exist but whose form or code cannot be read, so the dependency
  ## cannot be ruled out.
  result = (users: @[], unreadable: @[])
  for d in p.descendantsOf(unitName):
    let u = p.units[p.findUnit(d)]
    var uses = false
    var unread = false
    let o = if live != nil: live(d) else: (false, "", "")
    try:
      if o.open and o.nfm.len > 0:
        uses = parseFormText(o.nfm, p.nfmPathOf(u)).hasInheritedObject(component)
      elif u.nfmPath.len > 0 and fileExists(p.nfmPathOf(u)):
        uses = parseFormText(readFile(p.nfmPathOf(u)), p.nfmPathOf(u)).hasInheritedObject(component)
    except CatchableError: unread = true
    try:
      if not uses:
        if o.open:
          uses = renameComponentRefs(o.code, component, component & "_", u.formType, u.name) != o.code
        elif fileExists(p.nimPathOf(u)):
          let src = readFile(p.nimPathOf(u))
          uses = renameComponentRefs(src, component, component & "_", u.formType, u.name) != src
    except CatchableError: unread = true
    if uses: result.users.add d
    elif unread: result.unreadable.add d

proc descendantsUsing*(p: Project, unitName, component: string,
                       live: DescendantLookup = nil): seq[string] =
  ## `descendantDependencies`' users alone.
  p.descendantDependencies(unitName, component, live).users

proc rootClassOf*(p: Project, u: ProjectUnit): string =
  ## The resolved NIF root class of `u` (`Form`, `Frame`, `DataModule`, ...),
  ## following inherited form files safely.
  result = ""
  if not u.isForm or u.nfmPath.len == 0: return ""
  var path = p.nfmPathOf(u)
  var seen: seq[string] = @[]
  while path.len > 0 and fileExists(path):
    let key = canonicalPath(path)
    if key in seen: return ""
    seen.add key
    var root: NfmNode = nil
    try:
      root = parseFormText(readFile(path), path)
    except CatchableError:
      return ""
    if not root.inherited or root.ancestor.len == 0:
      return root.className
    path = normalizedPath(if root.ancestor.isAbsolute: root.ancestor
                          else: path.parentDir / root.ancestor)

proc nfmFrameSources*(nfmText, nfmFile: string): seq[string] =
  ## Canonical paths of every `frameSource` referenced by `nfmText` (resolved
  ## relative to `nfmFile.parentDir` when not absolute).
  result = @[]
  if nfmText.len == 0: return
  let root = parseFormText(nfmText, nfmFile)
  let hostDir = nfmFile.parentDir
  for n in walk(root):
    if n.frameSource.len == 0: continue
    let raw = if n.frameSource.isAbsolute: n.frameSource else: hostDir / n.frameSource
    let key = canonicalPath(normalizedPath(raw))
    if key notin result: result.add key

proc frameHostDependencies*(p: Project, unitName, nfmPath: string,
                            live: DescendantLookup = nil):
    tuple[users, unreadable: seq[string]] =
  ## Forms/frames in the project that embed `nfmPath` via `frameSource`
  ## (matched by canonical path). Protect both open drafts and the last saved
  ## host, since users may discard a draft after deleting the source unit.
  result = (users: @[], unreadable: @[])
  if nfmPath.len == 0: return
  let targetKey = canonicalPath(nfmPath)
  for o in p.units:
    if o.name == unitName or not o.isForm or o.nfmPath.len == 0: continue
    let hostNfm = p.nfmPathOf(o)
    try:
      let lv = if live != nil: live(o.name) else: (false, "", "")
      if (lv.open and targetKey in nfmFrameSources(lv.nfm, hostNfm)) or
         (fileExists(hostNfm) and targetKey in nfmFrameSources(readFile(hostNfm), hostNfm)):
        result.users.add o.name
    except CatchableError:
      result.unreadable.add o.name

proc frameHostDependencies*(p: Project, unitName: string,
                            live: DescendantLookup = nil):
    tuple[users, unreadable: seq[string]] =
  ## Convenience overload resolving `unitName`'s `.nif`/`.nfm` path in `p`.
  let i = p.findUnit(unitName)
  if i < 0 or not p.units[i].isForm or p.units[i].nfmPath.len == 0:
    return (users: @[], unreadable: @[])
  if p.rootClassOf(p.units[i]) in ["Form", "DataModule"]:
    return (users: @[], unreadable: @[])
  p.frameHostDependencies(unitName, p.nfmPathOf(p.units[i]), live)

proc frameHostsOf*(p: Project, unitName: string,
                   live: DescendantLookup = nil): seq[string] =
  ## Units whose form embeds `unitName`'s form file via `frameSource`.
  p.frameHostDependencies(unitName, live).users

# --------------------------------------------------------------------- fonts

const FontExts = [".ttf", ".otf"]

func styleName(st: set[FontStyle]): string =
  if fsBold in st and fsItalic in st: "bolditalic"
  elif fsBold in st: "bold"
  elif fsItalic in st: "italic"
  else: "regular"

proc fontFamilies*(p: Project): seq[string] =
  ## The distinct families of the project's fonts, in the order they were added.
  result = @[]
  for f in p.fonts:
    if f.family notin result: result.add f.family

func styleIndex(style: string): int =
  case style
  of "bold": 1
  of "italic": 2
  of "bolditalic": 3
  else: 0

proc groupFonts(p: Project): seq[tuple[family: string, files: array[4, string]]] =
  result = @[]
  var byFam = initTable[string, int]()
  for f in p.fonts:
    var idx = byFam.getOrDefault(f.family, -1)
    if idx < 0:
      idx = result.len
      byFam[f.family] = idx
      result.add (f.family, ["", "", "", ""])
    result[idx].files[styleIndex(f.style)] = p.resolve(f.file)

proc registerFonts*(p: Project) =
  ## Registers the project's fonts in this process (the designer and the
  ## Object Inspector use them); missing files are skipped.
  for (fam, files) in p.groupFonts:
    var data: array[4, string] = ["", "", "", ""]
    for i, path in files:
      if path.len > 0 and fileExists(path):
        try: data[i] = readFile(path)
        except CatchableError: discard       # unreadable: like a missing one
    if data[0].len == 0:
      for d in data:
        if d.len > 0:
          data[0] = d
          break
    if data[0].len > 0:
      registerFontFamilyData(fam, data[0], data[1], data[2], data[3])

proc unregisterFonts*(p: Project) =
  ## Takes the project's font families out of this process again (project closed).
  for fam in p.fontFamilies: unregisterFontFamily(fam)

proc fontsBlockLines*(p: Project): seq[string] =
  ## The lines of the main file's `fonts` block: one `registerFontFamilyData`
  ## per family, the files read at compile time into constants (`staticRead`, so
  ## they travel inside the executable).
  if p.fonts.len == 0: return @[]
  result = @["import nimvcl/graphics/font"]
  let mainDir = p.mainPath.parentDir
  var calls: seq[string] = @[]
  for n, (fam, files) in p.groupFonts:
    var args: array[4, string] = ["", "", "", ""]
    for i, path in files:
      if path.len == 0: continue
      let cn = "projectFont" & $(n + 1) & ["Regular", "Bold", "Italic", "BoldItalic"][i]
      result.add "const " & cn & " = staticRead(" & escape(relPosix(path, mainDir)) & ")"
      args[i] = cn
    if args[0].len == 0:
      for a in args:
        if a.len > 0:
          args[0] = a
          break
    var call = "registerFontFamilyData(" & escape(fam) & ", " & args[0]
    for (nm, a) in [("bold", args[1]), ("italic", args[2]), ("boldItalic", args[3])]:
      if a.len > 0 and a != args[0]: call.add ", " & nm & " = " & a
    calls.add call & ")"
  result.add calls

proc addFontFile*(p: Project, path: string): ProjectFont =
  ## Copies a `.ttf` / `.otf` into `<project>/fonts/` and records it. The family
  ## name and the bold/italic flags come from the font file (the file name when it
  ## names no family). Adding the same file again returns the existing entry.
  ## Saving the project and updating the main file (`syncFontsBlock`) is up to the caller.
  let ext = path.splitFile.ext.toLowerAscii
  if ext notin FontExts: raise newException(ProjectError, "not a .ttf or .otf file: " & path)
  if not fileExists(path): raise newException(ProjectError, "no such file: " & path)
  let info = fontFileInfo(path)
  if info.family.len == 0:
    raise newException(ProjectError, path & " is not a usable font file")
  let dest = p.dir / "fonts" / path.extractFilename
  let rel = p.relativeTo(dest)
  let inPlace = fileExists(dest) and sameFile(path, dest)   # however it is spelled
  for f in p.fonts:
    if f.file == rel and fileExists(dest) and (inPlace or readFile(path) == readFile(dest)):
      return f
  if fileExists(dest) and not inPlace:
    raise newException(ProjectError, rel & " already exists in the project")
  let style = styleName(info.style)
  for f in p.fonts:
    if f.file != rel and f.family == info.family and f.style == style:
      raise newException(ProjectError, "the project already has " & info.family & " (" & style &
                         ") in " & f.file & "; remove it first to use " & path.extractFilename)
  createDir p.dir / "fonts"
  if not inPlace:
    # published as a new file only: a copy someone else made at this name meanwhile
    # is never replaced, and the bytes written are what a rollback may remove again
    let bytes = readFile(path)
    if not writeFileAtomicNew(dest, bytes):
      raise newException(ProjectError, rel & " already exists in the project")
    p.outputs[dest] = bytes
  result = ProjectFont(file: rel, family: info.family, style: style)
  p.fonts = p.fonts.filterIt(it.file != rel)
  p.fonts.add result

proc deleteFontFile*(p: Project, f: ProjectFont) =
  ## Deletes the file of a font that was taken out of the project, from
  ## `<project>/fonts/` (a file elsewhere is left alone, and so is one another
  ## entry still uses); the folder goes when it is empty.
  if p.fonts.anyIt(it.file == f.file): return
  let path = p.resolve(f.file)
  let folder = p.dir / "fonts"
  # Only a real folder the project owns: a link (or junction) to a shared font
  # library, a folder that resolves elsewhere, or a manifest entry that names
  # something other than a font only loses its registration.
  if path.parentDir == normalizedPath(folder) and fileExists(path) and
     path.splitFile.ext.toLowerAscii in FontExts and
     dirExists(folder) and not symlinkExists(folder) and
     canonicalPath(folder) == canonicalPath(p.dir) / "fonts":
    removeFile path
    try:
      var left = false
      for _ in walkDir(folder): left = true
      if not left: removeDir folder
    except OSError: discard

proc removeFont*(p: Project, file: string, deleteFile = true): ProjectFont =
  ## Takes the font (named by its `file`, as in `p.fonts`) out of the project and
  ## deletes its file (see `deleteFontFile`); with `deleteFile` false the file
  ## stays for the caller to delete once the project and the main file are saved.
  ## Saving the project and updating the main file (`syncFontsBlock`) is up to the caller.
  let key = toPosixPath(file)
  var i = -1
  for k, f in p.fonts:
    if f.file == key: i = k
  if i < 0: raise newException(ProjectError, "no font " & file & " in the project")
  result = p.fonts[i]
  p.fonts.delete i
  if deleteFile: p.deleteFontFile result

# ------------------------------------------------------------------ main file

proc refreshFolderFiles*(p: Project, keepUnits: openArray[string] = []) =
  ## Rescans a folder-backed workspace and refreshes `p.folderIndex` and
  ## `p.units`, keeping lazily registered non-`.nim` files that remain inside
  ## the workspace root, preserving form metadata on existing units, and
  ## keeping any unit records named in `keepUnits` (e.g. open dirty editors
  ## whose files disappeared on disk).
  if not p.isFolder(): return
  let idx = scanFolder(p.rootDir, p.allProfileIgnoredDirs())
  p.folderIndex = idx
  var prevUnits = initTable[string, ProjectUnit]()
  for u in p.units:
    prevUnits[u.name] = u
  var nextUnits: seq[ProjectUnit] = @[]
  var seen = initHashSet[string]()
  for rel in idx.nimFiles:
    let prev = prevUnits.getOrDefault(rel)
    # an open editor still answers for a form file that is gone
    if prev.isForm and (rel in keepUnits or fileExists(p.nfmPathOf(prev))):
      nextUnits.add prev
    else:
      nextUnits.add ProjectUnit(name: rel, nimPath: rel)
    seen.incl rel
  for u in p.units:
    if u.name in seen or u.nimPath in seen: continue
    if u.name in keepUnits:
      nextUnits.add u
      seen.incl u.name
      continue
    if isNimFilePath(u.nimPath): continue
    if resolveContainedPath(p.rootDir, u.nimPath).len > 0:
      nextUnits.add u
      seen.incl u.nimPath
  p.units = nextUnits

proc openFolderProject*(dir: string): Project =
  ## Opens an existing directory as a folder-backed `Project` without writing
  ## any files into the workspace. Raises `ProjectError` when `dir` does not
  ## exist or is not a directory.
  if dir.len == 0 or not dirExists(dir):
    raise newException(ProjectError, "Folder does not exist: " & dir)
  let root = canonicalPath(dir)
  if not dirExists(root):
    raise newException(ProjectError, "Folder does not exist: " & dir)
  let tail = root.splitPath.tail
  let projectName = if tail.len > 0: tail else: root
  result = Project(
    kind: pkFolder,
    rootDir: root,
    filePath: "",
    name: projectName,
    mainFile: "",
    outputDir: "build",
    autoImports: false,
    importAll: false
  )
  result.refreshFolderFiles()

proc registerFolderFile*(p: Project, path: string): ProjectUnit =
  ## Lazily registers an in-root file (such as a non-`.nim` text file) as a
  ## `ProjectUnit` in a folder project. Returns the existing unit if already
  ## registered. Raises `ProjectError` if `path` is outside the workspace or missing.
  if not p.isFolder():
    raise newException(ProjectError, "registerFolderFile requires a folder project")
  let resolved = resolveContainedPath(p.rootDir, path)
  if resolved.len == 0:
    raise newException(ProjectError, "File is outside the workspace or does not exist: " & path)
  let rel = normalizeRelPath(relPosix(resolved, p.rootDir))
  let existing = p.findUnit(rel)
  if existing >= 0:
    return p.units[existing]
  for u in p.units:
    if normalizeRelPath(u.nimPath) == rel:
      return u
  result = ProjectUnit(name: rel, nimPath: rel)
  p.units.add result

proc resolveFolderMain*(p: Project, overridePath = "",
                        activeFile = ""): MainFileResolution =
  ## Resolves the main `.nim` target for a folder-backed project without
  ## mutating project state. For manifest projects, returns the configured
  ## main file with `msUser` (or `msNone` when empty).
  if not p.isFolder():
    return MainFileResolution(
      relativePath: p.mainFile,
      source: if p.hasMainFile(): msUser else: msNone
    )
  folderproject.resolveFolderMain(p.rootDir, overridePath, activeFile)

proc applyResolvedMain*(p: Project, res: MainFileResolution) =
  ## Applies a `MainFileResolution` to a folder-backed project.
  if not p.isFolder(): return
  p.mainFile = res.relativePath
  p.mainFileSource = res.source

proc editMain(p: Project, change: proc(src: string): string): bool =
  ## Applies `change` to the main file; true when the file changed.
  if p.isFolder() or not p.hasMainFile(): return false
  let f = p.mainPath()
  if not fileExists(f): return false
  let src = readFile(f)
  let res = change(src)
  if res == src: return false
  writeFileAtomic(f, res)
  p.outputs[f] = res                 # exactly what was published, not read back
  true

proc importPath*(p: Project, u: ProjectUnit, fromDir: string): string =
  ## What `import` says to reach the unit from a file in `fromDir`: its name when
  ## it is in that folder, else the path relative to it (`sub/foo`, `../x/foo`).
  relPosix(p.nimPathOf(u).changeFileExt(""), fromDir)

proc classesOf(p: Project, u: ProjectUnit): seq[tuple[name, parent: string]] =
  ## The classes the unit declares or registers, with what they are of (cached
  ## until the file changes).
  let path = p.nimPathOf(u)
  result = @[]
  try:
    let fi = getFileInfo(path)
    if p.classScan.hasKey(path):
      let c = p.classScan[path]
      if c.size == fi.size and c.mtime == fi.lastWriteTime: return c.classes
    let found = declaredClassParents(readFile(path))
    p.classScan[path] = ClassScan(size: fi.size, mtime: fi.lastWriteTime, classes: found)
    result = found
  except CatchableError: discard

proc classParents*(p: Project): Table[string, string] =
  ## Every class the units of the project declare or register, with its parent
  ## (see `declaredClassParents`). The first unit that says one wins.
  result = initTable[string, string]()
  for u in p.units:
    for c in p.classesOf(u):
      if result.getOrDefault(c.name).len == 0: result[c.name] = c.parent

proc isFrame*(p: Project, u: ProjectUnit): bool =
  ## True when `u` is a form unit whose NIF root class is `Frame`
  ## (directly or through inherited form files).
  p.rootClassOf(u) == "Frame"

proc isDataModule*(p: Project, u: ProjectUnit): bool =
  ## True when `u` is a form unit whose NIF root class is `DataModule`
  ## (directly or through inherited form files).
  p.rootClassOf(u) == "DataModule"

proc userClassImports*(p: Project, forUnit = ""): seq[(string, string)] =
  ## (class, module to import) for the component classes that are not nimvcl's
  ## and that the form of unit `forUnit` may use: the `classImports` of the
  ## project, then the classes the other units of the project declare
  ## (`Badge* = ref object of Panel`) or register (`registerClass(Badge, ...)`),
  ## and the form types of Frame units, each with the import path from the
  ## folder of `forUnit` (its name when the unit is beside it, else `sub/foo`,
  ## `../x/foo`). A unit does not import itself.
  result = p.classImports
  let k = p.findUnit(forUnit)
  let fromDir = if k >= 0: p.nimPathOf(p.units[k]).parentDir else: p.mainPath.parentDir
  for u in p.units:
    if u.name == forUnit: continue
    for c in p.classesOf(u):
      if result.allIt(it[0] != c.name): result.add (c.name, p.importPath(u, fromDir))
    if p.isFrame(u) and u.formType.len > 0 and result.allIt(it[0] != u.formType):
      result.add (u.formType, p.importPath(u, fromDir))

proc addToMain*(p: Project, u: ProjectUnit): bool {.discardable.} =
  ## Adds `import <unit>` to the main file and, for a form (not a frame), its
  ## create line (only between the `nimrad:` markers, see `mainfile`). True when
  ## the file changed; false when it is missing or has no markers.
  let ft = if u.isForm and not p.isFrame(u): u.formType else: ""
  let imp = p.importPath(u, p.mainPath.parentDir)
  p.editMain(proc(src: string): string = mainfile.addUnit(src, imp, ft))

proc removeFromMain*(p: Project, u: ProjectUnit): bool {.discardable.} =
  ## The reverse of `addToMain`.
  let ft = if u.isForm and not p.isFrame(u): u.formType else: ""
  let imp = p.importPath(u, p.mainPath.parentDir)
  p.editMain(proc(src: string): string = mainfile.removeUnit(src, imp, ft))

proc syncFontsBlock*(p: Project): bool {.discardable.} =
  ## Rewrites the main file's `fonts` block from `p.fonts` (see `fontsBlockLines`).
  ## True when the file changed; false when it is missing or has no markers.
  let lines = p.fontsBlockLines
  p.editMain(proc(src: string): string = mainfile.setFonts(src, lines))

proc isMainForm*(p: Project, u: ProjectUnit): bool =
  ## Whether the unit's form is the one the main program shows.
  u.isForm and not p.isFrame(u) and not p.isDataModule(u) and fileExists(p.mainPath) and
    mainfile.isMainForm(readFile(p.mainPath), u.formType)

proc inheritorsOf*(p: Project, name: string): seq[string] =
  ## The units whose form inherits directly from `name`'s form.
  p.units.filterIt(it.ancestor == name).mapIt(it.name)

proc removeUnit*(p: Project, name: string, deleteFiles = false,
                 live: DescendantLookup = nil) =
  ## Drops the unit from the project (and its import and create line from the
  ## main file, see `removeFromMain`); with `deleteFiles` its files go too.
  let i = p.findUnit(name)
  if i < 0: raise newException(ProjectError, "no unit " & name)
  let u = p.units[i]
  if p.isMainForm(u):
    raise newException(ProjectError, "the form of unit " & name & " is the program's main form; " &
                       "it cannot be removed")
  let kids = p.inheritorsOf(name)
  if kids.len > 0:
    raise newException(ProjectError, "unit " & name & " is the ancestor of " &
                       kids.join(", ") & "; remove those forms first")
  let (hosts, unreadableHosts) = p.frameHostDependencies(name, live)
  if hosts.len > 0:
    raise newException(ProjectError, "unit " & name & " is used as a linked frame by " &
                       hosts.join(", ") & "; remove those frame instances first")
  if unreadableHosts.len > 0:
    raise newException(ProjectError, "cannot verify whether unit " & name &
                       " is used as a linked frame by " & unreadableHosts.join(", ") &
                       " (unreadable form file)")
  let unitsBefore = p.units
  p.units.delete i
  try: p.removeFromMain(u)
  except CatchableError:
    p.units = unitsBefore             # the main file was not written: the unit stays
    raise
  if deleteFiles:
    for f in [p.nimPathOf(u), p.nfmPathOf(u)]:
      if f.len > 0 and fileExists(f): removeFile f

proc sourceFiles*(p: Project): seq[string] =
  ## The program file and every unit's `.nim`.
  if p.isFolder():
    result = @[]
    var seen = initHashSet[string]()
    if p.hasMainFile():
      let mp = p.mainPath()
      if mp.len > 0 and isNimFilePath(mp):
        seen.incl fileKey(mp)
        result.add mp
    for u in p.units:
      if u.nimPath.len == 0 or not isNimFilePath(u.nimPath): continue
      let np = p.nimPathOf(u)
      let key = fileKey(np)
      if not seen.containsOrIncl(key):
        result.add np
    return
  result = @[p.mainPath()]
  for u in p.units: result.add p.nimPathOf(u)

type Undo* = seq[proc() {.closure.}]
  ## What puts back the steps of a multi-file operation already done (run last to first).

proc rollback*(undo: Undo): seq[string] {.discardable.} =
  ## Puts the steps back, last to first. Gives what could not be put back (one
  ## message each); the callers report it with `failedAndRolledBack`.
  result = @[]
  for i in countdown(undo.high, 0):
    try: undo[i]()
    except CatchableError as e: result.add e.msg

proc failedAndRolledBack*(e: ref CatchableError, undone: seq[string]) {.noreturn.} =
  ## Re-raises `e` after a rollback; what could not be put back is named in the message.
  if undone.len == 0: raise e
  raise newException(ProjectError, e.msg & "\nCould not put back: " & undone.join("; "))

type ProjectSnapshot* = object
  ## What a multi-step project change must be able to return to: the content of
  ## the named files (or that they were not there), the `.nimproj` as it was on
  ## disk, and the units.
  files: seq[tuple[path: string, existed: bool, content: string]]
  units: seq[ProjectUnit]
  fonts: seq[ProjectFont]
  project: tuple[exists: bool, text: string]
  savedBytes, savedModel: string

proc takeSnapshot*(p: Project, paths: openArray[string]): ProjectSnapshot =
  ## Also starts the record of what the change writes (`recordWrite`): a file
  ## the change did not write is never put back by `restore`.
  result = ProjectSnapshot(units: p.units, fonts: p.fonts,
                           project: p.diskProject, savedBytes: p.savedBytes,
                           savedModel: p.savedModel)
  for f in paths:
    let ex = fileExists(f)
    result.files.add (f, ex, if ex: readFile(f) else: "")
  p.outputs.clear()

proc recordWrite*(p: Project, path, content: string) =
  ## A write of the change itself, right after it succeeded (the project's own
  ## edits of the main file and of the imports do this): `content` is the exact
  ## output. `restore` puts a file back only while it still holds that output.
  p.outputs[path] = content

proc removeOwnWrite*(p: Project, path: string): string =
  ## Takes a file the change made (`recordWrite`) away again, but only while it
  ## still holds exactly that output. "" when it is gone or was never written by
  ## the change (nothing is touched then), else why it was kept or not removed.
  result = ""
  if path notin p.outputs or not fileExists(path): return ""
  if not fileHolds(path, p.outputs[path]):
    return path.extractFilename & ": changed since it was made; the newer file was kept"
  try: removeFile path
  except CatchableError as e: return path.extractFilename & ": " & e.msg

proc restore*(s: ProjectSnapshot, p: Project, created: openArray[string] = []): seq[string] =
  ## Puts the files, the `.nimproj` and the units back; `created` are files the
  ## change made that did not exist. Only a file the change wrote (`recordWrite`)
  ## is put back, and only while it still holds exactly that output (checked right
  ## before the replacement): a file someone else saved meanwhile is kept and
  ## named in the result, as is anything else that could not be put back.
  result = @[]
  for f in created:
    let failure = p.removeOwnWrite(f)
    if failure.len > 0: result.add failure
  for (file, ex, content) in s.files:
    let f = file                               # a copy: the guard below captures it
    try:
      if f notin p.outputs: continue           # the change never wrote it
      let output = p.outputs[f]
      let name = f.extractFilename
      if not fileHolds(f, output):
        if ex and fileHolds(f, content): continue   # already as it was
        result.add name & ": changed since the project was updated; the newer file was kept"
        continue
      if ex:
        writeFileAtomicGuarded(f, content, proc(): string =
          if fileHolds(f, output): "" else: name & ": changed since the project was updated; the newer file was kept")
      else: removeFile f
    except CatchableError as e: result.add f.extractFilename & ": " & e.msg
  p.outputs.clear()
  if not p.isFolder() and p.filePath.len > 0:
    try:
      let now = p.diskProject
      if now != s.project and now.text == p.savedBytes:     # only what this change wrote
        if s.project.exists:
          let path = p.filePath
          writeFileAtomicGuarded(path, s.project.text, proc(): string =
            if fileHolds(path, now.text): ""
            else: "changed since the project was updated; the newer file was kept")
        elif fileExists(p.filePath): removeFile p.filePath
    except CatchableError as e: result.add p.filePath.extractFilename & ": " & e.msg
  p.units = s.units
  p.fonts = s.fonts
  p.savedBytes = s.savedBytes
  p.savedModel = s.savedModel

proc writeTracked*(undo: var Undo, path, content: string) =
  ## Writes the file; `undo` can put the old content back.
  let existed = fileExists(path)
  let old = if existed: readFile(path) else: ""
  writeFileAtomic(path, content)
  undo.add proc() =
    # only our own output is put back: a file someone else saved since stays
    let name = path.extractFilename
    if existed:
      writeFileAtomicGuarded(path, old, proc(): string =
        if fileHolds(path, content): "" else: name & " changed since it was written; the newer file was kept")
    elif fileHolds(path, content): removeFile path
    else: raise newException(IOError, name & " changed since it was written; the newer file was kept")

proc moveTracked*(undo: var Undo, src, dst: string) =
  moveFile(src, dst)
  undo.add proc() = moveFile(dst, src)

proc renameAlias(undo: var Undo, src, dst: string) =
  ## `moveTracked` for `dst` naming the same file as `src`: through a temporary
  ## name, as moving a file onto itself keeps the old spelling.
  let tmp = src & ".renaming"
  if fileExists(tmp): raise newException(ProjectError, tmp & " already exists")
  undo.moveTracked(src, tmp)
  # still there: another file (a hard link), not the same name in another case
  if fileExists(dst): raise newException(ProjectError, dst & " already exists")
  undo.moveTracked(tmp, dst)

proc removeTracked*(undo: var Undo, path: string) =
  ## Registers the removal of a file this operation made (without having tracked its write).
  undo.add proc() = removeFile path

proc mkdirTracked*(undo: var Undo, dir: string) =
  ## Creates `dir` if it is not there; `undo` removes it again when it is empty.
  if dirExists(dir): return
  createDir dir
  undo.add proc() =
    for _ in walkDir(dir): return
    removeDir dir

proc isAlias(caseOnly: bool, old, new: string): bool =
  caseOnly and old.len > 0 and fileExists(old) and fileExists(new) and sameFile(old, new)

proc renameUnit*(p: Project, oldName, newName: string) =
  ## Renames the unit and its files (same folder), then updates the `import` in
  ## the main file and the other units, and the form file path of its `loadForm`.
  ## The form type is not renamed. The `.nimproj` is saved with it. All or
  ## nothing: when a file (the `.nimproj` too) cannot be written, the ones
  ## already changed are put back and the units are as before.
  if not validName(newName): raise newException(ProjectError, "bad unit name " & newName)
  let i = p.findUnit(oldName)
  if i < 0: raise newException(ProjectError, "no unit " & oldName)
  if newName == oldName: raise p.taken(i, newName)
  p.reserveProgramName(newName)
  let clash = p.styleClash(newName, ignore = i)
  if clash >= 0: raise p.taken(clash, newName)
  var u = p.units[i]
  let oldNim = p.nimPathOf(u)
  let oldNfm = p.nfmPathOf(u)
  let newNim = oldNim.parentDir / newName & ".nim"
  let newNfm = if oldNfm.len > 0: oldNfm.parentDir / newName & oldNfm.splitFile.ext else: ""
  if isNfmFile(oldNfm) or p.inheritorsOf(oldName).anyIt(isNfmFile(p.nfmPathOf(p.units[p.findUnit(it)]))):
    raise newException(ProjectError, "a .nfm form file cannot be renamed; use Project > Convert Forms " &
                       "to NIF first")
  # a change of case only: where file names ignore case the new name is the old file
  let caseOnly = cmpIgnoreCase(oldName, newName) == 0
  for (old, f) in [(oldNim, newNim), (oldNfm, newNfm)]:
    if f.len > 0 and fileExists(f) and not isAlias(caseOnly, old, f):
      raise newException(ProjectError, f & " already exists")
  # the new contents first, in memory: a file that cannot be read stops us before any change
  var rewrites: seq[(string, string)] = @[]            # (file to write, content)
  for f in p.sourceFiles:
    if not fileExists(f): continue
    let src = readFile(f)
    # imported as `sub/old` from a file in another folder
    let via = relPosix(oldNim.parentDir, f.parentDir)
    var res = renameImport(src, oldName, newName, if via == ".": "" else: via)
    if f == oldNim and oldNfm.len > 0:
      res = renameLoadFormPath(res, oldNfm.extractFilename, newNfm.extractFilename)
    let target = if f == oldNim: newNim else: f
    if res != src or f == oldNim: rewrites.add((target, res))
  var kids: seq[int] = @[]
  if newNfm.len > 0:
    # forms that inherit from this one name its file: `(ancestor "unit1.nif")`
    for k in 0 ..< p.units.len:
      if p.units[k].ancestor != oldName: continue
      kids.add k
      let kidNfm = p.nfmPathOf(p.units[k])
      if kidNfm.len > 0 and fileExists(kidNfm):
        let root = parseFormText(readFile(kidNfm), kidNfm)
        if root.inherited:
          root.ancestor = relPosix(newNfm, kidNfm.parentDir)
          rewrites.add((kidNfm, writeNifForm(root)))
    if p.isFrame(u):
      let oldKey = canonicalPath(oldNfm)
      for k in 0 ..< p.units.len:
        if k == i or not p.units[k].isForm or p.units[k].nfmPath.len == 0: continue
        let hostNfm = p.nfmPathOf(p.units[k])
        if not fileExists(hostNfm): continue
        var root: NfmNode = nil
        try: root = parseFormText(readFile(hostNfm), hostNfm)
        except CatchableError: continue
        var changed = false
        for n in walk(root):
          if n.frameSource.len == 0: continue
          let refPath = normalizedPath(hostNfm.parentDir / n.frameSource)
          if canonicalPath(refPath) == oldKey:
            n.frameSource = relPosix(newNfm, hostNfm.parentDir)
            changed = true
        if changed:
          rewrites.add((hostNfm, writeNifForm(root)))
  let unitsBefore = p.units
  var undo: Undo = @[]
  try:
    for (old, new) in [(oldNim, newNim), (oldNfm, newNfm)]:
      if old.len == 0 or not fileExists(old): continue
      if isAlias(caseOnly, old, new): undo.renameAlias(old, new)
      else: undo.moveTracked(old, new)
    for (f, content) in rewrites:
      undo.writeTracked(f, content)
    u.name = newName
    u.nimPath = p.relativeTo(newNim)
    if newNfm.len > 0: u.nfmPath = p.relativeTo(newNfm)
    p.units[i] = u
    for k in kids: p.units[k].ancestor = newName
    # the `.nimproj` names the new files: written last, so a failure leaves
    # the disk, the project file and the units in memory as they were
    p.save()
  except CatchableError as e:
    p.units = unitsBefore
    failedAndRolledBack(e, rollback undo)

proc renameProject*(p: Project, newName: string,
                    prepare: proc(newProj: string) {.closure.} = nil) =
  ## Renames the project: the `.nimproj` and, when it is named after the
  ## project, the main file move to the new name (same folder). Units are not
  ## touched; the program is built under the new name. All or nothing.
  ## `prepare` is called with the new `.nimproj` once the rename is known to
  ## be possible, before anything changes; raising from it stops the rename.
  if not validName(newName): raise newException(ProjectError, "bad project name " & newName)
  if newName == p.name: return
  let clash = p.styleClash(newName)
  if clash >= 0: raise p.taken(clash, newName)
  let newProj = p.dir / newName & ProjectExt
  let renameMain = p.mainFile == p.name & ".nim"
  let newMain = p.dir / newName & ".nim"
  let caseOnly = cmpIgnoreCase(p.name, newName) == 0
  let projAlias = isAlias(caseOnly, p.filePath, newProj)
  if fileExists(newProj) and not projAlias:
    raise newException(ProjectError, newProj & " already exists")
  if renameMain and fileExists(newMain) and not isAlias(caseOnly, p.mainPath, newMain):
    raise newException(ProjectError, newMain & " already exists")
  if p.projectChangedOnDisk:
    raise newException(ProjectConflict, "Project changed on disk. Reopen it before renaming.")
  if prepare != nil: prepare(newProj)
  let oldBytes = p.savedBytes
  let oldAlias = p.mainAlias
  let (oldProj, oldName, oldMainFile) = (p.filePath, p.name, p.mainFile)
  var undo: Undo = @[]
  try:
    if renameMain:
      if fileExists(p.mainPath):
        if isAlias(caseOnly, p.mainPath, newMain): undo.renameAlias(p.mainPath, newMain)
        else: undo.moveTracked(p.mainPath, newMain)
      p.mainFile = newName & ".nim"
    if projAlias:
      undo.renameAlias(oldProj, newProj)
    p.name = newName
    p.mainAlias = ""
    p.filePath = newProj
    if not projAlias: p.savedBytes = ""
    p.save()                                  # the new file exists before the old one goes
  except CatchableError as e:
    p.name = oldName
    p.mainAlias = oldAlias
    p.filePath = oldProj
    p.savedBytes = oldBytes
    p.mainFile = oldMainFile
    # Atomic save leaves no partial file. A new target may belong to another writer.
    failedAndRolledBack(e, rollback undo)
  p.unitNameWarning = ""
  if fileExists(oldProj) and not (fileExists(newProj) and sameFile(oldProj, newProj)):
    try: removeFile oldProj
    except OSError: discard      # renamed already: a leftover file is no failure

proc nextFormNumber(p: Project): int =
  result = 1
  while true:
    let key = styleKey("unit" & $result)
    let formKey = styleKey("Form" & $result)
    let frameKey = styleKey("Frame" & $result)
    let dmKey = styleKey("DataModule" & $result)
    var used = p.name.styleKey == key
    for u in p.units:
      let ft = u.formType.styleKey
      if u.name.styleKey == key or ft == formKey or ft == frameKey or ft == dmKey: used = true
    if not used and not fileExists(p.dir / ("unit" & $result & ".nim")) and
         not fileExists(p.dir / ("unit" & $result & NifExt)): return
    inc result

proc importModeOf(p: Project, src: string): string =
  ## A freshly generated file in the project's import mode (see `importAll`).
  if p.importAll: setImportAll(src, true) else: src

proc unitAndForm(p: Project, name: string, prefix = "Form",
                 kindLabel = "form"): tuple[unit, form: string] =
  ## The unit and form/frame/data module type names of a new unit: the next
  ## `unitN` / `<prefix>N`, or `name` and its capitalised form. Raises
  ## `ProjectError` when the name is bad, the unit or its files exist, or the
  ## type name is a unit's already.
  var unit = name
  var form: string
  if unit.len == 0:
    let n = p.nextFormNumber
    unit = "unit" & $n
    form = prefix & $n
  else:
    if not validName(unit): raise newException(ProjectError, "bad unit name " & unit)
    form = unit.capitalizeAscii
    if form == unit: form &= prefix
    if form.moduleOf.len > 0 or classByName(form) != nil:
      raise newException(ProjectError, "the " & kindLabel &
                         " type " & form & " would hide the nimvcl class " &
                         form & "; choose another unit name")
  p.reserveProgramName(unit)
  let clash = p.styleClash(unit)
  if clash >= 0: raise p.taken(clash, unit)
  if fileExists(p.dir / unit & ".nim") or fileExists(p.dir / unit & NifExt):
    raise newException(ProjectError, "unit " & unit & " already exists")
  for u in p.units:
    if u.formType == form:
      raise newException(ProjectError, "the form type " & form & " is already the form of " &
                         u.name & "; choose another unit name")
  (unit, form)

proc createFormUnit(p: Project, unit, form, ancestor, nimSrc, formSrc: string): ProjectUnit =
  ## `formSrc` is the NIF text of the new form.
  result = ProjectUnit()
  var undo: Undo = @[]
  try:
    let formPath = p.dir / unit & NifExt
    let nimPath = p.dir / unit & ".nim"
    undo.writeTracked(nimPath, nimSrc)
    p.recordWrite(nimPath, nimSrc)
    undo.writeTracked(formPath, formSrc)
    p.recordWrite(formPath, formSrc)
    result = p.addUnit(unit, unit & ".nim", unit & NifExt, true, form, ancestor)
    p.addToMain(result)
  except CatchableError as e:
    p.units.keepItIf(it.name != unit)
    failedAndRolledBack(e, rollback undo)

proc newFormUnit*(p: Project, name = ""): ProjectUnit =
  ## Adds `unitN.nim` / `unitN.nif` (form `FormN`) and registers it; `name` chooses another unit name (the form type is
  ## then its capitalised form). The main file imports it and creates the form
  ## (`addToMain`).
  let (unit, form) = p.unitAndForm(name)
  let vars = {"unit": unit, "form": form, "formFile": unit & NifExt}
  p.createFormUnit(unit, form, "", p.importModeOf expand(tmplUnit, vars), expand(tmplForm, vars))

proc newFrameUnit*(p: Project, name = ""): ProjectUnit =
  ## Adds `unitN.nim` / `unitN.nif` (frame `FrameN`, NIF root class `Frame`)
  ## and registers it; `name` chooses another unit name (the frame type is
  ## then its capitalised form). The main file imports it as an ordinary module
  ## without creating a top-level instance (`addToMain`).
  let (unit, form) = p.unitAndForm(name, prefix = "Frame", kindLabel = "frame")
  let vars = {"unit": unit, "form": form, "formFile": unit & NifExt}
  let formSrc = expand(tmplFrame, vars)
  let nimSrc = p.importModeOf(syncFromNfm(expand(tmplUnit, vars), formSrc, p.dir))
  p.createFormUnit(unit, form, "", nimSrc, formSrc)

proc newDataModuleUnit*(p: Project, name = ""): ProjectUnit =
  ## Adds `unitN.nim` / `unitN.nif` (`DataModuleN`, NIF root class `DataModule`)
  ## and registers it; the main file imports it and creates the shared instance.
  let (unit, form) = p.unitAndForm(name, prefix = "DataModule", kindLabel = "data module")
  let vars = {"unit": unit, "form": form, "formFile": unit & NifExt}
  let formSrc = expand(tmplDataModule, vars)
  let nimSrc = p.importModeOf(syncFromNfm(expand(tmplUnit, vars), formSrc, p.dir))
  p.createFormUnit(unit, form, "", nimSrc, formSrc)

proc formUnits*(p: Project): seq[ProjectUnit] =
  ## The form units (what File > New Inherited Form offers as ancestors).
  ## Frame and DataModule units are excluded.
  result = @[]
  for u in p.units:
    if u.isForm and u.formType.len > 0 and u.nfmPath.len > 0 and
       not p.isFrame(u) and not p.isDataModule(u):
      result.add u

when not defined(nimradNoAi):
  proc newUnitText*(p: Project, unit: string): tuple[form, code, nif: string] =
    ## The files of a new form unit, not written. Raises `ProjectError` like `newFormUnit`.
    let (name, form) = p.unitAndForm(unit)
    let vars = {"unit": name, "form": form, "formFile": name & NifExt}
    result = (form, p.importModeOf expand(tmplUnit, vars), expand(tmplForm, vars))

  proc textWithUnits*(p: Project, added: openArray[ProjectUnit]): string =
    ## The project file with these units, checked like `addUnit`. Changes nothing.
    let units = p.units
    defer: p.units = units
    for u in added: discard p.addUnit(u.name, u.nimPath, u.nfmPath, u.isForm, u.formType)
    result = p.toJson.pretty & "\n"

  func savedText*(p: Project): string = p.savedBytes

  proc takeUnits*(p: Project, changed: openArray[ProjectUnit], text: string, present: bool) =
    ## Follow a project file that a change set wrote. Other unsaved options stay unsaved.
    let modified = p.projectModified()
    for u in changed:
      let i = p.findUnit(u.name)
      if present and i < 0: p.units.add(u)
      elif not present and i >= 0: p.units.delete(i)
    p.savedBytes = text
    p.savedModel = if modified: "" else: p.toJson.pretty & "\n"

proc frameUnits*(p: Project): seq[ProjectUnit] =
  ## The reusable Frame units of the project (what Insert Frame offers).
  result = @[]
  for u in p.units:
    if u.isForm and u.formType.len > 0 and u.nfmPath.len > 0 and p.isFrame(u):
      result.add u

proc dataModuleUnits*(p: Project): seq[ProjectUnit] =
  ## The non-visual DataModule units of the project.
  result = @[]
  for u in p.units:
    if u.isForm and u.formType.len > 0 and u.nfmPath.len > 0 and p.isDataModule(u):
      result.add u

proc newInheritedFormUnit*(p: Project, ancestorUnit: string, name = ""): ProjectUnit =
  ## Adds a form unit that inherits from the form of `ancestorUnit`
  ## (`unitN.nim` / `unitN.nif`, form `FormN`), registers it
  ## and puts it in the main file. The form file is only `inherited FormN: FormN`
  ## and the ancestor's file name; the `.nim` imports the ancestor unit and runs `loadForm`.
  let ancIdx = p.findUnit(ancestorUnit)
  if ancIdx < 0: raise newException(ProjectError, "no unit " & ancestorUnit)
  let anc = p.units[ancIdx]
  if not anc.isForm or anc.formType.len == 0 or anc.nfmPath.len == 0:
    raise newException(ProjectError, "unit " & ancestorUnit & " is not a form")
  if p.isFrame(anc):
    raise newException(ProjectError, "unit " & ancestorUnit & " is a frame; a form cannot inherit from a frame")
  if p.isDataModule(anc):
    raise newException(ProjectError, "unit " & ancestorUnit & " is a data module; a form cannot inherit from a data module")
  if not fileExists(p.nfmPathOf(anc)):
    raise newException(ProjectError, "the form file of " & ancestorUnit & " is missing")
  let (unit, form) = p.unitAndForm(name)
  if isNfmFile(p.nfmPathOf(anc)):
    raise newException(ProjectError, "the form file of " & ancestorUnit & " is a retired .nfm file; " &
                       "use Project > Convert Forms to NIF first")
  let rel = relPosix(p.nfmPathOf(anc), p.dir)
  p.createFormUnit(unit, form, anc.name,
    p.importModeOf expand(tmplInhNim, {"unit": unit, "form": form, "ancestor": anc.name,
                                       "ancestorImport": p.importPath(anc, p.dir),
                                       "ancestorForm": anc.formType,
                                       "formFile": unit & NifExt,
                                       "ancestorFile": p.nfmPathOf(anc).extractFilename}),
    expand(tmplInhForm, {"form": form, "ancestorPath": rel}))

proc newApplicationProject*(dir, name: string, nimvclPath = ""): Project =
  ## Creates `dir` (if needed) with `<name>.nimproj`, `<name>.nim`, a first
  ## form unit (`unit1.nim` / `unit1.nif`) and a `nim.cfg`, and saves the project.
  ## All or nothing: after a failure the files (and the folder, when it was
  ## created here) are gone again, so the same call can be repeated.
  if not validName(name): raise newException(ProjectError, "bad project name " & name)
  if name.styleKey == "unit1".styleKey: raise newException(ProjectError, "project name clashes with unit1")
  let d = canonicalPath(dir)
  for f in [name & ProjectExt, name & ".nim", "nim.cfg", "unit1.nim", "unit1.nif"]:
    if fileExists(d / f):
      raise newException(ProjectError, d / f & " already exists; choose an empty folder")
  result = nil
  var undo: Undo = @[]
  try:
    undo.mkdirTracked absolutePath(dir)
    result = Project(filePath: d / name & ProjectExt, name: name,
                     mainFile: name & ".nim", outputDir: "build", nimvclPath: nimvclPath)
    let src = result.nimvclSrc
    let cfgPath = if src.len == 0: "../nimvcl/src" else: relPosix(src, d)
    let u = result.newFormUnit()
    # the unit's files; the check above says they were not there
    undo.removeTracked d / u.name & ".nim"
    undo.removeTracked result.nfmPathOf(u)
    undo.writeTracked(d / result.mainFile,
                      expand(tmplMain, {"name": name, "unit": u.name, "form": u.formType}))
    undo.writeTracked(d / "nim.cfg", expand(tmplCfg, {"nimvclPath": cfgPath, "sdlLink": sdlCfgBlock()}))
    result.savedBytes = result.toJson.pretty & "\n"
    result.savedModel = result.savedBytes
    undo.writeTracked(result.filePath, result.savedBytes)
  except CatchableError as e:
    failedAndRolledBack(e, rollback undo)

proc rewriteImports*(p: Project): seq[string] =
  ## Puts the program and every unit in the import mode of the project
  ## (`importAll`): `import nimvcl` or the prelude with the control imports of
  ## the form. Units and programs that never had the IDE's lines are left alone.
  ## Returns the files that changed; save open editors first and reload them after.
  ## All or nothing: when a file cannot be written the ones already rewritten are put back.
  result = @[]
  var undo: Undo = @[]
  try:
    for f in p.sourceFiles:
      if not fileExists(f): continue
      let src = readFile(f)
      var res = setImportAll(src, p.importAll)
      for u in p.units:
        if p.nimPathOf(u) == f and u.isForm and u.nfmPath.len > 0 and fileExists(p.nfmPathOf(u)):
          res = syncFromNfm(res, readFile(p.nfmPathOf(u)), p.nfmPathOf(u).parentDir, p.importAll,
                            p.userClassImports(u.name))
      if res != src:
        undo.writeTracked(f, res)
        p.outputs[f] = res
        result.add f
  except CatchableError as e:
    failedAndRolledBack(e, rollback undo)

proc nfmFormUnits*(p: Project): seq[ProjectUnit] =
  ## The units whose form file is a `.nfm` (what Convert Forms to NIF converts).
  result = @[]
  for u in p.units:
    if u.nfmPath.len > 0 and u.nfmPath.toLowerAscii.endsWith(NfmExt): result.add u

type
  StaleAncestor* = tuple[form, ancestor: string]
    ## A converted form (its `.nif` file name) whose ancestor is a `.nfm` that
    ## was not converted (outside the project): nimvcl cannot load it until the
    ## ancestor is converted too.

  ConvertResult* = tuple[converted: seq[string], oldFiles: seq[string],
                         stale: seq[StaleAncestor]]

proc nfmLiterals(src: string): seq[Slice[int]] =
  ## The contents (without the quotes) of the string literals of Nim source
  ## `src` that end in `.nfm`, in any case. Comments are skipped; `r"..."` and
  ## `"""..."""` strings have no escapes.
  result = @[]
  var i = 0
  while i < src.len:
    let c = src[i]
    if c == '#':
      if i + 1 < src.len and src[i + 1] == '[':          # #[ block comment ]# (nests)
        var depth = 1
        i += 2
        while i < src.len and depth > 0:
          if src[i] == '#' and i + 1 < src.len and src[i + 1] == '[': inc depth; i += 2
          elif src[i] == ']' and i + 1 < src.len and src[i + 1] == '#': dec depth; i += 2
          else: inc i
      else:
        while i < src.len and src[i] != '\n': inc i
    elif c == '\'' and i + 2 < src.len and src[i + 1] == '"' and src[i + 2] == '\'':
      i += 3                                              # the character literal '"'
    elif c == '"':
      let raw = i > 0 and src[i - 1] in {'r', 'R'} and
                (i < 2 or src[i - 2] notin IdentChars)
      if src.continuesWith("\"\"\"", i):
        let e = src.find("\"\"\"", i + 3)
        i = if e < 0: src.len else: e + 3
        continue
      let start = i + 1
      var j = start
      while j < src.len and src[j] != '\n':
        if src[j] == '\\' and not raw: j += 2; continue
        if src[j] == '"':
          if raw and j + 1 < src.len and src[j + 1] == '"': j += 2; continue
          break
        inc j
      if j < src.len and src[j] == '"':
        if j - start >= NfmExt.len and src[j - NfmExt.len ..< j].toLowerAscii == NfmExt:
          result.add start ..< j
        i = j + 1
      else:
        i = j
    else:
      inc i

proc literalPath(value: Slice[int], src: string): string =
  ## The path a string literal's contents name: escaped backslashes undone, `\`
  ## as a separator.
  let t = src[value]
  var r = ""
  var k = 0
  while k < t.len:
    if t[k] == '\\' and k + 1 < t.len and t[k + 1] == '\\': r.add '\\'; k += 2
    else: r.add t[k]; inc k
  r.replace('\\', '/')

proc namesConverted(src, file: string, oldPaths: seq[string]): seq[Slice[int]] =
  ## The `.nfm` string literals of the source `src` of `file` that name one of
  ## the form files `oldPaths` (relative ones from the folder of `file`, in any
  ## spelling: `./`, `..`, backslashes, other case on Windows).
  result = @[]
  for sl in nfmLiterals(src):
    let v = literalPath(sl, src)
    let full = normalizedPath(if v.isAbsolute: v else: file.parentDir / v)
    for o in oldPaths:
      if cmpPaths(full, normalizedPath(o)) == 0:
        result.add sl
        break

proc convertFormsToNif*(p: Project): ConvertResult =
  ## Converts every `.nfm` form of the project to a `.nif` next to it: the new
  ## files are written, every string literal of the main file and the units that
  ## names a converted form file (`loadForm Form1, "unit1.nfm"`, whatever its
  ## spelling: `"./unit1.nfm"`, `"..\\x\\unit1.nfm"`) gets the `.nif` extension
  ## and the units' form file paths are changed, and the `.nimproj` is saved. An
  ## ancestor that is converted in the same run is named as `.nif` by its
  ## descendants; one that is not (outside the project) stays `.nfm`, nimvcl
  ## cannot load such a descendant, and `stale` lists them. `converted` are the
  ## unit names, `oldFiles` the `.nfm` files that are no longer used (the caller
  ## removes them). All or nothing: every form is converted and parsed back, and
  ## the sources are rewritten and checked, in memory first; a failure of any
  ## step (`ProjectError` listing every problem) leaves files and units as they were.
  result = (converted: @[], oldFiles: @[], stale: @[])
  let targets = p.nfmFormUnits
  if targets.len == 0: return
  var errors: seq[string] = @[]
  var oldPaths: seq[string] = @[]
  var newPaths: seq[string] = @[]
  for u in targets:
    let old = p.nfmPathOf(u)
    oldPaths.add old
    newPaths.add old[0 ..< old.len - NfmExt.len] & NifExt
  # nimvcl parses each form once, links the ancestors in the set and checks the read-back
  let conv = convertNfmFiles(oldPaths)
  var newText: seq[string] = @[]
  const NotConverted = " is not converted in this run; unchanged"
  for i, u in targets:
    var err = conv[i].error
    if not fileExists(oldPaths[i]): err = "the form file is missing"
    elif fileExists(newPaths[i]): err = newPaths[i].extractFilename & " already exists"
    if err.len > 0:
      errors.add u.name & " (" & oldPaths[i].extractFilename & "): " & err
      newText.add ""
      continue
    newText.add conv[i].nif
    let n = conv[i].note
    if n.startsWith("ancestor ") and n.endsWith(NotConverted):
      result.stale.add (form: newPaths[i].extractFilename,
                        ancestor: n["ancestor ".len ..< n.len - NotConverted.len])
  if errors.len > 0:
    raise newException(ProjectError, errors.join("\n"))
  # the new text of the sources, in memory: a file that cannot be read stops us before any change
  var rewrites: seq[(string, string)] = @[]
  for f in p.sourceFiles:
    if not fileExists(f): continue
    let src = readFile(f)
    var res = ""
    var at = 0
    for sl in src.namesConverted(f, oldPaths):          # the user's spelling, the new extension
      res.add src[at ..< sl.b + 1 - NfmExt.len]
      res.add NifExt
      at = sl.b + 1
    res.add src[at .. ^1]
    # the generated header comment names the form file too ("described in unit1.nfm")
    for i in 0 ..< oldPaths.len:
      let via = relPosix(oldPaths[i], f.parentDir)
      res = res.replace("described in " & via, "described in " & via[0 ..< via.len - NfmExt.len] & NifExt)
    let left = res.namesConverted(f, oldPaths)
    if left.len > 0:
      errors.add f.extractFilename & ": still names a converted .nfm file: " & res[left[0]]
    if res != src: rewrites.add((f, res))
  if errors.len > 0:
    raise newException(ProjectError, errors.join("\n"))
  let unitsBefore = p.units
  var undo: Undo = @[]
  try:
    for i in 0 ..< targets.len:
      undo.writeTracked(newPaths[i], newText[i])
    for (f, content) in rewrites:
      undo.writeTracked(f, content)
    for i in 0 ..< p.units.len:
      if p.units[i].nfmPath.len > 0 and p.units[i].nfmPath.toLowerAscii.endsWith(NfmExt):
        let np = p.units[i].nfmPath
        p.units[i].nfmPath = np[0 ..< np.len - NfmExt.len] & NifExt
        result.converted.add p.units[i].name
    p.save()                       # last: a failure leaves the disk and the units as they were
  except CatchableError as e:
    p.units = unitsBefore
    result.converted.setLen 0
    result.stale.setLen 0
    failedAndRolledBack(e, rollback undo)
  result.oldFiles = oldPaths

proc sameCanonicalPath(a, b: string): bool =
  let ca = canonicalPath(a)
  let cb = canonicalPath(b)
  when defined(windows):
    ca.toLowerAscii == cb.toLowerAscii
  else:
    ca == cb

proc splitCfgPath(rest: string): tuple[value, trailing: string] =
  ## The path of a `--path:` line (after the colon) and what follows it: the
  ## space before an inline `# comment`, and the comment. A quoted path ends at
  ## its closing quote; an unquoted one ends before a `#` that follows a blank.
  let t = rest.strip(trailing = false)
  if t.len > 0 and t[0] == '"':
    let close = t.find('"', 1)
    if close > 0: return (t[1 ..< close], t[close + 1 .. ^1])
  var cut = t.len
  for k in 0 ..< t.len:
    if t[k] == '#' and (k == 0 or t[k - 1] in {' ', '\t'}):
      cut = k
      break
  let head = t[0 ..< cut]
  let v = head.strip(leading = false)
  (v.strip, head[v.len .. ^1] & t[cut .. ^1])

proc isNimvclFolderName*(name: string): bool =
  ## Whether a folder name is one the IDE (or nimble) gives a nimvcl package: `nimvcl`,
  ## `nimvcl-0.8.0` (a version of numbers and dots), nimble's `nimvcl-0.8.0-<checksum>`
  ## (the checksum is hex), and `nimvcl-#head` / `nimvcl#ref` (a branch or tag). The
  ## whole name is checked: `nimvcl-2extras` or `nimvcl-0.8.0-extras` is somebody else's.
  let n = name.toLowerAscii
  if n == "nimvcl": return true
  var rest = ""
  if n.startsWith("nimvcl-#"): rest = n["nimvcl-#".len .. ^1]
  elif n.startsWith("nimvcl#"): rest = n["nimvcl#".len .. ^1]
  if rest.len > 0:
    return rest.allIt(it in {'a' .. 'z', '0' .. '9', '.', '_', '-'})
  if not n.startsWith("nimvcl-"): return false
  let tail = n["nimvcl-".len .. ^1]
  let dash = tail.find('-')
  let version = if dash < 0: tail else: tail[0 ..< dash]
  let checksum = if dash < 0: "" else: tail[dash + 1 .. ^1]
  if version.len == 0 or version[0] notin {'0' .. '9'} or version[^1] == '.': return false
  for c in version:
    if c notin {'0' .. '9', '.'}: return false
  if version.contains(".."): return false
  dash < 0 or (checksum.len >= 7 and checksum.allIt(it in {'0' .. '9', 'a' .. 'f'}))

proc looksLikeNimvclSrc(resolved, raw: string): bool =
  ## Whether a `--path:` entry is the IDE's own nimvcl entry: a folder that holds
  ## `nimvcl.nim`, or (when it is gone, as after a move or an upgrade) one spelled
  ## as a nimvcl checkout or its `src` (`nimvcl/src`, `nimvcl-0.8.0/src`). Anything
  ## else, a sibling like `nimvcl-extras/src` included, belongs to the user.
  if dirExists(resolved): return isNimvclSrc(resolved)
  var parts = raw.replace('\\', '/').split('/').filterIt(it.len > 0 and it != ".")
  if parts.len > 0 and parts[^1] == "src": parts.setLen parts.len - 1
  if parts.len == 0: return false
  isNimvclFolderName(parts[^1])

proc syncNimCfg*(p: Project): bool =
  ## Refreshes a stale nimvcl `--path:` entry in `nim.cfg` to match `p.nimvclSrc`.
  ## Only entries that are positively the IDE's nimvcl entry are changed (see
  ## `looksLikeNimvclSrc`); other `--path:` entries, comments (a trailing one
  ## included), `@if` blocks, and line endings are preserved.
  if p.isFolder(): return false
  let desired = p.nimvclSrc
  if desired.len == 0 or not isNimvclSrc(desired): return false
  if desired.contains({'"', '\0'..'\x1F'}): return false    # would end the quoted entry
  let cfgFile = p.dir / "nim.cfg"
  if not fileExists(cfgFile): return false

  var lines = readFile(cfgFile).split('\n')
  var changed = false
  for i in 0 ..< lines.len:
    let line = lines[i]
    let eol = if line.endsWith("\r"): "\r" else: ""
    let body = if eol.len > 0: line[0 .. ^2] else: line
    let stripped = body.strip()
    if not stripped.startsWith("--path:"): continue

    var indentLen = 0
    while indentLen < body.len and body[indentLen] in {' ', '\t'}: inc indentLen
    let indent = body[0 ..< indentLen]

    let (raw, trailing) = splitCfgPath(stripped["--path:".len .. ^1])
    if raw.len == 0: continue

    let resolved = p.resolve(raw)
    if not looksLikeNimvclSrc(resolved, raw): continue
    if sameCanonicalPath(resolved, desired): continue

    lines[i] = indent & "--path:\"" & relPosix(desired, p.dir) & "\"" & trailing & eol
    changed = true

  if not changed: return false
  writeFileAtomic(cfgFile, lines.join("\n"))
  true
