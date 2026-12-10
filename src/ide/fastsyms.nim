## A fast, scoped symbol extractor for Nim source: what a file declares, with
## the scopes the names are visible in, cheap enough to run on every edit.
##
## `extractNimSyms(src)` lexes the text with nimvcl's `nimlexer` (so comments
## and string literals never declare anything), joins statements that go over
## several lines (open brackets, a trailing comma) and walks them by
## indentation. It finds
## * routines (`proc`, `func`, `method`, `iterator`, `converter`, `template`,
##   `macro`) with their signature, `##` doc, end line and, for UFCS, the
##   `receiver` type (the base type of the first parameter);
## * their parameters and locals (`let` / `var` / `const`, a section or one
##   line), scoped to the routine (`scopeFrom .. scopeTo`);
## * `type` sections: objects (with their fields, variant `case` ones too),
##   enums (with their members), aliases, `ref` / `ptr` / `distinct` types;
## * `import` / `include` / `from` and `export` lists.
##
## The queries on top of it (`resolveReceiverType`, `membersOfType`,
## `typeDetail`, `paramsPart`) are what a completion list needs after
## `ident.`: the type of `ident` at a line, then its fields and the routines
## that take it as their first parameter. Pure Nim: no regular expressions and
## no widgets.

import std/[strutils, sets]
import nimvcl/controls/nimlexer
import ./nimsource

type
  FastSymKind* = enum
    fskProc, fskFunc, fskMethod, fskIterator, fskConverter, fskTemplate, fskMacro,
    fskType, fskObject, fskEnum, fskField, fskEnumMember,
    fskConst, fskLet, fskVar, fskParam

  FastSym* = object
    name*, norm*: string      ## `norm` is `styleKey(name)`: Nim's style-insensitive key
    kind*: FastSymKind
    line*, col*, endLine*: int ## 0-based line and byte column of the name; last line of the declaration
    scopeFrom*, scopeTo*: int  ## lines the name is visible in: `0 .. high(int)` at top level, a routine's lines for its parameters and locals
    signature*: string        ## a routine's header up to `=` (one line); the declaration of a field, variable, type
    doc*: string              ## the `##` lines right after the declaration
    exported*: bool           ## has the `*` marker
    container*, containerNorm*: string ## the type of a field / enum member; the routine of a parameter or local
    baseType*: string         ## `object of Base`: Base; the target of a `ref` / `ptr` / `distinct` / alias
    fieldType*: string        ## declared type after `:`, or the type a constructor call gives (`newFoo()`, `Foo(...)`)
    receiver*, receiverNorm*: string ## a routine's first parameter type without `var` / `ref` / generics (UFCS)

  FileSyms* = object
    syms*: seq[FastSym]
    imports*: seq[string]
    exports*: seq[string]
    idents*: seq[string]      ## unique `tkIdent` tokens (skipping `NimKeywords`), by first appearance

const AllScope = high(int)

func isRoutine*(k: FastSymKind): bool = k in {fskProc .. fskMacro}
func isTypeKind*(k: FastSymKind): bool = k in {fskType, fskObject, fskEnum}

# -------------------------------------------------------------- string utils

const OpCh = {'+', '-', '*', '/', '<', '>', '=', '@', '$', '~', '&', '%', '|', '!', '?',
              '^', '.', ':', '\\'}

func skipWs(s: string, i: int): int =
  result = i
  while result < s.len and s[result] in {' ', '\t'}: inc result

func isBlankFrom(s: string, i: int): bool =
  for k in max(i, 0) ..< s.len:
    if s[k] notin {' ', '\t'}: return false
  true

func collapse(s: string, cap = 0): string =
  ## Whitespace runs become one space; no leading / trailing space. `cap > 0`
  ## shortens the result with `...`.
  var space = false
  for c in s:
    if c in {' ', '\t', '\n', '\r'}: space = result.len > 0
    else:
      if space:
        result.add ' '
        space = false
      result.add c
  if cap > 0 and result.len > cap: result = result[0 ..< cap - 3] & "..."

func cutPragma(s: string): string =
  let p = s.find("{.")
  if p >= 0: s[0 ..< p] else: s

func nameAt(text: string, i: int): (string, int) =
  ## The identifier or `backticked` name at `i` and the index after it.
  if i >= text.len: return ("", i)
  if text[i] == '`':
    let c = text.find('`', i + 1)
    if c < 0: return ("", i)
    return (text[i + 1 ..< c], c + 1)
  if text[i] notin IdentStartChars and ord(text[i]) < 0x80: return ("", i)
  var j = i
  while j < text.len and isIdentByte(text[j]): inc j
  (text[i ..< j], j)

func matching(s: string, open: int): int =
  ## The index of the bracket that closes the one at `open`, or -1.
  var depth = 0
  for i in open ..< s.len:
    case s[i]
    of '(', '[', '{': inc depth
    of ')', ']', '}':
      dec depth
      if depth <= 0: return i
    else: discard
  -1

