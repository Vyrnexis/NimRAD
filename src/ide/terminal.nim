## Ported from Araq/focim's terminal.nim (MIT, Andreas Rumpf, see NOTICE).
## A nimvcl terminal view. Poll the nonblocking PTY on a UI timer so a
## hidden panel still drains, with a byte and time budget per update.
import std/[monotimes, times, strutils, unicode]
import nimvcl
import ./[ansi, proctree, pty]

const
  Padding = 3'f32
  DrainQuietMs = 50
  DrainMaxMs = 1000
  MaxPerFrame = 16 * 1024

type
  Position = tuple[y, x: int]
  TerminalView* = ref object of Control
    screen*: TermScreen
    session: Pty
    active, exited: bool
    drainEnd, quietEnd: MonoTime
    cancelled: seq[Child]
    timer: Timer
    onFinished*: proc(code: int)
    onTypeAhead*: proc(text: string)
      ## Text typed while no program reads it (none runs, or the one that ran
      ## has exited and only its last output is being read): it belongs to the
      ## next command, not to a finished program.
    onTypeAheadKey*: proc(k: var Key, shift: ShiftState)
      ## The same for editing keys (Backspace, Delete, arrows, Home, End, Enter).
    allKeys*: bool
      ## Every key goes to a running program, also the form's shortcuts and
      ## mnemonics, except those `isIdeKey` keeps.
    quoteNext: bool        ## the next key goes to the program, whatever it is
    swallowText: bool      ## the text event of a key already sent as bytes
    isIdeKey*: proc(k: Key, shift: ShiftState): bool
      ## A shortcut the application keeps, also while a program runs.
    onQuoteEnd*: proc()
    cellW, cellH: float32
    back: int
    anchor, caret: Position

method canFocus*(v: TerminalView): bool = v.isVisible and v.isEnabled
method wantsTextInput*(v: TerminalView): bool = true

proc programReads(v: TerminalView): bool = v.active and not v.exited

method wantsKey*(v: TerminalView, k: Key, shift: ShiftState): bool =
  ## True keeps the key from menu shortcuts, actions, mnemonics and Tab.
  if not v.programReads: false
  elif v.quoteNext: true
  else: v.allKeys and (v.isIdeKey == nil or not v.isIdeKey(k, shift))

proc endQuote(v: TerminalView) =
  if not v.quoteNext: return
  v.quoteNext = false
  if v.onQuoteEnd != nil: v.onQuoteEnd()

proc quoteNextKey*(v: TerminalView) =
  ## The next key press goes to the program as it is (call once focused).
  if v.programReads: v.quoteNext = true

method doExit*(v: TerminalView) =
  v.endQuote()
  procCall doExit(Control(v))

# --------------------------------------------------- selection and scrollback

proc readOnly*(v: TerminalView): bool = true

proc lines*(v: TerminalView): tuple[text: string, count: int] =
  ## Plain-text snapshot for Copy All and callers of the original log API.
  var last = v.screen.height - 1
  while last >= 0 and v.screen.row(last).text.len == 0: dec last
  for y in -v.screen.scrollback..last:
    if result.count > 0: result.text.add '\n'
    result.text.add v.screen.row(y).text
    inc result.count

proc text*(v: TerminalView): string = v.lines.text

proc select*(v: TerminalView, start, length: int) =
  ## Select offsets in the plain-text snapshot.
  proc position(offset: int): Position =
    var left = max(0, offset)
    for y in -v.screen.scrollback..<v.screen.height:
      let line = v.screen.row(y).text
      if left <= line.len:
        var x = 0
        while left > 0 and x < v.screen.row(y).len:
          left -= v.screen.row(y)[x].glyph.len
          inc x
        return (y, x)
      left -= line.len + 1
    (v.screen.height-1, v.screen.cols)
  v.anchor = position(start)
  v.caret = position(start + length)
  v.invalidate()

proc selectedText(v: TerminalView): string =
  let a = min(v.anchor, v.caret)
  let b = max(v.anchor, v.caret)
  for y in a.y..b.y:
    if y > a.y: result.add '\n'
    let first = if y == a.y: a.x else: 0
    let past = if y == b.y: b.x else: high(int)
    result.add v.screen.row(y).text(first, past)

proc selLength*(v: TerminalView): int = v.selectedText.len

proc copyToClipboard*(v: TerminalView) =
  if v.anchor != v.caret: Application.clipboard = v.selectedText()

proc pointAt(v: TerminalView, x, y: float32): Position =
  (clamp(int((y - Padding) / v.cellH), 0, v.screen.height - 1) - v.back,
   clamp(int((x - Padding) / v.cellW + 0.5), 0, v.screen.cols))

