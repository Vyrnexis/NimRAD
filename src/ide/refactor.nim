## Pure Nim refactoring planners (Introduce Variable and Extract Proc).
##
## Produces `TextEditSpan` edits compatible with `applyTextEdits` and
## reverse-order editor `replaceRange` calls. Zero UI, SDL, nimvcl, or regex
## imports.

import std/[strutils, sets]
import ./[occurrences, fastsyms, nimsource]

type
  RefactorPlan* = object
    ok*: bool
    err*: string
    edits*: seq[TextEditSpan]
    caretLine*, caretCol*: int  ## 0-based suggested caret position after applying edits

  LexStateKind = enum
    lsNone, lsBlockComment, lsDocBlock, lsTriple

func splitSourceLines(src: string): seq[string] =
  result = src.split('\n')
  for i in 0 ..< result.len:
    if result[i].len > 0 and result[i][^1] == '\r':
      result[i].setLen(result[i].len - 1)

func isReservedKeyword(s: string): bool {.inline.} =
  s in NimKeywords or s == "true" or s == "false"

func isCodeIdentStart(c: char): bool {.inline.} =
  c in {'a'..'z', 'A'..'Z'} or ord(c) >= 0x80

func isValidQueryIdent(name: string): bool =
  if name.len == 0 or not isCodeIdentStart(name[0]):
    return false
  for c in name:
    if not isIdentByte(c):
      return false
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

func stringEnd(s: string, i: int, raw: bool): tuple[closed: bool, nextIdx: int] =
  let n = s.len
  var j = i + 1
  while j < n:
    let c = s[j]
    if c == '"':
      if raw and j + 1 < n and s[j + 1] == '"':
        j += 2
      else:
        return (true, j + 1)
    elif c == '\\' and not raw:
      j += 2
    else:
      inc j
  (false, n)

func charEnd(s: string, i: int): int =
  let n = s.len
  if i + 2 >= n:
    return -1
  if s[i + 1] == '\\':
    var k = i + 3
    while k < n and k <= i + 16:
      if s[k] == '\'':
        return k + 1
      inc k
    return -1
  if s[i + 1] == '\'':
    return -1
  let k = i + 1 + utf8ByteLen(s[i + 1])
  if k < n and s[k] == '\'': k + 1 else: -1

func numberEnd(s: string, i: int): int =
  let n = s.len
  var j = i
  template digits(chSet: untyped) =
    while j < n and (s[j] in chSet or s[j] == '_'):
      inc j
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
      if k < n and s[k] in {'+', '-'}:
        inc k
      if k < n and s[k] in {'0'..'9'}:
        j = k
        digits({'0'..'9'})
  if j + 1 < n and s[j] == '\'' and (s[j + 1] in {'a'..'z', 'A'..'Z', '_'} or ord(s[j + 1]) >= 0x80):
    j += 2
    while j < n and isIdentByte(s[j]):
      inc j
  j

func isPrecededByDot(lineStr: string, col: int): bool =
  var d = col - 1
  while d >= 0 and lineStr[d] in {' ', '\t'}:
    dec d
  if d < 0 or lineStr[d] != '.':
    return false
  if d > 0 and lineStr[d - 1] in {'.', '{'}:
    return false
  true

func isBalancedExpr(expr: string): bool =
  ## Checks that `()`, `[]`, `{}`, and `"` (and block comments) inside `expr`
  ## are properly balanced.
  var stack: seq[char]
  var i = 0
  let n = expr.len
  while i < n:
    let c = expr[i]
    case c
    of '(', '[', '{':
      stack.add c
      inc i
    of ')':
      if stack.len == 0 or stack[^1] != '(':
        return false
      stack.setLen(stack.len - 1)
      inc i
    of ']':
      if stack.len == 0 or stack[^1] != '[':
        return false
      stack.setLen(stack.len - 1)
      inc i
    of '}':
      if stack.len == 0 or stack[^1] != '{':
        return false
      stack.setLen(stack.len - 1)
      inc i
    of '"':
      if i + 2 < n and expr[i + 1] == '"' and expr[i + 2] == '"':
        let p = expr.find("\"\"\"", i + 3)
        if p < 0:
          return false
        i = p + 3
        while i < n and expr[i] == '"':
          inc i
      else:
        let res = stringEnd(expr, i, raw = false)
        if not res.closed:
          return false
        i = res.nextIdx
    of '\'':
      let e = charEnd(expr, i)
      i = if e >= 0: e else: i + 1
    of '#':
      if i + 2 < n and expr[i + 1] == '#' and expr[i + 2] == '[':
        var depth = 1
        i = scanBlockComment(expr, i + 3, depth, doc = true)
        if depth > 0:
          return false
      elif i + 1 < n and expr[i + 1] == '[':
        var depth = 1
        i = scanBlockComment(expr, i + 2, depth, doc = false)
        if depth > 0:
          return false
      else:
        break
    elif c in {'a'..'z', 'A'..'Z', '_'} or ord(c) >= 0x80:
      var j = i + 1
      while j < n and isIdentByte(expr[j]):
        inc j
      let word = expr[i ..< j]
      if j < n and expr[j] == '"' and not isReservedKeyword(word):
        if j + 2 < n and expr[j + 1] == '"' and expr[j + 2] == '"':
          let p = expr.find("\"\"\"", j + 3)
          if p < 0:
            return false
          i = p + 3
          while i < n and expr[i] == '"':
            inc i
        else:
          let res = stringEnd(expr, j, raw = true)
          if not res.closed:
            return false
          i = res.nextIdx
      else:
        i = j
    else:
      inc i
  stack.len == 0

