## Workspace transactions with real editors and files, including failures at
## the atomic write boundary. No language server or interactive dialogs.
import std/[assertions, os, osproc, sequtils, strutils, tables, times]
import nimvcl
import ide/[mainform, session, ideform, uniteditor, codecmds, fileio, occurrences, gitdiff, lspproto, lspclient, project, changebatch, proctree]

let root = canonicalPath(getTempDir()) / ("nimrad-review-" & $getCurrentProcessId())
removeDir root
createDir root
Application.init()
Application.reraiseDefects = true  # an assertion in a callback must fail the test
let ide = newIdeForm(settingsFile = root / "settings.json")
ide.showWindow(1200, 760)
var errors: seq[string]
ide.showError = proc(msg: string) = errors.add msg
var forget = false   # the answer when a multi-file step cannot be stepped together
ide.askForgetStep = proc(text, choice: string): bool =
  errors.add text
  forget
ide.askSave = proc(name: string): SaveChoice = scDiscard
let dir = root / "Demo"
doAssert ide.newApplication(dir, "Demo")

let
  first = dir / "first.nim"
  second = dir / "second.nim"
  active = dir / "unit1.nim"
  raw = "\xEF\xBB\xBFlet token* = \"é😃\"\r\necho token\r\n"
  other = "echo \"😃\", token\r\n"
  src = "echo token\n"
for (path, content) in [(first, raw), (second, other)]:
  writeFile(path, content)
  doAssert ide.addToProject(path)
  let tab = ide.editorOf(path.splitFile.name)
  if tab != nil: doAssert ide.closeEditor(tab, promptSave = false)
let ed = ide.openUnit("unit1")
ed.showCode()
ed.code.text = src
let saved = readFile(active)

proc span(line, col: int): TextEditSpan =
  TextEditSpan(line: line, col: col, endLine: line, endCol: col + 5, newText: "item")
let plans = @[
  FileRenamePlan(file: first, edits: @[span(0, 4), span(1, 5)]),
  FileRenamePlan(file: second, edits: @[span(0, other.find("token"))]),
  FileRenamePlan(file: active, edits: @[span(0, 5)])]

proc apply(): tuple[files, edits: int] = ide.applyRenamePlans(plans, "token", "item")

block changedDuringWrite:
  atomicWriteHook = proc(path: string) =
    if path == second: writeFile(second, other & "# someone else\n")
  doAssert apply() == (0, 0)
  atomicWriteHook = nil
  doAssert readFile(first) == raw and readFile(second) == other & "# someone else\n"
  doAssert ed.code.text == src and readFile(active) == saved
  doAssert "restored" in errors[^1]
  writeFile(second, other)

block writerFailsAfterPublishing:
  proc lateFailure(path, text: string) =
    writeFileAtomic(path, text)
    if path == second: raise newException(IOError, "late failure")
  doAssert ide.applyRenamePlans(plans, "token", "item", writeClosed = lateFailure) == (0, 0)
  doAssert readFile(first) == raw and readFile(second) == other
  doAssert ed.code.text == src and "restored" in errors[^1]

block staleEditorAfterDiskWrite:
  atomicWriteHook = proc(path: string) =
    if path == second and ed.code.text == src: ed.code.insertAt((0, 0), "#")
  doAssert apply() == (0, 0)
  atomicWriteHook = nil
  doAssert readFile(first) == raw and readFile(second) == other
  doAssert ed.code.text == "#" & src
  ed.code.undo()
  doAssert ed.code.text == src

block rollbackPreservesNewerWrites:
  atomicWriteHook = proc(path: string) =
    if path == second:
      writeFile(first, "newer")
      raise newException(IOError, "disk full")
  doAssert apply() == (0, 0)
  atomicWriteHook = nil
  doAssert "could not restore first.nim" in errors[^1]
  doAssert readFile(first) == "newer" and readFile(second) == other
  doAssert ed.code.text == src
  writeFile(first, raw)

block preservesEncoding:
  doAssert apply() == (3, 4)
  doAssert readFile(first) == raw.replace("token", "item")
  doAssert readFile(second) == other.replace("token", "item")
  doAssert ed.code.text == "echo item\n" and readFile(active) == saved

