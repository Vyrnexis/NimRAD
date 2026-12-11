## The Messages window: a tab "Messages" (a ListView of the parsed compiler
## messages, one icon per kind) and a tab "Output" (the raw text of the
## compiler and of the running program).
##
## Double click on a message with a location calls `onJump(file, line, col)`
## (1-based, as the compiler prints them). Lines are fed one at a time with
## `feed`; `finish` completes the last message.
##
## Errors, warnings and hints have an icon each. `showHints = false` hides the
## hint rows (the messages are kept, so showing them again needs no rebuild).
## `jumpNext` goes to the next message that has a location, after the one
## last jumped to, wrapping at the end.
##
## Quick fixes: `fixProvider` (set by the IDE) gives the fixes of an error when
## it is added; the row says so (`[Ctrl+.  Add import ...]`), `fixesOf` returns
## them and the context menu item "Quick Fix" calls `onQuickFix(msgIndex)`.
##
## Live diagnostics (the language server's, `setLiveDiagnostics`) are kept
## apart from the build messages in `liveDiags`: their rows come first in the
## list, start with `[live]`, and are not counted in `errorCount` /
## `warningCount` nor visited by `jumpNext`. `clear` (a new build) keeps them;
## a new `setLiveDiagnostics` or `clearLiveDiagnostics` never touches the build
## messages. A double click on a live row jumps like on any other
## (`jumpLive`); `selectedMessage` is -1 for it (`selectedLive` gives its index).
##
## Filter bar (above the list): a segmented control (All / Errors / Warnings /
## Live) and a text box. The text matches, case-insensitively, the message
## text, the file name or the text of a note of the IDE. `All` shows everything
## (the IDE's notes too), `Errors` / `Warnings` only that kind (live and build),
## `Live` only the live diagnostics. The filter only decides which rows are
## listed: `msgs`, the counters and the live diagnostics are untouched, `clear`
## keeps the filter and `jumpNext` skips the rows it hides.

import std/[os, strutils]
import nimvcl
import ./[messages, icons, quickfix]

const
  MaxOutputLines* = 5000     ## what the Output tab keeps
  OutputTrimStep = 500       ## trimmed in steps, not line by line

type
  MessagesFilterKind* = enum
    mfAll, mfErrors, mfWarnings, mfLive

  Row = object
    msg: int                   ## index into `msgs`, -1 for a note of the IDE
                               ## (a live diagnostic has no `Row`)
    text: string               ## notes only
    icon: int

  MessagesPanel* = ref object
    root*: PageControl
    list*: ListView
    output*: Memo
    filterBar*: Panel
    filterKindCtrl*: SegmentedControl
    filterEdit*: Edit
    onJump*: proc(file: string, line, col: int)
    fixProvider*: proc(m: Message): seq[QuickFix]
    onQuickFix*: proc(msgIndex: int)
    isOwnFile*: proc(file: string): bool
      ## the files of the project (a runtime error is placed in one of them)
    runtimeErrors*: int        ## unhandled exceptions found in the program's output
    msgs*: seq[Message]        ## every message that has a row, hidden hints too (item.tag = index)
    fixes*: seq[seq[QuickFix]]  ## parallel to `msgs`
    errorCount*, warningCount*: int
    cursor*: int               ## index into `msgs` of the message last jumped to, -1 none
    liveDiags*: seq[Message]   ## the live (language server) diagnostics, listed first
    fShowHints: bool
    fFilterKind: MessagesFilterKind
    fFilterText: string
    fNeedle: string            ## `fFilterText` stripped and lower-cased
    rows: seq[Row]
    parser: MessageParser
    runtime: RuntimeParser

proc iconOfKind(m: Message): int =
  case m.kind
  of MessageKind.mkError: icError
  of MessageKind.mkWarning: icWarning
  of MessageKind.mkHint: icHint
  of MessageKind.mkInfo: icInfo

proc firstLine(s: string): string =
  let i = s.find('\n')
  if i < 0: s.strip else: s[0 ..< i].strip

func textMatches(p: MessagesPanel, m: Message): bool =
  p.fNeedle.len == 0 or p.fNeedle in m.text.toLowerAscii or
    (m.file.len > 0 and p.fNeedle in m.file.extractFilename.toLowerAscii)

func shown(p: MessagesPanel, m: Message): bool =
  ## Whether the row of build message `m` is listed (hints, kind and text).
  if not (p.fShowHints or m.kind != MessageKind.mkHint): return false
  if not p.textMatches(m): return false
  case p.fFilterKind
  of mfAll: true
  of mfErrors: m.kind == MessageKind.mkError
  of mfWarnings: m.kind == MessageKind.mkWarning
  of mfLive: false

