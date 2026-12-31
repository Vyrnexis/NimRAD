## Project replacement from worker snapshot to modal review and shared history.
import std/[assertions, monotimes, os, sequtils, strutils, times]
when defined(windows): import std/winlean
import nimvcl
import nimvcl/dsl/props
import nimvcl/controls/inspector
import ide/[actions, changebatch, fileio, idedialogs, ideform, findcmds, findinfiles, findjob, mainform, messagespanel,
            project, replaceinfiles, session, uniteditor]

let root = canonicalPath(getTempDir()) / ("nimrad-replace-" & $getCurrentProcessId())
removeDir root
createDir root
let scratch = root / "sample.nim"
let sample = Project(name: "sample", filePath: root / "sample.nimproj", mainFile: "sample.nim")

proc tryCreateSymlink(src, dst: string): bool =
  when defined(windows):
    try:
      createSymlink(src, dst)
    except OSError as e:
      const errorPrivilegeNotHeld = OSErrorCode(1314)
      if OSErrorCode(e.errorCode) == errorPrivilegeNotHeld:
        return false
      raise
  else:
    createSymlink(src, dst)
  true

proc scan(text, pattern, replacement: string, regex = true): FindResult =
  writeFile(scratch, text)
  var input = searchInput(sample, FindOptions(text: pattern, regex: regex), keepMatches = true)
  input.replaceWith(replacement)
  searchProject(input)

proc plan(r: FindResult): ReplacementPlan =
  result = prepareReplacements(sample, r, ReplaceSnapshot(), fsUnits)
  for f in result.review.files: f.refresh()  # the review builds proposed text on demand

when not defined(nimradNoAi):
  block:
    var whole = plan(FindResult())
    whole.addWhole(scratch, "", "existing")
    whole.addWhole(root / "created.nim", "", "new", fresh = true)
    let batch = whole.selectedBatch()
    doAssert not batch.targets[0].fresh and batch.targets[1].fresh

proc expectPreview(view: DiffView, firstLine: string) =
  ## The debounce timer queues a UI event. A busy runner can deliver it late.
  let deadline = getMonoTime() + initDuration(seconds = 60)
  while getMonoTime() < deadline:
    let lines = view.comparison.right
    if lines.len > 0 and lines[0] == firstLine: return
    Application.processMessages(5)
  doAssert view.comparison.right.len > 0 and view.comparison.right[0] == firstLine,
    "Expected preview " & firstLine & ", got " & $view.comparison.right

block rawSpans:
  let raw = "\xEF\xBB\xBFé🐱éé\r\né\rtest\né"
  let r = scan(raw, "(é)", "[$1]")
  doAssert not r.incomplete and r.hits.len == 3 and r.sources.len == 1
  doAssert r.sources[0].spans.len == 5 and r.sources[0].spans[0].first == 3
  let p = plan(r)
  let f = p.review.files[0]
  doAssert f.changes == 5 and f.proposed == decodeFileText(raw.replace("é", "[é]"))
  f.setChecked(1, false)
  doAssert f.changes == 4 and f.proposed.startsWith("[é]🐱é[é]")
  let selected = p.selectedBatch()
  doAssert selected.count == 4
  doAssert selected.targets[0].after == "\xEF\xBB\xBF[é]🐱é[é]\r\n[é]\rtest\n[é]"
  f.setChecked(-1, false)
  doAssert not p.review.canApply and p.selectedBatch().targets.len == 0
  doAssert selected.targets[0].after != raw
  f.setChecked(-1, true)
  doAssert p.review.totalChanges == 5
  doAssert readFile(scratch) == raw

block nativeMatching:
  doAssert plan(scan("ababa", "aba", "$1", false)).review.files[0].proposed == "$1ba"
  doAssert plan(scan("abab", "(a)(b)", r"\2$1")).review.files[0].proposed == "baba"
  doAssert plan(scan("abab", "ab", "")).review.files[0].proposed == ""
  doAssert plan(scan("abab", "ab", "$&")).review.files.len == 0
  let zeros = plan(scan("é🐱", "x*", "+"))
  doAssert zeros.review.totalChanges == 3
  doAssert zeros.review.files[0].proposed == "+é+🐱+"
  # Each line keeps its own terminator. The unterminated last line uses the first.
  let mixed = plan(scan("aa\r\nb\r", "a|$", r"X\n"))
  doAssert mixed.selectedBatch().targets[0].after == "X\r\nX\r\nX\r\n\r\nbX\r\rX\r\n"
  let lf = plan(scan("a\nb\r\nc\rd", "[a-d]", r"\n"))
  doAssert lf.selectedBatch().targets[0].after == "\n\n\r\n\r\n\r\r\n"
  var conflict = scan("abab", "ab", "x")
  dec conflict.sources[0].spans[1].first
  doAssertRaises(ValueError): discard plan(conflict)

block lazyToggling:
  # Toggling must not rebuild the file each time: counts stay exact at once and
  # the text is built once, on demand.
  let n = 30_000
  let r = scan("ab ".repeat(n), "a", "x")
  let p = prepareReplacements(sample, r, ReplaceSnapshot(), fsUnits)
  let f = p.review.files[0]
  doAssert f.changes == n and f.dirty and f.proposed.len == 0
  let started = getMonoTime()
  for i in 0 ..< n:
    if i mod 3 != 0: f.setChecked(i, false, lazy = true)
  for i in countup(1, n - 1, 3): f.setChecked(i, true, lazy = true)  # back on
  f.setChecked(0, false, lazy = true)
  doAssert (getMonoTime() - started).inMilliseconds < 10_000     # quadratic: minutes
  doAssert f.changes == 2 * (n div 3) - 1
  doAssert f.dirty and f.proposed.len == 0 and p.review.canApply
  let batch = p.selectedBatch()  # refreshes before copying the payload
  doAssert not f.dirty and batch.count == f.changes
  var expect = ""
  var changed = 0
  for i in 0 ..< n:
    if f.matches[i].checked: (expect.add "xb "; inc changed)
    else: expect.add "ab "
  doAssert batch.targets[0].after == expect and changed == f.changes
  f.setChecked(-1, false, lazy = true)
  doAssert f.changes == 0 and not p.review.canApply and p.selectedBatch().targets.len == 0

