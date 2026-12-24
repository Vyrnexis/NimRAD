## Undo branches in the IDE: capture through the editor's own Undo and the IDE's
## history stepping, restoring as one undo step, bookmarks, the saved version,
## reload steps, and coordinated project edits (`undobranches`, `branchcmds`,
## `changebatch.branchRestoreBlock`).
import std/[unittest, os, strutils, times]
import nimvcl
import ide/[mainform, project, uniteditor, session, bookmarks, ideform, codecmds, changebatch,
            branchcmds, lspproto, fileio, occurrences, actions, gitdiff]

if not existsEnv("SDL_VIDEO_DRIVER"): putEnv("SDL_VIDEO_DRIVER", "offscreen")
putEnv("SDL_RENDER_DRIVER", "software")

let root = canonicalPath(getTempDir()) / ("nimrad-undobranch-" & $getCurrentProcessId())
removeDir root
createDir root

Application.init()
Application.reraiseDefects = true
let ide = newIdeForm(settingsFile = root / "settings.json", diskCheckDelay = 0.0)
ide.showWindow(1000, 700)
var errors: seq[string]
ide.showError = proc(text: string) = errors.add text
ide.askForgetStep = proc(text, choice: string): bool =
  errors.add text
  false
ide.askSave = proc(unitName: string): SaveChoice = scDiscard
ide.askMissing = proc(unitName: string, files: seq[string]): MissingChoice = mcCancel
let dir = root / "Demo"
doAssert ide.newApplication(dir, "Demo")

var counter = 0

type Unit = tuple[ed: UnitEditor, path: string]

proc addUnit(text: string): Unit =
  inc counter
  let name = "ub" & $counter
  let path = dir / (name & ".nim")
  writeFile(path, text)
  doAssert ide.addToProject(path)
  result = (ide.openUnit(name), path)
  doAssert result.ed != nil
  result.ed.showCode()

proc type0(ed: UnitEditor, s: string) = ed.code.insertAt((0, 0), s)