func shownLive(p: MessagesPanel, m: Message): bool =
  ## Whether the row of live diagnostic `m` is listed.
  if not (p.fShowHints or m.kind != MessageKind.mkHint): return false
  if not p.textMatches(m): return false
  case p.fFilterKind
  of mfAll, mfLive: true
  of mfErrors: m.kind == MessageKind.mkError
  of mfWarnings: m.kind == MessageKind.mkWarning

func shownNote(p: MessagesPanel, r: Row): bool =
  p.fFilterKind == mfAll and (p.fNeedle.len == 0 or p.fNeedle in r.text.toLowerAscii)

const LiveTagBase = -2
  ## item.tag of live diagnostic `i` is `LiveTagBase - i` (-1 is a note)

func liveIndexOfTag(tag: int): int =
  if tag <= LiveTagBase: LiveTagBase - tag else: -1

proc kindLabel(m: Message): string =
  case m.kind
  of MessageKind.mkError: "Error: "
  of MessageKind.mkWarning: "Warning: "
  of MessageKind.mkHint: "Hint: "
  of MessageKind.mkInfo: ""

proc addMessageItem(p: MessagesPanel, m: Message, text: string, tag: int) =
  let where = if m.hasLocation: m.file.extractFilename else: ""
  let pos = if m.hasLocation: $m.line & ":" & $m.col else: ""
  let it = p.list.items.add(text, where, pos)
  it.imageIndex = iconOfKind(m)
  it.tag = tag

proc itemText(p: MessagesPanel, msgIndex: int): string =
  let m = p.msgs[msgIndex]
  result = (if m.isTrace: "  at " else: kindLabel(m)) & firstLine(m.text)
  if p.fixes[msgIndex].len > 0: result.add "   [Ctrl+.  " & p.fixes[msgIndex][0].title & "]"

proc addItem(p: MessagesPanel, r: Row) =
  if r.msg < 0:
    if not p.shownNote(r): return
    let it = p.list.items.add(r.text)
    it.imageIndex = r.icon
    it.tag = -1
    return
  let m = p.msgs[r.msg]
  if not p.shown(m): return
  p.addMessageItem(m, p.itemText(r.msg), r.msg)

proc addLiveItems(p: MessagesPanel) =
  for i, m in p.liveDiags:
    if p.shownLive(m):
      p.addMessageItem(m, "[live] " & kindLabel(m) & firstLine(m.text), LiveTagBase - i)

proc addRow(p: MessagesPanel, m: Message) =
  let r = Row(msg: p.msgs.len)
  p.msgs.add m
  p.fixes.add(if p.fixProvider != nil: p.fixProvider(m) else: @[])
  p.rows.add r
  p.addItem r
  if m.kind == MessageKind.mkError: inc p.errorCount
  elif m.kind == MessageKind.mkWarning: inc p.warningCount

func fixesOf*(p: MessagesPanel, msgIndex: int): seq[QuickFix] =
  if msgIndex >= 0 and msgIndex < p.fixes.len: p.fixes[msgIndex] else: @[]

proc selectedMessage*(p: MessagesPanel): int =
  ## Index into `msgs` of the selected row, -1 when none (or a note or a live
  ## diagnostic is selected).
  let i = p.list.itemIndex
  if i >= 0 and i < p.list.items.count: max(p.list.items[i].tag, -1) else: -1

proc selectedLive*(p: MessagesPanel): int =
  ## Index into `liveDiags` of the selected row, -1 when it is not a live one.
  let i = p.list.itemIndex
  if i >= 0 and i < p.list.items.count: liveIndexOfTag(p.list.items[i].tag) else: -1

proc firstWithFix*(p: MessagesPanel): int =
  for i in 0 ..< p.fixes.len:
    if p.fixes[i].len > 0: return i
  -1

template bulk*(p: MessagesPanel, body: untyped) =
  ## Rows added in `body` cost one layout and one repaint of the list.
  p.list.beginUpdate()
  try:
    body
  finally:
    p.list.endUpdate()

proc rebuildList(p: MessagesPanel) =
  ## The live rows, then the rows of the build.
  p.bulk:
    p.list.items.clear()
    p.addLiveItems()
    for r in p.rows: p.addItem r

func showHints*(p: MessagesPanel): bool = p.fShowHints
proc `showHints=`*(p: MessagesPanel, v: bool) =
  ## Shows or hides the hint rows (rebuilds the list).
  if v == p.fShowHints: return
  p.fShowHints = v
  p.rebuildList()

func filterKind*(p: MessagesPanel): MessagesFilterKind = p.fFilterKind
func filterText*(p: MessagesPanel): string = p.fFilterText

