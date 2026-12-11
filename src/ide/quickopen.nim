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
    try:
      let rel = relativePath(file, projectDir).replace('\\', '/')
      if rel.len > 0 and not rel.startsWith(".."):
        return rel
    except ValueError, OSError:
      discard
  file.replace('\\', '/')

proc formatQuickRow*(item: QuickOpenItem): string =
  ## One-line display text for the Quick Open ListBox.
  let tag = case item.kind
    of qkFile: "[File] "
    of qkSymbol: "[Sym] "
    of qkAction: "[Cmd] "
  if item.detail.len > 0:
    tag & item.label & "   " & item.detail
  else:
    tag & item.label

proc quickFuzzy(q, text: string): FuzzyMatch =
  result = fuzzyMatch(q, text)
  if not result.ok:
    let lower = q.toLowerAscii
    if lower != q:
      result = fuzzyMatch(lower, text)
      if result.ok: result.score -= 5

func symbolDetail(s: FastSym, suffix: string): string =
  let td = typeDetail(s)
  if td.len > 0: td & " · " & suffix else: suffix

proc queryQuickOpen*(raw: string, files: seq[string], projectDir: string,
                     syms: seq[(string, FileSyms)], acts: seq[QuickActionInfo],
                     limit = 100, activeFile = "",
                     activeSyms: FileSyms = FileSyms()): seq[QuickOpenItem] =
  ## Ranks matching files, symbols and/or IDE actions for `raw`, sorted by
  ## descending score (ties by shorter label; empty `#` file-symbol queries
  ## are ordered by ascending declaration line) and capped at `limit`.
  let q = parseQuickQuery(raw)
  case q.mode
  of qmActions:
    for a in acts:
      if not a.enabled: continue
      let cap = cleanCaption(a.caption)
      if cap.len == 0: continue
      let cm = quickFuzzy(q.text, cap)
      var matched = false
      var score = 0
      if cm.ok:
        matched = true
        score = cm.score + (if q.text.len > 0: 20 else: 0)
      elif q.text.len > 0 and a.hint.len > 0:
        let hm = quickFuzzy(q.text, a.hint)
        if hm.ok:
          matched = true
          score = hm.score
      if matched:
        result.add QuickOpenItem(kind: qkAction, label: cap, detail: a.shortcut,
                                 actId: a.id, score: score)
  of qmSymbols:
    for (file, fs) in syms:
      let rel = relPathOf(file, projectDir)
      for s in fs.syms:
        if s.scopeTo != high(int): continue
        let m = quickFuzzy(q.text, s.name)
        if not m.ok: continue
        result.add QuickOpenItem(kind: qkSymbol, label: s.name,
                                 detail: symbolDetail(s, rel),
                                 file: file, line: s.line, col: s.col, score: m.score)
  of qmFileSymbols:
    if activeFile.len > 0:
      for s in activeSyms.syms:
        if s.scopeTo != high(int) and not (s.kind.isRoutine or s.kind.isTypeKind):
          continue
        let m = quickFuzzy(q.text, s.name)
        if not m.ok: continue
        result.add QuickOpenItem(kind: qkSymbol, label: s.name,
                                 detail: symbolDetail(s, "L" & $(s.line + 1)),
                                 file: activeFile, line: s.line, col: s.col, score: m.score)
  of qmAll:
    for file in files:
      let rel = relPathOf(file, projectDir)
      let m = pathMatch(q.text, rel)
      if not m.ok: continue
      let name = extractFilename(file)
      let det = if q.line > 0: rel & ":" & $q.line else: rel
      result.add QuickOpenItem(kind: qkFile, label: name, detail: det,
                               file: file, line: q.line, col: 0, score: m.score)
    if q.text.len >= 2 and q.line == 0:
      for (file, fs) in syms:
        let rel = relPathOf(file, projectDir)
        for s in fs.syms:
          if s.scopeTo != high(int): continue
          if not (s.kind.isRoutine or s.kind.isTypeKind): continue
          let m = quickFuzzy(q.text, s.name)
          if not m.ok: continue
          result.add QuickOpenItem(kind: qkSymbol, label: s.name,
                                   detail: symbolDetail(s, rel),
                                   file: file, line: s.line, col: s.col, score: m.score)

  if q.mode == qmFileSymbols and q.text.len == 0:
    result.sort(proc(a, b: QuickOpenItem): int =
      result = cmp(a.line, b.line)
      if result == 0: result = cmp(a.col, b.col)
      if result == 0: result = cmp(a.label, b.label))
  elif q.mode == qmFileSymbols:
    result.sort(proc(a, b: QuickOpenItem): int =
      result = cmp(b.score, a.score)
      if result == 0: result = cmp(a.label.len, b.label.len)
      if result == 0: result = cmp(a.line, b.line)
      if result == 0: result = cmp(a.label, b.label)
      if result == 0: result = cmp(a.detail, b.detail))
  else:
    result.sort(proc(a, b: QuickOpenItem): int =
      result = cmp(b.score, a.score)
      if result == 0: result = cmp(a.label.len, b.label.len)
      if result == 0: result = cmp(a.label, b.label)
      if result == 0: result = cmp(a.detail, b.detail))
  if limit > 0 and result.len > limit:
    result.setLen(limit)
