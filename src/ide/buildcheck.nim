## Is the program up to date? A build that nothing changed for is skipped by
## Run, instead of starting `nim c` just to find that out.
##
## The compiler is asked to record what it read (`-d:nimBetterRun`: its
## `<nimcache>/<program>.json` then lists every file of the build with a SHA-1,
## `depfiles`: the modules, nimvcl, the standard library, the config files).
## After a successful build `recordBuild` writes a stamp next to it
## (`nimrad-build.json`) that holds
##
## * the compiler arguments and the compiler executable,
## * the program (size and time),
## * every file of the compiler's `depfiles` with its hash, size and time,
## * every file of the project folder (forms, fonts, images, configs: the
##   compiler does not list what a macro reads with `staticRead`, nor a file
##   that is new) with hash, size and time; not the `.nimproj` itself, whose
##   settings are in the arguments (Run > Parameters changes it, and must not
##   cause a build).
##
## `isUpToDate` is true only when all of it is as recorded: a file whose size
## or time differs counts as unchanged when its content hash is still the
## recorded one (a touched file), anything else means build. Whenever
## something cannot be told (no stamp, unreadable file, too many files) the
## answer is false, so a doubt always builds.
##
## The file times and hashes of the project folder are taken before the
## compiler starts (`takeSnapshot`), so an edit made during the build is seen
## as a change by the next check; files of the compiler's list that were
## modified since the build started are checked by hash only.

import std/[os, json, times, strutils, sequtils, algorithm, tables, sets]
import ./[project, fileio, sha1hex]

proc secureHashFile(path: string): string =
  ## The file's SHA-1 in upper case, as `std/sha1` wrote it into older stamps,
  ## so existing stamps stay valid. Callers keep files to `MaxHashSize` bytes.
  sha1Hex(readFile(path)).toUpperAscii

const
  StampName* = "nimrad-build.json"
  StampVersion = 2             ## 2: `NoTime` is the unknown time (was -1)
  MaxProjectFiles = 4000       ## a larger folder is not tracked: always build
  MaxHashSize = 4_000_000'i64  ## bigger project files are compared by size and time only
  MaxHashTotal = 64_000_000'i64 ## so are the files after this many bytes were hashed (UI thread)

type
  BuildPaths* = object
    dir*, outputPath*, nimcachePath*, exePath*, filePath*: string
    ignoredDirs*: seq[string]

  FileStamp = object
    path: string
    size: int64
    mtime: int64               ## nanoseconds since the epoch (negative before 1970),
                               ## `NoTime` = unknown (compare by hash)
    hash: string               ## "" = none

  Snapshot* = object
    ## What the project folder looked like before the compiler started.
    args: seq[string]
    nimExe: string
    started: Time
    files: seq[FileStamp]
    tooMany: bool

const NoTime = low(int64)      ## an unknown file time

func pathKey(p: string): string =
  when defined(windows): p.toLowerAscii else: p

func samePath(a, b: string): bool =
  cmpPaths(a, b) == 0

func containsPath(paths: seq[string], target: string): bool =
  for p in paths:
    if samePath(p, target): return true

func nanos(t: Time): int64 =
  ## `t` in nanoseconds since the epoch; `NoTime` when that does not fit an
  ## int64 (before 1677 or after 2262, e.g. the zero FILETIME of 1601).
  const lim = high(int64) div 1_000_000_000'i64 - 1
  let s = t.toUnix
  if s < -lim or s > lim: NoTime
  else: s * 1_000_000_000'i64 + t.nanosecond.int64

proc stampOf(path: string, hash = "", keepTime = true): FileStamp =
  ## Size and time of the file now (size -1: not readable).
  result = FileStamp(path: path, size: -1, mtime: NoTime, hash: hash)
  try:
    let fi = getFileInfo(path)
    result.size = fi.size
    if keepTime: result.mtime = nanos(fi.lastWriteTime)
  except OSError: discard

proc sameFile(f: FileStamp): bool =
  ## Whether the file is still what `f` recorded.
  var fi: FileInfo
  try: fi = getFileInfo(f.path)
  except OSError: return false
  if fi.kind notin {pcFile, pcLinkToFile}: return false
  if fi.size == f.size and f.mtime != NoTime and nanos(fi.lastWriteTime) == f.mtime: return true
  if f.hash.len == 0 or fi.size > MaxHashSize: return false
  try: result = secureHashFile(f.path) == f.hash
  except CatchableError: result = false

# ------------------------------------------------------------------ locations

