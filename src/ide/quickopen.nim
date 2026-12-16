## Quick Open (`Ctrl+P`) and Command Palette (`Shift+Ctrl+P`): pure query
## parsing, fuzzy matching, ranking and row formatting. Zero UI widgets and
## zero regular expressions.

import std/[os, strutils, algorithm]
import ./[fuzzy, fastsyms]

type
  QuickOpenMode* = enum
    qmAll, qmSymbols, qmFileSymbols, qmActions

  QuickOpenKind* = enum
    qkFile, qkSymbol, qkAction

  QuickActionInfo* = object
    id*: int
    caption*, hint*, shortcut*: string
    enabled*: bool

  QuickOpenItem* = object
    kind*: QuickOpenKind
    label*, detail*, file*: string
    line*, col*: int       ## `qkFile`: 1-based line (`0` = none); `qkSymbol`: 0-based line and col
    actId*: int
    score*: int

  QuickQuery* = object
    mode*: QuickOpenMode
    text*: string
    line*: int             ## 1-based line number (`0` = none)

func cleanCaption(s: string): string =
  ## Strips `&` menu mnemonics (`&&` becomes `&`).
  result = newStringOfCap(s.len)
  var i = 0
  while i < s.len:
    if s[i] == '&':
      if i + 1 < s.len and s[i + 1] == '&':
        result.add '&'
        i += 2
      else:
        inc i
    else:
      result.add s[i]
      inc i

func parseQuickQuery*(raw: string): QuickQuery =
  ## Parses a Quick Open query string:
  ## - leading `>` -> `qmActions`
  ## - leading `@` -> `qmSymbols`
  ## - leading `#` -> `qmFileSymbols`
  ## - otherwise `qmAll`, extracting a trailing `:<digits>` as 1-based `line`.
  let s = raw.strip
  if s.startsWith(">"):
    return QuickQuery(mode: qmActions, text: s[1 .. ^1].strip, line: 0)
  if s.startsWith("@"):
    return QuickQuery(mode: qmSymbols, text: s[1 .. ^1].strip, line: 0)
  if s.startsWith("#"):
    return QuickQuery(mode: qmFileSymbols, text: s[1 .. ^1].strip, line: 0)
  let colon = s.rfind(':')
  if colon >= 0 and colon + 1 < s.len:
    var allDigits = true
    for i in colon + 1 ..< s.len:
      if s[i] notin {'0' .. '9'}:
        allDigits = false
        break
    if allDigits:
      try:
        let n = parseInt(s[colon + 1 .. ^1])
        if n > 0:
          return QuickQuery(mode: qmAll, text: s[0 ..< colon].strip, line: n)
      except ValueError:
        discard
  QuickQuery(mode: qmAll, text: s, line: 0)

proc relPathOf(file, projectDir: string): string =
  ## Relative path from `projectDir` with `/` separators (or `file` when outside).
  if projectDir.len > 0:
    var pEnd = projectDir.high
    while pEnd >= 0 and projectDir[pEnd] in {'/', '\\'}: dec pEnd
    let pLen = pEnd + 1
    if pLen > 0 and file.len > pLen + 1 and file[pLen] in {'/', '\\'}:
      var samePrefix = true
      when defined(windows):
        for i in 0 ..< pLen:
          if toLowerAscii(file[i]) != toLowerAscii(projectDir[i]):
            samePrefix = false
            break
      else:
        for i in 0 ..< pLen:
          if file[i] != projectDir[i]:
            samePrefix = false
            break
      if samePrefix:
        let rel = file[pLen + 1 .. ^1]
        if not rel.contains(".."):
          if '\\' in rel: return rel.replace('\\', '/')
          return rel
    try:
      let rel = relativePath(file, projectDir).replace('\\', '/')
      if rel.len > 0 and not rel.startsWith(".."):
        return rel
    except ValueError, OSError:
      discard
  if '\\' in file: file.replace('\\', '/') else: file

