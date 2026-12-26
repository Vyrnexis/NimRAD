## Lexer-aware Nim identifier occurrences, project-wide fallback references,
## conservative rename planning without a language server, rename edit
## validation, and reverse-order text edit application.
##
## Pure Nim: no UI, SDL, nimvcl, or regex imports. Reuses `nimsource` and
## `fastsyms` for Nim identifier rules and scoped symbol extraction.

import std/[os, strutils, algorithm]
import ./[nimsource, fastsyms]

type
  IdentSpan* = object
    line*, col*, endCol*: int

  RefHit* = object
    file*: string
    line*, col*, endCol*: int
    lineText*: string

  TextEditSpan* = object
    line*, col*, endLine*, endCol*: int
    newText*: string

  FileRenamePlan* = object
    file*: string
    edits*: seq[TextEditSpan]

  LexStateKind = enum
    lsNone, lsBlockComment, lsDocBlock, lsTriple

  IdentTok = object
    line*, col*, endCol*: int
    name*: string

func isReservedKeyword(s: string): bool {.inline.} =
  s in NimKeywords or s == "true" or s == "false"

func isValidNimIdent*(name: string): bool =
  ## Valid Nim identifier: non-empty, starts with ASCII letter, contains only
  ## `IdentChars`, no consecutive `__`, no trailing `_`, and not a Nim keyword.
  isValidIdent(name) and name != "true" and name != "false"

func isCodeIdentStart(c: char): bool {.inline.} =
  c in {'a'..'z', 'A'..'Z'} or ord(c) >= 0x80

func isValidQueryIdent(name: string): bool =
  if name.len == 0 or not isCodeIdentStart(name[0]): return false
  for c in name:
    if not isIdentByte(c): return false
  not isReservedKeyword(name)

func utf8ByteLen(c: char): int {.inline.} =
  let b = ord(c)
  if b < 0x80: 1
  elif b >= 0xF0: 4
  elif b >= 0xE0: 3
  elif b >= 0xC0: 2
  else: 1

func scanBlockComment(s: string, start: int, depth: var int, doc: bool): int =
  result = start
  let n = s.len
  while result < n and depth > 0:
    if doc:
      if result + 2 < n and s[result] == '#' and s[result + 1] == '#' and s[result + 2] == '[':
        inc depth
        result += 3
      elif result + 1 < n and s[result] == '#' and s[result + 1] == '[':
        inc depth
        result += 2
      elif result + 2 < n and s[result] == ']' and s[result + 1] == '#' and s[result + 2] == '#':
        dec depth
        result += 3
      elif result + 1 < n and s[result] == ']' and s[result + 1] == '#':
        dec depth
        result += 2
      else:
        inc result
    else:
      if result + 1 < n and s[result] == '#' and s[result + 1] == '[':
        inc depth
        result += 2
      elif result + 1 < n and s[result] == ']' and s[result + 1] == '#':
        dec depth
        result += 2
      else:
        inc result

func stringEnd(s: string, i: int, raw: bool): int =
  let n = s.len
  var j = i + 1
  while j < n:
    let c = s[j]
    if c == '"':
      if raw and j + 1 < n and s[j + 1] == '"':
        j += 2
      else:
        return j + 1
    elif c == '\\' and not raw:
      j += 2
    else:
      inc j
  n

func charEnd(s: string, i: int): int =
  let n = s.len
  if i + 2 >= n: return -1
  if s[i + 1] == '\\':
    var k = i + 3
    while k < n and k <= i + 16:
      if s[k] == '\'': return k + 1
      inc k
    return -1
  if s[i + 1] == '\'': return -1
  let k = i + 1 + utf8ByteLen(s[i + 1])
  if k < n and s[k] == '\'': k + 1 else: -1

