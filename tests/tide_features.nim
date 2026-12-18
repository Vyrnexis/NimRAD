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
            gitdiff, navhistory, fileio, ideform, codecmds, codepicker, occurrences, lspproto]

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
ide.reviewChanges = proc(review: ChangeReview): bool = false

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
    check ide.messages.searchHits.len == 2
    var files: seq[string]
    for m in ide.messages.searchHits:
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

  test "unresolved cross-unit rename changes nothing and lists usages":
    # No language server: `greetUser` is declared in helper.nim, so the
    # binding cannot be proven and nothing is renamed.
    let eh = ide.editorOf("helper")
    if eh != nil:
      doAssert ide.closeEditor(eh, promptSave = false)
    let helperBefore = readFile(helperPath)
    let e1 = ide.openUnit("unit1")
    e1.showCode()
    let before = e1.code.text
    e1.code.caretPos = (14, 12)  # `greetUser`
    ide.askRename = proc(oldName: string, newName: var string): bool =
      check oldName == "greetUser"
      newName = "welcomeUser"
      true
    check not ide.renameSymbol()
    check e1.code.text == before
    check readFile(helperPath) == helperBefore
    check ide.messages.searchHits.len == 2   # the usages, for review
    check ide.status.panels[ord spMessage].text.startsWith("Rename not applied")

  test "exported name spelled in an unrelated closed file is not renamed (R3)":
    let counterPath = projDir / "counter.nim"
    let indepPath = projDir / "independent.nim"
    writeFile(counterPath, "var count* = 0\nproc bump*() = inc count\n")
    let indepSrc = "proc independent*(count: int): int =\n  count + 1\n"
    writeFile(indepPath, indepSrc)
    doAssert ide.addToProject(counterPath)
    doAssert ide.addToProject(indepPath)
    let ei = ide.editorOf("independent")
    if ei != nil: doAssert ide.closeEditor(ei, promptSave = false)
    let ec = ide.openUnit("counter")
    doAssert ec != nil
    ec.showCode()
    let before = ec.code.text
    ec.code.caretPos = (0, 4)
    ide.askRename = proc(oldName: string, newName: var string): bool =
      newName = "total"
      true
    check not ide.renameSymbol()
    check ec.code.text == before
    check readFile(indepPath) == indepSrc
    check ide.messages.searchHits.len == 4   # counter.nim x2, independent.nim x2

  test "an unresolved top-level procedure needs the language server":
    let ec = ide.openUnit("counter")
    ec.showCode()
    let before = ec.code.text
    ec.code.caretPos = (1, 5)  # `bump`
    ide.askRename = proc(oldName: string, newName: var string): bool =
      newName = "increment"
      true
    check not ide.renameSymbol()
    check ec.code.text == before

  test "resolved multi-file rename preflights and rolls back a failed write":
    let indepPath = projDir / "independent.nim"
    let eh = ide.editorOf("helper")
    if eh != nil: doAssert ide.closeEditor(eh, promptSave = false)
    let ei = ide.editorOf("independent")
    if ei != nil: doAssert ide.closeEditor(ei, promptSave = false)
    let helperBefore = readFile(helperPath)
    let indepBefore = readFile(indepPath)
    let e1 = ide.openUnit("unit1")
    e1.showCode()
    let unitBefore = e1.code.text
    # What a language server would answer for `greetUser` (plus a made-up
    # edit in independent.nim so that two closed files are written).
    let plans = @[
      FileRenamePlan(file: helperPath, edits: @[
        TextEditSpan(line: 0, col: 5, endLine: 0, endCol: 14, newText: "welcomeUser")]),
      FileRenamePlan(file: indepPath, edits: @[
        TextEditSpan(line: 1, col: 2, endLine: 1, endCol: 7, newText: "welcomeUser")]),
      FileRenamePlan(file: unit1Path, edits: @[
        TextEditSpan(line: 14, col: 10, endLine: 14, endCol: 19, newText: "welcomeUser")])]
    proc unchanged(): bool =
      readFile(helperPath) == helperBefore and readFile(indepPath) == indepBefore and
        e1.code.text == unitBefore

    # an edit that no longer covers the old name: nothing applied
    var r = ide.applyRenamePlans(plans, "greetUser", "welcomeUser")
    check r.files == 0 and r.edits == 0
    check unchanged()
    check "independent.nim" in ide.status.panels[ord spMessage].text

    var good = plans
    good[1].edits[0].newText = "welcomeUser"
    let countPlans = @[good[0], good[2]]

    # an open editor changed since the rename was planned
    let stale = {canonicalPath(unit1Path): e1.code.model.version - 1}.toTable
    r = ide.applyRenamePlans(countPlans, "greetUser", "welcomeUser", stale)
    check r.files == 0 and unchanged()

    # a file outside the project
    let outside = root / "outside.nim"
    writeFile(outside, "proc greetUser() = discard\n")
    r = ide.applyRenamePlans(countPlans & @[FileRenamePlan(file: outside, edits: @[
      TextEditSpan(line: 0, col: 5, endLine: 0, endCol: 14, newText: "welcomeUser")])],
      "greetUser", "welcomeUser")
    check r.files == 0 and unchanged()
    check readFile(outside) == "proc greetUser() = discard\n"

    # the second closed file fails to write: the first is restored
    let helper2Path = projDir / "helper2.nim"
    let helper2Src = "import helper\nlet g* = greetUser(\"x\")\n"
    writeFile(helper2Path, helper2Src)
    doAssert ide.addToProject(helper2Path)
    let e2 = ide.editorOf("helper2")
    if e2 != nil: doAssert ide.closeEditor(e2, promptSave = false)
    let full = @[good[0],
      FileRenamePlan(file: helper2Path, edits: @[
        TextEditSpan(line: 1, col: 9, endLine: 1, endCol: 18, newText: "welcomeUser")]),
      good[2]]
    var writes: seq[string]
    let failingWriter = proc(path, text: string) =
      writes.add extractFilename(path)
      if extractFilename(path) == "helper2.nim": raise newException(IOError, "disk full")
      writeFileAtomic(path, text)
    errors.setLen(0)
    r = ide.applyRenamePlans(full, "greetUser", "welcomeUser",
                             {canonicalPath(unit1Path): e1.code.model.version}.toTable, failingWriter)
    check writes == @["helper.nim", "helper2.nim"]
    check r.files == 0 and r.edits == 0
    check unchanged()
    check readFile(helper2Path) == helper2Src
    check errors.len == 1 and "restored" in errors[0]

    # and with every write succeeding, all three files change
    r = ide.applyRenamePlans(full, "greetUser", "welcomeUser",
                             {canonicalPath(unit1Path): e1.code.model.version}.toTable)
    check r.files == 3 and r.edits == 3
    check "proc welcomeUser*(name: string): string =" in readFile(helperPath)
    check "welcomeUser(\"x\")" in readFile(helper2Path)
    check "welcomeUser(\"world\")" in e1.code.text
    check "2 closed files were saved" in ide.status.panels[ord spMessage].text
    ide.openUnit("unit1").showCode()
    ide.editUndo()
    check unchanged()
    check readFile(helper2Path) == helper2Src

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

