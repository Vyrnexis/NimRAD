## Code insight without a window: the candidates of Ctrl+Space completion, the
## code templates of Ctrl+J and the signatures behind Ctrl+Shift+Space. Pure
## functions of text and plain data, so they are tested without the IDE
## (`tcodeinsight`); the popup and the editor glue are `codepicker` and
## `codecmds`.
##
## Completion: the identifier before the caret is the prefix; candidates match
## it by `styleKey` (first letter exact, the rest ignoring case and
## underscores). After `self.` (or the form's own name), or `<component>.`, the candidates are the members
## handed in by the caller (the form's components, the properties and events of
## the class); anywhere else they are, in this order of preference, the
## identifiers of the unit, the form's components, the nimvcl symbols and the
## Nim keywords.
##
## `candidatePoolAt` knows more of the unit (`fastsyms`): the parameters and
## locals of the routine around the caret (never those of another routine),
## the unit's declarations with their types, the exported declarations of the
## other units of the project, and after `value.` the fields (inherited ones
## too) and the routines that take the type of `value` first (UFCS). `rank`
## also offers camel-hump matches (`btnC`: `button1Click`) after the prefix
## matches when the word has an upper-case letter after its first one.
##
## Templates: the code of a template is plain text, `|` marks where the caret
## goes (the first one; none: the end), the lines after the first are indented
## by the indent of the line the template starts on, and every group of two
## leading spaces in the template is one indent unit of the editor.

import std/[strutils, sets, algorithm, os, unicode]
import nimvcl/controls/nimlexer
import ./[nimsource, symbolindex, fuzzy, fastsyms]

const
  MaxCandidates* = 400
  CaretMark* = '|'

type
  CandKind* = enum
    ckMember, ckUnit, ckComponent, ckLsp, ckSymbol, ckKeyword, ckWord   ## in order of preference

  Candidate* = object
    text*: string
    kind*: CandKind
    detail*: string          ## the type of a member; "" otherwise

  Member* = tuple[name, detail: string]

  ComponentInfo* = object
    ## One named component of the form and what can follow its name.
    name*: string
    isForm*: bool            ## the form itself: `self.`
    members*: seq[Member]    ## its published properties and events

  Word* = object
    start*: int              ## column where the identifier before the caret starts
    prefix*: string
    dotted*: bool            ## a `.` comes right before the identifier
    qualifier*: string       ## the identifier before that dot ("" when none)

  CodeTemplate* = object
    name*, description*, code*: string

  Expansion* = object
    text*: string            ## to insert at the start of the word
    caretLine*: int          ## the caret, relative to the start of `text`
    caretCol*: int           ## (column counted from the line start; for line 0 from the insert point)

  Signature* = object
    text*: string            ## `proc foo(a: int, b: string): bool`
    params*: seq[string]

# ------------------------------------------------------------------ words

func wordBefore*(line: string, col: int): Word =
  ## The identifier that ends at `col`, and what stands before it.
  let c = clamp(col, 0, line.len)
  var a = c
  while a > 0 and isIdentByte(line[a - 1]): dec a
  result.start = a
  result.prefix = line[a ..< c]
  if a > 0 and line[a - 1] == '.':
    result.dotted = true
    var q = a - 1
    let e = q
    while q > 0 and isIdentByte(line[q - 1]): dec q
    result.qualifier = line[q ..< e]

proc inCommentOrString*(h: Highlighter, state: LexState, text: string, col: int): bool =
  ## Probe just the caret line using the lexer's state on entry.
  if col < 0: return false
  # the text before the caret and a blank: inside a comment or a string the
  # blank belongs to it, after one it does not
  let probe = text[0 ..< min(col, text.len)] & ' '
  var toks: seq[Token]
  discard h.lexLine(probe, state, toks)
  let at = probe.high
  for t in toks:
    if at >= t.start and at < t.start + t.len:
      return t.kind in {tkComment, tkDocComment, tkString}
  false

