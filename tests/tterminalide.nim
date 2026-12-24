## The terminal panel inside the IDE.
import std/[unittest, os, sequtils, strutils]
import nimvcl
import ./[ideproject, waits]
import ide/[mainform, session, actions, terminalpanel, ideform]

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

demo.finish()