proc unchanged() =
  doAssert ed.code.text == src and readFile(active) == saved
  doAssert readFile(first) == raw and readFile(second) == other

proc changed() =
  doAssert ed.code.text == "echo item\n" and readFile(active) == saved
  doAssert readFile(first) == raw.replace("token", "item")
  doAssert readFile(second) == other.replace("token", "item")

block ordinaryAndSharedHistory:
  ed.code.insertAt((0, 0), "#")
  ide.activeControl = ed.code
  ide.pressKey('z'.key, {ssCtrl})
  changed()
  ide.pressKey('z'.key, {ssCtrl})
  unchanged()
  ide.pressKey('z'.key, {ssCtrl, ssShift})
  changed()
  ide.pressKey('y'.key, {ssCtrl})
  doAssert ed.code.text == "#echo item\n"
  ide.editUndo()
  changed()

block blockedAndFailedUndo:
  atomicWriteHook = proc(path: string) =
    if path == second: raise newException(IOError, "disk full")
  ide.editUndo()
  changed()
  atomicWriteHook = nil
  ide.editUndo()
  unchanged()
  atomicWriteHook = proc(path: string) =
    if path == second: raise newException(IOError, "disk full during redo")
  ide.editRedo()
  atomicWriteHook = nil
  unchanged()
  doAssert "restored" in errors[^1]
  ide.editRedo()
  changed()
  ide.editUndo()
  unchanged()

block conflictsKeepTheStep:
  # A conflict that can be resolved keeps the coordinated step: nothing changes,
  # native history never steps across it, and the step works once resolved.
  errors.setLen 0
  ide.editRedo()
  changed()
  writeFile(first, "newer")
  ide.editUndo()
  doAssert "file changed on disk" in errors[^1] and ide.changeHistory.len == 1
  doAssert readFile(first) == "newer" and ed.code.text == "echo item\n"
  writeFile(first, raw.replace("token", "item"))   # the external change is reverted
  ide.editUndo()
  unchanged()
  # Undo, open a participant that was closed, Redo: the step waits for it to close.
  let opened = ide.openUnit("second")
  opened.showCode()
  discard ide.openUnit("unit1")
  ide.activeControl = ed.code
  ide.pressKey('y'.key, {ssCtrl})
  doAssert "editor opened or closed" in errors[^1]
  unchanged()
  doAssert "token" in opened.code.text and ide.changeHistory.len == 1
  doAssert ide.closeEditor(opened, promptSave = false)
  ide.pressKey('y'.key, {ssCtrl})
  changed()
  # Keeping the external change is an explicit choice: undo only this file.
  writeFile(first, "newer")
  forget = true
  ide.editUndo()
  forget = false
  doAssert "Resolve the conflict" in errors[^1]
  doAssert ed.code.text == src and ide.changeHistory.len == 0
  doAssert readFile(first) == "newer" and readFile(second) == other.replace("token", "item")
  ide.editRedo()                                   # now an ordinary step of this file
  doAssert ed.code.text == "echo item\n" and readFile(first) == "newer"
  ide.editUndo()
  doAssert ed.code.text == src
  writeFile(first, raw)
  writeFile(second, other)
  errors.setLen 0

block closedParticipantNeedsAChoice:
  # A participant closed with its part: the step can never run again. Undo in
  # the survivor asks every time, and only the user's choice steps this file.
  let peer = ide.openUnit("second")
  peer.showCode()
  discard ide.openUnit("unit1")
  ide.activeControl = ed.code
  doAssert apply() == (3, 4)
  doAssert ide.closeEditor(peer, promptSave = false)
  doAssert ide.changeHistory.len == 1 and ide.changeHistory[0].detached
  ide.editUndo()
  ide.editUndo()
  doAssert errors.len == 2 and errors.allIt("lost its history" in it and "no longer" in it)
  doAssert ed.code.text == "echo item\n" and ide.changeHistory.len == 1
  forget = true
  ide.editUndo()
  forget = false
  doAssert ed.code.text == src and ide.changeHistory.len == 0
  doAssert readFile(first) == raw.replace("token", "item") and readFile(second) == other
  ide.editRedo()
  doAssert ed.code.text == "echo item\n"
  ide.editUndo()
  doAssert ed.code.text == src and errors.len == 3
  writeFile(first, raw)
  errors.setLen 0
  ide.openUnit("unit1").showCode()

