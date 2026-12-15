## wordindex.nim -- word-index completion fallback from open files.
##
## Ported from `Araq/focim` (`src/focim/wordindex.nim`), MIT License, see NOTICE.
## Copyright (c) 2026 Andreas Rumpf
##
## Collects identifier-like words from open editor buffers (cached per buffer
## text version) and ranks them by prefix/fuzzy match (`fuzzy`), proximity to
## the caret, and frequency when neither the language server nor nimsuggest
## answers a completion request.

import std/[algorithm, sets, tables]
from std/strutils import toLowerAscii, startsWith, splitLines, strip
import ./fuzzy
from ./nimsource import NimKeywords

const
  MinWordLen* = 2
    ## Single letters are faster to type than to pick from a list.
  DefaultWordLimit* = 100
    ## Maximum number of word-index fallback candidates returned.
  WordChars* = {'a'..'z', 'A'..'Z', '0'..'9', '_', '\128'..'\255'}

proc isWordStart*(c: char): bool {.inline.} =
  c in {'a'..'z', 'A'..'Z', '_', '\128'..'\255'}

# ---------------------------------------------------------------------------
# A bag of words: unique, insertion order
# ---------------------------------------------------------------------------

type
  WordBag* = object
    words*: seq[string]
    seen: HashSet[string]

proc add*(b: var WordBag; w: string): bool {.discardable.} =
  ## True when the word was not in the bag yet.
  if w in b.seen: return false
  b.seen.incl w
  b.words.add w
  result = true

proc len*(b: WordBag): int {.inline.} = b.words.len
proc contains*(b: WordBag; w: string): bool {.inline.} = w in b.seen

proc clear*(b: var WordBag) =
  b.words.setLen 0
  b.seen.clear()

# ---------------------------------------------------------------------------
# Scanning text for words (ported from Araq/focim)
# ---------------------------------------------------------------------------

proc scanWords*(text: string; dest: var WordBag; skipAround = -1) =
  ## Every word in `text`, in the order it occurs. A token that starts with a
  ## digit is skipped (keeps `0xffff`, `1e9`, `3u8` out). The word containing
  ## `skipAround` is left out so a half-typed name is not offered as its own
  ## completion.
  var i = 0
  while i < text.len:
    if isWordStart(text[i]):
      let start = i
      while i < text.len and text[i] in WordChars: inc i
      if i - start >= MinWordLen and
         not (skipAround >= start and skipAround <= i):
        dest.add text[start ..< i]
    elif text[i] in {'0'..'9'}:
      inc i
      while i < text.len and text[i] in WordChars: inc i
    else:
      inc i

# ---------------------------------------------------------------------------
# Matching (ported from Araq/focim)
# ---------------------------------------------------------------------------

proc stylePrefix*(word, prefix: string): bool =
  ## Nim identifier prefix match: the first character decides case, everything
  ## after it ignores case and underscores.
  if prefix.len == 0: return true
  if word.len == 0 or word[0] != prefix[0]: return false
  var i = 1
  var j = 1
  while true:
    while j < prefix.len and prefix[j] == '_': inc j
    if j >= prefix.len: return true
    while i < word.len and word[i] == '_': inc i
    if i >= word.len: return false
    if word[i].toLowerAscii != prefix[j].toLowerAscii: return false
    inc i
    inc j

proc containsIgnoreCase*(word, part: string): bool =
  if part.len == 0: return true
  if part.len > word.len: return false
  for start in 0 .. word.len - part.len:
    var k = 0
    while k < part.len and word[start + k].toLowerAscii == part[k].toLowerAscii:
      inc k
    if k == part.len: return true
  result = false

# ---------------------------------------------------------------------------
# Word sets & index (ported from Araq/focim)
# ---------------------------------------------------------------------------

type
  WordSet* = object
    name*: string
    words*: seq[string]

  WordIndex* = object
    sets*: seq[WordSet]
    live: WordBag
    merged: WordBag
    sorted: bool
    version*: int

proc addWord(idx: var WordIndex; w: string; live: bool) =
  if live: idx.live.add w
  if idx.merged.add(w):
    idx.sorted = false
    inc idx.version

proc rebuild(idx: var WordIndex) =
  idx.merged.clear()
  for s in idx.sets:
    for w in s.words: idx.merged.add w
  for w in idx.live.words: idx.merged.add w
  idx.sorted = false
  inc idx.version

proc addSet*(idx: var WordIndex; s: WordSet) =
  ## Add a named set, replacing one of the same name.
  for i in 0 ..< idx.sets.len:
    if idx.sets[i].name == s.name:
      idx.sets[i] = s
      idx.rebuild()
      return
  idx.sets.add s
  for w in s.words: idx.addWord(w, live = false)

proc dropSet*(idx: var WordIndex; name: string): bool =
  for i in 0 ..< idx.sets.len:
    if idx.sets[i].name == name:
      idx.sets.delete i
      idx.rebuild()
      return true
  result = false

proc wordCount*(idx: WordIndex): int {.inline.} = idx.merged.len
proc liveCount*(idx: var WordIndex): int {.inline.} = idx.live.len

proc complete*(idx: var WordIndex; prefix: string; limit = DefaultWordLimit): seq[string] =
  ## Exact prefix, then Nim style prefix, then case-insensitive substring.
  result = @[]
  if idx.merged.len == 0: return
  if not idx.sorted:
    sort idx.merged.words
    idx.sorted = true
  if prefix.len == 0:
    for w in idx.merged.words:
      result.add w
      if result.len >= limit: return
    return
  for w in idx.merged.words:
    if w.startsWith(prefix):
      result.add w
      if result.len >= limit: return
  for w in idx.merged.words:
    if not w.startsWith(prefix) and stylePrefix(w, prefix):
      result.add w
      if result.len >= limit: return
  for w in idx.merged.words:
    if not w.startsWith(prefix) and not stylePrefix(w, prefix) and
       w.containsIgnoreCase(prefix):
      result.add w
      if result.len >= limit: return