proc scrollBy(v: TerminalView, n: int) =
  v.back = clamp(v.back + n, 0, v.screen.scrollback)
  v.invalidate()

method doMouseDown*(v: TerminalView, button: MouseButton, shift: ShiftState, x, y: float32) =
  if button == mbLeft:
    v.setFocus()
    v.anchor = v.pointAt(x, y)
    v.caret = v.anchor
    v.invalidate()

method doMouseMove*(v: TerminalView, shift: ShiftState, x, y: float32) =
  if ssLeft in shift:
    v.caret = v.pointAt(x, y)
    v.invalidate()

method doMouseWheel*(v: TerminalView, shift: ShiftState, dx, dy: float32, handled: var bool) =
  v.scrollBy(int(dy * 3))
  handled = true

proc changed(v: TerminalView) =
  v.anchor = (0, 0)
  v.caret = v.anchor
  v.back = 0
  v.invalidate()

proc clear*(v: TerminalView) =
  if v.active: v.screen.feed("\e[3J\e[2J\e[H")
  else: v.screen = initTermScreen(v.screen.cols, v.screen.height)
  v.changed()

proc visibleRow*(v: TerminalView, i: int): lent TermRow =
  ## Row `i` of the view as scrolled, 0 the top one (`screen.height` rows).
  v.screen.row(i - v.back)

proc cellRect*(v: TerminalView, col, row: int): RectF =
  ## Where cell `col` of visible row `row` is drawn, in client coordinates.
  rectF(Padding + col.float32 * v.cellW, Padding + row.float32 * v.cellH,
        v.cellW, v.cellH)

# ---------------------------------------------------------------- painting

