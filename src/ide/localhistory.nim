## Local history of saved versions: the store, without any UI.
##
## Every successful save also keeps the saved file under
## `<base>/history/<project key>/<unit>/<UTC time>.nim` (`.nif` for a form
## file, `.txt` for any other text file of a folder workspace), `<base>` being the folder of the settings file and the project key
## the one of `recovery.projectKey`. A save identical to the newest kept
## version of that file is skipped (compared byte for byte, which needs no
## hash). The Terminal keeps its history files (`<sha1>.txt`) in the same
## `history` folder; this module only ever touches the project folders.
##
## Retention (`applyRetention`): at most `maxVersions` versions per file,
## nothing older than `maxDays`, at most `maxBytes` per project; the oldest go
## first. It only uses plain values, so it can run on a worker thread
## (`startRetention`).

import std/[os, times, algorithm, atomics, monotimes, math, locks, strutils, tables]

import ./[fileio, recovery, sha1hex]

var historyLock: Lock
  ## Every change to a history store (a save's version, its pruning, the
  ## cleanup worker, Clear, a unit's rename) holds it, so none of them sees
  ## the folders half-changed by another.
initLock historyLock

var retentionUnitHook*: proc(dir: string) {.nimcall, gcsafe.}
  ## Tests only: called by `applyRetention` (without the lock) just before a
  ## unit folder is removed if it is empty.

const
  FormVersionExt* = ".nif"
  VersionExts = [".nim", FormVersionExt, ".txt"]
  StampFormat = "yyyyMMdd'T'HHmmssfff'Z'"

type
  HistoryVersion* = object
    path*: string     ## the kept file
    unit*: string     ## the folder it is in (the unit's safe name)
    ext*: string      ## one of `VersionExts`
    time*: float      ## when it was saved (seconds since the epoch)
    size*: int64

  RetentionLimits* = object
    maxVersions*, maxDays*: int
    maxBytes*: int64

proc versionExt*(file: string, isForm: bool): string =
  ## How the versions of the saved `file` are kept; `isForm`: it is the form file
  ## of a unit (a `.nif` edited as plain text is not).
  if isForm: FormVersionExt
  elif file.toLowerAscii.endsWith(".nim"): ".nim"
  else: ".txt"

proc isForm*(v: HistoryVersion): bool = v.ext == FormVersionExt
  ## A version of the unit's form file, not of its code or text.

proc historyRoot*(base, projectFile: string): string =
  ## Where the history of the project `projectFile` (its `.nimproj`) goes.
  base / "history" / projectKey(projectFile)

proc unitDir*(root, unit: string, isFolder = false): string =
  ## The folder with the versions of `unit`. One NimRAD 0.13 made under a longer
  ## name (`legacyStorageUnitId`) stays in use while it has versions.
  let id = storageUnitId(unit, isFolder)
  let legacy = legacyStorageUnitId(unit, isFolder)
  if legacy != id:
    for kind, path in walkDir(root / legacy):
      if kind == pcFile and path.splitFile.ext in VersionExts: return root / legacy
  root / id

proc stampName(t: Time): string = t.utc.format(StampFormat)

proc parseStamp(name: string, t: var float): bool =
  ## The time of a version file name (`20261217T101530123Z`).
  try:
    t = parse(name, StampFormat, utc()).toTime.toUnixFloat
    true
  except CatchableError:
    false

proc versionsIn(dir: string): seq[HistoryVersion] =
  ## The versions in one unit folder, newest first.
  if not isStoreDir(dir, 3): return
  let unit = dir.extractFilename
  for kind, path in walkDir(dir):
    if kind != pcFile: continue
    let (_, name, ext) = splitFile(path)
    if ext notin VersionExts: continue
    var t: float
    if not parseStamp(name, t): continue
    var size = 0'i64
    try: size = getFileSize(path)
    except OSError: continue
    result.add HistoryVersion(path: path, unit: unit, ext: ext, time: t, size: size)
  result.sort(proc(a, b: HistoryVersion): int =
    result = cmp(b.time, a.time)
    if result == 0: result = cmp(b.path, a.path))

proc listVersions*(root, unit: string, ext = "", isFolder = false): seq[HistoryVersion] =
  ## The kept versions of `unit` (only those of `ext` when given), newest first.
  for v in versionsIn(unitDir(root, unit, isFolder)):
    if ext.len == 0 or v.ext == ext: result.add v

type
  NewestOf = object
    ## What a save needs to know of a unit's kept versions, so it reads and
    ## lists nothing (UI thread, under the lock).
    epoch: int                    ## `historyEpoch` when it was taken
    lastMs: int64                 ## the time of the newest version, in milliseconds
    count: seq[(string, int)]     ## versions per extension
    newest: seq[tuple[ext, path, sha1: string, size: int64]]