proc syncFilterControls(p: MessagesPanel) =
  ## The fields are set before the controls, so the controls' `onChange` finds
  ## nothing to do.
  if p.filterKindCtrl != nil and p.filterKindCtrl.itemIndex != ord(p.fFilterKind):
    p.filterKindCtrl.itemIndex = ord(p.fFilterKind)
  if p.filterEdit != nil and p.filterEdit.text != p.fFilterText:
    p.filterEdit.text = p.fFilterText

proc setFilterKind*(p: MessagesPanel, kind: MessagesFilterKind) =
  ## Lists only the rows of that kind (rebuilds the list when it changes).
  let changed = kind != p.fFilterKind
  p.fFilterKind = kind
  p.syncFilterControls()
  if changed: p.rebuildList()

proc setFilterText*(p: MessagesPanel, text: string) =
  ## Lists only the rows that contain `text` (case-insensitive; in the message,
  ## its file name or a note). Rebuilds the list when it changes.
  let changed = text != p.fFilterText
  p.fFilterText = text
  p.fNeedle = text.strip.toLowerAscii
  p.syncFilterControls()
  if changed: p.rebuildList()

proc clearFilter*(p: MessagesPanel) =
  ## Back to All and no text: every row is listed again.
  let changed = p.fFilterKind != mfAll or p.fFilterText.len > 0
  p.fFilterKind = mfAll
  p.fFilterText = ""
  p.fNeedle = ""
  p.syncFilterControls()
  if changed: p.rebuildList()

proc setLiveDiagnostics*(p: MessagesPanel, diags: seq[Message]) =
  ## Replaces the live (language server) diagnostics; the build messages stay.
  if diags == p.liveDiags: return
  p.liveDiags = diags
  p.rebuildList()

proc clearLiveDiagnostics*(p: MessagesPanel) =
  ## Removes the live diagnostics; the build messages stay.
  if p.liveDiags.len == 0: return
  p.liveDiags.setLen 0
  p.rebuildList()

proc jumpLive*(p: MessagesPanel, liveIndex: int) =
  ## Does what a double click on live diagnostic `liveIndex` does.
  if liveIndex >= 0 and liveIndex < p.liveDiags.len and p.onJump != nil:
    let m = p.liveDiags[liveIndex]
    if m.hasLocation: p.onJump(m.file, m.line, m.col)

proc wanted(m: Message): bool =
  ## Plain output lines (`CC: x.nim`, config hints) stay in the Output tab only.
  m.hasLocation or m.isTrace or m.isTraceHead or m.kind in {MessageKind.mkError, MessageKind.mkWarning}

proc jump*(p: MessagesPanel, msgIndex: int)
proc clear*(p: MessagesPanel)

proc selectedText(p: MessagesPanel): string =
  ## The full text of the selected row ("" when none).
  let i = p.list.itemIndex
  if i < 0 or i >= p.list.items.count: return ""
  let k = p.list.items[i].tag
  let li = liveIndexOfTag(k)
  if li >= 0 and li < p.liveDiags.len: p.liveDiags[li].text
  elif k >= 0 and k < p.msgs.len: p.msgs[k].text
  else: p.list.items[i].caption

proc canJumpSelected(p: MessagesPanel): bool =
  ## Whether the selected row has a location to jump to.
  if p.onJump == nil: return false
  let k = p.selectedMessage
  if k >= 0 and k < p.msgs.len: return p.msgs[k].hasLocation
  let li = p.selectedLive
  li >= 0 and li < p.liveDiags.len and p.liveDiags[li].hasLocation

proc jumpSelected(p: MessagesPanel) =
  ## "Jump to Source": what a double click on the selected row does.
  let k = p.selectedMessage
  if k >= 0:
    p.jump k
  else:
    p.jumpLive p.selectedLive