block reviewKeyboardAndHeader:
  # Matches can be toggled from the keyboard, and only warnings are labelled so.
  let oldLoop = modalLoopProc
  defer: modalLoopProc = oldLoop
  var p = plan(scan("ab ab ab", "ab", "x"))
  p.review.notice = "Skipped 1 open designs."
  var captions: seq[string]
  var summary = ""
  modalLoopProc = proc(d: Form) =
    d.syncMetrics()
    discard d.paintIfDirty()
    var tree: TreeView
    var view: DiffView
    var apply: Button
    captions.setLen 0
    for c in d.children:
      if c of TreeView: tree = TreeView(c)
      if c of DiffView: view = DiffView(c)
      if c of Panel:
        for sub in Panel(c).children:
          if sub of Button and sub.caption.startsWith("Apply"): apply = Button(sub)
          if sub of Label: captions.add sub.caption
    proc press(key: Key, shift: ShiftState = {}) =
      var k = key
      tree.doKeyDown(k, shift)
    doAssert tree.selected == tree.items[0] and apply.caption == "Apply 3 Changes"
    press(keyDown)                      # first match
    press(keySpace)                     # uncheck it
    view.expectPreview("ab x x")
    doAssert apply.caption == "Apply 2 Changes" and tree.items[0].checked == cbGrayed
    press(keyDown)
    press(keyDown)                      # last match
    press(keySpace)
    view.expectPreview("ab x ab")
    doAssert apply.caption == "Apply 1 Change"
    press(keyUp)
    press(keyUp)
    press(keyUp)                        # back on the file
    press(keySpace)                     # all on again
    view.expectPreview("x x x")
    doAssert apply.caption == "Apply 3 Changes"
    press(keyDown)
    press(keySpace)
    press(keyDown)                      # same file: the rebuild stays deferred
    doAssert p.review.files[0].dirty and view.comparison.right[0] == "x x x"
    press(keySpace)
    view.expectPreview("ab ab x")
    doAssert apply.caption == "Apply 1 Change"
    d.modalResult = mrOk
  doAssert reviewChangesDefault(p.review)
  doAssert captions.anyIt(it == "Skipped 1 open designs.") and
           not captions.anyIt(it.startsWith("Warning:"))
  doAssert p.selectedBatch().targets[0].after == "ab ab x"
  p.review.warning = "Careful"
  modalLoopProc = proc(d: Form) =
    d.syncMetrics()
    captions.setLen 0
    for c in d.children:
      if c of Panel:
        for sub in Panel(c).children:
          if sub of Label: captions.add sub.caption
    d.modalResult = mrOk
  doAssert not reviewChangesDefault(p.review)  # a warning prevents Apply
  doAssert captions.anyIt(it == "Warning: Careful")

block limits:
  for r in [scan("x\n".repeat(MaxHits + 1), "x", "y"),
            scan("x".repeat(MaxSearchSpans + 1), "x", "y"),
            scan("\xffx", "x", "y"), scan("x".repeat(MaxFileSize + 1), "x", "y"),
            FindResult(walkLimit: true), FindResult(skippedDirs: 1), FindResult(fileLimit: true)]:
    doAssert r.incomplete and "Incomplete scan" in plan(r).review.notice
    doAssert r.sources.len == 0 and not plan(r).review.canApply
  # nimvcl's matcher gives up on a line it cannot search to the end and says so
  # (`Searcher.aborted`): such a file is named with the line, and never replaced in part.
  let long = scan("aaa\n" & "a".repeat(700_000) & "\naaa\n", "^(a)+$", "x")
  doAssert long.gaveUp.len == 1 and long.gaveUp[0].lines == @[2], $long.gaveUp
  doAssert long.incomplete and long.sources.len == 0
  doAssert "gave up on 1 file" in plan(long).review.notice and "line 2" in plan(long).review.notice
  doAssert not plan(long).review.canApply
  # every line it gave up on is named
  let many = scan("aaa\n" & ("a".repeat(700_000) & "\n").repeat(2) & "aaa\n", "^(a)+$", "x")
  doAssert many.gaveUp.len == 1 and many.gaveUp[0].lines == @[2, 3], $many.gaveUp
  doAssert scan("aaa\n" & "b".repeat(700_000) & "\naaa\n", "aaa", "x", regex = false).sources.len == 1
  doAssert not scan("aaa\n" & "b".repeat(700_000) & "\naaa\n", "^(a)+$", "x").incomplete  # a long line is no reason by itself
  when defined(posix):
    # A file with several names would lose the others on an atomic replace.
    createHardlink(scratch, root / "twin.nim")
    let linked = plan(scan("token\n", "token", "x", regex = false))
    removeFile(root / "twin.nim")
    doAssert linked.review.files.len == 0 and "several hard links" in linked.review.notice
    doAssert plan(scan("token\n", "token", "x", regex = false)).review.files.len == 1
  let short = scan("aaa\nb\naaa\n", "^(a)+$", "x")
  doAssert short.sources.len == 1 and short.sources[0].spans.len == 2 and not short.incomplete
  # one file the expression gave up on stops the whole replacement, not just that file
  sample.units.add ProjectUnit(name: "other", nimPath: "other.nim")
  writeFile(root / "other.nim", "aaa\n" & "a".repeat(700_000) & "\naaa\n")
  let mixed = scan("aaa\nb\naaa\n", "^(a)+$", "x")
  sample.units.setLen 0
  removeFile(root / "other.nim")
  doAssert mixed.gaveUp.len == 1 and mixed.sources.len == 1       # one scanned fully, one aborted
  let refused = plan(mixed)
  doAssert refused.review.files.len == 0 and not refused.review.canApply
  doAssert "gave up on 1 file" in refused.review.notice

