## The Clipboard History window: the last `MaxClipEntries` texts that entered
## the system clipboard, newest first, in a ListBox. A row is pasted (without
## touching the system clipboard) by a click, Enter, the menu or Alt+1..9 (the
## wiring is in `ideui`).
##
## The list lives in memory only: clipboards carry passwords, so nothing is
## ever written to disk. The entry logic (`addClipEntry`, `clipLabel`,
## `clipRowLabel`) is plain procs on strings, usable without any UI.

import std/[strutils, unicode]
import nimvcl
import nimvcl/dsl/nfmsyntax

const
  MaxClipEntries* = 30
  MaxClipLabel* = 120         ## characters of a row's text
  ClipMark = "object nvclipboard: Panel"   ## the designer's clip (`uniteditor`)

type
  ClipPanel* = ref object
    root*: Panel
    list*: ListBox
    entries*: seq[string]            ## full texts, newest first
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

proc designerClipNames(text: string, names: var seq[string]): bool =
  ## True when `text` is the designer's clip; `names` get the top-level control names.
  if not text.startsWith(ClipMark): return false
  try:
    let root = parseNfm(text)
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

proc refreshList(p: ClipPanel) =
  let keep = p.list.itemIndex
  p.list.beginUpdate()
  try:
    p.list.items.clear()
    for i, t in p.entries: p.list.items.add clipRowLabel(i, t)
  finally:
    p.list.endUpdate()
  if keep >= 0 and keep < p.list.count: p.list.itemIndex = keep
  if p.onChanged != nil: p.onChanged()

proc add*(p: ClipPanel, text: string) =
  ## A new clipboard text (newest first, no duplicates).
  addClipEntry(p.entries, text)
  p.refreshList()

proc removeAt*(p: ClipPanel, index: int) =
  if index < 0 or index >= p.entries.len: return
  removeClipEntry(p.entries, index)
  p.refreshList()

proc clearAll*(p: ClipPanel) =
  p.entries.setLen 0
  p.refreshList()

proc selectedIndex(p: ClipPanel): int =
  let i = p.list.itemIndex
  if i >= 0 and i < p.entries.len: i else: -1

proc pasteRow*(p: ClipPanel, index: int) =
  ## Pastes entry `index` (0-based) through `onPaste`.
  if index >= 0 and index < p.entries.len and p.onPaste != nil:
    p.onPaste(p.entries[index])

proc copyRow*(p: ClipPanel, index: int) =
  ## Puts the entry back on the system clipboard (the change moves it to the front).
  if index >= 0 and index < p.entries.len:
    Application.clipboard = p.entries[index]

proc newClipPanel*(parent: Container): ClipPanel =
  result = ClipPanel()
  let p = result
  p.root = newPanel(parent)
  p.root.align = alClient
  p.list = newListBox(p.root)
  p.list.align = alClient
  p.list.onMouseUp = proc(s: Control, b: MouseButton, sh: ShiftState, x, y: float32) =
    # a left click on a row (not the empty area below the rows)
    if b == mbLeft and sh == {}:
      let i = p.list.indexAt(pointF(x, y))
      if i >= 0: p.pasteRow(i)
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
