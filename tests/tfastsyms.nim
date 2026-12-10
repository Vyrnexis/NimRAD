import std/unittest
import ide/fastsyms

proc find(fs: FileSyms, name: string, kind: FastSymKind): FastSym =
  for s in fs.syms:
    if s.name == name and s.kind == kind: return s
  raise newException(KeyError, "no " & $kind & " " & name)

proc has(fs: FileSyms, name: string): bool =
  for s in fs.syms:
    if s.name == name: return true

proc names(fs: FileSyms, kind: FastSymKind): seq[string] =
  for s in fs.syms:
    if s.kind == kind: result.add s.name

proc names(ss: seq[FastSym]): seq[string] =
  for s in ss: result.add s.name

suite "routines":
  test "single-line headers of every kind":
    let fs = extractNimSyms("proc a*() = discard\nfunc b(x: int): int = x\nmethod c(s: Foo) = discard\n" &
                            "iterator d(): int =\n  yield 1\ntemplate e() = discard\nmacro f() = discard\n" &
                            "converter g(x: int): string = $x\nproc `+`*(a, b: V): V = a\n")
    check fs.names(fskProc) == @["a", "+"]
    check fs.names(fskFunc) == @["b"]
    check fs.names(fskMethod) == @["c"]
    check fs.names(fskIterator) == @["d"]
    check fs.names(fskTemplate) == @["e"]
    check fs.names(fskMacro) == @["f"]
    check fs.names(fskConverter) == @["g"]
    let a = fs.find("a", fskProc)
    check a.exported and a.line == 0 and a.col == 5 and a.endLine == 0
    check a.scopeFrom == 0 and a.scopeTo == high(int)
    check a.norm == "a" and a.signature == "proc a*()"
    check not fs.find("b", fskFunc).exported
    check fs.find("d", fskIterator).line == 3 and fs.find("d", fskIterator).endLine == 4
    check fs.find("+", fskProc).exported and fs.find("+", fskProc).receiver == "V"

  test "multi-line header, pragmas and the signature up to =":
    let src = "proc place*(name: string,\n            count = 2,\n            w: float): seq[string]\n" &
              "    {.raises: [ValueError], tags: [].} =\n  result = @[]\n\nproc next() = discard\n"
    let fs = extractNimSyms(src)
    let p = fs.find("place", fskProc)
    check p.line == 0 and p.endLine == 4
    check p.signature == "proc place*(name: string, count = 2, w: float): seq[string] {.raises: [ValueError], tags: [].}"
    check paramsPart(p.signature) == "(name: string, count = 2, w: float): seq[string]"
    check fs.find("next", fskProc).line == 6

  test "doc comments right after the declaration":
    let src = "proc a*(x: int): int =\n  ## Doubles x.\n  ## Second line.\n  x * 2\n\n" &
              "proc b() = ## trailing doc\n  discard\n\nproc c() = discard\n## not c's doc\nproc d() = discard\n"
    let fs = extractNimSyms(src)
    check fs.find("a", fskProc).doc == "Doubles x.\nSecond line."
    check fs.find("b", fskProc).doc == "trailing doc"
    check fs.find("c", fskProc).doc == ""
    check fs.find("d", fskProc).doc == ""

  test "UFCS receiver":
    let src = "proc summary*(o: var Order): string = \"\"\n" &
              "proc total(o: Order): int = 0\n" &
              "proc show(b: ref Button) = discard\n" &
              "proc sum(xs: seq[int]): int = 0\n" &
              "proc join(a: openArray[string]): string = \"\"\n" &
              "proc ptrIt(p: ptr Node, n: int) = discard\n" &
              "proc sink2(x: sink Foo[int]) = discard\n" &
              "proc generic[T](x: T): T = x\n" &
              "proc noParams() = discard\n" &
              "proc multi(a, b: Vec; c: int) = discard\n"
    let fs = extractNimSyms(src)
    check fs.find("summary", fskProc).receiver == "Order"
    check fs.find("total", fskProc).receiver == "Order"
    check fs.find("show", fskProc).receiver == "Button"
    check fs.find("sum", fskProc).receiver == "seq"
    check fs.find("join", fskProc).receiver == "openArray"
    check fs.find("ptrIt", fskProc).receiver == "Node"
    check fs.find("sink2", fskProc).receiver == "Foo"
    check fs.find("generic", fskProc).receiver == ""
    check fs.find("noParams", fskProc).receiver == ""
    check fs.find("multi", fskProc).receiver == "Vec"

  test "paramsPart and typeDetail":
    check paramsPart("proc foo*(a: int, b = 2): string") == "(a: int, b = 2): string"
    check paramsPart("proc foo*(a: int; b = 2): string {.inline.} = # c") == "(a: int; b = 2): string"
    check paramsPart("func f(x: int): int # trailing") == "(x: int): int"
    check paramsPart("proc f(s = \"a # b\")") == "(s = \"a # b\")"
    check paramsPart("proc f*[T: SomeInteger](x: T): T {.inline.}") == "(x: T): T"
    check paramsPart("iterator it: int") == ": int"
    check paramsPart("proc `==`*(a, b: V): bool") == "(a, b: V): bool"
    check paramsPart("proc f()") == "()"
    let fs = extractNimSyms("type\n  O = object\n    n: int\n  E = enum\n    x\n  R = ref object\n  T = distinct int\n" &
                            "proc go*(a: O): int = 0\nlet v: O\n")
    check typeDetail(fs.find("go", fskProc)) == "(a: O): int"
    check typeDetail(fs.find("n", fskField)) == "int"
    check typeDetail(fs.find("v", fskLet)) == "O"
    check typeDetail(fs.find("O", fskObject)) == "object"
    check typeDetail(fs.find("E", fskEnum)) == "enum"
    check typeDetail(fs.find("T", fskType)) == "type"
    check typeDetail(fs.find("x", fskEnumMember)) == "E"
    check typeDetail(fs.find("a", fskParam)) == "O"