Application.init()
Application.reraiseErrors = true  # an assertion in a callback must fail the test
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
  raw = "\xEF\xBB\xBFtoken token\r\necho token\r\n"
  other = "é🐱token\rtoken"
  src = "echo token token\n"
  query = FindOptions(text: "token", caseSensitive: true)
for (path, content) in [(first, raw), (second, other)]:
  writeFile(path, content)
  doAssert ide.addToProject(path)
  let tab = ide.editorOf(path.splitFile.name)
  if tab != nil: doAssert ide.closeEditor(tab, promptSave = false)
let ed = ide.openUnit("unit1")
ed.showCode()
ed.code.text = src
ed.code.modified = true
let saved = readFile(active)

proc waitForSearch() =
  let deadline = getMonoTime() + initDuration(seconds = 60)
  while findJobRunning() and getMonoTime() < deadline:
    Application.processMessages(5)
  doAssert not findJobRunning() and not ide.messages.cancelSearchButton.visible

proc run(o = query, replacement = "item") =
  ide.startReplaceInFiles(o, replacement)
  doAssert findJobRunning()
  waitForSearch()

proc unchanged() =
  doAssert readFile(first) == raw and readFile(second) == other
  doAssert ed.code.text == src and readFile(active) == saved

block menuAndReview:
  ide.refreshActions()
  doAssert ide.acts[aReplaceInFiles].enabled
  ide.askQuickOpen = proc(initial: string, search: proc(q: string): seq[QuickOpenItem]):
      tuple[ok: bool, item: QuickOpenItem] =
    doAssert search(">Replace in Files").anyIt(it.kind == qkAction and it.actId == ord(aReplaceInFiles))
    (false, QuickOpenItem())
  discard ide.openQuickOpen(">")
  let oldLoop = modalLoopProc
  defer: modalLoopProc = oldLoop
  var prompts, reviews = 0
  let version = ed.code.model.version
  let step = ed.code.model.undoTopId
  modalLoopProc = proc(d: Form) =
    d.syncMetrics()
    discard d.paintIfDirty()
    if d.caption == "Replace in Files":
      inc prompts
      var fields: seq[Edit]
      for c in d.children:
        if c of Edit: fields.add Edit(c)
      doAssert fields.len == 2
      fields[0].text = "token"
      fields[1].text = "item"
      d.modalResult = mrOk
      return
    inc reviews
    doAssert d.caption == "Review Changes - Replace in Files"
    var tree: TreeView
    var view: DiffView
    var apply: Button
    var summary: Label
    for c in d.children:
      if c of TreeView: tree = TreeView(c)
      if c of DiffView: view = DiffView(c)
      if c of Panel:
        for sub in Panel(c).children:
          if sub of Button and sub.caption.startsWith("Apply"): apply = Button(sub)
          if sub of Label and sub.caption.startsWith("7 changes"): summary = Label(sub)
    doAssert tree != nil and tree.checkboxes and tree.items.topCount == 3
    doAssert apply.enabled and apply.caption == "Apply 7 Changes"
    doAssert "saves 2 closed files to disk" in summary.caption
    let unit = tree.items[0]
    let disk = tree.items[1]
    doAssert unit.childCount == 2 and "unit1.nim" in unit.text
    doAssert "first.nim" in disk.text and disk.childCount == 3
    tree.toggleCheck(unit.child(0))
    view.expectPreview("echo token item")
    doAssert unit.checked == cbGrayed
    doAssert apply.caption == "Apply 6 Changes"
    tree.toggleCheck(disk)
    doAssert disk.child(1).checked == cbUnchecked and view.changeCount == 0
    doAssert "saves 1 closed file to disk" in summary.caption
    tree.toggleCheck(tree.items[2])
    doAssert apply.caption == "Apply 1 Change" and "saves 0 closed files" in summary.caption
    tree.toggleCheck(unit.child(1))
    doAssert not apply.enabled and apply.caption == "Apply 0 Changes"
    tree.toggleCheck(unit)
    tree.toggleCheck(disk.child(1))
    view.expectPreview("token item")
    doAssert apply.enabled and apply.caption == "Apply 3 Changes"
    unchanged()
    if reviews == 1:
      var key = keyEscape
      d.onKeyDown(d, key, {})
      doAssert d.modalResult == mrCancel
    else:
      d.modalResult = mrOk
  ide.activeControl = ed.code
  ide.pressKey('h'.key, {ssCtrl, ssShift})
  doAssert prompts == 1 and not ed.code.findBarVisible
  waitForSearch()
  doAssert reviews == 1 and ed.code.model.version == version
  doAssert ed.code.modified and ed.code.model.undoTopId == step
  unchanged()
  doAssert ide.replaceInFilesCommand()
  waitForSearch()
  doAssert reviews == 2 and ed.code.modified
  doAssert ed.code.text == "echo item item\n" and readFile(active) == saved
  doAssert readFile(first) == "\xEF\xBB\xBFtoken item\r\necho token\r\n" and readFile(second) == other
  ide.editUndo()
  unchanged()
  ide.editRedo()
  doAssert ed.code.text == "echo item item\n" and "token item" in readFile(first)
  ide.editUndo()
  unchanged()

block cancelAndSupersede:
  var seen = 0
  ide.reviewChanges = proc(review: ChangeReview): bool =
    inc seen
    false
  ide.startReplaceInFiles(query, "item")
  ide.messages.cancelSearch()
  waitForSearch()
  ide.startReplaceInFiles(query, "item")
  ide.startFindInFiles(query)
  waitForSearch()
  doAssert seen == 0
  unchanged()

