## A small dockable Terminal / command runner.
##
## `newTerminalPanel` builds a read-only monospace log (`output`) above a one
## line command bar (`cmdEdit` + Run / Stop / Clear). `runCommand` runs a line
## through the platform shell (`/bin/sh -c` or `cmd.exe /c`) in `workDir()`;
## stdout and stderr (merged) are streamed into the log. Only one command runs
## at a time. `Up` / `Down` in `cmdEdit` walk through the last `MaxHistory`
## commands, `Enter` runs the line.
##
## The child is started on the UI thread; a reader thread streams its output
## back through nimvcl's `runOnUi`. `runOnUi` handlers cannot capture, so the
## panel is found through a module table (`gPanels`, UI thread only) by id, and
## every message carries the generation of its run: after `stop` / `shutdown`
## (or a new run) older messages are dropped. All procs must be called from the
## UI thread. Call `shutdown` on IDE exit (before `shutdownBuilder`).

import std/[os, strutils, atomics, locks, tables]
import nimvcl
import ./proctree

const
  MaxTerminalLines* = 3000     ## what the log keeps
  MaxHistory* = 50             ## commands remembered
  TrimStep = 300               ## trimmed in steps, not line by line
  MaxBacklog = 16              ## batches the UI may be behind before the reader waits
  MaxLineLen = 8192            ## a longer line is wrapped

type
  JobCtl = object
    lock: Lock                 ## guards pid/job: a kill never meets a reaped pid
    pid: int
    job: int
    live: bool
    stop: Atomic[bool]

  TerminalPanel* = ref object
    root*: Panel
    output*: Memo
    inputBar*: Panel
    cmdEdit*: Edit
    runBtn*, stopBtn*, clearBtn*: Button
    workDir*: proc(): string   ## the folder commands run in ("" = the current one)
    history*: seq[string]      ## oldest first, at most `MaxHistory`
    id: int
    gen: int                   ## the current run; older messages are stale
    running: bool
    histPos: int               ## index into `history`; `history.len` = a new line
    draft: string              ## what was typed before walking the history
    ctl: ptr JobCtl
    thread: Thread[TermJob]
    threadUsed: bool

  TermJob = object
    id, gen: int
    child: Child
    ctl: ptr JobCtl

  ChunkMsg = object
    id, gen: int
    lines: seq[string]

  DoneMsg = object
    id, gen, code: int

var
  gPanels: Table[int, TerminalPanel]   # UI thread only
  gNextId: int
  gBacklog: Atomic[int]                # batches sent and not yet delivered

# ------------------------------------------------------------------- log

proc appendLines(p: TerminalPanel, lines: openArray[string]) =
  ## Adds lines to the log, trims it and scrolls to the end.
  if lines.len == 0: return
  let o = p.output
  o.lines.addStrings(lines)
  if o.lines.count > MaxTerminalLines + TrimStep:
    var kept = newSeqOfCap[string](MaxTerminalLines)
    for i in o.lines.count - MaxTerminalLines ..< o.lines.count: kept.add o.lines[i]
    o.text = kept.join("\n")
  o.caretPos = (o.lines.count - 1, 0)

proc isRunning*(p: TerminalPanel): bool = p.running

proc syncButtons(p: TerminalPanel) =
  p.runBtn.enabled = not p.running
  p.cmdEdit.enabled = not p.running
  p.stopBtn.enabled = p.running

# ------------------------------------------------------- job control (ctl)

proc publish(ctl: ptr JobCtl, child: Child) =
  withLock ctl.lock:
    ctl.pid = child.pid
    ctl.job = child.job
    ctl.live = true
    if ctl.stop.load: killTree(ctl.pid, ctl.job)

proc release(ctl: ptr JobCtl) =
  ## Before the child is reaped: from here on a stop has nothing to kill.
  withLock ctl.lock:
    ctl.pid = 0
    ctl.job = 0
    ctl.live = false

proc requestStop(ctl: ptr JobCtl) =
  ctl.stop.store true
  withLock ctl.lock:
    if ctl.live: killTree(ctl.pid, ctl.job)

# ------------------------------------------------------- UI-thread delivery

proc deliverChunk(m: ChunkMsg) =
  {.cast(gcsafe).}:
    let p = gPanels.getOrDefault(m.id)
    if p == nil or m.gen != p.gen: return
    discard gBacklog.fetchSub 1
    p.appendLines m.lines