block consecutiveRenames:
  doAssert apply() == (3, 4)
  var next = plans
  for plan in next.mitems:
    for edit in plan.edits.mitems:
      dec edit.endCol
      edit.newText = "renamed"
  doAssert ide.applyRenamePlans(next, "item", "renamed") == (3, 4)
  for pass in 0..1:
    doAssert ed.code.text == "echo renamed\n"
    doAssert readFile(first) == raw.replace("token", "renamed")
    doAssert readFile(second) == other.replace("token", "renamed")
    ide.editUndo()
    changed()
    ide.editUndo()
    unchanged()
    if pass == 0:
      ide.editRedo()
      changed()
      ide.editRedo()

block multipleOpenBuffers:
  let peer = ide.openUnit("second")
  let peerBefore = peer.code.text
  peer.showCode()
  doAssert apply() == (3, 4)
  doAssert peer.code.text == peerBefore.replace("token", "item")
  doAssert readFile(second) == other
  ed.code.insertAt((0, 0), "#")
  ide.editUndo()  # cannot undo through unreviewed typing in a peer
  doAssert peer.code.text == peerBefore.replace("token", "item")
  doAssert ed.code.text == "#echo item\n"
  ide.openUnit("unit1").showCode()
  ide.editUndo()
  doAssert ed.code.text == "echo item\n"
  ide.editUndo()
  unchanged()
  doAssert peer.code.text == peerBefore
  ide.editRedo()
  doAssert peer.code.text == peerBefore.replace("token", "item")
  doAssert ed.code.text == "echo item\n"
  ide.openUnit("second").showCode()
  ide.editUndo()
  unchanged()

doAssert ide.closeEditor(ide.editorOf("second"), promptSave = false)
ide.openUnit("unit1").showCode()
ide.askRename = proc(old: string, name: var string): bool =
  doAssert old == "token"
  name = "item"
  true

var pending: RenameProc
proc capture(file: string, line, col: int, name: string, cb: RenameProc): bool =
  doAssert file == active and name == "item"
  pending = cb
  true
proc start(): RenameProc =
  ed.code.caretPos = (0, 5)
  doAssert ide.renameSymbol(capture)
  result = pending
  pending = nil

proc tokenEdit(line, col: int): LspTextEdit =
  LspTextEdit(line: line, col: col, endLine: line, endCol: col + 5, newText: "item")

let edits = LspWorkspaceEdit(files: @[
  LspFileEdits(file: active, edits: @[tokenEdit(0, 5)]),
  LspFileEdits(file: first, edits: @[tokenEdit(0, 4), tokenEdit(1, 5)]),
  LspFileEdits(file: second, edits: @[tokenEdit(0, utf8ColToUtf16(other, other.find("token")))])])

block cancelAndApply:
  var seen = 0
  var approve = false
  ide.reviewChanges = proc(review: ChangeReview): bool =
    inc seen
    doAssert review.canApply and review.totalChanges == 4
    doAssert review.files.len == 3 and review.files[1].changes == 2
    doAssert review.files[0].current == src and not review.files[0].onDisk
    doAssert review.files[1].current == decodeFileText(raw) and review.files[1].onDisk
    doAssert review.files[2].proposed == decodeFileText(other).replace("token", "item")
    unchanged()
    approve
  let v = ed.code.model.version
  start()(edits)
  doAssert seen == 1 and ed.code.model.version == v
  unchanged()
  approve = true
  let cb = start()
  cb(edits)
  cb(edits) # reject duplicate callback
  doAssert seen == 2
  changed()
  ide.editUndo()
  unchanged()

