## Headless IDE integration tests for Phase 3 features:
## 1. Split Form & Code View (Ctrl+\)
## 2. Integrated Terminal Panel (Alt+T)
## 3. Introduce Variable (Shift+Ctrl+V) & Extract Proc (Shift+Ctrl+M)

import std/[unittest, os, sequtils, strutils, monotimes, times]
import nimvcl
import ide/[mainform, session, actions, uniteditor, terminalpanel, gitdiff, fileio]

if not existsEnv("SDL_VIDEO_DRIVER"): putEnv("SDL_VIDEO_DRIVER", "offscreen")
putEnv("SDL_RENDER_DRIVER", "software")

let root = canonicalPath(getTempDir()) / ("nimrad-phase3-" & $getCurrentProcessId())
removeDir root
createDir root

Application.init()
let settingsFile = root / "settings.json"
let ide = newIdeForm(settingsFile = settingsFile)
ide.showWindow(1360, 860)
ide.askSave = proc(unitName: string): SaveChoice = scDiscard

let projDir = root / "Phase3Proj"
doAssert ide.newApplication(projDir, "Phase3Proj")

let ed1 = ide.openUnit("unit1")
doAssert ed1 != nil
ed1.showCode()
let code = """proc compute*(a: int, b: int): int =
  let sum = (a + b) * 2
  echo sum
  echo sum + 10
  result = sum
"""
discard replaceAllCode(ed1.code, code)
doAssert ide.trySave(ed1)
ide.sync()

suite "1. Split Form & Code View":
  test "toggles side-by-side form and code view and syncs action state":
    let e1 = ide.openUnit("unit1")
    check e1.isForm and e1.hasDesigner
    check not e1.splitView
    check ide.toggleSplitView()
    ide.refreshActions()
    check e1.splitView
    check ide.acts[aSplitView].checked
    check ide.toggleSplitView()
    ide.refreshActions()
    check not e1.splitView
    check not ide.acts[aSplitView].checked

suite "2. Integrated Terminal Panel":
  test "hidden by default, toggles via action, and runs command in project dir":
    check ide.pnlTerminal.state == dpHidden
    discard ide.acts[aViewTerminal].execute()
    ide.refreshActions()
    check ide.pnlTerminal.state != dpHidden
    check ide.acts[aViewTerminal].checked
    ide.terminal.historyDir = getTempDir() / "nimrad_p3_hist"
    check ide.terminal.runCommand("echo phase3_ok")
    # generous: a loaded Windows runner can take seconds to start cmd.exe
    let deadline = getMonoTime() + initDuration(seconds = 30)
    while ide.terminal.isRunning and getMonoTime() < deadline:
      Application.processMessages()
      sleep 10
    Application.processMessages()
    check not ide.terminal.isRunning
    # a line of its own: the panel also shows the command ("> echo phase3_ok")
    check ide.terminal.output.text.splitLines.anyIt(it.strip == "phase3_ok")
    discard ide.acts[aViewTerminal].execute()
    check ide.pnlTerminal.state == dpHidden

suite "3. Introduce Variable & Extract Proc":
  test "Introduce Variable extracts expression in one undo step":
    let e1 = ide.openUnit("unit1")
    e1.showCode()
    let before = e1.code.text
    # Line 1: `  let sum = (a + b) * 2` -> select `(a + b)` at cols 12..19
    e1.code.select((1, 12), (1, 19))
    ide.askText = proc(caption, prompt: string, value: var string): bool =
      value = "pairSum"
      true
    check ide.introduceVariable()
    check "  let pairSum = (a + b)" in e1.code.text
    check "  let sum = pairSum * 2" in e1.code.text
    e1.code.undo()
    check e1.code.text == before

  test "Extract Proc extracts statements with inferred params in one undo step":
    let e1 = ide.openUnit("unit1")
    e1.showCode()
    let before = e1.code.text
    # Select lines 2..3 (`echo sum` and `echo sum + 10`)
    e1.code.select((2, 0), (3, e1.code.lineAt(3).len))
    ide.flush()
    check ide.acts[aExtractProc].enabled
    ide.askText = proc(caption, prompt: string, value: var string): bool =
      value = "logSteps"
      true
    check ide.extractProc()
    check "proc logSteps(sum: auto) =" in e1.code.text
    check "  logSteps(sum)" in e1.code.text
    e1.code.undo()
    check e1.code.text == before

if ide.terminal != nil: ide.terminal.shutdown()
shutdownGitDiff()
ide.close()
removeDir root
