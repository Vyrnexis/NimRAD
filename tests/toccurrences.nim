import std/unittest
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
    let badName = planRenameFallback("a.nim", src, 0, 4, "proc", @[])
    check not badName.ok and badName.err.len > 0 and badName.plans.len == 0

    let badUnderscore = planRenameFallback("a.nim", src, 0, 4, "bad_", @[])
    check not badUnderscore.ok

    let badCaret = planRenameFallback("a.nim", src, 0, 12, "y", @[])
    check not badCaret.ok and badCaret.err.len > 0

  test "local variable rename scopes to its routine and skips dot-member accesses":
    let activeSrc =
      "type Obj = object\n" &
      "  count: int\n" &
      "proc alpha(count: int, o: Obj): int =\n" &
      "  let next = count + o.count\n" &
      "  for i in 0..count:\n" &
      "    result += i\n" &
      "proc beta(count: int): int =\n" &
      "  count * 2\n"
    let otherSrc = "let count = 99\n"

    # Caret on local param 'count' on line 3 (not after '.')
    let plan = planRenameFallback("active.nim", activeSrc, 3, 13, "limit", @[("other.nim", otherSrc)])
    check plan.ok and plan.err == "" and plan.oldName == "count"
    check plan.plans.len == 1
    check plan.plans[0].file == "active.nim"
    # Should rename param 'count' (line 2), 'count' (line 3), '0..count' (line 4),
    # while skipping 'o.count' (line 3), 'Obj.count' (line 1), and beta's 'count' (lines 6-7).
    check plan.plans[0].edits == @[
      TextEditSpan(line: 2, col: 11, endLine: 2, endCol: 16, newText: "limit"),
      TextEditSpan(line: 3, col: 13, endLine: 3, endCol: 18, newText: "limit"),
      TextEditSpan(line: 4, col: 14, endLine: 4, endCol: 19, newText: "limit"),
    ]

    let updated = applyTextEdits(activeSrc, plan.plans[0].edits)
    check updated ==
      "type Obj = object\n" &
      "  count: int\n" &
      "proc alpha(limit: int, o: Obj): int =\n" &
      "  let next = limit + o.count\n" &
      "  for i in 0..limit:\n" &
      "    result += i\n" &
      "proc beta(count: int): int =\n" &
      "  count * 2\n"

  test "caret after dot does not treat member access as local":
    let activeSrc =
      "type Obj = object\n" &
      "  count: int\n" &
      "proc alpha(count: int, o: Obj): int =\n" &
      "  o.count + count\n"
    let otherSrc = "echo Obj(count: 1).count\n"
    # Caret on 'count' in 'o.count' (line 3, col 4)
    let plan = planRenameFallback("active.nim", activeSrc, 3, 4, "total", @[("other.nim", otherSrc)])
    check plan.ok and plan.plans.len == 2
    check plan.plans[0].file == "active.nim"
    check plan.plans[1].file == "other.nim"

  test "top-level symbol rename spans activeFile and otherFiles":
    let activeSrc = "proc greet*(name: string) = echo name\n"
    let otherSrc = "import active\ngreet(\"world\")\n# greet in comment\n"
    let plan = planRenameFallback("active.nim", activeSrc, 0, 5, "hello",
                                  @[("active.nim", activeSrc), ("other.nim", otherSrc)])
    check plan.ok and plan.oldName == "greet"
    check plan.plans.len == 2
    check applyTextEdits(activeSrc, plan.plans[0].edits) == "proc hello*(name: string) = echo name\n"
    check applyTextEdits(otherSrc, plan.plans[1].edits) == "import active\nhello(\"world\")\n# greet in comment\n"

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
