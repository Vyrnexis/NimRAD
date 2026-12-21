## Edits to the source text of a form unit (`unit1.nim`): handler stubs,
## renames and import updates. Everything works on plain text, line by line,
## and keeps what the user wrote: the file's line ending and trailing newline
## are preserved, and nothing outside the touched lines changes.
##
## Strings and comments are skipped with nimvcl's `NimHighlighter` lexer, so a
## `"self.button1"` in a string or a `# button1` comment is never renamed.
##
## **Handler signatures** come from the property registry: an event's
## `PropInfo` carries its `params` and `returnType`.
##
## Line and column numbers are 0-based (as in `CodeEdit`).

import std/[strutils, algorithm, sequtils]
import nimvcl/controls/nimlexer
import nimvcl/dsl/[props, props_std]
import nimvcl
import ./nimsource

type
  StubResult* = object
    text*: string       ## the whole new source
    line*, col*: int    ## caret position inside the handler (its first body line)
    inserted*: bool     ## false when the proc already existed

  EventSig* = tuple[params, ret: string]   ## "sender: Control, key: var Key", ""

# --------------------------------------------------------------- signatures

proc eventSig*(p: PropInfo): EventSig =
  ## Parameters (after the form) and result type of an event property.
  var ps: seq[string]
  for x in p.params: ps.add x.name & ": " & x.typeName
  (ps.join(", "), p.returnType)

proc registrySig(className, eventName: string): EventSig =
  let ci = classByName(className)
  let p = if ci != nil: ci.findProp(eventName) else: nil
  if p != nil and p.kind == pkEvent: eventSig(p)
  else: ("sender: Control", "")

proc handlerParams*(className, eventName: string): string =
  ## The event's parameter list for a handler of `className.eventName`
  ## (`"sender: Control"` for `Button.onClick`), through the registry.
  registrySig(className, eventName).params

# ------------------------------------------------------------------- lines

type
  Src = object
    lines: seq[string]   ## without line ends; a trailing newline is a final ""
    eol: string

proc split(src: string): Src =
  result.lines = src.split('\n')
  # CRLF only when every line has it; in a file with mixed endings the `\r` of
  # the lines that have one stays part of the line, so it is written back as is
  let n = result.lines.len - 1                 # the piece after the last `\n` has no end
  if n > 0 and result.lines[0 ..< n].allIt(it.endsWith('\r')):
    result.eol = "\r\n"
    for l in result.lines.mitems:
      if l.endsWith('\r'): l.setLen l.len - 1
  else: result.eol = "\n"

proc join(s: Src): string = s.lines.join(s.eol)

proc isBlank(l: string): bool = l.strip().len == 0

proc codeLines(s: Src): int =
  ## Number of lines excluding the empty piece after a final newline.
  if s.lines.len > 0 and s.lines[^1].len == 0: s.lines.len - 1 else: s.lines.len

type Tok = object
  line, start, len: int
  kind: TokenKind

proc tokenize(s: Src): seq[Tok] =
  ## Tokens of every line (comments and strings are single tokens).
  let h = newNimHighlighter()
  var state = 0
  var toks: seq[Token]
  for i, l in s.lines:
    toks.setLen 0
    state = h.lexLine(l, state, toks)
    for t in toks: result.add Tok(line: i, start: t.start, len: t.len, kind: t.kind)

proc text(s: Src, t: Tok): string = s.lines[t.line][t.start ..< t.start + t.len]

# ------------------------------------------------------------------ procs

type ProcInfo = object
  name: string
  firstParam, firstType: string   ## "self", "Form1"
  first, last: int                ## line range; `last` excludes trailing blanks
  bodyLine: int                   ## first line after the header (== last+1 when none)

proc bodyEnd(s: Src, cls: openArray[LineClass], first: int): int =
  ## Skip blank lines and standalone comments between indented statements.
  result = first
  var topComment = false
  for k in first + 1 ..< cls.len:
    if cls[k] == lcInside and topComment: continue
    topComment = cls[k] == lcComment and s.lines[k][0] == '#'
    if cls[k] == lcBlank: continue
    if cls[k] == lcInside or s.lines[k][0] in {' ', '\t'}:
      result = k
    elif cls[k] != lcComment:
      break

