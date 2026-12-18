## Bounded line diff for reloading a clean, externally edited code file
## without losing the editor's undo history. Pure Nim: no editor, no SDL.
##
## `planReload` looks at the exact bytes on disk and the lines the editor
## holds, and decides BEFORE anything is changed:
##
## * `rkNoChange` - the file holds the text the editor has (same lines, same
##   BOM and line ending style). Nothing to edit, no undo step.
## * `rkDiff` - a few line hunks turn the editor's text into the file's. The
##   caller applies them as one undo group and maps the caret and the numbered
##   bookmarks with `mapLine` / `mapPos`.
## * `rkFallback` - the text must be replaced as a whole (and the history
##   dropped), with the `FallbackReason`: a changed BOM or line ending style,
##   mixed endings or lone CR (undo steps carry no BOM / line ending), invalid
##   UTF-8, a file or line count over the limits, too many differences, a diff
##   that ran out of budget or time, or hunks that would take too long to apply
##   one by one (each edit that adds or removes lines moves the lines below).
##
## The raw bytes are read the way `CodeModel.loadText` reads them (UTF-8 BOM,
## CRLF versus LF, lone CR, invalid UTF-8) so the lines compared are the lines
## `loadText` would have produced.
##
## The diff trims the common suffix and prefix, then runs Myers' O(ND)
## algorithm on interned lines under hard limits (edit distance, total steps,
## wall time, changed lines). The suffix goes first so that lines appended
## after a trailing empty line attach before it (an insertion at the very end
## of a document would otherwise move a marker on that empty line).

import std/[tables, monotimes]
import nimvcl/controls/textutil   # firstInvalidUtf8: what `CodeModel.loadText` repairs

type
  ReloadKind* = enum
    rkNoChange     ## same text: nothing to do
    rkDiff         ## `hunks` turn the old lines into the new ones
    rkFallback     ## load the file as a whole (see `reason`)

  FallbackReason* = enum
    frNone
    frInvalidUtf8        ## the file is not valid UTF-8 (the editor would repair it)
    frLoneCr             ## a lone CR (the editor makes it a line break)
    frBomChanged
    frLineEndingChanged  ## LF <-> CRLF
    frMixedEndings       ## the file or the editor has both LF and CRLF
    frTooLarge           ## more bytes than `maxBytes`
    frTooManyLines       ## more lines than `maxLines`
    frTooManyChanges     ## edit distance or changed lines over the limit
    frBudget             ## the diff ran out of steps
    frTimeout            ## the diff ran out of time (or was asked to stop)
    frTooCostly          ## applying the hunks one by one would shift too many lines

  TextFormat* = object
    ## What `CodeModel` remembers of a file besides its lines.
    bom*, crlf*, mixed*: bool

  DiskText* = object
    format*: TextFormat
    bytes*: int
    loneCr*: int
    invalidUtf8*: bool
    lines*: seq[string]     ## empty unless the text is usable (see `parseDisk`)

  ReloadDiffLimits* = object
    maxLines*: int          ## old or new text with more lines: fallback
    maxBytes*: int          ## file or editor text with more bytes: fallback
    maxEditDistance*: int   ## Myers' D (changed lines, deletes + inserts)
    maxBudget*: int         ## total diagonal steps and line comparisons
    maxChangedLines*: int   ## old + new lines inside the hunks
    maxApplyWork*: int      ## lines the edits shift in all (see `applyWork`)
    timeoutMs*: int         ## 0: no time limit
    clock*: proc(): int64 {.closure.}
      ## monotonic milliseconds; nil: the system's monotonic clock
    shouldStop*: proc(): bool {.closure.}
      ## asked now and then; true gives up with `frTimeout` (cancellation, tests)

  LineHunk* = object
    ## The old lines `oldStart ..< oldStart + oldCount` become the new lines
    ## `newStart ..< newStart + newCount`. Either count may be 0, not both.
    oldStart*, oldCount*, newStart*, newCount*: int

  ReloadPlan* = object
    kind*: ReloadKind
    reason*: FallbackReason
    hunks*: seq[LineHunk]    ## sorted, not overlapping, not touching
    oldLineCount*: int
    newLines*: seq[string]   ## the lines of the file (`rkDiff`)

