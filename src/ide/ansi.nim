## Ported from Araq/focim's ansi.nim (MIT, Andreas Rumpf, see NOTICE).
## Incremental VT screen. Keep the grid independent of SDL and of PTY reads.
import std/[deques, unicode]
import nimvcl/graphics/color

const
  MaxTerminalLines* = 3000
  MaxPartial = 256
  Xterm = [
    rgb(0, 0, 0), rgb(205, 0, 0), rgb(0, 205, 0), rgb(205, 205, 0),
    rgb(0, 0, 238), rgb(205, 0, 205), rgb(0, 205, 205), rgb(229, 229, 229),
    rgb(127, 127, 127), rgb(255, 0, 0), rgb(0, 255, 0), rgb(255, 255, 0),
    rgb(92, 92, 255), rgb(255, 0, 255), rgb(0, 255, 255), rgb(255, 255, 255)]

type
  TermStyle* = object
    fg*, bg*: Color             ## alpha zero means the theme default
    bold*, italic*, underline*, inverse*, strike*, hidden*: bool
  TermCell* = object
    ch*: Rune                   ## zero is an erased cell
    accent: Rune
    continuation*: bool
    style*: TermStyle
  TermRow* = seq[TermCell]
  CursorState = object
    x, y: int
    style: TermStyle
    graphics: bool
  Grid = object
    rows: seq[TermRow]
    cursor, saved: CursorState
    top, bottom: int
    pendingWrap: bool
  ParseState = enum normal, escape, charset, csi, controlString, stringEscape
  TermScreen* = object
    cols*, height*: int
    grid, primary: Grid
    history: Deque[TermRow]
    scrolled*: int              ## cumulative even when the deque is full
    alternate*, cursorVisible*, appCursor*, bracketedPaste*: bool
    autoWrap, origin, insert: bool
    state: ParseState
    partial: string
    replies*: string            ## device status and cursor position reports

func cubeColor*(idx: int): Color =
  if idx in 0..15: Xterm[idx]
  elif idx in 16..231:
    let n = idx - 16
    template level(v: int): int = (if v == 0: 0 else: 55 + 40 * v)
    rgb(level(n div 36), level((n div 6) mod 6), level(n mod 6))
  elif idx in 232..255:
    let v = 8 + 10 * (idx - 232)
    rgb(v, v, v)
  else: Color()

proc applySgr(st: var TermStyle, params: openArray[int]) =
  var i = 0
  while i < params.len:
    let p = params[i]
    case p
    of 0: st = TermStyle()
    of 1: st.bold = true
    of 3: st.italic = true
    of 4: st.underline = true
    of 7: st.inverse = true
    of 8: st.hidden = true
    of 9: st.strike = true
    of 22: st.bold = false
    of 23: st.italic = false
    of 24: st.underline = false
    of 27: st.inverse = false
    of 28: st.hidden = false
    of 29: st.strike = false
    of 30..37: st.fg = Xterm[p - 30]
    of 39: st.fg = Color()
    of 40..47: st.bg = Xterm[p - 40]
    of 49: st.bg = Color()
    of 90..97: st.fg = Xterm[p - 90 + 8]
    of 100..107: st.bg = Xterm[p - 100 + 8]
    of 38, 48, 58:
      var color: Color
      if i + 1 < params.len and params[i+1] == 5:
        if i + 2 < params.len: color = cubeColor(params[i+2])
        i += 2
      elif i + 1 < params.len and params[i+1] == 2:
        if i + 4 < params.len: color = rgb(params[i+2], params[i+3], params[i+4])
        i += 4
      if color.a != 0:
        if p == 38: st.fg = color
        elif p == 48: st.bg = color
    else: discard
    inc i

func newGrid(height: int): Grid =
  Grid(rows: newSeq[TermRow](height), bottom: height - 1)

func initTermScreen*(cols = 80, rows = 24): TermScreen =
  let h = max(1, rows)
  TermScreen(cols: max(1, cols), height: h, grid: newGrid(h),
             cursorVisible: true, autoWrap: true)

func cx*(s: TermScreen): int = s.grid.cursor.x
func cy*(s: TermScreen): int = s.grid.cursor.y
func scrollback*(s: TermScreen): int = (if s.alternate: 0 else: s.history.len)

