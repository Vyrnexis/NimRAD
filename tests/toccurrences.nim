import std/[unittest, strutils]
import ide/occurrences

suite "isValidNimIdent":
  test "valid identifiers":
    check isValidNimIdent("x")
    check isValidNimIdent("myVar")
    check isValidNimIdent("my_var_2")
    check isValidNimIdent("CamelCase123")
    check isValidNimIdent("a_b_c")

  test "invalid identifiers":
    check not isValidNimIdent("")
    check not isValidNimIdent("_")
    check not isValidNimIdent("_foo")
    check not isValidNimIdent("1abc")
    check not isValidNimIdent("0")
    check not isValidNimIdent("foo__bar")
    check not isValidNimIdent("foo_")
    check not isValidNimIdent("foo-bar")
    check not isValidNimIdent("foo bar")
    check not isValidNimIdent("café")

  test "reserved keywords rejected":
    for kw in ["proc", "func", "type", "var", "let", "const", "if", "elif", "else",
               "for", "while", "case", "of", "return", "import", "from", "export",
               "include", "object", "enum", "tuple", "ref", "ptr", "nil", "true",
               "false", "and", "or", "not", "in", "notin", "is", "isnot", "div",
               "mod", "shl", "shr", "xor", "as", "try", "except", "finally",
               "raise", "defer", "block", "break", "continue", "yield", "discard",
               "when", "static", "template", "macro", "iterator", "method",
               "converter", "distinct", "concept", "mixin", "bind", "addr",
               "cast", "out", "using", "asm", "do", "interface", "end"]:
      check not isValidNimIdent(kw)

suite "identAt and lexer-aware occurrences":
  test "identAt inside ident and at endCol":
    let src = "let fooBar = foo_bar + 1\n"
    let r0 = identAt(src, 0, 4)
    check r0.ok and r0.name == "fooBar" and r0.span == IdentSpan(line: 0, col: 4, endCol: 10)
    let rEnd = identAt(src, 0, 10) # caret right after last char (endCol)
    check rEnd.ok and rEnd.name == "fooBar" and rEnd.span == IdentSpan(line: 0, col: 4, endCol: 10)
    let rSecond = identAt(src, 0, 13)
    check rSecond.ok and rSecond.name == "foo_bar" and rSecond.span == IdentSpan(line: 0, col: 13, endCol: 20)

  test "identAt rejects keywords, discard placeholder, numbers, comments, strings, chars, out-of-bounds":
    let src = "let x = true # x in comment\n" &
              "let s = \"x in string\"\n" &
              "let c = 'x'\n" &
              "let _ = 1'u8\n"
    check not identAt(src, 0, 0).ok   # keyword 'let'
    check not identAt(src, 0, 8).ok   # keyword 'true'
    check not identAt(src, 0, 15).ok  # inside line comment
    check not identAt(src, 1, 9).ok   # inside string
    check not identAt(src, 2, 9).ok   # inside char literal
    check not identAt(src, 3, 4).ok   # '_' placeholder
    check not identAt(src, 3, 10).ok  # number type suffix 'u8
    check not identAt(src, -1, 0).ok
    check not identAt(src, 10, 0).ok
    check not identAt(src, 0, 999).ok

  test "comments and strings never matched across lines":
    let src =
      "let target = 1 # target in line comment\n" &
      "#[ target in block comment\n" &
      "   #[ nested target ]# still target\n" &
      "]# let a = target\n" &
      "##[ doc target\n" &
      "    #[ inner target ]# ]## let b = target\n" &
      "let s1 = \"escaped \\\"target\\\" target\"\n" &
      "let s2 = r\"C:\\\" & target\n" &
      "let s3 = r\"raw \"\"target\"\"\"\n" &
      "let s4 = \"\"\"\n" &
      "  multi-line \"target\"\n" &
      "  target\n" &
      "\"\"\" & target\n" &
      "let s5 = hex\"target\" & target\n" &
      "let s6 = sql\"\"\"SELECT target\n" &
      "  FROM target\"\"\" & target\n" &
      "let ch = 'a'\n"
    let spans = findOccurrences(src, 0, 4)
    check spans == @[
      IdentSpan(line: 0, col: 4, endCol: 10),
      IdentSpan(line: 3, col: 11, endCol: 17),
      IdentSpan(line: 5, col: 35, endCol: 41),
      IdentSpan(line: 7, col: 18, endCol: 24),
      IdentSpan(line: 12, col: 6, endCol: 12),
      IdentSpan(line: 13, col: 23, endCol: 29),
      IdentSpan(line: 15, col: 19, endCol: 25),
    ]
    # Generalized raw string prefix itself is not matched as a code identifier
    check not identAt(src, 13, 9).ok
    check findIdentSpans(src, "hex").len == 0

  test "style-insensitive matching respects first-char case":
    let src = "var myCount = 0\nmy_count += 1\nmycount = 2\nMyCount = 3\n"
    let spans = findOccurrences(src, 0, 4)
    check spans == @[
      IdentSpan(line: 0, col: 4, endCol: 11),
      IdentSpan(line: 1, col: 0, endCol: 8),
      IdentSpan(line: 2, col: 0, endCol: 7),
    ]
    check findOccurrences(src, 0, 0).len == 0 # keyword 'var'

  test "minLine and maxLine still respect multi-line strings/comments above minLine":
    let src =
      "let x = \"\"\"\n" &
      "  myVal inside multiline string\n" &
      "\"\"\"\n" &
      "let myVal = 1\n" &
      "let y = my_val\n"
    check findIdentSpans(src, "myVal", minLine = 1, maxLine = 3) == @[
      IdentSpan(line: 3, col: 4, endCol: 9)
    ]
    check findOccurrences(src, 3, 4, minLine = 3, maxLine = 4) == @[
      IdentSpan(line: 3, col: 4, endCol: 9),
      IdentSpan(line: 4, col: 8, endCol: 14),
    ]

  test "Unicode identifiers and char literals":
    let src = "let naïve = 'λ'\nlet b = naïve\n"
    let hit = identAt(src, 0, 4)
    check hit.ok and hit.name == "naïve"
    check findOccurrences(src, 0, 4).len == 2