func findTop(s: string, ch: char, a, b: int): int =
  ## The first `ch` in `s[a ..< b]` outside brackets, or -1.
  var depth = 0
  for i in a ..< min(b, s.len):
    let c = s[i]
    if c in {'(', '[', '{'}: inc depth
    elif c in {')', ']', '}'}: dec depth
    elif c == ch and depth <= 0: return i
  -1

func isAssign(s: string, i: int): bool =
  ## `s[i]` is a lone `=` (not part of `==`, `<=`, `=>`...); allows unary
  ## `-`, `@`, `$` immediately after `=` (e.g. `y: int=-2`, `s=@[]`).
  i < s.len and s[i] == '=' and (i == 0 or s[i - 1] notin OpCh) and
    (i + 1 >= s.len or s[i + 1] notin OpCh or s[i + 1] in {'-', '@', '$'})

func topEq(s: string, a, b: int): int =
  ## The first assignment `=` in `s[a ..< b]` outside brackets, or -1.
  var depth = 0
  for i in a ..< min(b, s.len):
    let c = s[i]
    if c in {'(', '[', '{'}: inc depth
    elif c in {')', ']', '}'}: dec depth
    elif c == '=' and depth <= 0 and s.isAssign(i): return i
  -1

func splitTop(s: string, a, b: int, seps: set[char]): seq[(int, int)] =
  ## The ranges between the `seps` outside brackets.
  var depth = 0
  var start = a
  for i in a ..< min(b, s.len):
    let c = s[i]
    if c in {'(', '[', '{'}: inc depth
    elif c in {')', ']', '}'}: dec depth
    elif c in seps and depth <= 0:
      result.add (start, i)
      start = i + 1
  result.add (start, min(b, s.len))

func normTypeName*(t: string): string =
  ## The base type name of a type expression: `var seq[Order]` -> `seq`,
  ## `ref Button` -> `Button`, `sink Foo[T]` -> `Foo`, `a.B` -> `B`. "" when
  ## there is none (`proc (...)`, `tuple[...]`, an empty text).
  var s = t.strip
  var again = true
  while again:
    again = false
    for w in ["var", "ref", "ptr", "sink", "lent", "out", "static", "distinct"]:
      if s.len > w.len and s.startsWith(w) and s[w.len] in {' ', '\t'}:
        s = s[w.len .. ^1].strip
        again = true
  if s.len == 0 or (s[0] notin IdentStartChars and ord(s[0]) < 0x80): return ""
  var j = 0
  while j < s.len and (isIdentByte(s[j]) or s[j] == '.'): inc j
  result = s[0 ..< j]
  let dot = result.rfind('.')
  if dot >= 0: result = result[dot + 1 .. ^1]
  if result in ["proc", "func", "iterator", "tuple", "object", "enum", "concept", "nil", "type"]:
    result = ""

# ----------------------------------------------------------------- signatures

func cutComment(s: string): string =
  ## `s` without a trailing `# comment` (a `#` inside a string does not count).
  var i = 0
  var inStr = false
  while i < s.len:
    let c = s[i]
    if inStr:
      if c == '\\': inc i
      elif c == '"': inStr = false
    elif c == '"': inStr = true
    elif c == '\'' and i + 2 < s.len and s[i + 2] == '\'': i += 2
    elif c == '#': return s[0 ..< i]
    inc i
  s

func closeParen(s: string, open: int): int =
  ## Like `matching` for plain source text: strings can hold brackets.
  var depth = 0
  var i = open
  var inStr = false
  while i < s.len:
    let c = s[i]
    if inStr:
      if c == '\\': inc i
      elif c == '"': inStr = false
    elif c == '"': inStr = true
    elif c in {'(', '[', '{'}: inc depth
    elif c in {')', ']', '}'}:
      dec depth
      if depth <= 0: return i
    inc i
  -1

func sigParts(sig0: string): (string, string) =
  ## A routine signature split into its `(parameters)` (with the brackets, or
  ## "") and what follows without pragmas, comment and the final `=`
  ## (`: string`).
  let s = sig0.cutComment.strip
  var i = 0
  let w = identAt(s, 0)
  if w in RoutineWords: i = skipWs(s, w.len)
  if i < s.len and s[i] == '`':
    let c = s.find('`', i + 1)
    i = if c < 0: s.len else: c + 1
  else:
    while i < s.len and isIdentByte(s[i]): inc i
  if i < s.len and s[i] == '*': inc i
  i = skipWs(s, i)
  if i < s.len and s[i] == '[':
    let c = s.closeParen(i)
    i = if c < 0: s.len else: skipWs(s, c + 1)
  var params = ""
  if i < s.len and s[i] == '(':
    let c = s.closeParen(i)
    if c < 0:
      params = s[i .. ^1]
      i = s.len
    else:
      params = s[i .. c]
      i = c + 1
  var rest = s[i .. ^1].cutPragma.strip
  rest = rest.strip(chars = {'=', ' '}, leading = false)
  if rest.startsWith(":"): rest = ": " & rest[1 .. ^1].strip
  (params, rest)