block staleReplies:
  var seen = 0
  ide.reviewChanges = proc(review: ChangeReview): bool =
    inc seen
    true
  let earlier = start()
  let later = start()
  earlier(edits)
  writeFile(first, raw & "# new content\n")
  later(edits)
  doAssert readFile(first) == raw & "# new content\n"
  writeFile(first, raw)
  let beforeTyping = start()
  ed.code.insertAt((0, 0), "#")
  beforeTyping(edits)
  doAssert ed.code.text == "#" & src
  ide.editUndo()
  let beforeOpening = start()
  let peer = ide.openUnit("second")
  ide.openUnit("unit1").showCode()
  beforeOpening(edits)
  doAssert ide.closeEditor(peer, promptSave = false)
  var stale = edits
  stale.files[0].versioned = true
  stale.files[0].version = ed.code.model.version - 1
  start()(stale)
  var invalid = edits
  invalid.files[^1].edits[0].endCol = 99
  start()(invalid)
  var external = edits
  external.files[^1].file = root / "outside.nim"
  writeFile(external.files[^1].file, other)
  start()(external)
  doAssert readFile(external.files[^1].file) == other
  doAssert seen == 0
  unchanged()

block stalePreview:
  ide.reviewChanges = proc(review: ChangeReview): bool =
    writeFile(first, raw & "# new\n")
    true
  start()(edits)
  doAssert readFile(first) == raw & "# new\n" and readFile(second) == other
  doAssert ed.code.text == src
  writeFile(first, raw)
  ide.reviewChanges = proc(review: ChangeReview): bool =
    ed.code.insertAt((0, 0), "#")
    true
  start()(edits)
  doAssert ed.code.text == "#" & src
  ide.editUndo()
  unchanged()

block unresolvedIsNeverApplicable:
  var seen = 0
  ide.reviewChanges = proc(review: ChangeReview): bool =
    inc seen
    doAssert not review.canApply and "Unresolved" in review.warning
    doAssert review.totalChanges == 4 and review.files.len == 3
    true # even a hook returning true cannot authorize an unsafe rename
  ed.code.caretPos = (0, 5)
  doAssert not ide.renameSymbol()
  start()(LspWorkspaceEdit(incomplete: true, files: edits.files))
  doAssert seen == 2
  unchanged()

block resolvedSingleFileStillNeedsReview:
  var seen = 0
  ide.reviewChanges = proc(review: ChangeReview): bool =
    inc seen
    doAssert review.canApply and review.files.len == 1
    false
  start()(LspWorkspaceEdit(files: @[edits.files[0]]))
  doAssert seen == 1
  unchanged()

block openMainFileRename:
  let mainEd = ide.openUnit("Demo")
  doAssert mainEd != nil and ide.isMainEditor(mainEd)
  mainEd.showCode()
  let mainPath = canonicalPath(ide.project.mainPath)
  let mainLocalSrc = "proc run() =\n  let value = 1\n  echo value\n"
  mainEd.code.text = mainLocalSrc
  ide.askRename = proc(old: string, name: var string): bool =
    doAssert old == "value"
    name = "amount"
    true
  mainEd.code.caretPos = (1, 6)
  doAssert ide.renameSymbol()
  doAssert mainEd.code.text == mainLocalSrc.replace("value", "amount")
  ide.editUndo()
  doAssert mainEd.code.text == mainLocalSrc

  # Cross-file LSP rename touching open main program file
  let mainSharedSrc = "echo token\n"
  mainEd.code.text = mainSharedSrc
  ide.openUnit("unit1").showCode()
  ide.askRename = proc(old: string, name: var string): bool =
    doAssert old == "token"
    name = "item"
    true
  var reviewSeen = 0
  ide.reviewChanges = proc(review: ChangeReview): bool =
    inc reviewSeen
    doAssert review.canApply and review.files.len == 2
    true
  let crossEdits = LspWorkspaceEdit(files: @[
    LspFileEdits(file: active, edits: @[tokenEdit(0, 5)]),
    LspFileEdits(file: mainPath, edits: @[tokenEdit(0, 5)])])
  start()(crossEdits)
  doAssert reviewSeen == 1
  doAssert ed.code.text == "echo item\n"
  doAssert mainEd.code.text == "echo item\n"
  ide.editUndo()
  doAssert ed.code.text == src
  doAssert mainEd.code.text == mainSharedSrc
  doAssert ide.closeEditor(mainEd, promptSave = false)
  ide.openUnit("unit1").showCode()