proc inCommentOrString*(src: string, line, col: int): bool =
  ## The caret at `line`, `col` of `src` stands inside a comment (line, block
  ## or doc comment) or a string literal (normal, raw, triple-quoted, also
  ## one that goes on over several lines). Right after the closing quote of a
  ## string or the `]#` of a block comment is outside. As `NimHighlighter` lexes.
  if line < 0 or col < 0: return false
  let h = newNimHighlighter()
  var state: LexState = 0
  var toks: seq[Token]
  var ln = 0
  var p = 0
  while ln < line:                     # the state at the start of `line`
    let e = src.find('\n', p)
    if e < 0: return false             # no such line
    toks.setLen 0
    state = h.lexLine(src[p ..< e].strip(chars = {'\r'}, leading = false), state, toks)
    p = e + 1
    inc ln
  var e = src.find('\n', p)
  if e < 0: e = src.len
  let text = src[p ..< e].strip(chars = {'\r'}, leading = false)
  h.inCommentOrString(state, text, col)

func autoCompleteTrigger*(line: string, col, minChars: int): tuple[trigger: bool, immediate: bool] =
  ## Whether typing that left the caret at `col` of `line` opens the
  ## completion list by itself: at once right after a `.` that follows an
  ## identifier (`self.`, `Button1.`), after a pause when the identifier
  ## before the caret has at least `minChars` characters (a number does not).
  let c = clamp(col, 0, line.len)
  if c == 0: return (false, false)
  if line[c - 1] == '.':
    var a = c - 1
    while a > 0 and isIdentByte(line[a - 1]): dec a
    if a < c - 1 and line[a] notin {'0'..'9'}:
      return (true, true)
    return (false, false)
  var a = c
  while a > 0 and isIdentByte(line[a - 1]): dec a
  if c - a >= max(minChars, 1) and line[a] notin {'0'..'9'}:
    return (true, false)
  (false, false)

func looseKey(s: string): string =
  ## `s` without case and underscores: what completion matches by, so `button`
  ## also offers `Button` (Delphi's completion ignores case too).
  for ch in s:
    if ch != '_': result.add ch.toLowerAscii

func startsWithStyle*(text, prefix: string): bool =
  ## `prefix` is the start of `text`, ignoring case and underscores.
  prefix.len == 0 or text.looseKey.startsWith(prefix.looseKey)

# -------------------------------------------------------------- candidates

proc unitIdents*(src: string): seq[string] =
  ## The identifiers the code uses, by first appearance, spelled as written;
  ## comments, strings and keywords are not among them.
  let h = newNimHighlighter()
  var state = 0
  var toks: seq[Token]
  var seen = initHashSet[string]()
  for raw in src.split('\n'):
    let line = raw.strip(chars = {'\r'}, leading = false)
    toks.setLen 0
    state = h.lexLine(line, state, toks)
    for t in toks:
      if t.kind == tkIdent:
        let w = line[t.start ..< min(t.start + t.len, line.len)]
        if w.len > 0 and w notin seen:
          seen.incl w
          result.add w

var symbolNames: seq[string]

proc nimvclSymbols*(): seq[string] =
  ## The exported names of nimvcl (from the generated index), once.
  if symbolNames.len == 0:
    var seen = initHashSet[string]()
    for (_, names) in symbolIndexData:
      for n in names.split(' '):
        if n.len > 1 and n notin seen and n[0] in IdentStartChars:
          seen.incl n
          symbolNames.add n
  symbolNames

func isHumpStart(s: string, i: int): bool =
  ## Where a word starts in `s`: `fooBar`, `foo_bar`, `button1`.
  if i == 0: return true
  let p = s[i - 1]
  let c = s[i]
  (p == '_' and c != '_') or (c in {'A'..'Z'} and p in {'a'..'z', '0'..'9'}) or
    (c in {'0'..'9'} and p notin {'0'..'9'})

func humpWanted(prefix: string): bool =
  ## Camel humps are tried for a word with an upper-case letter after the
  ## first one (`btnC`, `sG`): a lower-case word only matches as a prefix.
  for i in 1 ..< prefix.len:
    if prefix[i] in {'A'..'Z'}: return true
  false

func humpSegments(prefix: string): seq[string] =
  ## `btnC` -> `btn`, `C`; `str_gr` -> `str`, `gr`.
  for i, ch in prefix:
    if ch == '_':
      if result.len == 0 or result[^1].len > 0: result.add ""
      continue
    if result.len == 0 or (i > 0 and ch in {'A'..'Z'} and result[^1].len > 0): result.add ""
    result[^1].add ch
  if result.len > 0 and result[^1].len == 0: result.setLen(result.len - 1)

func letterFits(want, got: char): bool =
  if want in {'A'..'Z'}: got == want else: got.toLowerAscii == want