proc deliverDone(m: DoneMsg) =
  {.cast(gcsafe).}:
    let p = gPanels.getOrDefault(m.id)
    if p == nil or m.gen != p.gen: return
    p.running = false
    p.appendLines [if m.code == 0: "[done (0)]" else: "[exited " & $m.code & "]"]
    p.syncButtons()

# --------------------------------------------------------------- reader

proc reader(job: TermJob) {.thread.} =
  var child = job.child
  let ctl = job.ctl
  let id = job.id
  let gen = job.gen
  proc emit(ls: seq[string]) =
    # let the UI catch up; once stopped, drop further output
    while gBacklog.load >= MaxBacklog:
      if ctl.stop.load: return
      sleep 2
    if ctl.stop.load: return
    discard gBacklog.fetchAdd 1
    runOnUi(ChunkMsg(id: id, gen: gen, lines: ls), deliverChunk)
  var code = -1
  try:
    ctl.publish child
    var buf = newString(8192)
    var acc = ""
    while true:
      if ctl.stop.load: break
      if not child.readable(150):
        if acc.len > 0 and acc[^1] != '\r':
          emit @[acc]                     # a prompt without newline must not wait
          acc.setLen 0
        continue
      if ctl.stop.load: break
      let n = child.readSome(buf)
      if n <= 0: break
      let oldLen = acc.len
      acc.setLen(oldLen + n)
      copyMem(addr acc[oldLen], addr buf[0], n)
      var batch: seq[string]
      var start = 0
      while true:
        let nl = acc.find('\n', start)
        if nl < 0: break
        var line = acc[start ..< nl]
        if line.endsWith('\r'): line.setLen line.len - 1
        while line.len > MaxLineLen:
          batch.add line[0 ..< MaxLineLen]
          line = line[MaxLineLen .. ^1]
        batch.add line
        start = nl + 1
      if start > 0: acc = acc[start .. ^1]
      while acc.len >= MaxLineLen:
        batch.add acc[0 ..< MaxLineLen]
        acc = acc[MaxLineLen .. ^1]
      if batch.len > 0: emit batch
    if acc.len > 0: emit @[acc]
  except CatchableError:
    killTree(child.pid, child.job)
  finally:
    child.closePipe()
    child.waitExited()
    ctl.release()
    code = child.waitChild()
    runOnUi(DoneMsg(id: id, gen: gen, code: code), deliverDone)

# ------------------------------------------------------------------- API

proc joinReader(p: TerminalPanel) =
  if p.threadUsed:
    joinThread p.thread
    p.threadUsed = false
  if p.ctl != nil:
    deinitLock p.ctl.lock
    dealloc p.ctl
    p.ctl = nil

proc stop*(p: TerminalPanel) =
  ## Kills the running command (and what it started). Output still on its way
  ## is dropped.
  if not p.running: return
  if p.ctl != nil: p.ctl.requestStop()
  inc p.gen                              # stale: the reader's late messages are ignored
  p.running = false
  p.appendLines ["[stopped]"]
  p.syncButtons()

proc clear*(p: TerminalPanel) =
  p.output.clear()

proc shutdown*(p: TerminalPanel) =
  ## Kills a running command and joins the reader thread. Idempotent.
  if p.ctl != nil: p.ctl.requestStop()
  inc p.gen
  p.running = false
  p.joinReader()
  gPanels.del p.id
  if p.runBtn != nil: p.syncButtons()

proc recordHistory(p: TerminalPanel, cmd: string) =
  if p.history.len == 0 or p.history[^1] != cmd:
    p.history.add cmd
    if p.history.len > MaxHistory:
      p.history = p.history[p.history.len - MaxHistory .. ^1]
  p.histPos = p.history.len
  p.draft = ""

