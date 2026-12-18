## Serialized background worker for the Git Changes panel.
##
## * Zero UI / SDL / nimvcl imports; posts replies back to the UI thread via
##   `setGitChangesPoster` (installed by `mainform.nim` with `runOnUi`).
## * All requests carry immutable value inputs (never `IdeForm`, `UnitEditor`,
##   or UI closures across threads). Callbacks live strictly on the UI thread.
## * Serializes all Git status, diff, stage, and unstage commands on one
##   on-demand worker thread so Git index mutations never race each other:
##   - Stage / unstage mutations execute strictly FIFO (never coalesced away).
##   - Diff loads occupy a latest-wins slot behind queued mutations.
##   - Status refreshes coalesce into a single latest-wins slot behind
##     mutations and diffs.
## * Generation counter + reset/shutdown guards drop stale replies cleanly.

import std/[os, sets, tables, locks, atomics, monotimes, times]
import ./[gitchanges, gitdiff]

const
  DefaultGitChangesStatusTimeoutMs* = 5_000
  DefaultGitChangesDiffTimeoutMs* = 5_000
  DefaultGitChangesOpTimeoutMs* = 60_000

type
  GitChangesJobKind* = enum
    gcjStatus
    gcjDiff
    gcjStage
    gcjUnstage

  GitStatusRequest = object
    reqId: int
    dir: string
    timeoutMs: int
    gitExe: string

  GitDiffRequest = object
    reqId: int
    dir: string
    snapshot: GitStatusSnapshot
    entry: GitChangeEntry
    timeoutMs: int
    maxBytes: int
    gitExe: string

  GitMutationRequest = object
    reqId: int
    kind: GitChangesJobKind       ## gcjStage or gcjUnstage
    dir: string
    snapshot: GitStatusSnapshot
    entries: seq[GitChangeEntry]
    unsavedKeys: HashSet[string]
    timeoutMs: int
    gitExe: string

  GitChangesReply* = object
    gen*: int
    reqId*: int
    dir*: string
    case kind*: GitChangesJobKind
    of gcjStatus:
      snapshot*: GitStatusSnapshot
    of gcjDiff:
      entry*: GitChangeEntry
      diff*: GitDiffSides
    of gcjStage, gcjUnstage:
      opResult*: GitOpResult

  GitChangesPoster* = proc(reply: sink GitChangesReply) {.nimcall, gcsafe.}
  GitStatusCallback* = proc(reqId: int, dir: string, snapshot: GitStatusSnapshot)
  GitDiffCallback* = proc(reqId: int, dir: string, entry: GitChangeEntry, diff: GitDiffSides)
  GitMutationCallback* = proc(reqId: int, kind: GitChangesJobKind, dir: string, res: GitOpResult)

var
  workLock: Lock
  workCond: Cond
  workerThread: Thread[void]
  workerStarted: bool
  workerStop: bool
  workerBusy: bool                     ## guarded by workLock
  generation: Atomic[int]
  cancelFlag: Atomic[bool]             ## set while shutting down
  readCancelFlag: Atomic[bool]         ## per-read-job token (status/diff): cleared when the worker
                                       ## takes a job (under workLock), set by reset/shutdown
                                       ## (under workLock): kills the running read-only Git child
  opCancelFlag: Atomic[bool]           ## per-mutation token: cleared when the worker takes a
                                       ## mutation (under workLock), set by reset/shutdown
                                       ## (under workLock); checked right before `git add`/`reset`

  nextReqId: int                       ## guarded by workLock
  latestStatusReqId: int               ## guarded by workLock
  latestDiffReqId: int                 ## guarded by workLock

  pendingOps: seq[GitMutationRequest]  ## guarded by workLock (FIFO)
  hasPendingDiff: bool                 ## guarded by workLock
  pendingDiff: GitDiffRequest          ## guarded by workLock
  hasPendingStatus: bool               ## guarded by workLock
  pendingStatus: GitStatusRequest      ## guarded by workLock

  poster: GitChangesPoster             ## guarded by workLock

  # UI-thread-only callback state
  latestStatusCbId: int
  latestStatusCb: GitStatusCallback
  latestDiffCbId: int
  latestDiffCb: GitDiffCallback
  mutationCallbacks: Table[int, GitMutationCallback]

initLock(workLock)
initCond(workCond)

proc currentGen(): int {.inline.} = generation.load