func humpMatch(segs: openArray[string], text: string): bool =
  ## Each segment of `prefix` (see `humpSegments`) starts a word of `text`,
  ## in order, the first one the first word; the rest of a segment are letters
  ## of that word in order (`btn` in `button`).
  if segs.len == 0 or text.len == 0: return false
  var at = 0                      # where the next segment may start
  for si, seg in segs:
    var placed = false
    var start = at
    while start < text.len and not placed:
      if text.isHumpStart(start) and
         (if si == 0: seg[0].toLowerAscii == text[0].toLowerAscii else: letterFits(seg[0], text[start])):
        var j = start + 1
        var k = 1
        while k < seg.len and j < text.len and not text.isHumpStart(j):
          if letterFits(seg[k], text[j]): inc k
          inc j
        if k == seg.len:
          placed = true
          at = j
          while at < text.len and not text.isHumpStart(at): inc at
          break
      if si == 0: break           # the first segment is the first word
      inc start
    if not placed: return false
  true

proc humpScore(prefix: string, segs: openArray[string], text: string): tuple[ok: bool, score: int] =
  ## A camel-hump match of `prefix` in `text` (the first letter the same) and
  ## how good it is (higher is better).
  if text.len == 0 or prefix.len == 0 or text[0].toLowerAscii != prefix[0].toLowerAscii:
    return
  let strict = fuzzyMatch(prefix, text, strict = true)
  if strict.ok and strict.hits.len > 0 and strict.hits[0] == 0:
    return (true, strict.score + 100)
  if humpMatch(segs, text):
    let loose = fuzzyMatch(prefix, text)
    return (true, (if loose.ok: loose.score else: 0))

proc rank*(cands: seq[Candidate], prefix: string): seq[Candidate] =
  ## The candidates that match `prefix`: one that is the same identifier as the
  ## prefix first (so `Button1` stays offered next to `Button10`), then by kind,
  ## then the shorter name, then alphabetical; a name that is the same
  ## identifier as an earlier one is left out. When `prefix` has an upper-case
  ## letter after its first one, camel-hump matches (`btnC`: `button1Click`)
  ## follow all the prefix matches, by kind, then by how well they match.
  let loose = prefix.looseKey
  let exactKey = if prefix.len > 0: prefix.styleKey else: ""
  let humps = humpWanted(prefix)
  let segs = if humps: humpSegments(prefix) else: @[]
  var seen = initHashSet[string]()
  var keep: seq[tuple[cand: Candidate, isExact: bool]]
  var hump: seq[(Candidate, int)]
  for c in cands:
    if c.text.len == 0: continue
    let k = c.text.styleKey
    if k in seen: continue
    if c.text.looseKey.startsWith(loose):
      seen.incl k
      keep.add (c, exactKey.len > 0 and k == exactKey)
    elif humps:
      let (ok, score) = humpScore(prefix, segs, c.text)
      if ok:
        seen.incl k
        hump.add (c, score)
  keep.sort(proc(a, b: tuple[cand: Candidate, isExact: bool]): int =
    if exactKey.len > 0:               # the word as typed is a name: it comes first
      result = cmp(not a.isExact, not b.isExact)
    if result == 0: result = cmp(ord(a.cand.kind), ord(b.cand.kind))
    if result == 0:                    # the prefix as typed (case included) first
      result = cmp(not a.cand.text.startsWith(prefix), not b.cand.text.startsWith(prefix))
    if result == 0: result = cmp(a.cand.text.len, b.cand.text.len)
    if result == 0: result = cmp(a.cand.text, b.cand.text))
  hump.sort(proc(a, b: (Candidate, int)): int =
    result = cmp(ord(a[0].kind), ord(b[0].kind))
    if result == 0: result = cmp(b[1], a[1])
    if result == 0: result = cmp(a[0].text.len, b[0].text.len)
    if result == 0: result = cmp(a[0].text, b[0].text))
  result = newSeqOfCap[Candidate](min(keep.len + hump.len, MaxCandidates))
  for item in keep:
    if result.len >= MaxCandidates: break
    result.add item.cand
  for (c, _) in hump:
    if result.len >= MaxCandidates: break
    result.add c

