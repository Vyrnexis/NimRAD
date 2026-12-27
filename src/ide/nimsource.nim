## What the IDE needs to know about Nim source text, in one place: which
## identifiers are valid names, and which modules a file imports. Comments are
## recognised with nimvcl's lexer, so they never count.

import std/[strutils, sequtils, sets]
import nimvcl/controls/nimlexer

const NimKeywords* = ["addr", "and", "as", "asm", "bind", "block", "break", "case", "cast",
  "concept", "const", "continue", "converter", "defer", "discard", "distinct", "div",
  "do", "elif", "else", "end", "enum", "except", "export", "finally", "for", "from",
  "func", "if", "import", "in", "include", "interface", "is", "isnot", "iterator",
  "let", "macro", "method", "mixin", "mod", "nil", "not", "notin", "object", "of",
  "or", "out", "proc", "ptr", "raise", "ref", "return", "shl", "shr", "static",
  "template", "try", "tuple", "type", "using", "var", "when", "while", "xor", "yield"]

func isValidIdent*(s: string): bool =
  ## A name the IDE accepts for units, projects and components: a letter, then
  ## letters, digits and single underscores (none at the end), not a keyword.
  s.len > 0 and s[0] in {'a'..'z', 'A'..'Z'} and
    s.allIt(it in {'a'..'z', 'A'..'Z', '0'..'9', '_'}) and
    not s.contains("__") and not s.endsWith("_") and s notin NimKeywords

const RoutineWords* = ["proc", "func", "method", "iterator", "template", "macro", "converter"]
  ## The keywords that start a routine declaration.

func isIdentByte*(c: char): bool =
  ## A byte of a Nim identifier (UTF-8 bytes of non-ASCII letters included).
  c in IdentChars or ord(c) >= 0x80

func leadingIndent*(s: string): string =
  ## Leading horizontal whitespace (`' '` and `'\t'`) of `s`.
  var i = 0
  while i < s.len and s[i] in {' ', '\t'}: inc i
  s[0 ..< i]

func trimCr*(s: string): string =
  ## Strips trailing `'\r'` characters from `s`.
  s.strip(chars = {'\r'}, leading = false)

func splitParams*(sig: string): seq[string] =
  ## The parameters of a parameter list (`a, b: int; c = f(1, 2)`), split at
  ## the commas and semicolons outside brackets and strings, each stripped;
  ## empty parts are left out.
  var depth = 0
  var cur = ""
  var inStr = false
  var i = 0
  while i < sig.len:
    let ch = sig[i]
    if inStr:
      cur.add ch
      if ch == '\\' and i + 1 < sig.len:
        cur.add sig[i + 1]
        inc i
      elif ch == '"': inStr = false
    elif ch == '"':
      inStr = true
      cur.add ch
    elif ch in {'(', '[', '{'}:
      inc depth
      cur.add ch
    elif ch in {')', ']', '}'}:
      dec depth
      cur.add ch
    elif ch in {',', ';'} and depth <= 0:
      if cur.strip.len > 0: result.add cur.strip
      cur = ""
    else: cur.add ch
    inc i
  if cur.strip.len > 0: result.add cur.strip

func styleKey*(s: string): string =
  ## Nim identifier equality as a key: the first letter counts, the rest ignores
  ## case and underscores.
  if s.len == 0: return ""
  result = $s[0]
  for ch in s[1 .. ^1]:
    if ch != '_': result.add ch.toLowerAscii

func sameIdent*(a, b: string): bool =
  ## Whether two spellings name the same Nim identifier.
  a == b or a.styleKey == b.styleKey

# ------------------------------------------------------------------ imports

proc codeOfLine*(h: NimHighlighter, line: string, state: var int): string =
  ## The line without its comment; "" for a line inside a multi-line string or comment.
  var toks: seq[Token]
  let inside = state != 0
  state = h.lexLine(line, state, toks)
  if inside: return ""
  for t in toks:
    if t.kind in {tkComment, tkDocComment}: return line[0 ..< t.start]
  line

func splitTop(s: string): seq[string] =
  ## Splits at the commas outside brackets.
  var depth = 0
  var cur = ""
  for ch in s:
    if ch == '[': inc depth
    elif ch == ']': dec depth
    if ch == ',' and depth == 0:
      result.add cur
      cur = ""
    else: cur.add ch
  result.add cur