proc formatQuickRow*(item: QuickOpenItem): string =
  ## One-line display text for the Quick Open ListBox.
  let tag = case item.kind
    of qkFile: "[File] "
    of qkSymbol: "[Sym] "
    of qkAction: "[Cmd] "
  # a file in the project folder itself: its path is just the name again
  if item.detail.len > 0 and not (item.kind == qkFile and item.detail == item.label):
    tag & item.label & "   " & item.detail
  else:
    tag & item.label

proc quickFuzzyScore(q, text: string): tuple[ok: bool, score: int] =
  result = fuzzyScore(q, text)
  if not result.ok:
    var hasUp = false
    for c in q:
      if c in {'A'..'Z'}:
        hasUp = true
        break
    if hasUp:
      result = fuzzyScoreLower(q, text)
      if result.ok: result.score -= 5

func symbolDetail(s: FastSym, suffix: string): string =
  let td = typeDetail(s)
  if td.len > 0: td & " · " & suffix else: suffix

func cmpQuickItem(a, b: QuickOpenItem): int =
  result = cmp(b.score, a.score)
  if result == 0: result = cmp(a.label.len, b.label.len)
  if result == 0: result = cmp(a.label, b.label)
  if result == 0: result = cmp(a.detail, b.detail)

proc heapPushTop(heap: var seq[QuickOpenItem], item: QuickOpenItem, limit: int) =
  ## Maintains a max-heap of size <= `limit` ordered by worst-first (`cmpQuickItem`).
  if limit <= 0:
    heap.add item
    return
  if heap.len < limit:
    heap.add item
    var i = heap.high
    while i > 0:
      let p = (i - 1) shr 1
      if cmpQuickItem(heap[i], heap[p]) > 0:
        swap(heap[i], heap[p])
        i = p
      else:
        break
    return
  if cmpQuickItem(item, heap[0]) >= 0:
    return
  heap[0] = item
  var i = 0
  while true:
    let l = (i shl 1) + 1
    if l >= heap.len: break
    var best = l
    let r = l + 1
    if r < heap.len and cmpQuickItem(heap[r], heap[l]) > 0:
      best = r
    if cmpQuickItem(heap[best], heap[i]) > 0:
      swap(heap[i], heap[best])
      i = best
    else:
      break

proc canBeatHeap(heap: seq[QuickOpenItem], limit, score, labelLen: int,
                 labelSlice: openArray[char]): bool {.inline.} =
  if limit <= 0 or heap.len < limit: return true
  if score != heap[0].score: return score > heap[0].score
  if labelLen != heap[0].label.len: return labelLen < heap[0].label.len
  for i in 0 ..< labelLen:
    if labelSlice[i] != heap[0].label[i]:
      return labelSlice[i] < heap[0].label[i]
  true

proc lastSlashOf(s: string): int {.inline.} =
  result = -1
  for i in countdown(s.high, 0):
    if s[i] == '/' or s[i] == '\\':
      return i

