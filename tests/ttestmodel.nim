## The result tree of the test explorer: stable nodes across discovery and runs.
import std/[unittest, sequtils, os, osproc, strutils]
import ide/[testscan, testparse, testmodel]

proc file(rel: string, unittest: bool, suites: seq[(string, string)]): TestFile =
  ## `suites`: (suite, test) pairs; suite "" = outside a suite.
  result = TestFile(path: "/p/" & rel, rel: rel, usesUnittest: unittest, scanned: true)
  var line = 1
  var seen: seq[string]
  for (s, t) in suites:
    if s.len > 0 and s notin seen:
      seen.add s
      result.suites.add DeclaredSuite(name: s, line: line)
      inc line
    result.tests.add DeclaredTest(suite: s, name: t, line: line)
    inc line

proc res(suite, name: string, st: TestState, fails: seq[TestFailure] = @[]): TestEvent =
  TestEvent(kind: ekResult, suite: suite, name: name, status: st, durationMs: -1, failures: fails)

let noLeft = (failures: newSeq[TestFailure](), output: newSeq[string]())

proc sample(): TestTree =
  var t: TestTree
  t.applyDiscovery(@[
    file("tests/ta.nim", true, @[("A", "one"), ("A", "two"), ("B", "three")]),
    file("tests/tb.nim", false, @[])])
  t

suite "discovery":
  test "builds file > suite > test and keeps the ids":
    var t = sample()
    check t.files.len == 2
    let fa = t.findFile("tests/ta.nim")
    check t.nodes[fa].children.len == 2
    let one = t.findTest(fa, "A", "one")
    check one >= 0 and t.nodes[one].line == 2 and t.nodes[one].declared
    let ids = t.nodes.mapIt(it.id)
    t.applyDiscovery(@[
      file("tests/ta.nim", true, @[("A", "one"), ("A", "two"), ("B", "three")]),
      file("tests/tb.nim", false, @[])])
    check t.nodes.mapIt(it.id) == ids      # a refresh adds nothing
    check t.findTest(fa, "A", "one") == one

  test "a new file is sorted in, existing ids do not move":
    var t = sample()
    let fa = t.findFile("tests/ta.nim")
    discard t.takeChanged()
    discard t.takeStructure()
    t.applyDiscovery(@[
      file("tests/t0.nim", false, @[]),
      file("tests/ta.nim", true, @[("A", "one"), ("A", "two"), ("B", "three")]),
      file("tests/tb.nim", false, @[])])
    check t.files.mapIt(t.nodes[it].name) == @["tests/t0.nim", "tests/ta.nim", "tests/tb.nim"]
    check t.findFile("tests/ta.nim") == fa
    check t.takeStructure()
    check not t.takeStructure()

  test "a test that vanished without a result is dropped, with a result it stays":
    var t = sample()
    let fa = t.findFile("tests/ta.nim")
    t.applyEvent(fa, res("A", "one", tsFailed))
    let two = t.findTest(fa, "A", "two")
    t.applyDiscovery(@[
      file("tests/ta.nim", true, @[("A", "two")]),
      file("tests/tb.nim", false, @[])])
    check t.findTest(fa, "A", "two") == two
    check t.findTest(fa, "A", "one") >= 0           # has a result
    check not t.nodes[t.findTest(fa, "A", "one")].declared
    check t.findTest(fa, "B", "three") < 0          # had none
    check t.nodes[t.findFile("tests/ta.nim")].children.len == 1   # suite B went with it

  test "a file that is gone is removed":
    var t = sample()
    t.applyDiscovery(@[file("tests/tb.nim", false, @[])])
    check t.findFile("tests/ta.nim") < 0
    check t.files.len == 1

  test "a file too big to scan keeps its tests":
    var t = sample()
    var f = file("tests/ta.nim", true, @[])
    f.scanned = false
    t.applyDiscovery(@[f, file("tests/tb.nim", false, @[])])
    check t.findTest(t.findFile("tests/ta.nim"), "A", "one") >= 0