proc collectUsedIdentKeys(lines: openArray[string], firstLine, lastLine: int,
                          includeKeywords = false): HashSet[string] =
  ## Collects `styleKey`s of all non-keyword code identifiers referenced inside
  ## `firstLine .. lastLine`, skipping comments, strings, char/number literals,
  ## and dotted member accesses.
  let stopLine = min(lastLine, lines.high)
  if stopLine < 0 or firstLine > stopLine:
    return
  var state = lsNone
  var depth = 0

  for ln in 0 .. stopLine:
    let s = lines[ln]
    let n = s.len
    var i = 0
    let emit = ln >= firstLine

    case state
    of lsBlockComment:
      i = scanBlockComment(s, 0, depth, doc = false)
      if depth == 0:
        state = lsNone
    of lsDocBlock:
      i = scanBlockComment(s, 0, depth, doc = true)
      if depth == 0:
        state = lsNone
    of lsTriple:
      let p = s.find("\"\"\"", 0)
      if p < 0:
        i = n
      else:
        i = p + 3
        while i < n and s[i] == '"':
          inc i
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
          if depth > 0:
            state = lsDocBlock
        elif i + 1 < n and s[i + 1] == '[':
          depth = 1
          i = scanBlockComment(s, i + 2, depth, doc = false)
          if depth > 0:
            state = lsBlockComment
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
            while i < n and s[i] == '"':
              inc i
        else:
          i = stringEnd(s, i, raw = false).nextIdx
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
            if isValidQueryIdent(inner) and not isPrecededByDot(s, i):
              result.incl styleKey(inner)
          i = p + 1
      elif c in {'a'..'z', 'A'..'Z', '_'} or ord(c) >= 0x80:
        var j = i + 1
        while j < n and isIdentByte(s[j]):
          inc j
        let word = s[i ..< j]
        if j < n and s[j] == '"' and not isReservedKeyword(word):
          if j + 2 < n and s[j + 1] == '"' and s[j + 2] == '"':
            let p = s.find("\"\"\"", j + 3)
            if p < 0:
              state = lsTriple
              i = n
            else:
              i = p + 3
              while i < n and s[i] == '"':
                inc i
          else:
            i = stringEnd(s, j, raw = true).nextIdx
        else:
          if emit and isCodeIdentStart(c) and (includeKeywords or not isReservedKeyword(word)) and
             not isPrecededByDot(s, i):
            result.incl styleKey(word)
          i = j
      else:
        inc i

func findEnclosingRoutine(fs: FileSyms, firstLine: int): tuple[found: bool, sym: FastSym] =
  var bestIdx = -1
  for i, s in fs.syms:
    if s.kind.isRoutine and firstLine >= s.line and firstLine <= s.endLine:
      if bestIdx < 0:
        bestIdx = i
      else:
        let cur = fs.syms[bestIdx]
        let span = s.endLine - s.line
        let curSpan = cur.endLine - cur.line
        if span < curSpan or (span == curSpan and s.line >= cur.line):
          bestIdx = i
  if bestIdx >= 0:
    (true, fs.syms[bestIdx])
  else:
    (false, FastSym())