func numberEnd(s: string, i: int): int =
  let n = s.len
  var j = i
  template digits(chSet: untyped) =
    while j < n and (s[j] in chSet or s[j] == '_'): inc j
  if s[j] == '0' and j + 1 < n and s[j + 1] in {'x', 'X'}:
    j += 2
    digits({'0'..'9', 'a'..'f', 'A'..'F'})
  elif s[j] == '0' and j + 1 < n and s[j + 1] in {'b', 'B'}:
    j += 2
    digits({'0'..'1'})
  elif s[j] == '0' and j + 1 < n and s[j + 1] in {'o', 'O'}:
    j += 2
    digits({'0'..'7'})
  else:
    digits({'0'..'9'})
    if j + 1 < n and s[j] == '.' and s[j + 1] in {'0'..'9'}:
      inc j
      digits({'0'..'9'})
    if j < n and s[j] in {'e', 'E'}:
      var k = j + 1
      if k < n and s[k] in {'+', '-'}: inc k
      if k < n and s[k] in {'0'..'9'}:
        j = k
        digits({'0'..'9'})
  if j + 1 < n and s[j] == '\'' and (s[j + 1] in {'a'..'z', 'A'..'Z', '_'} or ord(s[j + 1]) >= 0x80):
    j += 2
    while j < n and isIdentByte(s[j]): inc j
  j

func splitSourceLines*(src: string): seq[string] =
  var start = 0
  var i = 0
  while i < src.len:
    if src[i] == '\r':
      result.add src[start ..< i]
      if i + 1 < src.len and src[i + 1] == '\n':
        i += 2
      else:
        inc i
      start = i
    elif src[i] == '\n':
      result.add src[start ..< i]
      inc i
      start = i
    else:
      inc i
  result.add src[start ..< src.len]

proc lexIdentTokens(lines: openArray[string], minLine, maxLine: int): seq[IdentTok] =
  let stopLine = min(maxLine, lines.high)
  if stopLine < 0 or minLine > stopLine: return
  var state = lsNone
  var depth = 0

  for ln in 0 .. stopLine:
    let s = lines[ln]
    let n = s.len
    var i = 0
    let emit = ln >= minLine

    case state
    of lsBlockComment:
      i = scanBlockComment(s, 0, depth, doc = false)
      if depth == 0: state = lsNone
    of lsDocBlock:
      i = scanBlockComment(s, 0, depth, doc = true)
      if depth == 0: state = lsNone
    of lsTriple:
      let p = s.find("\"\"\"", 0)
      if p < 0:
        i = n
      else:
        i = p + 3
        while i < n and s[i] == '"': inc i
        state = lsNone
    of lsNone:
      discard

    while state == lsNone and i < n:
      let c = s[i]
      case c
      of '#':
        if i + 2 < n and s[i + 1] == '#' and s[i + 2] == '[':
          depth = 1
          i = scanBlockComment(s, i + 3, depth, doc = true)
          if depth > 0: state = lsDocBlock
        elif i + 1 < n and s[i + 1] == '[':
          depth = 1
          i = scanBlockComment(s, i + 2, depth, doc = false)
          if depth > 0: state = lsBlockComment
        else:
          i = n
      of '"':
        if i + 2 < n and s[i + 1] == '"' and s[i + 2] == '"':
          let p = s.find("\"\"\"", i + 3)
          if p < 0:
            state = lsTriple
            i = n
          else:
            i = p + 3
            while i < n and s[i] == '"': inc i
        else:
          i = stringEnd(s, i, raw = false)
      of '\'':
        let e = charEnd(s, i)
        i = if e >= 0: e else: i + 1
      of '0'..'9':
        i = numberEnd(s, i)
      of '`':
        let p = s.find('`', i + 1)
        if p < 0:
          inc i
        else:
          if emit:
            let inner = s[i + 1 ..< p]
            if isValidQueryIdent(inner):
              result.add IdentTok(line: ln, col: i + 1, endCol: p, name: inner)
          i = p + 1
      elif c in {'a'..'z', 'A'..'Z', '_'} or ord(c) >= 0x80:
        var j = i + 1
        while j < n and isIdentByte(s[j]): inc j
        let word = s[i ..< j]
        if j < n and s[j] == '"' and not isReservedKeyword(word):
          if j + 2 < n and s[j + 1] == '"' and s[j + 2] == '"':
            let p = s.find("\"\"\"", j + 3)
            if p < 0:
              state = lsTriple
              i = n
            else:
              i = p + 3
              while i < n and s[i] == '"': inc i
          else:
            i = stringEnd(s, j, raw = true)
        else:
          if emit and isCodeIdentStart(c) and not isReservedKeyword(word):
            result.add IdentTok(line: ln, col: i, endCol: j, name: word)
          i = j
      else:
        inc i