block exactStepIdentityBoundary:
  # Case A: ordinary edits return to the same text as `t.after`, then undo/redo.
  # Must never trigger coordinated undo or write closed files on the wrong step.
  doAssert apply() == (3, 4)
  changed()
  var diskWrites = 0
  atomicWriteHook = proc(path: string) = inc diskWrites
  ed.code.insertAt((0, 0), "#")
  ed.code.replaceRange((0, 0), (0, 1), "")
  doAssert ed.code.text == "echo item\n"
  let errsBefore = errors.len
  ide.editUndo()  # undo deleting '#' -> "#echo item\n"
  doAssert ed.code.text == "#echo item\n"
  doAssert diskWrites == 0 and errors.len == errsBefore
  ide.editRedo()  # redo deleting '#' -> "echo item\n" (matches t.after, wrong stepId!)
  doAssert ed.code.text == "echo item\n"
  doAssert diskWrites == 0 and errors.len == errsBefore
  ide.editUndo()  # must still undo the ordinary edit, NOT the batch!
  doAssert ed.code.text == "#echo item\n"
  doAssert diskWrites == 0 and errors.len == errsBefore
  ide.editUndo()  # undo inserting '#' -> back at batch step
  doAssert ed.code.text == "echo item\n"
  doAssert diskWrites == 0 and errors.len == errsBefore
  ide.editUndo()  # now at exact batch stepId -> coordinated undo runs
  doAssert diskWrites == 2 and errors.len == errsBefore
  unchanged()

  # Case B: ordinary edit transitions `after -> before` on top of undo stack
  # (`item` -> `token` -> `item`, undo + redo of the ordinary edit).
  # Must not silently desync closed files from editor undo history!
  atomicWriteHook = nil
  doAssert apply() == (3, 4)
  changed()
  diskWrites = 0
  atomicWriteHook = proc(path: string) = inc diskWrites
  ed.code.replaceRange((0, 5), (0, 9), "token")
  doAssert ed.code.text == src
  ed.code.replaceRange((0, 5), (0, 10), "item")
  doAssert ed.code.text == "echo item\n"
  ide.editUndo()  # native undo of ordinary `token -> item`
  doAssert ed.code.text == src and diskWrites == 0
  ide.editRedo()  # native redo back to `echo item\n` (wrong stepId!)
  doAssert ed.code.text == "echo item\n" and diskWrites == 0
  ide.editUndo()  # must undo ordinary edit only; closed files stay at `item`!
  doAssert ed.code.text == src and diskWrites == 0
  doAssert readFile(first) == raw.replace("token", "item")
  doAssert readFile(second) == other.replace("token", "item")
  ide.editUndo()  # undo ordinary `item -> token` -> back to `echo item\n` at batch stepId
  doAssert ed.code.text == "echo item\n" and diskWrites == 0
  ide.editUndo()  # NOW at exact batch stepId -> coordinated undo restores everything!
  doAssert diskWrites == 2
  atomicWriteHook = nil
  unchanged()

block failedApplyRollbackDropsRedo:
  let peer = ide.openUnit("second")
  let peerBefore = peer.code.text
  peer.showCode()
  ide.openUnit("unit1").showCode()
  let prevOnCodeEdit = ide.onCodeEdit
  var sawStepping = false
  ide.onCodeEdit = proc(changedEd: UnitEditor) =
    if changedEd == peer and ed.code.text == src:
      sawStepping = ide.steppingHistory
      ed.code.insertAt((0, 0), "#")  # sabotage second open editor mid-baApply
  doAssert apply() == (0, 0)
  ide.onCodeEdit = prevOnCodeEdit
  doAssert sawStepping
  doAssert not ide.steppingHistory
  doAssert readFile(first) == raw
  doAssert peer.code.text == peerBefore
  doAssert not peer.code.canRedo and peer.code.model.redoTopId == 0
  doAssert not peer.code.redo() and peer.code.text == peerBefore
  doAssert ed.code.text == "#" & src
  ed.code.undo()
  doAssert ed.code.text == src
  doAssert ide.closeEditor(peer, promptSave = false)
  ide.openUnit("unit1").showCode()

