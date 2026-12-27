## Keyboard hints, the part without a window: the labels, and what there is to
## jump to in a line of text. `hintscmds` puts them over a view.

import std/[algorithm, strutils, unicode]

const
  HintKeys* = "asdfghjklqwertyuiopzxcvbnm"   ## home row first
  SourceExts = [".nim", ".nims", ".nimble", ".nif", ".nfm", ".c", ".h", ".cpp",
    ".hpp", ".py", ".js", ".ts", ".json", ".toml", ".yml", ".yaml", ".xml",
    ".md", ".txt", ".cfg", ".sh", ".html", ".css", ".rs", ".go", ".java",
    ".pas"]
  PathStop = {'\0'..' ', '"', '\'', '`', '<', '>', '|', '(', ')', '[', ']', '{',
              '}', ',', ';', '*', '?', '=', ':'}

type
  HintKind* = enum hkUrl, hkPath, hkHash, hkWord

  HintSpan* = object
    kind*: HintKind
    first*: int       ## byte of the line where it starts
    text*: string     ## as it stands in the line (a path with its position)

proc hintLabels*(n: int): seq[string] =
  ## `n` labels of one or two letters, none the start of another, the short
  ## ones first. There are no more than 26 * 26.
  const all = HintKeys.len
  let n = clamp(n, 0, all * all)
  # each letter given up as a first letter buys 26 labels for the price of one
  result = @[]
  let prefixes = if n <= all: 0 else: (n - all + all - 2) div (all - 1)
  for i in 0 ..< min(n, all - prefixes): result.add $HintKeys[i]
  for p in all - prefixes ..< all:
    for s in HintKeys:
      if result.len == n: return
      result.add HintKeys[p] & s

proc trimUrl(url: var string) =
  while url.len > 0:
    let c = url[^1]
    if c in {'.', ',', ';', ':', '!', '?', '\''}: url.setLen(url.len - 1)
    elif c in {')', ']', '}'}:
      # `(see http://x)` closes the sentence's bracket, `/a_(b)` is the address
      let open = case c
        of ')': '('
        of ']': '['
        else: '{'
      if url.count(c) <= url.count(open): break
      url.setLen(url.len - 1)
    else: break

iterator urls(line: string): HintSpan =
  var i = line.find("http")
  while i >= 0:
    var scheme = 0
    for s in ["http://", "https://"]:
      if line.continuesWith(s, i): scheme = s.len
    var j = i + max(scheme, 4)
    if scheme > 0 and (i == 0 or line[i - 1] notin Letters + Digits):
      while j < line.len and line[j] notin {'\0'..' ', '"', '<', '>', '`'}: inc j
      var url = line[i ..< j]
      trimUrl url
      if url.len > scheme: yield HintSpan(kind: hkUrl, first: i, text: url)
    i = line.find("http", j)

proc digitsEnd(line: string, i: int): int =
  result = i
  while result < line.len and line[result] in Digits: inc result

proc positionEnd(line: string, i: int): int =
  ## The end of `:12`, `:12:5`, `(12)` or `(12, 5)` at `i`; `i` when none.
  result = i
  if i >= line.len: return
  if line[i] == ':':
    for _ in 1..2:
      if result >= line.len or line[result] != ':': break
      let e = line.digitsEnd(result + 1)
      if e == result + 1: break
      result = e
  elif line[i] == '(':
    var e = line.digitsEnd(i + 1)
    if e == i + 1: return
    if e < line.len and line[e] == ',':
      var j = e + 1
      while j < line.len and line[j] == ' ': inc j
      e = line.digitsEnd(j)
      if e == j: return
    if e < line.len and line[e] == ')': result = e + 1

iterator paths(line: string): HintSpan =
  ## What may name a file; whether it does is the caller's to find out.
  var i = 0
  while i < line.len:
    if line[i] in PathStop:
      inc i
      continue
    var j = i
    while j < line.len and line[j] notin PathStop: inc j
    # `C:\...`: the colon after a drive letter is part of the path
    if j == i + 1 and line[i] in Letters and j + 1 < line.len and
       line[j] == ':' and line[j + 1] in {'/', '\\'}:
      inc j
      while j < line.len and line[j] notin PathStop: inc j
    var stop = line.positionEnd(j)
    var path = line[i ..< j]
    if stop == j:
      path = path.strip(leading = false, chars = {'.'})   # end of a sentence
      stop = i + path.len
    let slash = '/' in path or '\\' in path
    var ok = slash
    if not ok:
      let lower = path.toLowerAscii
      for ext in SourceExts:
        if lower.len > ext.len and lower.endsWith(ext): ok = true
    # `name(3)` without a dot is a call, not a position
    if stop > i + path.len and (line[j] == ':' or '.' in path): ok = true
    if ok: yield HintSpan(kind: hkPath, first: i, text: line[i ..< stop])
    i = max(stop, i + 1)

proc isHash(word: string): bool =
  word.len in 7..40 and word.allCharsInSet({'0'..'9', 'a'..'f'}) and
    word.find(Digits) >= 0 and word.find({'a'..'f'}) >= 0

iterator words(line: string): HintSpan =
  ## Runs of letters, digits and `_` (hashes and identifiers).
  var i = 0
  var first = -1
  var count = 0
  while i <= line.len:
    var r = Rune(0)
    var size = 1
    if i < line.len:
      r = line.runeAt(i)
      size = max(line.runeLenAt(i), 1)
    let c = int32(r)
    if (c < 128 and char(c) in IdentChars) or (c >= 128 and r.isAlpha):
      if first < 0:
        first = i
        count = 0
      inc count
    elif first >= 0:
      let word = line[first ..< i]
      if word.isHash:
        yield HintSpan(kind: hkHash, first: first, text: word)
      let head = word.runeAt(0)
      if count >= 3 and (word[0] == '_' or head.isAlpha):
        yield HintSpan(kind: hkWord, first: first, text: word)
      first = -1
    i += size

proc findHints*(line: string, kinds: set[HintKind],
                isFile: proc(text: string): bool): seq[HintSpan] =
  ## The targets of `kinds` in `line`, left to right. A path counts when `isFile` says so (it
  ## is only asked outside URLs); a hash or a word only outside what counts.
  result = @[]
  var taken: seq[Slice[int]] = @[]
  template free(s: HintSpan): bool =
    block:
      var ok = true
      for t in taken:
        if s.first <= t.b and s.first + s.text.len > t.a:
          ok = false
          break
      ok
  template take(s: HintSpan) =
    taken.add s.first ..< s.first + s.text.len
    result.add s
  if hkUrl in kinds:
    for s in urls(line): take s
  if hkPath in kinds:
    for s in paths(line):
      if free(s) and isFile(s.text): take s
  if hkHash in kinds:
    for s in words(line):
      if s.kind == hkHash and free(s): take s
  if hkWord in kinds:
    for s in words(line):
      if s.kind == hkWord and free(s): take s
  result.sort(proc(a, b: HintSpan): int = cmp(a.first, b.first))