proc queryQuickOpen*(raw: string, files: seq[string], projectDir: string,
                     syms: seq[(string, FileSyms)], acts: seq[QuickActionInfo],
                     limit = 100, activeFile = "",
                     activeSyms: FileSyms = FileSyms()): seq[QuickOpenItem] =
  ## Ranks matching files, symbols and/or IDE actions for `raw`, sorted by
  ## descending score (ties by shorter label; empty `#` file-symbol queries
  ## are ordered by ascending declaration line) and capped at `limit`.
  let q = parseQuickQuery(raw)
  if limit > 0:
    result = newSeqOfCap[QuickOpenItem](limit)
  case q.mode
  of qmActions:
    for a in acts:
      if not a.enabled: continue
      let cap = cleanCaption(a.caption)
      if cap.len == 0: continue
      let cm = quickFuzzyScore(q.text, cap)
      var matched = false
      var score = 0
      if cm.ok:
        matched = true
        score = cm.score + (if q.text.len > 0: 20 else: 0)
      elif q.text.len > 0 and a.hint.len > 0:
        let hm = quickFuzzyScore(q.text, a.hint)
        if hm.ok:
          matched = true
          score = hm.score
      if matched and canBeatHeap(result, limit, score, cap.len, cap):
        heapPushTop(result, QuickOpenItem(kind: qkAction, label: cap, detail: a.shortcut,
                                          actId: a.id, score: score), limit)
  of qmSymbols:
    for (file, fs) in syms:
      var rel = ""
      var relLoaded = false
      for s in fs.syms:
        if s.scopeTo != high(int): continue
        let m = quickFuzzyScore(q.text, s.name)
        if not m.ok: continue
        if not canBeatHeap(result, limit, m.score, s.name.len, s.name): continue
        if not relLoaded:
          rel = relPathOf(file, projectDir)
          relLoaded = true
        heapPushTop(result, QuickOpenItem(kind: qkSymbol, label: s.name,
                                          detail: symbolDetail(s, rel),
                                          file: file, line: s.line, col: s.col, score: m.score), limit)
  of qmFileSymbols:
    if activeFile.len > 0:
      for s in activeSyms.syms:
        if s.scopeTo != high(int) and not (s.kind.isRoutine or s.kind.isTypeKind):
          continue
        let m = quickFuzzyScore(q.text, s.name)
        if not m.ok: continue
        result.add QuickOpenItem(kind: qkSymbol, label: s.name,
                                 detail: symbolDetail(s, "L" & $(s.line + 1)),
                                 file: activeFile, line: s.line, col: s.col, score: m.score)
  of qmAll:
    let emptyQuery = q.text.len == 0
    for file in files:
      let slash = lastSlashOf(file)
      let nameStart = slash + 1
      let nameLen = file.len - nameStart
      if emptyQuery:
        if not canBeatHeap(result, limit, 30, nameLen, file.toOpenArray(nameStart, file.high)):
          continue
        let rel = relPathOf(file, projectDir)
        let name = file[nameStart .. ^1]
        let det = if q.line > 0: rel & ":" & $q.line else: rel
        heapPushTop(result, QuickOpenItem(kind: qkFile, label: name, detail: det,
                                          file: file, line: q.line, col: 0, score: 30), limit)
      else:
        let rel = relPathOf(file, projectDir)
        let m = pathScore(q.text, rel)
        if not m.ok: continue
        if not canBeatHeap(result, limit, m.score, nameLen, file.toOpenArray(nameStart, file.high)):
          continue
        let name = file[nameStart .. ^1]
        let det = if q.line > 0: rel & ":" & $q.line else: rel
        heapPushTop(result, QuickOpenItem(kind: qkFile, label: name, detail: det,
                                          file: file, line: q.line, col: 0, score: m.score), limit)
    if q.text.len >= 2 and q.line == 0:
      for (file, fs) in syms:
        var rel = ""
        var relLoaded = false
        for s in fs.syms:
          if s.scopeTo != high(int): continue
          if not (s.kind.isRoutine or s.kind.isTypeKind): continue
          let m = quickFuzzyScore(q.text, s.name)
          if not m.ok: continue
          if not canBeatHeap(result, limit, m.score, s.name.len, s.name): continue
          if not relLoaded:
            rel = relPathOf(file, projectDir)
            relLoaded = true
          heapPushTop(result, QuickOpenItem(kind: qkSymbol, label: s.name,
                                            detail: symbolDetail(s, rel),
                                            file: file, line: s.line, col: s.col, score: m.score), limit)

  if q.mode == qmFileSymbols and q.text.len == 0:
    result.sort(proc(a, b: QuickOpenItem): int =
      result = cmp(a.line, b.line)
      if result == 0: result = cmp(a.col, b.col)
      if result == 0: result = cmp(a.label, b.label))
    if limit > 0 and result.len > limit:
      result.setLen(limit)
  elif q.mode == qmFileSymbols:
    result.sort(proc(a, b: QuickOpenItem): int =
      result = cmp(b.score, a.score)
      if result == 0: result = cmp(a.label.len, b.label.len)
      if result == 0: result = cmp(a.line, b.line)
      if result == 0: result = cmp(a.label, b.label)
      if result == 0: result = cmp(a.detail, b.detail))
    if limit > 0 and result.len > limit:
      result.setLen(limit)
  else:
    result.sort(cmpQuickItem)