block staleReview:
  ide.reviewChanges = proc(review: ChangeReview): bool =
    writeFile(second, "someone else")
    true
  run()
  doAssert readFile(first) == raw and readFile(second) == "someone else" and ed.code.text == src
  doAssert "file changed on disk" in errors[^1]
  writeFile(second, other)
  errors.setLen 0
  ide.reviewChanges = proc(review: ChangeReview): bool =
    ed.code.insertAt((0, 0), "#")
    ed.code.undo()  # same text but the request-time version is stale
    true
  run()
  doAssert "editor changed" in errors[^1]
  unchanged()
  errors.setLen 0
  ide.reviewChanges = proc(review: ChangeReview): bool = true
  ide.startReplaceInFiles(query, "item")
  ed.code.insertAt((0, 0), "#")
  ed.code.undo()
  waitForSearch()
  doAssert "editor changed" in errors[^1]
  unchanged()
  errors.setLen 0

block rollback:
  let step = ed.code.model.undoTopId
  var writes: seq[string]
  atomicWriteHook = proc(path: string) =
    writes.add path
    if path == second: raise newException(IOError, "disk full")
  run()
  atomicWriteHook = nil
  doAssert writes == @[first, second, first]
  doAssert "restored" in errors[^1] and "Replace in Files" in errors[^1]
  doAssert ed.code.model.undoTopId == step
  unchanged()
  errors.setLen 0

block coordinatedSteps:
  let peer = ide.openUnit("second")
  peer.showCode()
  let original = peer.code.text
  doAssert not peer.code.modified
  run(FindOptions(text: "(tok)(en)", regex: true), "$2$1")
  doAssert peer.code.text == original.replace("token", "entok") and peer.code.modified
  doAssert ed.code.text == src.replace("token", "entok") and readFile(active) == saved
  doAssert readFile(first) == raw.replace("token", "entok") and readFile(second) == other
  ed.code.insertAt((0, 0), "#")
  ide.editUndo()
  doAssert "history changed" in errors[^1] or "editor changed" in errors[^1]
  doAssert peer.code.text == original.replace("token", "entok")
  errors.setLen 0
  ed.code.undo()
  ide.activeControl = peer.code
  ide.pressKey('z'.key, {ssCtrl})
  unchanged()
  doAssert peer.code.text == original and not peer.code.modified
  ide.pressKey('y'.key, {ssCtrl})
  doAssert peer.code.modified and ed.code.text == src.replace("token", "entok")
  ide.editUndo()
  unchanged()
  doAssert ide.closeEditor(peer, promptSave = false)
  ide.openUnit("unit1").showCode()

block diskOnly:
  ide.reviewChanges = proc(review: ChangeReview): bool =
    review.files[0].setChecked(-1, false)
    true
  let step = ed.code.model.undoTopId
  run()
  doAssert ed.code.model.undoTopId == step and ed.code.text == src
  doAssert readFile(first) == raw.replace("token", "item")
  doAssert readFile(second) == other.replace("token", "item")
  ed.code.insertAt((0, 0), "#")
  ide.editUndo()
  doAssert ed.code.text == src and readFile(first) != raw
  ide.editUndo()
  unchanged()
  ide.editRedo()
  doAssert readFile(first) != raw and readFile(second) != other
  ide.editUndo()
  unchanged()

block incompleteReview:
  let invalid = dir / "broken.nim"
  writeFile(invalid, "\xfftoken")
  var seen = false
  ide.reviewChanges = proc(review: ChangeReview): bool =
    seen = true
    doAssert "Incomplete scan" in review.notice and "invalid UTF-8" in review.notice
    doAssert review.totalChanges == 7
    false
  run(FindOptions(text: "token", scope: fsFolder))
  doAssert seen and "Incomplete scan" in ide.messages.searchList.items[0].caption
  doAssert readFile(invalid) == "\xfftoken"
  removeFile(invalid)
  unchanged()

block folderAndFormText:
  let extra = dir / "extra.nim"
  let form = dir / "unit1.nif"
  let disk = readFile(form)
  writeFile(extra, "TestMarker\r\n")
  doAssert ed.viewFormAsText()
  ed.formText.text = ed.formText.text.replace("Form1", "TestMarker")
  ed.formText.modified = true
  let original = ed.formText.text
  ide.reviewChanges = proc(review: ChangeReview): bool =
    doAssert review.files.len == 2 and review.files.anyIt(not it.onDisk)
    true
  run(FindOptions(text: "TestMarker", scope: fsFolder), "NewMarker")
  doAssert readFile(extra) == "NewMarker\r\n" and readFile(form) == disk
  doAssert ed.formText.text == original.replace("TestMarker", "NewMarker") and ed.textPending
  ide.activeControl = ed.formText
  ide.pressKey('z'.key, {ssCtrl})
  doAssert ed.formText.text == original and readFile(extra) == "TestMarker\r\n"
  ide.editRedo()
  doAssert readFile(extra) == "NewMarker\r\n"
  ide.editUndo()
  unchanged()

block closedFilesOnlyFromFormText:
  # The step is recorded in the form text's history, but changes only files on disk.
  ide.changeHistory.setLen 0
  let extra = dir / "extra.nim"
  writeFile(extra, "OnlyHere\n")
  doAssert ed.viewFormAsText()
  ide.activeControl = ed.formText
  ide.reviewChanges = proc(review: ChangeReview): bool = true
  run(FindOptions(text: "OnlyHere", scope: fsFolder), "Elsewhere")
  doAssert readFile(extra) == "Elsewhere\n" and ide.changeHistory[0].diskOnly
  doAssert ed.viewFormAsForm() and ed.designerVisible() and not ed.designer.canUndo
  ide.refreshActions()
  discard ide.diskStepReady(false)
  ide.editUndo()
  doAssert ed.viewFormAsText()
  ide.activeControl = ed.formText
  ide.refreshActions()
  ide.editUndo()
  doAssert readFile(extra) == "OnlyHere\n"
  doAssert ed.viewFormAsForm()
  ide.refreshActions()
  writeFile(extra, "TestMarker\r\n")
  ide.changeHistory.setLen 0
  ed.showCode()

