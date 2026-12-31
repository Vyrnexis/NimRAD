## A dockable terminal and command runner.
##
## On POSIX the command runs in an interactive PTY (see terminal.nim).
## Windows retains the read-only pipe log. Commands run in workDir().
## Up and Down in cmdEdit recall previous commands. Enter runs the line.
##
## History: a command that is run again moves to the newest place (no
## duplicates). A list on the right (`historyList`, newest first; hidden at
## first; the History button, whose caption shows the count, or `toggleHistory`
## shows or hides it) offers the commands: a click puts one into
## `cmdEdit` to edit, a double click or `Enter` runs it, `Delete` and the
## right-click menu (Run / Copy / Remove / Clear History) forget them. The
## history is kept per project in `<historyDir>/<sha1 of the project folder>.txt`
## (one command per line, oldest first; `historyDir` defaults to
## `<configDir>/nimrad/history`, never the project folder) and is loaded by
## `setHistoryProject`. Commands that contain a line break are not saved, nor
## are private commands (a leading space, as with bash `HISTCONTROL=ignorespace`),
## nor any command while `recording` is off.
## File errors do not stop the terminal: the history is a convenience.
##
## Call shutdown on the UI thread before shutdownBuilder.

import std/[os, strutils, sequtils, tables]
import nimvcl
import ./[fileio, sha1hex]
export sha1hex
when defined(posix):
  import std/posix except Key
  import ./[terminal, ansi]
  export terminal, ansi.MaxTerminalLines
else:
  import std/[atomics, locks, monotimes, times]
  import ./proctree

const MaxHistory* = 100

when not defined(posix):
  type
    JobCtl = object
      lock: Lock                 ## guards pid/job: a kill never meets a reaped pid
      pid: int
      job: int
      live: bool
      stop: Atomic[bool]

    TermJob = object
      id, gen: int
      child: Child
      ctl: ptr JobCtl

    ChunkMsg = object
      id, gen: int
      lines: seq[string]

    DoneMsg = object
      id, gen, code: int

type
  ClearHistoryResult* = object
    deletedProjects*: int    ## hashed `<sha1>.txt` history files deleted
    deletedNoProject*: bool  ## `_noproject.txt` deleted
    failed*: int             ## history files (or symlinked storage) not deleted
    error*: string           ## first failure message, if any

  TerminalPanel* = ref object
    root*: Panel
    when defined(posix):
      output*: TerminalView
    else:
      output*: Memo
    cwdLabel*: Label           ## shows the folder the next command runs in
    inputBar*: Panel
    cmdEdit*: Edit
    runBtn*, stopBtn*, clearBtn*, historyBtn*: Button
    historyList*: ListBox      ## the history, newest first
    historySplitter: Splitter
    onHistoryToggle*: proc(shown: bool)   ## the user showed/hid the list (to remember it)
    onRunningChanged*: proc()             ## a command started or ended
    onHistoryError*: proc(msg: string)    ## reported once per persistence failure streak
    historyDir*: string        ## where the history files live
    historyKey: string         ## the project folder the history belongs to ("" = none)
    historyWarned: bool        ## avoids repeating persistence warnings on every command
    historyWarnedDir: string
    pendingInput: Table[string, string]   ## unsent/failed cmdEdit text per project key
    workDir*: proc(): string   ## the folder commands run in ("" = the current one)
    cwd*: string               ## set by a `cd` command ("" = `workDir`); reset per project
    history*: seq[string]      ## oldest first, at most `MaxHistory`
    recording*: bool           ## new commands are remembered and saved (the list may be hidden)
    running: bool
    histPos: int               ## index into `history`; `history.len` = a new line
    draft: string              ## what was typed before walking the history
    when defined(posix):
      submitted: string          ## Enter pressed while the previous command drains.
    else:
      id: int
      gen: int                   ## the current run; older messages are stale
      ctl: ptr JobCtl
      thread: Thread[TermJob]
      threadUsed: bool

proc isRunning*(p: TerminalPanel): bool = p.running

proc refreshCwd*(p: TerminalPanel)

proc syncButtons(p: TerminalPanel) =
  p.runBtn.enabled = not p.running
  p.cmdEdit.enabled = not p.running
  p.stopBtn.enabled = p.running
  p.refreshCwd()                        # it also tells the key mode
  if p.onRunningChanged != nil: p.onRunningChanged()

