import std/[unittest, strutils, sequtils, algorithm]
import ide/[codeinsight, nimsource, fastsyms]

proc texts(c: seq[Candidate]): seq[string] = c.mapIt(it.text)
proc texts(c: seq[Signature]): seq[string] = c.mapIt(it.text)

let comps = @[
  ComponentInfo(name: "Form1", isForm: true, members: @[("caption", "string"), ("onShow", "NotifyEvent")]),
  ComponentInfo(name: "Button1", members: @[("caption", "string"), ("onClick", "NotifyEvent"), ("width", "float32")]),
  ComponentInfo(name: "Label1", members: @[("caption", "string")])]

suite "words":
  test "prefix, dot and qualifier":
    let w = wordBefore("  self.cap", 10)
    check (w.start, w.prefix, w.dotted, w.qualifier) == (7, "cap", true, "self")
    let e = wordBefore("x = Button1.", 12)
    check (e.prefix, e.dotted, e.qualifier) == ("", true, "Button1")
    let p = wordBefore("foo(ab", 6)
    check (p.start, p.prefix, p.dotted) == (4, "ab", false)
    check wordBefore("", 0).prefix == ""
    check wordBefore("abc", 99).prefix == "abc"

  test "matching ignores case and underscores":
    check "fooBar".startsWithStyle("foo_b")
    check "fooBar".startsWithStyle("FOOB")
    check "Foo".startsWithStyle("fo")
    check "Foo".startsWithStyle("fx") == false

suite "candidates":
  test "members of self and of a component":
    let s = candidatesFor("", wordBefore("self.", 5), comps)
    check "Button1" in s.texts and "Label1" in s.texts and "caption" in s.texts
    check "Form1" notin s.texts
    let b = candidatesFor("", wordBefore("Button1.on", 10), comps)
    check b.texts == @["onClick"]
    check b[0].detail == "NotifyEvent"
    check candidatesFor("", wordBefore("Button_1.cap", 12), comps).texts == @["caption"]

  test "plain word: unit identifiers, components, symbols, keywords; best kind first":
    let src = "proc doWork() =\n  discard\n# dowork in a comment\nlet doneFlag = \"dosomething\"\n"
    let c = candidatesFor(src, wordBefore("do", 2), comps)
    check c.texts[0] == "do"                # the prefix itself (a keyword) first
    check c.texts[1 .. 2] == @["doWork", "doneFlag"] or c.texts[1 .. 2] == @["doneFlag", "doWork"]
    check "dosomething" notin c.texts
    check c.allIt(it.text.toLowerAscii.startsWith("do"))
    let rest = c.filterIt(it.text != "do")   # the keyword `do` is the prefix itself, first
    check rest.mapIt(ord(it.kind)).isSorted(system.cmp[int])
    let k = candidatesFor("", wordBefore("whi", 3), comps)
    check "while" in k.texts and k[0].kind in {ckSymbol, ckKeyword}

  test "a lower-case prefix finds a capitalised name, the same case first":
    let c = candidatesFor("let button = 1\n", wordBefore("butt", 4), comps)
    check "Button1" in c.texts
    let l = candidatesFor("", wordBefore("Lab", 3), comps)
    check l[0].text == "Label1" and l[0].kind == ckComponent
    check "Label" in l.texts                # nimvcl symbol, behind the component

  test "an identifier is offered once, the shorter first":
    let src = "let foo_bar = 1\nlet fooBar = 2\nlet foobarbaz = 3\n"
    check candidatesFor(src, wordBefore("foo", 3), @[]).texts[0 .. 1] == @["foo_bar", "foobarbaz"]

  test "a name that is the whole word is kept and comes first":
    let src = "let Button10 = 1\n"
    let c = candidatesFor(src, wordBefore("Button1", 7), comps)
    check c.texts[0] == "Button1" and "Button10" in c.texts
    let k = candidatesFor("", wordBefore("button_1", 8), comps)   # same identifier, other spelling
    check k.texts[0] == "Button1"
    check candidatesFor("", wordBefore("Label1", 6), comps).texts == @["Label1"]

  test "the pool is built once and ranked by any prefix":
    let src = "proc doWork() =\n  discard\nlet doneFlag = 1\n"
    let pool = candidatePool(src, wordBefore("d", 1), comps)
    for p in ["d", "do", "doW", "done", "zzqx", ""]:
      check rank(pool, p) == candidatesFor(src, wordBefore(p, p.len), comps)
    let m = candidatePool("", wordBefore("Button1.", 8), comps)
    check rank(m, "on").texts == @["onClick"]
    check rank(m, "w").texts == @["width"]

  test "the form's own name works like self":
    let f = candidatesFor("", wordBefore("Form1.", 6), comps)
    check "Button1" in f.texts and "Label1" in f.texts and "caption" in f.texts and "onShow" in f.texts
    check f.texts == candidatesFor("", wordBefore("self.", 5), comps).texts
    check candidatesFor("", wordBefore("Form_1.on", 9), comps).texts == @["onShow"]

  test "language server items: local names win, ranked after components":
    let local = @[Candidate(text: "Button1", kind: ckComponent), Candidate(text: "doWork", kind: ckUnit)]
    let lsp = @[Candidate(text: "Button_1", kind: ckLsp, detail: "lsp"),
                Candidate(text: "button1", kind: ckLsp),
                Candidate(text: "doWork", kind: ckLsp),
                Candidate(text: "doThings", kind: ckLsp, detail: "proc"),
                Candidate(text: "do_things", kind: ckLsp),
                Candidate(text: "", kind: ckLsp)]
    let m = mergeLspCandidates(local, lsp)
    check m.texts == @["Button1", "doWork", "button1", "doThings"]
    check m[0].kind == ckComponent and m[3].kind == ckLsp and m[3].detail == "proc"
    check ord(ckComponent) < ord(ckLsp) and ord(ckLsp) < ord(ckSymbol)
    let r = rank(mergeLspCandidates(@[Candidate(text: "doWork", kind: ckUnit),
                                      Candidate(text: "do", kind: ckKeyword),
                                      Candidate(text: "doSymbol", kind: ckSymbol)],
                                    @[Candidate(text: "doLsp", kind: ckLsp)]), "do")
    check r.texts == @["do", "doWork", "doLsp", "doSymbol"]

  test "nothing matches":
    check candidatesFor("let a = 1", wordBefore("zzqx", 4), comps).len == 0

  test "unit identifiers skip comments, strings and keywords":
    check unitIdents("let a = \"b\" # c\nproc d() = discard\n") == @["a", "d"]