func paramsPart*(sig: string): string =
  ## `proc foo*(a: int, b = 2): string {.inline.} # x` -> `(a: int, b = 2): string`.
  ## A routine without a parameter list gives only its result (`: int`), or "".
  let (params, rest) = sigParts(sig)
  params & rest

func returnTypeOf*(sig: string): string =
  ## The result type of a routine signature ("" when it has none).
  let (_, rest) = sigParts(sig)
  if rest.startsWith(":"): rest[1 .. ^1].strip else: ""

# ----------------------------------------------------------------- the lexing

type
  PLine = object
    text, scan, doc: string
    indent: int
    blank: bool

proc docText(tok: string): string =
  var t = tok
  if t.startsWith("##["): t = t[3 .. ^1]
  elif t.startsWith("##"): t = t[2 .. ^1]
  if t.endsWith("]##"): t = t[0 ..< t.len - 3]
  if t.startsWith(" "): t = t[1 .. ^1]
  t.strip(leading = false)

proc addDocText(doc: var string, d: string) =
  if d.len == 0: return
  if doc.len > 0: doc.add "\n"
  doc.add d

proc lexLines(src: string, idents: var seq[string]): seq[PLine] =
  ## Per physical line: `text` (the line without comments), `scan` (the same
  ## with string / char literals reduced to quote characters, pragmas blanked
  ## and `backticked` names turned into `_`: only code structure is left) and the `##`
  ## doc text. Also collects unique `tkIdent` tokens (skipping `NimKeywords`) into `idents`.
  let h = newNimHighlighter()
  var state = 0
  var toks: seq[Token]
  var seen = initHashSet[string]()
  for raw in src.split('\n'):
    var line = raw
    if line.len > 0 and line[^1] == '\r': line.setLen(line.len - 1)
    toks.setLen 0
    let inside = state != 0
    state = h.lexLine(line, state, toks)
    var p = PLine(text: line, scan: line)
    for t in toks:
      let a = t.start
      let b = min(t.stop, line.len)
      case t.kind
      of tkComment:
        for k in a ..< b:
          p.text[k] = ' '
          p.scan[k] = ' '
      of tkDocComment:
        p.doc.addDocText docText(line[a ..< b])
        for k in a ..< b:
          p.text[k] = ' '
          p.scan[k] = ' '
      of tkString, tkChar:
        let fill = if inside: ' ' else: (if t.kind == tkString: '"' else: '\'')
        for k in a ..< b: p.scan[k] = fill
      of tkPragma:
        for k in a ..< b: p.scan[k] = ' '
      of tkIdent:
        if a < b:
          if line[a] == '`':
            for k in a ..< b: p.scan[k] = '_'
          let w = line[a ..< b]
          if w notin NimKeywords and not seen.containsOrIncl(w):
            idents.add w
      else: discard
    while p.indent < line.len and line[p.indent] in {' ', '\t'}: inc p.indent
    p.blank = p.scan.isBlankFrom(0)
    result.add p

type
  LL = object
    ## A logical line: statements over several physical lines (an open
    ## bracket, a trailing comma) joined with one space. `starts` holds the
    ## offset of each physical line in `text`, so offsets map back to a
    ## line and column.
    lines, starts: seq[int]
    text, scan, doc: string
    indent, lastLine: int
    docOnly: bool

func firstLine(l: LL): int = l.lines[0]

func posOf(l: LL, off: int): (int, int) =
  var k = l.starts.high
  while k > 0 and l.starts[k] > off: dec k
  (l.lines[k], off - l.starts[k])

func bracketDelta(s: string): int =
  for c in s:
    if c in {'(', '[', '{'}: inc result
    elif c in {')', ']', '}'}: dec result

func endsWithComma(s: string): bool =
  var i = s.high
  while i >= 0 and s[i] in {' ', '\t'}: dec i
  i >= 0 and s[i] == ','