suite "undo branches in the editor":
  test "Undo with the keys, then an edit: the branch is there and restores in one step":
    let u = addUnit("alpha\nbeta\ngamma\n")
    let ed = u.ed
    ed.type0 "1"
    ed.type0 "2"
    let tip = ed.code.text
    ed.code.undo()
    ed.code.undo()
    check ed.code.text == "alpha\nbeta\ngamma\n"
    ed.type0 "X"
    check ed.branches.count == 1
    let b = ed.branches.branches[0]
    check b.text == tip
    let steps = ed.code.model.undoTopId
    check ide.restoreBranch(ed, b.serial).ok
    check ed.code.text == tip
    check ed.code.model.undoTopId > steps
    check ed.branches.count == 0                  # it is the text now
    # Undo brings the text before the restore back, in ONE step
    ed.code.undo()
    check ed.code.text == "Xalpha\nbeta\ngamma\n"
    # Redo restores the branch again; nothing is lost by switching
    ed.code.redo()
    check ed.code.text == tip

  test "the IDE's Undo and Redo feed the same branches":
    let u = addUnit("one\ntwo\n")
    let ed = u.ed
    ed.type0 "a"
    ed.type0 "b"
    ide.stepHistory(ed, redo = false)
    ide.stepHistory(ed, redo = false)
    ed.type0 "c"
    check ed.branches.count == 1
    check ed.branches.branches[0].text == "ba" & "one\ntwo\n"

  test "restoring while redo steps exist keeps them as a new branch":
    let u = addUnit("one\n")
    let ed = u.ed
    ed.type0 "a"
    ed.type0 "b"
    let tipB = ed.code.text                       # "baone"
    ed.code.undo()
    ed.type0 "X"                                  # abandons "baone"
    let first = ed.branches.branches[0].serial
    ed.code.undo()
    ed.code.undo()                                # back to "one"
    ed.code.redo()                                # "aone"
    check ed.code.canRedo
    let redoTip = "Xaone\n"
    check ide.restoreBranch(ed, first).ok
    check ed.code.text == tipB
    check ed.branches.count == 1                  # the redo tip, kept
    check ed.branches.branches[0].text == redoTip

  test "bookmarks and markers follow their lines through a restore, undone with it":
    let u = addUnit("a\nb\nc\nd\ne\n")
    let ed = u.ed
    ed.code.insertAt((0, 0), "N\nM\n")             # two lines in, ...
    discard ed.code.model.replace((3, 0), (4, 0), "", ekOther)   # ... "b" out
    let tip = ed.code.text
    check tip == "N\nM\na\nc\nd\ne\n"
    ed.code.undo()
    ed.code.undo()
    ed.code.insertAt((0, 1), "?")                 # abandons `tip`
    check ed.code.text == "a?\nb\nc\nd\ne\n"
    ed.bookmarks.set(0, 2)                        # c
    ed.bookmarks.set(1, 4)                        # e
    ed.code.addMarker(3, MarkerKind.mkBreakpoint) # d
    ed.code.addMarker(4, MarkerKind.mkBreakpoint) # e
    proc where(): array[4, int] =
      [ed.bookmarks.lineOf(0), ed.bookmarks.lineOf(1),
       ed.code.markerLines(MarkerKind.mkBreakpoint)[0],
       ed.code.markerLines(MarkerKind.mkBreakpoint)[1]]
    check where() == [2, 4, 3, 4]
    check ide.restoreBranch(ed, ed.branches.branches[0].serial).ok
    check ed.code.text == tip
    check where() == [3, 5, 4, 5]                 # c, e, d, e: two lines in, one out
    check ed.code.markerLines(MarkerKind.mkBreakpoint).len == 2
    ed.code.undo()                                # the restore, as one step
    check ed.code.text == "a?\nb\nc\nd\ne\n"
    check where() == [2, 4, 3, 4]
    ed.code.redo()
    check ed.code.text == tip
    check where() == [3, 5, 4, 5]

  test "the saved text stays identifiable":
    let u = addUnit("s\n")
    let ed = u.ed
    ed.type0 "a"
    check ide.trySave(ed)
    check not ed.modified
    ed.code.undo()
    ed.type0 "b"
    check ed.branches.count == 1
    check ed.branches.branches[0].saved
    check ed.branches.branches[0].text == "as\n"
    # a branch that was never saved is not marked
    ed.type0 "c"
    ed.code.undo()
    ed.type0 "d"
    check not ed.branches.branches[0].saved

  test "a reload with undo is a step of its own branch":
    let u = addUnit("x\ny\n")
    let ed = u.ed
    ed.type0 "#"
    check ide.trySave(ed)
    writeFile(u.path, "#x\ny\nz\n")
    setLastModificationTime(u.path, fromUnix(1_900_000_100))
    check ide.checkDiskChanges(force = true) == 1
    check ed.code.text == "#x\ny\nz\n"
    check not ed.modified
    ed.code.undo()                                # the reload
    check ed.code.text == "#x\ny\n"
    ed.type0 "Q"
    check ed.branches.count == 1
    check ed.branches.branches[0].text == "#x\ny\nz\n"
    check ed.branches.branches[0].saved           # the text that was on disk
    check ide.restoreBranch(ed, ed.branches.branches[0].serial).ok
    check ed.code.text == "#x\ny\nz\n"

  test "closing and reopening starts without branches":
    let u = addUnit("k\n")
    let ed = u.ed
    ed.type0 "a"
    ed.code.undo()
    ed.type0 "b"
    check ed.branches.count == 1
    check ide.trySave(ed)
    check ide.closeEditor(ed, promptSave = false)
    let again = ide.openUnit(u.path.splitFile.name)
    check again != nil and again.branches.count == 0
    again.showCode()

  test "restore refuses read-only, missing and identical branches":
    let u = addUnit("r\n")
    let ed = u.ed
    check not ide.restoreBranch(ed, 99).ok
    ed.type0 "a"
    ed.code.undo()
    ed.type0 "b"
    let b = ed.branches.branches[0]
    ed.code.readOnly = true
    check not ide.restoreBranch(ed, b.serial).ok
    ed.code.readOnly = false
    check ide.restoreBranch(ed, b.serial).ok
    check errors.len == 0

