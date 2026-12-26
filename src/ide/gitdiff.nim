## Asynchronous and synchronous git diff gutter & current-branch queries.
##
## * Pure unified-0 diff parser (`parseUnifiedZeroDiff`), synchronous helpers
##   (`gitAvailable`, `queryGitBranchSync`, `queryGitDiffSync`) backed by
##   `runGit` (`proctree.runChildCapture`), and a single on-demand worker thread that
##   posts results back to the UI thread via `setGitPosters`.
## * Zero UI / SDL / nimvcl imports and zero `std/re` / `std/nre`.
## * Call `requestGitDiff`, `requestGitBranch`, `deliverGitDiff`,
##   `deliverGitBranch`, `resetGitDiff`, and `shutdownGitDiff` from the UI thread.

import std/[os, strutils, tables, locks, atomics]
import ./[fileio, proctree]

type
  GitLineKind* = enum
    glAdded, glModified, glDeleted

  GitDiffReply* = object
    gen*: int
    file*: string
    inRepo*: bool
    diffs*: Table[int, GitLineKind]

  GitBranchReply* = object
    gen*: int
    dir*: string
    inRepo*: bool
    branch*: string

  GitHeadReply* = object
    gen*: int
    file*, content*, error*: string

  GitHeadPoster* = proc(r: sink GitHeadReply) {.nimcall, gcsafe.}
  GitHeadCallback* = proc(content, error: string)
  GitDiffPoster* = proc(r: sink GitDiffReply) {.nimcall, gcsafe.}
  GitBranchPoster* = proc(r: sink GitBranchReply) {.nimcall, gcsafe.}
  GitDiffCallback* = proc(file: string, inRepo: bool, diffs: Table[int, GitLineKind])
  GitBranchCallback* = proc(dir: string, inRepo: bool, branch: string)

proc gitConfigDirs*(dir: string): seq[string] =
  ## Where the Git configuration for `dir` lies when that is not the `.git` folder
  ## it sees: a worktree or submodule has a `.git` file that names another folder,
  ## and `.git` can be a link. Empty for an ordinary repository, or without one.
  result = @[]
  proc firstLine(file: string): string =
    try:
      if isRegularFile(file) and getFileSize(file) <= 65536: readFile(file).splitLines()[0].strip else: ""
    except CatchableError: ""
  proc at(base, path: string): string = resolveDestination(if path.isAbsolute: path else: base / path)
  var cur = resolveDestination(dir)
  while cur.len > 0:
    let dotGit = cur / ".git"
    if symlinkExists(dotGit) or fileExists(dotGit) or dirExists(dotGit):
      var gitDir = resolveDestination(dotGit)
      if not dirExists(gitDir):
        let line = firstLine(gitDir)
        if not line.startsWith("gitdir:"): return
        gitDir = at(cur, line["gitdir:".len .. ^1].strip)
      if not sameDestination(gitDir, dotGit): result.add gitDir
      let common = firstLine(gitDir / "commondir")
      if common.len > 0: result.add at(gitDir, common)
      return
    let up = folderAbove(cur)
    if up == cur: return
    cur = up

# ----------------------------------------------------------------- pure parser

proc parseHunkSpan(s: string; startLine, count: var int): bool =
  ## Parses `start[,count]` from a unified diff hunk header (`count` defaults to 1).
  if s.len == 0: return false
  let comma = s.find(',')
  try:
    if comma < 0:
      startLine = parseInt(s)
      count = 1
    else:
      if comma == 0 or comma == s.high: return false
      startLine = parseInt(s[0 ..< comma])
      count = parseInt(s[comma + 1 .. ^1])
  except ValueError:
    return false
  startLine >= 0 and count >= 0

const
  MaxDiffEntries* = 200_000
    ## The most changed lines a diff may mark: a hunk header is tiny but its count
    ## is expanded line by line, so a diff that claims more is skipped whole.
  MaxDiffLine = 100_000_000
    ## Line numbers (and counts) beyond this are not a real file's.