suite "fast symbols (W2.1)":
  let shapes = """
type
  Shape* = ref object of RootObj
    name*: string
  Circle* = ref object of Shape
    radius*: float

proc area*(c: Circle): float = 3.14 * c.radius * c.radius
proc describe*(s: Shape, prefix: string; width = 10): string = prefix & s.name
proc hidden(c: Circle) = discard
"""
  let other = extractNimSyms(shapes)

  test "camel humps follow the prefix matches":
    let pool = @[Candidate(text: "button1Click", kind: ckUnit),
                 Candidate(text: "btnCancel", kind: ckUnit),
                 Candidate(text: "btnCount", kind: ckSymbol),
                 Candidate(text: "stringGrid", kind: ckUnit),
                 Candidate(text: "bitClear", kind: ckUnit)]
    let r = rank(pool, "btnC")
    check r.texts == @["btnCancel", "btnCount", "button1Click"]   # prefix matches first
    check rank(pool, "sG").texts == @["stringGrid"]
    check rank(pool, "bc").texts.len == 0                        # lower case: prefix only
    let c = candidatesFor("proc button1Click() = discard\n", wordBefore("btnC", 4), comps)
    check "button1Click" in c.texts

  test "locals of one routine do not leak into another":
    let src = "proc a(alphaParam: int) =\n  let alphaLocal = 1\n  echo alphaLocal\n" &
              "proc b() =\n  let betaLocal = 2\n  echo betaLocal\n"
    let inA = rank(candidatePoolAt(src, 2, wordBefore("al", 2), @[]), "al")
    check "alphaLocal" in inA.texts and "alphaParam" in inA.texts
    check inA.anyIt(it.text == "alphaParam" and it.detail == "int")
    let inB = rank(candidatePoolAt(src, 5, wordBefore("al", 2), @[]), "al")
    check "alphaLocal" notin inB.texts and "alphaParam" notin inB.texts
    check "betaLocal" in rank(candidatePoolAt(src, 5, wordBefore("be", 2), @[]), "be").texts
    let early = rank(candidatePoolAt(src, 3, wordBefore("be", 2), @[]), "be")
    check "betaLocal" notin early.texts                         # not declared yet

  test "obj. offers fields, inherited fields and UFCS routines across units":
    let src = "proc run() =\n  let c = Circle()\n  c.\n"
    let pool = candidatePoolAt(src, 2, wordBefore("  c.", 4), @[], [other])
    let t = rank(pool, "").texts
    check "radius" in t and "name" in t and "area" in t and "describe" in t
    check "run" notin t
    check pool.anyIt(it.text == "area" and it.detail == "(c: Circle): float" and it.kind == ckMember)
    check pool.anyIt(it.text == "radius" and it.detail == "float")
    check rank(pool, "ra").texts == @["radius"]

  test "plain words: the unit's declarations with types, other units' exports":
    let src = "let counter: int = 0\nproc run() =\n  discard\n"
    let pool = candidatePoolAt(src, 2, wordBefore("", 0), comps, [other])
    check pool.anyIt(it.text == "counter" and it.detail == "int")
    let t = pool.texts
    check "Circle" in t and "area" in t and "hidden" notin t and "Button1" in t
    check "while" in t

  test "signatures across units":
    let s = signaturesOfAt("proc area(x: int): int = x\n", "area", [other])
    check s.texts == @["proc area(x: int): int", "proc area(c: Circle): float"]
    let d = signaturesOfAt("", "describe", [other])
    check d.len == 1 and d[0].params == @["s: Shape", "prefix: string", "width = 10"]
    check signaturesOfAt("", "hidden", [other]).len == 0          # not exported
    check signaturesOfAt("proc add(a, b: int): int =\n  a + b\n", "add").texts ==
      @["proc add(a, b: int): int"]                                # one, not twice

  test "definitions without a server":
    let src = "proc run(count: int) =\n  let c = Circle()\n  echo c.radius, count\n  echo area(c)\nproc mine() = discard\n"
    let cur = extractNimSyms(src)
    let files = @[("/p/shapes.nim", other)]
    var d = findLocalDefinition("/p/main.nim", cur, "count", 2, "", files)
    check d == (true, "/p/main.nim", 0, 9)
    d = findLocalDefinition("/p/main.nim", cur, "radius", 2, "c", files)
    check d.found and d.file == "/p/shapes.nim" and d.line == 4
    d = findLocalDefinition("/p/main.nim", cur, "name", 2, "c", files)
    check d.found and d.file == "/p/shapes.nim" and d.line == 2        # inherited field
    d = findLocalDefinition("/p/main.nim", cur, "area", 3, "", files)
    check d.found and d.file == "/p/shapes.nim" and d.line == 6
    d = findLocalDefinition("/p/main.nim", cur, "mine", 3, "", files)
    check d == (true, "/p/main.nim", 4, 5)
    d = findLocalDefinition("/p/main.nim", cur, "describe", 3, "shapes", files)
    check d.found and d.line == 7
    check not findLocalDefinition("/p/main.nim", cur, "hidden", 3, "", files).found
    check not findLocalDefinition("/p/main.nim", cur, "count", 4, "", files).found   # other routine
    check not findLocalDefinition("/p/main.nim", cur, "", 0, "", files).found

