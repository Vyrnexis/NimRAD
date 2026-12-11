## Headless IDE integration tests for the 8 editor & workbench features:
## 1. Navigate Back / Forward (Alt+Left / Alt+Right)
## 2. Highlight Occurrences Under Caret
## 3. Find Usages / References (Shift+F7 / Alt+F7)
## 4. Rename Symbol (F2)
## 5. Inline hex"#rrggbb" Color Swatches in Gutter
## 6. Maximize Editor / Focus Mode (Shift+Ctrl+F12)
## 7. Current-File Symbol Jump (# / Shift+Ctrl+O)
## 8. Lightweight Git Gutter Diffs & Branch in Status Bar

import std/[unittest, os, strutils, tables]
import nimvcl
import ide/[mainform, session, actions, uniteditor, messagespanel, quickopen,
            gitdiff, navhistory, fileio]

if not existsEnv("SDL_VIDEO_DRIVER"): putEnv("SDL_VIDEO_DRIVER", "offscreen")
putEnv("SDL_RENDER_DRIVER", "software")

let root = canonicalPath(getTempDir()) / ("nimrad-features-" & $getCurrentProcessId())
removeDir root
createDir root

Application.init()
let settingsFile = root / "settings.json"
let ide = newIdeForm(settingsFile = settingsFile)
ide.showWindow(1360, 860)

var errors: seq[string]
ide.showError = proc(text: string) = errors.add text
ide.askSave = proc(unitName: string): SaveChoice = scDiscard

let projDir = root / "DemoProj"
doAssert ide.newApplication(projDir, "DemoProj")

# Add a second plain unit `helper.nim` to the project
let helperPath = projDir / "helper.nim"
writeFile(helperPath, """proc greetUser*(name: string): string =
  let prefix = "Hello, "
  result = prefix & name

proc otherProc*() =
  let prefix = "Ignored"
  discard prefix
""")
doAssert ide.addToProject(helperPath)

# Populate unit1.nim with code exercising occurrences, usages, rename, swatches, symbols
let unit1Path = projDir / "unit1.nim"
let unit1Code = """import helper

const
  AccentCol = hex"#ff5500"
  # CommentCol = hex"#112233"

proc computeTotal*(a, b: int): int =
  let val = a + b
  # val in comment
  let msg = "val in string"
  discard msg
  result = val + val

proc runDemo*() =
  let s = greetUser("world")
  let t = computeTotal(1, 2)
  discard s
  discard t
"""

let ed1 = ide.openUnit("unit1")
doAssert ed1 != nil
ed1.showCode()
discard replaceAllCode(ed1.code, unit1Code)
doAssert ide.trySave(ed1)
ide.sync()

suite "1. Navigate Back / Forward":
  test "records jumps and navigates back and forward":
    ide.navHistory.clear()
    let e1 = ide.openUnit("unit1")
    e1.showCode()
    e1.gotoLine(1, 1)
    ide.recordNav()
    check ide.jumpTo(unit1Path, 14, 1)
    check ide.jumpTo(helperPath, 3, 1)
    ide.refreshActions()
    check ide.acts[aNavBack].enabled
    check not ide.acts[aNavForward].enabled

    check ide.navigateBack()
    check ide.activeEditor.unitName == "unit1"
    check ide.activeEditor.code.caretPos.line == 13
    ide.refreshActions()
    check ide.acts[aNavForward].enabled

    check ide.navigateBack()
    check ide.activeEditor.unitName == "unit1"
    check ide.activeEditor.code.caretPos.line == 0

    check ide.navigateForward()
    check ide.activeEditor.unitName == "unit1"
    check ide.activeEditor.code.caretPos.line == 13

    check ide.navigateForward()
    check ide.activeEditor.unitName == "helper"
    check ide.activeEditor.code.caretPos.line == 2

suite "2. Highlight Occurrences Under Caret":
  test "highlights code occurrences and skips comments/strings":
    let e1 = ide.openUnit("unit1")
    e1.showCode()
    # Line 7 (0-based): "  let val = a + b" -> caret on `val` (col 6)
    e1.code.caretPos = (7, 6)
    ide.refreshOccurrences(e1)
    let decs = e1.code.decorations(OccurrencesLayer)
    # `val` appears 3 times in code (line 7, and twice on line 11), NOT on line 8 comment or line 9 string
    check decs.len == 3
    for d in decs:
      check d.kind == dkBackground
      check d.startPos.line in [7, 11]

    # Moving caret onto keyword `let` clears occurrences
    e1.code.caretPos = (7, 3)
    ide.refreshOccurrences(e1)
    check e1.code.decorations(OccurrencesLayer).len == 0

suite "3. Find Usages / References":
  test "lists project-wide references in Messages":
    let e1 = ide.openUnit("unit1")
    e1.showCode()
    # Line 14 (0-based): "  let s = greetUser(\"world\")" -> caret on `greetUser` (col 12)
    e1.code.caretPos = (14, 12)
    check ide.findUsages()
    check ide.messages.msgs.len == 2
    var files: seq[string]
    for m in ide.messages.msgs:
      files.add extractFilename(m.file)
    check "unit1.nim" in files
    check "helper.nim" in files