proc parseUnifiedZeroDiff*(output: string): Table[int, GitLineKind] =
  ## Parses `git diff --unified=0 --no-color` hunk headers into 0-based line kinds.
  ## A diff with more than `MaxDiffEntries` marked lines, or with numbers no file
  ## has, gives no marks at all (never a partial picture, never a huge table).
  result = initTable[int, GitLineKind]()
  var expanded = 0
  for rawLine in output.splitLines:
    if not rawLine.startsWith("@@ -"): continue
    let closeIdx = rawLine.find(" @@", 4)
    if closeIdx < 0: continue
    let header = rawLine[4 ..< closeIdx]
    let sp = header.find(' ')
    if sp <= 0: continue
    let oldPart = header[0 ..< sp]
    let newPart = header[sp + 1 .. ^1]
    if not newPart.startsWith("+"): continue
    var oldStart, oldCount, newStart, newCount: int
    if not parseHunkSpan(oldPart, oldStart, oldCount): continue
    if not parseHunkSpan(newPart[1 .. ^1], newStart, newCount): continue
    if newStart > MaxDiffLine or newCount > MaxDiffLine or oldCount > MaxDiffLine:
      return initTable[int, GitLineKind]()
    expanded += max(newCount, 1)
    if expanded > MaxDiffEntries: return initTable[int, GitLineKind]()

    if oldCount == 0 and newCount > 0:
      let base = max(newStart - 1, 0)
      for i in 0 ..< newCount:
        result[base + i] = glAdded
    elif oldCount > 0 and newCount == 0:
      let ln = max(newStart - 1, 0)
      if ln notin result:
        result[ln] = glDeleted
    elif oldCount > 0 and newCount > 0:
      let base = max(newStart - 1, 0)
      let modCount = min(oldCount, newCount)
      for i in 0 ..< modCount:
        result[base + i] = glModified
      for i in modCount ..< newCount:
        result[base + i] = glAdded

# --------------------------------------------------------- synchronous helpers

proc gitAvailable*(): bool =
  ## Returns true when the `git` executable is available on PATH.
  findExe("git").len > 0

proc hasGitDir*(startDir: string): bool =
  ## Fast pure-Nim check for whether `startDir` lies inside a git working tree
  ## (a `.git` directory or worktree/submodule `.git` file in `startDir` or any
  ## ancestor). Avoids spawning `git` for projects outside git repos.
  if startDir.len == 0: return false
  var cur = normalizedPath(absolutePath(startDir))
  while cur.len > 0:
    let dotGit = cur / ".git"
    if dirExists(dotGit) or fileExists(dotGit):
      return true
    let parent = folderAbove(cur)
    if parent == cur or parent.len == 0: break
    cur = parent
  false

proc runGit*(args: openArray[string], workDir: string, timeoutMs = 10_000,
             maxBytes = 1024 * 1024, cancel: ptr Atomic[bool] = nil,
             stdoutOnly = false, gitExe = "git"): ChildCapture =
  ## Every Git command of the IDE runs through here. They run by themselves when
  ## a folder is opened, so the repository's own configuration must not name a
  ## program for them to start: `core.fsmonitor` may be a hook command.
  runChildCapture(gitExe, @["-c", "core.fsmonitor=false"] & @args, workDir,
                  timeoutMs, maxBytes, cancel, stdoutOnly)

proc queryGitBranchSync*(dir: string, timeoutMs = 2000): tuple[inRepo: bool, branch: string] =
  ## Queries the current git branch for `dir` (or `@<short-sha>` when detached).
  ## Never raises.
  result = (false, "")
  if dir.len == 0 or not dirExists(dir) or not hasGitDir(dir) or not gitAvailable():
    return
  try:
    let r = runGit(["rev-parse", "--abbrev-ref", "HEAD"],
                   dir, timeoutMs = timeoutMs, maxBytes = 4096)
    if r.ok and r.exitCode == 0:
      let b = r.output.strip()
      if b == "HEAD":
        let sha = runGit(["rev-parse", "--short", "HEAD"],
                         dir, timeoutMs = timeoutMs, maxBytes = 4096)
        if sha.ok and sha.exitCode == 0:
          let s = sha.output.strip()
          if s.len > 0:
            return (true, "@" & s)
        return (true, "HEAD")
      return (true, b)
  except CatchableError:
    discard