proc buildLogical(pl: seq[PLine]): seq[LL] =
  var k = 0
  while k < pl.len:
    let first = pl[k]
    if first.blank:
      if first.doc.len > 0:
        result.add LL(lines: @[k], starts: @[0], doc: first.doc, indent: first.indent,
                      lastLine: k, docOnly: true)
      inc k
      continue
    var l = LL(lines: @[k], starts: @[0], text: first.text, scan: first.scan,
               doc: first.doc, indent: first.indent, lastLine: k)
    var depth = max(0, bracketDelta(first.scan))
    var j = k
    while j + 1 < pl.len and (depth > 0 or l.scan.endsWithComma):
      let n = pl[j + 1]
      if n.blank:                       # a comment inside the statement
        l.doc.addDocText n.doc
        inc j
        continue
      # an unclosed bracket never swallows a line that starts at or left of
      # the statement (the file is being typed), except the closers
      if n.indent <= l.indent and n.scan[n.indent] notin {')', ']', '}'}: break
      l.starts.add l.text.len + 1
      l.text.add ' ' & n.text
      l.scan.add ' ' & n.scan
      l.lines.add j + 1
      l.lastLine = j + 1
      l.doc.addDocText n.doc
      depth = max(0, depth + bracketDelta(n.scan))
      inc j
    result.add l
    k = j + 1

# ------------------------------------------------------------------- parsing

type
  RCtx = object
    name, nameNorm: string
    endLL, fromLine, toLine: int

  Ex = object
    st: seq[RCtx]
    fs: FileSyms

  NameRef = tuple[name: string, off: int, exp: bool]

func routineKind(kw: string): FastSymKind =
  case kw
  of "proc": fskProc
  of "func": fskFunc
  of "method": fskMethod
  of "iterator": fskIterator
  of "converter": fskConverter
  of "template": fskTemplate
  else: fskMacro

proc newSym(l: LL, off: int, name: string, kind: FastSymKind): FastSym =
  let (ln, col) = l.posOf(off)
  FastSym(name: name, norm: styleKey(name), kind: kind, line: ln, col: col, endLine: ln,
          scopeFrom: 0, scopeTo: AllScope)

proc put(x: var Ex, s0: FastSym): int =
  ## Adds a symbol declared at the current nesting: inside a routine its
  ## scope is the routine's lines.
  var s = s0
  if x.st.len > 0:
    let r = x.st[^1]
    s.scopeFrom = r.fromLine
    s.scopeTo = r.toLine
    if s.container.len == 0:
      s.container = r.name
      s.containerNorm = r.nameNorm
  x.fs.syms.add s
  x.fs.syms.high

proc addDoc(x: var Ex, idx: int, d: string) =
  if idx >= 0 and idx < x.fs.syms.len: x.fs.syms[idx].doc.addDocText d

proc parseNameList(l: LL, p: var int): seq[NameRef] =
  ## `a*, b {.pragma.}` at `p`; `p` ends after the list (at `:` / `=` / ...).
  while true:
    p = skipWs(l.scan, p)
    let (nm, e) = nameAt(l.text, p)
    if nm.len == 0: break
    var e2 = e
    var exp = false
    if e2 < l.text.len and l.text[e2] == '*':
      exp = true
      inc e2
    result.add (nm, p, exp)
    p = skipWs(l.scan, e2)
    if p < l.scan.len and l.scan[p] == ',': inc p
    else: break

func typeFromCallee(name: string): string =
  ## `Foo(...)` -> Foo, `newFoo(...)` -> Foo, `initFoo(...)` -> Foo.
  if name.len == 0: return ""
  if name[0] in {'A'..'Z'}: return name
  for pre in ["new", "init"]:
    if name.len > pre.len and name.startsWith(pre) and name[pre.len] in {'A'..'Z'}:
      let t = name[pre.len .. ^1]
      return case t
        of "Seq", "SeqOfCap": "seq"
        of "String", "StringOfCap": "string"
        else: t
  ""

func inferType(text, scan: string): string =
  ## The type of a value expression when it is plain: a literal, `Foo(...)`,
  ## `newFoo(...)`. `text` / `scan` start at the value.
  let p = skipWs(scan, 0)
  if p >= scan.len: return ""
  let c = scan[p]
  if c == '"': return "string"
  if c == '\'': return "char"
  if c == '@': return "seq"
  if c in {'0' .. '9'} or (c == '-' and p + 1 < scan.len and scan[p + 1] in {'0' .. '9'}):
    var j = p + 1
    while j < scan.len and (scan[j] in {'0' .. '9', '_'}): inc j
    if j + 1 < scan.len and scan[j] == '.' and scan[j + 1] in {'0' .. '9'}: return "float"
    return "int"
  if c notin IdentStartChars and ord(c) < 0x80: return ""
  var j = p
  while j < scan.len and (isIdentByte(scan[j]) or scan[j] == '.'): inc j
  let path = text[p ..< j]
  if path in ["true", "false"]: return "bool"
  let seg = path[path.rfind('.') + 1 .. ^1]
  var k = j
  if k < scan.len and scan[k] == '[':
    let c2 = matching(scan, k)
    if c2 < 0: return ""
    k = c2 + 1
  if k < scan.len and scan[k] == '(':
    let c2 = matching(scan, k)
    if c2 >= 0 and scan.isBlankFrom(c2 + 1): return typeFromCallee(seg)
  ""

