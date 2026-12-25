import std/[unittest, strutils]
import ide/[refactor, occurrences]

suite "planIntroduceVariable":
  test "validates identifier":
    let src = "let x = 1 + 2\n"
    for bad in ["", "_", "_foo", "foo_", "foo__bar", "1abc", "proc", "true", "false", "a-b"]:
      let p = planIntroduceVariable(src, 0, 8, 0, 13, bad)
      check not p.ok
      check p.err.len > 0
      check p.edits.len == 0

  test "rejects multi-line, empty, whitespace, and out-of-range selections":
    let src = "  let x = a + b\n  echo x\n"
    check not planIntroduceVariable(src, 0, 10, 1, 4, "tmp").ok
    check not planIntroduceVariable(src, 0, 10, 0, 10, "tmp").ok
    check not planIntroduceVariable(src, 0, 12, 0, 10, "tmp").ok
    check not planIntroduceVariable(src, 0, 0, 0, 2, "tmp").ok
    check not planIntroduceVariable(src, -1, 0, 0, 5, "tmp").ok
    check not planIntroduceVariable(src, 5, 0, 5, 2, "tmp").ok
    check not planIntroduceVariable(src, 0, 0, 0, 99, "tmp").ok

  test "checks balanced delimiters and quotes":
    let src =
      "let a = foo(bar[0, 1) + 2\n" &
      "let b = \"unclosed ( paren\n" &
      "let c = foo(\"ok ( paren\") + 1\n" &
      "let d = \"escaped \\\" quote\" & r\"C:\\\"\n" &
      "let e = '(' & '\"'\n" &
      "let f = foo(a[0], {1, 2}) & \"\"\"ok\"\"\"\n" &
      "let g = foo(a]) + \"\"\"bad\n"
    check planIntroduceVariable(src, 0, 8, 0, 21, "v") == RefactorPlan(
      ok: false, err: "Selection is not a balanced expression"
    )
    check planIntroduceVariable(src, 0, 11, 0, 20, "v") == RefactorPlan(
      ok: false, err: "Selection is not a balanced expression"
    )
    check planIntroduceVariable(src, 1, 8, 1, 25, "v") == RefactorPlan(
      ok: false, err: "Selection is not a balanced expression"
    )
    check planIntroduceVariable(src, 2, 8, 2, 25, "v").ok
    check planIntroduceVariable(src, 3, 8, 3, 35, "v").ok
    check planIntroduceVariable(src, 4, 8, 4, 17, "v").ok
    check planIntroduceVariable(src, 5, 8, 5, 36, "v").ok
    check not planIntroduceVariable(src, 6, 8, 6, 15, "v").ok
    check not planIntroduceVariable(src, 6, 18, 6, 24, "v").ok

  test "refuses selections whose evaluation is conditional":
    proc sel(line, needle: string): RefactorPlan =
      let c = line.find(needle)
      planIntroduceVariable(line & "\n", 0, c, 0, c + needle.len, "head")
    for (line, needle) in [
      ("  if xs.len > 0 and xs[0] > 1:", "xs[0]"),
      ("  if xs.len == 0 or xs[0] > 1:", "xs[0]"),
      ("  let v = if ok: xs[0] else: 0", "xs[0]"),
      ("  let v = if ok: 1 else: xs[0]", "xs[0]"),
      ("  let v = (case k of 1: xs[0] else: 0)", "xs[0]"),
      ("  if ok: echo xs[0]", "xs[0]"),
      ("  for x in ys: use(xs[0])", "xs[0]"),
      ("  let f = (y: int) => y + xs[0]", "xs[0]"),
      ("  let f = proc (): int = xs[0]", "xs[0]")]:
      let p = sel(line, needle)
      check not p.ok
      check p.err.len > 0
      check p.edits.len == 0

  test "refuses a call after an earlier call on the line":
    let a = "  total = pop(s) + pop(s)\n"
    let c = a.rfind("pop(s)")
    check not planIntroduceVariable(a, 0, c, 0, c + 6, "b").ok
    let b = "  foo(next(it), next(it))\n"
    let d = b.rfind("next(it)")
    check not planIntroduceVariable(b, 0, d, 0, d + 8, "b").ok
    # the first call may still be hoisted
    let e = a.find("pop(s)")
    check planIntroduceVariable(a, 0, e, 0, e + 6, "b").ok

  test "still allows unconditional selections":
    for (line, needle) in [
      ("  if xs[0] > 1 and ok:", "xs[0]"),
      ("  if xs[0] > 1 and ok:", "xs[0] > 1"),
      ("  let v = a and b", "a and b"),
      ("  let v = (if ok: 1 else: 2)", "(if ok: 1 else: 2)"),
      ("  let t: int = xs[0] + 1", "xs[0]"),
      ("  echo \"a and b\", xs[0]", "xs[0]"),
      ("  x = f(g(1)) # and more", "g(1)"),
      ("  let t = (a: 1, b: xs[0])", "xs[0]")]:
      let c = line.find(needle)
      check planIntroduceVariable(line & "\n", 0, c, 0, c + needle.len, "v").ok

  test "introduces variable on indented single-line expression and sets caret":
    let src =
      "proc calc(a, b: int): int =\n" &
      "  result = (a + b) * 2\n"
    let plan = planIntroduceVariable(src, 1, 11, 1, 18, "sumVal")
    check plan.ok
    check plan.err == ""
    check plan.caretLine == 1
    check plan.caretCol == 6  # "  let " -> col 6 on "sumVal"
    check plan.edits == @[
      TextEditSpan(line: 1, col: 11, endLine: 1, endCol: 18, newText: "sumVal"),
      TextEditSpan(line: 1, col: 0, endLine: 1, endCol: 0, newText: "  let sumVal = (a + b)\n"),
    ]
    let updated = applyTextEdits(src, plan.edits)
    check updated ==
      "proc calc(a, b: int): int =\n" &
      "  let sumVal = (a + b)\n" &
      "  result = sumVal * 2\n"
    let outLines = updated.split('\n')
    check outLines[plan.caretLine][plan.caretCol ..< plan.caretCol + "sumVal".len] == "sumVal"

  test "introduces variable when selection starts at column 0":
    let src = "foo(1 + 2)\n"
    let plan = planIntroduceVariable(src, 0, 0, 0, 10, "res")
    check plan.ok
    check plan.caretLine == 0
    check plan.caretCol == 4
    check applyTextEdits(src, plan.edits) ==
      "let res = foo(1 + 2)\n" &
      "res\n"