block batchedEditSingleNotificationAndCaretPreserved:
  var lines: seq[string]
  var manyEdits: seq[TextEditSpan]
  for i in 0 ..< 50:
    lines.add "echo token"
    manyEdits.add TextEditSpan(line: i, col: 5, endLine: i, endCol: 10, newText: "itemName")
  let bigSrc = lines.join("\n") & "\n"
  ed.code.text = bigSrc
  ed.code.caretPos = (49, 7)
  let prevOnCodeEdit = ide.onCodeEdit
  var editEvents = 0
  ide.onCodeEdit = proc(changedEd: UnitEditor) =
    if changedEd == ed: inc editEvents
  let res = ide.applyRenamePlans(@[FileRenamePlan(file: active, edits: manyEdits)],
                                 "token", "itemName")
  ide.onCodeEdit = prevOnCodeEdit
  doAssert res == (1, 50)
  doAssert editEvents == 1
  doAssert ed.code.caretPos.line == 49
  doAssert ed.code.caretPos == (49, 13)
  ide.editUndo()
  doAssert ed.code.text == bigSrc
  doAssert ed.code.caretPos == (49, 7)
  ed.code.text = src

block detachOnReloadAndClearPayload:
  # Single open editor + closed files: reload detaches and drops active batch
  ide.changeHistory.setLen 0
  doAssert apply() == (3, 4)
  doAssert ide.changeHistory.len == 1
  let soleBatch = ide.changeHistory[0]
  doAssert ed.reloadFromDisk()
  doAssert soleBatch.detached
  for t in soleBatch.targets:
    doAssert t.before.len == 0 and t.after.len == 0 and t.edits.len == 0
  doAssert ide.changeHistory.len == 0
  writeFile(first, raw)
  writeFile(second, other)
  ed.code.text = src

  # Two open editors + closed file: reloading one detaches batch, clears payload,
  # and keeps the guard in the peer so peer cannot partially undo it.
  let peer = ide.openUnit("second")
  let peerBefore = peer.code.text
  peer.showCode()
  doAssert apply() == (3, 4)
  doAssert ide.changeHistory.len == 1
  let sharedBatch = ide.changeHistory[0]
  doAssert ed.reloadFromDisk()
  doAssert sharedBatch.detached
  for t in sharedBatch.targets:
    doAssert t.before.len == 0 and t.after.len == 0 and t.edits.len == 0
  doAssert ide.changeHistory.len == 1
  let errsBefore = errors.len
  ide.editUndo()  # peer tries to undo detached batch -> blocked!
  doAssert errors.len == errsBefore + 1 and "lost its history" in errors[^1]
  doAssert peer.code.text == peerBefore.replace("token", "item")
  doAssert ide.closeEditor(peer, promptSave = false)
  doAssert ide.changeHistory.len == 0
  writeFile(first, raw)
  writeFile(second, other)
  ed.code.text = src
  ide.openUnit("unit1").showCode()

block chordSkipsCoordinatedHistory:
  doAssert apply() == (3, 4)
  changed()
  ide.activeControl = ed.code
  ide.pressKey('k'.key, {ssCtrl})
  doAssert ed.code.inChord
  ide.pressKey('z'.key, {ssCtrl})
  doAssert not ed.code.inChord
  # Coordinated stepHistory did not run while in Ctrl+K chord
  doAssert readFile(first) == raw.replace("token", "item")
  doAssert readFile(second) == other.replace("token", "item")
  # Restore clean state
  discard ed.code.redo()
  ide.editUndo()
  unchanged()

block loneCrAndOpenEditorBom:
  # Closed file with lone \r line endings + open editor starting with literal U+FEFF on line 0
  let crContent = "let token = 1\recho token\r"
  writeFile(first, crContent)
  let bomOpenSrc = "\xEF\xBB\xBFlet token = 1\n"
  ed.code.text = "let token = 1\n"
  ed.code.insertAt((0, 0), "\xEF\xBB\xBF")
  doAssert ed.code.text == bomOpenSrc
  let bomColUtf8 = bomOpenSrc.find("token")
  let bomColUtf16 = utf8ColToUtf16(bomOpenSrc.splitLines[0], bomColUtf8)
  ide.askRename = proc(old: string, name: var string): bool =
    doAssert old == "token"
    name = "item"
    true
  var reviewSeen = 0
  ide.reviewChanges = proc(review: ChangeReview): bool =
    inc reviewSeen
    doAssert review.canApply and review.files.len == 2
    doAssert review.files[0].current == bomOpenSrc
    true
  ed.code.caretPos = (0, bomColUtf8)
  doAssert ide.renameSymbol(capture)
  let cb = pending
  pending = nil
  let crEdits = LspWorkspaceEdit(files: @[
    LspFileEdits(file: active, edits: @[tokenEdit(0, bomColUtf16)]),
    LspFileEdits(file: first, edits: @[tokenEdit(0, 4), tokenEdit(1, 5)])])
  cb(crEdits)
  doAssert reviewSeen == 1
  doAssert ed.code.text == bomOpenSrc.replace("token", "item")
  doAssert readFile(first) == crContent.replace("token", "item")
  ide.editUndo()
  doAssert ed.code.text == bomOpenSrc
  doAssert readFile(first) == crContent
  writeFile(first, raw)
  ed.code.text = src