suite "scopes":
  const src = "proc a(x: int, y = 2, z = Foo()) =\n  let loc = x\n  var other: string\n" &
              "  const K = 3\n\nproc b(w: float) =\n  let loc = 1.0\n\nlet top = 5\n"

  test "parameters and locals are scoped to their routine":
    let fs = extractNimSyms(src)
    let a = fs.find("a", fskProc)
    check a.scopeTo == high(int)
    for n in ["x", "y", "z"]:
      let p = fs.find(n, fskParam)
      check p.scopeFrom == 0 and p.scopeTo == 4 and p.container == "a"
    check fs.find("y", fskParam).fieldType == "int"
    check fs.find("z", fskParam).fieldType == "Foo"
    check fs.find("x", fskParam).fieldType == "int"
    for (n, k) in [("loc", fskLet), ("other", fskVar), ("K", fskConst)]:
      var found = false
      for s in fs.syms:
        if s.name == n and s.kind == k and s.container == "a":
          found = true
          check s.scopeFrom == 0 and s.scopeTo == 4
      check found
    let w = fs.find("w", fskParam)
    check w.scopeFrom == 5 and w.scopeTo == 7 and w.container == "b"
    let top = fs.find("top", fskLet)
    check top.scopeFrom == 0 and top.scopeTo == high(int) and top.container == ""

  test "locals of one routine do not leak into the next":
    let fs = extractNimSyms(src)
    var locs: seq[FastSym]
    for s in fs.syms:
      if s.name == "loc": locs.add s
    check locs.len == 2
    check locs[0].container == "a" and locs[0].scopeTo == 4
    check locs[1].container == "b" and locs[1].scopeFrom == 5 and locs[1].scopeTo == 7
    check locs[0].fieldType == "" and locs[1].fieldType == "float"
    check fs.find("other", fskVar).scopeTo < 5

  test "let / var / const: sections, lines and several names":
    let fs = extractNimSyms("const\n  A* = 1\n  B = \"x\"\n  C = [\n    1,\n    2]\nlet c, d = 2\n" &
                            "var\n  e: int\n  f*, g: seq[string] = @[]\nvar h* = 3\nlet (p, q) = foo()\n")
    check fs.names(fskConst) == @["A", "B", "C"]
    check fs.names(fskLet) == @["c", "d", "p", "q"]
    check fs.names(fskVar) == @["e", "f", "g", "h"]
    check fs.find("A", fskConst).exported and not fs.find("B", fskConst).exported
    check fs.find("A", fskConst).fieldType == "int" and fs.find("B", fskConst).fieldType == "string"
    check fs.find("C", fskConst).line == 3 and fs.find("C", fskConst).endLine == 5
    check fs.find("e", fskVar).fieldType == "int"
    check fs.find("f", fskVar).exported and fs.find("f", fskVar).fieldType == "seq[string]"
    check fs.find("g", fskVar).fieldType == "seq[string]" and fs.find("g", fskVar).line == 9
    check fs.find("h", fskVar).fieldType == "int" and fs.find("h", fskVar).col == 4
    check fs.find("c", fskLet).fieldType == "int"

  test "constructor types are inferred":
    let fs = extractNimSyms("let a = newButton()\nvar b = Foo(x: 1)\nlet c = newSeq[int](3)\n" &
                            "let d = initTable[string, int]()\nlet e = foo.Bar(1)\nlet f = compute(1)\n" &
                            "let g = Foo(1).bar\nlet h = \"s\"\nlet i = 1.5\nlet j = true\n")
    check fs.find("a", fskLet).fieldType == "Button"
    check fs.find("b", fskVar).fieldType == "Foo"
    check fs.find("c", fskLet).fieldType == "seq"
    check fs.find("d", fskLet).fieldType == "Table"
    check fs.find("e", fskLet).fieldType == "Bar"
    check fs.find("f", fskLet).fieldType == ""
    check fs.find("g", fskLet).fieldType == ""
    check fs.find("h", fskLet).fieldType == "string"
    check fs.find("i", fskLet).fieldType == "float"
    check fs.find("j", fskLet).fieldType == "bool"

  test "nested routine and doc after a variable":
    let fs = extractNimSyms("proc outer() =\n  proc inner(q: int) = discard\n  let v = 1 ## the v\n\nlet z = 2\n")
    let inner = fs.find("inner", fskProc)
    check inner.container == "outer" and inner.scopeTo == 3
    check fs.find("q", fskParam).container == "inner"
    check fs.find("v", fskLet).doc == "the v"
    check fs.find("z", fskLet).scopeTo == high(int)