proc loadFormHeader(s: Src, first: int): tuple[last: int, path, pathEnd: Tok] =
  ## Track parentheses only in code, ignoring comments and quoted paths.
  let lexer = newNimHighlighter()
  var state, depth: int
  var tokens: seq[Token]
  for i in first ..< s.codeLines:
    result.last = i
    tokens.setLen 0
    let line = s.lines[i]
    let continuingString = state == stTriple
    state = lexer.lexLine(line, state, tokens)
    for t in tokens:
      if t.kind == tkString:
        let token = Tok(line: i, start: t.start, len: t.len, kind: t.kind)
        if result.path.len == 0:
          result.path = token
        elif not (continuingString and t.start == 0 and result.pathEnd.len == 0):
          continue
        if state != stTriple or t.start + t.len < line.len:
          result.pathEnd = token
      elif t.kind == tkPunct:
        case line[t.start]
        of '(': inc depth
        of ')': dec depth
        of ':', ';': return
        else: discard
    if depth <= 0 and state != stTriple: break

proc isLoadForm(line: string): bool =
  line.startsWith("loadForm") and identAt(line, 0) == "loadForm"

proc parseProcs(s: Src, loadFormEnd: var int): seq[ProcInfo] =
  ## Top-level `proc`/`func`/`method` definitions (column 0). A definition goes on
  ## while the lines are indented, blank, comments, or inside a multi-line
  ## string; comments and strings come from the lexer (see `classifyLines`).
  let n = s.codeLines
  let cls = classifyLines(s.lines[0 ..< n])
  loadFormEnd = -1
  var i = 0
  while i < n:
    let l = s.lines[i]
    var kw = 0
    if cls[i] != lcCode:
      inc i
      continue
    if l.isLoadForm:
      loadFormEnd = s.bodyEnd(cls, s.loadFormHeader(i).last)
      i = loadFormEnd + 1
      continue
    for k in ["proc ", "func ", "method "]:
      if l.startsWith(k): kw = k.len
    if kw == 0:
      inc i
      continue
    var p = kw
    while p < l.len and l[p] == ' ': inc p
    var name = identAt(l, p)
    p += name.len
    if p < l.len and l[p] == '*': inc p
    var info = ProcInfo(name: name, first: i)
    # first parameter: look at the header text (joined while the paren is open)
    var hdr = l[p .. ^1]
    var j = i
    while hdr.find(')') < 0 and hdr.find(':') < 0 and j + 1 < n and j < i + 3:
      inc j
      hdr.add " " & s.lines[j].strip()
    let lp = hdr.find('(')
    if lp >= 0:
      # the first parameter's colon must lie inside the parameter list: before
      # the matching `)`, outside nested brackets (`proc f(): T` has none)
      var depth = 0
      var colon = -1
      for c in lp ..< hdr.len:
        case hdr[c]
        of '(', '[', '{': inc depth
        of ')', ']', '}':
          dec depth
          if depth <= 0: break
        of ':':
          if depth == 1:
            colon = c
            break
        else: discard
      if colon > lp:
        let nm = hdr[lp + 1 ..< colon].strip()
        if nm.len > 0 and '=' notin nm:
          info.firstParam = nm
          var ty = hdr[colon + 1 .. ^1].strip()
          var e = 0
          while e < ty.len and (isIdentByte(ty[e]) or ty[e] == '.'): inc e
          info.firstType = ty[0 ..< e]
    info.last = s.bodyEnd(cls, i)
    # a one-line proc `proc f() = body` has its body on the header line
    info.bodyLine = j + 1
    result.add info
    i = info.last + 1

proc findProc(procs: seq[ProcInfo], name: string): int =
  for i, p in procs:
    if sameIdent(p.name, name): return i
  -1

var
  procsText: string                ## the text `procsCache` was parsed from
  procsCache: seq[ProcInfo]
  loadFormEndCache: int            ## last loadForm including its optional field block
  procsValid = false