suite "undo branches and coordinated edits":
  var first, second, firstPath, secondPath: string
  var ed: UnitEditor

  proc span(col: int): TextEditSpan =
    TextEditSpan(line: 0, col: col, endLine: 0, endCol: col + 5, newText: "item")

  proc setup(): ChangeBatch =
    ## `echo token` in an open unit and a closed one, renamed together.
    inc counter
    first = "cb" & $counter & "a"
    second = "cb" & $counter & "b"
    firstPath = dir / (first & ".nim")
    secondPath = dir / (second & ".nim")
    writeFile(firstPath, "echo token\nlet y = 1\n")
    writeFile(secondPath, "echo token\n")
    for p in [firstPath, secondPath]: doAssert ide.addToProject(p)
    let tab = ide.editorOf(second)
    if tab != nil: doAssert ide.closeEditor(tab, promptSave = false)
    ed = ide.openUnit(first)
    ed.showCode()
    ide.changeHistory.setLen 0
    let plans = @[FileRenamePlan(file: firstPath, edits: @[span(5)]),
                  FileRenamePlan(file: secondPath, edits: @[span(5)])]
    doAssert ide.applyRenamePlans(plans, "token", "item") == (2, 2)
    doAssert ide.changeHistory.len == 1
    result = ide.changeHistory[0]

  test "a branch that holds a rename cannot be restored in one file":
    let batch = setup()
    ed.type0 "# "                                # after the rename
    ide.stepHistory(ed, redo = false)            # the edit
    ide.stepHistory(ed, redo = false)            # the rename, in both files
    check batch.undone
    check readFile(secondPath) == "echo token\n"
    ed.type0 "other "                            # discards the rename: the batch is detached
    check batch.detached
    check ed.branches.count == 1
    let b = ed.branches.branches[0]
    check b.coordinated
    check b.text == "# echo item\nlet y = 1\n"
    let before = ed.code.text
    let r = ide.restoreBranch(ed, b.serial)
    check not r.ok
    check "several files" in r.msg
    check ed.code.text == before
    check ed.branches.count == 1                 # still there, for a preview

  test "a branch made after a rename waits while the rename is undone":
    let batch = setup()
    ed.type0 "#"
    ide.stepHistory(ed, redo = false)            # the edit
    ed.type0 "x"                                 # abandons "#echo item..."
    check ed.branches.count == 1
    let b = ed.branches.branches[0]
    check b.text == "#echo item\nlet y = 1\n"
    check not b.coordinated                      # the rename is before the branch
    check b.ancestry.len == 1
    check ide.branchRestoreBlock(ed, b) == ""    # applied in both files
    ide.stepHistory(ed, redo = false)            # "x"
    ide.stepHistory(ed, redo = false)            # the rename, in both files
    check batch.undone
    check readFile(secondPath) == "echo token\n"
    check ed.code.text == "echo token\nlet y = 1\n"
    let r = ide.restoreBranch(ed, b.serial)
    check not r.ok
    check "2 files" in r.msg
    check ed.code.text == "echo token\nlet y = 1\n"   # not reapplied in this file alone
    check readFile(secondPath) == "echo token\n"
    check ed.branches.count == 1
    # the rename is the same in both files again once it is redone
    ide.stepHistory(ed, redo = true)
    check not batch.undone
    check ide.restoreBranch(ed, b.serial).ok
    check ed.code.text == "#echo item\nlet y = 1\n"
    check readFile(secondPath) == "echo item\n"

  test "a branch keeps waiting when an edit discarded the undone rename":
    let batch = setup()
    ed.type0 "#"
    ide.stepHistory(ed, redo = false)
    ed.type0 "x"
    let b = ed.branches.branches[0]
    ide.stepHistory(ed, redo = false)
    ide.stepHistory(ed, redo = false)
    check batch.undone
    ed.type0 "other "                            # discards the redo of the rename
    check batch.detached
    check ide.changeHistory.len == 0             # nothing left to undo or redo
    check not ide.restoreBranch(ed, b.serial).ok
    check readFile(secondPath) == "echo token\n"

  test "a closed-file replace undone and then discarded blocks no later branch":
    inc counter
    first = "cb" & $counter & "a"
    second = "cb" & $counter & "b"
    firstPath = dir / (first & ".nim")
    secondPath = dir / (second & ".nim")
    writeFile(firstPath, "echo token\nlet y = 1\n")
    writeFile(secondPath, "echo token\n")
    for p in [firstPath, secondPath]: doAssert ide.addToProject(p)
    let tab = ide.editorOf(second)
    if tab != nil: doAssert ide.closeEditor(tab, promptSave = false)
    ed = ide.openUnit(first)
    ed.showCode()
    ide.changeHistory.setLen 0
    # a replace of the closed file alone: a step of no editor, anchored here
    let plans = @[FileRenamePlan(file: secondPath, edits: @[span(5)])]
    let disk = ide.prepareRename(plans, "token", "item")
    disk.replacement = true
    check ide.applyBatch(disk)
    check disk.diskOnly
    check ide.changeHistory.len == 1
    ide.stepHistory(ed, redo = false)            # undoes the disk step only
    check disk.undone
    check readFile(secondPath) == "echo token\n"
    ed.type0 "x"                                 # edits at the anchor: the redo is gone
    check ide.changeHistory.len == 0
    check disk.targets[0].before == "" and disk.targets[0].after == ""   # no payload kept
    ed.type0 "a"
    ide.stepHistory(ed, redo = false)
    ed.type0 "b"                                 # abandons the text with "a"
    check ed.branches.count == 1
    let b = ed.branches.branches[0]
    check b.ancestry.len == 0                    # the discarded step is not part of it
    check ide.branchRestoreBlock(ed, b) == ""
    check ide.restoreBranch(ed, b.serial).ok

  test "a rename in one file is an ordinary step: its branch restores":
    let u = addUnit("echo token\nlet y = 1\n")
    check ide.applyRenamePlans(@[FileRenamePlan(file: u.path, edits: @[span(5)])],
                               "token", "item") == (1, 1)
    check ide.changeHistory.len == 0
    let renamed = u.ed.code.text
    check renamed == "echo item\nlet y = 1\n"
    ide.stepHistory(u.ed, redo = false)          # undoes the rename
    u.ed.type0 "x"                               # abandons the renamed text
    check u.ed.branches.count == 1
    let b = u.ed.branches.branches[0]
    check b.text == renamed
    check not b.coordinated
    check ide.branchRestoreBlock(u.ed, b) == ""
    check ide.restoreBranch(u.ed, b.serial).ok
    check u.ed.code.text == renamed

  test "a branch from before an applied rename waits until the rename is undone":
    inc counter
    first = "cb" & $counter & "a"
    second = "cb" & $counter & "b"
    firstPath = dir / (first & ".nim")
    secondPath = dir / (second & ".nim")
    writeFile(firstPath, "echo token\nlet y = 1\n")
    writeFile(secondPath, "echo token\n")
    for p in [firstPath, secondPath]: doAssert ide.addToProject(p)
    let tab = ide.editorOf(second)
    if tab != nil: doAssert ide.closeEditor(tab, promptSave = false)
    ed = ide.openUnit(first)
    ed.showCode()
    ide.changeHistory.setLen 0
    ed.type0 "a"
    ed.type0 "b"
    ed.code.undo()
    ed.type0 "X"                                 # abandons "ba..."
    let b = ed.branches.branches[0]
    check not b.coordinated
    let plans = @[FileRenamePlan(file: firstPath, edits: @[span(7)]),
                  FileRenamePlan(file: secondPath, edits: @[span(5)])]
    check ide.applyRenamePlans(plans, "token", "item") == (2, 2)
    let batch = ide.changeHistory[0]
    let r = ide.restoreBranch(ed, b.serial)
    check not r.ok
    check "2 files" in r.msg
    ide.stepHistory(ed, redo = false)            # the rename, in both files
    check batch.undone
    # the batch is still there (undone, not detached): restoring is possible and
    # drops the redo of the rename like any edit does
    check ide.restoreBranch(ed, b.serial).ok
    check batch.detached
    check readFile(secondPath) == "echo token\n"

  test "a rename whose other participant closed still protects the open file":
    inc counter
    first = "cb" & $counter & "a"
    second = "cb" & $counter & "b"
    firstPath = dir / (first & ".nim")
    secondPath = dir / (second & ".nim")
    writeFile(firstPath, "echo token\nlet y = 1\n")
    writeFile(secondPath, "echo token\n")
    for p in [firstPath, secondPath]: doAssert ide.addToProject(p)
    let other = ide.openUnit(second)
    ed = ide.openUnit(first)
    ed.showCode()
    ide.changeHistory.setLen 0
    ed.type0 "a"
    ed.type0 "b"
    ed.code.undo()
    ed.type0 "X"                                 # abandons "ba..."
    let b = ed.branches.branches[0]
    let plans = @[FileRenamePlan(file: firstPath, edits: @[span(7)]),
                  FileRenamePlan(file: secondPath, edits: @[span(5)])]
    check ide.applyRenamePlans(plans, "token", "item") == (2, 2)
    let batch = ide.changeHistory[0]
    check ide.trySave(other)
    check ide.closeEditor(other, promptSave = false)
    check batch.detached and not batch.undone     # applied, but one participant is gone
    check ide.changeHistory.len == 1
    let before = ed.code.text
    check "echo item" in before
    check ide.branchRestoreBlock(ed, b).len > 0
    let r = ide.restoreBranch(ed, b.serial)
    check not r.ok
    check "2 files" in r.msg
    check ed.code.text == before                  # the rename stays in this file
    check ed.branches.count == 1
    # forgetting the step (the user's choice) is what frees the branch
    ide.changeHistory.setLen 0
    check ide.restoreBranch(ed, b.serial).ok

  test "a refused rename changes no branches":
    let u = addUnit("echo token\n")
    let ed2 = u.ed
    ed2.type0 "a"
    ed2.code.undo()                               # an excursion with a redo step
    check ed2.branches.inExcursion
    ed2.type0 "b"                                 # real edit: the branch "a..." exists
    check ed2.branches.count == 1
    let plans = @[FileRenamePlan(file: u.path, edits: @[span(5 + 1)]),
                  FileRenamePlan(file: dir / "nonexistent.nim", edits: @[span(5)])]
    check ide.applyRenamePlans(plans, "token", "item") == (0, 0)
    let n = ed2.branches.count
    check not ed2.branches.inExcursion
    ed2.type0 "c"
    check ed2.branches.count == n