block lazyClosedFileSnapshots:
  let sources = ide.renameSources()
  doAssert sources[fileKey(active)].loaded and sources[fileKey(active)].target.before == src
  doAssert not sources[fileKey(first)].loaded and sources[fileKey(first)].target.before.len == 0
  doAssert not sources[fileKey(second)].loaded and sources[fileKey(second)].target.before.len == 0
  # Server edit touching active + first lazily loads first, leaving second unloaded.
  let partial = LspWorkspaceEdit(files: @[edits.files[0], edits.files[1]])
  let batch = ide.serverRename(sources, partial, "token", "item", ed,
                               IdentSpan(line: 0, col: 5, endCol: 10))
  doAssert batch.targets.len == 2
  doAssert sources[fileKey(first)].loaded and sources[fileKey(first)].target.before == raw
  doAssert not sources[fileKey(second)].loaded and sources[fileKey(second)].target.before.len == 0
  # Stale disk detection catches same-size mtime change on a lazily loaded closed file.
  let sources2 = ide.renameSources()
  doAssert not sources2[fileKey(second)].loaded
  let modifiedSameSize = other.replace("echo", "ECHO")
  doAssert modifiedSameSize.len == other.len
  writeFile(second, modifiedSameSize)
  setLastModificationTime(second, getLastModificationTime(second) + initDuration(seconds = 2))
  var caught = false
  try:
    discard ide.serverRename(sources2, edits, "token", "item", ed,
                             IdentSpan(line: 0, col: 5, endCol: 10))
  except IOError as e:
    caught = "file changed on disk" in e.msg
  doAssert caught
  writeFile(second, other)

block unsafeLocalsRequireReviewEvenWithLsp:
  # Parameters, inner block locals, self-referencing initializers, and top-level shadows
  # must never bypass the review dialog even when LSP returns single-file edits.
  for caseSrc in [
    "proc alpha(token: int): int =\n  token + 1\n",
    "proc alpha(ok: bool): int =\n  if ok:\n    let token = 1\n    result = token\n",
    "proc alpha(): int =\n  let token = token + 1\n  result = token\n",
    "const token = 0\nproc alpha(): int =\n  let token = 1\n  result = token\n",
  ]:
    ed.code.text = caseSrc
    let ls = splitSourceLines(caseSrc)
    var caretLine, caretCol = -1
    var lspEdits: seq[LspTextEdit]
    for ln, s in ls:
      var pos = 0
      while true:
        let idx = s.find("token", pos)
        if idx < 0: break
        if caretLine < 0 or (ln > 0 and caretLine == 0 and caseSrc.startsWith("const")):
          caretLine = ln
          caretCol = idx
        lspEdits.add tokenEdit(ln, idx)
        pos = idx + 5
    var seen = 0
    ide.reviewChanges = proc(review: ChangeReview): bool =
      inc seen
      doAssert review.canApply
      false
    ed.code.caretPos = (caretLine, caretCol)
    doAssert ide.renameSymbol(capture)
    let cb = pending
    pending = nil
    cb(LspWorkspaceEdit(files: @[LspFileEdits(file: active, edits: lspEdits)]))
    doAssert seen == 1
    doAssert ed.code.text == caseSrc
  ed.code.text = src