const
  DefaultMaxLines* = 200_000
  DefaultMaxBytes* = 8 * 1024 * 1024
  DefaultMaxEditDistance* = 2_000
  DefaultMaxBudget* = 10_000_000
  DefaultMaxChangedLines* = 20_000
  DefaultMaxApplyWork* = 5_000_000
  DefaultTimeoutMs* = 250

func defaultReloadLimits*(): ReloadDiffLimits =
  ReloadDiffLimits(maxLines: DefaultMaxLines, maxBytes: DefaultMaxBytes,
                   maxEditDistance: DefaultMaxEditDistance, maxBudget: DefaultMaxBudget,
                   maxChangedLines: DefaultMaxChangedLines,
                   maxApplyWork: DefaultMaxApplyWork, timeoutMs: DefaultTimeoutMs)

var reloadLimits*: ReloadDiffLimits = defaultReloadLimits()
  ## The limits the editor uses; tests lower them to reach a fallback quickly.

# ----------------------------------------------------------------- the file

proc parseDisk*(data: string, maxLines = high(int)): DiskText =
  ## `data` as `CodeModel.loadText` reads it. `lines` stays empty when the text
  ## cannot be compared line by line (invalid UTF-8, a lone CR, more than
  ## `maxLines` lines): the flags say why.
  result.bytes = data.len
  let bom = data.len >= 3 and data[0] == '\xEF' and data[1] == '\xBB' and data[2] == '\xBF'
  result.format.bom = bom
  let off = if bom: 3 else: 0
  if firstInvalidUtf8(data) >= 0:
    result.invalidUtf8 = true
    return
  var crlf, lf, lone, nl = 0
  var i = off
  let n = data.len
  while i < n:
    let c = data[i]
    if c == '\n':
      inc nl
      if i > off and data[i - 1] == '\r': inc crlf else: inc lf
    elif c == '\r' and (i + 1 >= n or data[i + 1] != '\n'):
      inc lone
    inc i
  result.loneCr = lone
  if lone > 0: return
  result.format.crlf = crlf > lf
  result.format.mixed = crlf > 0 and lf > 0
  if nl + 1 > maxLines: return
  var lines = newSeqOfCap[string](nl + 1)
  var start = off
  for j in off ..< n:
    if data[j] == '\n':
      let stop = if j > start and data[j - 1] == '\r': j - 1 else: j
      lines.add data[start ..< stop]
      start = j + 1
  lines.add data[start ..< n]
  result.lines = move lines

# ------------------------------------------------------------------- Myers

proc nowMs(l: ReloadDiffLimits): int64 =
  if l.clock != nil: l.clock() else: getMonoTime().ticks div 1_000_000