proc identAt*(src: string, line, col: int): tuple[ok: bool, name: string, span: IdentSpan] =
  ## Returns the code identifier at `(line, col)` (inclusive of `endCol`), or
  ## `ok = false` inside comments, strings, char literals, keywords, or out of bounds.
  if line < 0 or col < 0: return
  let lines = splitSourceLines(src)
  if line >= lines.len or col > lines[line].len: return
  for tok in lexIdentTokens(lines, line, line):
    if tok.col <= col and col <= tok.endCol:
      return (true, tok.name, IdentSpan(line: tok.line, col: tok.col, endCol: tok.endCol))

proc findIdentSpans*(src: string, name: string, minLine = 0, maxLine = high(int)): seq[IdentSpan] =
  ## Finds all lexer-aware occurrences of `name` within `minLine .. maxLine`
  ## using Nim's style-insensitive `sameIdent`.
  if not isValidQueryIdent(name) or maxLine < minLine: return
  let lines = splitSourceLines(src)
  let lo = max(0, minLine)
  for tok in lexIdentTokens(lines, lo, maxLine):
    if sameIdent(tok.name, name):
      result.add IdentSpan(line: tok.line, col: tok.col, endCol: tok.endCol)

proc findOccurrences*(src: string, line, col: int, minLine = 0, maxLine = high(int)): seq[IdentSpan] =
  ## Finds all occurrences of the code identifier at `(line, col)` within `minLine .. maxLine`.
  let hit = identAt(src, line, col)
  if not hit.ok: return
  findIdentSpans(src, hit.name, minLine, maxLine)

proc findProjectReferences*(files: seq[(string, string)], name: string): seq[RefHit] =
  ## Finds all lexer-aware occurrences of `name` across `(file, text)` pairs,
  ## sorted by `(file, line, col)`.
  if not isValidQueryIdent(name): return
  for (filePath, fileText) in files:
    let lines = splitSourceLines(fileText)
    for tok in lexIdentTokens(lines, 0, lines.high):
      if sameIdent(tok.name, name):
        result.add RefHit(
          file: filePath,
          line: tok.line,
          col: tok.col,
          endCol: tok.endCol,
          lineText: lines[tok.line]
        )
  result.sort proc(a, b: RefHit): int =
    result = cmp(a.file, b.file)
    if result != 0: return
    result = cmp(a.line, b.line)
    if result != 0: return
    result = cmp(a.col, b.col)

func isPrecededByDot(lineStr: string, col: int): bool =
  var d = col - 1
  while d >= 0 and lineStr[d] in {' ', '\t'}: dec d
  if d < 0 or lineStr[d] != '.': return false
  if d > 0 and lineStr[d - 1] in {'.', '{'}: return false
  true

proc findLocalSym(fs: FileSyms, name: string, line: int): tuple[found: bool, sym: FastSym] =
  var bestIdx = -1
  for i, s in fs.syms:
    if s.scopeTo != high(int) and line >= s.line and line <= s.scopeTo and sameIdent(s.name, name):
      if bestIdx < 0:
        bestIdx = i
      else:
        let cur = fs.syms[bestIdx]
        let span = s.scopeTo - s.line
        let curSpan = cur.scopeTo - cur.line
        if span < curSpan or (span == curSpan and s.line >= cur.line):
          bestIdx = i
  if bestIdx >= 0: (true, fs.syms[bestIdx])
  else: (false, FastSym())