func moduleOf(item: string): string =
  ## `a/b as c` -> `a/b` (no spaces left inside).
  var t = item.strip
  for kw in [" as ", " except "]:
    let i = t.find(kw)
    if i >= 0: t = t[0 ..< i]
  t.strip.replace(" ", "")

func modulesOfList(list: string): seq[string] =
  ## `a/b, c/[d, e as f]` -> `a/b`, `c/d`, `c/e`.
  for item in list.splitTop:
    let q = item.strip
    let b = q.find('[')
    if b >= 0 and q.endsWith("]"):
      let prefix = q[0 ..< b].strip.strip(chars = {'/'}, leading = false)
      for m in q[b + 1 ..< q.high].splitTop:
        let n = moduleOf(m)
        if n.len > 0: result.add(if prefix.len > 0: prefix & "/" & n else: n)
    else:
      let n = moduleOf(q)
      if n.len > 0: result.add n

proc importedModules*(src: string): seq[string] =
  ## The module paths of every `import` statement of the file, in order:
  ## `import a/b, c/[d, e]  # x` gives `a/b`, `c/d`, `c/e`. A list that goes on
  ## in the next line (after a comma or inside the brackets) is followed, and
  ## `as` / `except` parts are left out.
  let h = newNimHighlighter()
  var state = 0
  var collecting = false
  var text = ""
  template finish() =
    if text.len > 0: result.add modulesOfList(text)
    text = ""
    collecting = false
  for raw in src.split('\n'):
    let code = h.codeOfLine(raw.trimCr, state).strip
    if collecting:
      text.add " " & code
    elif code.startsWith("import ") or code == "import":
      collecting = true
      text = code["import".len .. ^1]
    else: continue
    let open = text.count('[') - text.count(']')
    if open <= 0 and not code.endsWith(","): finish()
  finish()

proc codeIdentKeys*(src: string): HashSet[string] =
  ## The identifiers the code uses, as `styleKey`s; comments and strings (also
  ## multi-line ones) never count.
  let h = newNimHighlighter()
  var state = 0
  var toks: seq[Token]
  for raw in src.split('\n'):
    let line = raw.trimCr
    toks.setLen 0
    state = h.lexLine(line, state, toks)
    for t in toks:
      if t.kind == tkIdent: result.incl line[t.start ..< min(t.start + t.len, line.len)].styleKey

# ------------------------------------------------------------------- lines

type LineClass* = enum
  lcBlank       ## nothing on the line
  lcComment     ## only a comment (a doc comment too)
  lcCode        ## code starts on this line (it may continue a multi-line string)
  lcInside      ## the line is inside a multi-line string or comment that began above

proc classifyLines*(lines: openArray[string]): seq[LineClass] =
  ## One class per line, from nimvcl's lexer, so a `proc` at the start of a line
  ## of a triple-quoted string, or a comment at column 0 inside a body, is not
  ## mistaken for code.
  let h = newNimHighlighter()
  var state = 0
  var toks: seq[Token]
  for raw in lines:
    let line = raw.trimCr
    toks.setLen 0
    let inside = state != 0
    state = h.lexLine(line, state, toks)
    if inside:
      result.add lcInside
    elif line.strip.len == 0:
      result.add lcBlank
    else:
      var code = false
      for t in toks:
        if t.kind notin {tkComment, tkDocComment} and
           line[t.start ..< min(t.start + t.len, line.len)].strip.len > 0: code = true
      result.add(if code: lcCode else: lcComment)

# ------------------------------------------------------------------ classes

proc identAt*(code: string, i: int): string =
  var j = i
  while j < code.len and isIdentByte(code[j]): inc j
  code[i ..< j]

proc lastIdentAt(code: string, i: int): string =
  ## The identifier at `i`; of a qualified one (`panel.Panel`) the last part.
  result = code.identAt(i)
  var k = i + result.len
  while result.len > 0 and k + 1 < code.len and code[k] == '.':
    result = code.identAt(k + 1)
    k += 1 + result.len