proc parseVarEntry(x: var Ex, l: LL, off: int, kind: FastSymKind, kw: string): int =
  ## One `a*, b: T = v` entry (or `(a, b) = v`). Returns the index of the last
  ## symbol it added, or -1.
  result = -1
  var p = skipWs(l.scan, off)
  var names: seq[NameRef]
  if p < l.scan.len and l.scan[p] == '(':
    let c = matching(l.scan, p)
    if c < 0: return
    for (a, b) in splitTop(l.scan, p + 1, c, {','}):
      let s = skipWs(l.text, a)
      let (nm, e) = nameAt(l.text, s)
      if nm.len > 0 and e <= b: names.add (nm, s, false)
    p = skipWs(l.scan, c + 1)
  else:
    names = parseNameList(l, p)
  if names.len == 0: return
  var ft = ""
  var valAt = -1
  if p < l.scan.len and l.scan[p] == ':':
    let eq = topEq(l.scan, p + 1, l.scan.len)
    let te = if eq < 0: l.scan.len else: eq
    ft = collapse(cutPragma(l.text[p + 1 ..< te]))
    if eq >= 0: valAt = eq + 1
  elif l.scan.isAssign(p): valAt = p + 1
  if ft.len == 0 and valAt >= 0: ft = inferType(l.text[valAt .. ^1], l.scan[valAt .. ^1])
  let sig = kw & " " & collapse(l.text[off .. ^1], 160)
  for n in names:
    var s = newSym(l, n.off, n.name, kind)
    s.exported = n.exp
    s.fieldType = ft
    s.signature = sig
    s.doc = l.doc
    s.endLine = l.lastLine
    result = x.put(s)

proc parseVarStmt(x: var Ex, ll: seq[LL], i: int, kind: FastSymKind, kw: string): int =
  ## `let x = 1`, or `let` with its entries on the lines below. Returns the next line to visit.
  let l = ll[i]
  let after = l.indent + kw.len
  if not l.scan.isBlankFrom(after):
    discard x.parseVarEntry(l, after, kind, kw)
    return i + 1
  var endJ = i + 1
  var entryIndent = -1
  while endJ < ll.len and ll[endJ].indent > l.indent:
    if entryIndent < 0 and not ll[endJ].docOnly: entryIndent = ll[endJ].indent
    inc endJ
  var last = -1
  for j in i + 1 ..< endJ:
    let b = ll[j]
    if b.docOnly: x.addDoc(last, b.doc)
    elif b.indent == entryIndent:
      let idx = x.parseVarEntry(b, b.indent, kind, kw)
      if idx >= 0: last = idx
  endJ

proc parseFieldDecl(x: var Ex, b: LL, o: int, container: string): int =
  ## `a*, b: T` (a field of an object); the index of the last field added or -1.
  result = -1
  var p = o
  let names = parseNameList(b, p)
  if names.len == 0 or p >= b.scan.len or b.scan[p] != ':': return
  let eq = topEq(b.scan, p + 1, b.scan.len)
  let te = if eq < 0: b.scan.len else: eq
  let ft = collapse(cutPragma(b.text[p + 1 ..< te]))
  let sig = collapse(b.text[o .. ^1], 160)
  let cNorm = styleKey(container)
  for n in names:
    var s = newSym(b, n.off, n.name, fskField)
    s.exported = n.exp
    s.fieldType = ft
    s.signature = sig
    s.doc = b.doc
    s.container = container
    s.containerNorm = cNorm
    s.endLine = b.lastLine
    result = x.put(s)

proc parseEnumMembers(x: var Ex, b: LL, a: int, container: string): int =
  ## The members of an enum on the line `b` from `a`; the index of the last or -1.
  result = -1
  let cNorm = styleKey(container)
  for (pa, pb) in splitTop(b.scan, a, b.scan.len, {','}):
    let s = skipWs(b.text, pa)
    if s >= pb: continue
    let (nm, e) = nameAt(b.text, s)
    if nm.len == 0 or e > pb or nm in NimKeywords: continue
    var sym = newSym(b, s, nm, fskEnumMember)
    sym.exported = e < b.text.len and b.text[e] == '*'
    sym.container = container
    sym.containerNorm = cNorm
    sym.signature = collapse(b.text[s ..< pb], 160)
    sym.endLine = sym.line
    result = x.put(sym)
  if result >= 0: x.addDoc(result, b.doc)

