import std/[unittest, strutils]
import ide/fuzzy

suite "fuzzy matcher":
  test "empty and whitespace patterns match with zero score":
    let m1 = fuzzyMatch("", "Button")
    check m1.ok
    check m1.score == 0
    check m1.hits.len == 0

    let m2 = fuzzyMatch("   ", "Button")
    check m2.ok
    check m2.score == 0

  test "exact and prefix matches":
    let exact = fuzzyMatch("Button", "Button")
    let prefix = fuzzyMatch("But", "Button")
    let longer = fuzzyMatch("Button", "ButtonBar")
    check exact.ok
    check prefix.ok
    check longer.ok
    check exact.hits == @[0, 1, 2, 3, 4, 5]
    check prefix.hits == @[0, 1, 2]
    check exact.score > prefix.score
    check exact.score > longer.score

  test "camel humps and hits positions":
    let cmpMatch = fuzzyMatch("cmp", "compileToWasm")
    check cmpMatch.ok
    check cmpMatch.hits == @[0, 2, 3]

    let ctwMatch = fuzzyMatch("cTW", "compileToWasm")
    check ctwMatch.ok
    check ctwMatch.hits == @[0, 7, 9]

    let sg = fuzzyMatch("sg", "StringGrid", strict = true)
    check sg.ok
    check sg.hits == @[0, 6]

    let lv = fuzzyMatch("lv", "ListView", strict = true)
    check lv.ok
    check lv.hits == @[0, 4]

  test "snake_case and separator word starts":
    let snake = fuzzyMatch("fb", "foo_bar")
    check snake.ok
    check snake.hits == @[0, 4]

    let kebab = fuzzyMatch("fb", "foo-bar")
    check kebab.ok
    check kebab.hits == @[0, 4]

    let camel = fuzzyMatch("fb", "fooBar")
    check camel.ok
    check camel.hits == @[0, 3]

  test "uppercase pattern letters require exact case":
    check not fuzzyMatch("CTW", "compileToWasm").ok
    check fuzzyMatch("ctw", "compileToWasm").ok
    check fuzzyMatch("cTW", "compileToWasm").ok
    check fuzzyMatch("SG", "StringGrid", strict = true).ok
    check not fuzzyMatch("sG", "Stringgrid", strict = true).ok

  test "strict vs non-strict matching":
    check not fuzzyMatch("cb", "ScrollBar", strict = true).ok
    check fuzzyMatch("cb", "ScrollBar", strict = false).ok
    check fuzzyMatch("cb", "CheckBox", strict = true).ok
    check fuzzyMatch("cb", "ComboBox", strict = true).ok
    check not fuzzyMatch("ug", "ButtonGroup", strict = true).ok
    check fuzzyMatch("ug", "ButtonGroup", strict = false).ok
    check fuzzyMatch("btg", "ButtonGroup", strict = false).ok
    check not fuzzyMatch("btg", "ButtonGroup", strict = true).ok

  test "score ordering prefers contiguous runs and word starts":
    let contiguous = fuzzyMatch("but", "Button")
    let hump = fuzzyMatch("bg", "ButtonGroup")
    let scattered = fuzzyMatch("bg", "BigTag", strict = false)
    check contiguous.ok and hump.ok and scattered.ok
    check contiguous.score > scattered.score
    check hump.score > scattered.score

  test "pathMatch prefers filename and handles folder patterns":
    let fileHit = pathMatch("main", "src/ide/main.nim")
    let dirHit = pathMatch("src", "src/ide/main.nim")
    check fileHit.ok
    check dirHit.ok
    check fileHit.hits == @[8, 9, 10, 11]
    check fileHit.score > dirHit.score

    let withSlash = pathMatch("ws/ma", "workspace/main.nim")
    check withSlash.ok
    check withSlash.hits == @[0, 4, 10, 11]

    let missing = pathMatch("ws/zz", "workspace/main.nim")
    check not missing.ok

  test "pathMatch case-insensitive fallback, backslashes and acronym word starts":
    check pathMatch("Main", "src/main.nim").ok
    check pathMatch("IdeForm", "src/ide/ideform.nim").ok
    check pathMatch("ide\\idef", "src/ide/ideform.nim").ok
    check fuzzyMatch("HS", "HTTPServer", strict = true).ok

  test "zero-alloc score helpers match fuzzyMatch and pathMatch scores":
    let patterns = ["", "   ", "but", "But", "cTW", "CTW", "a b", "a*b", "ws/ma",
                    "ws\\ma", "  /  ", "a / ", " / b", "IDE/FORM", "zz"]
    let cands = ["Button", "compileToWasm", "workspace/main.nim", "src/ide/ideform.nim",
                 "a/b", "abc", ""]
    for p in patterns:
      for c in cands:
        let fm = fuzzyMatch(p, c)
        let fs = fuzzyScore(p, c)
        check fs.ok == fm.ok and fs.score == fm.score
        let fml = fuzzyMatch(p.toLowerAscii, c)
        let fsl = fuzzyScoreLower(p, c)
        check fsl.ok == fml.ok and fsl.score == fml.score
        let pm = pathMatch(p, c)
        let ps = pathScore(p, c)
        check ps.ok == pm.ok and ps.score == pm.score