suite "Typing in the IDE":
  test "symbol queries use the current buffer before idle, including undo and redo":
    let ed = ide.openUnit("unit1")
    ed.showCode()
    let c = ed.code
    c.text = "proc firstName() = discard"
    check ed.codeSymbols.syms[0].name == "firstName"
    c.replaceRange((0, 5), (0, 10), "second")
    check ed.codeSymbols.syms[0].name == "secondName"
    check c.undo()
    check ed.codeSymbols.syms[0].name == "firstName"
    check c.redo()
    check ed.codeSymbols.syms[0].name == "secondName"

  test "automatic hints and completion follow edits to multiline lexical state":
    let ed = ide.openUnit("unit1")
    ed.showCode()
    let c = ed.code
    ide.activeControl = c
    ide.settings.autoCompleteDelayMs = 0
    c.text = "proc zzWork(x, y: int) = discard\n#[\nzzWork"
    c.insertAt((2, 6), "(")
    check not tipOpen()
    c.replaceRange((1, 0), (1, 2), "discard")
    c.insertAt((2, 7), "1,")
    check tipOpen()
    check "zzWork(x, y: int)" in tipText()
    hideTip()
    c.replaceRange((1, 0), (1, 7), "let s = \"\"\"")
    c.replaceRange((2, 0), (2, 9), "zz")
    c.insertAt((2, 2), "W")
    ide.flushAutoComplete()
    check not codepicker.isOpen()
    c.insertAt((1, c.lineAt(1).len), "\"\"\"")
    c.insertAt((2, 3), "o")
    ide.flushAutoComplete()
    check codepicker.isOpen()
    ide.pressKey(keyEscape)

  test "idle scans use only the final text and caret, preserving live diagnostics":
    let ed = ide.openUnit("unit1")
    ed.showCode()
    let c = ed.code
    c.text = "let shade = hex\"#abc\"\nproc render() =\n  echo shade"
    c.caretPos = (2, 9)
    ide.sync()
    ide.pnlExplorer.show()
    ide.refreshExplorer()
    check c.decorations(OccurrencesLayer).len == 2
    check c.hasMarker(0, MarkerKind.mkUser1)
    check ide.breadcrumbsLabel.caption.endsWith("render")
    ide.lspDiagnostics(lspFileOf(ed), @[
      LspDiag(line: 1, col: 5, endLine: 1, endCol: 11, severity: 1, message: "edited"),
      LspDiag(line: 2, col: 2, endLine: 2, endCol: 6, severity: 2, message: "kept")])
    ide.outlineDelay = 60
    c.replaceRange((1, 5), (1, 11), "paint")
    check c.decorations(LspDecoLayer).len == 1
    check c.decorations(OccurrencesLayer).len == 0
    c.insertAt((0, 0), "#[\n")
    c.insertAt((1, 0), "let hidden = hex\"#fff\"\n]#\n")
    c.replaceRange((3, 17), (3, 20), "123")
    c.caretPos = (5, 9)
    ide.flush()
    ide.flushOutline()
    check ide.bcVersion != c.model.version
    check ide.outlineVersion != c.model.version
    ide.outlineDelay = 0
    ide.flush()
    ide.flushOutline()
    check ide.bcVersion == c.model.version
    check ide.breadcrumbsLabel.caption.endsWith("paint")
    check ide.explorer.items.len == 2
    check ide.explorer.items[1].name == "paint"
    check ide.explorer.items[1].line == 5
    check c.markerLines(MarkerKind.mkUser1) == @[3]
    check ide.colorSwatches[ed][3] == rgb(0x11, 0x22, 0x33)
    check c.decorations(OccurrencesLayer).len == 2
    check c.decorations(LspDecoLayer)[0].startPos == (5, 2)
    check c.decorations(LspDecoLayer)[0].tip == "kept"
    check ide.gotoDefinition()
    check c.caretPos == (3, 4)
    # the server may list a diagnostic twice: it shows once
    let twice = LspDiag(line: 2, col: 2, endLine: 2, endCol: 6, severity: 1, message: "twice")
    ide.lspDiagnostics(lspFileOf(ed), @[twice, twice])
    check c.decorations(LspDecoLayer).len == 1
    check ide.lsp.live[lspFileOf(ed)].len == 1
    ide.lspDiagnostics(lspFileOf(ed), @[])

  test "reload restores unchanged swatches and closing a pending tab cancels its scans":
    let ed = ide.openUnit("unit1")
    let text = "let shade = hex\"#abc\""
    ed.code.text = text
    ide.sync()
    ed.code.text = text
    ide.outlineDelay = 0
    ide.flush()
    check ed.code.hasMarker(0, MarkerKind.mkUser1)
    ide.outlineDelay = 60
    ed.code.insertAt((0, 0), "#")
    check ide.closeEditor(ed, promptSave = false)
    let next = ide.openUnit("helper")
    next.showCode()
    ide.outlineDelay = 0
    ide.flush()
    check ed notin ide.pendingScans
    check ed notin ide.colorSwatches
    check ide.breadcrumbsLabel.caption.startsWith("helper.nim")

shutdownGitDiff()
ide.close()
removeDir root