proc parseTypeEntry(x: var Ex, ll: seq[LL], hi, off, bodyFrom0, bodyTo: int) =
  ## `Name*[T] = rhs` on the logical line `hi` from `off`, with the lines
  ## `bodyFrom0 ..< bodyTo` below it as its body.
  let l = ll[hi]
  let p = skipWs(l.text, off)
  let (name, e) = nameAt(l.text, p)
  if name.len == 0: return
  var q = e
  var exp = false
  if q < l.text.len and l.text[q] == '*':
    exp = true
    inc q
  q = skipWs(l.scan, q)
  if q < l.scan.len and l.scan[q] == '[':
    let c = matching(l.scan, q)
    if c < 0: return
    q = skipWs(l.scan, c + 1)
  if not l.scan.isAssign(q): return
  var bodyFrom = bodyFrom0
  var rl = hi
  var ro = q + 1
  if l.scan.isBlankFrom(ro) and bodyFrom < bodyTo and not ll[bodyFrom].docOnly:
    rl = bodyFrom                       # `Foo =` and the type on the next line
    ro = ll[rl].indent
    inc bodyFrom
  let r = ll[rl]
  var a = skipWs(r.scan, ro)
  var w = identAt(r.scan, a)
  while w in ["ref", "ptr", "distinct"]:
    a = skipWs(r.scan, a + w.len)
    w = identAt(r.scan, a)
  var kind = fskType
  var baseT = ""
  var enumAt = -1
  case w
  of "object":
    kind = fskObject
    let b = skipWs(r.scan, a + w.len)
    if identAt(r.scan, b) == "of":
      baseT = normTypeName(r.text[skipWs(r.scan, b + 2) .. ^1])
  of "enum":
    kind = fskEnum
    enumAt = a + w.len
  of "tuple", "proc", "func", "iterator", "concept", "": discard
  else: baseT = normTypeName(r.text[a .. ^1])
  var s = newSym(l, p, name, kind)
  s.exported = exp
  s.baseType = baseT
  s.signature = collapse(l.text[p .. ^1], 160)
  s.doc = l.doc
  s.endLine = if bodyTo > hi + 1: ll[bodyTo - 1].lastLine else: l.lastLine
  let idx = x.put(s)
  var last = idx
  if enumAt >= 0:
    let m = x.parseEnumMembers(r, enumAt, name)
    if m >= 0: last = m
  for j in bodyFrom ..< bodyTo:
    let b = ll[j]
    if b.docOnly:
      x.addDoc(last, b.doc)
      continue
    case kind
    of fskEnum:
      let m = x.parseEnumMembers(b, b.indent, name)
      if m >= 0: last = m
    of fskObject:
      var o = b.indent
      case identAt(b.scan, o)
      of "case": o = skipWs(b.scan, o + 4)
      of "of", "elif", "else", "when", "if":
        let c = findTop(b.scan, ':', o, b.scan.len)
        o = if c < 0: b.scan.len else: skipWs(b.scan, c + 1)
      of "discard", "nil": o = b.scan.len
      else: discard
      if o < b.scan.len:
        let f = x.parseFieldDecl(b, o, name)
        if f >= 0: last = f
    else: discard

proc parseTypeStmt(x: var Ex, ll: seq[LL], i: int): int =
  let l = ll[i]
  let after = l.indent + 4
  if not l.scan.isBlankFrom(after):     # `type Foo = object` (fields below)
    var k = i + 1
    while k < ll.len and ll[k].indent > l.indent: inc k
    x.parseTypeEntry(ll, i, after, i + 1, k)
    return k
  var endJ = i + 1
  var entryIndent = -1
  while endJ < ll.len and ll[endJ].indent > l.indent:
    if entryIndent < 0 and not ll[endJ].docOnly: entryIndent = ll[endJ].indent
    inc endJ
  var j = i + 1
  while j < endJ:
    if ll[j].docOnly or ll[j].indent != entryIndent:
      inc j
      continue
    var k = j + 1
    while k < endJ and ll[k].indent > entryIndent: inc k
    x.parseTypeEntry(ll, j, ll[j].indent, j + 1, k)
    j = k
  endJ