suite "types":
  test "object, ref object of Base, aliases":
    let fs = extractNimSyms("type\n  Order* = object\n    id*: int\n    name, label: string\n" &
                            "  Base = ref object of RootObj\n    x: int\n  Button* = ref object of Base\n    cap: string\n" &
                            "  Id = distinct int\n  P = ptr Foo\n  Al = Table[string, int]\n  Gen[T] = object\n    v: T\n" &
                            "type One = object\n  y: int\n")
    check fs.names(fskObject) == @["Order", "Base", "Button", "Gen", "One"]
    check fs.find("Order", fskObject).exported
    check fs.find("Order", fskObject).baseType == ""
    check fs.find("Base", fskObject).baseType == "RootObj"
    check fs.find("Button", fskObject).baseType == "Base"
    check fs.find("Button", fskObject).signature == "Button* = ref object of Base"
    check fs.find("Id", fskType).baseType == "int"
    check fs.find("P", fskType).baseType == "Foo"
    check fs.find("Al", fskType).baseType == "Table"
    check fs.find("Order", fskObject).endLine == 3
    check fs.find("One", fskObject).line == 13
    check fs.find("y", fskField).container == "One"

  test "object fields with their types":
    let fs = extractNimSyms("type\n  Order = object\n    id*: int\n    name, label: string\n    items: seq[Item]\n" &
                            "    cb: proc (a, b: int): bool\n    tags: Table[string,\n      int]\n    n: int ## the count\n")
    check fs.names(fskField) == @["id", "name", "label", "items", "cb", "tags", "n"]
    let id = fs.find("id", fskField)
    check id.exported and id.fieldType == "int" and id.container == "Order" and id.line == 2 and id.col == 4
    check fs.find("name", fskField).fieldType == "string" and fs.find("label", fskField).fieldType == "string"
    check fs.find("items", fskField).fieldType == "seq[Item]"
    check fs.find("cb", fskField).fieldType == "proc (a, b: int): bool"
    check fs.find("tags", fskField).fieldType == "Table[string, int]"
    check fs.find("n", fskField).doc == "the count"
    check fs.find("id", fskField).signature == "id*: int"

  test "variant fields":
    let fs = extractNimSyms("type\n  Kind = enum a, b\n  Node = object\n    pos: int\n    case kind: Kind\n" &
                            "    of a:\n      left: int\n    of b: right: string\n    else:\n      other: float\n")
    check fs.names(fskField) == @["pos", "kind", "left", "right", "other"]
    check fs.find("kind", fskField).fieldType == "Kind"
    check fs.find("right", fskField).fieldType == "string"
    check fs.find("other", fskField).container == "Node"
    check fs.names(fskEnumMember) == @["a", "b"]

  test "enum members":
    let fs = extractNimSyms("type\n  Color* = enum ## colours\n    red, green = 2, blue\n    cyan ## the cyan\n" &
                            "  Mode = enum\n    mOne = \"one\", mTwo\n  Pure {.pure.} = enum\n    p1,\n    p2\n")
    check fs.names(fskEnumMember) == @["red", "green", "blue", "cyan", "mOne", "mTwo", "p1", "p2"]
    check fs.find("red", fskEnumMember).container == "Color"
    check fs.find("mTwo", fskEnumMember).container == "Mode"
    check fs.find("p2", fskEnumMember).container == "Pure"
    check fs.find("Color", fskEnum).exported and fs.find("Color", fskEnum).doc == "colours"
    check fs.find("cyan", fskEnumMember).doc == "the cyan"
    check fs.find("green", fskEnumMember).signature == "green = 2"
    check fs.find("Pure", fskEnum).endLine == 8

  test "doc comment of a type and of its fields":
    let fs = extractNimSyms("type\n  Foo = object\n    ## A foo.\n    x: int\n      ## the x\n    y: int\n")
    check fs.find("Foo", fskObject).doc == "A foo."
    check fs.find("x", fskField).doc == "the x"
    check fs.find("y", fskField).doc == ""

  test "imports and exports":
    let fs = extractNimSyms("import std/[os, strutils], nimvcl\nfrom std/tables import Table\nimport a,\n  b\n" &
                            "include inc/x\nexport foo, bar\nproc p() = discard\n")
    check fs.imports == @["std/os", "std/strutils", "nimvcl", "std/tables", "a", "b", "inc/x"]
    check fs.exports == @["foo", "bar"]