when defined(posix):
  proc appendLines(p: TerminalPanel, lines: openArray[string]) =
    for line in lines: p.output.appendLine(line)

  proc stop*(p: TerminalPanel) =
    if not p.running: return
    p.submitted = ""
    p.output.stop()
    p.running = false
    p.appendLines ["[stopped]"]
    p.syncButtons()
    p.cmdEdit.setFocus()

  proc clear*(p: TerminalPanel) = p.output.clear()

  proc shutdown*(p: TerminalPanel) =
    p.submitted = ""
    p.output.shutdown()
    p.running = false
    p.syncButtons()
else:
  const
    MaxTerminalLines* = 3000
    TrimStep = 300
    MaxBacklog = 16
    MaxLineLen = 8192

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
      discard gBacklog.fetchSub 1          # also for a closed panel: all panels share the count
      let p = gPanels.getOrDefault(m.id)
      if p == nil or m.gen != p.gen: return
      p.appendLines m.lines

  proc deliverDone(m: DoneMsg) =
    {.cast(gcsafe).}:
      let p = gPanels.getOrDefault(m.id)
      if p == nil or m.gen != p.gen: return
      p.running = false
      p.appendLines [if m.code == 0: "[done (0)]" else: "[exited " & $m.code & "]"]
      p.syncButtons()

  # --------------------------------------------------------------- reader

  const
    DrainQuietMs = 50      ## after the command ended: this long without output ends the read
    DrainMaxMs = 1000      ## ... and this long at most, however much a descendant writes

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
      var exited = false
      var drainEnd = getMonoTime()
      while true:
        if ctl.stop.load: break
        if not child.readable(if exited: DrainQuietMs else: 150):
          if acc.len > 0 and acc[^1] != '\r':
            emit @[acc]                     # a prompt without newline must not wait
            acc.setLen 0
          if exited: break                  # the command is gone and the pipe went quiet
          if child.hasExited:
            # a descendant may keep the pipe open for good: read what is left for
            # a short while instead of waiting for the end of the pipe
            exited = true
            drainEnd = getMonoTime() + initDuration(milliseconds = DrainMaxMs)
          continue
        if not exited and child.hasExited:  # a descendant that never pauses must not hide the exit
          exited = true
          drainEnd = getMonoTime() + initDuration(milliseconds = DrainMaxMs)
        if ctl.stop.load or (exited and getMonoTime() > drainEnd): break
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

const NoProjectFile = "_noproject.txt"

proc defaultHistoryDir*(): string =
  ## Where the per-project history files live by default.
  getConfigDir() / "nimrad" / "history"

proc projectStorageKey(projectDir: string): string =
  if projectDir.len == 0: ""
  elif defined(windows) or defined(macosx): canonicalPath(projectDir).toLowerAscii()
  else: canonicalPath(projectDir)

proc historyFilePath*(dir, projectDir: string): string =
  ## The history file of `projectDir` ("" = no project) in `dir`.
  if projectDir.len == 0: return dir / NoProjectFile
  dir / sha1Hex(projectStorageKey(projectDir)) & ".txt"

proc reportHistoryError(p: TerminalPanel, msg: string) =
  ## Surfaces a history persistence failure once per error streak for `historyDir`.
  if p.historyWarned and p.historyWarnedDir == p.historyDir: return
  p.historyWarned = true
  p.historyWarnedDir = p.historyDir
  if p.output != nil: p.appendLines ["[history: " & msg & "]"]
  if p.onHistoryError != nil: p.onHistoryError(msg)

proc ensurePrivateHistoryDir(dir: string) =
  ## Creates or tightens `dir` as owner-only (0700) without following links.
  if symlinkExists(dir):
    raise newException(IOError, "refusing the link " & dir)
  let parent = dir.parentDir
  if parent.len > 0 and not dirExists(parent):
    createDir parent
  privateDir dir

proc tightenPrivateFile(path: string) =
  ## Ensures an existing regular (non-symlink) history file is owner-only (0600).
  when defined(posix):
    var st = Stat()
    if posix.lstat(path.cstring, st) != 0:
      return
    if S_ISLNK(st.st_mode):
      raise newException(IOError, "refusing the link " & path)
    if not S_ISREG(st.st_mode):
      raise newException(IOError, path & " is not a regular file")
    if (st.st_mode.int and 0o777) != 0o600:
      if posix.chmod(path.cstring, Mode(0o600)) != 0:
        raiseOSError(osLastError(), path)