suite "templates":
  let all = mergeTemplates(@[])

  test "built-ins are found by name and prefix":
    check all.exact("tryf") >= 0 and all.exact("nosuch") == -1 and all.exact("") == -1
    check all.matching("tr").mapIt(it.name) == @["try", "tryf"]
    check all.matching("fo").mapIt(it.name) == @["for", "fori"]

  test "user templates add and replace":
    let m = mergeTemplates(@[CodeTemplate(name: "proc", description: "mine", code: "proc x|"),
                             CodeTemplate(name: "log", description: "", code: "echo \"|\"")])
    check m[m.exact("proc")].description == "mine"
    check m.exact("log") >= 0
    check m.len == all.len + 1

  test "expansion: caret, indent of the line, indent unit":
    let t = all[all.exact("ife")]
    let e = t.expand("    ", "  ")
    check e.text == "if :\n      discard\n    else:\n      discard"
    check (e.caretLine, e.caretCol) == (0, 3)
    let tab = all[all.exact("try")].expand("\t", "\t")
    check tab.text == "try:\n\t\t\n\texcept CatchableError:\n\t\tdiscard"
    check (tab.caretLine, tab.caretCol) == (1, 2)
    let four = all[all.exact("proc")].expand("", "    ")
    check four.text == "proc () =\n    discard"
    check (four.caretLine, four.caretCol) == (0, 5)

  test "no marker: the caret goes to the end":
    let e = CodeTemplate(name: "x", code: "a\nb").expand("  ", "  ")
    check e.text == "a\n  b" and (e.caretLine, e.caretCol) == (1, 3)

  test "every built-in expands with exactly one caret mark":
    for t in all:
      check t.code.count(CaretMark) == 1
      check CaretMark notin t.expand("", "  ").text