block severalMatchesOnOneLine:
  # Checked and unchecked matches interleave on a single line of an editor.
  let line = "echo token token token\n"
  ide.changeHistory.setLen 0
  discard ide.openUnit("unit1")
  ed.showCode()
  ide.activeControl = ed.code
  ed.code.text = line
  ed.code.modified = true
  ide.reviewChanges = proc(review: ChangeReview): bool =
    let f = review.files.filterIt(not it.onDisk)[0]
    doAssert f.matches.len == 3
    f.setChecked(1, false)
    doAssert f.changes == 2 and f.proposed == "echo item token item\n"
    true
  run()
  doAssert ed.code.text == "echo item token item\n" and readFile(active) == saved
  ide.editUndo()
  doAssert ed.code.text == line
  ide.editRedo()
  doAssert ed.code.text == "echo item token item\n"
  ide.editUndo()
  doAssert ed.code.text == line and readFile(first) == raw and readFile(second) == other
  ed.code.text = src

block codeAndFormTextTogether:
  # One editor takes part with its code and its form text in a single batch.
  ide.changeHistory.setLen 0
  discard ide.openUnit("unit1")
  if not ed.textViewVisible: doAssert ed.viewFormAsText()
  let origText = ed.formText.text
  let formBefore = origText & "\nZMark"
  ed.formText.text = formBefore
  ed.formText.modified = true
  ed.code.text = "echo ZMark\n"
  ed.code.modified = true
  var kinds: seq[bool]
  ide.reviewChanges = proc(review: ChangeReview): bool =
    kinds = review.files.mapIt(it.onDisk)
    true
  run(FindOptions(text: "ZMark", scope: fsFolder), "YMark")
  doAssert kinds.len == 2 and kinds == @[false, false], $kinds
  doAssert ed.code.text == "echo YMark\n" and ed.formText.text == formBefore.replace("ZMark", "YMark")
  ed.showCode()
  ide.activeControl = ed.code
  ide.pressKey('z'.key, {ssCtrl})
  doAssert ed.code.text == "echo ZMark\n" and ed.formText.text == formBefore
  ide.pressKey('y'.key, {ssCtrl})
  doAssert ed.code.text == "echo YMark\n" and ed.formText.text == formBefore.replace("ZMark", "YMark")
  ide.editUndo()
  doAssert ed.formText.text == formBefore
  ed.formText.text = origText
  ed.code.text = src
  ide.changeHistory.setLen 0

block readOnlyFilesAreSkipped:
  # A file in an external or read-only editor is reported and left out instead
  # of aborting the whole replace.
  let ro = dir / "readonly.nim"
  writeFile(ro, "token\n")
  let external = ide.openExternalFile(ro)
  doAssert external != nil and external.isExternal
  var notice = ""
  var paths: seq[string]
  ide.reviewChanges = proc(review: ChangeReview): bool =
    notice = review.notice
    paths = review.files.mapIt(it.path)
    true
  run(FindOptions(text: "token", scope: fsFolder))
  doAssert errors.len == 0, $errors
  doAssert "readonly.nim" notin paths and "read-only" in notice
  doAssert readFile(ro) == "token\n" and readFile(first) == raw.replace("token", "item")
  ide.editUndo()
  doAssert ide.closeEditor(external, promptSave = false)
  removeFile(ro)
  ide.changeHistory.setLen 0
  writeFile(first, raw)
  writeFile(second, other)
  ed.code.text = src

block designViewWithoutTextIsSkipped:
  # A form open only in the designer is reported and left out. The project may
  # spell the form's path differently from the folder walk (here via a link).
  doAssert ide.closeEditor(ed, promptSave = false)
  let alias = root / "alias"
  if not tryCreateSymlink(dir, alias):
    echo "[SKIPPED] designViewWithoutTextIsSkipped (symlink privilege unavailable)"
    break designViewWithoutTextIsSkipped
  let fed = ide.openUnit("unit1")
  fed.showDesigner()
  doAssert fed.designerVisible and not fed.textViewVisible and not fed.textPending
  let form = dir / "unit1.nif"
  let diskForm = readFile(form)
  writeFile(form, diskForm & "\nMarkerX\n")
  let idx = ide.project.findUnit("unit1")
  let oldNfm = ide.project.units[idx].nfmPath
  ide.project.units[idx].nfmPath = alias / "unit1.nif"
  ide.reviewChanges = proc(review: ChangeReview): bool =
    doAssert false, "nothing is left to review"
  run(FindOptions(text: "MarkerX", scope: fsFolder), "Renamed")
  var reported: seq[string]
  for i in 0 ..< ide.messages.searchList.items.len:
    reported.add ide.messages.searchList.items[i].caption
  doAssert reported.anyIt("open designs" in it), $reported
  doAssert readFile(form) == diskForm & "\nMarkerX\n" and errors.len == 0
  writeFile(form, diskForm)
  ide.project.units[idx].nfmPath = oldNfm
  when defined(windows):                      # a folder link is a directory there
    doAssert removeDirectoryW(newWideCString(alias)) != 0
  else:
    removeFile(alias)
  doAssert ide.closeEditor(fed, promptSave = false)

