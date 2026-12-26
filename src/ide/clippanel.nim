## The Clipboard History window: the last `MaxClipEntries` texts that entered
## the system clipboard, newest first, in a ListBox on the left with a
## read-only preview (`preview`, a CodeEdit) of the selected row on the right,
## divided by a Splitter. A click (or the arrow keys) only selects and previews
## a row; a double click, Enter, the menu or Alt+1..9 paste it (without
## touching the system clipboard; the wiring is in `ideui`). When a new text
## arrives the selection stays on the same entry, so the preview does not jump.
## Below `PreviewMinWidth` pixels the preview and the splitter are hidden (the
## list then fills the panel) and come back when the panel is wide enough.
##
## Texts longer than `maxBytes` (64 KiB by default; a setting) are not recorded.
## The list lives in memory only: clipboards carry passwords, so nothing is
## ever written to disk. The entry logic (`addClipEntry`, `clipLabel`,
## `clipRowLabel`) is plain procs on strings, usable without any UI.

import std/[strutils, unicode]
import nimvcl
import nimvcl/dsl/nifform

const
  MaxClipEntries* = 30
  DefaultMaxClipBytes* = 64 * 1024   ## longer texts are not recorded
  MaxClipLabel* = 120         ## characters of a row's text
  ClipMark = "(.nif27)\n(form :nvclipboard Panel"   ## the designer's clip (`uniteditor`)
  PreviewMinWidth* = 420'f32  ## narrower than this, the preview is hidden

type
  ClipPanel* = ref object
    root*: Panel
    list*: ListBox
    splitter*: Splitter
    preview*: CodeEdit               ## read-only text of the selected row
    previewText: string              ## what `preview` shows (avoids resetting its scroll)
    nimHl: Highlighter
    sized: bool                      ## the list width was set from the first real width
    listWidth: float32               ## the width to go back to after a narrow panel
    entries*: seq[string]            ## full texts, newest first
    maxBytes*: int                   ## a text longer than this is not recorded
    recording*: bool                 ## new texts are remembered (the window may be hidden)
    onChanged*: proc()               ## the entries changed
    onPaste*: proc(text: string)     ## paste `text` into the editor (the IDE decides where)

# ------------------------------------------------------------------ entries

proc addClipEntry*(entries: var seq[string], text: string) =
  ## Puts `text` first; a text that is already there moves instead of duplicating.
  ## The oldest entries beyond `MaxClipEntries` are dropped. Empty text is ignored.
  if text.len == 0: return
  let i = entries.find(text)
  if i >= 0: entries.delete i
  entries.insert(text, 0)
  if entries.len > MaxClipEntries: entries.setLen MaxClipEntries

proc removeClipEntry*(entries: var seq[string], index: int) =
  if index >= 0 and index < entries.len: entries.delete index

proc cutRunes(s: string, n: int): string =
  ## The first `n` characters of `s` (never splits a multibyte character).
  var count = 0
  var i = 0
  while i < s.len and count < n:
    i += runeLenAt(s, i)
    inc count
  s[0 ..< min(i, s.len)]

proc squeeze(line: string): string =
  ## Runs of blanks (spaces, tabs...) become one space; the ends are trimmed.
  var gap = false
  for r in line.runes:
    if r.isWhiteSpace:
      gap = result.len > 0
    else:
      if gap: result.add ' '
      gap = false
      result.add $r

proc designerClipNames(clip: string, names: var seq[string]): bool =
  ## True when `clip` is the designer's clip (whatever its line ends); `names`
  ## get the top-level control names.
  let text = clip.replace("\r\n", "\n")
  if not text.startsWith(ClipMark): return false
  try:
    let root = parseNifForm(text)
    for c in root.children: names.add c.name
    return true
  except CatchableError:
    return false

proc clipLabel*(text: string): string =
  ## What a row shows (without its number): the first non-blank line squeezed
  ## and cut at `MaxClipLabel`, then `  (+N lines)` for the rest; a designer
  ## clip shows `[2 controls] Button1, Edit1`.
  var names: seq[string]
  if designerClipNames(text, names):
    let n = names.len
    return "[" & $n & (if n == 1: " control] " else: " controls] ") &
           cutRunes(names.join(", "), MaxClipLabel)
  let lines = text.splitLines
  var first = -1
  for i, l in lines:
    if squeeze(l).len > 0:
      first = i
      break
  if first < 0: return "(blank)"
  result = cutRunes(squeeze(lines[first]), MaxClipLabel)
  var last = lines.high
  while last > first and squeeze(lines[last]).len == 0: dec last
  let more = last - first
  if more == 1: result.add "  (+1 line)"
  elif more > 1: result.add "  (+" & $more & " lines)"

proc clipRowLabel*(index: int, text: string): string =
  ## The row of entry `index` (0-based): `1 ` .. `9 ` are the Alt+digit rows.
  (if index < 9: $(index + 1) & " " else: "- ") & clipLabel(text)

# -------------------------------------------------------------------- panel

proc selectedIndex(p: ClipPanel): int =
  let i = p.list.itemIndex
  if i >= 0 and i < p.entries.len: i else: -1

proc updatePreview(p: ClipPanel) =
  ## Shows the selected entry in full (empty for none); an unchanged text is
  ## left alone so the reader's scroll position stays.
  let i = p.selectedIndex
  let t = if i >= 0: p.entries[i] else: ""
  if t == p.previewText and p.preview.text == t: return
  var names: seq[string]
  p.preview.highlighter = if t.len > 0 and designerClipNames(t, names): nil else: p.nimHl
  p.previewText = t
  p.preview.text = t