proc buildPaths*(p: Project, prof: BuildProfile): BuildPaths =
  BuildPaths(
    dir: p.dir,
    outputPath: p.profileOutputPath(prof),
    nimcachePath: p.profileNimcachePath(prof),
    exePath: p.profileExePath(prof),
    filePath: if p.isFolder() or p.filePath.len == 0: "" else: p.filePath,
    ignoredDirs: p.allProfileIgnoredDirs()
  )

proc buildPaths*(p: Project): BuildPaths =
  buildPaths(p, p.activeBuildProfile)

proc nimcacheDir*(p: BuildPaths, args: seq[string]): string =
  ## The compiler's `--nimcache` of this build (the last one given wins; "" when
  ## the arguments name none).
  for a in args:
    for pre in ["--nimcache:", "--nimcache="]:
      if a.startsWith(pre): result = a[pre.len .. ^1]
  if result.len > 0:
    if not result.isAbsolute: result = p.dir / result
    result = result.normalizedPath

proc nimcacheDir*(p: Project, args: seq[string]): string =
  nimcacheDir(p.buildPaths, args)

proc stampPath*(p: BuildPaths, args: seq[string]): string =
  let d = nimcacheDir(p, args)
  if d.len > 0: d / StampName else: ""

proc stampPath*(p: Project, args: seq[string]): string =
  stampPath(p.buildPaths, args)

proc compilerJson(p: BuildPaths, args: seq[string]): string =
  let d = nimcacheDir(p, args)
  if d.len > 0 and p.exePath.len > 0: d / p.exePath.splitFile.name & ".json" else: ""

proc compilerFile(nimExe: string): string =
  ## The compiler executable as found now ("" when there is none).
  if nimExe.len == 0: return ""
  if nimExe.isAbsolute or '/' in nimExe or '\\' in nimExe:
    if fileExists(nimExe): return nimExe
    when defined(windows):
      if nimExe.splitFile.ext.len == 0:
        let withExt = nimExe.addFileExt(ExeExt)
        if fileExists(withExt): return withExt
    return ""
  else:
    findExe(nimExe)

# ------------------------------------------------------------ project files

proc projectFiles(p: BuildPaths, args: seq[string], tooMany: var bool): seq[string] =
  ## Every file of the project folder except what the build writes (the output
  ## and nimcache folders, the program) and hidden folders.
  let pDir = p.dir.normalizedPath
  var skip: seq[string]
  proc addSkip(d: string) =
    if d.len == 0: return
    let nd = d.normalizedPath
    if not containsPath(skip, nd): skip.add nd
  addSkip(p.outputPath)
  addSkip(p.nimcachePath)
  addSkip(nimcacheDir(p, args))
  for d in p.ignoredDirs: addSkip(d)
  for d in skip:
    # the project lives inside the output (or nimcache) folder: every project
    # file would be left out, so nothing could be told about them
    let prefix = if d.endsWith(DirSep): d else: d & DirSep
    if samePath(pDir, d) or pathKey(pDir).startsWith(pathKey(prefix)):
      tooMany = true
      return
  let exe = if p.exePath.len > 0: p.exePath.normalizedPath else: ""
  let projFile = if p.filePath.len > 0: p.filePath.normalizedPath else: ""
  # the walk does not enter hidden folders (.git), nimcache or the output folder;
  # it follows links to folders, each real folder once (a link may loop back).
  # A folder that cannot be read raises OSError: nothing can be told then.
  var visited: HashSet[string]
  proc enter(dir: string): bool =
    let real = pathKey(try: expandFilename(dir) except OSError: dir.normalizedPath)
    not visited.containsOrIncl(real)
  proc walk(dir: string, tooMany: var bool, acc: var seq[string]) =
    for kind, f in walkDir(dir, checkDir = true, skipSpecial = true):
      case kind
      of pcDir, pcLinkToDir:
        let name = f.extractFilename
        if (name.len > 1 and name[0] == '.') or containsPath(skip, f): continue
        if not enter(f): continue
        walk(f, tooMany, acc)
      of pcFile, pcLinkToFile:
        # the `.nimproj` is not an input: what in it matters is in the arguments
        # (and the files it makes the IDE write), and Run > Parameters change it
        let nf = f.normalizedPath
        if (exe.len > 0 and samePath(nf, exe)) or
           (projFile.len > 0 and samePath(nf, projFile)) or
           f.extractFilename.endsWith(".tmp"): continue
        acc.add f
      if tooMany or acc.len > MaxProjectFiles:
        tooMany = true
        return
  discard enter(pDir)
  walk(pDir, tooMany, result)

func toJson(f: FileStamp): JsonNode =
  %*{"path": f.path, "size": f.size, "mtime": f.mtime, "hash": f.hash}