suite "findProjectReferences":
  test "finds and sorts references across files with lineText":
    let files = @[
      ("z_mod.nim", "proc useIt() =\r\n  echo item_name\r\n"),
      ("a_mod.nim", "let itemName = 1\n# itemName in comment\nlet x = itemName + 1\n"),
    ]
    let hits = findProjectReferences(files, "itemName")
    check hits == @[
      RefHit(file: "a_mod.nim", line: 0, col: 4, endCol: 12, lineText: "let itemName = 1"),
      RefHit(file: "a_mod.nim", line: 2, col: 8, endCol: 16, lineText: "let x = itemName + 1"),
      RefHit(file: "z_mod.nim", line: 1, col: 7, endCol: 16, lineText: "  echo item_name"),
    ]
    check findProjectReferences(files, "proc").len == 0
    check findProjectReferences(files, "").len == 0

suite "planRenameFallback and applyTextEdits":
  test "rejects invalid newName or non-identifier caret":
    let src = "let x = 1 # comment\n"
    let badName = planRenameFallback("a.nim", src, 0, 4, "proc")
    check not badName.ok and badName.err.len > 0 and badName.plans.len == 0

    let badUnderscore = planRenameFallback("a.nim", src, 0, 4, "bad_")
    check not badUnderscore.ok

    let badCaret = planRenameFallback("a.nim", src, 0, 12, "y")
    check not badCaret.ok and badCaret.err.len > 0

  test "local variable rename scopes to its routine and skips dot-member accesses":
    let activeSrc =
      "proc alpha(o: Obj): int =\n" &
      "  let count = 1\n" &
      "  let next = count + o.count\n" &
      "  for i in 0..count:\n" &
      "    result += i\n" &
      "proc beta(): int =\n" &
      "  let count = 2\n" &
      "  count * 2\n"

    # Caret on routine-body local 'count' on line 2 (not after '.')
    let plan = planRenameFallback("active.nim", activeSrc, 2, 13, "limit")
    check plan.ok and plan.err == "" and plan.oldName == "count" and not plan.ambiguous
    check plan.plans.len == 1
    check plan.plans[0].file == "active.nim"
    # Should rename local 'count' (line 1), 'count' (line 2), '0..count' (line 3),
    # while skipping 'o.count' (line 2) and beta's 'count' (lines 6-7).
    check plan.plans[0].edits == @[
      TextEditSpan(line: 1, col: 6, endLine: 1, endCol: 11, newText: "limit"),
      TextEditSpan(line: 2, col: 13, endLine: 2, endCol: 18, newText: "limit"),
      TextEditSpan(line: 3, col: 14, endLine: 3, endCol: 19, newText: "limit"),
    ]

    let updated = applyTextEdits(activeSrc, plan.plans[0].edits)
    check updated ==
      "proc alpha(o: Obj): int =\n" &
      "  let limit = 1\n" &
      "  let next = limit + o.count\n" &
      "  for i in 0..limit:\n" &
      "    result += i\n" &
      "proc beta(): int =\n" &
      "  let count = 2\n" &
      "  count * 2\n"

  test "an escaped quote does not end the string of an initializer":
    let src =
      "proc alpha() =\n" &
      "  let x = \"a\\\" + # \"\n" &
      "  if true:\n" &
      "    echo x\n"
    let p = planRenameFallback("a.nim", src, 1, 6, "text")
    check p.ok and p.plans[0].edits.len == 2
    let nested = "proc alpha() =\n  let x = \"a\\\" + # \"\n    echo x\n"
    check planRenameFallback("a.nim", nested, 1, 6, "text").ok

  test "a destination name already used in the routine is never captured":
    let src =
      "proc alpha(): int =\n" &
      "  let amount = 1\n" &
      "  echo amount, \" \", len(\"abc\")\n" &
      "  amount\n"
    let p = planRenameFallback("a.nim", src, 1, 6, "len")
    check not p.ok and p.ambiguous and p.plans.len == 0 and "len" in p.err
    # a member of another value with that spelling is not a capture
    let member =
      "proc alpha(o: Obj): int =\n" &
      "  let amount = 1\n" &
      "  amount + o.len\n"
    check planRenameFallback("a.nim", member, 1, 6, "len").ok
    # a use before the declaration, outside its scope, cannot be captured
    let before =
      "proc alpha(): int =\n" &
      "  echo len(\"x\")\n" &
      "  let amount = 1\n" &
      "  amount\n"
    check planRenameFallback("a.nim", before, 2, 6, "len").ok

  test "parameters, inner block locals, self-referencing initializers, and top-level shadows never bypass review":
    # 1. Parameters may be passed as named arguments anywhere
    let paramSrc =
      "proc alpha(count: int): int =\n" &
      "  count + 1\n"
    let paramPlan = planRenameFallback("a.nim", paramSrc, 0, 11, "limit")
    check not paramPlan.ok and paramPlan.ambiguous and paramPlan.plans.len == 0
    check not planRenameFallback("a.nim", paramSrc, 1, 2, "limit").ok

    # 2. Inner block-scoped locals (indented deeper than routine body)
    let innerSrc =
      "proc alpha(cond: bool): int =\n" &
      "  if cond:\n" &
      "    let x = 1\n" &
      "    result = x\n" &
      "  echo x\n"
    let innerPlan = planRenameFallback("a.nim", innerSrc, 2, 8, "y")
    check not innerPlan.ok and innerPlan.ambiguous and innerPlan.plans.len == 0

    let innerSectionSrc =
      "proc alpha(cond: bool): int =\n" &
      "  if cond:\n" &
      "    let\n" &
      "      x = 1\n" &
      "    result = x\n"
    check not planRenameFallback("a.nim", innerSectionSrc, 3, 6, "y").ok

    # 3. Self-referencing initializer (`let x = x + 1`)
    let selfRefSrc =
      "proc alpha(): int =\n" &
      "  let x = x + 1\n" &
      "  result = x\n"
    let selfRefPlan = planRenameFallback("a.nim", selfRefSrc, 1, 6, "y")
    check not selfRefPlan.ok and selfRefPlan.ambiguous and selfRefPlan.plans.len == 0

    let selfRefMultiLine =
      "proc alpha(): int =\n" &
      "  let x =\n" &
      "    x + 1\n" &
      "  result = x\n"
    check not planRenameFallback("a.nim", selfRefMultiLine, 1, 6, "y").ok

    # 4. Top-level symbol of same normalized name exists in the file
    let topShadowSrc =
      "const myCount = 10\n" &
      "proc alpha(): int =\n" &
      "  let my_count = 1\n" &
      "  result = my_count\n"
    let topShadowPlan = planRenameFallback("a.nim", topShadowSrc, 2, 6, "limit")
    check not topShadowPlan.ok and topShadowPlan.ambiguous and topShadowPlan.plans.len == 0

    let topFieldSrc =
      "type Obj = object\n" &
      "  count: int\n" &
      "proc alpha(): int =\n" &
      "  let count = 1\n" &
      "  result = count\n"
    check not planRenameFallback("a.nim", topFieldSrc, 3, 6, "limit").ok

  test "caret after dot is ambiguous, not renamed":
    let activeSrc =
      "type Obj = object\n" &
      "  count: int\n" &
      "proc alpha(count: int, o: Obj): int =\n" &
      "  o.count + count\n"
    # Caret on 'count' in 'o.count' (line 3, col 4)
    let plan = planRenameFallback("active.nim", activeSrc, 3, 4, "total")
    check not plan.ok and plan.ambiguous and plan.plans.len == 0
    check plan.oldName == "count" and plan.err.len > 0

  test "exported symbols need resolution":
    let activeSrc = "var count* = 0\nproc bump*() = inc count\n"
    let plan = planRenameFallback("active.nim", activeSrc, 0, 4, "total")
    check not plan.ok and plan.ambiguous and plan.plans.len == 0
    check plan.err.len > 0

  test "symbol declared in another file is ambiguous (qualified call)":
    let activeSrc = "import helper\nlet a = helper.greet(\"x\")\nlet b = greet(\"y\")\n"
    for (l, c) in [(1, 15), (2, 8)]:
      let plan = planRenameFallback("active.nim", activeSrc, l, c, "hello")
      check not plan.ok and plan.ambiguous and plan.plans.len == 0

  test "a top-level declaration may have imported overloads":
    let activeSrc = "proc greet*(name: string) = echo name\ngreet(\"world\")\n# greet in comment\n"
    let plan = planRenameFallback("active.nim", activeSrc, 0, 5, "hello")
    check plan.ambiguous and plan.plans.len == 0

  test "a new name that would shadow another parameter is refused":
    let src = "proc f(count: int, total: int) = echo count + total"
    check planRenameFallback("active.nim", src, 0, 7, "total").ambiguous

  test "overloads, unrelated fields and shadowing parameters are ambiguous":
    let overloads = "proc f(x: int) = discard\nproc f(x: string) = discard\nf(1)\n"
    check planRenameFallback("a.nim", overloads, 2, 0, "g").ambiguous
    let field = "const count = 3\ntype Obj = object\n  count: int\nlet o = Obj(count: count)\n"
    check planRenameFallback("a.nim", field, 0, 6, "total").ambiguous
    let shadow = "const count = 3\nproc p(count: int): int = count\necho count\n"
    check planRenameFallback("a.nim", shadow, 2, 5, "total").ambiguous
    let namedArg = "const count = 3\nproc p(count = 1) = discard\n"
    check planRenameFallback("a.nim", namedArg, 0, 6, "total").ambiguous
    let ctor = "let count = 3\necho Foo(count: count)\n"
    check planRenameFallback("a.nim", ctor, 0, 4, "total").ambiguous
    let qualified = "let count = 3\necho a.count\n"
    check planRenameFallback("a.nim", qualified, 0, 4, "total").ambiguous

  test "shadowed locals and named arguments inside a routine are ambiguous":
    let nested =
      "proc outer(count: int): int =\n" &
      "  proc inner(count: int): int = count * 2\n" &
      "  inner(count)\n"
    check planRenameFallback("a.nim", nested, 2, 8, "n").ambiguous
    let twice =
      "proc p(): int =\n" &
      "  if true:\n" &
      "    let count = 1\n" &
      "    result = count\n" &
      "  else:\n" &
      "    let count = 2\n" &
      "    result = count\n"
    check planRenameFallback("a.nim", twice, 3, 13, "n").ambiguous
    let named =
      "proc p(count: int): Obj =\n" &
      "  Obj(count: count)\n"
    check planRenameFallback("a.nim", named, 0, 7, "n").ambiguous

  test "prepareRenameEdits validates, dedups and sorts last first":
    let src = "let a = 1\r\nlet b = a + `a`\n"
    let e1 = TextEditSpan(line: 0, col: 4, endLine: 0, endCol: 5, newText: "z")
    let e2 = TextEditSpan(line: 1, col: 8, endLine: 1, endCol: 9, newText: "z")
    let e3 = TextEditSpan(line: 1, col: 12, endLine: 1, endCol: 15, newText: "`z`")
    let ok = prepareRenameEdits(src, @[e1, e2, e3, e2], "a")
    check ok.ok and ok.edits == @[e3, e2, e1]
    check applyTextEdits(src, ok.edits) == "let z = 1\r\nlet b = z + `z`\n"
    let stale = prepareRenameEdits(src, @[TextEditSpan(line: 1, col: 4, endLine: 1, endCol: 5, newText: "z")], "a")
    check not stale.ok and stale.err.len > 0
    check not prepareRenameEdits(src, @[TextEditSpan(line: 5, col: 0, endLine: 5, endCol: 1)], "a").ok
    check not prepareRenameEdits(src, @[TextEditSpan(line: 0, col: 3, endLine: 0, endCol: 9),
                                        TextEditSpan(line: 0, col: 4, endLine: 0, endCol: 5)], "").ok
    check not prepareRenameEdits("let abc = 0", @[e1], "a").ok
    check not prepareRenameEdits(src, @[TextEditSpan(line: 0, col: 4, endLine: 1, endCol: 9)], "a").ok
    var other = e1
    other.newText = "y"
    check not prepareRenameEdits(src, @[e1, other], "a").ok

  test "applyTextEdits preserves CRLF, deduplicates spans, and guards out-of-bounds":
    let srcCrlf = "let a = 1\r\nlet b = a + a\r\n"
    let edits = @[
      TextEditSpan(line: 1, col: 8, endLine: 1, endCol: 9, newText: "alpha"),
      TextEditSpan(line: 1, col: 8, endLine: 1, endCol: 9, newText: "alpha"), # duplicate
      TextEditSpan(line: 0, col: 4, endLine: 0, endCol: 5, newText: "alpha"),
      TextEditSpan(line: 1, col: 12, endLine: 1, endCol: 13, newText: "alpha"),
      TextEditSpan(line: 99, col: 0, endLine: 99, endCol: 1, newText: "bad"),  # OOB line
      TextEditSpan(line: 0, col: 50, endLine: 0, endCol: 55, newText: "bad"), # OOB col
      TextEditSpan(line: 0, col: 5, endLine: 0, endCol: 3, newText: "bad"),   # reversed col
    ]
    check applyTextEdits(srcCrlf, edits) == "let alpha = 1\r\nlet b = alpha + alpha\r\n"
    check applyTextEdits(srcCrlf, @[]) == srcCrlf

  test "prepareRenameEdits and applyTextEdits handle lone CR line breaks consistently":
    let srcCr = "let a = 1\rlet b = a + a\r"
    check splitSourceLines(srcCr) == @["let a = 1", "let b = a + a", ""]
    let edits = @[
      TextEditSpan(line: 0, col: 4, endLine: 0, endCol: 5, newText: "alpha"),
      TextEditSpan(line: 1, col: 8, endLine: 1, endCol: 9, newText: "alpha"),
      TextEditSpan(line: 1, col: 12, endLine: 1, endCol: 13, newText: "alpha"),
    ]
    let checked = prepareRenameEdits(srcCr, edits, "a")
    check checked.ok and checked.edits.len == 3
    check applyTextEdits(srcCr, checked.edits) == "let alpha = 1\rlet b = alpha + alpha\r"