proc parseProcsCached(src: string, s: Src): seq[ProcInfo] =
  ## `parseProcs(s)` for `s = split(src)`, remembered for the last text: one property
  ## change asks `hasProc` and `ensureHandler` about the same text, and lexing is the
  ## cost. (The IDE runs this on the UI thread only.)
  if not (procsValid and procsText == src):
    procsCache = parseProcs(s, loadFormEndCache)
    procsText = src
    procsValid = true
  procsCache

proc handlerNames*(src, formType: string): seq[string] =
  ## Names of the top-level procs whose first parameter has type `formType`,
  ## in source order.
  for p in parseProcsCached(src, split(src)):
    if sameIdent(p.firstType, formType): result.add p.name

proc hasProc*(src, name: string): bool =
  parseProcsCached(src, split(src)).findProc(name) >= 0

proc uniqueProcText*(src, name: string): string =
  ## Exact declaration and body, or empty when there is no unique match.
  let s = split(src)
  for p in parseProcsCached(src, s):
    if sameIdent(p.name, name):
      if result.len > 0: return ""
      result = s.lines[p.first .. p.last].join("\n")

proc firstBodyCol(s: Src, p: ProcInfo): int =
  if p.bodyLine <= p.last:
    result = leadingIndent(s.lines[p.bodyLine]).len
  else: result = 2

proc ensureHandler*(src, formType, handlerName, eventParams: string,
                    retType = "", hint = ""): StubResult =
  ## Makes sure a proc `handlerName` exists:
  ## `proc handlerName(self: formType, eventParams) =` + `  discard`.
  ## An existing proc of that name (any signature) is left alone. The stub goes
  ## after the last proc whose first parameter is `formType`, else after the
  ## `loadForm` declaration, else after the imports, else at the end. The caret is on
  ## the first body line (column of the indentation).
  var s = split(src)
  let procs = parseProcsCached(src, s)
  let ex = procs.findProc(handlerName)
  if ex >= 0:
    return StubResult(text: src, line: min(procs[ex].bodyLine, procs[ex].last),
                      col: firstBodyCol(s, procs[ex]), inserted: false)
  var at = -1                       # insert after this line
  for p in procs:
    if sameIdent(p.firstType, formType): at = p.last
  if at < 0: at = loadFormEndCache
  if at < 0:
    for i in 0 ..< s.codeLines:
      let l = s.lines[i]
      if l.startsWith("import ") or l.startsWith("from ") or l.startsWith("export "):
        at = i
        # a list that goes on in the next lines (`import a,\n  b`, `[a,\n b]`)
        while at + 1 < s.codeLines:
          let code = s.lines[at].split('#')[0].strip
          if not (code.endsWith(",") or code.count('[') > code.count(']')): break
          inc at
    # inside a `{.push ...}` region (the managed import block): go past its `{.pop.}`
    var pushed = false
    for i in 0 .. min(at, s.codeLines - 1):
      let l = s.lines[i].strip
      if l.startsWith("{.push"): pushed = true
      elif l.startsWith("{.pop"): pushed = false
    if at >= 0 and pushed:
      for i in at + 1 ..< s.codeLines:
        if s.lines[i].strip.startsWith("{.pop"):
          at = i
          break
  if at < 0: at = s.codeLines - 1
  let params = if eventParams.strip().len > 0: ", " & eventParams.strip() else: ""
  let header = "proc " & handlerName & "(self: " & formType & params & ")" &
               (if retType.len > 0: ": " & retType else: "") & " ="
  var add = @["", header]
  if hint.len > 0: add.add "  # " & hint
  add.add "  discard"
  if at + 1 < s.codeLines and not isBlank(s.lines[at + 1]): add.add ""
  if at < 0:                       # empty file: no blank line before
    add.delete 0
    at = -1
  for k, l in add: s.lines.insert(l, at + 1 + k)
  if s.lines[^1].len > 0: s.lines.add ""    # keep a final newline
  # the caret goes on the `discard`, after the hint comment
  result = StubResult(text: s.join,
                      line: at + 1 + (if add[0].len == 0: 1 else: 0) + 1 + (if hint.len > 0: 1 else: 0),
                      col: 2, inserted: true)