const MaxDiffBytes = 512 * 1024      # a longer diff gives no marks

proc queryGitDiffSync*(file: string, timeoutMs = 3000): tuple[inRepo: bool, diffs: Table[int, GitLineKind]] =
  ## Queries working-tree line diffs for `file` against `HEAD`/index.
  ## Never raises.
  result = (false, initTable[int, GitLineKind]())
  if file.len == 0 or not fileExists(file) or not hasGitDir(parentDir(file)) or not gitAvailable():
    return
  try:
    let dir = parentDir(file)
    let name = extractFilename(file)
    var r = runGit(["diff", "--unified=0", "--no-color", "--no-ext-diff", "--no-textconv", "HEAD", "--", name],
                   dir, timeoutMs = timeoutMs, maxBytes = MaxDiffBytes + 1)
    if not (r.ok and r.exitCode == 0):
      # Unborn branch (no HEAD commit yet): fall back to index diff
      r = runGit(["diff", "--unified=0", "--no-color", "--no-ext-diff", "--no-textconv", "--", name],
                 dir, timeoutMs = timeoutMs, maxBytes = MaxDiffBytes + 1)
    if r.ok and r.exitCode == 0:
      if r.output.len > MaxDiffBytes: return (true, initTable[int, GitLineKind]())   # cut off
      return (true, parseUnifiedZeroDiff(r.output))
  except CatchableError:
    discard

const MaxCompareBytes* = 16 * 1024 * 1024

proc queryGitHeadSync*(file: string, timeoutMs = 3000, maxBytes = MaxCompareBytes):
    tuple[content, error: string] =
  ## Use Git's ./ syntax relative to the file's own directory, including
  ## nested worktrees. Never strip whitespace or present a truncated blob.
  try:
    if not gitAvailable(): return ("", "Git was not found on PATH")
    let dir = file.parentDir
    if not hasGitDir(dir): return ("", "This file is outside a Git working tree")
    let r = runGit(["show", "--no-textconv", "HEAD:./" & file.extractFilename, "--"],
                   dir, timeoutMs, maxBytes + 1, stdoutOnly = true)
    if r.timedOut: return ("", "Reading Git HEAD timed out")
    if not r.ok: return ("", "Cannot read Git HEAD")
    if r.exitCode != 0:
      let head = runGit(["rev-parse", "--verify", "HEAD"], dir, timeoutMs)
      if not head.ok or head.exitCode != 0:
        return ("", "No commit at Git HEAD")
      return ("", "Cannot find this file at Git HEAD (it may be untracked)")
    if r.output.len > maxBytes: return ("", "Git HEAD file is too large to compare")
    return (r.output, "")
  except CatchableError as e:
    return ("", "Cannot read Git HEAD: " & e.msg)

# -------------------------------------------------- async worker & UI delivery

type
  TrackEntry = object
    serial: int
    postedSerial: int
    postedCount: int
    deliveredCount: int

var
  workLock: Lock
  workCond: Cond
  workerThread: Thread[void]
  workerStarted: bool
  workerStop: bool
  generation: Atomic[int]

  pendingHeads: seq[string]               ## guarded by workLock
  headTrack: Table[string, TrackEntry]    ## guarded by workLock
  headPoster: GitHeadPoster               ## guarded by workLock
  pendingDiffs: seq[string]               ## guarded by workLock
  pendingBranches: seq[string]            ## guarded by workLock
  diffTrack: Table[string, TrackEntry]    ## guarded by workLock
  branchTrack: Table[string, TrackEntry]  ## guarded by workLock

  diffPoster: GitDiffPoster               ## guarded by workLock
  branchPoster: GitBranchPoster           ## guarded by workLock

  # UI-thread-only callback maps
  headCallbacks: Table[string, GitHeadCallback]
  diffCallbacks: Table[string, GitDiffCallback]
  branchCallbacks: Table[string, GitBranchCallback]

initLock(workLock)
initCond(workCond)