proc spansToEdits(spans: seq[IdentSpan], newName: string): seq[TextEditSpan] =
  for s in spans:
    result.add TextEditSpan(
      line: s.line,
      col: s.col,
      endLine: s.line,
      endCol: s.endCol,
      newText: newName
    )

func isImportLine(line: string): bool =
  let s = line.strip(trailing = false)
  for kw in ["import ", "from ", "export ", "include "]:
    if s.startsWith(kw): return true
  false

func isNamedArgLike(lineStr: string, col, endCol: int): bool =
  ## `name` used like a field or a named argument: `Obj(name: 1)`,
  ## `f(a, name = 2)` or a continuation line starting with `name:`. Such a
  ## spelling may bind to a field or a parameter of another declaration.
  var a = col - 1
  while a >= 0 and lineStr[a] in {' ', '\t'}: dec a
  var b = endCol
  if b < lineStr.len and lineStr[b] == '`': inc b
  while b < lineStr.len and lineStr[b] in {' ', '\t'}: inc b
  if b >= lineStr.len: return false
  let follows = lineStr[b] == ':' or
                (lineStr[b] == '=' and (b + 1 >= lineStr.len or lineStr[b + 1] != '='))
  if not follows: return false
  if a >= 0 and lineStr[a] == '`': dec a
  a < 0 or lineStr[a] in {'(', ','}

proc renameAmbiguity(lines: openArray[string], toks: openArray[IdentTok], declLine, declCol: int): string =
  ## Why the occurrences `toks` cannot all be taken as the declaration at
  ## `(declLine, declCol)` ("" when they can).
  for tok in toks:
    let s = lines[tok.line]
    if isImportLine(s):
      return "it appears in an import or export statement"
    if isPrecededByDot(s, tok.col):
      return "it is used after a dot (a field or a call of another type may share the name)"
    if not (tok.line == declLine and tok.col == declCol) and isNamedArgLike(s, tok.col, tok.endCol):
      return "it is used as a field or named argument"
  ""

func lineIndent(s: string): int =
  while result < s.len and s[result] in {' ', '\t'}: inc result

func isBlankOrComment(s: string): bool =
  let i = lineIndent(s)
  i >= s.len or s[i] == '#'

func routineHeaderEnd(lines: openArray[string], startLine, maxLine: int): int =
  ## Line containing the routine header's top-level `=`, or -1 if none.
  let rIndent = lineIndent(lines[startLine])
  var depth = 0
  for ln in startLine .. min(maxLine, lines.high):
    let s = lines[ln]
    if ln > startLine and not isBlankOrComment(s) and lineIndent(s) <= rIndent and depth == 0:
      return -1
    var i = 0
    var inStr = false
    while i < s.len:
      let c = s[i]
      if inStr:
        if c == '\\': inc i
        elif c == '"': inStr = false
      elif c == '#': break
      elif c == '"': inStr = true
      elif c == '\'' and i + 2 < s.len and s[i + 2] == '\'': i += 2
      elif c in {'(', '[', '{'}: inc depth
      elif c in {')', ']', '}'}: depth = max(0, depth - 1)
      elif c == '=' and depth == 0:
        let prevOp = i > 0 and s[i - 1] in {'=', '<', '>', '!', ':', '+', '-', '*', '/', '~'}
        let nextOp = i + 1 < s.len and s[i + 1] in {'=', '>'}
        if not prevOp and not nextOp:
          return ln
      inc i
  -1

