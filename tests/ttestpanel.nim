## The Tests panel: compact details collapsing, resize clamping with manual
## height preservation, accessible wrapping toolbar, empty-state prompt and
## discovery status overrides.
import std/[os, strutils, unittest]
import nimvcl
import ide/[icons, testmodel, testpanel, testparse, testscan]

if not existsEnv("SDL_VIDEO_DRIVER"): putEnv("SDL_VIDEO_DRIVER", "offscreen")
putEnv("SDL_RENDER_DRIVER", "software")

Application.init()
let host = newForm(nil, 760, 260)
host.show()
let tp = newTestPanel(host, makeIdeIcons())

proc flushLayout() =
  host.syncMetrics()
  layoutIfNeeded(host)
  discard host.paintIfDirty()

proc setHostSize(w, h: float32) =
  host.setBounds(host.left, host.top, w, h)
  flushLayout()

flushLayout()

proc insideBar(c: Control): bool =
  c.visible and c.left >= 0 and c.top >= 0 and
    c.left + c.width <= tp.bar.width and
    c.top + c.height <= tp.bar.height

proc rectsOverlap(a, b: Control): bool =
  a.left < b.left + b.width and b.left < a.left + a.width and
    a.top < b.top + b.height and b.top < a.top + a.height

proc allButtonsAccessible(): bool =
  let btns = [tp.runButton, tp.runAllButton, tp.rerunButton, tp.stopButton, tp.refreshButton]
  for i, b in btns:
    if not insideBar(b): return false
    for j in i + 1 ..< btns.len:
      if rectsOverlap(b, btns[j]): return false
  true

proc sampleTree(): tuple[tree: TestTree, fid, sid, passedId, failedId, outId: int] =
  result = (tree: TestTree(), fid: -1, sid: -1, passedId: -1, failedId: -1, outId: -1)
  let tf = TestFile(
    path: "/p/tests/ta.nim", rel: "tests/ta.nim", usesUnittest: true, scanned: true,
    suites: @[DeclaredSuite(name: "A", line: 2)],
    tests: @[
      DeclaredTest(suite: "A", name: "passed", line: 3),
      DeclaredTest(suite: "A", name: "failed", line: 5),
      DeclaredTest(suite: "A", name: "noisy", line: 8)])
  result.tree.applyDiscovery(@[tf])
  result.fid = result.tree.findFile("tests/ta.nim")
  result.sid = result.tree.nodes[result.fid].children[0]
  result.passedId = result.tree.findTest(result.fid, "A", "passed")
  result.failedId = result.tree.findTest(result.fid, "A", "failed")
  result.outId = result.tree.findTest(result.fid, "A", "noisy")
  result.tree.applyEvent(result.fid, TestEvent(
    kind: ekResult, suite: "A", name: "passed", status: tsPassed, durationMs: 4))
  result.tree.applyEvent(result.fid, TestEvent(
    kind: ekResult, suite: "A", name: "failed", status: tsFailed, durationMs: 9,
    failures: @[TestFailure(file: "/p/tests/ta.nim", line: 6, col: 4,
                            text: "Check failed: 1 == 2\nactual: 1")]))
  result.tree.applyEvent(result.fid, TestEvent(
    kind: ekResult, suite: "A", name: "noisy", status: tsPassed, durationMs: 7,
    output: @["hello from test"]))

proc resetState() =
  tp.clear()
  tp.onSelect = nil
  tp.onRun = nil
  tp.onRunAll = nil
  tp.onRerunFailed = nil
  tp.onStop = nil
  tp.onRefresh = nil
  setHostSize(760, 260)