proc row*(s: TermScreen, y: int): lent TermRow =
  ## Negative indices address scrollback, -1 immediately above the grid.
  if y < 0: result = s.history[s.history.len + y]
  else: result = s.grid.rows[y]

func glyph*(cell: TermCell): string =
  if cell.continuation: ""
  elif cell.ch == Rune(0): " "
  elif cell.accent != Rune(0): cell.ch.toUTF8 & cell.accent.toUTF8
  else: cell.ch.toUTF8

func text*(row: TermRow, first = 0, past = high(int)): string =
  var last = min(row.len, past) - 1
  while last >= first and row[last].ch == Rune(0): dec last
  for i in first..last: result.add row[i].glyph

proc remember(s: var TermScreen, row: sink TermRow) =
  if s.history.len >= MaxTerminalLines: discard s.history.popFirst()
  s.history.addLast(move row)
  inc s.scrolled

proc resize*(s: var TermScreen, cols, rows: int) =
  let w = max(cols, 1)
  let h = max(rows, 1)
  if w == s.cols and h == s.height: return
  proc adjust(g: var Grid, keep: bool, screen: var TermScreen) =
    let drop = max(0, g.cursor.y + 1 - h)
    if drop > 0:
      if keep:
        for i in 0..<drop: screen.remember(move g.rows[i])
      for i in drop..<g.rows.len: g.rows[i-drop] = move g.rows[i]
    g.rows.setLen(h)
    for line in g.rows.mitems:
      if line.len > w: line.setLen(w)
    g.cursor.y -= drop
    g.cursor.x = min(g.cursor.x, w - 1)
    g.saved.y = clamp(g.saved.y - drop, 0, h - 1)
    g.saved.x = min(g.saved.x, w - 1)
    g.top = 0
    g.bottom = h - 1
    g.pendingWrap = false
  adjust(s.grid, not s.alternate, s)
  if s.alternate: adjust(s.primary, true, s)
  s.cols = w
  s.height = h

proc erase(s: var TermScreen, y, first, last: int) =
  template line: untyped = s.grid.rows[y]
  let blank = TermCell(style: TermStyle(bg: s.grid.cursor.style.bg))
  if blank.style.bg.a == 0 and last >= line.high:
    line.setLen(min(line.len, first))
  else:
    if line.len <= last: line.setLen(last + 1)
    for x in first..last: line[x] = blank

proc scroll(s: var TermScreen, top, count: int, down = false) =
  let bottom = s.grid.bottom
  let n = min(count, bottom - top + 1)
  if n <= 0: return
  template lines: untyped = s.grid.rows
  if down:
    for i in countdown(bottom, top + n): lines[i] = move lines[i-n]
    for i in top..<top+n: s.erase(i, 0, s.cols - 1)
  else:
    if top == 0 and bottom == s.height - 1 and not s.alternate:
      for i in 0..<n: s.remember(move lines[i])
    for i in top..bottom-n: lines[i] = move lines[i+n]
    for i in bottom-n+1..bottom: s.erase(i, 0, s.cols - 1)

proc lineFeed(s: var TermScreen) =
  s.grid.pendingWrap = false
  if s.cy == s.grid.bottom: s.scroll(s.grid.top, 1)
  elif s.cy < s.height - 1: inc s.grid.cursor.y

proc shiftChars(s: var TermScreen, count: int, right: bool) =
  template line: untyped = s.grid.rows[s.cy]
  let n = min(count, s.cols - s.cx)
  line.setLen(s.cols)
  if right:
    for i in countdown(s.cols - 1, s.cx + n): line[i] = line[i-n]
    s.erase(s.cy, s.cx, s.cx + n - 1)
  else:
    for i in s.cx..<s.cols-n: line[i] = line[i+n]
    s.erase(s.cy, s.cols - n, s.cols - 1)