func isRoutineBodyLocal(lines: openArray[string], sym: FastSym): bool =
  ## True only when `sym` is a `let`/`var`/`const` declared directly at the
  ## enclosing routine's body indentation (not inside an `if`/`for`/`block`/...).
  if sym.scopeFrom < 0 or sym.scopeFrom >= lines.len or
     sym.line <= sym.scopeFrom or sym.line >= lines.len:
    return false
  let stopLine = min(sym.scopeTo, lines.high)
  let rIndent = lineIndent(lines[sym.scopeFrom])
  let hdrEnd = routineHeaderEnd(lines, sym.scopeFrom, stopLine)
  if hdrEnd < 0 or sym.line <= hdrEnd: return false
  var bodyIndent = -1
  for ln in hdrEnd + 1 .. stopLine:
    if not isBlankOrComment(lines[ln]):
      let ind = lineIndent(lines[ln])
      if ind > rIndent:
        bodyIndent = ind
        break
  if bodyIndent < 0: return false
  let sIndent = lineIndent(lines[sym.line])
  let kw = case sym.kind
           of fskLet: "let"
           of fskVar: "var"
           of fskConst: "const"
           else: return false
  let rest = lines[sym.line][sIndent .. ^1]
  if rest.len > kw.len and rest.startsWith(kw) and rest[kw.len] in {' ', '\t'}:
    return sIndent == bodyIndent
  # Multi-line `let`/`var`/`const` section: find its keyword header line.
  for ln in countdown(sym.line - 1, hdrEnd + 1):
    if isBlankOrComment(lines[ln]): continue
    let ind = lineIndent(lines[ln])
    if ind < sIndent:
      if ind != bodyIndent: return false
      let hdr = lines[ln][ind .. ^1]
      return hdr.startsWith(kw) and
             (hdr.len == kw.len or hdr[kw.len] in {' ', '\t', '#'})
  false

func declInitEndLine(lines: openArray[string], sym: FastSym): int =
  result = min(max(sym.line, sym.endLine), lines.high)
  let sIndent = lineIndent(lines[sym.line])
  var ln = result
  while ln + 1 <= min(sym.scopeTo, lines.high):
    let cur = lines[ln]
    var stop = cur.len
    var inStr = false
    var k = 0
    while k < cur.len:
      if inStr:
        if cur[k] == '\\': inc k          # and what it escapes
        elif cur[k] == '"': inStr = false
      elif cur[k] == '"': inStr = true
      elif cur[k] == '#':
        stop = k
        break
      inc k
    let trimmed = cur[0 ..< stop].strip(leading = false)
    if trimmed.len == 0 or trimmed[^1] notin {'=', ',', '+', '-', '*', '/', '&'}:
      break
    var nextLn = ln + 1
    while nextLn <= min(sym.scopeTo, lines.high) and isBlankOrComment(lines[nextLn]):
      inc nextLn
    if nextLn > min(sym.scopeTo, lines.high) or lineIndent(lines[nextLn]) <= sIndent:
      break
    result = nextLn
    ln = nextLn

func isDeclTok(line: string, sym: FastSym, tok: IdentTok): bool =
  tok.line == sym.line and
    (tok.col == sym.col or
     (sym.col >= 0 and sym.col < line.len and line[sym.col] == '`' and tok.col == sym.col + 1))

