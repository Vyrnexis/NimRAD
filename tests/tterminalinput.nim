## Drive the actual nimvcl focus chain and inspect the bytes read on the slave.
when defined(posix):
  import std/[assertions, monotimes, os, strutils, times]
  import nimvcl
  import ide/[terminalpanel, terminal, ansi]

  # a paste cannot end its own bracket, not even with a mark cut in two
  doAssert bracketPaste("a\nb") == "\e[200~a\nb\e[201~"
  for bad in ["\e[201~id\r", "\e[20\e[201~1~id\r", "\e[2\e[20\e[201~1~01~id\r"]:
    doAssert bracketPaste(bad) == "\e[200~id\r\e[201~"

  if not existsEnv("SDL_VIDEO_DRIVER"): putEnv("SDL_VIDEO_DRIVER", "offscreen")
  putEnv("SDL_RENDER_DRIVER", "software")
  Application.init()
  let host = newForm(nil, 900, 450)
  host.show()
  let panel = newTerminalPanel(host)
  panel.historyDir = ""
  panel.showHistory(false)
  host.syncMetrics()

  proc press(k: Key, shift: ShiftState = {}) =
    Application.dispatch(PlatformEvent(kind: ekKeyDown, windowId: host.win.id,
                                       key: k, shift: shift))

  proc pumpUntil(cond: proc(): bool) =
    let until = getMonoTime() + initDuration(seconds = 60)
    while not cond():
      doAssert getMonoTime() < until, panel.output.text
      Application.processMessages(10)

  block input:
    defer: panel.shutdown()
    let bytes = "ab\eOA\t\e[21~\x03\e[200~xy\e[201~\r"
    let cmd = "stty raw -echo; printf '\\033[?1049h\\033[?1h\\033[?2004h'; " &
      "received=$(dd bs=1 count=" & $bytes.len & " 2>/dev/null | od -An -tx1); " &
      "printf '\\033[?1049l%s\\r\\n' \"$received\""
    panel.cmdEdit.text = cmd
    panel.focusInput()
    press(keyEnter)
    pumpUntil(proc(): bool = panel.output.screen.bracketedPaste)
    doAssert panel.output.focused and panel.output.screen.alternate
    Application.dispatch(PlatformEvent(kind: ekTextInput, windowId: host.win.id, text: "ab"))
    press(keyUp)
    press(keyTab)
    press(keyF10)
    press(key('c'), {ssCtrl})
    Application.clipboard = "xy"
    press(key('v'), {ssCtrl, ssShift})
    press(keyEnter)
    pumpUntil(proc(): bool = not panel.isRunning)
    doAssert not panel.output.screen.alternate and panel.cmdEdit.focused
    let output = panel.output.text.toLowerAscii.splitWhitespace.join()
    doAssert bytes.toHex.toLowerAscii in output, output
    doAssert panel.history == @[cmd]
    doAssert keyBytes(keyUp, {}, false) == "\e[A"
    doAssert keyBytes(keyF1, {}, false) == "\eOP"
    doAssert keyBytes(keyLeft, {ssCtrl}, false) == "\e[1;5D"

    panel.clear()
    doAssert panel.runCommand("while :; do printf 'streaming\\n'; done")
    pumpUntil(proc(): bool = panel.output.screen.scrollback > 0)
    panel.stop()
    doAssert panel.runCommand("printf 'finished'")
    pumpUntil(proc(): bool = not panel.isRunning)
    doAssert "finished\n[done (0)]" in panel.output.text

    # typing in the output once the command ended goes to the next command
    panel.cmdEdit.text = ""
    panel.output.setFocus()
    doAssert panel.output.focused
    Application.dispatch(PlatformEvent(kind: ekTextInput, windowId: host.win.id, text: "cd .."))
    doAssert panel.cmdEdit.focused and panel.cmdEdit.text == "cd ..", panel.cmdEdit.text
    # and so do editing keys such as Backspace
    panel.output.setFocus()
    press(keyBackspace)
    doAssert panel.cmdEdit.focused and panel.cmdEdit.text == "cd .", panel.cmdEdit.text
    press(keyBackspace)
    doAssert panel.cmdEdit.text == "cd ", panel.cmdEdit.text