suite "results":
  test "events set states, failures and times, and create undeclared tests":
    var t = sample()
    let fa = t.findFile("tests/ta.nim")
    t.queue fa
    t.startRun(fa, "running")
    let fail = TestFailure(file: "/p/tests/ta.nim", line: 7, col: 3, text: "Check failed")
    t.applyEvent(fa, TestEvent(kind: ekSuite, suite: "A"))
    t.applyEvent(fa, res("A", "one", tsPassed))
    t.applyEvent(fa, res("A", "two", tsFailed, @[fail]))
    t.applyEvent(fa, res("C", "dynamic", tsPassed))
    t.finishRun(fa, 1, 120, false, noLeft)
    check t.nodes[t.findTest(fa, "A", "two")].failures == @[fail]
    check t.derivedState(fa) == tsFailed
    check t.derivedState(t.findTest(fa, "A", "one")) == tsPassed
    let dyn = t.findTest(fa, "C", "dynamic")
    check dyn >= 0 and not t.nodes[dyn].declared and t.nodes[dyn].line == 0
    check t.nodes[fa].durationMs == 120
    check t.nodes[fa].stage == ""
    # `three` was queued and never reported: it is back to not run
    check t.derivedState(t.findTest(fa, "B", "three")) == tsNotRun

  test "a rerun keeps ids and only changes what it reports":
    var t = sample()
    let fa = t.findFile("tests/ta.nim")
    t.applyEvent(fa, res("A", "one", tsPassed))
    t.applyEvent(fa, res("A", "two", tsFailed))
    let ids = t.nodes.mapIt(it.id)
    t.queue(fa, [t.findTest(fa, "A", "two")])
    check t.derivedState(t.findTest(fa, "A", "two")) == tsQueued
    check t.derivedState(t.findTest(fa, "A", "one")) == tsPassed       # not in the rerun
    t.beginFileRun fa
    t.startRun(fa, "running")
    t.applyEvent(fa, res("A", "two", tsPassed))
    t.finishRun(fa, 0, 10, false, noLeft)
    check t.nodes.mapIt(it.id) == ids
    check t.derivedState(t.findTest(fa, "A", "two")) == tsPassed
    check t.derivedState(fa) == tsPassed

  test "takeChanged names the node and its ancestors":
    var t = sample()
    let fa = t.findFile("tests/ta.nim")
    discard t.takeChanged()
    let two = t.findTest(fa, "A", "two")
    t.applyEvent(fa, res("A", "two", tsPassed))
    let ch = t.takeChanged()
    check two in ch and fa in ch and t.nodes[two].parent in ch
    check t.takeChanged().len == 0

  test "a script passes or fails by its exit code":
    var t = sample()
    let fb = t.findFile("tests/tb.nim")
    t.queue fb
    t.startRun(fb, "running")
    t.finishRun(fb, 0, 5, false, noLeft)
    check t.derivedState(fb) == tsPassed
    t.beginFileRun fb
    t.finishRun(fb, 3, 5, false, (failures: @[], output: @["boom"]))
    check t.derivedState(fb) == tsFailed
    check t.nodes[fb].failures.len == 1
    check t.nodes[fb].failures[0].text == "The program ended with exit code 3"

  test "a program that aborts in a test fails the file with the checks it left":
    var t = sample()
    let fa = t.findFile("tests/ta.nim")
    t.queue fa
    t.applyEvent(fa, res("A", "one", tsPassed))
    let left = TestFailure(file: "/p/tests/ta.nim", line: 9, col: 1, text: "Check failed: 1 == 2")
    t.finishRun(fa, 1, 7, false, (failures: @[left], output: @[]))
    check t.nodes[fa].aborted
    check t.nodes[fa].failures == @[left]
    check t.derivedState(fa) == tsFailed
    check t.derivedState(t.findTest(fa, "A", "one")) == tsPassed

  test "text after the last test is not an abort when a test failed":
    for (code, said, aborted) in [(1, "2 of 9 files left", false), (3, "bye", true), (139, "", true),
        (1, "SIGSEGV: Illegal storage access. (Attempt to read from nil?)", true),
        (1, "Traceback (most recent call last)", true)]:
      var t = sample()
      let fa = t.findFile("tests/ta.nim")
      t.queue fa
      t.applyEvent(fa, res("A", "one", tsFailed))
      t.finishRun(fa, code, 7, false, (failures: @[], output: @[said]))
      check t.nodes[fa].aborted == aborted
      check t.derivedState(fa) == tsFailed

  test "an earlier failure of a test this run did not report does not hide a silent exit 1":
    var t = sample()
    let fa = t.findFile("tests/ta.nim")
    t.queue fa
    t.applyEvent(fa, res("A", "one", tsFailed))
    t.finishRun(fa, 1, 7, false, noLeft)
    t.beginFileRun fa
    t.applyEvent(fa, res("A", "two", tsPassed))
    t.finishRun(fa, 1, 7, false, noLeft)
    check t.nodes[fa].aborted
    check t.nodes[fa].failures.len == 1
    check t.nodes[fa].failures[0].text == "The program ended with exit code 1"

  test "a compile failure keeps the old results and marks the file":
    var t = sample()
    let fa = t.findFile("tests/ta.nim")
    t.applyEvent(fa, res("A", "one", tsPassed))
    t.queue fa
    t.beginFileRun fa
    t.failCompile(fa, @[TestFailure(file: "/p/tests/ta.nim", line: 2, col: 1, text: "Error: x")])
    t.finishRun(fa, -1, 0, false, noLeft, compiled = false)
    check t.derivedState(fa) == tsFailed
    check t.derivedState(t.findTest(fa, "A", "one")) == tsPassed
    check t.nodes[fa].stage == ""

  test "a rerun that is stopped keeps the failure of the last run":
    var t = sample()
    let fa = t.findFile("tests/ta.nim")
    t.applyEvent(fa, res("A", "one", tsPassed))
    let compileError = TestFailure(file: "/p/tests/ta.nim", line: 2, col: 1, text: "Error: x")
    t.queue fa
    t.beginFileRun fa
    t.failCompile(fa, @[compileError])
    t.finishRun(fa, -1, 0, false, noLeft, compiled = false)
    check t.derivedState(fa) == tsFailed and t.failedSelectors().len == 1
    # Rerun Failed starts, then Stop before the compile ends
    t.queue fa
    t.beginFileRun fa
    t.startRun(fa, "compiling")
    t.finishRun(fa, -1, 0, true, noLeft, compiled = false)
    check t.nodes[fa].failures == @[compileError]
    check t.nodes[fa].aborted
    check t.derivedState(fa) == tsFailed
    check t.failedSelectors().len == 1                        # Rerun Failed still finds it
    check t.nodes[fa].stage == ""
    # a run that completes replaces the record
    t.queue fa
    t.beginFileRun fa
    t.applyEvent(fa, res("A", "one", tsPassed))
    t.finishRun(fa, 0, 5, false, noLeft)
    check t.nodes[fa].failures.len == 0 and not t.nodes[fa].aborted
    # and a stop after that does not bring the old failure back
    t.queue fa
    t.beginFileRun fa
    t.finishRun(fa, -1, 0, true, noLeft, compiled = false)
    check t.nodes[fa].failures.len == 0

  test "stop puts queued and running nodes back":
    var t = sample()
    let fa = t.findFile("tests/ta.nim")
    t.applyEvent(fa, res("A", "one", tsFailed))
    t.queue fa
    t.queue t.findFile("tests/tb.nim")
    t.startRun(fa, "compiling")
    t.cancelPending()
    check t.derivedState(t.findTest(fa, "A", "one")) == tsFailed
    check t.derivedState(t.findTest(fa, "A", "two")) == tsNotRun
    check t.nodes[fa].stage == ""
    check t.counts.pending == 0

  test "forgetUnreported drops undeclared tests the run did not report":
    var t = sample()
    let fa = t.findFile("tests/ta.nim")
    t.applyEvent(fa, res("A", "dyn1", tsPassed))
    t.beginFileRun fa
    t.applyEvent(fa, res("A", "one", tsPassed))
    t.forgetUnreported fa
    check t.findTest(fa, "A", "dyn1") < 0
    check t.findTest(fa, "A", "two") >= 0                     # declared: stays

  test "a deleted test that failed before is gone after the next whole run, with its suite":
    var t = sample()
    let fa = t.findFile("tests/ta.nim")
    t.applyEvent(fa, res("Old", "gone", tsFailed))            # not declared, reported by a run
    t.applyEvent(fa, res("A", "one", tsPassed))
    check t.failedSelectors().len == 1
    t.queue fa
    t.beginFileRun fa
    t.applyEvent(fa, res("A", "one", tsPassed))
    t.finishRun(fa, 0, 5, false, noLeft)
    t.forgetUnreported fa
    check t.findTest(fa, "Old", "gone") < 0
    check t.failedSelectors().len == 0
    check t.counts.failed == 0
    check t.nodes[fa].children.len == 2                       # the suite "Old" is gone too

  test "an aborted whole run does not drop what it did not get to":
    var t = sample()
    let fa = t.findFile("tests/ta.nim")
    t.applyEvent(fa, res("Old", "late", tsFailed))
    t.queue fa
    t.beginFileRun fa
    t.finishRun(fa, 1, 5, false, (failures: @[TestFailure(text: "crash")], output: @[]))
    t.forgetUnreported fa
    check t.findTest(fa, "Old", "late") >= 0