proc planRenameFallback*(activeFile, activeSrc: string, line, col: int, newName: string):
    tuple[ok: bool, err: string, oldName: string, plans: seq[FileRenamePlan], ambiguous: bool] =
  ## Plans a rename from the symbol at `(line, col)` in `activeSrc` to `newName`
  ## without a language server, and only when the binding is provable from the
  ## text:
  ## * a routine-body `let`/`var`/`const` local (never a parameter, whose name
  ##   may be passed as a named argument anywhere), declared once at the
  ##   routine's body indent (not in an inner block, no top-level same-name
  ##   symbol, no shadowing, not self-referencing its own initializer, never
  ##   used as a field / named argument, and the new name not used unqualified
  ##   in that stretch): its occurrences from the declaration to the end of the
  ##   routine (members after a dot are not it and stay);
  ## Anything else gives `ambiguous` with the reason in `err` and no plans:
  ## the caller lists the usages for review instead of guessing.
  if not isValidNimIdent(newName):
    return (false, "Invalid Nim identifier: " & newName, "", @[], false)
  let hit = identAt(activeSrc, line, col)
  if not hit.ok:
    return (false, "No identifier at cursor position", "", @[], false)

  let oldName = hit.name
  let activeLines = splitSourceLines(activeSrc)
  template unsure(why: string): untyped =
    return (false, why, oldName, newSeq[FileRenamePlan](), true)

  if isPrecededByDot(activeLines[hit.span.line], hit.span.col):
    unsure "'" & oldName & "' is a member access; its type is unknown without the language server"

  let fs = extractNimSyms(activeSrc)
  var decls: seq[FastSym]
  for s in fs.syms:
    if sameIdent(s.name, oldName): decls.add s

  let (isLocal, sym) = findLocalSym(fs, oldName, line)
  if isLocal and sym.kind in {fskLet, fskVar, fskConst}:
    if not isRoutineBodyLocal(activeLines, sym):
      unsure "'" & oldName & "' is declared in an inner block"
    for s in fs.syms:
      if not sameIdent(oldName, newName) and sameIdent(s.name, newName) and
         s.scopeFrom <= sym.scopeTo and s.scopeTo >= sym.scopeFrom:
        unsure "'" & newName & "' is already declared"
    for s in decls:
      if s.line == sym.line and s.col == sym.col: continue
      if s.scopeTo == high(int):
        unsure "'" & oldName & "' is also declared at top level"
      if s.scopeFrom <= sym.scopeTo and s.scopeTo >= sym.scopeFrom:
        unsure "'" & oldName & "' is declared more than once in this routine (shadowing)"
    var toks: seq[IdentTok]
    for tok in lexIdentTokens(activeLines, max(0, sym.line), sym.scopeTo):
      # after a dot it is a member of some value, never this local
      if isPrecededByDot(activeLines[tok.line], tok.col): continue
      if sameIdent(tok.name, oldName): toks.add tok
      # The new name already used here (a routine of the system module, a global)
      # would be captured by the renamed local.
      elif sameIdent(tok.name, newName):
        unsure "'" & newName & "' is already used in this routine (line " & $(tok.line + 1) &
               "); the renamed local would capture it"
    let initEnd = declInitEndLine(activeLines, sym)
    for tok in toks:
      if tok.line in sym.line .. initEnd and not isDeclTok(activeLines[sym.line], sym, tok):
        unsure "'" & oldName & "' appears in its own initializer"
    let why = renameAmbiguity(activeLines, toks, sym.line, sym.col)
    if why.len > 0: unsure "'" & oldName & "' is ambiguous: " & why
    var spans: seq[IdentSpan]
    for tok in toks: spans.add IdentSpan(line: tok.line, col: tok.col, endCol: tok.endCol)
    var plans: seq[FileRenamePlan]
    if spans.len > 0:
      plans.add FileRenamePlan(file: activeFile, edits: spansToEdits(spans, newName))
    return (true, "", oldName, plans, false)

  # Even a unique top-level spelling or parameter may have external references.
  unsure "'" & oldName & "' is not an unambiguous local"

