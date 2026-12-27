## The terminal panel inside the IDE.
import std/[unittest, os, sequtils, strutils]
import nimvcl
import ./[ideproject, waits]
import ide/[mainform, session, actions, terminalpanel, ideform, ideconfig, uniteditor]
when defined(posix): import ide/[terminal, ansi]

const UnitCode = """proc compute*(a: int, b: int): int =
  let sum = (a + b) * 2
  echo sum
  echo sum + 10
  result = sum
"""

let demo = startIdeProject("terminalide", UnitCode)
let ide = demo.ide

suite "Integrated Terminal Panel":
  test "hidden by default, toggles via action, and runs command in project dir":
    check ide.pnlTerminal.state == dpHidden
    discard ide.acts[aViewTerminal].execute()
    ide.refreshActions()
    check ide.pnlTerminal.state != dpHidden
    check ide.acts[aViewTerminal].checked
    ide.terminal.historyDir = getTempDir() / "nimrad_p3_hist"
    ide.settle                               # laid out: a narrow terminal wraps the output
    check ide.terminal.runCommand("echo phase3_ok")
    check waitUntil(proc(): bool = not ide.terminal.isRunning)
    # a line of its own: the panel also shows the command ("> echo phase3_ok")
    check waitUntil(proc(): bool =
      ide.terminal.output.text.splitLines.anyIt(it.strip == "phase3_ok"))
    discard ide.acts[aViewTerminal].execute()
    check ide.pnlTerminal.state == dpHidden

when defined(posix):
  let view = ide.terminal.output

  proc press(k: Key, shift: ShiftState = {}, repeat = false) =
    Application.dispatch(PlatformEvent(kind: ekKeyDown, windowId: ide.win.id, key: k,
                                       shift: shift, repeat: repeat))
    ide.settle

  proc typeText(t: string) =
    Application.dispatch(PlatformEvent(kind: ekTextInput, windowId: ide.win.id, text: t))

  proc received(): string =
    ## What `cat -v` has printed: every byte the program read, control keys as ^X.
    let all = view.text.replace("\n", "")
    all[all.rfind("READY") + 5 .. ^1]

  proc expect(bytes: string) =
    ## Exactly `bytes` since the program started: nothing lost, nothing twice.
    discard waitUntil(proc(): bool = received().len >= bytes.len)
    ide.settle
    checkpoint "received: " & received()
    check received() == bytes

  proc startCat() =
    ide.terminal.clear()
    check ide.terminal.runCommand("stty raw -echo -isig; printf 'READY'; exec cat -v")
    view.setFocus()
    check waitUntil(proc(): bool = "READY" in view.text.replace("\n", "").split("cat -v")[^1])
    ide.settle

  proc stopCat() =
    ide.terminal.stop()
    ide.settle

  suite "Terminal key modes":
    ide.pnlTerminal.show()
    ide.settle

    test "shared mode: the program gets what a terminal encodes, the IDE the rest":
      check ide.settings.terminalKeys == "shared"
      check not ide.acts[aSendNextKey].enabled
      check ide.acts[aTerminalAllKeys].enabled
      startCat()
      defer: stopCat()
      check ide.acts[aSendNextKey].enabled
      press(key('w'), {ssCtrl})
      press(key('f'), {ssCtrl})
      press(keyF9)
      press(keyF6)
      expect "^W^F^[[20~^[[17~"
      check view.focused
      press(key('f'), {ssAlt})            # the File menu
      check openPopups().len == 1
      press(keyEscape)
      check openPopups().len == 0
      expect "^W^F^[[20~^[[17~"

    test "program mode: every key, once; F6 leaves":
      startCat()
      defer: stopCat()
      discard ide.acts[aTerminalAllKeys].execute()
      defer: discard ide.acts[aTerminalAllKeys].execute()
      ide.settle
      check ide.acts[aTerminalAllKeys].checked
      check loadSettings(demo.root / "settings.json").terminalKeys == "program"
      check "All keys go to the program" in ide.terminal.cwdLabel.caption
      press(key('w'), {ssCtrl})
      press(key('f'), {ssAlt})
      typeText("f")                       # SDL may add a text event to Alt+F
      check openPopups().len == 0
      press(key('f'), {ssAlt, ssShift})
      press(key('f'), {ssCtrl, ssShift})
      press(key('1'), {ssCtrl})
      press(keySpace, {ssCtrl})
      press(key(']'), {ssCtrl})
      press(keyBackspace, {ssAlt})
      press(keyF9)
      press(key('a'))                     # plain text is unchanged
      typeText("a")
      let bytes = "^W^[f^[F^F1^@^]^[^?^[[20~a"
      expect bytes
      press(keyF6)
      check not view.focused
      expect bytes
      press(keyF6, {ssShift})
      check view.focused
      press(keyF6, {ssShift})
      check not view.focused
      expect bytes

    test "program mode does not reach past the terminal's focus or its program":
      discard ide.acts[aTerminalAllKeys].execute()
      defer: discard ide.acts[aTerminalAllKeys].execute()
      startCat()
      let ed = ide.activeEditor
      ed.showCode()
      ide.activeControl = ed.code
      press(key('a'), {ssCtrl})
      check ed.code.selectedText.len > 0
      expect ""
      stopCat()
      view.setFocus()
      press(keyF6)
      check not view.focused

    test "Send Next Key passes one key, IDE shortcuts, copy and F6 included":
      startCat()
      defer: stopCat()
      let ed = ide.activeEditor
      ide.activeControl = ed.code
      press(key('q'), {ssCtrl, ssShift})  # from the editor: the terminal is focused
      check view.focused
      check ide.status.panels[ord spMessage].text == "Next key goes to the program"
      press(key('q'), {ssCtrl, ssShift}, repeat = true)
      press(keyLShift, {ssShift})
      press(keyF6)
      check view.focused
      check ide.status.panels[ord spMessage].text == ""
      expect "^[[17~"
      press(key('q'), {ssCtrl, ssShift})
      press(key('c'), {ssCtrl, ssShift})
      press(key('q'), {ssCtrl, ssShift})
      press(key('a'))
      typeText("a")
      press(key('q'), {ssCtrl, ssShift})
      press(key('f'), {ssAlt})
      typeText("f")
      expect "^[[17~^Ca^[f"
      check openPopups().len == 0
      press(key('q'), {ssCtrl, ssShift})
      ide.activeControl = ed.code         # focus loss ends it
      view.setFocus()
      press(key('c'), {ssCtrl, ssShift})  # copy again, not ^C
      expect "^[[17~^Ca^[f"

    test "the program's end ends Send Next Key":
      startCat()
      discard ide.acts[aSendNextKey].execute()
      stopCat()
      check not ide.acts[aSendNextKey].enabled
      check ide.status.panels[ord spMessage].text != "Next key goes to the program"
      press(keyF6)
      check not view.focused

demo.finish()