proc candidatePool*(src: string, w: Word, comps: seq[ComponentInfo]): seq[Candidate] =
  ## Every candidate for the word at the caret, whatever its prefix, unranked.
  ## It depends on what stands before the word (a qualifier or not) but not on
  ## the prefix, so a popup builds it once and `rank`s it while typing.
  var member = false
  if w.dotted and w.qualifier.len > 0:
    for c in comps:
      let isSelf = c.isForm and (w.qualifier == "self" or c.name.sameIdent(w.qualifier))
      if isSelf or (not c.isForm and c.name.sameIdent(w.qualifier)):
        member = true
        for (n, d) in c.members: result.add Candidate(text: n, kind: ckMember, detail: d)
        if isSelf:
          for o in comps:
            if not o.isForm: result.add Candidate(text: o.name, kind: ckComponent)
        break
  if not member:
    for n in unitIdents(src): result.add Candidate(text: n, kind: ckUnit)
    if not w.dotted:
      for c in comps: result.add Candidate(text: c.name, kind: ckComponent)
    for n in nimvclSymbols(): result.add Candidate(text: n, kind: ckSymbol)
    if not w.dotted:
      for k in NimKeywords: result.add Candidate(text: k, kind: ckKeyword)

const TopScope = high(int)

func isLocal(s: FastSym): bool =
  s.kind in {fskParam, fskLet, fskVar, fskConst} and s.scopeTo != TopScope

func localVisible(s: FastSym, line: int): bool =
  ## A parameter or local of the routine around `line`, declared by then.
  s.isLocal and line >= s.scopeFrom and line <= s.scopeTo and
    (s.kind == fskParam or s.line <= line)

proc exportedTypes(f: FileSyms): HashSet[string] =
  for s in f.syms:
    if s.kind.isTypeKind and s.scopeTo == TopScope and s.exported: result.incl s.norm

iterator exportedDecls(f: FileSyms): FastSym =
  ## The top-level declarations another unit sees: marked with `*`, and the
  ## members of an exported enum.
  let types = exportedTypes(f)
  for s in f.syms:
    if s.scopeTo != TopScope or s.kind == fskField: continue
    if s.exported or (s.kind == fskEnumMember and
       (if s.containerNorm.len > 0: s.containerNorm else: s.container.styleKey) in types):
      yield s

proc candidatePoolAt*(cur: FileSyms, line: int, w: Word, comps: seq[ComponentInfo],
                      projectFiles: openArray[FileSyms] = []): seq[Candidate] =
  ## Like `candidatePool`, with what `fastsyms` knows of the unit at the 0-based
  ## `line` of the caret and of the other units of the project
  ## (`projectFiles`). After `value.`: the members of the component (or of
  ## the form) it names, and the fields and UFCS routines of the type of
  ## `value`. Anywhere else: the parameters and locals visible at the line
  ## (never those of another routine), the unit's declarations (with their
  ## types), the rest of the unit's identifiers, the form's components, the
  ## exported names of the other units, the nimvcl symbols and the keywords.
  var member = false
  if w.dotted and w.qualifier.len > 0:
    for c in comps:
      let isSelf = c.isForm and (w.qualifier == "self" or c.name.sameIdent(w.qualifier))
      if isSelf or (not c.isForm and c.name.sameIdent(w.qualifier)):
        member = true
        for (n, d) in c.members: result.add Candidate(text: n, kind: ckMember, detail: d)
        if isSelf:
          for o in comps:
            if not o.isForm: result.add Candidate(text: o.name, kind: ckComponent)
        break
    var allFiles = @[cur]
    for f in projectFiles: allFiles.add f
    let typ = resolveReceiverType(cur, w.qualifier, line, allFiles)
    if typ.len > 0:
      for s in membersOfType(typ, allFiles):
        member = true
        result.add Candidate(text: s.name, kind: ckMember, detail: typeDetail(s))
  if member: return
  if not w.dotted:
    # the parameters and locals of this routine, the nearest declaration first
    var locals: seq[FastSym]
    for s in cur.syms:
      if s.localVisible(line): locals.add s
    locals.sort(proc(a, b: FastSym): int = cmp(b.line, a.line))
    for s in locals: result.add Candidate(text: s.name, kind: ckUnit, detail: typeDetail(s))
    for s in cur.syms:
      if s.scopeTo == TopScope and s.kind != fskField:
        result.add Candidate(text: s.name, kind: ckUnit, detail: typeDetail(s))
  # the other identifiers of the unit, but not the locals of other routines
  var hidden = initHashSet[string]()
  var shown = initHashSet[string]()
  for s in cur.syms:
    if s.isLocal and not s.localVisible(line): hidden.incl s.norm
    elif s.isLocal or s.scopeTo == TopScope: shown.incl s.norm
  for n in cur.idents:
    let k = n.styleKey
    if k in hidden and k notin shown: continue
    result.add Candidate(text: n, kind: ckUnit)
  if not w.dotted:
    for c in comps: result.add Candidate(text: c.name, kind: ckComponent)
    for f in projectFiles:
      for s in f.exportedDecls:
        result.add Candidate(text: s.name, kind: ckUnit, detail: typeDetail(s))
  for n in nimvclSymbols(): result.add Candidate(text: n, kind: ckSymbol)
  if not w.dotted:
    for k in NimKeywords: result.add Candidate(text: k, kind: ckKeyword)