proc refreshHistoryList(p: TerminalPanel) =
  if p.historyList == nil: return
  p.historyBtn.caption = if p.history.len > 0: "History (" & $p.history.len & ")" else: "History"
  var rows = newSeqOfCap[string](p.history.len)
  for i in countdown(p.history.high, 0): rows.add p.history[i]
  p.historyList.items = rows
  p.historyList.itemIndex = -1

proc resetHistoryState(p: TerminalPanel) =
  p.history.setLen 0
  p.histPos = 0
  p.draft = ""
  p.refreshHistoryList()

proc currentDir*(p: TerminalPanel): string =
  ## The folder the next command runs in: the last `cd`, else `workDir`.
  if p.cwd.len > 0 and dirExists(p.cwd): p.cwd
  elif p.workDir != nil: p.workDir()
  else: ""

proc refreshCwd*(p: TerminalPanel) =
  ## Updates the visible working-folder indicator and input hint.
  let dir = p.currentDir
  if p.cwdLabel != nil:
    p.cwdLabel.caption = if dir.len > 0: "in " & dir else: ""
    p.cwdLabel.hint = if dir.len > 0: "Next command runs in: " & dir else: ""
    when defined(posix):
      if p.running and p.output.allKeys:
        p.cwdLabel.caption = "All keys go to the program · " & p.cwdLabel.caption
  if p.cmdEdit != nil:
    p.cmdEdit.hint = if dir.len > 0: "Runs in: " & dir else: ""

proc saveHistory*(p: TerminalPanel) =
  ## Writes the history of the current project to owner-only storage (0700 dir,
  ## 0600 file, links refused); an empty history deletes the file instead of
  ## leaving an empty one. Persistence failures are surfaced once without raising.
  if p.historyDir.len == 0: return
  if symlinkExists(p.historyDir):
    p.reportHistoryError("cannot save history: refusing the link " & p.historyDir)
    return
  let path = historyFilePath(p.historyDir, p.historyKey)
  try:
    if p.history.len == 0:
      if symlinkExists(path):
        raise newException(IOError, "refusing the link " & path)
      if fileExists(path):
        removeFile path
      p.historyWarned = false
      return
    var body = ""
    for c in p.history:
      if '\n' notin c and '\r' notin c: body.add c & "\n"   # a break would split the entry
    ensurePrivateHistoryDir(p.historyDir)
    writePrivateFile(path, body)
    p.historyWarned = false
  except CatchableError as e:
    p.reportHistoryError("cannot save history: " & e.msg)

proc setHistoryProject*(p: TerminalPanel, projectDir: string) =
  ## Switches to the history of `projectDir` ("" = no project) and loads it.
  ## Pending input in `cmdEdit` is isolated per project. Existing history
  ## storage is tightened to owner-only permissions when loaded.
  when defined(posix): p.submitted = ""
  let prevKey = projectStorageKey(p.historyKey)
  let nextKey = projectStorageKey(projectDir)
  let switchedProject = prevKey != nextKey
  if switchedProject and p.cmdEdit != nil:
    if p.cmdEdit.text.len > 0: p.pendingInput[prevKey] = p.cmdEdit.text
    else: p.pendingInput.del prevKey
  p.historyKey = projectDir
  p.cwd = ""                   # a new project starts in its own folder
  p.history.setLen 0
  if p.historyDir.len > 0:
    try:
      if symlinkExists(p.historyDir):
        raise newException(IOError, "refusing the link " & p.historyDir)
      if dirExists(p.historyDir):
        privateDir p.historyDir
        let path = historyFilePath(p.historyDir, projectDir)
        if symlinkExists(path):
          raise newException(IOError, "refusing the link " & path)
        tightenPrivateFile(path)
        if fileExists(path):
          for line in readFile(path).splitLines:
            let c = line.strip
            if c.len == 0: continue
            let at = p.history.find c
            if at >= 0: p.history.delete at
            p.history.add c
          p.historyWarned = false
    except CatchableError as e:
      p.reportHistoryError("cannot load history: " & e.msg)
  if p.history.len > MaxHistory:
    p.history = p.history[p.history.len - MaxHistory .. ^1]
  p.histPos = p.history.len
  p.draft = ""
  if switchedProject and p.cmdEdit != nil:
    p.cmdEdit.text = p.pendingInput.getOrDefault(nextKey, "")
  p.refreshHistoryList()
  p.refreshCwd()