proc newMessagesPanel*(parent: Container, images: ImageList): MessagesPanel =
  ## `images` is the IDE icon list (`makeIdeIcons`).
  result = MessagesPanel(cursor: -1, fShowHints: true)
  let p = result
  p.root = newPageControl(parent)
  p.root.align = alClient
  let t1 = newTabSheet(p.root, "Messages")
  let t2 = newTabSheet(p.root, "Output")

  p.filterBar = newPanel(t1)
  p.filterBar.align = alTop
  p.filterBar.height = 30
  p.filterBar.borderStyle = pbNone
  p.filterBar.padding = spacing(4, 2, 4, 2)
  p.filterKindCtrl = newSegmentedControl(p.filterBar, @["All", "Errors", "Warnings", "Live"],
                                         itemIndex = 0)
  p.filterKindCtrl.align = alLeft
  p.filterKindCtrl.width = max(p.filterKindCtrl.preferredSize.w, 220'f32)
  p.filterKindCtrl.onChange = proc(s: Control) =
    let i = p.filterKindCtrl.itemIndex
    p.setFilterKind(if i in 0 .. ord(high(MessagesFilterKind)): MessagesFilterKind(i) else: mfAll)
  p.filterEdit = newEdit(p.filterBar, "")
  p.filterEdit.align = alClient
  p.filterEdit.margins = spacing(8, 1, 0, 1)
  p.filterEdit.placeholder = "Filter messages..."
  p.filterEdit.onChange = proc(s: Control) =
    p.setFilterText(p.filterEdit.text)

  p.list = newListView(t1)
  p.list.align = alClient
  p.list.viewStyle = vsReport
  p.list.smallImages = images
  p.list.rowSelect = true
  p.list.columns.add("Message", 560)
  p.list.columns.add("File", 150)
  p.list.columns.add("Line", 70)
  p.list.onItemDblClick = proc(sender: Control, index, column: int) =
    if index < 0 or index >= p.list.items.count: return
    let k = p.list.items[index].tag
    let li = liveIndexOfTag(k)
    if li >= 0:
      p.jumpLive li
    elif k >= 0 and k < p.msgs.len and p.msgs[k].hasLocation and p.onJump != nil:
      p.cursor = k
      p.onJump(p.msgs[k].file, p.msgs[k].line, p.msgs[k].col)

  # a right click selects the row under the mouse first, so the context menu
  # (Quick Fix) acts on that message; off the rows it clears the selection
  p.list.onMouseDown = proc(s: Control, b: MouseButton, sh: ShiftState, x, y: float32) =
    if b == mbRight: p.list.itemIndex = p.list.itemAt(pointF(x, y))

  let pm = newPopupMenu(p.root)
  let fixItem = pm.addItem("&Quick Fix", proc(s: MenuItem) =
    let k = p.selectedMessage
    if p.onQuickFix != nil: p.onQuickFix(k))
  let jumpItem = pm.addItem("&Jump to Source", proc(s: MenuItem) =
    p.jumpSelected())
  let copyItem = pm.addItem("&Copy Message", proc(s: MenuItem) =
    Application.clipboard = p.selectedText())
  pm.addSeparator()
  pm.addItem("C&lear Messages", proc(s: MenuItem) = p.clear())
  pm.onPopup = proc(m: PopupMenu) =
    let k = p.selectedMessage
    let fx = p.fixesOf(k)
    fixItem.enabled = fx.len > 0
    fixItem.caption = if fx.len > 0: "&Quick Fix: " & fx[0].title else: "&Quick Fix"
    jumpItem.enabled = p.canJumpSelected()
    copyItem.enabled = p.list.itemIndex >= 0 and p.list.itemIndex < p.list.items.count
  p.list.popupMenu = pm

  p.output = newMemo(t2)
  p.output.align = alClient
  p.output.readOnly = true
  p.output.font = currentTheme().monoFont

  let om = newPopupMenu(p.root)
  let ocopy = om.addItem("&Copy", proc(s: MenuItem) = p.output.copyToClipboard())
  let ocopyAll = om.addItem("Copy &All", proc(s: MenuItem) =
    Application.clipboard = p.output.lines.text)
  om.addSeparator()
  om.addItem("C&lear Output", proc(s: MenuItem) = p.output.clear())
  om.onPopup = proc(m: PopupMenu) =
    ocopy.enabled = p.output.selLength > 0
    ocopyAll.enabled = p.output.lines.text.len > 0
  p.output.popupMenu = om

proc clear*(p: MessagesPanel) =
  ## Clears the build messages and the output; the live diagnostics stay.
  p.list.beginUpdate()
  try:
    p.list.items.clear()
    p.addLiveItems()
  finally:
    p.list.endUpdate()
  p.output.clear()
  p.msgs.setLen 0
  p.fixes.setLen 0
  p.rows.setLen 0
  p.cursor = -1
  p.errorCount = 0
  p.warningCount = 0
  p.parser = MessageParser()
  p.runtime = RuntimeParser()
  p.runtimeErrors = 0

proc addOutputLines*(p: MessagesPanel, lines: openArray[string]) =
  ## Raw text for the Output tab, which scrolls to the end once for the whole
  ## batch. The tab keeps the last `MaxOutputLines` lines.
  if lines.len == 0: return
  let o = p.output
  o.lines.addStrings(lines)
  if o.lines.count > MaxOutputLines + OutputTrimStep:
    var kept = newSeqOfCap[string](MaxOutputLines)
    for i in o.lines.count - MaxOutputLines ..< o.lines.count: kept.add o.lines[i]
    o.text = kept.join("\n")
  o.caretPos = (o.lines.count - 1, 0)

proc addOutput*(p: MessagesPanel, line: string) =
  ## A line of raw text for the Output tab (which scrolls to the end).
  p.addOutputLines([line])

proc feedLines*(p: MessagesPanel, lines: openArray[string]) =
  ## Lines of compiler output: to the Output tab and to the parser.
  p.addOutputLines lines
  for line in lines: p.parser.feed line
  let taken = p.parser.take()
  var inBulk = false
  try:
    for m in taken:
      if m.wanted:
        if not inBulk:
          p.list.beginUpdate()
          inBulk = true
        p.addRow m
  finally:
    if inBulk: p.list.endUpdate()

proc feed*(p: MessagesPanel, line: string) =
  ## One line of compiler output: to the Output tab and to the parser.
  p.feedLines([line])

proc feedRuntimeLines*(p: MessagesPanel, lines: openArray[string]) =
  ## Lines of the running program: to the Output tab, and the ones of a Nim
  ## traceback (frames, the unhandled exception) also as messages, so a double
  ## click or F8 opens the place in the project.
  p.addOutputLines lines
  var inBulk = false
  try:
    for line in lines:
      for m in p.runtime.feedRuntime(line, p.isOwnFile):
        if not inBulk:
          p.list.beginUpdate()
          inBulk = true
        p.addRow m
        if m.kind == MessageKind.mkError: inc p.runtimeErrors
  finally:
    if inBulk: p.list.endUpdate()

proc finish*(p: MessagesPanel) =
  ## The output ended: completes the message that was still open.
  for m in p.parser.flush():
    if m.wanted: p.addRow m

proc addNote*(p: MessagesPanel, text: string, icon = icInfo) =
  ## A line of the IDE itself ("Build succeeded"), not from the compiler.
  let r = Row(msg: -1, text: text, icon: icon)
  p.rows.add r
  p.addItem r
  p.addOutput text

proc addMatch*(p: MessagesPanel, file: string, line, col: int, text: string) =
  ## A line found by Find in Files: listed like a message (the file and line in
  ## their columns); a double click or F8 jumps to it.
  p.addRow Message(kind: MessageKind.mkInfo, file: file, line: line, col: col, text: text)

proc firstError*(p: MessagesPanel): int =
  ## Index into `msgs` of the first error with a location, or -1.
  for i, m in p.msgs:
    if m.kind == MessageKind.mkError and m.hasLocation: return i
  -1

proc rowOf*(p: MessagesPanel, msgIndex: int): int =
  for i in 0 ..< p.list.items.count:
    if p.list.items[i].tag == msgIndex: return i
  -1

proc clearFixes*(p: MessagesPanel, msgIndex: int) =
  ## Clears any quick fixes of message `msgIndex` and updates its row caption.
  if msgIndex < 0 or msgIndex >= p.fixes.len: return
  p.fixes[msgIndex] = @[]
  let r = p.rowOf(msgIndex)
  if r >= 0: p.list.items[r].caption = p.itemText(msgIndex)

proc select*(p: MessagesPanel, msgIndex: int) =
  ## Selects (and scrolls to) the row of message `msgIndex`.
  let r = p.rowOf(msgIndex)
  if r >= 0:
    p.list.itemIndex = r
    p.list.makeVisible(r)

proc showMessages*(p: MessagesPanel) = p.root.activePageIndex = 0
proc showOutput*(p: MessagesPanel) = p.root.activePageIndex = 1

proc jump*(p: MessagesPanel, msgIndex: int) =
  ## Does what a double click on that message does.
  if msgIndex >= 0 and msgIndex < p.msgs.len and p.msgs[msgIndex].hasLocation and p.onJump != nil:
    p.select msgIndex
    p.cursor = msgIndex
    let m = p.msgs[msgIndex]
    p.onJump(m.file, m.line, m.col)

proc nextJumpable*(p: MessagesPanel): int =
  ## The next message with a location (and a visible row) after `cursor`,
  ## wrapping around; -1 when there is none.
  let n = p.msgs.len
  for k in 1 .. n:
    let i = (p.cursor + k + n) mod n
    if p.msgs[i].hasLocation and p.shown(p.msgs[i]): return i
  -1

proc jumpNext*(p: MessagesPanel): bool {.discardable.} =
  ## F8: selects the next message and jumps to it (false: there is none).
  let i = p.nextJumpable()
  if i < 0: return false
  p.jump i
  true