suite "counts and labels":
  test "counts and the summary":
    var t = sample()
    let fa = t.findFile("tests/ta.nim")
    t.applyEvent(fa, res("A", "one", tsPassed))
    t.applyEvent(fa, res("A", "two", tsFailed))
    t.applyEvent(fa, res("B", "three", tsSkipped))
    let c = t.counts
    check (c.passed, c.failed, c.skipped, c.notRun) == (1, 1, 1, 1)   # tb.nim: one script
    check c.summary == "1 passed, 1 failed, 1 skipped, 1 not run"
    check Counts().summary == "No tests"

  test "a file that did not compile or aborted is counted, not hidden behind old results":
    var t = sample()
    let fa = t.findFile("tests/ta.nim")
    for (s, n) in [("A", "one"), ("A", "two"), ("B", "three")]: t.applyEvent(fa, res(s, n, tsPassed))
    check t.counts.failed == 0 and t.counts.filesFailed == 0
    t.queue fa
    t.beginFileRun fa
    t.failCompile(fa, @[TestFailure(file: "/p/tests/ta.nim", line: 2, col: 1, text: "Error: x")])
    t.finishRun(fa, -1, 0, false, noLeft, compiled = false)
    let c = t.counts
    check c.passed == 3 and c.filesFailed == 1
    check "1 file failed" in c.summary
    t.beginFileRun fa                                        # the next run aborts
    t.finishRun(fa, 1, 5, false, (failures: @[TestFailure(text: "crash")], output: @[]))
    check t.counts.filesFailed == 1
    t.beginFileRun fa
    t.finishRun(fa, 0, 5, false, noLeft)
    check t.counts.filesFailed == 0

  test "labels show times and stage":
    var t = sample()
    let fa = t.findFile("tests/ta.nim")
    check t.label(fa) == "tests/ta.nim"
    t.startRun(fa, "compiling")
    check t.label(fa) == "tests/ta.nim  [compiling]"
    t.finishRun(fa, 0, 1500, false, noLeft)
    t.setCompileResult(fa, 800)
    check t.label(fa) == "tests/ta.nim  (build 800 ms, run 1.5 s)"
    t.applyEvent(fa, TestEvent(kind: ekResult, suite: "A", name: "one", status: tsPassed, durationMs: 12))
    check t.label(t.findTest(fa, "A", "one")) == "one  (12 ms)"