block lspRenameErrorTimeoutCrash:
  const mockRenameSrc = """
import std/[json, os, strutils]
import ide/lspproto
proc readMsg(): string =
  var len = -1
  while true:
    var line: string
    if not stdin.readLine(line): quit 0
    if line.len == 0: break
    if line.toLowerAscii.startsWith("content-length:"): len = parseInt(line[15 .. ^1].strip)
  if len < 0: quit 2
  result = newString(len)
  if len > 0 and stdin.readBuffer(addr result[0], len) != len: quit 0
proc send(n: JsonNode) =
  stdout.write encodeMessage($n)
  stdout.flushFile
while true:
  let n = parseJson(readMsg())
  let meth = n{"method"}.getStr
  let id = n{"id"}
  case meth
  of "initialize":
    send %*{"jsonrpc": "2.0", "id": id, "result": {"capabilities": {"textDocumentSync": 1, "renameProvider": true}}}
  of "initialized":
    send %*{"jsonrpc": "2.0", "id": "cfg", "method": "workspace/configuration", "params": {"items": [{"section": "nim"}]}}
  of "textDocument/rename":
    let newName = n{"params", "newName"}.getStr
    if newName == "errCase":
      send %*{"jsonrpc": "2.0", "id": id, "error": {"code": -32803, "message": "cannot rename stdlib symbol"}}
    elif newName == "crashCase":
      quit 4
    # timeoutCase: never reply
  of "shutdown":
    send %*{"jsonrpc": "2.0", "id": id, "result": newJNull()}
  of "exit": quit 0
  else: discard
"""
  let mockSrcFile = root / "mockrename.nim"
  let mockExe = root / addFileExt("mockrename", ExeExt)
  writeFile(mockSrcFile, mockRenameSrc)
  let srcDir = currentSourcePath().parentDir.parentDir / "src"
  let (outp, code) = execCmdEx(quoteShellCommand([getCurrentCompilerExe(), "c",
    "--hints:off", "--warnings:off", "--path:" & srcDir, "--nimcache:" & root / "mockcache",
    "-o:" & mockExe, mockSrcFile]))
  doAssert code == 0, outp
  proc pump(cond: proc(): bool, secs = 5.0): bool =
    let t0 = epochTime()
    while not cond():
      if epochTime() - t0 > secs: return false
      Application.processMessages(15)
      lspTick()
    true
  # Use a safe routine-body local so any unintended fallthrough to fallback() would mutate the buffer!
  let safeLocal = "proc run() =\n  let token = 1\n  echo token\n"
  ed.code.text = safeLocal
  var reviewCalls = 0
  ide.reviewChanges = proc(review: ChangeReview): bool =
    inc reviewCalls
    true
  doAssert startLsp(LspConfig(exe: mockExe, args: @["--noop"], rootDir: dir,
                              mainFile: ide.project.mainPath, timeoutMs: 250))
  doAssert pump(proc(): bool = lspReady())

  # 1. Explicit server error -> status bar only, no review modal, no fallback mutation
  ide.askRename = proc(old: string, name: var string): bool =
    name = "errCase"
    true
  ed.code.caretPos = (1, 6)
  doAssert ide.renameSymbol()
  doAssert pump(proc(): bool = "cannot rename stdlib symbol" in ide.status.panels[ord spMessage].text)
  doAssert reviewCalls == 0 and ed.code.text == safeLocal

  # 2. Timeout -> status bar only, does NOT fall through to fallback()
  ide.askRename = proc(old: string, name: var string): bool =
    name = "timeoutCase"
    true
  ed.code.caretPos = (1, 6)
  doAssert ide.renameSymbol()
  doAssert pump(proc(): bool = "timed out" in ide.status.panels[ord spMessage].text)
  doAssert reviewCalls == 0 and ed.code.text == safeLocal

  # 3. Crash -> status bar only, does NOT fall through to fallback()
  ide.askRename = proc(old: string, name: var string): bool =
    name = "crashCase"
    true
  ed.code.caretPos = (1, 6)
  doAssert ide.renameSymbol()
  doAssert pump(proc(): bool = "stopped" in ide.status.panels[ord spMessage].text)
  doAssert reviewCalls == 0 and ed.code.text == safeLocal

  stopLsp()
  shutdownProctree()
  ed.code.text = src

shutdownGitDiff()
ide.close()
removeDir root