suite "lexer awareness":
  test "comments and strings never declare":
    let fs = extractNimSyms("# proc no1() = discard\nlet s = \"\"\"\nproc no2() = discard\ntype No3 = object\nvar no4 = 1\n\"\"\"\n" &
                            "#[ proc no5() = discard\ntype No6 = object ]#\nlet t = \"proc no7() = discard\"\n" &
                            "## proc no8()\nproc yes() =\n  let msg = \"let no9 = 1\" # var no10 = 2\n  discard msg\n")
    for n in ["no1", "no2", "No3", "no4", "no5", "No6", "no7", "no8", "no9", "no10"]:
      check not fs.has(n)
    check fs.has("yes") and fs.has("s") and fs.has("t") and fs.has("msg")
    check fs.find("yes", fskProc).endLine == 12

  test "strings with brackets and a doc block do not break the header":
    let fs = extractNimSyms("proc a(x = \"(\", y: int) = discard\nproc b(z = ')') = discard\n##[ proc no() ]##\nproc c() = discard\n")
    check fs.find("y", fskParam).fieldType == "int"
    check fs.find("z", fskParam).fieldType == "char"
    check fs.has("c") and not fs.has("no")
    check fs.find("c", fskProc).line == 3

  test "unbalanced brackets while typing keep the next declarations":
    let fs = extractNimSyms("proc a() =\n  foo(\nproc b() = discard\ntype T = object\n  x: int\n")
    check fs.has("a") and fs.has("b") and fs.has("T") and fs.has("x")

  test "crlf, empty text, garbage":
    check extractNimSyms("").syms.len == 0
    let fs = extractNimSyms("proc a() = discard\r\nlet b = 1\r\n")
    check fs.has("a") and fs.has("b")
    discard extractNimSyms("proc\ntype\nlet\nvar (\nproc (x\n  `\n\"\nobject of\n")

  test "unary defaults without spaces and blank-line scope end":
    let fs = extractNimSyms("proc f(y: int=-2, s: seq[int]=@[]) =\n  let localVal = 1\n  \n\nproc g() = discard\n")
    check fs.find("y", fskParam).fieldType == "int"
    check fs.find("s", fskParam).fieldType == "seq[int]"
    # blank lines before next top-level proc stay in f's scope, while g's line is outside
    check fs.find("y", fskParam).scopeTo == 3
    check fs.find("localVal", fskLet).scopeTo == 3
    # routine at EOF extends scope to high(int) - 1 (not TopScope)
    let eofFs = extractNimSyms("proc tail(counter: int) =\n  let countMore = 1\n  \n")
    check eofFs.find("counter", fskParam).scopeTo == high(int) - 1
    check eofFs.find("countMore", fskLet).scopeTo == high(int) - 1