suite "Edit > Undo Branches":
  var rows: seq[BranchRow]
  var asked = 0
  var act: proc(i: int, a: UndoBranchAction): ActResult
  var diffs: seq[string]
  ide.showBranches = proc(title: string, r: seq[BranchRow], a: proc(i: int, a: UndoBranchAction): ActResult) =
    inc asked
    rows = r
    act = a
  ide.showDiff = proc(file, caption: string, data: sink LineDiff) = diffs.add caption

  test "the command is enabled for code and lists the branches, newest first":
    let u = addUnit("one\ntwo\n")
    let ed = u.ed
    ide.refreshActions()
    check ide.acts[aUndoBranches].enabled
    asked = 0
    ide.acts[aUndoBranches].execute()
    check asked == 0                                # nothing to list yet
    ed.type0 "a"
    check ide.trySave(ed)
    ed.code.undo()
    ed.type0 "b"
    ed.type0 "c"
    ed.code.undo()
    ed.type0 "d"
    ide.acts[aUndoBranches].execute()
    check asked == 1
    check rows.len == 2
    check rows[0].note == ""                         # "cbone" was never saved
    check rows[1].note == "saved version"
    check rows[0].lines == "3" and rows[1].lines == "3"
    check rows[0].change == "+1 -1 lines" and rows[1].change == "+1 -1 lines"
    check rows[0].time.len == 19

  test "Preview compares and changes nothing, Restore is one undo step":
    let u = addUnit("one\ntwo\n")
    let ed = u.ed
    ed.type0 "a"
    ed.code.undo()
    ed.type0 "b"
    let text = ed.code.text
    let steps = ed.code.model.undoTopId
    asked = 0
    diffs.setLen 0
    ide.acts[aUndoBranches].execute()
    check asked == 1 and rows.len == 1
    check act(0, ubPreview).ok
    check diffs.len == 1 and "Undo branch" in diffs[0]
    check ed.code.text == text and ed.code.model.undoTopId == steps
    check act(0, ubRestore).ok
    check ed.code.text == "aone\ntwo\n"
    ed.code.undo()
    check ed.code.text == text
    check not act(5, ubRestore).ok

  test "a branch that cannot be restored is listed as preview only":
    let batchFirst = dir / "pv1.nim"
    let batchSecond = dir / "pv2.nim"
    writeFile(batchFirst, "echo token\n")
    writeFile(batchSecond, "echo token\n")
    for p in [batchFirst, batchSecond]: doAssert ide.addToProject(p)
    let tab = ide.editorOf("pv2")
    if tab != nil: doAssert ide.closeEditor(tab, promptSave = false)
    let ed = ide.openUnit("pv1")
    ed.showCode()
    ide.changeHistory.setLen 0
    let plans = @[FileRenamePlan(file: batchFirst, edits: @[TextEditSpan(line: 0, col: 5, endLine: 0, endCol: 10, newText: "item")]),
                  FileRenamePlan(file: batchSecond, edits: @[TextEditSpan(line: 0, col: 5, endLine: 0, endCol: 10, newText: "item")])]
    check ide.applyRenamePlans(plans, "token", "item") == (2, 2)
    ide.stepHistory(ed, redo = false)                # the rename, in both files
    ed.type0 "x"                                     # discards the rename's redo: a branch
    check ed.branches.count == 1 and ed.branches.branches[0].coordinated
    asked = 0
    diffs.setLen 0
    ide.acts[aUndoBranches].execute()
    check asked == 1 and rows.len == 1
    check rows[0].note == "preview only: project-wide change"
    check act(0, ubPreview).ok and diffs.len == 1
    let r = act(0, ubRestore)
    check not r.ok and "several files" in r.msg
    check ed.code.text == "xecho token\n"

removeDir root