suite "reruns":
  test "failed tests become filters per file":
    var t = sample()
    let fa = t.findFile("tests/ta.nim")
    t.applyEvent(fa, res("A", "one", tsFailed))
    t.applyEvent(fa, res("A", "two", tsPassed))
    t.applyEvent(fa, res("B", "three", tsFailed))
    t.applyEvent(fa, res("", "top", tsFailed))
    let s = t.failedSelectors()
    check s.len == 1
    check s[0].fileId == fa and not s[0].whole
    check s[0].filters == @["A::one", "B::three", "top"]
    check s[0].nodes == @[t.findTest(fa, "A", "one"), t.findTest(fa, "B", "three"), t.findTest(fa, "", "top")]

  test "a file that failed as a whole runs entirely":
    var t = sample()
    let fa = t.findFile("tests/ta.nim")
    t.applyEvent(fa, res("A", "one", tsFailed))
    t.failCompile(fa, @[TestFailure(text: "Error")])
    let fb = t.findFile("tests/tb.nim")
    t.finishRun(fb, 1, 1, false, (failures: @[], output: @["x"]))
    let s = t.failedSelectors()
    check s.mapIt((it.fileId, it.whole)) == @[(fa, true), (fb, true)]

  test "names that cannot be filters run the whole file":
    var t = sample()
    let fa = t.findFile("tests/ta.nim")
    t.applyEvent(fa, res("A", "a*b", tsFailed))
    check t.failedSelectors()[0].whole
    check t.selectorFor(t.findTest(fa, "A", "a*b")).whole

  test "selectors of a suite and a test":
    var t = sample()
    let fa = t.findFile("tests/ta.nim")
    check t.selectorFor(fa).whole
    let s = t.selectorFor(t.nodes[fa].children[0])
    check s.filters == @["A::*"] and not s.whole
    check t.selectorFor(t.findTest(fa, "B", "three")).filters == @["B::three"]
    check t.selectorFor(t.findFile("tests/tb.nim")).whole
    check t.selectorFor(999).fileId == -1

  test "a bare name that a suite's test shares says the rerun is broader":
    var t: TestTree
    t.applyDiscovery(@[file("tests/td.nim", true, @[("S", "same"), ("S", "x"), ("", "same"), ("", "alone")])])
    let fd = t.findFile("tests/td.nim")
    let bare = t.findTest(fd, "", "same")
    let inSuite = t.findTest(fd, "S", "same")
    let s = t.selectorFor(bare)
    check s.filters == @["same"] and "S::same" in s.broader
    check inSuite in s.nodes and bare in s.nodes          # both show as queued
    check t.selectorFor(inSuite).broader == ""
    check t.selectorFor(t.findTest(fd, "", "alone")).broader == ""
    t.applyEvent(fd, res("", "same", tsFailed))
    let f = t.failedSelectors()
    check f.len == 1 and "S::same" in f[0].broader

  test "nothing failed, nothing to rerun":
    var t = sample()
    t.applyEvent(t.findFile("tests/ta.nim"), res("A", "one", tsPassed))
    check t.failedSelectors().len == 0

  test "detail text of a test lists its failures and output":
    var t = sample()
    let fa = t.findFile("tests/ta.nim")
    var e = res("A", "one", tsFailed, @[TestFailure(file: "/p/x.nim", line: 3, text: "Check failed")])
    e.output = @["printed"]
    t.applyEvent(fa, e)
    check t.detailText(t.findTest(fa, "A", "one")) == "/p/x.nim(3): Check failed\nprinted"
    t.addLog(fa, ["a", "b"])
    check t.detailText(fa) == "a\nb"