proc diffLines*(old, new: openArray[string],
                limits = reloadLimits): tuple[reason: FallbackReason, hunks: seq[LineHunk]] =
  ## The hunks that turn `old` into `new`, or the reason the diff was given up.
  ## An empty `hunks` with `frNone` means the lines are equal.
  let nOld = old.len
  let nNew = new.len
  var suffix = 0
  while suffix < nOld and suffix < nNew and old[nOld - 1 - suffix] == new[nNew - 1 - suffix]:
    inc suffix
  var prefix = 0
  while prefix < nOld - suffix and prefix < nNew - suffix and old[prefix] == new[prefix]:
    inc prefix
  let n = nOld - suffix - prefix
  let m = nNew - suffix - prefix
  if n == 0 and m == 0: return
  let deadline = if limits.timeoutMs > 0: nowMs(limits) + limits.timeoutMs else: 0'i64
  var budget = 0
  proc overLimit(): FallbackReason =
    ## Budget, time and cancellation: asked before ANY successful return.
    if budget > limits.maxBudget: frBudget
    elif (deadline > 0 and nowMs(limits) > deadline) or
         (limits.shouldStop != nil and limits.shouldStop()): frTimeout
    else: frNone

  # The compared span can be long with few edits (one change at each end of
  # the file): only the edits count against the limits, not the span.
  let maxEdits = min(limits.maxEditDistance, limits.maxChangedLines)
  if n == 0 or m == 0:                    # a pure insertion or deletion: n + m edits
    if n + m > maxEdits: return (frTooManyChanges, @[])
    budget = n + m
    let r = overLimit()
    if r != frNone: return (r, @[])
    return (frNone, @[LineHunk(oldStart: prefix, oldCount: n, newStart: prefix, newCount: m)])

  # intern the lines of the middle: comparing ints is what the loops do most
  var ids = initTable[string, int32]()
  var a = newSeq[int32](n)
  var b = newSeq[int32](m)
  proc idOf(ids: var Table[string, int32], s: string): int32 =
    result = ids.getOrDefault(s, -1)
    if result < 0:
      result = int32(ids.len)
      ids[s] = result
  for i in 0 ..< n: a[i] = idOf(ids, old[prefix + i])
  for j in 0 ..< m: b[j] = idOf(ids, new[prefix + j])
  budget = n + m

  let maxD = min(n + m, maxEdits)         # Myers' D is the number of changed lines
  let off = maxD + 1
  var v = newSeq[int32](2 * maxD + 3)
  var trace: seq[seq[int32]]       # trace[d]: v[-d .. d] after round d
  var found = -1
  var reason = overLimit()
  if reason != frNone: return (reason, @[])

  for d in 0 .. maxD:
    for k in countup(-d, d, 2):
      var x: int32
      if k == -d or (k != d and v[off + k - 1] < v[off + k + 1]): x = v[off + k + 1]
      else: x = v[off + k - 1] + 1
      var y = int(x) - k
      while int(x) < n and y < m and a[x] == b[y]:
        inc x
        inc y
        inc budget
      v[off + k] = x
      inc budget
      if int(x) >= n and y >= m:
        found = d
        break
    var snap = newSeq[int32](2 * d + 1)
    for k in -d .. d: snap[k + d] = v[off + k]
    trace.add snap
    reason = overLimit()                 # also after the round that found the end
    if reason != frNone: break
    if found >= 0: break
  if reason != frNone: return (reason, @[])
  if found < 0: return (frTooManyChanges, @[])

  # walk back from the end, marking the deleted old lines and inserted new ones
  var delA = newSeq[bool](n)
  var insB = newSeq[bool](m)
  var x = n
  var y = m
  for d in countdown(found, 1):
    let pv = trace[d - 1]                 # index k + (d - 1)
    let k = x - y
    var prevK: int
    if k == -d or (k != d and pv[k - 1 + d - 1] < pv[k + 1 + d - 1]): prevK = k + 1
    else: prevK = k - 1
    let prevX = int(pv[prevK + d - 1])
    let prevY = prevX - prevK
    if prevK == k + 1: insB[prevY] = true     # moved down: new line prevY inserted
    else: delA[prevX] = true                  # moved right: old line prevX deleted
    x = prevX
    y = prevY

  var i = 0
  var j = 0
  var changed = 0
  var hunks: seq[LineHunk]
  while i < n or j < m:
    if (i < n and delA[i]) or (j < m and insB[j]):
      let si = i
      let sj = j
      while (i < n and delA[i]) or (j < m and insB[j]):
        if i < n and delA[i]: inc i
        if j < m and insB[j]: inc j
      changed += (i - si) + (j - sj)
      hunks.add LineHunk(oldStart: prefix + si, oldCount: i - si,
                         newStart: prefix + sj, newCount: j - sj)
    else:
      inc i
      inc j
  if changed > limits.maxChangedLines: return (frTooManyChanges, @[])
  reason = overLimit()
  if reason != frNone: return (reason, @[])
  (frNone, hunks)

# --------------------------------------------------------------------- plan

func applyWork*(hunks: openArray[LineHunk], oldLineCount: int): int =
  ## The cost of applying the hunks as separate edits, bottom to top: an edit
  ## that adds or removes lines moves every line below it, so each such hunk
  ## costs the lines from its start to the end of the text.
  for h in hunks:
    if h.newCount != h.oldCount: result += max(oldLineCount - h.oldStart, 1)
    else: inc result


