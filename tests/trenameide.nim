## Find Usages and Rename Symbol in the running IDE.
import std/[unittest, os, strutils, tables]
import nimvcl
import ./ideproject
import ide/[mainform, uniteditor, messagespanel, fileio, ideform, codecmds, occurrences]

const HelperCode = """proc greetUser*(name: string): string =
  let prefix = "Hello, "
  result = prefix & name

proc otherProc*() =
  let prefix = "Ignored"
  discard prefix
"""

const UnitCode = """import helper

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

let demo = startIdeProject("renameide", UnitCode, HelperCode)
let ide = demo.ide
let helperPath = demo.projDir / "helper.nim"
let unit1Path = demo.projDir / "unit1.nim"
var errors: seq[string]
ide.showError = proc(text: string) = errors.add text
ide.reviewChanges = proc(review: ChangeReview): bool = false

suite "Find Usages / References":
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

suite "Rename Symbol":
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
    let counterPath = demo.projDir / "counter.nim"
    let indepPath = demo.projDir / "independent.nim"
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
    let indepPath = demo.projDir / "independent.nim"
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
    let outside = demo.root / "outside.nim"
    writeFile(outside, "proc greetUser() = discard\n")
    r = ide.applyRenamePlans(countPlans & @[FileRenamePlan(file: outside, edits: @[
      TextEditSpan(line: 0, col: 5, endLine: 0, endCol: 14, newText: "welcomeUser")])],
      "greetUser", "welcomeUser")
    check r.files == 0 and unchanged()
    check readFile(outside) == "proc greetUser() = discard\n"

    # the second closed file fails to write: the first is restored
    let helper2Path = demo.projDir / "helper2.nim"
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

demo.finish()