suite "TestPanel compact layout":
  setup:
    resetState()

  test "empty panel collapses details and splitter and shows prompt":
    check not tp.details.visible
    check not tp.splitter.visible
    check tp.emptyLabel.visible
    check tp.emptyLabel.caption.len > 0
    check tp.tree.height >= tp.root.height - tp.bar.height
    check allButtonsAccessible()

  test "setDiscoveryStatus overrides summary and empty-tree prompt and restores":
    var empty = TestTree()
    tp.sync(empty)
    check tp.emptyLabel.visible
    check tp.summary.caption == "No tests"
    let defaultPrompt = tp.emptyLabel.caption
    check "tests/texample.nim" in defaultPrompt

    tp.setDiscoveryStatus("Scanning tests...")
    check tp.summary.caption == "Scanning tests..."
    check tp.emptyLabel.caption == "Scanning tests..."
    check tp.emptyLabel.visible

    # Override persists across sync while active.
    tp.sync(empty)
    check tp.summary.caption == "Scanning tests..."
    check tp.emptyLabel.caption == "Scanning tests..."

    tp.setDiscoveryStatus("Cannot discover tests: permission denied")
    check tp.summary.caption == "Cannot discover tests: permission denied"
    check tp.emptyLabel.caption == "Cannot discover tests: permission denied"

    tp.setDiscoveryStatus("")
    check tp.summary.caption == "No tests"
    check tp.emptyLabel.caption == defaultPrompt
    check tp.emptyLabel.visible

  test "setDiscoveryStatus while populated overrides summary and keeps prompt hidden":
    var s = sampleTree()
    tp.sync(s.tree)
    check not tp.emptyLabel.visible
    let normal = tp.summary.caption
    check "2 passed, 1 failed" == normal

    tp.setDiscoveryStatus("Scanning tests...")
    check tp.summary.caption == "Scanning tests..."
    check not tp.emptyLabel.visible

    tp.setDiscoveryStatus("")
    check tp.summary.caption == normal
    check not tp.emptyLabel.visible

  test "details collapse for empty selections and open for output or failures":
    var s = sampleTree()
    tp.onSelect = proc() = tp.showDetails(s.tree)
    tp.sync(s.tree)
    check not tp.details.visible
    check not tp.splitter.visible

    # Suite has no own output/failures.
    tp.select(s.sid)
    flushLayout()
    check not tp.details.visible
    check not tp.splitter.visible

    # Passed test with no output.
    tp.select(s.passedId)
    flushLayout()
    check not tp.details.visible
    check not tp.splitter.visible

    # Whitespace-only output still counts as empty.
    s.tree.nodes[s.passedId].output = @["", "   "]
    tp.showDetails(s.tree)
    flushLayout()
    check not tp.details.visible
    check not tp.splitter.visible

    # Test with output opens details.
    tp.select(s.outId)
    flushLayout()
    check tp.details.visible
    check tp.splitter.visible
    check "hello from test" in tp.details.text

    # Failed test opens details with failure info.
    tp.select(s.failedId)
    flushLayout()
    check tp.details.visible
    check tp.splitter.visible
    check "Check failed: 1 == 2" in tp.details.text
    check "actual: 1" in tp.details.text

    # Specific failure row shows file(line, col).
    let failRow = tp.rowOf(s.failedId, 0)
    check failRow != nil
    tp.tree.selected = failRow
    flushLayout()
    check tp.details.visible
    check tp.splitter.visible
    check "/p/tests/ta.nim(6, 4)" in tp.details.text
    let before = tp.onActivate                # Enter does what a double click does
    var opened: seq[(int, int)]
    tp.onActivate = proc(id, failure: int) = opened.add (id, failure)
    var key = keyEnter
    tp.tree.doKeyDown(key, {})
    check key == Key(0) and opened == @[(s.failedId, 0)]
    tp.onActivate = before

    # Switching back to empty selection collapses again.
    tp.select(s.passedId)
    flushLayout()
    check not tp.details.visible
    check not tp.splitter.visible

  test "file with failure and empty log still shows failure details":
    var tree: TestTree
    tree.applyDiscovery(@[TestFile(path: "/p/tests/tbad.nim", rel: "tests/tbad.nim",
                                   usesUnittest: true, scanned: true)])
    let fid = tree.findFile("tests/tbad.nim")
    tree.failCompile(fid, @[TestFailure(text: "tbad.nim now leads outside the project")])
    tp.sync(tree)
    tp.select(fid)
    tp.showDetails(tree)
    flushLayout()
    check tp.details.visible
    check tp.splitter.visible
    check "outside the project" in tp.details.text

  test "file with failure and non-empty log surfaces failure not duplicated":
    var tree: TestTree
    tree.applyDiscovery(@[TestFile(path: "/p/tests/tabort.nim", rel: "tests/tabort.nim",
                                   usesUnittest: true, scanned: true)])
    let fid = tree.findFile("tests/tabort.nim")
    tree.addLog(fid, @["running...", "boom line"])
    tree.finishRun(fid, 1, 10, false, (failures: @[], output: @[]))
    tp.sync(tree)
    tp.select(fid)
    tp.showDetails(tree)
    flushLayout()
    check tp.details.visible
    check "exit code 1" in tp.details.text
    check "boom line" in tp.details.text

  test "resize clamps details to keep at least 3 rows and preserves manual size":
    var s = sampleTree()
    tp.sync(s.tree)
    tp.select(s.failedId)
    tp.showDetails(s.tree)
    setHostSize(760, 320)
    let ih = tp.tree.itemHeight()
    let minTree = 3'f32 * ih + tp.tree.padding.vertical
    check tp.details.visible
    check tp.details.height <= 80
    check tp.tree.height >= minTree

    # Manual resize via splitter is preserved when growing.
    tp.splitter.resizeTo(150)
    flushLayout()
    let manual = tp.details.height
    check manual == 150
    setHostSize(760, 420)
    check tp.details.height == manual

    # Shrinking clamps details so at least 3 tree rows remain visible.
    setHostSize(760, 180)
    check tp.details.visible
    check tp.tree.height >= minTree
    check tp.details.height < manual

    # Growing back restores exact manual height.
    setHostSize(760, 360)
    check tp.details.height == manual

    # Collapse and reopen preserves manual height.
    tp.select(s.passedId)
    tp.showDetails(s.tree)
    flushLayout()
    check not tp.details.visible
    check not tp.splitter.visible
    tp.select(s.failedId)
    tp.showDetails(s.tree)
    flushLayout()
    check tp.details.visible
    check tp.details.height == manual

  test "splitter drag cannot starve tree below 3 rows when feasible":
    var s = sampleTree()
    tp.sync(s.tree)
    tp.select(s.failedId)
    tp.showDetails(s.tree)
    setHostSize(760, 190)
    let minTree = 3'f32 * tp.tree.itemHeight() + tp.tree.padding.vertical
    tp.splitter.resizeTo(300)
    flushLayout()
    check tp.tree.height >= minTree

  test "infeasible short and tiny heights remain readable and restore":
    var s = sampleTree()
    tp.sync(s.tree)
    tp.select(s.failedId)
    tp.showDetails(s.tree)
    setHostSize(760, 320)
    tp.splitter.resizeTo(120)
    flushLayout()
    check tp.details.height == 120

    # Too short for 3 rows + min details: details stays readable.
    setHostSize(760, 120)
    check tp.details.visible
    check tp.details.height >= 36
    check tp.tree.height > 0

    # Extremely tiny: details collapses cleanly without negative height.
    setHostSize(760, 48)
    check not tp.details.visible
    check not tp.splitter.visible
    check tp.tree.height >= 0

    # Restoring height brings manual size back.
    setHostSize(760, 320)
    check tp.details.visible
    check tp.splitter.visible
    check tp.details.height == 120

  test "toolbar wraps and keeps Run All and Refresh accessible at narrow widths":
    var runAllCalls = 0
    var refreshCalls = 0
    tp.onRunAll = proc() = inc runAllCalls
    tp.onRefresh = proc() = inc refreshCalls
    tp.setDiscoveryStatus("Scanning tests...")

    for w in [760'f32, 420'f32, 300'f32, 220'f32]:
      setHostSize(w, 260)
      check allButtonsAccessible()
      check tp.summary.left >= 0
      check tp.summary.left + tp.summary.width <= tp.bar.width + 0.5
      check tp.summary.top + tp.summary.height <= tp.bar.height + 0.5

    # Wide layout stays on a single compact row.
    setHostSize(760, 260)
    check tp.bar.height <= 30

    # Narrow layout keeps buttons clickable.
    setHostSize(260, 260)
    check insideBar(tp.runAllButton)
    check insideBar(tp.refreshButton)
    tp.runAllButton.click()
    tp.refreshButton.click()
    check runAllCalls == 1
    check refreshCalls == 1

  test "clear resets discovery status, collapses details and shows empty prompt":
    var s = sampleTree()
    tp.sync(s.tree)
    tp.select(s.failedId)
    tp.showDetails(s.tree)
    tp.setDiscoveryStatus("Discovery failed")
    flushLayout()
    check tp.details.visible
    check not tp.emptyLabel.visible

    tp.clear()
    flushLayout()
    check tp.tree.items.count == 0
    check not tp.details.visible
    check not tp.splitter.visible
    check tp.emptyLabel.visible
    check tp.summary.caption == ""
    check "Discovery failed" notin tp.emptyLabel.caption