proc prepareRenameEdits*(src: string, edits: seq[TextEditSpan], oldName: string):
    tuple[ok: bool, err: string, edits: seq[TextEditSpan]] =
  ## Checks rename `edits` against `src`, the text they must apply to: every
  ## span within its lines, a one-line span covering `oldName` (style
  ## insensitively, backticks allowed; any text when `oldName` is ""), no
  ## overlaps. Identical spans count once. The edits come back sorted last
  ## first; `ok = false` names the first problem.
  let lines = splitSourceLines(src)
  var sorted = edits
  sorted.sort proc(a, b: TextEditSpan): int =
    result = cmp(b.line, a.line)
    if result == 0: result = cmp(b.col, a.col)
    if result == 0: result = cmp(b.endLine, a.endLine)
    if result == 0: result = cmp(b.endCol, a.endCol)
  var prevLine, prevCol = high(int)
  var prev: TextEditSpan
  for e in sorted:
    if result.edits.len > 0 and e.line == prev.line and e.col == prev.col and
       e.endLine == prev.endLine and e.endCol == prev.endCol:
      if e.newText != prev.newText:
        return (false, "conflicting edits at line " & $(e.line + 1), @[])
      continue
    if e.line < 0 or e.endLine >= lines.len or e.col < 0 or e.endCol < 0 or
       e.endLine < e.line or (e.endLine == e.line and e.endCol < e.col) or
       e.col > lines[e.line].len or e.endCol > lines[e.endLine].len:
      return (false, "an edit is outside the text (line " & $(e.line + 1) & ")", @[])
    if e.endLine > prevLine or (e.endLine == prevLine and e.endCol > prevCol):
      return (false, "overlapping edits at line " & $(e.line + 1), @[])
    if oldName.len > 0:
      if e.line != e.endLine or
         (e.col > 0 and isIdentByte(lines[e.line][e.col-1])) or
         (e.endCol < lines[e.line].len and isIdentByte(lines[e.line][e.endCol])):
        return (false, "not a whole identifier at line " & $(e.line + 1), @[])
      var old = lines[e.line][e.col ..< e.endCol]
      if old.len >= 2 and old[0] == '`' and old[^1] == '`': old = old[1 ..< old.len - 1]
      if not sameIdent(old, oldName):
        return (false, "line " & $(e.line + 1) & " no longer has '" & oldName & "'", @[])
    result.edits.add e
    prev = e
    prevLine = e.line
    prevCol = e.col
  result.ok = true

proc applyTextEdits*(src: string, edits: seq[TextEditSpan]): string =
  ## Applies `edits` in reverse `(line, col)` order, deduplicating identical
  ## spans, guarding out-of-bounds spans, and preserving original line endings.
  if edits.len == 0: return src

  var lineStarts: seq[int]
  var lineEnds: seq[int]
  var start = 0
  var i = 0
  while i < src.len:
    if src[i] == '\r':
      lineStarts.add start
      lineEnds.add i
      if i + 1 < src.len and src[i + 1] == '\n':
        i += 2
      else:
        inc i
      start = i
    elif src[i] == '\n':
      lineStarts.add start
      lineEnds.add i
      inc i
      start = i
    else:
      inc i
  lineStarts.add start
  lineEnds.add src.len

  var sorted = edits
  sorted.sort proc(a, b: TextEditSpan): int =
    result = cmp(b.line, a.line)
    if result != 0: return
    result = cmp(b.col, a.col)
    if result != 0: return
    result = cmp(b.endLine, a.endLine)
    if result != 0: return
    result = cmp(b.endCol, a.endCol)

  type ByteEdit = object
    startByte, endByte: int
    newText: string

  var applied: seq[ByteEdit]
  var hasPrev = false
  var prevEdit: TextEditSpan
  var prevStartByte = high(int)

  for e in sorted:
    if e.line < 0 or e.line >= lineStarts.len or e.endLine < 0 or e.endLine >= lineStarts.len:
      continue
    if e.line > e.endLine or (e.line == e.endLine and e.col > e.endCol):
      continue
    if e.col < 0 or e.endCol < 0:
      continue
    let startLineLen = lineEnds[e.line] - lineStarts[e.line]
    let endLineLen = lineEnds[e.endLine] - lineStarts[e.endLine]
    if e.col > startLineLen or e.endCol > endLineLen:
      continue
    if hasPrev and e.line == prevEdit.line and e.col == prevEdit.col and
       e.endLine == prevEdit.endLine and e.endCol == prevEdit.endCol:
      continue
    let sb = lineStarts[e.line] + e.col
    let eb = lineStarts[e.endLine] + e.endCol
    if eb > prevStartByte:
      continue
    applied.add ByteEdit(startByte: sb, endByte: eb, newText: e.newText)
    hasPrev = true
    prevEdit = e
    prevStartByte = sb

  if applied.len == 0: return src

  result = newStringOfCap(src.len)
  var cursor = 0
  for i in countdown(applied.high, 0):
    let b = applied[i]
    if b.startByte > cursor:
      result.add src[cursor ..< b.startByte]
    result.add b.newText
    cursor = b.endByte
  if cursor < src.len:
    result.add src[cursor ..< src.len]
