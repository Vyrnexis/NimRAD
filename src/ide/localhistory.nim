## Local history of saved versions: the store, without any UI.
##
## Every successful save also keeps the saved file under
## `<base>/history/<project key>/<unit>/<UTC time>.nim` (or `.nif` for a form
## file), `<base>` being the folder of the settings file and the project key
## the one of `recovery.projectKey`. A save identical to the newest kept
## version of that file is skipped (compared byte for byte, which needs no
## hash). The Terminal keeps its history files (`<sha1>.txt`) in the same
## `history` folder; this module only ever touches the project folders.
##
## Retention (`applyRetention`): at most `maxVersions` versions per file,
## nothing older than `maxDays`, at most `maxBytes` per project; the oldest go
## first. It only uses plain values, so it can run on a worker thread
## (`startRetention`).

import std/[os, times, algorithm, atomics, monotimes, math]
import ./[fileio, recovery]

const
  StampFormat = "yyyyMMdd'T'HHmmssfff'Z'"

type
  HistoryVersion* = object
    path*: string     ## the kept file
    unit*: string     ## the folder it is in (the unit's safe name)
    ext*: string      ## ".nim" or ".nif"
    time*: float      ## when it was saved (seconds since the epoch)
    size*: int64

  RetentionLimits* = object
    maxVersions*, maxDays*: int
    maxBytes*: int64

proc historyRoot*(base, projectFile: string): string =
  ## Where the history of the project `projectFile` (its `.nimproj`) goes.
  base / "history" / projectKey(projectFile)

proc unitDir*(root, unit: string): string = root / safeName(unit)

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
  if not isStoreDir(dir): return
  let unit = dir.extractFilename
  for kind, path in walkDir(dir):
    if kind != pcFile: continue
    let (_, name, ext) = splitFile(path)
    if ext notin [".nim", ".nif"]: continue
    var t: float
    if not parseStamp(name, t): continue
    var size = 0'i64
    try: size = getFileSize(path)
    except OSError: continue
    result.add HistoryVersion(path: path, unit: unit, ext: ext, time: t, size: size)
  result.sort(proc(a, b: HistoryVersion): int =
    result = cmp(b.time, a.time)
    if result == 0: result = cmp(b.path, a.path))

proc listVersions*(root, unit: string, ext = ""): seq[HistoryVersion] =
  ## The kept versions of `unit` (only those of `ext` when given), newest first.
  for v in versionsIn(unitDir(root, unit)):
    if ext.len == 0 or v.ext == ext: result.add v

proc addVersion*(root, unit, ext, content: string, now = getTime()): string =
  ## Keeps `content` as the newest version of `unit`'s `ext` file. Gives the
  ## path, or "" when it equals the newest kept version (nothing written).
  ## Raises on a write error.
  let dir = unitDir(root, unit)
  let all = listVersions(root, unit)
  var newest = -1
  for i, v in all:
    if v.ext == ext:
      newest = i
      break
  if newest >= 0 and all[newest].size == content.len:
    try:
      if readFile(all[newest].path) == content: return ""
    except CatchableError: discard
  privateStore(dir, 3)
  # whole milliseconds (the precision of the names), later than every kept
  # version of the unit, so its versions stay in save order
  var ms = now.toUnix * 1000 + now.nanosecond div 1_000_000
  if all.len > 0: ms = max(ms, int64(round(all[0].time * 1000)) + 1)
  result = dir / stampName(fromUnix(ms div 1000) + initDuration(milliseconds = ms mod 1000)) & ext
  while fileExists(result):
    inc ms
    result = dir / stampName(fromUnix(ms div 1000) + initDuration(milliseconds = ms mod 1000)) & ext
  writePrivateFile(result, content)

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

proc pruneUnit*(root, unit, ext: string, maxVersions: int): int =
  ## Keeps the newest `maxVersions` versions of one file; gives how many went.
  let vs = listVersions(root, unit, ext)
  for i in max(maxVersions, 0) ..< vs.len:
    if removeQuietly(vs[i].path): inc result

proc applyRetention*(root: string, lim: RetentionLimits, now = getTime(),
                     cancel: ptr Atomic[bool] = nil): int =
  ## Applies the limits to the whole project history in `root`; gives how many
  ## versions were deleted. Empty unit folders go too. Errors are ignored.
  if not isStoreDir(root): return
  let cutoff = now.toUnixFloat - lim.maxDays.float * 86400.0
  var kept: seq[HistoryVersion]
  var units: seq[string]
  for kind, path in walkDir(root):
    if kind == pcDir: units.add path
  for dir in units:
    if cancel != nil and cancel[].load: return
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
        if removeQuietly(v.path): inc result
      else:
        kept.add v
  if lim.maxBytes > 0:
    var total = 0'i64
    for v in kept: total += v.size
    if total > lim.maxBytes:
      kept.sort(proc(a, b: HistoryVersion): int = cmp(a.time, b.time))   # oldest first
      for v in kept:
        if total <= lim.maxBytes: break
        if cancel != nil and cancel[].load: return
        if removeQuietly(v.path):
          inc result
          total -= v.size
  for dir in units:
    try:
      var empty = true
      for _ in walkDir(dir):
        empty = false
        break
      if empty: removeDir dir
    except OSError: discard
  try:
    var empty = true
    for _ in walkDir(root):
      empty = false
      break
    if empty: removeDir root
  except OSError: discard

proc clearHistory*(root: string): int =
  ## Deletes the whole history of the project; gives how many versions went.
  if not isStoreDir(root): return
  for kind, path in walkDir(root):
    if kind == pcDir: result += versionsIn(path).len
  try: removeDir root
  except OSError: discard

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

proc shutdownRetention*() =
  ## Asks the workers to stop and waits a moment for them.
  for job in retentionJobs: job.cancel.store true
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