proc planReload*(oldLines: openArray[string], data: string, cur: TextFormat,
                 limits = reloadLimits): ReloadPlan =
  ## Decides how to bring an editor holding `oldLines` (with format `cur`) to
  ## the file bytes `data`. Nothing is changed here.
  result.oldLineCount = oldLines.len
  template fallback(r: FallbackReason) =
    result.kind = rkFallback
    result.reason = r
    result.hunks = @[]
    return
  if data.len > limits.maxBytes: fallback(frTooLarge)
  if oldLines.len > limits.maxLines: fallback(frTooManyLines)
  var curBytes = 0
  for l in oldLines:
    curBytes += l.len + 1
    if curBytes > limits.maxBytes + 1: fallback(frTooLarge)
  let disk = parseDisk(data, limits.maxLines)
  if disk.invalidUtf8: fallback(frInvalidUtf8)
  if disk.loneCr > 0: fallback(frLoneCr)
  if disk.format.bom != cur.bom: fallback(frBomChanged)
  if disk.format.mixed or cur.mixed: fallback(frMixedEndings)
  if disk.format.crlf != cur.crlf: fallback(frLineEndingChanged)
  if disk.lines.len == 0: fallback(frTooManyLines)
  let d = diffLines(oldLines, disk.lines, limits)
  if d.reason != frNone: fallback(d.reason)
  if applyWork(d.hunks, oldLines.len) > limits.maxApplyWork: fallback(frTooCostly)
  if d.hunks.len == 0:
    result.kind = rkNoChange
    return
  result.kind = rkDiff
  result.hunks = d.hunks
  result.newLines = disk.lines

# ------------------------------------------------------------------ mapping

func newLineCount*(p: ReloadPlan): int =
  if p.kind == rkDiff: p.newLines.len else: p.oldLineCount

func survives*(hunks: openArray[LineHunk], oldLine: int): bool =
  ## The old line is untouched (it is in no hunk).
  for h in hunks:
    if oldLine < h.oldStart: return true
    if oldLine < h.oldStart + h.oldCount: return false
  true

func mapLine*(hunks: openArray[LineHunk], oldLine, newCount: int): int =
  ## The line of the new text that `oldLine` is: exact for a line that
  ## survives. A line inside a hunk goes to the line at the same place in the
  ## replacement (the last one when it is shorter), a deleted one to the line
  ## that follows the hunk. The result is always a line of the new text.
  var delta = 0
  var res = oldLine
  var inside = false
  for h in hunks:
    if oldLine < h.oldStart: break
    if oldLine < h.oldStart + h.oldCount:
      res = h.newStart + min(oldLine - h.oldStart, max(h.newCount - 1, 0))
      inside = true
      break
    delta += h.newCount - h.oldCount
  if not inside: res = oldLine + delta
  clamp(res, 0, max(newCount - 1, 0))

func mapLine*(p: ReloadPlan, oldLine: int): int = mapLine(p.hunks, oldLine, p.newLineCount)

func snapBack(s: string, col: int): int =
  ## `col` clamped to the line and moved back onto a UTF-8 boundary.
  result = clamp(col, 0, s.len)
  while result > 0 and result < s.len and (ord(s[result]) and 0xC0) == 0x80: dec result

func mapPos*(hunks: openArray[LineHunk], oldPos: tuple[line, col: int],
             newLines: openArray[string]): tuple[line, col: int] =
  ## Where a caret at `oldPos` ends up. On a line that survives the column
  ## stays. On a changed line it stays as far as the new line reaches (on a
  ## character boundary). A deleted line puts it at the start of the line that
  ## follows, or at the end of the text when nothing follows.
  if newLines.len == 0: return (0, 0)
  let line = mapLine(hunks, oldPos.line, newLines.len)
  if survives(hunks, oldPos.line):
    return (line, snapBack(newLines[line], oldPos.col))
  for h in hunks:
    if oldPos.line >= h.oldStart and oldPos.line < h.oldStart + h.oldCount:
      if h.newCount == 0:
        if h.newStart >= newLines.len:
          let last = newLines.high
          return (last, newLines[last].len)
        return (line, 0)
      break
  (line, snapBack(newLines[line], oldPos.col))

func mapPos*(p: ReloadPlan, oldPos: tuple[line, col: int]): tuple[line, col: int] =
  ## Without a diff (`rkNoChange`, a fallback) the position stays as it is.
  if p.kind != rkDiff: return oldPos
  mapPos(p.hunks, oldPos, p.newLines)