block unmodifiedEditorsAreNotCopied:
  # Only unsaved text counts against the snapshot budget: 18 open 1.9 MB units
  # would exceed it, yet none has a change to protect.
  var opened: seq[UnitEditor]
  let filler = ("x".repeat(78) & "\r\n").repeat(24_000)  # 1.92 MB, CRLF, no match
  for i in 1 .. 18:
    let path = dir / ("big" & $i & ".nim")
    writeFile(path, filler & (if i == 18: "token\r\n" else: ""))
    doAssert ide.addToProject(path)
    let e = ide.editorOf("big" & $i)
    opened.add(if e != nil: e else: ide.openUnit("big" & $i))
  var input: SearchInput
  try:
    input = ide.searchInput(FindOptions(text: "token", scope: fsFolder), snapshot = ReplaceSnapshot())
  except ValueError as e:
    doAssert false, e.msg
  var reviewed = 0
  ide.reviewChanges = proc(review: ChangeReview): bool =
    reviewed = review.files.len
    doAssert review.files.anyIt("big18.nim" in it.path and it.changes == 1)
    true
  run(FindOptions(text: "token", scope: fsFolder), "item")
  doAssert reviewed >= 1 and "item" in opened[17].code.text
  doAssert readFile(dir / "big18.nim").endsWith("token\r\n")  # saved only on request
  for e in opened: doAssert ide.closeEditor(e, promptSave = false)
  for i in 1 .. 18: removeFile(dir / ("big" & $i & ".nim"))
  writeFile(first, raw)
  writeFile(second, other)
  ide.changeHistory.setLen 0

block editorlessAnchorOnlyReachableWithoutEditor:
  # No editor was active when the batch was applied: it stays reachable from an
  # editor-less undo, never from an unrelated editor's history.
  let batch = ChangeBatch(project: ide.project, replacement: true, diskOnly: true)
  ide.changeHistory.add batch
  let other = ide.openUnit("first")
  doAssert not ide.diskStepReady(false) and not ide.diskStepReady(true)
  doAssert ide.closeEditor(other, promptSave = false)
  ide.changeHistory.setLen 0

block closedAnchorDoesNotBlockUndo:
  # A selection with no open editor is anchored to the active tab. Closing that
  # tab must not leave a step that every other editor's Ctrl+Z trips over.
  ide.reviewChanges = proc(review: ChangeReview): bool =
    for f in review.files:
      if not f.onDisk: f.setChecked(-1, false)
    true
  ide.changeHistory.setLen 0
  let anchor = ide.openUnit("unit1")
  anchor.showCode()
  anchor.code.text = src
  anchor.code.modified = true
  run()
  doAssert readFile(first) == raw.replace("token", "item") and ide.changeHistory.len == 1
  doAssert ide.closeEditor(anchor, promptSave = false)
  doAssert ide.changeHistory.len == 0
  let opened = ide.openUnit("first")
  opened.showCode()
  let replaced = opened.code.text
  opened.code.insertAt((0, 0), "#")
  ide.activeControl = opened.code
  ide.pressKey('z'.key, {ssCtrl})
  doAssert opened.code.text == replaced and errors.len == 0
  doAssert readFile(first) == raw.replace("token", "item")
  ide.pressKey('y'.key, {ssCtrl})
  doAssert opened.code.text == "#" & replaced
  doAssert ide.closeEditor(opened, promptSave = false)
  writeFile(first, raw)
  writeFile(second, other)

block cleanFormTextRedo:
  # A clean form text view takes part. Undo makes it clean again (nothing is
  # pending for the form), yet Redo must restore the change while it is hidden.
  ide.changeHistory.setLen 0
  let fe = ide.openUnit("unit1")
  doAssert fe.viewFormAsText() and not fe.textPending
  let clean = fe.formText.text
  doAssert "Form1" in clean
  fe.code.text = "echo Form1\n"
  fe.code.modified = true
  ide.reviewChanges = proc(review: ChangeReview): bool =
    for f in review.files:
      if f.onDisk: f.setChecked(-1, false)
    true
  run(FindOptions(text: "Form1", caseSensitive: true, scope: fsFolder), "FormZ")
  doAssert fe.code.text == "echo FormZ\n" and fe.formText.text == clean.replace("Form1", "FormZ")
  fe.showCode()
  ide.activeControl = fe.code
  ide.editUndo()
  doAssert fe.code.text == "echo Form1\n" and fe.formText.text == clean and not fe.textPending
  ide.editRedo()
  doAssert errors.len == 0, $errors
  doAssert fe.code.text == "echo FormZ\n" and fe.formText.text == clean.replace("Form1", "FormZ")
  doAssert fe.textPending
  ide.editUndo()
  doAssert fe.code.text == "echo Form1\n" and fe.formText.text == clean
  doAssert ide.closeEditor(fe, promptSave = false)
  ide.changeHistory.setLen 0

block staleDiskStepKeepsEarlierBatch:
  # A disk-only step sits right after a shared step in the active editor. When
  # it fails, it stays; forgetting it must not undo that editor's part of the
  # shared step natively.
  ide.changeHistory.setLen 0
  let ue = ide.openUnit("unit1")
  ue.showCode()
  ue.code.text = src
  ue.code.modified = true
  ide.activeControl = ue.code
  ide.reviewChanges = proc(review: ChangeReview): bool = true
  run()
  doAssert ue.code.text == "echo item item\n" and readFile(first) == raw.replace("token", "item")
  ide.reviewChanges = proc(review: ChangeReview): bool =
    for f in review.files:
      if not f.path.endsWith("first.nim"): f.setChecked(-1, false)
    true
  run(FindOptions(text: "echo", caseSensitive: true), "print")
  let disk = raw.replace("token", "item").replace("echo", "print")
  doAssert readFile(first) == disk and ide.changeHistory.len == 2 and ide.changeHistory[1].diskOnly
  writeFile(first, "external")
  ide.editUndo()
  doAssert "file changed on disk" in errors[^1] and ide.changeHistory.len == 2
  doAssert ue.code.text == "echo item item\n" and readFile(first) == "external"
  forget = true
  ide.editUndo()
  forget = false
  doAssert ide.changeHistory.len == 1 and not ide.changeHistory[0].undone
  doAssert ue.code.text == "echo item item\n" and readFile(first) == "external"
  writeFile(first, raw.replace("token", "item"))
  ide.editUndo()
  doAssert ue.code.text == src and readFile(first) == raw and readFile(second) == other
  doAssert ide.closeEditor(ue, promptSave = false)
  ide.changeHistory.setLen 0
  errors.setLen 0

