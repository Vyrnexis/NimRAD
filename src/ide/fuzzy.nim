## IntelliJ-style camel-hump and word-start fuzzy matcher: "cmp" finds
## compileToWasm, "fb" finds fooBar and foo_bar, "ws/ma" finds
## workspace/main.nim. Letters must appear in order; starts of words and runs
## score higher; case matters only for upper-case pattern letters.

import std/strutils

type FuzzyMatch* = object
  ok*: bool
  score*: int
  hits*: seq[int]   ## matched byte positions in the candidate

proc isWordStart(s: openArray[char], i: int): bool {.inline.} =
  if i == 0: return true
  let p = s[i - 1]
  let c = s[i]
  (p in {'_', '-', '.', '/', ' ', '\\', '[', '('} and c != p) or
    (c in {'A'..'Z'} and p in {'a'..'z', '0'..'9'}) or
    (c in {'A'..'Z'} and p in {'A'..'Z'} and i + 1 < s.len and s[i + 1] in {'a'..'z'}) or
    (c in {'0'..'9'} and p notin {'0'..'9'})

proc fuzzyCore(pattern, candidate: openArray[char], strict: bool,
               forceLower, skipSlash: static bool,
               needHits: static bool): FuzzyMatch =
  var p0 = 0
  var p1 = pattern.high
  while p0 <= p1 and pattern[p0] in {' ', '\t', '\r', '\n'}: inc p0
  while p1 >= p0 and pattern[p1] in {' ', '\t', '\r', '\n'}: dec p1
  when skipSlash:
    while p0 <= p1 and pattern[p0] in {'/', '\\', ' ', '\t', '\r', '\n'}: inc p0
    while p1 >= p0 and pattern[p1] in {'/', '\\', ' ', '\t', '\r', '\n'}: dec p1
  if p0 > p1: return FuzzyMatch(ok: true, score: 0)
  var patLen = p1 - p0 + 1
  when needHits:
    var hits: seq[int]
  var score = 0
  var ci = 0
  var prev = -2
  var pi = p0
  while pi <= p1:
    let rawPc = pattern[pi]
    when skipSlash:
      if rawPc == '/' or rawPc == '\\':
        dec patLen
        inc pi
        continue
    if rawPc == ' ' or rawPc == '*':
      inc pi
      continue
    let want = toLowerAscii(rawPc)
    let pc = when forceLower: want else: rawPc
    let exactCase = (not forceLower) and (rawPc in {'A'..'Z'})
    var found = -1
    if prev >= 0 and prev + 1 < candidate.len and toLowerAscii(candidate[prev + 1]) == want and
        (not exactCase or candidate[prev + 1] == pc):
      found = prev + 1
    else:
      var j = ci
      while j < candidate.len:
        if toLowerAscii(candidate[j]) == want and (not exactCase or candidate[j] == pc) and isWordStart(candidate, j):
          found = j
          break
        inc j
      if found < 0 and not strict:
        j = ci
        while j < candidate.len:
          if toLowerAscii(candidate[j]) == want and (not exactCase or candidate[j] == pc):
            found = j
            break
          inc j
    if found < 0: return FuzzyMatch(ok: false)
    if found == prev + 1: score += 15
    if isWordStart(candidate, found): score += 10
    if candidate[found] == pc: score += 1
    if found == 0: score += 8
    when needHits:
      hits.add found
    prev = found
    ci = found + 1
    inc pi
  score -= candidate.len div 4
  if candidate.len == patLen: score += 20
  when needHits:
    FuzzyMatch(ok: true, score: score, hits: hits)
  else:
    FuzzyMatch(ok: true, score: score)

proc fuzzyMatch*(pattern, candidate: string, strict = false): FuzzyMatch =
  ## Greedy match that prefers word starts, falling back to any letter.
  ## Strict (IntelliJ's camel humps): a letter continues the previous match
  ## or starts a word, nothing in between.
  fuzzyCore(pattern, candidate, strict, forceLower = false, skipSlash = false, needHits = true)

proc fuzzyScore*(pattern, candidate: string, strict = false): tuple[ok: bool, score: int] =
  ## Like `fuzzyMatch`, without allocating `hits`.
  let m = fuzzyCore(pattern, candidate, strict, forceLower = false, skipSlash = false, needHits = false)
  (m.ok, m.score)

proc fuzzyScoreLower*(pattern, candidate: string, strict = false): tuple[ok: bool, score: int] =
  ## Case-insensitive fallback scoring without allocating a lowercased `pattern` or `hits`.
  let m = fuzzyCore(pattern, candidate, strict, forceLower = true, skipSlash = false, needHits = false)
  (m.ok, m.score)

proc hasUpper(s: string): bool {.inline.} =
  for c in s:
    if c in {'A'..'Z'}: return true

proc pathMatchCore(pattern, path: string, forceLower: static bool,
                   needHits: static bool): FuzzyMatch =
  var patHasSlash = false
  for c in pattern:
    if c == '/' or c == '\\':
      patHasSlash = true
      break
  var lastSlash = -1
  for i in countdown(path.high, 0):
    if path[i] == '/' or path[i] == '\\':
      lastSlash = i
      break
  if not patHasSlash:
    var m = fuzzyCore(pattern, path.toOpenArray(lastSlash + 1, path.high),
                      strict = false, forceLower = forceLower,
                      skipSlash = false, needHits = needHits)
    if m.ok:
      when needHits:
        for h in m.hits.mitems: h += lastSlash + 1
      m.score += 30
      return m
    return fuzzyCore(pattern, path, strict = false, forceLower = forceLower,
                     skipSlash = false, needHits = needHits)
  fuzzyCore(pattern, path, strict = false, forceLower = forceLower,
            skipSlash = true, needHits = needHits)

proc pathMatch*(pattern, path: string): FuzzyMatch =
  ## Matches the file name first (with a bonus score); a pattern with `/` or
  ## `\` matches across the full path. Falls back to case-insensitive matching
  ## with a small penalty when uppercase letters in `pattern` do not match.
  result = pathMatchCore(pattern, path, forceLower = false, needHits = true)
  if not result.ok and hasUpper(pattern):
    result = pathMatchCore(pattern, path, forceLower = true, needHits = true)
    if result.ok: result.score -= 5

proc pathScore*(pattern, path: string): tuple[ok: bool, score: int] =
  ## Like `pathMatch`, without allocating `hits` or normalized strings.
  var m = pathMatchCore(pattern, path, forceLower = false, needHits = false)
  if not m.ok and hasUpper(pattern):
    m = pathMatchCore(pattern, path, forceLower = true, needHits = false)
    if m.ok: m.score -= 5
  (m.ok, m.score)