func firstParamName(sig: string): string =
  let pp = paramsPart(sig)
  if not pp.startsWith("("):
    return ""
  var depth = 0
  var inStr = false
  var closeIdx = -1
  var i = 0
  while i < pp.len:
    let c = pp[i]
    if inStr:
      if c == '\\':
        inc i
      elif c == '"':
        inStr = false
    elif c == '"':
      inStr = true
    elif c in {'(', '[', '{'}:
      inc depth
    elif c in {')', ']', '}'}:
      dec depth
      if depth == 0:
        closeIdx = i
        break
    inc i
  if closeIdx <= 1:
    return ""
  let parts = splitParams(pp[1 ..< closeIdx])
  if parts.len == 0:
    return ""
  let p0 = parts[0]
  var k = 0
  while k < p0.len and p0[k] in {' ', '\t'}:
    inc k
  var e = k
  while e < p0.len and isIdentByte(p0[e]):
    inc e
  if e > k: p0[k ..< e] else: ""

proc inferExtractedParams(fs: FileSyms, lines: openArray[string], firstLine, lastLine: int,
                          hasEnclosing: bool, enclosing: FastSym): seq[(string, string)] =
  if not hasEnclosing:
    return @[]
  let usedKeys = collectUsedIdentKeys(lines, firstLine, lastLine)
  if usedKeys.len == 0:
    return @[]

  type MatchedParam = object
    name: string
    typeName: string
    scopeSpan: int
    line: int

  var matched: seq[MatchedParam]
  for s in fs.syms:
    if s.kind notin {fskParam, fskLet, fskVar, fskConst}:
      continue
    if s.scopeTo == high(int):
      continue
    if s.line >= firstLine:
      continue
    if firstLine < s.scopeFrom or firstLine > s.scopeTo:
      continue
    let norm = if s.norm.len > 0: s.norm else: styleKey(s.name)
    if norm notin usedKeys:
      continue
    let baseTyp = if s.fieldType.strip().len > 0: s.fieldType.strip() else: "auto"
    let typ = if s.kind == fskVar and not baseTyp.startsWith("var "): "var " & baseTyp else: baseTyp
    let span = s.scopeTo - s.scopeFrom
    var existing = -1
    for idx, m in matched:
      if sameIdent(m.name, s.name):
        existing = idx
        break
    if existing < 0:
      matched.add MatchedParam(name: s.name, typeName: typ, scopeSpan: span, line: s.line)
    else:
      let cur = matched[existing]
      if span < cur.scopeSpan or (span == cur.scopeSpan and s.line >= cur.line):
        matched[existing].name = s.name
        matched[existing].typeName = typ
        matched[existing].scopeSpan = span
        matched[existing].line = s.line

  if styleKey("self") in usedKeys:
    var hasSelf = false
    for m in matched:
      if sameIdent(m.name, "self"):
        hasSelf = true
        break
    if not hasSelf:
      let p0 = firstParamName(enclosing.signature)
      if p0.len > 0 and sameIdent(p0, "self"):
        result.add (p0, "auto")

  for m in matched:
    result.add (m.name, m.typeName)

func maskCode(s: string): string =
  ## Blanks out string/char literals and trailing comments so keyword and
  ## punctuation scans only see code.
  result = s
  var i = 0
  let n = s.len
  template blank(a, b: int) =
    for k in a ..< min(b, n):
      result[k] = ' '
  while i < n:
    case s[i]
    of '"':
      if i + 2 < n and s[i + 1] == '"' and s[i + 2] == '"':
        var e = s.find("\"\"\"", i + 3)
        e = if e < 0: n else: e + 3
        blank(i, e)
        i = e
      else:
        let raw = i > 0 and s[i - 1] in {'r', 'R'}
        let res = stringEnd(s, i, raw)
        let e = if res.closed: res.nextIdx else: n
        blank(i, e)
        i = e
    of '\'':
      let e = charEnd(s, i)
      if e >= 0:
        blank(i, e)
        i = e
      else:
        inc i
    of '#':
      blank(i, n)
      i = n
    else:
      inc i