func kindAt(j: JsonNode, key: string): JsonNodeKind =
  ## The kind of the field `key` of the object `j` (`JNull` when it is absent).
  let v = j.getOrDefault(key)
  if v == nil: JNull else: v.kind

func isStampJson(j: JsonNode): bool =
  ## One recorded file: an object with a string path and hash and integer size and mtime.
  j != nil and j.kind == JObject and
    j.kindAt("path") == JString and j.kindAt("hash") == JString and
    j.kindAt("size") == JInt and j.kindAt("mtime") == JInt

func allStamps(j: JsonNode, key: string): bool =
  if j.kindAt(key) != JArray: return false
  for e in j[key]:
    if not e.isStampJson: return false
  true

func isStampFile(j: JsonNode): bool =
  ## The whole stamp has the shape `recordBuild` writes; anything else (a file
  ## edited by hand, cut off, or from a newer IDE) is a cache miss, never a crash.
  if j == nil or j.kind != JObject: return false
  if j.kindAt("version") != JInt or j.kindAt("nimExe") != JString or
     j.kindAt("args") != JArray: return false
  for a in j["args"]:
    if a.kind != JString: return false
  j.getOrDefault("compiler").isStampJson and j.getOrDefault("exe").isStampJson and
    j.allStamps("deps") and j.allStamps("files")

func fileStamp(j: JsonNode): FileStamp =
  FileStamp(path: j["path"].getStr, size: j["size"].getBiggestInt, mtime: j["mtime"].getBiggestInt,
            hash: j["hash"].getStr)

proc takeSnapshot*(p: BuildPaths, args: seq[string], nimExe: string): Snapshot =
  ## Call just before the compiler starts.
  result = Snapshot(args: args, nimExe: nimExe, started: getTime())
  # a file whose size and time are those of the last stamp keeps its hash (the
  # stamp is older than the file's time by a margin, so it was not caught mid-edit)
  var prev = initTable[string, FileStamp]()
  var margin = fromUnix(0)
  let sp = stampPath(p, args)
  try:
    if sp.len > 0 and fileExists(sp):
      margin = getLastModificationTime(sp) - initDuration(seconds = 2)
      let old = parseFile(sp)
      if old.isStampFile:
        for f in old["files"]:
          let st = f.fileStamp
          if st.hash.len > 0 and st.mtime != NoTime: prev[pathKey(st.path)] = st
  except CatchableError: prev.clear()
  let marginNanos = nanos(margin)
  var hashed = 0'i64
  var files: seq[string]
  try: files = projectFiles(p, args, result.tooMany)
  except OSError: result.tooMany = true       # an unreadable folder: always build
  for f in files:
    var st = stampOf(f)
    try:
      if st.size >= 0 and st.size <= MaxHashSize:
        let old = prev.getOrDefault(pathKey(f))
        if old.hash.len > 0 and old.size == st.size and st.mtime != NoTime and
           old.mtime == st.mtime and marginNanos != NoTime and st.mtime < marginNanos:
          st.hash = old.hash
        elif hashed + st.size <= MaxHashTotal:
          st.hash = secureHashFile(f)
          hashed += st.size
    except CatchableError: discard
    result.files.add st

proc takeSnapshot*(p: Project, args: seq[string], nimExe: string): Snapshot =
  takeSnapshot(p.buildPaths, args, nimExe)

# ------------------------------------------------------------------- the stamp

export isOutputFlag

proc conflictingOutputFlag*(flags: openArray[string]): string =
  ## First compiler flag in `flags` that conflicts with NimRAD's managed output
  ## path, or "" when none is present.
  for f in flags.joinedOptions:
    if isOutputFlag(f): return f

proc outputFlagError*(flag: string): string =
  ## Actionable message explaining why a conflicting output flag was rejected.
  if flag.len == 0: return ""
  "Remove '" & flag & "' from Compiler flags. NimRAD needs a linked program " &
    "at the path set by Project > Options > Output folder."

proc compilerFlagError*(flags: openArray[string]): string =
  let dangling = danglingOptionError(flags)
  if dangling.len > 0: return dangling
  let stray = strayWord(flags)
  if stray.len > 0: return strayWordError(stray, "The compiler flags contain")
  let cache = conflictingNimcacheFlag(flags)
  if cache.len > 0:
    return "Remove '" & cache & "' from compiler flags. Set the Nimcache folder in Build Profiles."
  outputFlagError(conflictingOutputFlag(flags))