proc candidatePoolAt*(src: string, line: int, w: Word, comps: seq[ComponentInfo],
                      projectFiles: openArray[FileSyms] = []): seq[Candidate] =
  candidatePoolAt(extractNimSyms(src), line, w, comps, projectFiles)

proc mergeLspCandidates*(localPool, lspItems: seq[Candidate]): seq[Candidate] =
  ## `localPool` followed by the items of the language server that name no
  ## identifier of it (by `styleKey`, also among themselves): what the IDE
  ## knows in memory (the form's components, the unit's names) always wins.
  result = localPool
  var seen = initHashSet[string]()
  for c in localPool: seen.incl c.text.styleKey
  for c in lspItems:
    if c.text.len == 0: continue
    let k = c.text.styleKey
    if k in seen: continue
    seen.incl k
    result.add c

proc candidatesFor*(src: string, w: Word, comps: seq[ComponentInfo]): seq[Candidate] =
  ## The ranked candidates for the word at the caret.
  rank(candidatePool(src, w, comps), w.prefix)

# --------------------------------------------------------------- templates

const BuiltinTemplates* = [
  CodeTemplate(name: "proc", description: "procedure", code: "proc |() =\n  discard"),
  CodeTemplate(name: "func", description: "function without side effects", code: "func |() =\n  discard"),
  CodeTemplate(name: "if", description: "if", code: "if |:\n  discard"),
  CodeTemplate(name: "ife", description: "if ... else", code: "if |:\n  discard\nelse:\n  discard"),
  CodeTemplate(name: "for", description: "for ... in", code: "for | in :\n  discard"),
  CodeTemplate(name: "fori", description: "for i in 0 ..< n", code: "for i in 0 ..< |:\n  discard"),
  CodeTemplate(name: "while", description: "while", code: "while |:\n  discard"),
  CodeTemplate(name: "case", description: "case ... of ... else", code: "case |\nof :\n  discard\nelse:\n  discard"),
  CodeTemplate(name: "try", description: "try ... except", code: "try:\n  |\nexcept CatchableError:\n  discard"),
  CodeTemplate(name: "tryf", description: "try ... finally", code: "try:\n  |\nfinally:\n  discard"),
  CodeTemplate(name: "when", description: "when", code: "when |:\n  discard"),
  CodeTemplate(name: "block", description: "block", code: "block |:\n  discard"),
  CodeTemplate(name: "obj", description: "type ... = ref object", code: "type\n  | = ref object\n    discard"),
  CodeTemplate(name: "echo", description: "echo", code: "echo |"),
  CodeTemplate(name: "openfile", description: "Open a text file into a memo",
    code: "if self.OpenDialog1.executeModal():\n  self.Memo1.text = readFile(self.OpenDialog1.fileName)|"),
  CodeTemplate(name: "savefile", description: "Save memo text after confirmation",
    code: "if self.SaveDialog1.executeModal():\n  writeFile(self.SaveDialog1.fileName, self.Memo1.text)|"),
  CodeTemplate(name: "pickcolor", description: "Choose a panel colour",
    code: "self.ColorDialog1.color = self.Panel1.color\nif self.ColorDialog1.executeModal():\n  self.Panel1.color = self.ColorDialog1.color|"),
  CodeTemplate(name: "pickfont", description: "Choose a label font",
    code: "self.FontDialog1.font = self.Label1.font\nif self.FontDialog1.executeModal():\n  self.Label1.font = self.FontDialog1.font|"),
  CodeTemplate(name: "syncprogress", description: "Update progress from a track bar",
    code: "self.ProgressBar1.position = self.TrackBar1.position|"),
  CodeTemplate(name: "switchpage", description: "Switch pages from a combo box",
    code: "if self.ComboBox1.itemIndex >= 0:\n  self.PageControl1.activePageIndex = self.ComboBox1.itemIndex|"),
  CodeTemplate(name: "comparetext", description: "Compare two memos",
    code: "self.DiffView1.setTexts(self.Memo1.text, self.Memo2.text)|"),
  CodeTemplate(name: "richtext", description: "Show a paragraph",
    code: "self.RichView1.document = RichDocument(blocks: @[RichBlock(kind: rbParagraph, runs: @[RichRun(text: \"|\")])])"),
  CodeTemplate(name: "discard", description: "discard", code: "discard |")]

