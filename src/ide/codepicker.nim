## The popups of code insight: a pick list under the word being typed
## (completion, templates) and a one line hint over the line (parameter hints).
## Pure glue on nimvcl's `showPopup`; what the rows are and what picking does
## are the caller's (`codecmds`).
##
## The list is a menu popup (`pkMenu`): nimvcl hands every key of the form to
## the topmost popup's content while the editor keeps the focus, so the content
## (`PickPanel`) decides: Up, Down, PageUp, PageDown move the choice, Enter and
## Tab pick, Esc closes (nimvcl does that), letters and digits are typed into the
## editor and narrow the list (it closes when nothing is left, or the caret
## leaves the word), Backspace deletes and widens it, every other key closes
## the list and is given to the editor. A click in the list picks, a click
## elsewhere or losing the focus closes it (nimvcl).
##
## A list opened by itself while typing (`autoMode`, auto-popup completion)
## must not take the Enter of the line: Tab picks, but Enter picks only after
## the user moved the choice (Up, Down, PageUp, PageDown); otherwise it closes
## the list and the editor gets the Enter (a new line).
##
## The hint is a tooltip popup (`pkTooltip`): no input, it stays until
## `hideTip`. The hover tip (`showMultiLineTip`: diagnostics, the language
## server's hover text) is the same tooltip with several lines, wrapped at
## `TipMaxWidth` and cut after `TipMaxLines`; `closeTip` closes it but not a
## parameter hint (a form has one tooltip, so each replaces the other).

import std/[sequtils, strutils, unicode]
import nimvcl
import nimvcl/core/popup
import ./nimsource

const
  VisibleRows = 8
  MinWidth = 180'f32
  MaxWidth = 520'f32
  TipMaxWidth* = 600'f32    ## the hover tip wraps its lines at this width
  TipMaxLines* = 12         ## and shows at most this many
  HoverTipKey = "\0hover"  ## `tipOf` of the hover tip

type
  Refilter* = proc(prefix: string): seq[string]
    ## The rows for the text typed since the start of the word (empty: nothing fits).
  Accept* = proc(row: int, a, b: CodePos)
    ## `row` of the last list was picked; the word to replace is from `a` to `b`.

  PickPanel = ref object of Container
    code: CodeEdit
    completion: Action
    list: ListBox
    start: CodePos
    refilter: Refilter
    accept: Accept
    popup: PopupWindow
    done: bool
    auto: bool             ## opened by itself (`autoMode`)
    navigated: bool        ## the user moved the choice

  TipPanel = ref object of Container
    text: string
    lines: seq[string]     ## the hover tip's wrapped lines (empty: one line hint)
    lineH: float32

var
  current: PickPanel
  serial: int                ## counts the lists shown (`pickerSerial`)
  tip: PopupWindow
  tipOf: string              ## what the hint is about (`codecmds` closes it when the caret leaves it)

# ------------------------------------------------------------------- the list

proc isOpen*(): bool = current != nil and not current.done

proc pickerSerial*(): int =
  ## Changes with every list shown: an asynchronous reply checks that the
  ## list it was asked for is still the open one.
  serial

proc pickerRows*(): seq[string] =
  ## The rows shown now (for tests).
  if current != nil:
    for i in 0 ..< current.list.count: result.add current.list.itemText(i)

proc pickerChoice*(): int =
  if current != nil: current.list.itemIndex else: -1

proc closePicker*() =
  if current != nil and not current.done:
    let p = current.popup
    current.done = true
    if p != nil: closePopup(p)

proc updateRows*(rows: seq[string]) =
  ## Replaces the rows of the open list in place (an asynchronous completion
  ## reply), keeping the focus and the typing state. The chosen row stays chosen
  ## when it is still there, otherwise the first row is; no rows close the list.
  if not isOpen(): return
  if rows.len == 0:
    closePicker()
    return
  let list = current.list
  let i = list.itemIndex
  let was = if i >= 0 and i < list.count: list.itemText(i) else: ""
  list.items = rows
  var sel = 0
  if was.len > 0:
    let k = rows.find(was)
    if k >= 0: sel = k
  list.itemIndex = sel
  list.makeVisible sel