proc ensureHandlerFor*(src, formType, className, eventName, handlerName: string,
                       ancestorType = ""): StubResult =
  ## `ensureHandler` with the parameters taken from the registry. With
  ## `ancestorType` (a form that inherits from that type) the stub carries a
  ## comment on how to call the ancestor's handler of the same name.
  let sig = registrySig(className, eventName)
  var hint = ""
  if ancestorType.len > 0:
    var args: seq[string]
    for seg in sig.params.split(','):
      let a = seg.split(':')[0].strip
      if a.len > 0: args.add a
    hint = "replaces " & ancestorType & "'s " & handlerName & "; its version (exported with `*`): " &
           handlerName & "(" & ancestorType & "(self)" &
           (if args.len > 0: ", " & args.join(", ") else: "") & ")"
  ensureHandler(src, formType, handlerName, sig.params, sig.ret, hint)

proc isEmptyBody(s: Src, p: ProcInfo): bool =
  for i in p.first + 1 .. p.last:
    let t = s.lines[i].strip()
    if t.len > 0 and t != "discard": return false
  # one-line procs (`proc f(...) = discard`) have the body in the header
  p.last > p.first or s.lines[p.first].strip().endsWith("= discard")

proc emptyHandlers*(src, formType: string): seq[string] =
  ## Handlers whose body is only `discard`. The caller must also clear the
  ## event in the form file before `removeEmptyHandler`, or the form no longer compiles.
  let s = split(src)
  for p in parseProcsCached(src, s):
    if sameIdent(p.firstType, formType) and isEmptyBody(s, p): result.add p.name

proc removeEmptyHandler*(src, handlerName: string): string =
  ## Deletes the proc when its body is empty (only `discard` or blank lines),
  ## with one of the blank lines around it. Returns `src` unchanged otherwise.
  var s = split(src)
  let procs = parseProcsCached(src, s)
  let i = procs.findProc(handlerName)
  if i < 0 or not isEmptyBody(s, procs[i]): return src
  let p = procs[i]
  var first = p.first
  var last = p.last
  if last + 1 < s.lines.len and isBlank(s.lines[last + 1]) and
     (last + 1 < s.codeLines): inc last
  elif first > 0 and isBlank(s.lines[first - 1]): dec first
  s.lines = s.lines[0 ..< first] & s.lines[last + 1 .. ^1]
  s.join

# ---------------------------------------------------------------- renames

type Edit = tuple[line, start, len: int, repl: string]   ## one replacement in a line

proc applyEdits(s: var Src, edits: seq[Edit]) =
  ## Applies replacements, last first so positions stay valid.
  var e = edits
  e.sort(proc(a, b: Edit): int =
    if a.line != b.line: cmp(b.line, a.line) else: cmp(b.start, a.start))
  for x in e:
    s.lines[x.line] = s.lines[x.line][0 ..< x.start] & x.repl & s.lines[x.line][x.start + x.len .. ^1]

proc renameHandler*(src, oldName, newName: string): string =
  ## Renames the proc and every identifier use of it (calls, other references).
  ## Member accesses (`x.oldName`) are left alone. This works on tokens, not on
  ## scopes: a local variable or a parameter with the same name is renamed too.
  ## Spellings that differ only in style (`oldname`) match, as in Nim. That is
  ## right for the generated handler names it is meant for; it is not a general
  ## rename.
  var s = split(src)
  var edits: seq[Edit]
  for t in tokenize(s):
    if t.kind == tkIdent and sameIdent(s.text(t), oldName) and
       not (t.start > 0 and s.lines[t.line][t.start - 1] == '.'):
      edits.add (t.line, t.start, t.len, newName)
  s.applyEdits edits
  s.join

const RoutineKw = ["proc", "func", "method", "iterator", "template", "macro", "converter", "do"]