func introduceVariableRefusal(lineText: string, startCol, endCol: int): string =
  ## Returns a reason when hoisting the selection to a `let` before its line
  ## could change what gets evaluated or in which order; "" when it is safe.
  let masked = maskCode(lineText)
  let prefix = masked[0 ..< startCol]
  let selection = masked[startCol ..< endCol]

  var words: seq[string]
  var depth = 0
  var colonAtTop = false
  var closedCallInPrefix = false
  var callStack: seq[bool]  # per open bracket: was it a call paren
  var i = 0
  while i < prefix.len:
    let c = prefix[i]
    if c in IdentStartChars:
      var j = i
      while j < prefix.len and prefix[j] in IdentChars:
        inc j
      words.add prefix[i ..< j]
      i = j
      continue
    case c
    of '(', '[', '{':
      callStack.add (c == '(' and i > 0 and prefix[i - 1] in IdentChars)
      inc depth
    of ')', ']', '}':
      if callStack.len > 0:
        if callStack[^1]:
          closedCallInPrefix = true
        callStack.setLen(callStack.len - 1)
      dec depth
    of ':':
      if depth == 0:
        colonAtTop = true
    of '=':
      if i + 1 < prefix.len and prefix[i + 1] == '>':
        return "Cannot introduce a variable inside a closure body"
    else: discard
    inc i

  const blockHeads = ["if", "when", "case", "for", "while", "try", "block",
                      "elif", "else", "of", "except", "finally"]
  for idx, w in words:
    let lw = w.toLowerAscii
    if lw in ["and", "or"]:
      return "Cannot introduce a variable for an operand that is only " &
        "evaluated conditionally (right of '" & lw & "')"
    if idx > 0 and lw in ["if", "elif", "else", "when", "case", "of"]:
      return "Cannot introduce a variable inside an inline '" & lw &
        "' expression; its evaluation is conditional"
    if lw in ["proc", "func", "iterator", "do", "lambda"]:
      return "Cannot introduce a variable inside a closure body"
  if words.len > 0 and words[0] in blockHeads and colonAtTop:
    return "Cannot introduce a variable in a one-line block body; " &
      "its evaluation is conditional"

  if closedCallInPrefix and selection.contains('('):
    return "Cannot introduce a variable for a call when an earlier call on " &
      "the line could have side effects that change evaluation order"

proc planIntroduceVariable*(src: string, startLine, startCol, endLine, endCol: int,
                            varName: string): RefactorPlan =
  ## Plans an Introduce Variable refactoring for a balanced single-line
  ## expression selection.
  if not isValidNimIdent(varName):
    return RefactorPlan(ok: false, err: "Invalid Nim identifier: " & varName)
  if startLine != endLine:
    return RefactorPlan(ok: false, err: "Selection must be on a single line")
  let lines = splitSourceLines(src)
  if startLine < 0 or startLine >= lines.len:
    return RefactorPlan(ok: false, err: "Selection line is out of range")
  let lineText = lines[startLine]
  if startCol < 0 or endCol > lineText.len or endCol <= startCol:
    return RefactorPlan(ok: false, err: "Selection is empty or out of range")

  # spaces at the ends of the selection stay in the line
  var (startCol, endCol) = (startCol, endCol)
  while startCol < endCol and lineText[startCol] in {' ', '\t'}: inc startCol
  while endCol > startCol and lineText[endCol - 1] in {' ', '\t'}: dec endCol
  let expr = lineText[startCol ..< endCol]
  if expr.len == 0:
    return RefactorPlan(ok: false, err: "Selection is empty")
  if isPrecededByDot(lineText, startCol):
    return RefactorPlan(ok: false, err: "Select the whole expression, with what stands before the dot")
  if (startCol > 0 and isIdentByte(lineText[startCol - 1]) and isIdentByte(expr[0])) or
      (endCol < lineText.len and isIdentByte(lineText[endCol]) and isIdentByte(expr[^1])):
    return RefactorPlan(ok: false, err: "Select whole words")
  if not isBalancedExpr(expr):
    return RefactorPlan(ok: false, err: "Selection is not a balanced expression")

  let trimmedLine = lineText.strip()
  for badHead in ["elif ", "elif:", "else:", "of ", "except ", "except:", "finally:", "while "]:
    if trimmedLine == badHead.strip() or trimmedLine.startsWith(badHead):
      return RefactorPlan(ok: false, err: "Cannot introduce variable on a '" & badHead.strip() & "' line")

  let refusal = introduceVariableRefusal(lineText, startCol, endCol)
  if refusal.len > 0:
    return RefactorPlan(ok: false, err: refusal)

  let indent = leadingIndent(lineText)
  let edits = @[
    TextEditSpan(
      line: startLine,
      col: startCol,
      endLine: startLine,
      endCol: endCol,
      newText: varName
    ),
    TextEditSpan(
      line: startLine,
      col: 0,
      endLine: startLine,
      endCol: 0,
      newText: indent & "let " & varName & " = " & expr & "\n"
    ),
  ]
  RefactorPlan(
    ok: true,
    err: "",
    edits: edits,
    caretLine: startLine,
    caretCol: indent.len + 4
  )