proc currentGen(): int = generation.load

proc normKey(path: string): string =
  if path.len == 0: return ""
  try:
    result = normalizePathEnd(normalizedPath(absolutePath(path)), trailingSep = false)
  except CatchableError:
    result = normalizePathEnd(normalizedPath(path), trailingSep = false)

proc workerLoop() {.thread.} =
  {.cast(gcsafe).}:
    while true:
      var isHead, isDiff: bool
      var key = ""
      var reqGen = 0
      var snapSerial = 0
      withLock workLock:
        while not workerStop and pendingHeads.len == 0 and
            pendingDiffs.len == 0 and pendingBranches.len == 0:
          wait(workCond, workLock)
        if workerStop:
          break
        reqGen = currentGen()
        if pendingHeads.len > 0:
          isHead = true
          key = pendingHeads[0]
          pendingHeads.delete(0)
          snapSerial = headTrack.getOrDefault(key).serial
        elif pendingDiffs.len > 0:
          isDiff = true
          key = pendingDiffs[0]
          pendingDiffs.delete(0)
          snapSerial = diffTrack.getOrDefault(key).serial
        else:
          isDiff = false
          key = pendingBranches[0]
          pendingBranches.delete(0)
          snapSerial = branchTrack.getOrDefault(key).serial

      if isHead:
        let res = queryGitHeadSync(key)
        var posterFn: GitHeadPoster
        withLock workLock:
          if not workerStop and reqGen == currentGen() and
              key in headTrack and headTrack[key].serial == snapSerial:
            headTrack[key].postedSerial = snapSerial
            inc headTrack[key].postedCount
            posterFn = headPoster
        if posterFn != nil:
          posterFn(GitHeadReply(gen: reqGen, file: key, content: res.content, error: res.error))
      elif isDiff:
        let res = queryGitDiffSync(key)
        var posterFn: GitDiffPoster = nil
        withLock workLock:
          if not workerStop and reqGen == currentGen():
            if key in diffTrack and diffTrack[key].serial == snapSerial:
              diffTrack[key].postedSerial = snapSerial
              inc diffTrack[key].postedCount
              posterFn = diffPoster
        if posterFn != nil:
          posterFn(GitDiffReply(gen: reqGen, file: key, inRepo: res.inRepo, diffs: res.diffs))
      else:
        let res = queryGitBranchSync(key)
        var posterFn: GitBranchPoster = nil
        withLock workLock:
          if not workerStop and reqGen == currentGen():
            if key in branchTrack and branchTrack[key].serial == snapSerial:
              branchTrack[key].postedSerial = snapSerial
              inc branchTrack[key].postedCount
              posterFn = branchPoster
        if posterFn != nil:
          posterFn(GitBranchReply(gen: reqGen, dir: key, inRepo: res.inRepo, branch: res.branch))

proc ensureWorkerLocked(): bool =
  if workerStop: return false
  if not workerStarted:
    try:
      createThread(workerThread, workerLoop)
      workerStarted = true
    except CatchableError:
      return false
  true

proc enqueueRequest(key: string; queue: var seq[string];
                    track: var Table[string, TrackEntry]): bool =
  if not ensureWorkerLocked(): return false
  var entry = track.getOrDefault(key)
  inc entry.serial
  track[key] = entry
  if key notin queue:
    queue.add(key)
  signal(workCond)
  true

proc advanceDelivery(key: string; track: var Table[string, TrackEntry]): bool =
  if key notin track: return false
  var entry = track[key]
  inc entry.deliveredCount
  if entry.deliveredCount == entry.postedCount and entry.postedSerial == entry.serial:
    track.del(key)
    return true
  track[key] = entry
  false

proc setGitPosters*(onDiff: GitDiffPoster, onBranch: GitBranchPoster,
                    onHead: GitHeadPoster = nil) =
  ## Installs the thread-safe UI posters used by the worker thread.
  withLock workLock:
    diffPoster = onDiff
    branchPoster = onBranch
    headPoster = onHead