proc parseRoutine(x: var Ex, ll: seq[LL], i: int, kw: string): int =
  ## Returns the next line to visit (the one below the header).
  let l = ll[i]
  result = i + 1
  let p = skipWs(l.scan, l.indent + kw.len)
  let (name, e) = nameAt(l.text, p)
  if name.len == 0: return              # an anonymous `proc (...)`
  var q = e
  var exp = false
  if q < l.text.len and l.text[q] == '*':
    exp = true
    inc q
  q = skipWs(l.scan, q)
  var generics: seq[string]
  if q < l.scan.len and l.scan[q] == '[':
    let c = matching(l.scan, q)
    let stop = if c < 0: l.scan.len else: c
    for (a, b) in splitTop(l.scan, q + 1, stop, {',', ';'}):
      let (g, _) = nameAt(l.text, skipWs(l.text, a))
      if g.len > 0 and b > a: generics.add g
    q = if c < 0: l.scan.len else: skipWs(l.scan, c + 1)
  var pa, pb = -1                       # the parameter list, without brackets
  if q < l.scan.len and l.scan[q] == '(':
    let c = matching(l.scan, q)
    pa = q + 1
    pb = if c < 0: l.scan.len else: c
    q = if c < 0: l.scan.len else: c + 1
  # the header goes on until its `=` (a pragma may sit in the next line)
  var ht = l.text
  var hs = l.scan
  var hdrLast = i
  var eq = topEq(hs, q, hs.len)
  var doc = l.doc
  while eq < 0 and hdrLast + 1 < ll.len and not ll[hdrLast + 1].docOnly and
        ll[hdrLast + 1].indent > l.indent:
    inc hdrLast
    ht.add " " & ll[hdrLast].text
    hs.add " " & ll[hdrLast].scan
    doc.addDocText ll[hdrLast].doc
    eq = topEq(hs, q, hs.len)
  let sigEnd = if eq < 0: ht.len else: eq
  var j = hdrLast + 1
  while j < ll.len and ll[j].docOnly and ll[j].indent > l.indent:
    doc.addDocText ll[j].doc
    inc j
  var lastLL = hdrLast
  var scopeEnd = ll[lastLL].lastLine
  if eq >= 0:
    j = hdrLast + 1
    while j < ll.len and ll[j].indent > l.indent:
      lastLL = j
      inc j
    scopeEnd = if j < ll.len: max(ll[lastLL].lastLine, ll[j].firstLine - 1)
               else: high(int) - 1
  let endLine = ll[lastLL].lastLine
  var s = newSym(l, p, name, routineKind(kw))
  s.exported = exp
  s.signature = collapse(ht[l.indent ..< max(l.indent, sigEnd)], 400)
  s.doc = doc
  s.endLine = endLine
  var params: seq[FastSym]
  var pend: seq[NameRef]
  if pa >= 0:
    for (a, b) in splitTop(l.scan, pa, pb, {',', ';'}):
      let sa = skipWs(l.text, a)
      if sa >= b: continue
      let c = findTop(l.scan, ':', sa, b)
      let peq = topEq(l.scan, sa, b)
      var names: seq[NameRef]
      var ft = ""
      if c >= 0 and (peq < 0 or c < peq):
        let (nm, _) = nameAt(l.text, sa)
        if nm.len == 0:
          pend.setLen 0
          continue
        names = pend
        names.add (nm, sa, false)
        pend.setLen 0
        ft = collapse(cutPragma(l.text[c + 1 ..< (if peq < 0: b else: peq)]))
      elif peq >= 0:
        let (nm, _) = nameAt(l.text, sa)
        if nm.len == 0:
          pend.setLen 0
          continue
        names = pend
        names.add (nm, sa, false)
        pend.setLen 0
        ft = inferType(l.text[peq + 1 ..< b], l.scan[peq + 1 ..< b])
      else:
        let (nm, _) = nameAt(l.text, sa)
        if nm.len > 0: pend.add (nm, sa, false)
        continue
      for n in names:
        var ps = newSym(l, n.off, n.name, fskParam)
        ps.fieldType = ft
        ps.signature = if ft.len > 0: n.name & ": " & ft else: n.name
        ps.scopeFrom = l.firstLine
        ps.scopeTo = scopeEnd
        ps.container = name
        ps.containerNorm = s.norm
        params.add ps
  if params.len > 0:
    let r = normTypeName(params[0].fieldType)
    var isGeneric = false
    for g in generics:
      if sameIdent(g, r): isGeneric = true
    if not isGeneric:
      s.receiver = r
      s.receiverNorm = styleKey(r)
  let nameNorm = s.norm
  discard x.put(s)
  x.fs.syms.add params
  x.st.add RCtx(name: name, nameNorm: nameNorm, endLL: lastLL, fromLine: l.firstLine, toLine: scopeEnd)
  result = hdrLast + 1

proc parseImportLike(x: var Ex, l: LL, kw: string) =
  let body = l.text[l.indent + kw.len .. ^1]
  case kw
  of "import", "include":
    x.fs.imports.add importedModules("import " & body)
  of "from":
    let imp = body.find(" import")
    let m = (if imp >= 0: body[0 ..< imp] else: body).strip.replace(" ", "")
    if m.len > 0: x.fs.imports.add m
  else:                                 # export a, b, c/d except e
    var t = body
    let ex = t.find(" except ")
    if ex >= 0: t = t[0 ..< ex]
    for it in t.split(','):
      let n = it.strip
      if n.len > 0: x.fs.exports.add n