var
  historyEpoch: int               ## changes whenever versions go other than by `addVersion`
  newestCache: Table[string, NewestOf]

proc newestOf(dir: string): var NewestOf =
  ## The cached state of a unit folder, taken from the disk when anything but
  ## `addVersion` changed the store since.
  if newestCache.getOrDefault(dir).epoch != historyEpoch or dir notin newestCache:
    var n = NewestOf(epoch: historyEpoch)
    let all = versionsIn(dir)
    if all.len > 0: n.lastMs = int64(round(all[0].time * 1000))
    for v in all:
      var found = false
      for c in n.count.mitems:
        if c[0] == v.ext:
          inc c[1]
          found = true
      if not found:
        n.count.add (v.ext, 1)
        n.newest.add (v.ext, v.path, "", v.size)
    newestCache[dir] = n
  newestCache[dir]

proc newestOnDisk(dir, ext: string): string =
  ## The newest version of `ext` files in `dir` as the folder lists it now.
  for v in versionsIn(dir):
    if v.ext == ext: return v.path

proc addVersionLocked(root, unit, ext, content: string, now: Time, isFolder = false): string =
  let dir = unitDir(root, unit, isFolder)
  var n = addr newestOf(dir)
  let hash = sha1Hex(content)
  var at = -1
  for i, e in n.newest:
    if e.ext == ext: at = i
  if at >= 0 and n.newest[at].size == content.len:
    if n.newest[at].sha1.len == 0:            # once per unit and session
      try: n.newest[at].sha1 = sha1Hex(readFile(n.newest[at].path))
      except CatchableError: discard
    if n.newest[at].sha1 == hash:
      # skipped only when it is still the newest on disk: another IDE may
      # have kept a version since (the cache is this process's)
      if newestOnDisk(dir, ext) == n.newest[at].path: return ""
      inc historyEpoch
      n = addr newestOf(dir)
      at = -1
      for i, e in n.newest:
        if e.ext == ext: at = i
      if at >= 0 and n.newest[at].size == content.len:
        try:
          if readFile(n.newest[at].path) == content: return ""
        except CatchableError: discard
  privateStore(dir, 3)
  # whole milliseconds (the precision of the names), later than every kept
  # version of the unit, so its versions stay in save order
  var ms = now.toUnix * 1000 + now.nanosecond div 1_000_000
  if n.count.len > 0: ms = max(ms, n.lastMs + 1)
  # published only under a name no file has (another process may keep a
  # version in the same millisecond): else the next millisecond
  var tries = 0
  while true:
    result = dir / stampName(fromUnix(ms div 1000) + initDuration(milliseconds = ms mod 1000)) & ext
    if writeNewPrivateFile(result, content): break
    inc ms
    inc tries
    if tries >= 1000: raise newException(IOError, "no free name for a version in " & dir)
  syncDir dir                 # the version's name is on disk before pruning can delete others
  n.lastMs = ms
  if at >= 0: n.newest[at] = (ext, result, hash, content.len.int64)
  else: n.newest.add (ext, result, hash, content.len.int64)
  var found = false
  for c in n.count.mitems:
    if c[0] == ext:
      inc c[1]
      found = true
  if not found: n.count.add (ext, 1)

proc addVersion*(root, unit, ext, content: string, now = getTime(), isFolder = false): string =
  ## Keeps `content` as the newest version of `unit`'s `ext` file. Gives the
  ## path, or "" when it equals the newest kept version (nothing written).
  ## Raises on a write error.
  withLock historyLock:
    result = addVersionLocked(root, unit, ext, content, now, isFolder)

proc readVersion*(v: HistoryVersion, text: var string): string =
  ## The content of the kept version `v` in `text`; "" when it could be read
  ## whole (an empty file is an empty text), else what is wrong (`text` is
  ## then "").
  text = ""
  if symlinkExists(v.path) or not fileExists(v.path):
    return "This version is no longer in the local history"
  var data: string
  try: data = readFile(v.path)
  except CatchableError as e: return "Cannot read the version: " & e.msg
  if data.len != v.size: return "The version changed since the list was made; open the window again"
  text = data

proc removeQuietly(path: string): bool =
  try:
    removeFile path
    true
  except OSError:
    false

proc pruneUnit*(root, unit, ext: string, maxVersions: int, isFolder = false): int =
  ## Keeps the newest `maxVersions` versions of one file; gives how many went.
  withLock historyLock:
    let dir = unitDir(root, unit, isFolder)
    for c in newestOf(dir).count:
      if c[0] == ext and c[1] <= max(maxVersions, 0): return   # nothing to list
    let vs = listVersions(root, unit, ext, isFolder)
    for i in max(maxVersions, 0) ..< vs.len:
      if removeQuietly(vs[i].path): inc result
    inc historyEpoch