proc formReceivers(s: Src, toks: seq[Tok], lo, hi: int, formType, unitName: string):
    tuple[names: seq[string], bodyStart: int] =
  ## The parameters of the routine whose header starts at token `lo` that are of
  ## `formType` (`self: Form1`, `f: var Form1`, `a: Other, b: Form1`), and the index
  ## of the first token after the parameter list.
  result.bodyStart = hi + 1
  var i = lo
  while i <= hi and not (toks[i].kind == tkPunct and s.text(toks[i]) == "("):
    if toks[i].kind == tkOperator and s.text(toks[i]) == "=": return   # no parameters
    inc i
  var depth = 0
  var names, typ: seq[string]
  var inType, inDefault = false
  template flush() =
    let offset = int(typ.len > 0 and typ[0] == "var")
    if inType and ((typ.len == offset + 1 and sameIdent(typ[^1], formType)) or
        (typ.len == offset + 3 and typ[offset+1] == "." and
         sameIdent(typ[offset], unitName) and sameIdent(typ[^1], formType))):
      result.names.add names
    names.setLen 0
    typ.setLen 0
    inType = false
    inDefault = false
  while i <= hi:
    let t = toks[i]
    let tx = s.text(t)
    inc i
    if t.kind in {tkPunct, tkOperator}:
      if tx in ["(", "[", "{"]: inc depth
      elif tx in [")", "]", "}"]:
        dec depth
        if depth <= 0:
          flush()
          result.bodyStart = i
          return
      elif depth == 1 and tx == ":" and not inDefault: inType = true
      elif depth == 1 and tx in [",", ";"]: flush()
      elif depth == 1 and tx == "=": inDefault = true
      elif depth == 1 and inType and not inDefault and tx == ".": typ.add tx
    elif depth == 1 and not inDefault and t.kind in {tkIdent, tkKeyword, tkType}:
      if inType: typ.add tx
      elif t.kind == tkIdent: names.add tx

proc shadowed(s: Src, toks: seq[Tok], lo, hi: int, name: string): bool =
  ## Whether `name` is declared again in the tokens `lo .. hi`: by `let`/`var`/
  ## `const`/`for`, as a parameter of a nested routine, `do` or `=>` lambda, or by
  ## `as`. Scope is not tracked: any redeclaration in the routine counts.
  var decl, hdr = false        # in a declaration list / a nested routine header
  var depth = 0
  var prevLine = -1
  var prevText = ""
  for i in lo .. min(hi, toks.high):
    let t = toks[i]
    if t.kind in {tkText, tkComment, tkDocComment, tkString, tkChar, tkPragma, tkNumber}: continue
    let tx = s.text(t)
    if (decl or hdr) and t.line != prevLine and depth <= 0 and prevText notin [",", "let", "var", "const"]:
      decl = false
      hdr = false
    prevLine = t.line
    prevText = tx
    if t.kind == tkKeyword:
      if tx in ["let", "var", "const", "for"]:
        if not hdr:
          decl = true
          depth = 0
        continue
      if tx in RoutineKw:
        hdr = true
        decl = false
        depth = 0
        continue
      if tx == "as":
        var j = i + 1
        while j <= hi and j < toks.len and toks[j].kind == tkText: inc j
        if j <= hi and j < toks.len and toks[j].kind == tkIdent and sameIdent(s.text(toks[j]), name):
          return true
      if tx == "in": decl = false
    if decl or hdr:
      if tx in ["(", "[", "{"]: inc depth
      elif tx in [")", "]", "}"]: dec depth
      elif tx == "=" and depth <= 0:
        decl = false
        hdr = false
      elif tx == ":" and depth <= 0 and decl: decl = false
      elif t.kind == tkIdent and sameIdent(tx, name): return true
    if tx == "=>":
      var j = i - 1
      while j >= lo and toks[j].line == t.line:
        if toks[j].kind == tkIdent and sameIdent(s.text(toks[j]), name): return true
        dec j