proc recordHistory*(p: TerminalPanel, cmd: string) =
  ## `cmd` becomes the newest entry; an older equal one is dropped (`runCommand`
  ## calls this; public for tests). Does nothing while `recording` is off.
  if not p.recording: return
  let at = p.history.find cmd
  if at >= 0: p.history.delete at
  p.history.add cmd
  if p.history.len > MaxHistory:
    p.history = p.history[p.history.len - MaxHistory .. ^1]
  p.histPos = p.history.len
  p.draft = ""
  p.refreshHistoryList()
  p.saveHistory()

proc removeHistory*(p: TerminalPanel, idx: int) =
  ## Forgets `history[idx]` (oldest-first index).
  if idx < 0 or idx >= p.history.len: return
  p.history.delete idx
  p.histPos = p.history.len
  p.draft = ""
  p.refreshHistoryList()
  p.saveHistory()

proc clearHistory*(p: TerminalPanel) =
  ## Forgets every command of the current project and deletes its saved file.
  p.resetHistoryState()
  p.saveHistory()

proc isHistoryFileName(name: string): bool =
  ## `<40 hex digits>.txt` or the no-project file: only what `saveHistory` writes.
  if name == NoProjectFile: return true
  name.len == 44 and name.endsWith(".txt") and
    name[0 ..< 40].allCharsInSet({'0'..'9', 'a'..'f'})

proc clearAllHistoryDetailed*(p: TerminalPanel): ClearHistoryResult =
  ## Forgets the commands of the current project and deletes every saved
  ## history file in `historyDir`, counting project files, the no-project file,
  ## and any failures separately. Other files in the folder are left alone.
  result = ClearHistoryResult()
  p.resetHistoryState()
  if p.historyDir.len == 0: return
  if symlinkExists(p.historyDir):
    result.failed = 1
    result.error = "refusing the link " & p.historyDir
    p.reportHistoryError("cannot clear history: " & result.error)
    return
  if not dirExists(p.historyDir): return
  try:
    for kind, path in walkDir(p.historyDir, checkDir = true):
      let name = extractFilename(path)
      if not isHistoryFileName(name): continue
      if kind in {pcLinkToFile, pcLinkToDir}:
        inc result.failed
        if result.error.len == 0: result.error = "refusing the link " & path
      elif kind == pcFile:
        try:
          removeFile path
          if name == NoProjectFile: result.deletedNoProject = true
          else: inc result.deletedProjects
        except OSError as e:
          inc result.failed
          if result.error.len == 0: result.error = e.msg
  except OSError as e:
    inc result.failed
    if result.error.len == 0: result.error = e.msg
  if result.failed > 0:
    p.reportHistoryError("cannot clear history: " & result.error)
  else:
    p.historyWarned = false

proc clearAllHistory*(p: TerminalPanel): int {.discardable.} =
  ## Forgets the commands of the current project and deletes the saved history
  ## of every project in `historyDir`. Gives how many files were deleted
  ## (including `_noproject.txt`). Other files in the folder are left alone.
  let r = p.clearAllHistoryDetailed()
  r.deletedProjects + ord(r.deletedNoProject)

proc isPrivateCommand*(cmd: string): bool =
  ## A command typed with a leading space is private (the `HISTCONTROL=ignorespace`
  ## convention of bash): it runs but is never remembered.
  cmd.len > 0 and cmd[0] == ' '