proc pick(p: PickPanel) =
  let row = p.list.itemIndex
  let a = p.start
  let b = p.code.caretPos
  let accept = p.accept
  closePicker()
  if row >= 0 and accept != nil: accept(row, a, b)

proc narrow(p: PickPanel) =
  ## After the editor changed: the list of the word now before the caret.
  let c = p.code.caretPos
  if c.line != p.start.line or c.col < p.start.col or c.line >= p.code.lineCount:
    closePicker()
    return
  let line = p.code.lineAt(c.line)
  let prefix = line[min(p.start.col, line.len) ..< min(c.col, line.len)]
  let rows = p.refilter(prefix)
  if rows.len == 0:
    closePicker()
    return
  p.list.items = rows
  p.list.itemIndex = 0
  p.list.makeVisible 0

proc isWordText(t: string): bool =
  t.len > 0 and t.allIt(isIdentByte(it))

method doKeyDown*(p: PickPanel, key: var Key, shift: ShiftState) =
  if p.done: return
  if key in [keyLCtrl, keyRCtrl, keyLShift, keyRShift, keyLAlt, keyRAlt]: return
  if key == keyEscape: return                       # nimvcl closes the popup
  if shift * {ssCtrl, ssAlt} == {}:
    if key in [keyUp, keyDown, keyPageUp, keyPageDown]:
      p.navigated = true
      p.list.doKeyDown(key, shift)
      key = Key(0)
      return
    if key == keyTab or (key == keyEnter and (not p.auto or p.navigated)):
      key = Key(0)
      p.pick()
      return
    if key == keyBackspace:
      var k = key
      key = Key(0)
      p.code.doKeyDown(k, shift)
      if not p.done: p.narrow()
      return
  if (if p.completion != nil: p.completion.hasShortcut(shortcut(normalizeKey(key), shift))
      else: key == keySpace and shift == {ssCtrl}):
    # Ctrl+Space while the list is already open (e.g. opened by auto-complete):
    # promote to manual mode, or insert at once when only one candidate fits.
    key = Key(0)
    if p.list.count == 1: p.pick()
    else: p.auto = false
    return
  if shift * {ssCtrl, ssAlt, ssSuper} == {} and int(keyRune(key)) != 0:
    # Printable character: leave the popup open so the immediately following
    # `doKeyPress` (SDL_EVENT_TEXT_INPUT) receives the text and either narrows
    # the picker or closes it and forwards the character without swallowing it.
    key = Key(0)
    return
  var k = key
  key = Key(0)
  let code = p.code
  closePicker()
  code.doKeyDown(k, shift)

method doKeyPress*(p: PickPanel, text: var string) =
  if p.done: return
  var t = text
  text = ""
  let code = p.code
  if isWordText(t):
    code.doKeyPress(t)
    if not p.done: p.narrow()
  else:
    closePicker()
    code.doKeyPress(t)

proc rowHeight(owner: Form): float32 =
  let ctx = owner.ctx
  if ctx != nil and not ctx.isClosed:
    max(ceil(ctx.fontMetrics(Control(owner).font).lineHeight) + 8, 16)
  else: 22

proc textWidth(owner: Form, s: string): float32 =
  let ctx = owner.ctx
  if ctx != nil and not ctx.isClosed:
    ctx.measureDevice(s, Control(owner).font)[0] / ctx.scale
  else: float32(s.len) * 8