block reviewDeferredWhileHistoryDialogOpen:
  # A search that finishes while the "forget step" dialog is open must not show
  # (and apply) its review inside it: that would change the step in question.
  ide.changeHistory.setLen 0
  let ue = ide.openUnit("unit1")
  ue.showCode()
  ue.code.text = src
  ue.code.modified = true
  ide.activeControl = ue.code
  proc onlyFirst(name: string): proc(review: ChangeReview): bool =
    result = proc(review: ChangeReview): bool =
      for f in review.files:
        if not f.path.endsWith(name): f.setChecked(-1, false)
      true
  ide.reviewChanges = onlyFirst("first.nim")
  run()
  doAssert readFile(first) == raw.replace("token", "item") and ide.changeHistory.len == 1
  ide.editUndo()
  doAssert readFile(first) == raw and ide.changeHistory[0].undone
  writeFile(first, "external")
  var inDialog = false
  var reviewedInDialog = false
  var reviewed = false
  ide.reviewChanges = proc(review: ChangeReview): bool =
    reviewed = true
    reviewedInDialog = inDialog
    for f in review.files:
      if not f.path.endsWith("second.nim"): f.setChecked(-1, false)
    true
  ide.askForgetStep = proc(text, choice: string): bool =
    inDialog = true
    defer: inDialog = false
    errors.add text
    ide.startReplaceInFiles(query, "item")
    let deadline = getMonoTime() + initDuration(seconds = 60)
    while findJobRunning() and getMonoTime() < deadline:
      Application.processMessages(5)
    doAssert not findJobRunning()
    true
  ide.editRedo()   # conflicts: first.nim changed on disk
  doAssert "file changed on disk" in errors[^1]
  doAssert reviewed and not reviewedInDialog
  doAssert readFile(first) == "external" and readFile(second) == other.replace("token", "item")
  doAssert ide.changeHistory.len == 1 and ide.changeHistory[0].diskOnly and
    not ide.changeHistory[0].undone
  ide.editUndo()
  doAssert readFile(second) == other and ide.changeHistory.len == 1
  # Whatever changes the history during the dialog, the answer applies only to
  # the step it was asked about.
  writeFile(first, raw)
  ide.reviewChanges = onlyFirst("first.nim")
  run()
  ide.editUndo()
  writeFile(first, "external")
  let before = ide.changeHistory.len
  ide.askForgetStep = proc(text, choice: string): bool =
    errors.add text
    ide.changeHistory.setLen 0
    true
  ide.editRedo()
  doAssert ide.changeHistory.len == 0 and before == 1
  doAssert "Nothing was forgotten" in ide.status.panels[ord spMessage].text
  ide.askForgetStep = proc(text, choice: string): bool =
    errors.add text
    forget
  writeFile(first, raw)
  writeFile(second, other)
  ue.code.text = src
  doAssert ide.closeEditor(ue, promptSave = false)
  ide.changeHistory.setLen 0
  errors.setLen 0

block sharedStepWaitsForPeerBoundary:
  # A shared step undone (redone) from one participant must not cross a
  # disk-only step anchored in another participant.
  ide.changeHistory.setLen 0
  let a = ide.openUnit("unit1")
  a.showCode()
  a.code.text = src
  a.code.modified = true
  let b = ide.openUnit("second")
  b.showCode()
  let bText = b.code.text
  proc focus(e: UnitEditor) =
    discard ide.openUnit(e.unitName)
    e.showCode()
    ide.activeControl = e.code
  let shared = proc(review: ChangeReview): bool =
    for f in review.files:     # editors only, like a rename of open units
      if f.onDisk: f.setChecked(-1, false)
    true
  let diskOnlyFirst = proc(review: ChangeReview): bool =
    for f in review.files:
      if not f.path.endsWith("first.nim"): f.setChecked(-1, false)
    true
  let echoQuery = FindOptions(text: "echo", caseSensitive: true)
  # Shared step, then a disk-only step anchored in A: Undo from B is blocked.
  focus(a)
  ide.reviewChanges = shared
  run()
  doAssert b.code.text == bText.replace("token", "item") and a.code.text == "echo item item\n"
  ide.reviewChanges = diskOnlyFirst
  run(echoQuery, "print")
  doAssert ide.changeHistory.len == 2 and ide.changeHistory[1].diskOnly
  let replaced = raw
  doAssert readFile(first) == replaced.replace("echo", "print")
  focus(b)
  ide.editUndo()
  doAssert "undo the later change to 1 file" in errors[^1], $errors
  doAssert b.code.text == bText.replace("token", "item") and a.code.text == "echo item item\n"
  doAssert readFile(first) == replaced.replace("echo", "print")
  focus(a)
  ide.editUndo()
  doAssert readFile(first) == replaced
  focus(b)
  ide.editUndo()
  doAssert b.code.text == bText and a.code.text == src and readFile(first) == raw
  ide.changeHistory.setLen 0
  # Disk-only step anchored in A, then a shared step: Redo from B is blocked.
  focus(a)
  ide.reviewChanges = diskOnlyFirst
  run(echoQuery, "print")
  ide.reviewChanges = shared
  run()
  doAssert ide.changeHistory.len == 2 and ide.changeHistory[0].diskOnly
  focus(b)
  ide.editUndo()
  focus(a)
  ide.editUndo()
  doAssert readFile(first) == raw and a.code.text == src and b.code.text == bText
  errors.setLen 0
  focus(b)
  ide.editRedo()
  doAssert "redo the earlier change to 1 file" in errors[^1], $errors
  doAssert readFile(first) == raw and a.code.text == src and b.code.text == bText
  focus(a)
  ide.editRedo()
  doAssert readFile(first) == raw.replace("echo", "print")
  focus(b)
  ide.editRedo()
  doAssert readFile(first) == replaced.replace("echo", "print") and b.code.text != bText
  focus(a)
  ide.editUndo()
  ide.editUndo()
  doAssert readFile(first) == raw and a.code.text == src and b.code.text == bText
  doAssert ide.closeEditor(b, promptSave = false)
  doAssert ide.closeEditor(a, promptSave = false)
  ide.changeHistory.setLen 0
  errors.setLen 0