proc put(s: var TermScreen, ch: Rune) =
  template cursor: untyped = s.grid.cursor
  template line: untyped = s.grid.rows[cursor.y]
  var r = ch
  if cursor.graphics and int(ch) in 0x60..0x7e:
    const graphics = "◆▒␉␌␍␊°±␤␋┘┐┌└┼⎺⎻─⎼⎽├┤┴┬│≤≥π≠£·".toRunes
    r = graphics[int(ch)-0x60]
  if r.isCombining:
    var prev = if s.grid.pendingWrap: cursor.x else: cursor.x - 1
    if prev in 0..<line.len:
      if line[prev].continuation: dec prev
      if prev >= 0: line[prev].accent = r
    return
  let wide = s.cols > 1 and (int(r) in 0x1100..0x115f or int(r) in 0x2e80..0xa4cf or
    int(r) in 0xac00..0xd7a3 or int(r) in 0xf900..0xfaff or int(r) in 0xff01..0xff60 or
    int(r) in 0x1f300..0x1faff or int(r) in 0x20000..0x3fffd)
  if s.autoWrap and (s.grid.pendingWrap or (wide and cursor.x == s.cols - 1)):
    cursor.x = 0
    s.lineFeed()
  let width = if wide and cursor.x < s.cols - 1: 2 else: 1
  if s.insert: s.shiftChars(width, true)
  if line.len < cursor.x + width: line.setLen(cursor.x + width)
  if line[cursor.x].continuation and cursor.x > 0: line[cursor.x-1] = TermCell()
  if cursor.x + width < line.len and line[cursor.x+width].continuation:
    line[cursor.x+width] = TermCell()
  line[cursor.x] = TermCell(ch: r, style: cursor.style)
  if width == 2: line[cursor.x+1] = TermCell(continuation: true, style: cursor.style)
  cursor.x += width
  s.grid.pendingWrap = cursor.x == s.cols
  if s.grid.pendingWrap: dec cursor.x

proc alternateScreen(s: var TermScreen, on: bool) =
  if on == s.alternate: return
  if on:
    s.primary = move s.grid
    s.grid = newGrid(s.height)
  else:
    s.grid = move s.primary
  s.alternate = on

proc endOutput*(s: var TermScreen) =
  ## A stopped command may have left an alternate screen or partial escape.
  s.alternateScreen(false)
  let x = s.cx
  let y = s.cy
  var lines = move s.grid.rows
  var history = move s.history
  s = initTermScreen(s.cols, s.height)
  s.grid.rows = move lines
  s.history = move history
  s.grid.cursor.y = y
  if x > 0 or s.grid.rows[y].len > 0: s.lineFeed()

proc dispatch(s: var TermScreen, final: char) =
  template g: untyped = s.grid
  template cur: untyped = g.cursor
  var params: seq[int]
  var n = 0
  let private = s.partial.len > 0 and s.partial[0] == '?'
  for i, c in s.partial:
    case c
    of '0'..'9': n = min(65535, n * 10 + ord(c) - ord('0'))
    of ';', ':':
      if not (c == ':' and i > 0 and s.partial[i-1] == ':'): params.add n
      n = 0
    of '?':
      if i != 0: return
    else: return
  params.add n
  let p = params[0]
  let count = max(p, 1)
  let second = if params.len > 1: params[1] else: 0
  if final == 'm' and not private:
    cur.style.applySgr(params)
    return
  if final in {'h', 'l'}:
    let on = final == 'h'
    for mode in params:
      if private:
        case mode
        of 1: s.appCursor = on
        of 6:
          s.origin = on
          cur.x = 0
          cur.y = if on: g.top else: 0
        of 7: s.autoWrap = on
        of 25: s.cursorVisible = on
        of 47, 1047, 1049: s.alternateScreen(on)
        of 1048:
          if on: g.saved = cur
          else: cur = g.saved
        of 2004: s.bracketedPaste = on
        else: discard
      elif mode == 4: s.insert = on
    return
  if private: return
  let home = if s.origin: g.top else: 0
  let limit = if s.origin: g.bottom else: s.height - 1
  g.pendingWrap = false
  case final
  of 'A', 'F':
    cur.y = max(if cur.y >= g.top: g.top else: 0, cur.y - count)
    if final == 'F': cur.x = 0
  of 'B', 'E', 'e':
    cur.y = min(if cur.y <= g.bottom: g.bottom else: s.height - 1, cur.y + count)
    if final == 'E': cur.x = 0
  of 'C', 'a': cur.x = min(s.cols - 1, cur.x + count)
  of 'D': cur.x = max(0, cur.x - count)
  of 'G', '`': cur.x = min(s.cols - 1, count - 1)
  of 'd': cur.y = min(limit, home + count - 1)
  of 'H', 'f':
    cur.y = min(limit, home + count - 1)
    cur.x = clamp(second - 1, 0, s.cols - 1)
  of 'K':
    case p
    of 0: s.erase(s.cy, s.cx, s.cols-1)
    of 1: s.erase(s.cy, 0, s.cx)
    of 2: s.erase(s.cy, 0, s.cols-1)
    else: discard
  of 'J':
    case p
    of 0:
      s.erase(s.cy, s.cx, s.cols-1)
      for y in s.cy+1..<s.height: s.erase(y, 0, s.cols-1)
    of 1:
      for y in 0..<s.cy: s.erase(y, 0, s.cols-1)
      s.erase(s.cy, 0, s.cx)
    of 2:
      for y in 0..<s.height: s.erase(y, 0, s.cols-1)
    of 3: s.history.clear()
    else: discard
  of '@', 'P': s.shiftChars(count, final == '@')
  of 'X': s.erase(s.cy, s.cx, min(s.cols-1, s.cx + count - 1))
  of 'L', 'M':
    if s.cy in g.top..g.bottom: s.scroll(s.cy, count, final == 'L')
  of 'S', 'T': s.scroll(g.top, count, final == 'T')
  of 'r':
    let bottom = if second == 0: s.height else: min(s.height, second)
    if count < bottom:
      g.top = count - 1
      g.bottom = bottom - 1
      cur.y = if s.origin: g.top else: 0
      cur.x = 0
  of 's': g.saved = cur
  of 'u': cur = g.saved
  of 'n':
    if p == 5: s.replies.add "\e[0n"
    elif p == 6: s.replies.add "\e[" & $(s.cy+1-home) & ";" & $(s.cx+1) & "R"
  of 'c': s.replies.add "\e[?1;2c"
  else: discard