proc mergeTemplates*(user: seq[CodeTemplate]): seq[CodeTemplate] =
  ## The built-in templates, a user template of the same name replacing its
  ## built-in; the rest of the user's follow. Sorted by name.
  for t in BuiltinTemplates:
    var replaced = false
    for u in user:
      if u.name.sameIdent(t.name): replaced = true
    if not replaced: result.add t
  var seen = initHashSet[string]()
  for u in user:
    if u.name.len > 0 and u.name.styleKey notin seen:
      seen.incl u.name.styleKey
      result.add u
  result.sort(proc(a, b: CodeTemplate): int = cmp(a.name.toLowerAscii, b.name.toLowerAscii))

proc matching*(templates: seq[CodeTemplate], prefix: string): seq[CodeTemplate] =
  for t in templates:
    if t.name.startsWithStyle(prefix): result.add t

proc exact*(templates: seq[CodeTemplate], name: string): int =
  ## The index of the template called `name` (same identifier), -1 when none.
  if name.len == 0: return -1
  for i, t in templates:
    if t.name.sameIdent(name): return i
  -1

func leadingBlank*(line: string): string =
  var i = 0
  while i < line.len and line[i] in {' ', '\t'}: inc i
  line[0 ..< i]

proc expand*(t: CodeTemplate, baseIndent, unit: string): Expansion =
  ## `t.code` ready to insert where the line has the indent `baseIndent`;
  ## `unit` is one level of indent in the editor (spaces or a tab).
  var out0: seq[string]
  var caretLine = -1
  var caretCol = 0
  let src = t.code.split('\n')
  for i in 0 ..< src.len:
    var line = src[i]
    var n = 0
    while line.len >= 2 * (n + 1) and line[2 * n .. 2 * n + 1] == "  ": inc n
    line = unit.repeat(n) & line[2 * n .. ^1]
    if i > 0: line = baseIndent & line
    if caretLine < 0:
      let p = line.find(CaretMark)
      if p >= 0:
        caretLine = i
        caretCol = p
        line = line[0 ..< p] & line[p + 1 .. ^1]
    out0.add line
  result.text = out0.join("\n")
  if caretLine < 0:
    caretLine = out0.high
    caretCol = out0[^1].len
  result.caretLine = caretLine
  result.caretCol = caretCol

# --------------------------------------------------------- parameter hints

func literalEnd(line: string, i: int): int =
  ## Where the string or character that starts at `i` ends (the index after
  ## it), or `line.len + 1` when it does not end on this line.
  let n = line.len
  if line[i] == '\'':
    if i > 0 and isIdentByte(line[i - 1]): return i + 1       # 1'i32
    var j = i + 1
    if j < n and line[j] == '\\': j += 2
    elif j < n: j += max(runeLenAt(line, j), 1)
    while j < n and j < i + 12 and isIdentByte(line[j]): inc j   # '\x41'
    return if j < n and line[j] == '\'': j + 1 else: i + 1
  if line.continuesWith("\"\"\"", i):
    var p = line.find("\"\"\"", i + 3)
    if p < 0: return n + 1
    p += 3
    while p < n and line[p] == '"': inc p
    return p
  let raw = i > 0 and isIdentByte(line[i - 1])                # r"..", fmt".."
  var j = i + 1
  while j < n:
    if line[j] == '\\' and not raw: inc j
    elif line[j] == '"':
      if raw and j + 1 < n and line[j + 1] == '"': inc j
      else: return j + 1
    inc j
  n + 1