proc selectedText(p: ClipPanel): string =
  let i = p.selectedIndex
  if i >= 0: p.entries[i] else: ""

proc refreshList(p: ClipPanel, keepText: string, select = -2) =
  ## Rebuilds the rows. The selection goes to the entry `keepText` (taken
  ## before the entries changed; "" for none) unless `select` (an index, -1 for
  ## none) is given.
  p.list.beginUpdate()
  try:
    p.list.items.clear()
    for i, t in p.entries: p.list.items.add clipRowLabel(i, t)
  finally:
    p.list.endUpdate()
  let at = if select != -2: select
           elif keepText.len > 0: p.entries.find keepText
           else: -1
  p.list.itemIndex = if at >= 0 and at < p.list.count: at else: -1
  p.updatePreview()
  if p.onChanged != nil: p.onChanged()

proc add*(p: ClipPanel, text: string) =
  ## A new clipboard text (newest first, no duplicates); ignored while `recording` is off.
  if not p.recording or text.len > p.maxBytes: return
  let keep = p.selectedText()
  addClipEntry(p.entries, text)
  p.refreshList(keep)

proc removeAt*(p: ClipPanel, index: int) =
  ## Forgets entry `index`; the selection moves to the row that takes its place.
  if index < 0 or index >= p.entries.len: return
  let wasSel = index == p.selectedIndex
  let keep = p.selectedText()
  removeClipEntry(p.entries, index)
  p.refreshList(keep, if wasSel and p.entries.len > 0: min(index, p.entries.high) else: -2)

proc clearAll*(p: ClipPanel) =
  p.entries.setLen 0
  p.refreshList("")

proc pasteRow*(p: ClipPanel, index: int) =
  ## Pastes entry `index` (0-based) through `onPaste`.
  if index >= 0 and index < p.entries.len and p.onPaste != nil:
    p.onPaste(p.entries[index])

proc copyRow*(p: ClipPanel, index: int) =
  ## Puts the entry back on the system clipboard (the change moves it to the front).
  if index >= 0 and index < p.entries.len:
    Application.clipboard = p.entries[index]

proc newClipPanel*(parent: Container): ClipPanel =
  result = ClipPanel(recording: true, maxBytes: DefaultMaxClipBytes)
  let p = result
  p.root = newPanel(parent)
  p.root.align = alClient
  p.nimHl = newNimHighlighter()
  # the splitter goes right after the list it resizes, before the alClient preview
  p.list = newListBox(p.root)
  p.list.align = alLeft
  p.list.width = 240
  p.splitter = newSplitter(p.root, alLeft)
  p.splitter.minSize = 120
  p.preview = newCodeEdit(p.root)
  p.preview.align = alClient
  p.preview.readOnly = true
  p.preview.highlighter = p.nimHl
  p.preview.showLineNumbers = false
  p.preview.showMinimap = false
  p.preview.folding = false            # a preview, not a place to edit
  p.preview.highlightCurrentLine = false
  p.preview.font = currentTheme().monoFont
  p.list.onChange = proc(s: Control) = p.updatePreview()
  p.list.onDblClick = proc(s: Control) = p.pasteRow(p.selectedIndex)
  p.root.onResize = proc(s: Control) =
    # the list is 40% wide at first; too narrow a panel keeps only the list
    let w = p.root.width
    if w <= 0: return
    let wide = w >= PreviewMinWidth
    if wide:
      if not p.sized:
        p.sized = true
        p.list.width = max(w * 0.4'f32, 120'f32)
      elif p.list.align != alLeft: p.list.width = p.listWidth
      p.list.align = alLeft
    elif p.list.align != alClient:
      if p.sized: p.listWidth = p.list.width   # to go back to when there is room again
      p.list.align = alClient
    if p.preview.visible != wide:
      p.preview.visible = wide
      p.splitter.visible = wide
  p.list.onKeyDown = proc(s: Control, key: var Key, shift: ShiftState) =
    if shift != {}: return
    let i = p.selectedIndex
    if i < 0: return
    if key == keyEnter: p.pasteRow(i)
    elif key == keyDelete: p.removeAt(i)
    else: return
    key = Key(0)
  # a right click selects the row under the mouse first
  p.list.onMouseDown = proc(s: Control, b: MouseButton, sh: ShiftState, x, y: float32) =
    if b == mbRight:
      let i = p.list.indexAt(pointF(x, y))
      if i >= 0: p.list.itemIndex = i
  let pm = newPopupMenu(p.root)
  let pasteItem = pm.addItem("&Paste", proc(m: MenuItem) = p.pasteRow(p.selectedIndex))
  let copyItem = pm.addItem("&Copy", proc(m: MenuItem) = p.copyRow(p.selectedIndex))
  let removeItem = pm.addItem("&Remove", proc(m: MenuItem) = p.removeAt(p.selectedIndex))
  pm.addSeparator()
  let clearItem = pm.addItem("Clear &All", proc(m: MenuItem) = p.clearAll())
  pm.onPopup = proc(m: PopupMenu) =
    let k = p.selectedIndex
    pasteItem.enabled = k >= 0 and p.onPaste != nil
    copyItem.enabled = k >= 0
    removeItem.enabled = k >= 0
    clearItem.enabled = p.entries.len > 0
  p.list.popupMenu = pm