suite "a real unittest program":
  ## The output is what the installed compiler's std/unittest prints, not a copy.
  proc runReal(name, source: string): tuple[lines: seq[string], code: int] =
    let dir = getTempDir() / ("nimrad-ttestmodel-" & $getCurrentProcessId())
    createDir dir
    let src = dir / name & ".nim"
    writeFile(src, source)
    let exe = dir / name.addFileExt(ExeExt)
    let c = execCmdEx("nim c --hints:off --warnings:off --verbosity:0 --nimcache:" & quoteShell(dir / "cache") &
                      " -o:" & quoteShell(exe) & " " & quoteShell(src))
    doAssert c.exitCode == 0, c.output
    let r = execCmdEx(quoteShell(exe))
    removeDir dir
    (r.output.splitLines, r.exitCode)

  test "a check that fails in a helper proc fails its test and is rerun":
    let (lines, code) = runReal("thelper", """
import std/unittest
proc helper() =
  check false
suite "S":
  test "same": discard
  test "other": helper()
test "same": check false
""")
    check code == 1
    var tf = TestFile(path: "/p/tests/thelper.nim", rel: "tests/thelper.nim", usesUnittest: true, scanned: true)
    tf.suites.add DeclaredSuite(name: "S", line: 5)
    tf.tests.add DeclaredTest(suite: "S", name: "same", line: 6)
    tf.tests.add DeclaredTest(suite: "S", name: "other", line: 7)
    tf.tests.add DeclaredTest(suite: "", name: "same", line: 8)
    var t: TestTree
    t.applyDiscovery(@[tf])
    let fid = t.files[0]
    t.queue(fid)
    t.beginFileRun(fid)
    var p: UnittestParser
    for l in lines:
      for ev in p.feed(l): t.applyEvent(fid, ev)
    t.finishRun(fid, code, 0, false, p.leftover)
    check t.derivedState(t.findTest(fid, "S", "same")) == tsPassed
    check t.derivedState(t.findTest(fid, "S", "other")) == tsFailed
    check t.counts.failed == 2
    let sel = t.failedSelectors()
    check sel.len == 1 and "S::other" in sel[0].filters
