## IntelliJ-style camel-hump and word-start fuzzy matcher: "cmp" finds
## compileToWasm, "fb" finds fooBar and foo_bar, "ws/ma" finds
## workspace/main.nim. Letters must appear in order; starts of words and runs
## score higher; case matters only for upper-case pattern letters.

import std/strutils

type FuzzyMatch* = object
  ok*: bool
  score*: int
  hits*: seq[int]   ## matched byte positions in the candidate

proc isWordStart(s: string, i: int): bool =
  if i == 0: return true
  let p = s[i - 1]
  let c = s[i]
  (p in {'_', '-', '.', '/', ' ', '\\', '[', '('} and c != p) or
    (c in {'A'..'Z'} and p in {'a'..'z', '0'..'9'}) or
    (c in {'A'..'Z'} and p in {'A'..'Z'} and i + 1 < s.len and s[i + 1] in {'a'..'z'}) or
    (c in {'0'..'9'} and p notin {'0'..'9'})

proc fuzzyMatch*(pattern, candidate: string, strict = false): FuzzyMatch =
  ## Greedy match that prefers word starts, falling back to any letter.
  ## Strict (IntelliJ's camel humps): a letter continues the previous match
  ## or starts a word, nothing in between.
  let pat = pattern.strip
  if pat.len == 0: return FuzzyMatch(ok: true, score: 0)
  var hits: seq[int]
  var score = 0
  var ci = 0
  var prev = -2
  var pi = 0
  while pi < pat.len:
    let pc = pat[pi]
    if pc == ' ' or pc == '*':
      inc pi
      continue
    let want = toLowerAscii(pc)
    let exactCase = pc in {'A'..'Z'}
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
    hits.add found
    prev = found
    ci = found + 1
    inc pi
  score -= candidate.len div 4
  if candidate.len == pat.len: score += 20
  FuzzyMatch(ok: true, score: score, hits: hits)

proc hasUpper(s: string): bool =
  for c in s:
    if c in {'A'..'Z'}: return true

proc pathMatchRaw(p, normPath: string): FuzzyMatch =
  let slash = normPath.rfind('/')
  let name = normPath[slash + 1 .. ^1]
  if '/' notin p:
    var m = fuzzyMatch(p, name)
    if m.ok:
      for h in m.hits.mitems: h += slash + 1
      m.score += 30
      return m
    return fuzzyMatch(p, normPath)
  fuzzyMatch(p.replace("/", ""), normPath)

proc pathMatch*(pattern, path: string): FuzzyMatch =
  ## Matches the file name first (with a bonus score); a pattern with `/` or
  ## `\` matches across the full path. Falls back to case-insensitive matching
  ## with a small penalty when uppercase letters in `pattern` do not match.
  let p = pattern.replace('\\', '/')
  let normPath = path.replace('\\', '/')
  result = pathMatchRaw(p, normPath)
  if not result.ok and hasUpper(p):
    result = pathMatchRaw(p.toLowerAscii, normPath)
    if result.ok: result.score -= 5
