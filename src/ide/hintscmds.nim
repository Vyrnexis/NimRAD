## Search > Keyboard Hints: short labels over everything one can jump to in the
## focused view (editor, terminal, output, message and search lists); typing a
## label acts on it, with Shift it copies the text.
##
## `KeyHints` is a transparent control laid over that view which takes the
## keyboard focus while the labels show, so no key or typed text can reach the
## view. It ends on a key that is no label, on a click or the wheel, when it
## loses the focus, or when what the view shows changes.

import std/[algorithm, hashes, os, strutils, sugar, tables, unicode]
import nimvcl
import ./[hints, cliipc, project, ideform, ideeditors, uniteditor, messagespanel,
          terminalpanel]
when defined(posix):
  import ./[terminal, ansi]

const
  MaxFileChecks = 200   ## distinct candidates looked up on disk per activation
  CapsLock = 0x40000039'u32
  Modifiers = 0x400000E0'u32 .. 0x400000E7'u32   ## Ctrl, Shift, Alt, Super

type
  HintTarget* = object
    label*: string
    text*: string                  ## what Shift copies
    kind*: HintKind                ## rows of a list count as `hkWord`
    x*, y*, h*: float32            ## in the view's client coordinates
    act: proc()

  KeyHints* = ref object of Control
    ide: IdeForm
    view*: Control
    previous: Control              ## has the focus again afterwards
    targets*: seq[HintTarget]
    typed*: string
    stamp: Hash                    ## of what the view showed when labelled
    held: Key                      ## the key whose text is awaited
    copy: bool                     ## Shift was down on that key
    doneKey: Key                   ## releasing it ends the mode
    chosen: int                    ## the target of the complete label, -1 none
    timer: Timer
    observer: EventObserver
    openUrl*: proc(url: string): bool   ## default: the system's browser

# ------------------------------------------------------------ the views

proc stampOf(ide: IdeForm, view: Control): Hash =
  ## Changes when the view shows something else (scrolled, resized, edited).
  var h: Hash = 0
  template take(x: untyped) = h = h !& hash(x)
  let at = view.clientToForm(pointF(0, 0))
  take at.x
  take at.y
  take view.width
  take view.height
  take view.isVisible
  if view of CodeEdit:
    let e = CodeEdit(view)
    let origin = e.pointOfPos((0, 0))
    take origin.x
    take origin.y
    take e.lineCount
    let top = e.topLine
    for i in top ..< min(e.lineCount, top + e.visibleRowCount + 1): take e.lineAt(i)
  elif view of Memo:
    let m = Memo(view)
    take m.scrollPosX
    take m.scrollPosY
    take m.lineCount
    let top = m.topLine
    for i in top ..< min(m.lineCount, top + int(m.height / m.rowHeight) + 1):
      take m.lineAt(i)
  elif view of ListView:
    let l = ListView(view)
    take l.scrollPosX
    take l.scrollPosY
    take l.items.count
  else:
    when defined(posix):
      if view of TerminalView:
        let t = TerminalView(view)
        for i in 0 ..< t.screen.height:
          for cell in t.visibleRow(i): take cell.glyph
  result = !$h

proc hintView(ide: IdeForm): Control =
  ## The focused view that can show hints, else the active code editor.
  result = nil
  let c = ide.activeControl
  if c != nil:
    let m = ide.messages
    if c of CodeEdit or c == m.output or c == m.list or c == m.searchList: return c
    if c == m.filterEdit: return m.list
    if c == m.searchFilterEdit: return m.searchList
    # the terminal's command line stands for the output above it
    if ide.terminal != nil and ide.pnlTerminal.isAncestorOf(c) and
       c != ide.terminal.historyList:
      return ide.terminal.output
  let ed = ide.activeEditor
  if ed != nil and (ed.codeShown or ed.textViewVisible): return ed.activeCode

proc copyText(ide: IdeForm, text: string) =
  Application.clipboard = text
  ide.say "Copied " & (if text.runeLen > 60: text.runeSubStr(0, 60) & "..." else: text)

