## ide/formatjob.nim - runs the formatter in a worker thread (Edit > Format Unit).
##
## One job at a time. The worker formats a copy of the text through
## `formatter.formatNimSource` (a temporary file and `proctree.runChildCapture`)
## and `runOnUi` hands the result to `onDone` on the UI thread. `cancelFormatJob`
## sets the job's cancel flag: the formatter's process tree is killed within
## 50 ms and `onDone` gets `cancelled`. The result carries the text that was
## formatted (`source`); the receiver rejects it when the document no longer
## holds exactly that text, so a result is never applied over newer edits.

import std/atomics
import nimvcl
import ./formatter

type
  FormatDone* = proc(source: string, r: FormatResult)

  FormatJobArgs = object
    gen: int
    source: string
    kind: FormatterKind
    indent: int
    exe: string
    timeoutMs: int

  FormatMsg = object
    gen: int
    source: string
    r: FormatResult

var
  thread: Thread[FormatJobArgs]
  threadUsed: bool       ## UI thread only
  running: bool          ## UI thread only: a job was started and its result is not delivered
  curGen: int            ## UI thread only
  cancelFlag: Atomic[bool]
  gOnDone: FormatDone
  gTag: string

proc formatJobRunning*(): bool = running

proc formatJobTag*(): string =
  ## The tag the running job was started with ("" when none runs).
  if running: gTag else: ""

proc deliver(m: FormatMsg) =
  if m.gen != curGen or not running: return
  running = false
  let cb = gOnDone
  gOnDone = nil
  gTag = ""
  if cb != nil: cb(m.source, m.r)

proc worker(a: FormatJobArgs) {.thread.} =
  var r: FormatResult
  try:
    {.cast(gcsafe).}:
      r = formatNimSource(a.source, a.kind, a.indent, a.exe, a.timeoutMs,
                          cancel = addr cancelFlag)
  except CatchableError as e:
    r = FormatResult(ok: false, text: a.source, error: e.msg)
  # always sent: the job stays "running" until this message arrives
  runOnUi(FormatMsg(gen: a.gen, source: a.source, r: r), deliver)

proc startFormatJob*(source: string, kind: FormatterKind, indent: int,
                     onDone: FormatDone, tag = "", exeOverride = "",
                     timeoutMs = DefaultFormatTimeoutMs): bool =
  ## Starts formatting `source` in a worker; `onDone` runs on the UI thread.
  ## False (nothing started) while another job has not delivered yet.
  if running: return false
  if threadUsed:
    joinThread thread          # the previous worker has sent its result
    threadUsed = false
  inc curGen
  cancelFlag.store false
  gOnDone = onDone
  gTag = tag
  running = true
  try:
    createThread(thread, worker, FormatJobArgs(gen: curGen, source: source, kind: kind,
                 indent: indent, exe: exeOverride, timeoutMs: timeoutMs))
    threadUsed = true
  except CatchableError:
    running = false
    gOnDone = nil
    gTag = ""
    raise
  true

proc cancelFormatJob*() =
  ## Stops the running job; its `onDone` still runs, with `cancelled` set.
  if running: cancelFlag.store true

proc shutdownFormatJob*() =
  ## Cancels a running job and waits for its worker (for exit and tests).
  cancelFormatJob()
  if threadUsed:
    joinThread thread
    threadUsed = false
  running = false
  gOnDone = nil
  gTag = ""