proc snapshotMetadataCopy(snap: GitStatusSnapshot): GitStatusSnapshot =
  ## Copies snapshot metadata and staged/unstaged entries without large
  ## in-memory editor texts from `unsaved`.
  result = GitStatusSnapshot(
    state: snap.state,
    error: snap.error,
    repoRoot: snap.repoRoot,
    indexPath: snap.indexPath,
    indexStamp: snap.indexStamp,
    gitDir: snap.gitDir,
    branch: snap.branch,
    hasHead: snap.hasHead,
    staged: snap.staged,
    unstaged: snap.unstaged
  )

proc workerLoop() {.thread.} =
  {.cast(gcsafe).}:
    while true:
      var jobKind = gcjStatus
      var reqGen = 0
      var opReq: GitMutationRequest
      var diffReq: GitDiffRequest
      var statusReq: GitStatusRequest

      withLock workLock:
        while not workerStop and pendingOps.len == 0 and
            not hasPendingDiff and not hasPendingStatus:
          wait(workCond, workLock)
        if workerStop:
          workerBusy = false
          break
        workerBusy = true
        reqGen = currentGen()
        if pendingOps.len > 0:
          opReq = move pendingOps[0]
          pendingOps.delete(0)
          opCancelFlag.store(false)
          jobKind = opReq.kind
        elif hasPendingDiff:
          diffReq = move pendingDiff
          pendingDiff = default(GitDiffRequest)
          hasPendingDiff = false
          readCancelFlag.store(false)
          jobKind = gcjDiff
        else:
          statusReq = move pendingStatus
          pendingStatus = default(GitStatusRequest)
          hasPendingStatus = false
          readCancelFlag.store(false)
          jobKind = gcjStatus

      try:
        case jobKind
        of gcjStatus:
          var snap: GitStatusSnapshot
          try:
            snap = buildGitStatusSnapshot(statusReq.dir, @[],
                                          timeoutMs = statusReq.timeoutMs,
                                          gitExe = statusReq.gitExe,
                                          cancel = addr readCancelFlag)
          except CatchableError as e:
            snap = GitStatusSnapshot(state: grsError, error: "Git status error: " & e.msg)
          var posterFn: GitChangesPoster = nil
          withLock workLock:
            if not workerStop and reqGen == currentGen() and
                statusReq.reqId == latestStatusReqId:
              posterFn = poster
          if posterFn != nil:
            posterFn(GitChangesReply(
              gen: reqGen,
              reqId: statusReq.reqId,
              dir: statusReq.dir,
              kind: gcjStatus,
              snapshot: move snap
            ))

        of gcjDiff:
          var diff: GitDiffSides
          try:
            diff = loadChangeDiffSync(diffReq.snapshot, diffReq.entry,
                                      timeoutMs = diffReq.timeoutMs,
                                      maxBytes = diffReq.maxBytes,
                                      gitExe = diffReq.gitExe,
                                      cancel = addr readCancelFlag)
            alignDiffSides(diff)         # the expensive part stays off the UI thread
          except CatchableError as e:
            diff = GitDiffSides(ok: false, error: "Cannot load Git diff: " & e.msg)
          var posterFn: GitChangesPoster = nil
          withLock workLock:
            if not workerStop and reqGen == currentGen() and
                diffReq.reqId == latestDiffReqId:
              posterFn = poster
          if posterFn != nil:
            posterFn(GitChangesReply(
              gen: reqGen,
              reqId: diffReq.reqId,
              dir: diffReq.dir,
              kind: gcjDiff,
              entry: move diffReq.entry,
              diff: move diff
            ))

        of gcjStage, gcjUnstage:
          var res: GitOpResult
          if cancelFlag.load or opCancelFlag.load or reqGen != currentGen():
            # Shutting down, or the project was closed since the request was
            # taken: never start an index change nobody is waiting for.
            res = GitOpResult(ok: false, message: "Cancelled")
          else:
            try:
              if jobKind == gcjStage:
                res = stageEntriesSync(opReq.snapshot, opReq.entries,
                                       unsavedKeys = opReq.unsavedKeys,
                                       timeoutMs = opReq.timeoutMs,
                                       gitExe = opReq.gitExe,
                                       cancel = addr opCancelFlag)
              else:
                res = unstageEntriesSync(opReq.snapshot, opReq.entries,
                                         timeoutMs = opReq.timeoutMs,
                                         gitExe = opReq.gitExe,
                                         cancel = addr opCancelFlag)
            except CatchableError as e:
              let verb = if jobKind == gcjStage: "Stage" else: "Unstage"
              res = GitOpResult(ok: false, message: verb & " failed: " & e.msg)
          var posterFn: GitChangesPoster = nil
          withLock workLock:
            if not workerStop and reqGen == currentGen():
              posterFn = poster
          if posterFn != nil:
            if jobKind == gcjStage:
              posterFn(GitChangesReply(
                gen: reqGen,
                reqId: opReq.reqId,
                dir: opReq.dir,
                kind: gcjStage,
                opResult: move res
              ))
            else:
              posterFn(GitChangesReply(
                gen: reqGen,
                reqId: opReq.reqId,
                dir: opReq.dir,
                kind: gcjUnstage,
                opResult: move res
              ))
      finally:
        withLock workLock:
          workerBusy = false