proc declaredClassParents*(src: string): seq[tuple[name, parent: string]] =
  ## The classes a unit provides for forms: the ones it registers
  ## (`registerClass(Badge, parent = Panel): ...`) and the `ref object` types it
  ## declares (`Badge* = ref object of Panel`), in order, without duplicates.
  ## Comments and strings never count. `parent` is what the class is of:
  ## "RootObj" for a type without `of`, "" when the source does not say.
  let h = newNimHighlighter()
  var state = 0
  proc addName(r: var seq[tuple[name, parent: string]], name, parent: string) =
    if name.len == 0 or name[0] notin IdentStartChars: return
    for c in r.mitems:
      if c.name == name:
        if c.parent.len == 0: c.parent = parent
        return
    r.add (name, parent)
  var toks: seq[Token]
  for raw in src.split('\n'):
    var code = raw.trimCr
    toks.setLen 0
    let inside = state != 0
    state = h.lexLine(code, state, toks)
    if inside: continue
    for t in toks:                      # comments and strings do not count
      if t.kind in {tkComment, tkDocComment, tkString, tkChar}:
        for k in t.start ..< min(t.start + t.len, code.len): code[k] = ' '
    if code.strip.len == 0: continue
    var at = code.find("registerClass(")
    while at >= 0:
      if at == 0 or code[at - 1] notin IdentChars:
        var k = at + "registerClass(".len
        while k < code.len and code[k] == ' ': inc k
        let name = code.identAt(k)
        var parent = ""
        var j = code.find("parent", k + name.len)
        if j >= 0:
          j += "parent".len
          while j < code.len and code[j] in {' ', '='}: inc j
          parent = code.lastIdentAt(j)
          if parent == "nil": parent = ""
        result.addName(name, parent)
      at = code.find("registerClass(", at + 1)
    # `Name* = ref object of Base`, also as `type Name* = ...`
    var t = code.strip
    if t.startsWith("type "): t = t["type ".len .. ^1].strip
    let name = t.identAt(0)
    if name.len == 0: continue
    var k = name.len
    if k < t.len and t[k] == '*': inc k
    while k < t.len and t[k] == ' ': inc k
    if k < t.len and t[k] == '[':                  # generic parameters
      let close = t.find(']', k)
      if close < 0: continue
      k = close + 1
      while k < t.len and t[k] == ' ': inc k
    if k < t.len and t[k] == '=':
      let rest = t[k + 1 .. ^1].strip
      if rest.startsWith("ref object") and name notin ["object", "ref"]:
        let tail = rest["ref object".len .. ^1].strip
        result.addName(name, if tail.startsWith("of "): tail.lastIdentAt(3) else: "RootObj")

proc declaredClasses*(src: string): seq[string] =
  ## The names of `declaredClassParents`.
  result = @[]
  for c in declaredClassParents(src): result.add c.name

# ------------------------------------------------- literals and comments

type LexStateKind* = enum
  ## What a line begins in when the literal or comment before it goes on.
  lsNone, lsBlockComment, lsDocBlock, lsTriple

func isReservedKeyword*(s: string): bool {.inline.} =
  ## A keyword, or `true` or `false`.
  s in NimKeywords or s == "true" or s == "false"

func isCodeIdentStart*(c: char): bool {.inline.} =
  ## A character a Nim identifier can begin with.
  c in {'a'..'z', 'A'..'Z'} or ord(c) >= 0x80

func isValidQueryIdent*(name: string): bool =
  ## Whether `name` can be looked for as an identifier.
  if name.len == 0 or not isCodeIdentStart(name[0]): return false
  for c in name:
    if not isIdentByte(c): return false
  not isReservedKeyword(name)

func utf8ByteLen*(c: char): int {.inline.} =
  ## Bytes of the character that begins with `c`.
  let b = ord(c)
  if b < 0x80: 1
  elif b >= 0xF0: 4
  elif b >= 0xE0: 3
  elif b >= 0xC0: 2
  else: 1

func scanBlockComment*(s: string, start: int, depth: var int, doc: bool): int =
  ## The index after the block comment `depth` levels deep, or `s.len` with the depth
  ## that is left. `doc` for `##[ ]##`.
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

func stringEnd*(s: string, i: int, raw: bool): tuple[closed: bool, nextIdx: int] =
  ## The index after the string literal whose quote is at `i`.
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

func charEnd*(s: string, i: int): int =
  ## The index after the character literal at `i`, -1 when it is none.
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

func numberEnd*(s: string, i: int): int =
  ## The index after the number at `i`, with its suffix.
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
