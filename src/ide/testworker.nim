## One scan and one replaceable pending request. Only the UI owns callbacks.
import std/[atomics, os]
from nimvcl import runOnUi, addShutdownHook
import ./[testscan, fileio]

type
  DiscoveryDone* = proc(d: Discovery, error: string)
  Work = object
    generation: int
    dir: string
    output: Discovery
    error: string

var
  thread: Thread[ptr Work]
  active: Work  # worker owns this stable address until joinThread
  stop: Atomic[bool]
  started, generation: int
  pendingDir: string
  onDone: DiscoveryDone

proc launch()

proc deliver(id: int) =
  if id != started: return
  joinThread(thread)
  started = 0
  let work = move active
  if id != generation:
    if onDone != nil: launch()
  else:
    let cb = move onDone
    cb(work.output, work.error)

proc worker(work: ptr Work) {.thread.} =
  try:
    if not dirExists(work.dir):
      work.error = "Project folder unavailable"
    else:
      work.output = discoverTests(canonicalPath(work.dir), addr stop)
  except CatchableError as e:
    work.error = e.msg
  runOnUi(work.generation, deliver)

proc launch() =
  stop.store(false)
  started = generation
  active = Work(generation: started, dir: move pendingDir)
  try:
    createThread(thread, worker, addr active)
  except CatchableError as e:
    started = 0
    active = Work()
    let cb = move onDone
    cb(Discovery(), e.msg)

proc startDiscovery*(dir: string, done: DiscoveryDone): int =
  inc generation
  result = generation
  pendingDir = dir
  onDone = done
  if started == 0: launch()
  else: stop.store(true)

proc discoveryRunning*(): bool = started != 0

proc latestDiscovery*(id: int): bool = id == generation

proc cancelDiscovery*() =
  ## Drop queued work immediately. The UI delivery joins the old worker.
  inc generation
  stop.store(true)
  onDone = nil
  pendingDir = ""

proc shutdownDiscovery*() =
  cancelDiscovery()
  if started != 0:
    joinThread(thread)
    started = 0
    active = Work()

addShutdownHook(shutdownDiscovery)