proc ensureWorkerLocked(): bool =
  if workerStop: return false
  if not workerStarted:
    try:
      createThread(workerThread, workerLoop)
      workerStarted = true
    except CatchableError:
      return false
  true

proc setGitChangesPoster*(p: GitChangesPoster) =
  ## Installs the thread-safe UI poster used by the Git Changes worker thread.
  withLock workLock:
    poster = p

proc deliverGitChangesReply*(reply: GitChangesReply) =
  ## UI thread only: dispatches a worker reply to its registered callback
  ## unless invalidated by generation reset/shutdown or superseded by a newer request.
  {.cast(gcsafe).}:
    if reply.gen != currentGen(): return
    case reply.kind
    of gcjStatus:
      if reply.reqId == latestStatusCbId and latestStatusCb != nil:
        let cb = move latestStatusCb
        latestStatusCb = nil
        cb(reply.reqId, reply.dir, reply.snapshot)
    of gcjDiff:
      if reply.reqId == latestDiffCbId and latestDiffCb != nil:
        let cb = move latestDiffCb
        latestDiffCb = nil
        cb(reply.reqId, reply.dir, reply.entry, reply.diff)
    of gcjStage, gcjUnstage:
      var cb: GitMutationCallback
      if mutationCallbacks.pop(reply.reqId, cb) and cb != nil:
        cb(reply.reqId, reply.kind, reply.dir, reply.opResult)

proc requestGitChangesStatus*(dir: string, cb: GitStatusCallback,
                              timeoutMs = DefaultGitChangesStatusTimeoutMs,
                              gitExe = "git"): int =
  ## UI thread: queues a coalesced status refresh on the serialized worker.
  ## Returns the positive request ID on success, or 0 when unavailable.
  if cb == nil: return 0
  let exe = if gitExe.len > 0: gitExe else: "git"
  let tmo = if timeoutMs > 0: timeoutMs else: DefaultGitChangesStatusTimeoutMs
  withLock workLock:
    if poster != nil and ensureWorkerLocked():
      inc nextReqId
      result = nextReqId
      latestStatusReqId = result
      pendingStatus = GitStatusRequest(
        reqId: result,
        dir: dir,
        timeoutMs: tmo,
        gitExe: exe
      )
      hasPendingStatus = true
      signal(workCond)
  if result > 0:
    latestStatusCbId = result
    latestStatusCb = cb

proc requestGitChangesDiff*(dir: string, snapshot: GitStatusSnapshot,
                            entry: GitChangeEntry, cb: GitDiffCallback,
                            timeoutMs = DefaultGitChangesDiffTimeoutMs,
                            maxBytes = MaxCompareBytes,
                            gitExe = "git"): int =
  ## UI thread: queues a latest-wins diff load on the serialized worker.
  ## Returns the positive request ID on success, or 0 when unavailable.
  if cb == nil: return 0
  let exe = if gitExe.len > 0: gitExe else: "git"
  let tmo = if timeoutMs > 0: timeoutMs else: DefaultGitChangesDiffTimeoutMs
  let snapCopy = snapshotMetadataCopy(snapshot)
  withLock workLock:
    if poster != nil and ensureWorkerLocked():
      inc nextReqId
      result = nextReqId
      latestDiffReqId = result
      pendingDiff = GitDiffRequest(
        reqId: result,
        dir: dir,
        snapshot: snapCopy,
        entry: entry,
        timeoutMs: tmo,
        maxBytes: maxBytes,
        gitExe: exe
      )
      hasPendingDiff = true
      signal(workCond)
  if result > 0:
    latestDiffCbId = result
    latestDiffCb = cb