proc applyRetention*(root: string, lim: RetentionLimits, now = getTime(),
                     cancel: ptr Atomic[bool] = nil): int =
  ## Applies the limits to the whole project history in `root`; gives how many
  ## versions were deleted. Empty unit folders go too (only when empty: a
  ## version saved meanwhile stays). Each unit is done under the history
  ## lock, so saves go on between them. Temporary files a crash left are
  ## deleted after `TmpDays`. Errors are ignored.
  if not isStoreDir(root, 2): return
  let cutoff = now.toUnixFloat - lim.maxDays.float * 86400.0
  var kept: seq[HistoryVersion]
  var units: seq[string]
  for kind, path in walkDir(root):
    if kind == pcDir: units.add path
  for dir in units:
    if cancel != nil and cancel[].load: return
    withLock historyLock:
      var perExt: seq[(string, int)]
      for v in versionsIn(dir):             # newest first
        var n = 0
        for e in perExt.mitems:
          if e[0] == v.ext:
            inc e[1]
            n = e[1]
        if n == 0:
          perExt.add (v.ext, 1)
          n = 1
        if n > lim.maxVersions or (lim.maxDays > 0 and v.time < cutoff):
          inc historyEpoch
          if removeQuietly(v.path): inc result
        else:
          kept.add v
      if isStoreDir(dir, 3):                # what a write a crash cut short left
        for kind, f in walkDir(dir):
          if kind == pcFile and f.endsWith(".tmp"):
            try:
              if getLastModificationTime(f) < now - initDuration(days = TmpDays):
                discard removeQuietly(f)
            except OSError: discard
  if lim.maxBytes > 0:
    var total = 0'i64
    for v in kept: total += v.size
    if total > lim.maxBytes:
      kept.sort(proc(a, b: HistoryVersion): int = cmp(a.time, b.time))   # oldest first
      for v in kept:
        if total <= lim.maxBytes: break
        if cancel != nil and cancel[].load: return
        withLock historyLock:
          inc historyEpoch
          if removeQuietly(v.path):
            inc result
            total -= v.size
  for dir in units:
    if retentionUnitHook != nil:
      {.cast(gcsafe).}: retentionUnitHook(dir)
    withLock historyLock: discard removeEmptyDir(dir)
  withLock historyLock: discard removeEmptyDir(root)

proc clearHistory*(root: string): tuple[deleted, left: int] =
  ## Deletes the whole history of the project, one version at a time (never
  ## a folder with what is in it); gives how many versions went and how many
  ## could not be deleted.
  if not isStoreDir(root, 2): return
  withLock historyLock:
    inc historyEpoch
    for kind, dir in walkDir(root):
      if kind != pcDir: continue
      for v in versionsIn(dir):
        if removeQuietly(v.path): inc result.deleted
        else: inc result.left
      for kind, f in walkDir(dir):        # what an interrupted write left
        if kind == pcFile and f.endsWith(".tmp"): discard removeQuietly(f)
      discard removeEmptyDir(dir)
    discard removeEmptyDir(root)

proc retireDir(src: string, now: Time) =
  var dst = src & ".retired-" & stampName(now)
  var n = 2
  while dirExists(dst) or fileExists(dst) or symlinkExists(dst):
    dst = src & ".retired-" & stampName(now) & "-" & $n
    inc n
  moveDir(src, dst)

proc retireLocked(root, unit: string, now: Time, isFolder = false): bool =
  ## Moves the history of `unit` aside (`<unit>.retired-<time>`): no unit
  ## shows it any more, the cleanup deletes it with age.
  let src = unitDir(root, unit, isFolder)
  if not isStoreDir(src, 3): return false
  retireDir(src, now)
  true

proc retireUnitHistory*(root, unit: string, now = getTime(), isFolder = false): bool =
  ## The unit left the project: its versions are no longer shown for a unit
  ## of that name made later. False when it had none.
  withLock historyLock:
    inc historyEpoch
    result = retireLocked(root, unit, now, isFolder)

proc renameUnitHistory*(root, oldUnit, newUnit: string, now = getTime(), isFolder = false): bool =
  ## The unit `oldUnit` is called `newUnit` now: its versions go with it.
  ## Versions an earlier unit called `newUnit` left are moved aside first
  ## (also when `oldUnit` has none), so the two are never mixed. A rename
  ## that only changes the case, where file names ignore case, moves the
  ## folder through another name. False when there was nothing to move.
  let oldId = storageUnitId(oldUnit, isFolder)
  let newId = storageUnitId(newUnit, isFolder)
  if oldId == newId: return false
  withLock historyLock:
    inc historyEpoch
    if not isStoreDir(root, 2): return false
    let src = unitDir(root, oldUnit, isFolder)
    let dst = unitDir(root, newUnit, isFolder)
    let hasSrc = isStoreDir(src, 3)
    var sameDir = false
    if hasSrc and cmpIgnoreCase(oldId, newId) == 0 and dirExists(dst):
      try: sameDir = os.sameFile(src, dst)
      except OSError: discard
    if sameDir:                         # one folder: rename it in two steps
      let tmp = src & ".renaming-" & stampName(now)
      moveDir(src, tmp)
      try: moveDir(tmp, dst)
      except CatchableError:
        moveDir(tmp, src)               # under a name nobody looks for it would be lost
        raise
      return true
    while retireLocked(root, newUnit, now, isFolder): discard   # twice when 0.13's folder is there too
    if not hasSrc: return false
    moveDir(src, root / newId)          # not `dst`: that may be a longer name of before
    result = true