suite "parameter lists":
  test "split at top-level commas and semicolons":
    check splitParams("a, b: int") == @["a", "b: int"]
    check splitParams("s: string; t: string") == @["s: string", "t: string"]
    check splitParams("x: seq[int], f: proc (a, b: int), t: (int, int) = (1, 2)") ==
      @["x: seq[int]", "f: proc (a, b: int)", "t: (int, int) = (1, 2)"]
    check splitParams("s = \"a, b; (c\", n = {1, 2}") == @["s = \"a, b; (c\"", "n = {1, 2}"]
    check splitParams("q = \"\\\", x\"") == @["q = \"\\\", x\""]
    check splitParams("").len == 0
    check splitParams(" a ,, b ") == @["a", "b"]

suite "parameter hints":
  test "the call at the caret":
    check callAt("foo(a, b", 8) == ("foo", 1)
    check callAt("foo(#[note, (]# a, b", 20) == ("foo", 1)
    check callAt("foo(##[a #[b]# ,]## a, b", 24) == ("foo", 1)
    check callAt("foo(a, #[ b, ", 13) == ("", 0)
    check callAt("foo(a, # b, ", 12) == ("", 0)
    check callAt("foo(\"a,b\", ", 11) == ("foo", 1)            # a comma in a string
    check callAt("foo(\"a\\\"b\", ", 12) == ("foo", 1)          # an escaped quote
    check callAt("echo '\"'; foo(a, ", 18) == ("foo", 1)
    check callAt("foo('(', '\\'', ", 15) == ("foo", 2)
    check callAt("foo(1'i32, ", 11) == ("foo", 1)
    check callAt("foo(r\"c:\\\", ", 12) == ("foo", 1)            # raw: the backslash is one
    check callAt("foo(\"\"\"a\"b, \"\"\", ", 18) == ("foo", 1)
    check callAt("foo(a) # bar(", 13).name == ""
    check callAt("foo(", 4) == ("foo", 0)
    check callAt("x.foo(bar(1, 2), ", 17) == ("foo", 1)
    check callAt("foo(bar(1, ", 11) == ("bar", 1)
    check callAt("foo(a) + 1", 10).name == ""
    check callAt("echo \"foo(a", 11).name == ""
    check callAt("if (a", 5).name == ""        # a keyword is not a call
    check callAt("a[1, 2", 6).name == ""

  test "signatures of the unit":
    let src = "proc add*(a, b: int): int =\n  a + b\nproc add(s: string; t: string) =\n  discard\n" &
              "proc long(\n    x: int,\n    y: seq[int]\n): bool =\n  true\n# proc add(z: int)\n"
    let a = signaturesOf(src, "add")
    check a.mapIt(it.text) == @["proc add(a, b: int): int", "proc add(s: string; t: string)"]
    check a[0].params == @["a", "b: int"]
    check signaturesOf(src, "long")[0].text == "proc long(x: int, y: seq[int]): bool"
    check signaturesOf(src, "nosuch").len == 0
    check signaturesOf("proc foo[T](x: T): T =\n  x\n", "foo")[0].text == "proc foo(x: T): T"