proc deliverGitHead*(r: GitHeadReply) =
  {.cast(gcsafe).}:
    if r.gen != currentGen(): return
    withLock workLock:
      if not advanceDelivery(r.file, headTrack): return
    var cb: GitHeadCallback
    if headCallbacks.pop(r.file, cb) and cb != nil:
      cb(r.content, r.error)

proc requestGitHead*(file: string, cb: GitHeadCallback) =
  ## UI thread. Explicit comparisons take priority over queued gutter refreshes.
  if cb == nil: return
  let key = normKey(file)
  var queued = false
  withLock workLock:
    if key.len > 0 and headPoster != nil:
      queued = enqueueRequest(key, pendingHeads, headTrack)
  if queued: headCallbacks[key] = cb
  else: cb("", "Cannot start the Git HEAD query")

proc deliverGitDiff*(r: GitDiffReply) =
  ## UI thread: delivers a diff reply unless dropped by generation or coalescing.
  {.cast(gcsafe).}:
    if r.gen != currentGen(): return
    var deliverNow = false
    withLock workLock:
      deliverNow = advanceDelivery(r.file, diffTrack)
    if not deliverNow: return
    var cb: GitDiffCallback
    if diffCallbacks.pop(r.file, cb) and cb != nil:
      cb(r.file, r.inRepo, r.diffs)

proc deliverGitBranch*(r: GitBranchReply) =
  ## UI thread: delivers a branch reply unless dropped by generation or coalescing.
  {.cast(gcsafe).}:
    if r.gen != currentGen(): return
    var deliverNow = false
    withLock workLock:
      deliverNow = advanceDelivery(r.dir, branchTrack)
    if not deliverNow: return
    var cb: GitBranchCallback
    if branchCallbacks.pop(r.dir, cb) and cb != nil:
      cb(r.dir, r.inRepo, r.branch)

proc requestGitDiff*(file: string, cb: GitDiffCallback) =
  ## UI thread: queues an async git diff query; rapid saves coalesce per file.
  if file.len == 0 or cb == nil: return
  let key = normKey(file)
  if key.len == 0: return
  if not hasGitDir(parentDir(key)):
    cb(key, false, initTable[int, GitLineKind]())
    return
  diffCallbacks[key] = cb
  var queued = false
  withLock workLock:
    if diffPoster != nil:
      queued = enqueueRequest(key, pendingDiffs, diffTrack)
  if not queued:
    diffCallbacks.del(key)

proc requestGitBranch*(dir: string, cb: GitBranchCallback) =
  ## UI thread: queues an async git branch query; rapid requests coalesce per dir.
  if dir.len == 0 or cb == nil: return
  let key = normKey(dir)
  if key.len == 0: return
  if not hasGitDir(key):
    cb(key, false, "")
    return
  branchCallbacks[key] = cb
  var queued = false
  withLock workLock:
    if branchPoster != nil:
      queued = enqueueRequest(key, pendingBranches, branchTrack)
  if not queued:
    branchCallbacks.del(key)

proc resetGitDiff*() =
  ## UI thread: bumps the generation counter and drops pending work and callbacks.
  discard generation.fetchAdd(1)
  withLock workLock:
    pendingHeads.setLen(0)
    headTrack.clear()
    pendingDiffs.setLen(0)
    pendingBranches.setLen(0)
    diffTrack.clear()
    branchTrack.clear()
  headCallbacks.clear()
  diffCallbacks.clear()
  branchCallbacks.clear()

proc shutdownGitDiff*() =
  ## UI thread: stops and joins the worker thread cleanly, dropping pending work.
  discard generation.fetchAdd(1)
  var needJoin = false
  withLock workLock:
    pendingHeads.setLen(0)
    headTrack.clear()
    pendingDiffs.setLen(0)
    pendingBranches.setLen(0)
    diffTrack.clear()
    branchTrack.clear()
    if workerStarted:
      workerStop = true
      signal(workCond)
      needJoin = true
  if needJoin:
    joinThread(workerThread)
    withLock workLock:
      workerStarted = false
      workerStop = false
  headCallbacks.clear()
  diffCallbacks.clear()
  branchCallbacks.clear()