suite "resolveReceiverType":
  const src = "type Order = object\n  x: int\n\nlet global = newButton()\nvar cnt: int\n\n" &
              "proc sum(o: var Order, xs: seq[int]): Order =\n  let b = newButton()\n  let lit = Order(x: 1)\n" &
              "  var explicit: ref Order\n  result.x = 1\n  discard o\n\nproc other(): string =\n  discard global\n  result = \"\"\n" &
              "proc none() = discard\n"

  test "parameters, constructor, literal and explicit locals":
    let fs = extractNimSyms(src)
    check resolveReceiverType(fs, "o", 11) == "Order"
    check resolveReceiverType(fs, "xs", 11) == "seq"
    check resolveReceiverType(fs, "b", 11) == "Button"
    check resolveReceiverType(fs, "lit", 11) == "Order"
    check resolveReceiverType(fs, "explicit", 11) == "Order"
    check resolveReceiverType(fs, "O", 11) == ""           # the first letter counts
    check resolveReceiverType(fs, "Explicit", 11) == ""
    check resolveReceiverType(fs, "ex_plicit", 11) == "Order"

  test "result gives the return type, only inside the routine":
    let fs = extractNimSyms(src)
    check resolveReceiverType(fs, "result", 10) == "Order"
    check resolveReceiverType(fs, "result", 15) == "string"
    check resolveReceiverType(fs, "result", 16) == ""

  test "top-level variables and scope":
    let fs = extractNimSyms(src)
    check resolveReceiverType(fs, "global", 14) == "Button"
    check resolveReceiverType(fs, "cnt", 14) == "int"
    check resolveReceiverType(fs, "b", 14) == ""            # a local of sum, not visible here
    check resolveReceiverType(fs, "o", 14) == ""
    check resolveReceiverType(fs, "nothing", 3) == ""

  test "local shadows a top-level, nearest declaration wins":
    let fs = extractNimSyms("let v = Foo()\nproc a() =\n  let v = Bar()\n  discard v\n  let v2 = 1\n" &
                            "proc b() =\n  let w = Foo()\n  let w = Baz()\n  discard w\n")
    check resolveReceiverType(fs, "v", 0) == "Foo"
    check resolveReceiverType(fs, "v", 3) == "Bar"
    check resolveReceiverType(fs, "w", 6) == "Foo"
    check resolveReceiverType(fs, "w", 8) == "Baz"

  test "exported variables of other files":
    let a = extractNimSyms("let hidden = Foo()\nlet shown* = Bar()\n")
    let me = extractNimSyms("proc p() = discard\n")
    check resolveReceiverType(me, "shown", 0, [a]) == "Bar"
    check resolveReceiverType(me, "hidden", 0, [a]) == ""

suite "membersOfType":
  const base = "type\n  Root = object of RootObj\n    id: int\n  Order = object of Root\n    total*: float\n" &
               "    items: seq[int]\n  Other = object\n    name: string\n"
  const ops = "proc summary*(o: var Order): string = \"\"\nproc size(o: Order): int = 0\nproc rootOp(r: Root) = discard\n" &
              "proc unrelated(x: Other) = discard\nproc local() =\n  proc inner(o: Order) = discard\n  discard\n"

  test "own fields, inherited fields and UFCS procs":
    let f = extractNimSyms(base & ops)
    let m = membersOfType("Order", [f])
    check m.names.len == 6
    check "total" in m.names and "items" in m.names and "id" in m.names
    check "summary" in m.names and "size" in m.names and "rootOp" in m.names
    check "unrelated" notin m.names and "name" notin m.names
    check "inner" notin m.names                              # nested routines are not visible
    let r = membersOfType("Root", [f])
    check r.names == @["id", "rootOp"]

  test "routines of other files and style-insensitive names":
    let f = extractNimSyms(base)
    let g = extractNimSyms(ops)
    let m = membersOfType("Or_der", [f, g])
    check "total" in m.names and "summary" in m.names and "id" in m.names
    check membersOfType("Nope", [f, g]).len == 0
    check membersOfType("", [f]).len == 0

  test "a cycle in baseType ends":
    let f = extractNimSyms("type\n  A = object of B\n    a1: int\n  B = object of A\n    b1: int\n" &
                           "  C = object of C\n    c1: int\nproc pa(x: A) = discard\nproc pb(x: B) = discard\n")
    let m = membersOfType("A", [f])
    check m.names == @["a1", "b1", "pa", "pb"]
    check membersOfType("C", [f]).names == @["c1"]

  test "the chain stops at depth 8":
    var src = "type\n"
    for k in 0 .. 11:
      src.add "  T" & $k & " = object of T" & $(k + 1) & "\n    f" & $k & ": int\n"
    src.add "  T12 = object\n    f12: int\n"
    let f = extractNimSyms(src)
    let m = membersOfType("T0", [f])
    check "f0" in m.names and "f8" in m.names
    check "f9" notin m.names and "f12" notin m.names

  test "end to end: resolve then list members":
    let f = extractNimSyms(base & ops & "proc use() =\n  var o: Order\n  discard o\n")
    let t = resolveReceiverType(f, "o", f.syms[^1].line, [f])
    check t == "Order"
    check "summary" in membersOfType(t, [f]).names