proc toText*(s: WordSet): string =
  var words = s.words
  sort words
  result = newStringOfCap(words.len * 12 + s.name.len + 2)
  result.add s.name
  result.add '\n'
  for w in words:
    result.add w
    result.add '\n'

proc parseWordSet*(text: string): WordSet =
  result = WordSet(name: "", words: @[])
  var first = true
  for line in text.splitLines:
    let w = line.strip
    if first:
      result.name = w
      first = false
    elif w.len > 0:
      result.words.add w

# ---------------------------------------------------------------------------
# Per-buffer word index with frequency & proximity ranking
# ---------------------------------------------------------------------------

type
  WordEntry* = object
    word*: string
    count*: int
    lines*: seq[int]   ## sorted 0-based line numbers where `word` appears

  FileWordIndex* = object
    entries*: seq[WordEntry]
    byWord*: Table[string, int]

proc buildFileWordIndex*(text: string): FileWordIndex =
  ## Single-pass tokenizer over `text` recording word frequency and sorted
  ## line positions for proximity ranking.
  var i = 0
  var line = 0
  while i < text.len:
    let c = text[i]
    if c == '\n':
      inc line
      inc i
    elif isWordStart(c):
      let start = i
      while i < text.len and text[i] in WordChars: inc i
      if i - start >= MinWordLen:
        let w = text[start ..< i]
        let idx = result.byWord.getOrDefault(w, -1)
        if idx >= 0:
          inc result.entries[idx].count
          if result.entries[idx].lines[^1] != line:
            result.entries[idx].lines.add line
        else:
          result.byWord[w] = result.entries.len
          result.entries.add WordEntry(word: w, count: 1, lines: @[line])
    elif c in {'0'..'9'}:
      inc i
      while i < text.len and text[i] in WordChars: inc i
    else:
      inc i

proc nearestLineDist*(lines: openArray[int], caretLine: int): int =
  ## Minimum line distance from `caretLine` to any occurrence in sorted `lines`.
  if lines.len == 0: return high(int)
  let pos = lowerBound(lines, caretLine)
  result = high(int)
  if pos < lines.len:
    result = min(result, abs(lines[pos] - caretLine))
  if pos > 0:
    result = min(result, abs(caretLine - lines[pos - 1]))

proc isNimKeyword(w: string): bool {.inline.} =
  w in NimKeywords

type
  RankedWord = object
    word: string
    tier: int       ## 3 = exact prefix, 2 = stylePrefix, 1 = fuzzy, 0 = empty prefix
    fuzzy: int
    inActive: bool
    dist: int
    freq: int

proc queryOpenWords*(active: FileWordIndex, others: openArray[FileWordIndex],
                     caretLine: int, prefix: string, excludeWord = "",
                     includeKeywords = false, limit = DefaultWordLimit): seq[string] =
  ## Collects and ranks words from `active` and `others` by:
  ## 1. Match tier (exact prefix > Nim style prefix > fuzzy match via `fuzzy.nim`)
  ## 2. Active file & line proximity to `caretLine`
  ## 3. Frequency across open files
  ## 4. Shorter length, then alphabetical order
  ## Excludes `excludeWord` (the word under the caret) and optionally Nim keywords.
  if limit <= 0: return @[]

  var combined = initTable[string, tuple[freq: int, inActive: bool, dist: int]]()

  for e in active.entries:
    if e.word == excludeWord: continue
    if not includeKeywords and e.word.isNimKeyword: continue
    combined[e.word] = (e.count, true, nearestLineDist(e.lines, caretLine))

  for other in others:
    for e in other.entries:
      if e.word == excludeWord: continue
      if not includeKeywords and e.word.isNimKeyword: continue
      combined.withValue(e.word, val):
        val.freq += e.count
      do:
        combined[e.word] = (e.count, false, high(int))

  var ranked: seq[RankedWord]
  for w, info in combined:
    if prefix.len == 0:
      ranked.add RankedWord(word: w, tier: 0, fuzzy: 0,
                            inActive: info.inActive, dist: info.dist, freq: info.freq)
    elif w.startsWith(prefix):
      ranked.add RankedWord(word: w, tier: 3, fuzzy: 0,
                            inActive: info.inActive, dist: info.dist, freq: info.freq)
    elif stylePrefix(w, prefix):
      ranked.add RankedWord(word: w, tier: 2, fuzzy: 0,
                            inActive: info.inActive, dist: info.dist, freq: info.freq)
    else:
      let fm = fuzzyScore(prefix, w)
      if fm.ok:
        ranked.add RankedWord(word: w, tier: 1, fuzzy: fm.score,
                              inActive: info.inActive, dist: info.dist, freq: info.freq)

  ranked.sort(proc(a, b: RankedWord): int =
    result = cmp(b.tier, a.tier)
    if result == 0 and a.tier == 1:
      result = cmp(b.fuzzy, a.fuzzy)
    if result == 0:
      result = cmp(not a.inActive, not b.inActive)
    if result == 0 and a.inActive:
      result = cmp(a.dist, b.dist)
    if result == 0:
      result = cmp(b.freq, a.freq)
    if result == 0:
      result = cmp(a.word.len, b.word.len)
    if result == 0:
      result = cmp(a.word, b.word)
  )

  let n = min(ranked.len, limit)
  result = newSeqOfCap[string](n)
  for i in 0 ..< n:
    result.add ranked[i].word