proc renameComponentRefs*(src, oldName, newName: string, formType = "", unitName = ""): string =
  ## Renames `self.oldName` / `f.oldName`. With `formType` the receiver is resolved
  ## routine by routine: it must be a parameter of that routine whose type is
  ## `formType` (`self: Form1`, `f: var Form1`). The same name used in another
  ## routine for another type, a name outside any routine, and a name the routine
  ## declares again (`let f = ...`, `for f in`, a nested routine's or lambda's
  ## parameter, `as f`) are left alone. Without `formType` any `x.oldName` is
  ## renamed. Strings and comments are skipped, and only whole identifiers match.
  ## Token level: a receiver that is not a plain name (`Form1(x).oldName`) or an
  ## alias (`let f = self; f.oldName`) is not found, and only top-level routines
  ## (column 0) are looked at.
  var s = split(src)
  let toks = tokenize(s)
  var edits: seq[Edit]

  proc scan(lo, hi: int, recv: seq[string]) =
    for i in lo .. hi:
      let t = toks[i]
      if t.kind != tkIdent or t.start == 0 or not sameIdent(s.text(t), oldName): continue
      let l = s.lines[t.line]
      if l[t.start - 1] != '.': continue
      var e = t.start - 1                       # end of the receiver
      var b = e
      while b > 0 and isIdentByte(l[b - 1]): dec b
      if b == e or (b > 0 and l[b - 1] == '.'): continue   # chained: a.b.old is not ours
      if formType.len > 0 and not recv.anyIt(sameIdent(it, l[b ..< e])): continue
      edits.add (t.line, t.start, t.len, newName)

  if formType.len == 0:
    scan(0, toks.high, @[])
  else:
    var cursor = 0
    for p in parseProcsCached(src, s):
      while cursor < toks.len and toks[cursor].line < p.first: inc cursor
      var hi = cursor
      while hi < toks.len and toks[hi].line <= p.last: inc hi
      dec hi
      if hi < cursor: continue
      let hdr = formReceivers(s, toks, cursor, hi, formType, unitName)
      var recv: seq[string]
      for n in hdr.names:
        if not shadowed(s, toks, hdr.bodyStart, hi, n): recv.add n
      if recv.len > 0: scan(hdr.bodyStart, hi, recv)
      cursor = hi + 1
  s.applyEdits edits
  s.join

# ---------------------------------------------------------------- imports

proc renameImport*(src, oldUnit, newUnit: string, dir = ""): string =
  ## Updates `import oldUnit`, `import a, oldUnit`, `import dir/[oldUnit, b]`
  ## (as the last path part) and `from oldUnit import x` to the new name.
  ## Longer paths such as `oldUnit/sub` and other identifiers are not touched.
  ## Inside brackets the path before them counts too.
  ## `dir` is the folder the unit is imported from when it is not the folder of
  ## the file (`sub`, `../x`): `import sub/oldUnit` is then the import of the unit.
  var s = split(src)
  var edits: seq[Edit]
  var inImport = false
  var depth = 0
  var path = ""                  # the module path written since the last `,` or bracket
  var prefixes: seq[string]      # the folders of the open brackets, outermost first
  var afterFrom = false          # in `from <module>`, before its `import`
  var fromNames = false          # after that `import`: the names are not modules
  var lastText = ""
  var prevLine = -1
  let toks = tokenize(s)
  for t in toks:
    if t.line != prevLine:
      # a new line: an import statement goes on after a trailing comma or an open bracket
      if prevLine >= 0 and not (inImport and (lastText == "," or depth > 0)):
        inImport = false
      prevLine = t.line
    let txt = s.text(t)
    if t.kind == tkKeyword and t.start == leadingIndent(s.lines[t.line]).len and
       txt in ["import", "export", "from", "include"]:
      inImport = true
      depth = 0
      path = ""
      prefixes.setLen 0
      afterFrom = txt == "from"
      fromNames = false
      lastText = txt
      continue
    if not inImport:
      continue
    if t.kind in {tkComment, tkDocComment}: continue
    lastText = txt
    if t.kind == tkPunct or t.kind == tkOperator:
      for c in txt:
        case c
        of '[':
          inc depth
          var folder = path
          folder.removeSuffix('/')
          if prefixes.len > 0: folder = prefixes[^1] & "/" & folder
          prefixes.add folder
          path = ""
        of ']':
          if depth > 0: dec depth
          if prefixes.len > 0: discard prefixes.pop()
          path = ""
        of ',': path = ""
        else: path.add c
    if t.kind == tkIdent and txt == oldUnit and not fromNames:
      let l = s.lines[t.line]
      let after = t.start + t.len
      let nextCh = if after < l.len: l[after] else: ' '
      let prevCh = if t.start > 0: l[t.start - 1] else: ' '
      let prev2 = if t.start > 1: l[t.start - 2] else: ' '
      let before = l[0 ..< t.start]
      let startsPath =
        if prefixes.len > 0:
          # `sub/[old]`: the folder is the one of the brackets plus what precedes the name
          var folder = prefixes[^1] & "/" & path
          folder.removeSuffix('/')
          folder.removePrefix("./")
          if folder == ".": folder = ""
          folder == dir
        elif dir.len > 0:
          before.endsWith(dir & "/") and
            (before.len == dir.len + 1 or before[before.len - dir.len - 2] in {' ', ',', '[', '\t'})
        else: prevCh in {' ', ',', '[', '\t'} or (prevCh == '/' and prev2 == '.')
      if startsPath and nextCh != '/':
        edits.add (t.line, t.start, t.len, newUnit)
    if afterFrom and txt == "import":
      afterFrom = false
      fromNames = true
    if t.kind notin {tkPunct, tkOperator}:
      if t.kind == tkKeyword: path = ""      # `as`, `except`, `import`
      else: path.add txt.strip
  s.applyEdits edits
  s.join

