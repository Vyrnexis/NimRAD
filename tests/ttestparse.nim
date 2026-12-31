## The parser of std/unittest console output.
import std/[unittest, strutils, sequtils]
import ide/testparse

proc parse(text: string, own: proc(f: string): bool = nil): (seq[TestEvent], UnittestParser) =
  var p: UnittestParser
  var evs: seq[TestEvent]
  for l in text.splitLines: evs.add p.feed(l, own)
  (evs, p)

const sample = """

[Suite] Alpha
  [OK] passes
    /p/tsample.nim(7, 12): Check failed: x == 4
    x was 3
    /p/tsample.nim(8, 12): Check failed: x == 5
    x was 3
  [FAILED] fails once
/p/tsample.nim(10) tsample

    Unhandled exception: boom [ValueError]
  [FAILED] raises
  [SKIPPED] skipped
    /p/tsample.nim(14, 11): Expect Failed, no exception was thrown.
  [FAILED] expect

[Suite] Beta
hello from the test
  [OK] ok
[OK] outside
"""

suite "unittest output":
  test "suites, results and their order":
    let (evs, p) = parse(sample)
    check evs.mapIt(it.kind) == @[ekSuite, ekResult, ekResult, ekResult, ekResult, ekResult,
                                  ekSuite, ekResult, ekResult]
    check evs.filterIt(it.kind == ekResult).mapIt((it.suite, it.name, it.status)) == @[
      ("Alpha", "passes", tsPassed), ("Alpha", "fails once", tsFailed),
      ("Alpha", "raises", tsFailed), ("Alpha", "skipped", tsSkipped),
      ("Alpha", "expect", tsFailed), ("Beta", "ok", tsPassed), ("", "outside", tsPassed)]
    check not p.hasLeftover

  test "failed checks with place and their continuation lines":
    let (evs, _) = parse(sample)
    let f = evs[2].failures
    check f.len == 2
    check f[0].file == "/p/tsample.nim"
    check f[0].line == 7 and f[0].col == 12
    check f[0].text == "Check failed: x == 4\nx was 3"
    check f[1].line == 8

  test "an exception is placed at the innermost frame":
    let (evs, _) = parse(sample)
    let f = evs[3].failures
    check f.len == 1
    check f[0].file == "/p/tsample.nim" and f[0].line == 10
    check f[0].text == "Unhandled exception: boom [ValueError]"

  test "the frame must be in a file of the project when asked":
    let text = "[Suite] S\n/lib/system.nim(5) raise\n/p/t.nim(9) body\n/lib/system.nim(2) deeper\n\n    Unhandled exception: x [E]\n  [FAILED] t\n"
    let (a, _) = parse(text, proc(f: string): bool = f.startsWith("/p/"))
    check a[1].failures[0].line == 9
    let (b, _) = parse(text)
    check b[1].failures[0].line == 2

  test "what a test prints is its output":
    let (evs, _) = parse(sample)
    check evs[7].output == @["hello from the test"]
    check evs[7].failures.len == 0

  test "a name that looks like a time stays whole for std/unittest":
    let (evs, _) = parse("[Suite] S\n  [OK] café (1s)\n  [OK] fast (0.01s)\n")
    check evs[1].name == "café (1s)" and evs[1].durationMs == -1
    check evs[2].name == "fast (0.01s)"

  test "out-of-range timings remain part of the test name":
    for value in ["1e100", "inf", "NaN"]:
      var p = UnittestParser(durations: true)
      let name = "sample (" & value & "s)"
      let events = p.feed("[OK] " & name)
      check events[0].name == name and events[0].durationMs == -1

  test "durations of unittest2":
    var p = UnittestParser(durations: true)
    var evs: seq[TestEvent]
    for l in "[Suite] S\n  [OK] fast (0.01s)\n  [FAILED] slow (1.50s)\n  [OK] odd (name) (x)\n".splitLines:
      evs.add p.feed(l)
    check evs[1].name == "fast" and evs[1].durationMs == 10
    check evs[2].name == "slow" and evs[2].durationMs == 1500
    check evs[3].name == "odd (name) (x)" and evs[3].durationMs == -1

  test "clipping output preserves complete UTF-8 characters":
    let prefix = repeat("x", MaxLineChars - 1)
    let (events, _) = parse("[Suite] S\n" & prefix & "😀\n  [OK] sample")
    check events[1].output == @[prefix & "..."]

  test "ANSI colours and CR are ignored":
    let (evs, _) = parse("\e[36m[Suite] S\e[0m\r\n  \e[32m[OK]\e[0m a\r\n")
    check evs.len == 2
    check evs[1].name == "a" and evs[1].status == tsPassed

  test "a program that aborts leaves its last checks":
    let (evs, p) = parse("[Suite] S\n  [OK] a\n    /p/t.nim(22, 14): Check failed: 1 == 2\n")
    check evs.len == 2
    check p.hasLeftover
    let l = p.leftover
    check l.failures.len == 1 and l.failures[0].line == 22

  test "a program's own file(line, col): line is output, not a failure":
    let (evs, _) = parse("[Suite] S\n  a.nim(2, 3): info\n  [OK] logged\n")
    check evs.len == 2
    check evs[1].status == tsPassed and evs[1].failures.len == 0
    check evs[1].output == @["  a.nim(2, 3): info"]

  test "a new suite drops what was pending":
    let (evs, p) = parse("[Suite] A\nstray\n[Suite] B\n  [OK] t\n")
    check evs[2].output.len == 0
    check not p.hasLeftover

  test "output of one test is bounded":
    var text = "[Suite] S\n"
    for i in 1 .. 1000: text.add "line " & $i & "\n"
    text.add "  [OK] t\n"
    let (evs, _) = parse(text)
    check evs[1].output.len == MaxPendingLines

  test "output keeps its limit and says that more was dropped":
    var text = "[Suite] S\n"
    for i in 1 .. 1000: text.add "line " & $i & "\n"
    text.add "  [OK] t\n"
    let (evs, _) = parse(text)
    check evs[1].output.len == MaxPendingLines
    check evs[1].output[^1] == OutputClipped
    check evs[1].output[0] == "line 1"

  test "failures, their lines and the stack trace are bounded too":
    var text = "[Suite] S\n"
    # a failure that goes on and on
    text.add "    /p/t.nim(1, 1): Check failed: a == b\n"
    for i in 1 .. 100_000: text.add "    detail " & $i & " " & "x".repeat(60) & "\n"
    # many failed checks
    for i in 1 .. 500: text.add "    /p/t.nim(" & $(i + 1) & ", 1): Check failed: c" & $i & "\n      more " & $i & "\n"
    # a deep stack trace of an exception
    for i in 1 .. 10_000: text.add "/p/t.nim(" & $i & ") frame" & $i & "\n"
    text.add "    Unhandled exception: boom [ValueError]\n"
    text.add "  [FAILED] t\n"
    let (evs, p) = parse(text, proc(f: string): bool = true)
    check evs.len == 2
    let fs = evs[1].failures
    check fs.len <= MaxPendingFailures + 1
    check fs[^1].text == FailuresClipped
    check fs[0].text.len <= MaxFailureChars + FailuresClipped.len + 2
    check fs[0].text.endsWith(FailuresClipped)
    check fs.mapIt(it.text.len).foldl(a + b, 0) <= MaxPendingBytes + 2 * MaxFailureChars
    check not p.hasLeftover
    # the frames kept are the innermost ones
    var q: UnittestParser
    for i in 1 .. 1000: discard q.feed("/p/t.nim(" & $i & ") frame" & $i)
    let ev = q.feed("Unhandled exception: x [E]")
    check q.leftover.failures.len == 1 and q.leftover.failures[0].line == 1000

  test "a test name containing brackets or colons":
    let (evs, _) = parse("[Suite] S\n  [OK] a [b]: c\n")
    check evs[1].name == "a [b]: c"