suite "planExtractProc":
  test "validates procName and rejects invalid or empty selections":
    let src = "proc a() =\n  echo 1\n  \n"
    check not planExtractProc(src, 1, 0, 1, 8, "proc").ok
    check not planExtractProc(src, 1, 0, 1, 8, "bad_").ok
    check not planExtractProc(src, 1, 0, 1, 0, "helper").ok
    check not planExtractProc(src, 1, 0, 1, 2, "helper").ok # whitespace slice on single line
    check not planExtractProc(src, 2, 0, 3, 0, "helper").ok # blank line only
    check not planExtractProc(src, -1, 0, 1, 0, "helper").ok

  test "infers typed params and auto fallback in declaration order, deduplicated by sameIdent":
    let src =
      "proc process(items: seq[string], count: int, unused: float) =\n" &
      "  let prefix = \"item:\"\n" &
      "  let tag = computeTag()\n" &
      "  let other = 42\n" &
      "  for i in 0 ..< count:\n" &
      "    let localInSel = i\n" &
      "    echo prefix, tag, items[localInSel], ItemS_check\n" &
      "    # comment mentions unused and other\n" &
      "    echo \"string mentions unused\", obj.unused\n"
    # Extract lines 4..8 via endLine=9, endCol=0
    let plan = planExtractProc(src, 4, 0, 9, 0, "emitItems")
    check plan.ok
    check plan.err == ""
    check plan.caretLine == 0
    check plan.caretCol == 5
    let updated = applyTextEdits(src, plan.edits)
    check updated ==
      "proc emitItems(items: seq[string], count: int, prefix: string, tag: auto) =\n" &
      "  for i in 0 ..< count:\n" &
      "    let localInSel = i\n" &
      "    echo prefix, tag, items[localInSel], ItemS_check\n" &
      "    # comment mentions unused and other\n" &
      "    echo \"string mentions unused\", obj.unused\n" &
      "\n" &
      "proc process(items: seq[string], count: int, unused: float) =\n" &
      "  let prefix = \"item:\"\n" &
      "  let tag = computeTag()\n" &
      "  let other = 42\n" &
      "  emitItems(items, count, prefix, tag)\n"

  test "deduplicates style-insensitive references and preserves nested indentation":
    let src =
      "proc run(myValue: int, flag: bool) =\n" &
      "  if flag:\n" &
      "    echo my_value\n" &
      "    echo myValue + 1\n"
    let plan = planExtractProc(src, 1, 2, 3, 20, "logValue", indentUnit = "    ")
    check plan.ok
    check applyTextEdits(src, plan.edits) ==
      "proc logValue(myValue: int, flag: bool) =\n" &
      "    if flag:\n" &
      "      echo my_value\n" &
      "      echo myValue + 1\n" &
      "\n" &
      "proc run(myValue: int, flag: bool) =\n" &
      "  logValue(myValue, flag)\n"

  test "supports self param (both typed and untyped) and skips dotted accesses":
    let typedSrc =
      "proc onClick(self: MyForm, step: int) =\n" &
      "  self.count += step\n"
    let p1 = planExtractProc(typedSrc, 1, 0, 2, 0, "bump")
    check p1.ok
    check applyTextEdits(typedSrc, p1.edits) ==
      "proc bump(self: MyForm, step: int) =\n" &
      "  self.count += step\n" &
      "\n" &
      "proc onClick(self: MyForm, step: int) =\n" &
      "  bump(self, step)\n"

    let untypedSrc =
      "proc onClick(self) =\n" &
      "  echo self.name\n"
    let p2 = planExtractProc(untypedSrc, 1, 2, 1, 16, "showSelf")
    check p2.ok
    check applyTextEdits(untypedSrc, p2.edits) ==
      "proc showSelf(self: auto) =\n" &
      "  echo self.name\n" &
      "\n" &
      "proc onClick(self) =\n" &
      "  showSelf(self)\n"

  test "nested routine extraction places helper above inner routine at its indentation":
    let src =
      "proc outer(a: int) =\n" &
      "  let b = 2\n" &
      "  proc inner(a: string, c: int) =\n" &
      "    let d = compute()\n" &
      "    echo a, b, c, d\n" &
      "  inner(\"hi\", 3)\n"
    let plan = planExtractProc(src, 4, 4, 4, 19, "showAll")
    check plan.ok
    check plan.caretLine == 2
    check plan.caretCol == 7
    check applyTextEdits(src, plan.edits) ==
      "proc outer(a: int) =\n" &
      "  let b = 2\n" &
      "  proc showAll(a: string, b: int, c: int, d: auto) =\n" &
      "    echo a, b, c, d\n" &
      "\n" &
      "  proc inner(a: string, c: int) =\n" &
      "    let d = compute()\n" &
      "    showAll(a, b, c, d)\n" &
      "  inner(\"hi\", 3)\n"

  test "does not leak locals from overloaded or earlier sibling routines":
    let src =
      "proc foo(x: int) =\n" &
      "  let y = 1\n" &
      "  echo x + y\n" &
      "proc foo(z: string) =\n" &
      "  let x = unknown()\n" &
      "  echo x, z\n"
    let plan = planExtractProc(src, 5, 2, 5, 11, "printPair")
    check plan.ok
    check applyTextEdits(src, plan.edits) ==
      "proc foo(x: int) =\n" &
      "  let y = 1\n" &
      "  echo x + y\n" &
      "proc printPair(z: string, x: auto) =\n" &
      "  echo x, z\n" &
      "\n" &
      "proc foo(z: string) =\n" &
      "  let x = unknown()\n" &
      "  printPair(z, x)\n"

  test "top-level extraction inserts proc at firstLine col 0":
    let src =
      "let topVal = 10\n" &
      "echo topVal + 1\n" &
      "echo topVal + 2\n"
    let plan = planExtractProc(src, 1, 0, 3, 0, "showTop")
    check plan.ok
    check plan.caretLine == 1
    check plan.caretCol == 5
    check applyTextEdits(src, plan.edits) ==
      "let topVal = 10\n" &
      "proc showTop() =\n" &
      "  echo topVal + 1\n" &
      "  echo topVal + 2\n" &
      "\n" &
      "showTop()\n"

  test "handles CRLF line endings and multi-line strings above selection":
    let src =
      "proc demo(x: int) =\r\n" &
      "  let s = \"\"\"\r\n" &
      "    x in string\r\n" &
      "\"\"\"\r\n" &
      "  echo x, s\r\n"
    let plan = planExtractProc(src, 4, 2, 4, 11, "dumpVal")
    check plan.ok
    check applyTextEdits(src, plan.edits) ==
      "proc dumpVal(x: int, s: string) =\n" &
      "  echo x, s\n" &
      "\n" &
      "proc demo(x: int) =\r\n" &
      "  let s = \"\"\"\r\n" &
      "    x in string\r\n" &
      "\"\"\"\r\n" &
      "  dumpVal(x, s)\r\n"

suite "refactorings that would break the code":
  test "Introduce Variable keeps the spaces around the selection":
    let src = "let y = a + b"
    let p = planIntroduceVariable(src, 0, 7, 0, 13, "val")
    check p.ok
    check applyTextEdits(src, p.edits) == "let val = a + b\nlet y = val"

  test "Introduce Variable refuses half an expression":
    check not planIntroduceVariable("a.foo(x + 1)", 0, 2, 0, 12, "val").ok
    check not planIntroduceVariable("echo counter + 1", 0, 7, 0, 16, "val").ok
    check planIntroduceVariable("a.foo(x + 1)", 0, 6, 0, 11, "val").ok

  test "Extract Proc refuses a routine":
    let src = "proc foo(x: int) =\n  echo x\n\nfoo(1)\n"
    check not planExtractProc(src, 0, 0, 1, 8, "bar").ok
    check planExtractProc(src, 1, 0, 1, 8, "bar").ok