proc hasUnexpectedOutputFlag(p: BuildPaths, args: seq[string]): bool =
  ## Require exactly the output and cache switches owned by NimRAD.
  let wantOutDir = "--outdir:" & p.outputPath
  let wantOut = "--out:" & p.exePath
  let wantCache = "--nimcache:" & p.nimcachePath
  var outDirCount, outCount, cacheCount = 0
  for a in args.joinedOptions:
    if isNimcacheFlag(a):
      if a != wantCache: return true
      inc cacheCount
    if not isOutputFlag(a): continue
    if a == wantOutDir: inc outDirCount
    elif a == wantOut: inc outCount
    else: return true
  outDirCount != 1 or outCount != 1 or cacheCount != 1

proc recordBuild*(p: BuildPaths, snap: Snapshot): bool {.discardable.} =
  ## After a successful build: writes the stamp. False (and no stamp) when the
  ## compiler did not leave the list of the files it read.
  let sp = stampPath(p, snap.args)
  let cj = compilerJson(p, snap.args)
  if sp.len == 0 or cj.len == 0: return false
  try: removeFile sp
  except OSError: discard
  if snap.tooMany or hasUnexpectedOutputFlag(p, snap.args) or
     not fileExists(cj) or not fileExists(p.exePath): return false
  try:
    let j = parseFile(cj)
    if j.kind != JObject or not j.hasKey("depfiles") or j["depfiles"].kind != JArray or
       j["depfiles"].len == 0: return false
    var deps = newJArray()
    var verified = 0'i64
    let recentCut = nanos(snap.started - initDuration(seconds = 1))
    for d in j["depfiles"]:
      # the compiler writes `[path, hash]`; anything else is not trusted
      if d.kind != JArray or d.len < 2 or d[0].kind != JString or d[1].kind != JString:
        return false
      let path = d[0].getStr
      var st = stampOf(path, d[1].getStr)
      if st.size < 0: return false                          # vanished during the build
      # a file replaced after the compiler read it (even with an older time, as
      # `cp -p` does) must not be stamped as current: compare with what was read
      if verified + st.size <= MaxHashTotal:
        if secureHashFile(path) != st.hash: return false
        verified += st.size
      else:
        st.mtime = NoTime                                   # not verified: the hash decides later
      if st.mtime == NoTime or recentCut == NoTime or st.mtime >= recentCut:
        st.mtime = NoTime                                   # maybe changed since: use the hash
      deps.add toJson(st)
    var files = newJArray()
    for f in snap.files: files.add toJson(f)
    let comp = compilerFile(snap.nimExe)
    if comp.len == 0: return false
    writeFileAtomic(sp, $(%*{"version": StampVersion, "args": snap.args, "nimExe": snap.nimExe,
                             "compiler": toJson(stampOf(comp)),
                             "exe": toJson(stampOf(p.exePath)),
                             "deps": deps, "files": files}))
    result = true
  except CatchableError:
    try: removeFile sp
    except OSError: discard

proc recordBuild*(p: Project, snap: Snapshot): bool {.discardable.} =
  recordBuild(p.buildPaths, snap)

proc isUpToDate*(p: BuildPaths, args: seq[string], nimExe: string): bool =
  ## Whether building with `args` would produce the program at `p.exePath`.
  if hasUnexpectedOutputFlag(p, args): return false
  let sp = stampPath(p, args)
  if sp.len == 0 or not fileExists(sp) or not fileExists(p.exePath): return false
  try:
    let j = parseFile(sp)
    if not j.isStampFile: return false
    if j["version"].getInt != StampVersion: return false
    if j["args"].getElems.mapIt(it.getStr) != args or j["nimExe"].getStr != nimExe: return false
    let comp = compilerFile(nimExe)
    let compStamp = j["compiler"].fileStamp
    if comp.len == 0 or not samePath(comp, compStamp.path) or
       not compStamp.sameFile: return false
    let exe = j["exe"].fileStamp
    if not samePath(exe.path, p.exePath) or not exe.sameFile: return false
    for d in j["deps"]:
      if not d.fileStamp.sameFile: return false
    # the project folder: the same files, each unchanged
    var tooMany = false
    let now = projectFiles(p, args, tooMany)
    if tooMany: return false
    let recorded = j["files"].getElems.mapIt(it.fileStamp)
    if recorded.len != now.len: return false
    var names = now.map(pathKey)
    names.sort()
    var known = recorded.mapIt(pathKey(it.path))
    known.sort()
    if names != known: return false
    for f in recorded:
      if not f.sameFile: return false
    result = true
  except CatchableError:
    result = false

proc isUpToDate*(p: Project, args: seq[string], nimExe: string): bool =
  ## Whether building with `args` would produce the program that is there.
  let prof = p.activeBuildProfile
  if compilerFlagError(p.nimFlags).len > 0 or compilerFlagError(prof.compilerArgs).len > 0:
    return false
  isUpToDate(p.buildPaths(prof), args, nimExe)