proc syncSize(v: TerminalView) =
  if not v.canMeasure: return
  let size = v.measure("M", v.font)
  v.cellW = max(1'f32, size.w)
  v.cellH = max(1'f32, size.h)
  let cols = int((v.width - 2 * Padding) / v.cellW)
  let rows = int((v.height - 2 * Padding) / v.cellH)
  if cols < 1 or rows < 1: return # detached, hidden or being docked
  if cols == v.screen.cols and rows == v.screen.height: return
  v.screen.resize(cols, rows)
  if v.active: v.session.setSize(cols, rows)
  v.changed()

method doResize*(v: TerminalView) =
  procCall doResize(Control(v))
  v.syncSize()

method paint*(v: TerminalView, c: Canvas) =
  v.syncSize()
  let t = v.theme
  c.fillRect(v.clientRect, t.window)
  let a = min(v.anchor, v.caret)
  let b = max(v.anchor, v.caret)
  for i in 0..<v.screen.height:
    let y = i - v.back
    let top = Padding + i.float32 * v.cellH
    template line: untyped = v.screen.row(y)
    template selected(x: int): bool = (y, x) >= a and (y, x) < b
    var x = 0
    let stop = min(line.len, v.screen.cols)
    while x < stop:
      let start = x
      let style = line[x].style
      let highlighted = selected(x)
      var run = ""
      while x < stop and line[x].style == style and selected(x) == highlighted:
        run.add line[x].glyph
        inc x
      var f = v.font
      if style.bold: f.style.incl fsBold
      if style.italic: f.style.incl fsItalic
      if style.underline: f.style.incl fsUnderline
      if style.strike: f.style.incl fsStrikeOut
      var fg = if style.fg.a == 0: t.text else: style.fg
      var bg = if style.bg.a == 0: t.window else: style.bg
      if style.inverse: swap(fg, bg)
      if highlighted:
        fg = t.selectionText
        bg = t.selection
      let left = Padding + start.float32 * v.cellW
      if bg != t.window: c.fillRect(rectF(left, top, (x-start).float32 * v.cellW, v.cellH), bg)
      if not style.hidden: c.drawText(run, f, left, top, fg)
  if v.active and v.focused and v.back == 0 and v.screen.cursorVisible:
    c.fillRect(rectF(Padding + v.screen.cx.float32 * v.cellW,
                     Padding + v.screen.cy.float32 * v.cellH, 2, v.cellH), t.accent)

# ------------------------------------------------------------ keyboard

func ctrlByte(ch: char): string =
  ## The control character of Ctrl+`ch` as xterm sends it, "" when it has none.
  case ch
  of 'a'..'z', '['..'_', '@': $char(ord(ch) and 31)
  of ' ', '2': "\0"
  of '3': "\e"
  of '4': "\x1c"
  of '5': "\x1d"
  of '6': "\x1e"
  of '7', '-', '/': "\x1f"
  of '8': "\x7f"
  else: ""

proc keyBytes*(k: Key, shift: ShiftState, appCursor: bool, all = false): string =
  ## The bytes a key sends, "" for plain text (it arrives as text input). `all`
  ## also encodes the keys that are otherwise left to the application: Alt
  ## combinations and Ctrl with digits or punctuation.
  if all and ssAlt in shift and (k == keyEnter or k == keyEscape or k == keyBackspace):
    return "\e" & keyBytes(k, shift - {ssAlt}, appCursor)
  let modifier = 1 + ord(ssShift in shift) + 2 * ord(ssAlt in shift) + 4 * ord(ssCtrl in shift)
  let suffix = if modifier == 1: "" else: ";" & $modifier
  let prefix = if modifier != 1: "\e[1" & suffix elif appCursor: "\eO" else: "\e["
  if k == keyEnter or k == Key(0x40000058): return "\r"
  if k == keyEscape: return "\e"
  if k == keyTab: return (if ssShift in shift: "\e[Z" else: "\t")
  if k == keyBackspace: return (if ssCtrl in shift: "\b" else: "\x7f")
  for i, named in [keyUp, keyDown, keyRight, keyLeft, keyHome, keyEnd]:
    if k == named: return prefix & "ABCDHF"[i]
  for i, named in [keyF1, keyF2, keyF3, keyF4]:
    if k == named: return (if modifier == 1: "\eO" else: prefix) & "PQRS"[i]
  for i, named in [keyInsert, keyDelete, keyPageUp, keyPageDown,
                   keyF5, keyF6, keyF7, keyF8, keyF9, keyF10, keyF11, keyF12]:
    if k == named: return "\e[" & $[2,3,5,6,15,17,18,19,20,21,23,24][i] & suffix & "~"
  let code = uint32(k)
  if ssCtrl in shift and ssAlt notin shift and code < 128:
    let ch = char(code)
    if all or ch notin {'3'..'5', '7', '8', '/'}:
      result = ctrlByte(ch)
      if result.len > 0: return
  # printable keys and non-Latin letters; the rest are SDL key codes
  if not all or shift * {ssCtrl, ssAlt} == {} or code < 32 or code == 127 or code >= 0x40000000'u32:
    return ""
  result = if ssCtrl in shift and code < 128: ctrlByte(char(code)) else: ""
  if result.len == 0:
    # no control character: the key itself, as xterm sends Ctrl+1 or Ctrl+.
    result = if ssShift in shift and code < 128: $toUpperAscii(char(code)) else: $Rune(code)
  if ssAlt in shift: result = "\e" & result

proc send(v: TerminalView, data: string) =
  if v.active and data.len != 0:
    v.session.writeInput(data)
    v.changed()

func bracketPaste*(data: string): string =
  ## `data` between the marks of a bracketed paste. An end mark in it must not
  ## survive (what follows would run as if typed), also not one that appears
  ## when another is cut out: `ESC[20` `ESC[201~` `1~`.
  const (first, last) = ("\e[200~", "\e[201~")
  result = newStringOfCap(data.len + first.len + last.len)
  result.add first
  for c in data:
    result.add c
    if c == '~' and result.endsWith(last): result.setLen(result.len - last.len)
  result.add last

func isModifier(k: Key): bool =
  ## Shift, Ctrl, Alt, GUI, AltGr and Caps Lock by themselves (SDL key codes).
  uint32(k) in 0x400000E0'u32..0x400000E7'u32 or uint32(k) in [0x40000039'u32, 0x40000101'u32]

proc sendKey(v: TerminalView, k: var Key, shift: ShiftState, all: bool) =
  let data = keyBytes(k, shift, v.screen.appCursor, all)
  if data.len == 0: return # printable text arrives via doKeyPress
  v.send(data)
  # Alt and Ctrl combinations may produce a text event too: it was sent already.
  v.swallowText = all and shift * {ssCtrl, ssAlt} != {}
  k = Key(0)

method doKeyDown*(v: TerminalView, k: var Key, shift: ShiftState) =
  v.swallowText = false
  if v.programReads and v.quoteNext:
    if isModifier(k): return
    if v.keyIsRepeat:        # still the shortcut that asked for the quote
      k = Key(0)
      return
    v.endQuote()
    v.sendKey(k, shift, all = true)
    return
  if v.isIdeKey != nil and v.isIdeKey(k, shift): return # its action runs it
  if not v.active and shift == {ssCtrl} and k == key('a'):
    v.select(0, v.text.len)
  elif (shift in [{ssCtrl, ssShift}, {ssSuper}] or (not v.active and shift == {ssCtrl})) and k == key('c'):
    v.copyToClipboard()
  elif shift == {ssShift} and k in [keyPageUp, keyPageDown]:
    v.scrollBy(if k == keyPageUp: v.screen.height else: -v.screen.height)
  elif not v.active or v.exited:           # nothing reads keys any more
    if v.onTypeAheadKey != nil and k in [keyBackspace, keyDelete, keyLeft, keyRight,
                                         keyUp, keyDown, keyHome, keyEnd, keyEnter]:
      v.onTypeAheadKey(k, shift)
    return
  elif (shift == {ssCtrl, ssShift} and k == key('v')) or
       (shift == {ssShift} and k == keyInsert) or (shift == {ssSuper} and k == key('v')):
    let data = Application.clipboard.replace("\r\n", "\n")
    if v.screen.bracketedPaste:
      v.send(bracketPaste(data))
    else: v.send(data.replace('\n', '\r'))
  else:
    v.sendKey(k, shift, v.allKeys)
    return
  k = Key(0)

method doKeyPress*(v: TerminalView, text: var string) =
  if (not v.active or v.exited) and v.onTypeAhead != nil:
    let t = text
    text.setLen(0)
    v.onTypeAhead(t)
    return
  if v.swallowText:
    v.swallowText = false
    text.setLen(0)
  v.send(text)
  text.setLen(0)

# ------------------------------------------------------- command lifetime

proc appendLine*(v: TerminalView, text: string) =
  # Command labels and exit messages are plain text, even if pasted.
  v.screen.feed(text.replace("\e", "^[").replace("\n", "\r\n") & "\r\n")
  v.changed()

proc update(v: TerminalView) =
  for i in countdown(v.cancelled.high, 0):
    if v.cancelled[i].hasExited:
      discard v.cancelled[i].waitChild()
      v.cancelled.del(i)
  if not v.active:
    if v.cancelled.len == 0: v.timer.enabled = false
    return
  let now = getMonoTime()
  if not v.exited and v.session.child.hasExited:
    v.exited = true
    v.endQuote()
    v.drainEnd = now + initDuration(milliseconds = DrainMaxMs)
    v.quietEnd = now + initDuration(milliseconds = DrainQuietMs)
  v.session.flushInput()
  let scrolled = v.screen.scrolled
  var buf = newString(1024)
  var total = 0
  var eof = false
  while total < MaxPerFrame:
    buf.setLen(1024)
    let n = v.session.readAvailable(buf)
    if n <= 0:
      eof = n < 0
      break
    total += n
    buf.setLen(n)
    v.screen.feed(buf)
    if getMonoTime() - now >= initDuration(milliseconds = 4): break
  if total > 0:
    if v.exited: v.quietEnd = now + initDuration(milliseconds = DrainQuietMs)
    if v.screen.replies.len > 0:
      v.session.writeInput(v.screen.replies)
      v.screen.replies.setLen(0)
    if v.back > 0:
      # Keep the same lines on screen while a command continues printing.
      let delta = max(0, v.screen.scrolled - scrolled)
      v.back = min(v.screen.scrollback, v.back + delta)
      v.anchor.y = max(-v.screen.scrollback, v.anchor.y - delta)
      v.caret.y = max(-v.screen.scrollback, v.caret.y - delta)
      v.invalidate()
    else:
      v.changed()
  if v.exited and (eof or now >= min(v.quietEnd, v.drainEnd)):
    v.session.closeMaster()
    let code = v.session.child.waitChild()
    v.active = false
    if v.cancelled.len == 0: v.timer.enabled = false
    v.screen.endOutput()
    if v.onFinished != nil: v.onFinished(code)

proc start*(v: TerminalView, cmd, dir: string) =
  v.syncSize()
  v.timer.enabled = true
  v.session = startPty(cmd, dir, v.screen.cols, v.screen.height)
  v.exited = false
  v.active = true
  v.setFocus()

proc stop*(v: TerminalView) =
  if not v.active: return
  v.session.terminate()
  # The next command needn't wait for proctree's SIGTERM grace period.
  v.cancelled.add v.session.child
  v.active = false
  v.endQuote()
  v.screen.endOutput()

proc shutdown*(v: TerminalView) =
  v.stop()
  v.timer.enabled = false
  for child in v.cancelled.mitems: discard child.waitChild()
  v.cancelled.setLen(0)

proc newTerminalView*(parent: Container): TerminalView =
  let v = TerminalView(screen: initTermScreen(), cellW: 8, cellH: 16)
  v.initControl(parent)
  v.tabStop = true
  v.cursor = crIBeam
  v.font = currentTheme().monoFont
  v.parent = parent
  v.timer = newTimer(v, 10)
  v.timer.onTimer = proc(sender: Timer) = v.update()
  result = v