proc planExtractProc*(src: string, startLine, startCol, endLine, endCol: int,
                      procName: string, indentUnit = "  "): RefactorPlan =
  ## Plans an Extract Proc refactoring over the selected lines, inferring
  ## referenced locals/parameters from the enclosing routine if any.
  if not isValidNimIdent(procName):
    return RefactorPlan(ok: false, err: "Invalid Nim identifier: " & procName)

  let lines = splitSourceLines(src)
  if startLine < 0 or startLine >= lines.len or endLine < startLine or startCol < 0 or endCol < 0:
    return RefactorPlan(ok: false, err: "Selection is out of range")
  if startLine == endLine and endCol <= startCol:
    return RefactorPlan(ok: false, err: "Selection is empty")

  let firstLine = startLine
  let lastLine = if endCol == 0 and endLine > startLine: endLine - 1 else: endLine
  if lastLine < firstLine or lastLine >= lines.len:
    return RefactorPlan(ok: false, err: "Selection is out of range")

  if startLine == endLine:
    let sliceEnd = min(endCol, lines[startLine].len)
    if sliceEnd <= startCol or lines[startLine][startCol ..< sliceEnd].strip().len == 0:
      return RefactorPlan(ok: false, err: "Selection is empty")

  var hasNonBlank = false
  var hasBaseIndent = false
  var baseIndent = ""
  for ln in firstLine .. lastLine:
    if lines[ln].strip().len == 0:
      continue
    hasNonBlank = true
    let ind = leadingIndent(lines[ln])
    if not hasBaseIndent or ind.len < baseIndent.len:
      baseIndent = ind
      hasBaseIndent = true

  if not hasNonBlank:
    return RefactorPlan(ok: false, err: "Selection is empty")

  let fs = extractNimSyms(src)
  let (hasEnclosing, enclosing) = findEnclosingRoutine(fs, firstLine)
  if not hasEnclosing and baseIndent.len > 0:
    return RefactorPlan(ok: false, err: "Cannot extract indented statements outside a routine")
  # a routine inside the new proc could not be called by the rest any more
  for s in fs.syms:
    if s.kind.isRoutine and s.line in firstLine .. lastLine:
      return RefactorPlan(ok: false, err: "Cannot extract the declaration of '" & s.name & "'")

  # Reject control-flow words (`return`, `break`, `continue`, `yield`, `result`)
  # inside the selection (outside comments and strings).
  let allKeys = collectUsedIdentKeys(lines, firstLine, lastLine, includeKeywords = true)
  for bad in ["return", "break", "continue", "yield", "result"]:
    if styleKey(bad) in allKeys:
      return RefactorPlan(ok: false, err: "Cannot extract statements containing '" & bad & "'")

  # Reject locals declared inside the selection that are referenced after it.
  if hasEnclosing and lastLine < enclosing.endLine:
    let afterKeys = collectUsedIdentKeys(lines, lastLine + 1, min(enclosing.endLine, lines.high))
    for s in fs.syms:
      if s.kind in {fskVar, fskLet, fskConst} and s.line in firstLine .. lastLine:
        let key = if s.norm.len > 0: s.norm else: styleKey(s.name)
        if key in afterKeys:
          return RefactorPlan(ok: false, err: "Cannot extract: local '" & s.name & "' is used after the selection")

  let inferred = inferExtractedParams(fs, lines, firstLine, lastLine, hasEnclosing, enclosing)

  var paramsStr = ""
  var argsStr = ""
  for i, (pName, pType) in inferred:
    if i > 0:
      paramsStr.add ", "
      argsStr.add ", "
    paramsStr.add pName & ": " & pType
    argsStr.add pName

  let insertLine = if hasEnclosing: enclosing.line else: firstLine
  let procIndent = if hasEnclosing: leadingIndent(lines[enclosing.line]) else: ""
  let bodyIndent = procIndent & indentUnit

  var bodyLines = newSeqOfCap[string](lastLine - firstLine + 1)
  for ln in firstLine .. lastLine:
    if lines[ln].strip().len == 0:
      bodyLines.add ""
    else:
      bodyLines.add bodyIndent & lines[ln][baseIndent.len .. ^1]

  let body = bodyLines.join("\n")
  let procDef = procIndent & "proc " & procName & "(" & paramsStr & ") =\n" & body & "\n\n"
  let callText = baseIndent & procName & "(" & argsStr & ")"

  let edits = @[
    TextEditSpan(
      line: firstLine,
      col: 0,
      endLine: lastLine,
      endCol: lines[lastLine].len,
      newText: callText
    ),
    TextEditSpan(
      line: insertLine,
      col: 0,
      endLine: insertLine,
      endCol: 0,
      newText: procDef
    ),
  ]

  RefactorPlan(
    ok: true,
    err: "",
    edits: edits,
    caretLine: insertLine,
    caretCol: procIndent.len + 5
  )