func callAt*(line: string, col: int): tuple[name: string, argIndex: int] =
  ## The call the caret is inside, on this line: the name before the
  ## innermost unclosed `(` and the number of commas before the caret in it.
  ## The name is "" when there is none, or the caret is in a string or comment.
  result = ("", 0)
  let n = min(col, line.len)
  var open: seq[tuple[at, commas: int]] = @[]   # the brackets not closed yet
  var i = 0
  while i < n:
    case line[i]
    of '"', '\'':
      i = literalEnd(line, i)
      if i > n: return
      continue
    of '#':
      if not (line.continuesWith("#[", i) or line.continuesWith("##[", i)): return
      let doc = line[i + 1] == '#'           # `##[ .. ]##`
      i += (if doc: 3 else: 2)
      var depth = 1                          # a comment in the line, nested ones too
      while i < n and depth > 0:
        if line.continuesWith("#[", i):
          inc depth
          i += 2
        elif line.continuesWith("]#", i):
          dec depth
          i += 2
        else: inc i
      if doc and i < line.len and line[i] == '#': inc i
      if depth > 0 or i > n: return
      continue
    of '(', '[', '{': open.add (i, 0)
    of ')', ']', '}':
      if open.len > 0: open.setLen open.len - 1
    of ',':
      if open.len > 0: inc open[^1].commas
    else: discard
    inc i
  if open.len == 0 or line[open[^1].at] != '(': return
  var e = open[^1].at
  while e > 0 and line[e - 1] == ' ': dec e
  var a = e
  while a > 0 and isIdentByte(line[a - 1]): dec a
  let name = line[a ..< e]
  if name.len == 0 or name[0] notin IdentStartChars or name in NimKeywords: return
  result = (name, open[^1].commas)

proc signaturesOf*(src, name: string): seq[Signature] =
  ## The declarations of `name` in `src` (proc, func, method, template,
  ## iterator, macro, converter), as `kind name(params): result`.
  if name.len == 0: return
  let lines = src.split('\n')
  let classes = classifyLines(lines)
  for ln in 0 ..< lines.len:
    if classes[ln] != lcCode: continue
    let s = lines[ln].strip(chars = {'\r'}, leading = false).strip(trailing = false)
    var kind = ""
    for k in RoutineWords:
      if s.startsWith(k & " "): kind = k
    if kind.len == 0: continue
    var p = kind.len
    while p < s.len and s[p] == ' ': inc p
    let a = p
    while p < s.len and isIdentByte(s[p]): inc p
    if not s[a ..< p].sameIdent(name): continue
    if p < s.len and s[p] == '*': inc p
    # the rest of the declaration up to the end of the parameter list, over a few lines
    var rest = s[p .. ^1]
    var extra = 1
    while rest.count('(') > rest.count(')') and ln + extra < lines.len and extra < 6:
      rest.add " " & lines[ln + extra].strip
      inc extra
    var open = rest.find('(')
    if open < 0 or rest[0 ..< open].strip.len > 0 and not rest[0 ..< open].strip.startsWith("["):
      continue
    open = rest.find('(')
    var depth = 0
    var close = -1
    var params: seq[string]
    var cur = ""
    for i in open ..< rest.len:
      let c = rest[i]
      if c in {'(', '[', '{'}:
        inc depth
        if depth == 1: continue
      elif c in {')', ']', '}'}:
        dec depth
        if depth == 0:
          close = i
          break
      if depth == 1 and c == ',':
        params.add cur.strip
        cur = ""
      else: cur.add c
    if close < 0: continue
    if cur.strip.len > 0: params.add cur.strip
    var res = ""
    let tail = rest[close + 1 .. ^1].strip
    if tail.startsWith(":"):
      var e = tail.find(" =")
      if e < 0: e = tail.find("{.")
      if e < 0: e = tail.len
      res = ": " & tail[1 ..< e].strip
    result.add Signature(text: kind & " " & s[a ..< p].strip(chars = {'*'}) & "(" & params.join(", ") & ")" & res,
                         params: params)

func routineWord(k: FastSymKind): string =
  case k
  of fskProc: "proc"
  of fskFunc: "func"
  of fskMethod: "method"
  of fskIterator: "iterator"
  of fskConverter: "converter"
  of fskTemplate: "template"
  of fskMacro: "macro"
  else: ""