proc feed*(s: var TermScreen, input: string) =
  ## A read can split a UTF-8 character or an escape at any byte. Discard
  ## OSC/DCS payloads as they arrive, including clipboard and title requests.
  template g: untyped = s.grid
  for c in input:
    if s.state in {controlString, stringEscape}:
      if c == '\a' or (s.state == stringEscape and c == '\\'): s.state = normal
      elif c == '\e': s.state = stringEscape
      else: s.state = controlString
      continue
    if c == '\e':
      s.state = escape
      s.partial.setLen(0)
      continue
    case s.state
    of escape:
      s.state = normal
      case c
      of '[': s.state = csi
      of ']', 'P', 'X', '^', '_': s.state = controlString
      of '(', ')', '*', '+', '%', '#':
        s.partial.add c
        s.state = charset
      of '7': g.saved = g.cursor
      of '8': g.cursor = g.saved; g.pendingWrap = false
      of 'M':
        if s.cy == g.top: s.scroll(g.top, 1, down = true)
        elif s.cy > 0: dec g.cursor.y
      of 'D': s.lineFeed()
      of 'E': g.cursor.x = 0; s.lineFeed()
      of 'c': s = initTermScreen(s.cols, s.height)
      else: discard
    of charset:
      if s.partial[0] == '(': g.cursor.graphics = c == '0'
      s.partial.setLen(0)
      s.state = normal
    of csi:
      if c in {'@'..'~'} or c < ' ':
        if c >= '@' and s.partial.len <= MaxPartial: s.dispatch(c)
        s.partial.setLen(0)
        s.state = normal
      elif s.partial.len <= MaxPartial: s.partial.add c
    of normal:
      if s.partial.len != 0:
        if c in {'\x80'..'\xbf'}:
          s.partial.add c
          if s.partial.len == s.partial.runeLenAt(0):
            s.put(if s.partial.validateUtf8 == -1: s.partial.runeAt(0) else: Rune(0xfffd))
            s.partial.setLen(0)
          continue
        s.partial.setLen(0)
        s.put(Rune(0xfffd))
      case c
      of '\r': g.cursor.x = 0; g.pendingWrap = false
      of '\n', '\v', '\f': s.lineFeed()
      of '\b': g.cursor.x = max(0, s.cx - 1); g.pendingWrap = false
      of '\t': g.cursor.x = min(s.cols - 1, (s.cx div 8 + 1) * 8); g.pendingWrap = false
      of ' '..'~': s.put(Rune(ord(c)))
      of '\xc2'..'\xf4': s.partial.add c
      of '\x80'..'\xc1', '\xf5'..'\xff': s.put(Rune(0xfffd))
      else: discard
    else: discard