block diskOnlyRedoKeptForOtherAnchor:
  # A disk-only step anchored in B leaves the redo of one anchored in A alone.
  ide.changeHistory.setLen 0
  let a = ide.openUnit("unit1")
  a.showCode()
  a.code.text = src
  a.code.modified = true
  ide.activeControl = a.code
  proc only(name: string): proc(review: ChangeReview): bool =
    result = proc(review: ChangeReview): bool =
      for f in review.files:
        if not f.path.endsWith(name): f.setChecked(-1, false)
      true
  ide.reviewChanges = only("first.nim")
  run()
  doAssert readFile(first) == raw.replace("token", "item")
  ide.editUndo()
  doAssert readFile(first) == raw and ide.changeHistory[0].undone
  let b = ide.openUnit("first")
  b.showCode()
  ide.activeControl = b.code
  ide.reviewChanges = only("second.nim")
  run()
  doAssert readFile(second) == other.replace("token", "item") and ide.changeHistory.len == 2
  doAssert ide.closeEditor(b, promptSave = false)
  discard ide.openUnit("unit1")
  a.showCode()
  ide.activeControl = a.code
  ide.editRedo()
  doAssert errors.len == 0, $errors
  doAssert readFile(first) == raw.replace("token", "item")
  ide.editUndo()
  doAssert readFile(first) == raw
  writeFile(second, other)
  doAssert ide.closeEditor(a, promptSave = false)
  ide.changeHistory.setLen 0

block diskOnlyRedoBeforeUndoneSharedStep:
  # A disk-only step applied after undoing a shared step sits before it: Redo
  # takes it first, then the shared one.
  ide.changeHistory.setLen 0
  let oe = ide.openUnit("unit1")
  oe.showCode()
  oe.code.text = src
  oe.code.modified = true
  ide.activeControl = oe.code
  proc skip(name: string, keep: bool): proc(review: ChangeReview): bool =
    result = proc(review: ChangeReview): bool =
      for f in review.files:
        if f.path.endsWith(name) != keep: f.setChecked(-1, false)
      true
  ide.reviewChanges = skip("second.nim", false)
  run()
  ide.editUndo()
  doAssert readFile(first) == raw and oe.code.text == src
  ide.reviewChanges = skip("second.nim", true)
  run()
  doAssert readFile(second) != other and ide.changeHistory.len == 2
  ide.editRedo()
  ide.editUndo()
  ide.editUndo()
  doAssert readFile(first) == raw and readFile(second) == other and oe.code.text == src
  ide.editRedo()
  doAssert readFile(second) != other and readFile(first) == raw
  ide.editRedo()
  doAssert errors.len == 0, $errors
  doAssert readFile(first) != raw and readFile(second) != other and oe.code.text != src
  ide.editUndo()
  ide.editUndo()
  doAssert readFile(first) == raw and readFile(second) == other
  ide.changeHistory.setLen 0

block chordDoesNotBypassSharedUndo:
  # Ctrl+K, Ctrl+Z is no chord: it undoes the shared step, not only this buffer.
  ide.changeHistory.setLen 0
  let ce = ide.openUnit("unit1")
  ce.showCode()
  ce.code.text = src
  ce.code.modified = true
  ide.activeControl = ce.code
  ide.reviewChanges = proc(review: ChangeReview): bool = true
  run()
  doAssert ce.code.text == src.replace("token", "item") and readFile(first) != raw
  ide.pressKey('k'.key, {ssCtrl})
  doAssert ce.code.inChord
  ide.pressKey('z'.key, {ssCtrl})
  doAssert errors.len == 0, $errors
  doAssert not ce.code.inChord and ide.changeHistory[0].undone
  doAssert ce.code.text == src and readFile(first) == raw and readFile(second) == other
  ide.changeHistory.setLen 0

block designerEditsBlockFormTextStep:
  # A caption changed in the designer after Undo is newer than the form text
  # step: Redo must not bring back the old text and lose it on save.
  ide.changeHistory.setLen 0
  let fe = ide.openUnit("unit1")
  doAssert fe.viewFormAsText()
  let form = dir / "unit1.nif"
  fe.code.text = "echo Form1\n"
  fe.code.modified = true
  ide.reviewChanges = proc(review: ChangeReview): bool = true
  run(FindOptions(text: "Form1", caseSensitive: true, scope: fsFolder), "FormZ")
  doAssert fe.textPending
  ide.activeControl = fe.formText
  ide.editUndo()
  doAssert not fe.textPending and fe.code.text == "echo Form1\n"
  doAssert fe.viewFormAsForm()
  fe.designer.select(Control(fe.designedForm))
  doAssert ide.inspector.setValue("caption", pvString("NewDesign"))
  fe.showCode()
  ide.activeControl = fe.code
  ide.editRedo()
  doAssert errors.len == 1 and "form changed in the designer" in errors[0], $errors
  errors.setLen 0
  doAssert fe.code.text == "echo Form1\n" and not fe.textPending
  doAssert ide.changeHistory.len == 1 and ide.changeHistory[0].undone
  fe.save()
  doAssert "NewDesign" in readFile(form)
  doAssert ide.closeEditor(fe, promptSave = false)
  ide.changeHistory.setLen 0

doAssert errors.len == 0
ide.startReplaceInFiles(query, "item")
doAssert ide.closeProject()
waitForSearch()
shutdownFindJob()
removeDir root