proc showPicker*(owner: Form, code: CodeEdit, start: CodePos, items: seq[string],
                 refilter: Refilter, accept: Accept,
                 autoMode = false, completion: Action = nil): bool {.discardable.} =
  ## Opens the list of `items` under `start`, the start of the word being
  ## completed (the caret is at its end or after). False when it cannot be shown.
  ## With `autoMode` (opened by itself while typing) Enter picks only after
  ## the choice was moved; otherwise it is the editor's.
  closePicker()
  if items.len == 0 or owner == nil or not owner.hasWindow or not owner.visible: return false
  let ih = rowHeight(owner)
  var w = MinWidth
  for s in items: w = max(w, textWidth(owner, s) + 28)
  w = min(w, MaxWidth)
  let h = float32(min(items.len, VisibleRows)) * ih + 2
  let list = newListBox()
  list.showFocusRect = false
  list.tabStop = false
  list.font = Control(owner).font
  list.parentColor = true
  list.itemHeight = ih
  list.items = items
  list.align = alClient
  list.setBounds(0, 0, w, h)
  list.itemIndex = 0
  let panel = PickPanel(code: code, list: list, start: start, refilter: refilter, accept: accept,
                        auto: autoMode, completion: completion)
  panel.initContainer()
  panel.setBounds(0, 0, w, h)
  panel.insertControl list
  list.onClick = proc(s: Control) =
    if current == panel and not panel.done and list.itemIndex >= 0: panel.pick()
  let pt = code.pointOfPos(start)
  let anchor = code.clientToForm(rectF(pt.x, pt.y, 1, code.rowHeight))
  current = panel
  inc serial
  try:
    # The editor keeps the keyboard focus: on Wayland a focused popup gets
    # key presses but no text from the input method, so typing would stop.
    panel.popup = showPopup(owner, panel, anchor, plBelow, pkMenu, takesFocus = false)
  except CatchableError:
    current = nil
    panel.removeControl list
    list.free()
    return false
  panel.popup.onClosed = proc(q: PopupWindow) =
    panel.done = true
    if current == panel: current = nil
    panel.removeControl list
    list.free()
  panel.popup.ui.focusControl(list)
  true

# ------------------------------------------------------------------ the hint

method paint*(t: TipPanel, c: Canvas) =
  let th = t.theme
  c.fillRect(t.clientRect, th.tooltipBg)
  c.frameRect(t.clientRect, th.tooltipBorder, 1)
  if t.lines.len == 0:
    c.textRect(t.text, t.font, t.clientRect.inflate(-6), th.tooltipText, taLeft, vaCenter)
  else:
    let r = t.clientRect.inflate(-6)
    for i, l in t.lines:
      if l.len > 0:
        c.textRect(l, t.font, rectF(r.x, r.y + float32(i) * t.lineH, r.w, t.lineH),
                   th.tooltipText, taLeft, vaCenter)

proc tipOpen*(): bool = tip != nil and tip.isOpen

proc tipKey*(): string = tipOf

proc tipText*(): string =
  if tipOpen(): TipPanel(tip.content).text else: ""

proc hoverTipOpen*(): bool = tipOpen() and tipOf == HoverTipKey
  ## The open tooltip is the hover tip.

proc hideTip*() =
  tipOf = ""
  if tip != nil:
    let p = tip
    tip = nil
    if p.isOpen: closePopup(p)

proc closeTip*() =
  ## Closes the hover tip (not a parameter hint).
  if hoverTipOpen(): hideTip()