suite "4. Rename Symbol":
  test "local rename scopes to routine and is a single undo step":
    let e1 = ide.openUnit("unit1")
    e1.showCode()
    let before = e1.code.text
    e1.code.caretPos = (7, 6)  # `val` inside computeTotal
    ide.askRename = proc(oldName: string, newName: var string): bool =
      check oldName == "val"
      newName = "totalVal"
      true
    check ide.renameSymbol()
    check "let totalVal = a + b" in e1.code.text
    check "result = totalVal + totalVal" in e1.code.text
    # comment and string untouched
    check "# val in comment" in e1.code.text
    check "\"val in string\"" in e1.code.text
    # single undo reverts all 3 occurrences
    e1.code.undo()
    check e1.code.text == before

  test "rejects invalid Nim identifier":
    errors.setLen(0)
    let e1 = ide.openUnit("unit1")
    e1.showCode()
    e1.code.caretPos = (7, 6)
    ide.askRename = proc(oldName: string, newName: var string): bool =
      newName = "123bad"
      true
    check not ide.renameSymbol()
    check errors.len == 1

  test "cross-unit rename updates open editor and closed file on disk":
    # Ensure helper is closed so disk atomic-write path is tested
    let eh = ide.editorOf("helper")
    if eh != nil:
      doAssert ide.closeEditor(eh, promptSave = false)
    let e1 = ide.openUnit("unit1")
    e1.showCode()
    e1.code.caretPos = (14, 12)  # `greetUser`
    ide.askRename = proc(oldName: string, newName: var string): bool =
      check oldName == "greetUser"
      newName = "welcomeUser"
      true
    check ide.renameSymbol()
    check "welcomeUser(\"world\")" in e1.code.text
    let diskHelper = readFile(helperPath)
    check "proc welcomeUser*(name: string): string =" in diskHelper
    # Undo restores unit1 in one step
    e1.code.undo()
    check "greetUser(\"world\")" in e1.code.text

suite "5. Inline hex\"#rrggbb\" Color Swatches":
  test "marks only code color literals with mkUser1 and coexists with bookmarks":
    let e1 = ide.openUnit("unit1")
    e1.showCode()
    ide.refreshColorSwatches(e1)
    # Line 3 (0-based): `  AccentCol = hex"#ff5500"`, line 4 is a comment
    check e1.code.hasMarker(3, MarkerKind.mkUser1)
    check not e1.code.hasMarker(4, MarkerKind.mkUser1)
    check ide.colorSwatches.hasKey(e1)
    check ide.colorSwatches[e1].hasKey(3)
    let c = ide.colorSwatches[e1][3]
    check c.r == 0xff'u8 and c.g == 0x55'u8 and c.b == 0x00'u8
    # Coexists with bookmark on same line
    e1.code.caretPos = (3, 0)
    check ide.toggleBookmark(1)
    check e1.code.hasMarker(3, MarkerKind.mkBookmark)
    check e1.code.hasMarker(3, MarkerKind.mkUser1)

suite "6. Maximize Editor / Focus Mode":
  test "hides all visible panels and restores exact prior visibility":
    ide.pnlProject.show()
    ide.pnlMessages.show()
    ide.pnlTodo.hide()
    ide.pnlExplorer.hide()
    check not ide.focusMode

    ide.toggleMaximizeEditor()
    ide.refreshActions()
    check ide.focusMode
    check ide.acts[aMaximizeEditor].checked
    check ide.pnlProject.state == dpHidden
    check ide.pnlMessages.state == dpHidden
    check ide.pnlTodo.state == dpHidden
    check ide.pnlExplorer.state == dpHidden

    ide.toggleMaximizeEditor()
    ide.refreshActions()
    check not ide.focusMode
    check not ide.acts[aMaximizeEditor].checked
    check ide.pnlProject.state != dpHidden
    check ide.pnlMessages.state != dpHidden
    check ide.pnlTodo.state == dpHidden
    check ide.pnlExplorer.state == dpHidden

suite "7. Current-File Symbol Jump (# / Shift+Ctrl+O)":
  test "lists only active file symbols and jumps on selection":
    let e1 = ide.openUnit("unit1")
    e1.showCode()
    e1.gotoLine(1, 1)
    var seenItems: seq[QuickOpenItem]
    ide.askQuickOpen = proc(initialQuery: string,
                            search: proc(q: string): seq[QuickOpenItem]): tuple[ok: bool, item: QuickOpenItem] =
      check initialQuery == "#"
      seenItems = search("#")
      for it in seenItems:
        if it.label == "runDemo":
          return (true, it)
      (false, QuickOpenItem())
    check ide.openQuickOpen("#")
    var labels: seq[string]
    for it in seenItems: labels.add it.label
    check "computeTotal" in labels
    check "runDemo" in labels
    check "otherProc" notin labels
    check e1.code.caretPos.line == 13

suite "8. Git Gutter Diffs & Branch in Status Bar":
  test "gracefully silent outside a git repo and applies diff markers":
    ide.clearGitState()
    check ide.gitBranch == ""
    check ide.status.panels[ord spGit].text == ""
    let e1 = ide.openUnit("unit1")
    e1.showCode()
    var diffs = initTable[int, GitLineKind]()
    diffs[0] = glAdded
    diffs[2] = glModified
    diffs[5] = glDeleted
    ide.applyGitDiffs(e1, diffs)
    check e1.code.hasMarker(0, MarkerKind.mkUser2)
    check e1.code.hasMarker(2, MarkerKind.mkUser2)
    check e1.code.hasMarker(5, MarkerKind.mkUser2)
    check not e1.code.hasMarker(1, MarkerKind.mkUser2)
    ide.clearGitState()
    check not e1.code.hasMarker(0, MarkerKind.mkUser2)

shutdownGitDiff()
ide.close()
removeDir root