proc enqueueMutation(kind: GitChangesJobKind, dir: string,
                     snapshot: GitStatusSnapshot,
                     entries: openArray[GitChangeEntry],
                     unsavedKeys: HashSet[string],
                     cb: GitMutationCallback,
                     timeoutMs: int, gitExe: string): int =
  if cb == nil: return 0
  let exe = if gitExe.len > 0: gitExe else: "git"
  let tmo = if timeoutMs > 0: timeoutMs else: DefaultGitChangesOpTimeoutMs
  let snapCopy = snapshotMetadataCopy(snapshot)
  let entriesCopy = @entries
  let keysCopy = unsavedKeys
  withLock workLock:
    if poster != nil and ensureWorkerLocked():
      inc nextReqId
      result = nextReqId
      pendingOps.add GitMutationRequest(
        reqId: result,
        kind: kind,
        dir: dir,
        snapshot: snapCopy,
        entries: entriesCopy,
        unsavedKeys: keysCopy,
        timeoutMs: tmo,
        gitExe: exe
      )
      signal(workCond)
  if result > 0:
    mutationCallbacks[result] = cb

proc requestGitChangesStage*(dir: string, snapshot: GitStatusSnapshot,
                             entries: openArray[GitChangeEntry],
                             unsavedKeys: HashSet[string],
                             cb: GitMutationCallback,
                             timeoutMs = DefaultGitChangesOpTimeoutMs,
                             gitExe = "git"): int =
  ## UI thread: appends a FIFO stage mutation to the serialized worker.
  enqueueMutation(gcjStage, dir, snapshot, entries, unsavedKeys, cb, timeoutMs, gitExe)

proc requestGitChangesUnstage*(dir: string, snapshot: GitStatusSnapshot,
                               entries: openArray[GitChangeEntry],
                               cb: GitMutationCallback,
                               timeoutMs = DefaultGitChangesOpTimeoutMs,
                               gitExe = "git"): int =
  ## UI thread: appends a FIFO unstage mutation to the serialized worker.
  enqueueMutation(gcjUnstage, dir, snapshot, entries, initHashSet[string](), cb, timeoutMs, gitExe)

proc gitChangesWorkerBusy*(): bool =
  ## True when a job is currently executing or queued on the Git Changes worker.
  withLock workLock:
    result = workerBusy or pendingOps.len > 0 or hasPendingDiff or hasPendingStatus

proc waitGitChangesIdle*(timeoutMs = 5_000): bool =
  ## Waits until the Git Changes worker finishes its current and queued jobs.
  let deadline = getMonoTime() + initDuration(milliseconds = max(timeoutMs, 1))
  while gitChangesWorkerBusy():
    if getMonoTime() >= deadline: return false
    sleep(5)
  true

proc resetGitChangesWorker*() =
  ## UI thread: bumps the generation counter and drops all pending requests and
  ## callbacks without blocking on any currently executing child process.
  withLock workLock:
    # Bump and invalidate under the queue lock: a mutation the worker already
    # took (and may be preflighting) sees the token before it spawns Git, and a
    # still-queued one can no longer be taken with the new generation.
    discard generation.fetchAdd(1)
    opCancelFlag.store(true)
    readCancelFlag.store(true)     # kills a status/diff Git child of the old project
    inc nextReqId
    latestStatusReqId = nextReqId
    latestDiffReqId = nextReqId
    pendingOps.setLen(0)
    hasPendingDiff = false
    pendingDiff = default(GitDiffRequest)
    hasPendingStatus = false
    pendingStatus = default(GitStatusRequest)
  latestStatusCbId = 0
  latestStatusCb = nil
  latestDiffCbId = 0
  latestDiffCb = nil
  mutationCallbacks.clear()

proc shutdownGitChangesWorker*() =
  ## UI thread: invalidates pending work, stops and joins the worker thread
  ## cleanly, and clears all callbacks. Idempotent; worker restarts on demand.
  var needJoin = false
  withLock workLock:
    discard generation.fetchAdd(1)
    opCancelFlag.store(true)
    readCancelFlag.store(true)     # kills a status/diff Git child of the old project
    inc nextReqId
    latestStatusReqId = nextReqId
    latestDiffReqId = nextReqId
    pendingOps.setLen(0)
    hasPendingDiff = false
    pendingDiff = default(GitDiffRequest)
    hasPendingStatus = false
    pendingStatus = default(GitStatusRequest)
    if workerStarted:
      workerStop = true
      cancelFlag.store(true)
      signal(workCond)
      needJoin = true
  if needJoin:
    joinThread(workerThread)
    withLock workLock:
      workerStarted = false
      workerStop = false
      workerBusy = false
      cancelFlag.store(false)
      readCancelFlag.store(false)
  latestStatusCbId = 0
  latestStatusCb = nil
  latestDiffCbId = 0
  latestDiffCb = nil
  mutationCallbacks.clear()