suite "auto-popup":
  test "inCommentOrString: code, comments, strings":
    check not inCommentOrString("let x = foo", 0, 11)
    check not inCommentOrString("", 0, 0)
    check not inCommentOrString("abc", 5, 1)                  # no such line
    check inCommentOrString("x = 1 # a comm", 0, 14)
    check inCommentOrString("## doc te", 0, 9)
    check not inCommentOrString("x = 1 # a comm", 0, 5)       # before the comment
    check inCommentOrString("echo \"hel", 0, 9)               # unterminated string
    check inCommentOrString("echo \"hello\"", 0, 8)          # inside a closed one
    check not inCommentOrString("echo \"hello\"", 0, 12)     # after the closing quote
    check not inCommentOrString("echo \"hello\".len", 0, 16)
    check inCommentOrString("echo r\"raw te", 0, 13)
    check inCommentOrString("echo \"\"", 0, 6)                # right after the opening quote
    check inCommentOrString("x #[ block co", 0, 13)
    check not inCommentOrString("x #[ block ]# fo", 0, 16)
    check inCommentOrString("x #[ block\nstill in it", 1, 8)
    check not inCommentOrString("x #[ block\nover ]# code", 1, 12)
    check inCommentOrString("#[ a\n#[ nested ]#\nstill", 2, 3)
    check inCommentOrString("let s = \"\"\"\ntriple quot", 1, 6)
    check not inCommentOrString("let s = \"\"\"\ndone\"\"\"\nfoo", 2, 3)
    check inCommentOrString("let s = \"\"\"abc", 0, 14)
    check not inCommentOrString("let s = \"\"\"abc\"\"\" & fo", 0, 21)
    check not inCommentOrString("# comment\nfoo", 1, 3)
    check not inCommentOrString("x = 'a'", 0, 7)
    check inCommentOrString("a\r\nb # c\r\n", 1, 5)          # CRLF

  test "autoCompleteTrigger: dot after an identifier opens at once":
    check autoCompleteTrigger("self.", 5, 2) == (true, true)
    check autoCompleteTrigger("  Form1.", 8, 2) == (true, true)
    check autoCompleteTrigger("x = Button1.", 12, 2) == (true, true)
    check autoCompleteTrigger("foo.", 4, 2) == (true, true)
    check autoCompleteTrigger("self.Button1.", 13, 2) == (true, true)
    check autoCompleteTrigger("x.", 2, 8) == (true, true)      # minChars does not matter
    check autoCompleteTrigger(".", 1, 2) == (false, false)
    check autoCompleteTrigger("foo(.", 5, 2) == (false, false)
    check autoCompleteTrigger("0..", 3, 2) == (false, false)
    check autoCompleteTrigger("a ..", 4, 2) == (false, false)
    check autoCompleteTrigger("1.", 2, 2) == (false, false)    # a number

  test "autoCompleteTrigger: a word of minChars opens after a pause":
    check autoCompleteTrigger("bu", 2, 2) == (true, false)
    check autoCompleteTrigger("b", 1, 2) == (false, false)
    check autoCompleteTrigger("b", 1, 1) == (true, false)
    check autoCompleteTrigger("self.ca", 7, 2) == (true, false)
    check autoCompleteTrigger("  foo(bar", 9, 3) == (true, false)
    check autoCompleteTrigger("  foo(ba", 8, 3) == (false, false)
    check autoCompleteTrigger("x = 12", 6, 2) == (false, false)   # a number
    check autoCompleteTrigger("x = 0xff", 8, 2) == (false, false)
    check autoCompleteTrigger("foo ", 4, 2) == (false, false)      # punctuation / blank
    check autoCompleteTrigger("foo(", 4, 2) == (false, false)
    check autoCompleteTrigger("foo,", 4, 2) == (false, false)
    check autoCompleteTrigger("", 0, 2) == (false, false)
    check autoCompleteTrigger("abc", 99, 2) == (true, false)       # col clamped
    check autoCompleteTrigger("abc", 0, 1) == (false, false)
    check autoCompleteTrigger("ab", 2, 0) == (true, false)         # minChars at least 1

suite "review regressions":
  test "locals and params stay visible when typing at end or start of routine body":
    let src1 = "proc foo(counter: int) =\n  let countMore = 1\n  echo countMore\n  "
    let pool1 = candidatePoolAt(src1, 3, Word(prefix: "cou", start: 2), @[])
    let names1 = rank(pool1, "cou").mapIt(it.text)
    check "counter" in names1
    check "countMore" in names1

    let src2 = "proc foo(counter: int) =\n  "
    let pool2 = candidatePoolAt(src2, 1, Word(prefix: "cou", start: 2), @[])
    let names2 = rank(pool2, "cou").mapIt(it.text)
    check "counter" in names2

  test "signaturesOfAt deduplicates routines with pragmas":
    let src = "proc bar*(a, b: int): bool {.discardable.} =\n  true\n"
    let sigs = signaturesOfAt(src, "bar")
    check sigs.len == 1

  test "findLocalDefinition does not jump to unrelated decl on unresolved qualifier":
    let src = "proc len*(s: string): int = 0\nproc test() =\n  discard unknownVar.len\n"
    let cur = extractNimSyms(src)
    let res = findLocalDefinition("a.nim", cur, "len", 2, "unknownVar", @[])
    check not res.found