proc builtinCd(p: TerminalPanel, c: string): bool =
  ## Each command runs in a new shell, so a plain `cd <folder>` is done here
  ## and remembered for the next commands. `cd` alone goes back to `workDir`.
  ## A `cd` combined with other commands (`cd x && make`) is left to the shell.
  if not (c == "cd" or c.startsWith("cd ")): return false
  if c.anyIt(it in {';', '&', '|', '<', '>', '`', '$', '(', ')'}): return false
  var arg = c[2 .. ^1].strip
  if arg.len >= 2 and arg[0] in {'"', '\''} and arg[^1] == arg[0]: arg = arg[1 .. ^2]
  let base = p.currentDir
  let target =
    if arg.len == 0: (if p.workDir != nil: p.workDir() else: getCurrentDir())
    elif arg == "~" or arg.startsWith("~/"): getHomeDir() / arg[min(2, arg.len) .. ^1]
    elif isAbsolute(arg): arg
    else: (if base.len > 0: base else: getCurrentDir()) / arg
  let dir = normalizedPath(absolutePath(target))
  if dirExists(dir):
    p.cwd = dir
    p.refreshCwd()
    p.appendLines ["[in " & dir & "]"]
  else:
    p.appendLines ["[cd: no such folder: " & arg & "]"]
  true

proc runCommand*(p: TerminalPanel, cmd: string): bool {.discardable.} =
  ## Runs `cmd` in the shell. False when it is empty, when a command is still
  ## running, or when the shell could not be started. A command with a leading
  ## space is run but not recorded in the history (`isPrivateCommand`).
  let c = cmd.strip
  if c.len == 0: return false
  if p.running:
    when not defined(posix): p.appendLines ["[busy: a command is running - Stop it first]"]
    return false
  p.refreshCwd()
  if not isPrivateCommand(cmd): p.recordHistory c
  p.appendLines ["> " & c]
  if p.builtinCd(c): return true
  let dir = p.currentDir
  when defined(posix):
    try:
      p.output.start(c, dir)
    except CatchableError as e:
      p.appendLines ["[cannot start: " & e.msg & "]"]
      return false
    p.running = true
    p.syncButtons()
  else:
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

proc submitInput*(p: TerminalPanel): bool {.discardable.} =
  ## Submits `cmdEdit.text` through `runCommand`. Clears the input (and any
  ## saved pending text for the current project) only when submission succeeds
  ## so failed or refused commands remain editable in their originating project.
  if p.cmdEdit == nil: return false
  if not p.runCommand(p.cmdEdit.text):
    return false
  p.cmdEdit.text = ""
  p.pendingInput.del projectStorageKey(p.historyKey)
  p.histPos = p.history.len
  p.draft = ""
  true

proc setAllKeys*(p: TerminalPanel, v: bool) =
  ## Whether a running program gets every key (`TerminalView.allKeys`).
  when defined(posix):
    p.output.allKeys = v
    p.refreshCwd()

proc setFont*(p: TerminalPanel, f: FontSpec) =
  p.output.font = f
  p.historyList.font = f

proc inputControl*(p: TerminalPanel): Control =
  ## What takes the keys: the output while a program runs in it, else the input line.
  if p.running: p.output else: p.cmdEdit

proc focusInput*(p: TerminalPanel) = p.inputControl.setFocus()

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

proc historyVisible*(p: TerminalPanel): bool = p.historyList.visible

proc showHistory*(p: TerminalPanel, v: bool) =
  ## Shows or hides the history list (does not call `onHistoryToggle`).
  p.historyList.visible = v
  p.historySplitter.visible = v

proc toggleHistory*(p: TerminalPanel) =
  ## Shows or hides the history list and reports it through `onHistoryToggle`.
  p.showHistory(not p.historyVisible)
  if p.onHistoryToggle != nil: p.onHistoryToggle(p.historyVisible)

proc selectedHistory(p: TerminalPanel): int =
  ## The `history` index of the selected list row, -1 for none.
  let i = p.historyList.itemIndex
  if i < 0 or i >= p.history.len: -1 else: p.history.len - 1 - i