func signatureOfSym(s: FastSym): tuple[ok: bool, sig: Signature] =
  ## `kind name(params): result` of a routine with a parameter list.
  let pp = paramsPart(s.signature)
  if not pp.startsWith("("): return
  var depth = 0
  var close = -1
  for i, ch in pp:
    if ch in {'(', '[', '{'}: inc depth
    elif ch in {')', ']', '}'}:
      dec depth
      if depth == 0:
        close = i
        break
  if close < 0: return
  let params = splitParams(pp[1 ..< close])
  (true, Signature(text: routineWord(s.kind) & " " & s.name & "(" & params.join(", ") & ")" &
                         pp[close + 1 .. ^1], params: params))

func sigKey(s: string): string =
  var i = 0
  while i < s.len:
    if s[i] == '{' and i + 1 < s.len and s[i + 1] == '.':
      i += 2
      while i < s.len:
        if s[i] == '.' and i + 1 < s.len and s[i + 1] == '}':
          i += 2
          break
        inc i
    else:
      let ch = s[i]
      if ch == ';': result.add ','
      elif ch notin {' ', '\t'}: result.add ch
      inc i

proc signaturesOfAt*(src, name: string, current: FileSyms,
                     projectFiles: openArray[FileSyms]): seq[Signature] =
  ## The signatures of the routines called `name`: those of `src` (also what
  ## `signaturesOf` reads there) first, then the exported ones of the other
  ## units of the project. Each signature once.
  if name.len == 0: return
  let key = styleKey(name)
  var seen = initHashSet[string]()
  proc push(r: var seq[Signature], s: Signature) =
    let k = sigKey(s.text)
    if k notin seen:
      seen.incl k
      r.add s
  for s in current.syms:
    if s.kind.isRoutine and s.norm == key:
      let (ok, sig) = signatureOfSym(s)
      if ok: result.push sig
  for s in signaturesOf(src, name): result.push s
  for f in projectFiles:
    for s in f.syms:
      if s.kind.isRoutine and s.scopeTo == TopScope and s.exported and s.norm == key:
        let (ok, sig) = signatureOfSym(s)
        if ok: result.push sig

proc signaturesOfAt*(src, name: string, projectFiles: openArray[FileSyms] = []): seq[Signature] =
  if name.len == 0: return
  signaturesOfAt(src, name, extractNimSyms(src), projectFiles)

proc findLocalDefinition*(curFile: string, curSyms: FileSyms, name: string, line: int,
                          qualifier: string, projectFiles: openArray[(string, FileSyms)]):
                         tuple[found: bool, file: string, line, col: int] =
  ## Where `name` (used at the 0-based `line` of `curFile`, after `qualifier.`
  ## when that is not "") is declared, from what `fastsyms` knows, without
  ## asking a server: a parameter or local of the routine around the line
  ## (without a qualifier), a field or UFCS routine of the type of
  ## `qualifier`, an exported declaration of the unit `qualifier` names, a
  ## declaration of the unit, an exported one of another unit. 0-based line
  ## and byte column; `found` false when none.
  let key = styleKey(name)
  if key.len == 0 or not isValidIdent(name): return
  proc at(file: string, s: FastSym): tuple[found: bool, file: string, line, col: int] =
    (true, file, s.line, s.col)
  if qualifier.len == 0:
    var best = -1
    for k, s in curSyms.syms:
      if s.norm == key and s.localVisible(line) and
         (best < 0 or s.line > curSyms.syms[best].line):
        best = k
    if best >= 0: return at(curFile, curSyms.syms[best])
  else:
    var allFiles = @[curSyms]
    for (_, f) in projectFiles: allFiles.add f
    let typ = resolveReceiverType(curSyms, qualifier, line, allFiles)
    if typ.len > 0:
      for m in membersOfType(typ, allFiles):
        if m.norm != key: continue
        for s in curSyms.syms:
          if s == m: return at(curFile, s)
        for (file, f) in projectFiles:
          for s in f.syms:
            if s == m: return at(file, s)
    for (file, f) in projectFiles:              # `unit2.name`
      if file.splitFile.name.sameIdent(qualifier):
        for s in f.exportedDecls:
          if s.norm == key: return at(file, s)
    return                                      # unresolved qualifier: don't jump to unrelated decls
  for fields in [false, true]:                  # declarations before fields
    for s in curSyms.syms:
      if s.scopeTo == TopScope and s.norm == key and (s.kind == fskField) == fields:
        return at(curFile, s)
    for (file, f) in projectFiles:
      if fields:
        for s in f.syms:
          if s.kind == fskField and s.exported and s.norm == key: return at(file, s)
      else:
        for s in f.exportedDecls:
          if s.norm == key: return at(file, s)
