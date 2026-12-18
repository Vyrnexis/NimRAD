## One project search worker and at most one queued snapshot. Superseding or
## cancelling a search never waits for disk I/O. Only the UI owns callbacks.
import std/atomics
from nimvcl import runOnUi
import ./findinfiles

type
  FindDone* = proc(r: FindResult)
  Work = object
    generation: int
    input: SearchInput
    output: FindResult

var
  thread: Thread[ptr Work]
  active: Work            # stable address, worker owns it until joinThread
  stop: Atomic[bool]
  started: int            # UI only, zero when no worker needs joining
  generation: int
  next: SearchInput
  onDone: FindDone

proc launch()

proc deliver(id: int) =
  if id != started: return  # stale wakeup after shutdown
  joinThread(thread)
  started = 0
  let answer = move active.output
  active.input = default(SearchInput)
  if onDone == nil: return
  if id != generation:
    launch()
  else:
    let cb = move onDone
    cb(answer)

proc worker(work: ptr Work) {.thread.} =
  try:
    work.output = searchProject(work.input, addr stop)
  except CatchableError as e:
    work.output = FindResult(error: e.msg)
  runOnUi(work.generation, deliver)

proc launch() =
  stop.store(false)
  started = generation
  active = Work(generation: started, input: move next)
  try:
    createThread(thread, worker, addr active)
  except CatchableError as e:
    started = 0
    active = default(Work)
    let cb = move onDone
    cb(FindResult(error: "Cannot start search: " & e.msg))

proc findJobRunning*(): bool = started != 0

proc cancelFindJob*() =
  ## Drop the pending request and suppress even an already queued reply.
  stop.store(true)
  onDone = nil
  next = default(SearchInput)

proc startFindJob*(input: sink SearchInput, done: FindDone) =
  ## UI thread only. Only the latest request can call done, on the UI thread.
  cancelFindJob()
  inc generation
  next = move input
  onDone = done
  if started == 0: launch()

proc shutdownFindJob*() =
  cancelFindJob()
  if started != 0:
    joinThread(thread)
    started = 0
    active = default(Work)