proc runCommand*(p: TerminalPanel, cmd: string): bool {.discardable.} =
  ## Runs `cmd` in the shell. False when it is empty, when a command is still
  ## running, or when the shell could not be started.
  let c = cmd.strip
  if c.len == 0: return false
  if p.running:
    p.appendLines ["[busy: a command is running - Stop it first]"]
    return false
  p.recordHistory c
  p.appendLines ["> " & c]
  let dir = if p.workDir != nil: p.workDir() else: ""
  when defined(windows):
    const (exe, flag) = ("cmd.exe", "/c")
  else:
    const (exe, flag) = ("/bin/sh", "-c")
  var child: Child
  try:
    child = startChild(exe, @[flag, c], dir)
  except CatchableError as e:
    p.appendLines ["[cannot start: " & e.msg & "]"]
    return false
  p.joinReader()                         # a stopped run's reader has ended by now
  inc p.gen
  gBacklog.store 0
  p.ctl = create(JobCtl)
  initLock p.ctl.lock
  p.running = true
  p.syncButtons()
  try:
    createThread(p.thread, reader, TermJob(id: p.id, gen: p.gen, child: child, ctl: p.ctl))
    p.threadUsed = true
  except CatchableError as e:
    killTree(child.pid, child.job)
    discard child.waitChild()
    p.running = false
    p.joinReader()
    p.appendLines ["[cannot start: " & e.msg & "]"]
    p.syncButtons()
    return false
  true

proc setFont*(p: TerminalPanel, f: FontSpec) =
  p.output.font = f

proc focusInput*(p: TerminalPanel) =
  p.cmdEdit.setFocus()

proc historyPrev*(p: TerminalPanel) =
  ## `Up`: the previous command of the history into the input line.
  if p.history.len == 0: return
  if p.histPos >= p.history.len: p.draft = p.cmdEdit.text
  p.histPos = max(0, min(p.histPos, p.history.len) - 1)
  p.cmdEdit.text = p.history[p.histPos]

proc historyNext*(p: TerminalPanel) =
  ## `Down`: the next command; after the newest, what was typed before.
  if p.histPos >= p.history.len: return
  inc p.histPos
  p.cmdEdit.text = if p.histPos < p.history.len: p.history[p.histPos] else: p.draft

proc newTerminalPanel*(parent: Container): TerminalPanel =
  result = TerminalPanel()
  let p = result
  inc gNextId
  p.id = gNextId
  gPanels[p.id] = p
  p.root = newPanel(parent)
  p.root.borderStyle = pbNone
  p.root.align = alClient

  p.inputBar = newPanel(p.root)
  p.inputBar.align = alBottom
  p.inputBar.height = 32
  p.inputBar.borderStyle = pbNone
  p.inputBar.padding = spacing(4, 2, 4, 2)

  for (name, b) in [("Clear", addr p.clearBtn), ("Stop", addr p.stopBtn), ("Run", addr p.runBtn)]:
    b[] = newButton(p.inputBar, name)
    b[].align = alRight
    b[].width = 56
  p.cmdEdit = newEdit(p.inputBar, "")
  p.cmdEdit.align = alClient
  p.cmdEdit.placeholder = "Run command in project folder (Enter)..."

  p.output = newMemo(p.root)
  p.output.align = alClient
  p.output.readOnly = true
  p.output.font = currentTheme().monoFont

  let pm = newPopupMenu(p.root)
  let copyItem = pm.addItem("&Copy", proc(s: MenuItem) = p.output.copyToClipboard())
  let copyAllItem = pm.addItem("Copy &All", proc(s: MenuItem) =
    Application.clipboard = p.output.lines.text)
  pm.addSeparator()
  let stopItem = pm.addItem("&Stop Command", proc(s: MenuItem) = p.stop())
  pm.addItem("C&lear Terminal", proc(s: MenuItem) = p.clear())
  pm.onPopup = proc(m: PopupMenu) =
    copyItem.enabled = p.output.selLength > 0
    copyAllItem.enabled = p.output.lines.text.len > 0
    stopItem.enabled = p.running
  p.output.popupMenu = pm

  p.runBtn.onClick = proc(s: Control) = p.runCommand(p.cmdEdit.text)
  p.stopBtn.onClick = proc(s: Control) = p.stop()
  p.clearBtn.onClick = proc(s: Control) = p.clear()
  p.cmdEdit.onKeyDown = proc(s: Control, key: var Key, shift: ShiftState) =
    if shift != {}: return
    if key == keyEnter:
      if p.runCommand(p.cmdEdit.text): p.cmdEdit.text = ""
    elif key == keyUp: p.historyPrev()
    elif key == keyDown: p.historyNext()
    else: return
    key = Key(0)
  p.syncButtons()