const tripleQuote = "\"\"\""

proc literalValue(lit: string): tuple[ok, raw: bool, value, triplePrefix: string] =
  ## Decode the path and keep the opening delimiter of a triple-quoted string.
  var body = lit
  if body.len >= 1 and body[0] in {'r', 'R'}:
    result.raw = true
    body = body[1 .. ^1]
  if body.startsWith(tripleQuote):
    if body.len < 6 or not body.endsWith(tripleQuote): return
    var start = 3
    # Nim skips a newline immediately after the opening quotes and optional spaces.
    var newline = start
    while body[newline] in {' ', '\t'}: inc newline
    if body[newline] == '\r' and body[newline + 1] == '\n': inc newline
    if body[newline] == '\n': start = newline + 1
    result.triplePrefix = lit[0 ..< lit.len - body.len + start]
    result.value = body[start ..< body.len - 3].replace("\r\n", "\n")
    result.ok = true
    return
  if body.len < 2 or body[0] != '"' or body[^1] != '"':
    return
  body = body[1 ..< body.len - 1]
  if result.raw:
    if '"' in body.replace("\"\"", ""): return
    result.value = body.replace("\"\"", "\"")
  else:
    var i = 0
    while i < body.len:
      if body[i] == '\\':
        if i + 1 >= body.len or body[i + 1] notin {'\\', '"'}: return
        result.value.add body[i + 1]
        i += 2
      else:
        result.value.add body[i]
        inc i
  result.ok = true

proc renameLoadFormPath*(src, oldNfm, newNfm: string): string =
  ## Update the file name in a loadForm call, including raw and triple-quoted paths.
  let s = split(src)
  let cls = classifyLines(s.lines)
  var offsets = newSeq[int](s.lines.len)
  for i in 1 ..< offsets.len:
    offsets[i] = offsets[i - 1] + s.lines[i - 1].len + s.eol.len
  var copied = 0
  for i, line in s.lines:
    if cls[i] == lcCode and line.isLoadForm:
      let (_, path, pathEnd) = s.loadFormHeader(i)
      if pathEnd.len == 0: continue
      let first = offsets[path.line] + path.start
      let last = offsets[pathEnd.line] + pathEnd.start + pathEnd.len
      let lit = literalValue(src[first ..< last])
      if lit.ok and lit.value == oldNfm:
        let repl =
          if lit.triplePrefix.len > 0 and tripleQuote notin newNfm:
            lit.triplePrefix & newNfm & tripleQuote
          elif lit.raw and '"' notin newNfm: "r\"" & newNfm & "\""
          else: "\"" & newNfm.replace("\\", "\\\\").replace("\"", "\\\"") & "\""
        result.add src[copied ..< first]
        result.add repl
        copied = last
  result.add src[copied .. ^1]