proc newTerminalPanel*(parent: Container): TerminalPanel =
  result = TerminalPanel(recording: true)
  let p = result
  when not defined(posix):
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

  let cwdBar = newPanel(p.root)
  cwdBar.align = alBottom
  cwdBar.height = 20
  cwdBar.borderStyle = pbNone
  cwdBar.padding = spacing(6, 2, 6, 0)
  p.cwdLabel = newLabel(cwdBar, "", 0, 0, 400)
  p.cwdLabel.align = alClient
  p.cwdLabel.muted = true

  for (name, b) in [("Clear", addr p.clearBtn), ("Stop", addr p.stopBtn), ("Run", addr p.runBtn),
                    ("History", addr p.historyBtn)]:
    b[] = newButton(p.inputBar, name)
    b[].align = alRight
    b[].width = if name == "History": 96 else: 56
  p.cmdEdit = newEdit(p.inputBar, "")
  p.cmdEdit.align = alClient
  p.cmdEdit.placeholder = "Run command in project folder (Enter) · Up/Down: history"
  when defined(posix):
    p.cmdEdit.placeholder = "Run in project folder (Enter) · sh for a shell · Up/Down: history"
  p.historyBtn.hint = "Show or hide recent commands (click one to edit it, double-click or Enter to run it)"

  # the splitter goes right after the list it resizes, before the alClient log
  p.historyList = newListBox(p.root)
  p.historyList.align = alRight
  p.historyList.width = 240
  p.historyList.font = currentTheme().monoFont
  p.historySplitter = newSplitter(p.root, alRight)
  p.historyDir = defaultHistoryDir()

  when defined(posix):
    p.output = newTerminalView(p.root)
    p.output.onFinished = proc(code: int) =
      p.running = false
      p.appendLines [if code == 0: "[done (0)]" else: "[exited " & $code & "]"]
      p.syncButtons()
      let submitted = move(p.submitted)
      if submitted.len > 0 and submitted == p.cmdEdit.text and not p.running:
        discard p.submitInput()
      if not p.running and p.output.focused: p.focusInput()
    p.output.onTypeAhead = proc(text: string) =
      # typed right after a command ended: the next command's text, at once
      p.cmdEdit.setFocus()
      p.cmdEdit.insertText(text)
    p.output.onTypeAheadKey = proc(k: var Key, shift: ShiftState) =
      p.cmdEdit.setFocus()
      if p.running and k == keyEnter and shift == {}:
        p.submitted = p.cmdEdit.text
        k = Key(0)
      else:
        p.cmdEdit.doKeyDown(k, shift)
  else:
    p.output = newMemo(p.root)
    p.output.readOnly = true
    p.output.font = currentTheme().monoFont
  p.output.align = alClient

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

  let hpm = newPopupMenu(p.root)
  let hRun = hpm.addItem("&Run", proc(s: MenuItem) =
    let i = p.selectedHistory()
    if i >= 0: p.runCommand(p.history[i]))
  let hCopy = hpm.addItem("&Copy", proc(s: MenuItem) =
    let i = p.selectedHistory()
    if i >= 0: Application.clipboard = p.history[i])
  let hRemove = hpm.addItem("Re&move", proc(s: MenuItem) = p.removeHistory(p.selectedHistory()))
  hpm.addSeparator()
  let hClear = hpm.addItem("Clear &History", proc(s: MenuItem) = p.clearHistory())
  hpm.onPopup = proc(m: PopupMenu) =
    let has = p.selectedHistory() >= 0
    hRun.enabled = has and not p.running
    hCopy.enabled = has
    hRemove.enabled = has
    hClear.enabled = p.history.len > 0
  p.historyList.popupMenu = hpm
  p.historyList.onClick = proc(s: Control) =
    # edit before running: the line goes into the input, not to the shell
    let i = p.selectedHistory()
    if i >= 0:
      p.cmdEdit.text = p.history[i]
      if not p.running: p.cmdEdit.setFocus()
  p.historyList.onDblClick = proc(s: Control) =
    let i = p.selectedHistory()
    if i >= 0: p.runCommand(p.history[i])
  p.historyList.onKeyDown = proc(s: Control, key: var Key, shift: ShiftState) =
    if shift != {}: return
    let i = p.selectedHistory()
    if i < 0: return
    if key == keyEnter: p.runCommand(p.history[i])
    elif key == keyDelete: p.removeHistory(i)
    else: return
    key = Key(0)
  p.historyBtn.onClick = proc(s: Control) = p.toggleHistory()

  p.runBtn.onClick = proc(s: Control) = discard p.submitInput()
  p.stopBtn.onClick = proc(s: Control) = p.stop()
  p.clearBtn.onClick = proc(s: Control) = p.clear()
  p.cmdEdit.onKeyDown = proc(s: Control, key: var Key, shift: ShiftState) =
    if shift != {}: return
    if key == keyEnter: discard p.submitInput()
    elif key == keyUp: p.historyPrev()
    elif key == keyDown: p.historyNext()
    else: return
    key = Key(0)
  p.refreshCwd()
  p.syncButtons()