type Finder = ref object
  ## The targets of one activation, and the files already looked up.
  h: KeyHints
  bases: seq[string]               ## relative paths are tried from these
  files: Table[string, Location]   ## path "" = no such file

proc locate(f: Finder, text: string): Location =
  if text in f.files: return f.files[text]
  result = ("", 0, 0)
  if f.files.len >= MaxFileChecks: return
  let path = text.expandTilde
  for base in f.bases:
    let loc = splitLocation(if path.isAbsolute: path else: base / path)
    if fileExists(loc.path):
      result = loc
      break
    if path.isAbsolute: break
  f.files[text] = result

proc spanTarget(f: Finder, s: HintSpan, x, y, height: float32,
                word: proc()) =
  let h = f.h
  let ide = h.ide
  var t = HintTarget(text: s.text, kind: s.kind, x: x, y: y, h: height)
  case s.kind
  of hkPath:
    let loc = f.locate(s.text)
    t.act = proc() =
      discard ide.jumpTo(loc.path, max(loc.line, 1), max(loc.col, 1))
  of hkUrl:
    let url = s.text
    t.act = proc() =
      if h.openUrl(url): ide.say "Opened " & url
      else: ide.copyText url
  of hkHash:
    let hash = s.text
    t.act = proc() = ide.copyText hash
  of hkWord:
    t.act = word
  h.targets.add t

proc wordMove(ide: IdeForm, e: CodeEdit, p: CodePos): proc() =
  result = proc() =
    ide.recordNav()
    e.caretPos = p
    e.setFocus()
    ide.recordNav()

proc codeTargets(f: Finder, e: CodeEdit) =
  var kinds = {hkUrl, hkPath, hkWord}
  # in Nim code a run of hex digits is a literal or a name, not a commit
  if e.language != "nim": kinds.incl hkHash
  let rowH = e.rowHeight
  let pinned = e.stickyHeaders.len.float32 * rowH
  let view = e.viewport
  let right = view.x + view.w - e.minimapWidth
  let isFile = proc(text: string): bool = f.locate(text).path.len > 0
  var line = e.topLine
  while line < e.lineCount:
    if e.foldMap == nil or not e.foldMap.isHidden(line):
      if e.pointOfPos((line, 0)).y >= view.y + view.h: break
      for s in findHints(e.lineAt(line), kinds, isFile):
        let p = e.pointOfPos((line, s.first))
        let middle = p.y + rowH / 2
        if middle > view.y + pinned and middle < view.y + view.h and
           p.x >= e.gutterWidth - 1 and p.x < right:
          f.spanTarget(s, p.x, p.y, rowH, f.h.ide.wordMove(e, (line, s.first)))
    inc line

proc memoTargets(f: Finder, m: Memo) =
  ## A `Memo` tells only which position is under a point, so each target is
  ## found by looking for it: its row first, then across the row.
  let rowH = m.rowHeight
  if rowH <= 0: return
  let charW = if m.canMeasure: m.measure("M", m.font).w else: 8'f32
  let isFile = proc(text: string): bool = f.locate(text).path.len > 0
  var found = initTable[int, seq[HintSpan]]()
  var y = 4'f32 + rowH / 2 - float32(m.scrollPosY mod float64(rowH))
  while y < m.height:
    if y > 0:
      let first = m.posAtPoint(0, y)
      let last = m.posAtPoint(m.width, y)
      if first.line notin found:
        found[first.line] = findHints(m.lineAt(first.line), {hkUrl, hkPath, hkHash}, isFile)
      for s in found[first.line]:
        if s.first < first.col or s.first >= last.col: continue
        var lo = 0'f32
        var hi = m.width
        while hi - lo > 0.5:
          let mid = (lo + hi) / 2
          if m.posAtPoint(mid, y).col > s.first: hi = mid else: lo = mid
        f.spanTarget(s, max(hi - charW / 2, 0), y - rowH / 2, rowH, nil)
    y += rowH