proc wrapTipLines*(text: string, maxWidth: float32, maxLines: int,
                   width: proc(s: string): float32): seq[string] =
  ## `text` as lines no wider than `maxWidth` (as `width` measures): each line
  ## of the text wrapped at spaces (a word too long for a line is cut), runs
  ## of blank lines kept as one, at most `maxLines` (the last ending in "…"
  ## when there was more). Tabs become two spaces.
  var lines: seq[string]
  for raw0 in text.splitLines:
    let raw = raw0.replace("\t", "  ").strip(leading = false)
    if raw.len == 0:
      if lines.len > 0 and lines[^1].len > 0: lines.add ""
      continue
    let indent = raw.len - raw.strip(trailing = false).len
    var cur = ""
    var i = 0
    while i < raw.len:
      var j = i
      while j < raw.len and raw[j] == ' ': inc j
      while j < raw.len and raw[j] != ' ': inc j
      let piece = raw[i ..< j]                    # leading spaces and a word
      if cur.len > 0 and width(cur & piece) > maxWidth:
        lines.add cur
        cur = repeat(' ', min(indent, 8)) & piece.strip(trailing = false)
      else:
        cur.add piece
      while cur.len > 1 and width(cur) > maxWidth:   # one word wider than a line
        var lo = 1                                    # the longest head that fits
        var hi = cur.len - 1
        while lo < hi:
          let mid = (lo + hi + 1) div 2
          if width(cur[0 ..< mid]) <= maxWidth: lo = mid else: hi = mid - 1
        var k = lo
        while k > 0 and (ord(cur[k]) and 0xC0) == 0x80: dec k   # not inside a rune
        if k == 0:                                    # not even the first rune fits
          k = runeLenAt(cur, 0)
          if k >= cur.len: break
        lines.add cur[0 ..< k]
        cur = cur[k .. ^1]
      i = j
    if cur.len > 0: lines.add cur
  while lines.len > 0 and lines[^1].len == 0: lines.setLen lines.len - 1
  if lines.len > maxLines:
    lines.setLen maxLines
    while lines.len > 1 and lines[^1].len == 0: lines.setLen lines.len - 1
    lines[^1] = lines[^1] & " …"
  lines

proc showMultiLineTip*(owner: Form, code: CodeEdit, at: CodePos, text: string,
                       key = ""): bool {.discardable.} =
  ## The hover tip: `text` (several lines) over the line of `at`, wrapped at
  ## `TipMaxWidth`, in the editor's font. It takes no input, the editor keeps
  ## the focus. Replaces any other tip. With a `key` it is a parameter hint
  ## about `key` (as `showTip`) instead of the hover tip.
  hideTip()
  if text.strip.len == 0 or owner == nil or not owner.hasWindow or not owner.visible or
     code == nil: return false
  let font = code.font
  let ctx = owner.ctx
  let live = ctx != nil and not ctx.isClosed
  let measure = proc(s: string): float32 =
    if live: ctx.measureDevice(s, font)[0] / ctx.scale else: float32(s.len) * 8
  let lines = wrapTipLines(text, TipMaxWidth, TipMaxLines, measure)
  if lines.len == 0: return false
  let lineH = if live: max(ceil(ctx.fontMetrics(font).lineHeight) + 2, 14) else: 18'f32
  var w = 0'f32
  for l in lines: w = max(w, measure(l))
  let t = TipPanel(text: lines.join("\n"), lines: lines, lineH: lineH)
  t.initContainer()
  t.font = font
  t.setBounds(0, 0, min(w, TipMaxWidth) + 14, float32(lines.len) * lineH + 12)
  let pt = code.pointOfPos(at)
  let anchor = code.clientToForm(rectF(pt.x, pt.y, 1, code.rowHeight))
  try:
    tip = showPopup(owner, t, anchor, plAbove, pkTooltip)
  except CatchableError:
    tip = nil
    return false
  tip.onClosed = proc(q: PopupWindow) =
    if tip == q: tip = nil
  tipOf = if key.len > 0: key else: HoverTipKey
  true

proc showTip*(owner: Form, code: CodeEdit, at: CodePos, text, key: string): bool {.discardable.} =
  ## The one line `text` over the line of `at`; `key` is what it is about.
  hideTip()
  if text.len == 0 or owner == nil or not owner.hasWindow or not owner.visible: return false
  let t = TipPanel(text: text)
  t.initContainer()
  t.font = Control(owner).font
  let w = min(textWidth(owner, text) + 16, 900'f32)
  let h = rowHeight(owner) + 4
  t.setBounds(0, 0, w, h)
  let pt = code.pointOfPos(at)
  let anchor = code.clientToForm(rectF(pt.x, pt.y, 1, code.rowHeight))
  try:
    tip = showPopup(owner, t, anchor, plAbove, pkTooltip)
  except CatchableError:
    tip = nil
    return false
  tip.onClosed = proc(q: PopupWindow) =
    if tip == q: tip = nil
  tipOf = key
  true