proc mergeUnitHistory*(srcRoot, srcUnit, dstRoot, dstUnit: string, isFolder = false): int =
  ## Moves the versions of `srcUnit` in `srcRoot` to `dstUnit` in `dstRoot`
  ## (a rename within the store), beside the versions there; one whose name
  ## is taken there stays where it is. Gives how many moved.
  withLock historyLock:
    inc historyEpoch
    let src = unitDir(srcRoot, srcUnit, isFolder)
    if not isStoreDir(src, 3): return
    let dst = unitDir(dstRoot, dstUnit, isFolder)
    privateStore(dst, 3)                    # made when missing; a link is refused
    for v in versionsIn(src):
      let target = dst / v.path.extractFilename
      if fileExists(target) or symlinkExists(target): continue
      try:
        moveFile(v.path, target)
        inc result
      except OSError: discard
    syncDir dst
    discard removeEmptyDir(src)

proc retireProjectHistory*(root: string, now = getTime()): int =
  ## Save Project As to a file an earlier project had: what that one left in
  ## `root` is moved aside before the history of the project now there comes
  ## in. Gives how many unit folders were moved aside.
  withLock historyLock:
    inc historyEpoch
    if not isStoreDir(root, 2): return
    for kind, d in walkDir(root):
      if kind == pcDir and ".retired-" notin d.extractFilename:
        retireDir(d, now)
        inc result

# ------------------------------------------------------- background cleanup

type
  RetentionArgs = object
    root: string
    lim: RetentionLimits
    cancel, done: ptr Atomic[bool]
    removed: ptr int

  RetentionJob = ref object
    ## One worker. The UI thread keeps it until it has set `done`.
    thread: Thread[RetentionArgs]
    cancel, done: Atomic[bool]
    removed: int

var retentionJobs: seq[RetentionJob]   ## UI thread only

proc retentionWorker(a: RetentionArgs) {.thread.} =
  try:
    a.removed[] = applyRetention(a.root, a.lim, getTime(), a.cancel)
  except CatchableError:
    discard
  a.done[].store true

proc reapRetention*(): int =
  ## Joins the finished workers (does not block); gives how many versions they
  ## deleted.
  for i in countdown(retentionJobs.high, 0):
    if retentionJobs[i].done.load:
      joinThread retentionJobs[i].thread
      result += retentionJobs[i].removed
      retentionJobs.delete(i)

proc retentionRunning*(): bool = retentionJobs.len > 0

proc startRetention*(root: string, lim: RetentionLimits): bool =
  ## Applies the limits on a worker thread (false when it could not start or
  ## there is no history).
  discard reapRetention()
  if not dirExists(root): return false
  let job = RetentionJob()
  try:
    createThread(job.thread, retentionWorker,
                 RetentionArgs(root: root, lim: lim, cancel: addr job.cancel,
                               done: addr job.done, removed: addr job.removed))
  except CatchableError:
    return false
  retentionJobs.add job
  true

proc waitRetention*(timeoutMs: int): bool =
  ## Waits up to `timeoutMs` for the workers (shutdown, tests); false when one
  ## is still running.
  let deadline = getMonoTime() + initDuration(milliseconds = timeoutMs)
  while true:
    discard reapRetention()
    if retentionJobs.len == 0: return true
    if getMonoTime() >= deadline: return false
    sleep 5

proc cancelRetention*() =
  ## Asks the workers to stop (they do at the next unit).
  for job in retentionJobs: job.cancel.store true

proc shutdownRetention*() =
  ## Asks the workers to stop and waits a moment for them.
  cancelRetention()
  discard waitRetention(2_000)

proc copyName*(original: string, time: float): string =
  ## `<name>.<yyyyMMdd-HHmmss><ext>` beside `original` (Save as copy of a version).
  let (d, name, ext) = splitFile(original)
  let stamp = fromUnixFloat(time).local.format("yyyyMMdd-HHmmss")
  result = d / name & "." & stamp & ext
  var n = 2
  while (fileExists(result) or symlinkExists(result) or dirExists(result)) and n < 1000:
    result = d / name & "." & stamp & "-" & $n & ext
    inc n