when defined(posix):
  proc terminalTargets(f: Finder, v: TerminalView) =
    let isFile = proc(text: string): bool = f.locate(text).path.len > 0
    for row in 0 ..< v.screen.height:
      var text = ""
      var cellOf: seq[int] = @[]   # the cell of each byte of `text`
      for x, cell in v.visibleRow(row):
        if x >= v.screen.cols: break
        for _ in 0 ..< cell.glyph.len: cellOf.add x
        text.add cell.glyph
      for s in findHints(text, {hkUrl, hkPath, hkHash}, isFile):
        let r = v.cellRect(cellOf[s.first], row)
        f.spanTarget(s, r.x, r.y, r.h, nil)

proc rowTargets(f: Finder, l: ListView) =
  let ide = f.h.ide
  let view = l.viewport
  for i in 0 ..< l.items.count:
    let r = l.itemRect(i)
    let middle = r.y + r.h / 2
    if middle < view.y: continue
    if middle > view.y + view.h: break
    capture i:
      f.h.targets.add HintTarget(text: l.items[i].caption, kind: hkWord,
        x: view.x + 1, y: r.y, h: r.h, act: proc() =
          if i < l.items.count:
            l.setFocus()
            l.itemIndex = i
            if l.onItemDblClick != nil: l.onItemDblClick(l, i, 0)
          else: ide.say "The row is gone")

proc collect(h: KeyHints, view: Control) =
  let ide = h.ide
  let f = Finder(h: h)
  if ide.project != nil: f.bases.add ide.project.dir
  if view of CodeEdit: f.codeTargets(CodeEdit(view))
  elif view of ListView: f.rowTargets(ListView(view))
  else:
    if ide.terminal != nil and view == Control(ide.terminal.output):
      f.bases.insert(ide.terminal.currentDir, 0)
    if view of Memo: f.memoTargets(Memo(view))
    else:
      when defined(posix):
        if view of TerminalView: f.terminalTargets(TerminalView(view))
  # the shortest labels go to what is nearest the caret, else to the top
  if view of CodeEdit:
    let e = CodeEdit(view)
    let c = e.pointOfPos(e.caretPos)
    h.targets = h.targets.sortedByIt((abs(it.y - c.y), abs(it.x - c.x)))
  let labels = hintLabels(h.targets.len)
  h.targets.setLen(labels.len)
  for i, label in labels: h.targets[i].label = label

# ------------------------------------------------------------ the mode

proc active*(h: KeyHints): bool = h != nil and h.view != nil

proc stop*(h: KeyHints, restoreFocus = true) =
  ## Ends the mode without acting.
  if not h.active: return
  let back = h.previous
  h.view = nil                     # first: moving the focus calls `doExit`
  h.previous = nil
  h.timer.enabled = false
  Application.removeEventObserver(h.observer)
  if restoreFocus and back != nil: h.ide.activeControl = back
  h.visible = false
  h.targets.setLen(0)

proc finish(h: KeyHints) =
  let unchanged = h.ide.stampOf(h.view) == h.stamp
  var act: proc() = nil
  var text = ""
  if h.chosen >= 0 and unchanged:
    let t = h.targets[h.chosen]
    act = t.act
    text = t.text
  let ide = h.ide
  let copy = h.copy
  h.stop()
  if act != nil:
    if copy: ide.copyText text
    else: act()

method canFocus*(h: KeyHints): bool = h.active
method wantsTextInput*(h: KeyHints): bool = true
method wantsKey*(h: KeyHints, key: Key, shift: ShiftState): bool = true

method doKeyDown*(h: KeyHints, key: var Key, shift: ShiftState) =
  let code = uint32(key)
  if h.active and code notin Modifiers and code != CapsLock:
    if h.keyIsRepeat:
      h.held = Key(0)              # a held key types its letter once
    elif h.doneKey == Key(0):
      h.held = key
      h.copy = ssShift in shift
  key = Key(0)

method doKeyPress*(h: KeyHints, text: var string) =
  let typed = text.toLowerAscii
  text.setLen(0)
  # Text without its key press belongs to the key that started the mode (a menu
  # mnemonic). What a key types decides here, but the mode ends on its release:
  # until then nothing of the keystroke can reach the view.
  if not h.active or h.held == Key(0) or h.doneKey != Key(0): return
  let key = h.held
  h.held = Key(0)
  let want = h.typed & typed
  var matches = false
  for i, t in h.targets:
    if typed.len == 1 and t.label.startsWith(want):
      matches = true
      if t.label == want: h.chosen = i
  if matches: h.typed = want
  if not matches or h.chosen >= 0: h.doneKey = key
  h.invalidate()