proc extractNimSyms*(src: string): FileSyms =
  ## All the declarations of `src`: top-level ones with `scopeTo == high(int)`,
  ## the parameters and locals of routines scoped to the routine's lines.
  var x: Ex
  let ll = buildLogical(lexLines(src, x.fs.idents))
  var i = 0
  while i < ll.len:
    let l = ll[i]
    if l.docOnly:
      inc i
      continue
    while x.st.len > 0 and i > x.st[^1].endLL: x.st.setLen(x.st.len - 1)
    let kw = if l.indent < l.scan.len: identAt(l.scan, l.indent) else: ""
    case kw
    of "proc", "func", "method", "iterator", "converter", "template", "macro":
      i = x.parseRoutine(ll, i, kw)
    of "type": i = x.parseTypeStmt(ll, i)
    of "const": i = x.parseVarStmt(ll, i, fskConst, kw)
    of "let": i = x.parseVarStmt(ll, i, fskLet, kw)
    of "var": i = x.parseVarStmt(ll, i, fskVar, kw)
    of "import", "include", "from", "export":
      x.parseImportLike(l, kw)
      inc i
    else: inc i
  x.fs

# ------------------------------------------------------------------- queries

func typeDetail*(s: FastSym): string =
  ## A short detail for a completion row: the parameters and result of a
  ## routine, the type of a field / variable / parameter, `type` / `object` /
  ## `enum` for types, the enum for its member.
  case s.kind
  of fskProc .. fskMacro: paramsPart(s.signature)
  of fskField, fskConst, fskLet, fskVar, fskParam: s.fieldType
  of fskType: "type"
  of fskObject: "object"
  of fskEnum: "enum"
  of fskEnumMember: s.container

func visibleAt(s: FastSym, line: int): bool =
  s.scopeFrom <= line and line <= s.scopeTo

func resolveReceiverType*(fs: FileSyms, ident: string, line: int,
                          allFiles: openArray[FileSyms] = []): string =
  ## The base type name (`var Order` -> `Order`, `seq[T]` -> `seq`) of the
  ## variable `ident` as seen at `line` (0-based): a parameter or local of the
  ## routine around the line first, then a top-level `var` / `let` / `const`
  ## of `fs`, then exported ones of `allFiles`. `result` inside a routine with
  ## a result type gives that type. "" when it is not known.
  let key = styleKey(ident)
  if key == "result":
    var best = -1
    for k, s in fs.syms:
      if s.kind.isRoutine and s.line <= line and line <= s.endLine and
         s.signature.returnTypeOf.len > 0 and
         (best < 0 or s.line >= fs.syms[best].line):
        best = k
    if best >= 0: return normTypeName(fs.syms[best].signature.returnTypeOf)
  var local = -1
  for k, s in fs.syms:
    if s.kind in {fskParam, fskLet, fskVar, fskConst} and s.scopeTo != AllScope and
       s.norm == key and s.visibleAt(line):
      # the nearest declaration above the line, else the first one
      if local < 0: local = k
      else:
        let cur = fs.syms[local].line
        if (s.line <= line and (cur > line or s.line >= cur)) or
           (s.line > line and cur > line and s.line < cur):
          local = k
  if local >= 0: return normTypeName(fs.syms[local].fieldType)
  for s in fs.syms:
    if s.kind in {fskLet, fskVar, fskConst} and s.scopeTo == AllScope and s.norm == key:
      let t = normTypeName(s.fieldType)
      if t.len > 0: return t
  for f in allFiles:
    for s in f.syms:
      if s.kind in {fskLet, fskVar, fskConst} and s.scopeTo == AllScope and s.exported and
         s.norm == key:
        let t = normTypeName(s.fieldType)
        if t.len > 0: return t

proc typeChain(typeName: string, files: openArray[FileSyms]): seq[string] =
  ## `typeName` and its `baseType`s (`object of Base`, aliases), at most 8
  ## deep, each once (a cycle ends the walk).
  var cur = styleKey(typeName)
  if cur.len == 0: return
  result.add cur
  for _ in 0 ..< 8:
    var base = ""
    block find:
      for f in files:
        for s in f.syms:
          if s.kind.isTypeKind and s.scopeTo == AllScope and s.norm == cur and
             s.baseType.len > 0:
            base = styleKey(s.baseType)
            break find
    if base.len == 0 or base in result: break
    result.add base
    cur = base

proc membersOfType*(typeName: string, files: openArray[FileSyms]): seq[FastSym] =
  ## What `value.` can offer for a value of `typeName`: its fields (the
  ## inherited ones too) and the top-level routines whose first parameter is
  ## that type or an ancestor of it (UFCS).
  let chain = typeChain(typeName, files)
  if chain.len == 0: return
  for key in chain:
    for f in files:
      for s in f.syms:
        if s.kind == fskField and s.container.len > 0:
          let cn = if s.containerNorm.len > 0: s.containerNorm else: s.container.styleKey
          if cn == key: result.add s
  for f in files:
    for s in f.syms:
      if s.kind.isRoutine and s.scopeTo == AllScope and s.receiver.len > 0:
        let rn = if s.receiverNorm.len > 0: s.receiverNorm else: s.receiver.styleKey
        if rn in chain:
          result.add s