method doTextEditing*(h: KeyHints, text: string, cursor, selLen: int) = discard

method doKeyUp*(h: KeyHints, key: var Key, shift: ShiftState) =
  # `held` still set: the key typed nothing (Esc, arrows, shortcuts)
  if h.active and key != Key(0) and (key == h.doneKey or key == h.held):
    h.finish()
  key = Key(0)

method doExit*(h: KeyHints) =
  h.stop(restoreFocus = false)

method doMouseWheel*(h: KeyHints, shift: ShiftState, dx, dy: float32,
                     handled: var bool) =
  handled = true

method paint*(h: KeyHints, c: Canvas) =
  if not h.active: return
  let t = h.theme
  var font = t.monoFont
  if h.view of CodeEdit: font = CodeEdit(h.view).font
  font.style.incl fsBold
  for target in h.targets:
    let live = target.label.startsWith(h.typed)
    let size = h.measure(target.label, font)
    let w = size.w + 6
    let x = clamp(target.x - 1, 0, max(h.width - w, 0))
    let tall = min(size.h, target.h)
    let box = rectF(x, target.y + (target.h - tall) / 2, w, tall)
    if live:
      c.fillRoundRect(box, 3, t.accent)
      var at = x + 3
      if h.typed.len > 0:
        c.drawText(h.typed, font, at, box.y, t.accentText.withAlpha(110))
        at += h.measure(h.typed, font).w
      c.drawText(target.label[h.typed.len .. ^1], font, at, box.y, t.accentText)
    else:
      # dimmed but opaque: text showing through makes both unreadable
      c.fillRoundRect(box, 3, mix(t.window, t.accent, 0.25))
      c.drawText(target.label, font, x + 3, box.y, mix(t.window, t.text, 0.45))

proc keyHints*(ide: IdeForm): KeyHints =
  ## The IDE's hint layer (made on first use).
  if ide.hintLayer == nil:
    let h = KeyHints(ide: ide, chosen: -1)
    h.initControl(ide)
    h.visible = false
    h.parent = ide
    h.timer = newTimer(h, 100)
    h.timer.enabled = false
    h.timer.onTimer = proc(sender: Timer) =
      # program output, a finished build...: the labels no longer fit
      if h.active and h.ide.stampOf(h.view) != h.stamp: h.stop()
    h.observer = proc(form: Form, pe: PlatformEvent) =
      if pe.kind in {ekMouseDown, ekMouseWheel, ekWindowFocusLost}:
        try: h.stop()
        except CatchableError: discard   # an observer must not raise
    h.openUrl = proc(url: string): bool = Application.openUrl(url)
    ide.hintLayer = h
  KeyHints(ide.hintLayer)

proc showKeyboardHints*(ide: IdeForm): bool {.discardable.} =
  ## Labels the targets of the focused view and waits for a label.
  let h = ide.keyHints
  h.stop()
  let view = ide.hintView
  if view != nil: h.collect(view)
  if view == nil or h.targets.len == 0:
    ide.say "Nothing to jump to here"
    return false
  h.typed = ""
  h.held = Key(0)
  h.doneKey = Key(0)
  h.chosen = -1
  h.copy = false
  let at = ide.formToClient(view.clientToForm(pointF(0, 0)))
  h.setBounds(at.x, at.y, view.width, view.height)
  h.stamp = ide.stampOf(view)
  h.previous = ide.activeControl
  h.view = view
  h.visible = true
  h.bringToFront()
  ide.activeControl = h
  if ide.activeControl != Control(h):
    h.stop(restoreFocus = false)
    return false
  h.timer.enabled = true
  Application.addEventObserver(h.observer)
  ide.say "Keyboard hints: type a label (with Shift: copy), Esc cancels"
  true
