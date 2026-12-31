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
##
## Search results (Find in Files, Find Usages) have a page of their own, "Search":
## its own list (`searchHits`), text filter and cursor. A build (`clear`) never
## touches them and a search never touches the build messages, the output, the
## counts or the quick fixes. `beginSearch` starts a search and gives its number;
## a reply for an older number is stale (`isCurrentSearch`). F8 (`jumpNext`) goes
## through the page that is shown, else through the other one.
##
## Test results have a page of their own too, "Tests" (`tests`, see `testpanel`):
## neither a build nor a search touches it, and a test run never touches the
## build messages or the output.

import std/[os, strutils]
import nimvcl
import ./[messages, icons, quickfix, testpanel]
export testpanel

const
  SearchPage* = 2            ## index of the "Search" page
  TestsPage* = 3             ## index of the "Tests" page
  MaxOutputLines* = 5000     ## what the Output tab keeps
  OutputTrimStep = 500       ## trimmed in steps, not line by line
  DefaultMsgDetailsHeight = 72'f32
  MinMsgDetailsHeight = 36'f32
  MinMsgVisibleRows = 2
  MinMsgFilterEditWidth = 110'f32
  MsgFileColWidth = 150'f32
  MsgFileColNarrow = 116'f32
  MsgLineColWidth = 68'f32
  MinMsgColWidth = 180'f32

type
  MessagesFilterKind* = enum
    mfAll, mfErrors, mfWarnings, mfLive

  Row = object
    msg: int                   ## index into `msgs`, -1 for a note of the IDE
                               ## (a live diagnostic has no `Row`)
    text: string               ## notes only
    icon: int

  MessagesPanel* = ref object
    fixKey: string
    root*: PageControl
    list*: ListView
    details*: Memo
    detailsSplitter*: Splitter
    output*: Memo
    filterBar*: Panel
    filterKindCtrl*: SegmentedControl
    filterEdit*: Edit
    summaryLabel*: Label
    when not defined(nimradNoAi):
      onDesignJump*: proc(path, component: string)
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
    tests*: TestPanel          ## the "Tests" page: its own tree, never cleared by a build
    searchList*: ListView
    searchFilterEdit*: Edit
    cancelSearchButton*: Button
    onCancelSearch: proc(userInitiated: bool)
    searchHits*: seq[Message]  ## the lines found by the last search (item.tag = index)
    searchCursor*: int         ## index into `searchHits` of the hit last jumped to, -1 none
    searchGen*: int            ## number of the last search started (`beginSearch`)
    fSearchNeedle: string      ## the search filter, stripped and lower-cased
    searchRows: seq[Row]       ## `msg` is an index into `searchHits`
    fShowHints: bool
    fFilterKind: MessagesFilterKind
    fFilterText: string
    fNeedle: string            ## `fFilterText` stripped and lower-cased
    rows: seq[Row]
    parser: MessageParser
    runtime: RuntimeParser
    desiredDetailsHeight: float32
    detailsOpen: bool
    clampingDetails: bool
    lastAutoColWidths: array[3, float32]
    userSizedCols: bool
    fittingCols: bool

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
  if p.fixes[msgIndex].len > 0:
    let prefix = if p.fixKey.len > 0: p.fixKey & "  " else: ""
    result.add "   [" & prefix & p.fixes[msgIndex][0].title & "]"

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

proc updateSummary*(p: MessagesPanel)
proc updateDetails*(p: MessagesPanel)

proc addRow*(p: MessagesPanel, m: Message) =
  ## Add a structured diagnostic without passing it through the compiler parser.
  let r = Row(msg: p.msgs.len)
  p.msgs.add m
  p.fixes.add(if p.fixProvider != nil: p.fixProvider(m) else: @[])
  p.rows.add r
  p.addItem r
  if m.kind == MessageKind.mkError: inc p.errorCount
  elif m.kind == MessageKind.mkWarning: inc p.warningCount
  p.updateSummary()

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
  p.updateDetails()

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
proc setSearchFilterText*(p: MessagesPanel, text: string)
proc jumpSearch*(p: MessagesPanel, hitIndex: int)
proc cancelSearch*(p: MessagesPanel, userInitiated = true)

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

proc plural(n: int, word: string): string =
  $n & " " & word & (if n == 1: "" else: "s")

proc summaryText*(p: MessagesPanel): string =
  ## Compact build error/warning count shown beside the filter controls.
  if p.errorCount == 0 and p.warningCount == 0: return ""
  var parts: seq[string] = @[]
  if p.errorCount > 0: parts.add plural(p.errorCount, "error")
  if p.warningCount > 0: parts.add plural(p.warningCount, "warning")
  parts.join(", ")

proc updateSummary*(p: MessagesPanel) =
  if p.summaryLabel == nil or p.filterBar == nil: return
  let text = p.summaryText()
  if p.summaryLabel.caption != text:
    p.summaryLabel.caption = text
    p.summaryLabel.hint = text
  if text.len == 0:
    p.summaryLabel.visible = false
    return
  let needW = max(p.summaryLabel.preferredSize.w + 8'f32, 72'f32)
  p.summaryLabel.width = needW
  let avail = p.filterBar.width - p.filterBar.padding.horizontal -
              p.filterKindCtrl.width - p.filterEdit.margins.horizontal -
              p.summaryLabel.margins.horizontal
  p.summaryLabel.visible = p.filterBar.width <= 0 or (avail - needW >= MinMsgFilterEditWidth)

proc detailTextFor(p: MessagesPanel, m: Message, fixes: seq[QuickFix]): string =
  let body = m.text.strip()
  let hasLongPath = m.hasLocation and m.file != m.file.extractFilename
  let hasExtra = ('\n' in body) or hasLongPath or body.len > 80 or fixes.len > 0
  if not hasExtra: return ""
  var lines: seq[string] = @[]
  if m.hasLocation:
    lines.add m.file & "(" & $m.line & ", " & $m.col & ")"
  if body.len > 0:
    lines.add body
  if fixes.len > 0:
    let suffix = if p.fixKey.len > 0: " (" & p.fixKey & ")" else: ""
    lines.add "Quick fix" & suffix & ": " & fixes[0].title
  lines.join("\n")

proc selectedDetailText*(p: MessagesPanel): string =
  ## Full multiline message and path for the selected row, or "" when no extra
  ## detail pane is needed.
  let i = p.list.itemIndex
  if i < 0 or i >= p.list.items.count: return ""
  let k = p.list.items[i].tag
  let li = liveIndexOfTag(k)
  if li >= 0 and li < p.liveDiags.len:
    return p.detailTextFor(p.liveDiags[li], @[])
  if k >= 0 and k < p.msgs.len:
    return p.detailTextFor(p.msgs[k], p.fixesOf(k))
  ""

proc updateDetailsLayout(p: MessagesPanel) =
  if p.clampingDetails or p.details == nil or p.detailsSplitter == nil: return
  p.clampingDetails = true
  try:
    if not p.detailsOpen:
      p.details.visible = false
      p.detailsSplitter.visible = false
      return
    let page = p.details.parent
    let pageH = if page != nil: page.height - page.padding.vertical else: 0'f32
    if pageH <= 0:
      p.details.visible = true
      p.detailsSplitter.visible = true
      p.details.height = round(p.desiredDetailsHeight)
      return
    let barH = if p.filterBar.visible: p.filterBar.height + p.filterBar.margins.vertical else: 0'f32
    let splitH = p.detailsSplitter.height + p.detailsSplitter.margins.vertical
    let headerH = max(p.list.itemHeight() + 2'f32, 24'f32)
    let minListH = ceil(headerH + MinMsgVisibleRows.float32 * p.list.itemHeight() + p.list.padding.vertical)
    let room = max(pageH - barH - splitH - p.details.margins.vertical, 0'f32)
    if room < minListH + MinMsgDetailsHeight:
      p.details.visible = false
      p.detailsSplitter.visible = false
      return
    let maxH = room - minListH
    p.details.visible = true
    p.detailsSplitter.visible = true
    p.detailsSplitter.minSize = MinMsgDetailsHeight
    p.details.height = clamp(round(p.desiredDetailsHeight), MinMsgDetailsHeight, maxH)
  finally:
    p.clampingDetails = false

proc updateDetails*(p: MessagesPanel) =
  if p.details == nil: return
  let text = p.selectedDetailText()
  let hasContent = text.len > 0
  if p.details.lines.text != text:
    p.details.text = text
  p.detailsOpen = hasContent
  p.updateDetailsLayout()

proc fitColumns(p: MessagesPanel) =
  if p.fittingCols or p.list == nil or p.list.columns.count < 3: return
  if p.lastAutoColWidths[0] > 0:
    for i in 0 .. 2:
      if abs(p.list.columns[i].width - p.lastAutoColWidths[i]) > 1'f32:
        p.userSizedCols = true
        return
  if p.userSizedCols: return
  let avail = p.list.viewport.w
  if avail <= 0: return
  p.fittingCols = true
  try:
    let lineW = MsgLineColWidth
    let fileW = if avail < 520'f32: MsgFileColNarrow else: MsgFileColWidth
    let msgW = max(MinMsgColWidth, floor(avail - fileW - lineW - 4'f32))
    p.list.columns[0].width = msgW
    p.list.columns[1].width = fileW
    p.list.columns[2].width = lineW
    p.lastAutoColWidths = [msgW, fileW, lineW]
  finally:
    p.fittingCols = false

proc jumpMessage(p: MessagesPanel, m: Message) =
  when not defined(nimradNoAi):
    # Without the panel (AI turned off since), the row still opens its file.
    if m.designComponent.len > 0 and p.onDesignJump != nil:
      p.onDesignJump(m.file, m.designComponent)
      return
  p.onJump(m.file, m.line, m.col)

proc newMessagesPanel*(parent: Container, images: ImageList): MessagesPanel =
  ## `images` is the IDE icon list (`makeIdeIcons`).
  result = MessagesPanel(cursor: -1, searchCursor: -1, fShowHints: true,
                         desiredDetailsHeight: DefaultMsgDetailsHeight)
  let p = result
  p.root = newPageControl(parent)
  p.root.align = alClient
  let t1 = newTabSheet(p.root, "Messages")
  let t2 = newTabSheet(p.root, "Output")
  let t3 = newTabSheet(p.root, "Search")
  let t4 = newTabSheet(p.root, "Tests")
  p.tests = newTestPanel(t4, images)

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
  p.summaryLabel = newLabel(p.filterBar, "")
  p.summaryLabel.align = alRight
  p.summaryLabel.margins = spacing(8, 0, 2, 0)
  p.summaryLabel.alignment = taRight
  p.summaryLabel.layout = vaCenter
  p.summaryLabel.visible = false
  p.filterEdit = newEdit(p.filterBar, "")
  p.filterEdit.align = alClient
  p.filterEdit.margins = spacing(8, 1, 0, 1)
  p.filterEdit.placeholder = "Filter messages..."
  p.filterEdit.onChange = proc(s: Control) =
    p.setFilterText(p.filterEdit.text)
  p.filterBar.onResize = proc(s: Control) =
    p.updateSummary()

  p.details = newMemo(t1)
  p.details.align = alBottom
  p.details.height = DefaultMsgDetailsHeight
  p.details.readOnly = true
  p.details.wordWrap = true
  p.details.font = currentTheme().monoFont
  p.details.visible = false

  p.detailsSplitter = newSplitter(t1, alBottom)
  p.detailsSplitter.minSize = MinMsgDetailsHeight
  p.detailsSplitter.visible = false
  p.detailsSplitter.onMoved = proc(s: Control) =
    if not p.clampingDetails and p.details.visible:
      p.desiredDetailsHeight = p.details.height
      p.updateDetailsLayout()

  p.list = newListView(t1)
  p.list.align = alClient
  p.list.viewStyle = vsReport
  p.list.smallImages = images
  p.list.rowSelect = true
  p.list.columns.add("Message", 560)
  p.list.columns.add("File", 150)
  p.list.columns.add("Line", 70)
  p.list.onChange = proc(sender: Control) =
    p.updateDetails()
  p.list.onResize = proc(sender: Control) =
    p.fitColumns()
  t1.onResize = proc(sender: Control) =
    p.updateDetailsLayout()
  p.list.onItemDblClick = proc(sender: Control, index, column: int) =
    if index < 0 or index >= p.list.items.count: return
    let k = p.list.items[index].tag
    let li = liveIndexOfTag(k)
    if li >= 0:
      p.jumpLive li
    elif k >= 0 and k < p.msgs.len and p.msgs[k].hasLocation and p.onJump != nil:
      p.cursor = k
      p.jumpMessage(p.msgs[k])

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

  let sbar = newPanel(t3)
  sbar.align = alTop
  sbar.height = 30
  sbar.borderStyle = pbNone
  sbar.padding = spacing(4, 2, 4, 2)
  p.cancelSearchButton = newButton(sbar, "Cancel", 0, 0, 84, 26)
  p.cancelSearchButton.align = alRight
  p.cancelSearchButton.visible = false
  p.cancelSearchButton.onClick = proc(s: Control) = p.cancelSearch()
  p.searchFilterEdit = newEdit(sbar, "")
  p.searchFilterEdit.align = alClient
  p.searchFilterEdit.placeholder = "Filter search results..."
  p.searchFilterEdit.onChange = proc(s: Control) =
    p.setSearchFilterText(p.searchFilterEdit.text)
  p.searchList = newListView(t3)
  p.searchList.align = alClient
  p.searchList.viewStyle = vsReport
  p.searchList.smallImages = images
  p.searchList.rowSelect = true
  p.searchList.columns.add("Match", 560)
  p.searchList.columns.add("File", 150)
  p.searchList.columns.add("Line", 70)
  p.searchList.onItemDblClick = proc(sender: Control, index, column: int) =
    if index < 0 or index >= p.searchList.items.count: return
    p.jumpSearch p.searchList.items[index].tag
  for list in [p.list, p.searchList]:          # Enter does what a double click does
    list.onKeyDown = proc(sender: Control, key: var Key, shift: ShiftState) =
      let l = ListView(sender)
      if key == keyEnter and shift == {} and l.itemIndex >= 0:
        l.onItemDblClick(l, l.itemIndex, 0)
        key = Key(0)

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
  p.updateSummary()
  p.updateDetails()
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

proc searchShown(p: MessagesPanel, m: Message): bool =
  p.fSearchNeedle.len == 0 or p.fSearchNeedle in m.text.toLowerAscii or
    (m.file.len > 0 and p.fSearchNeedle in m.file.extractFilename.toLowerAscii)

proc addSearchItem(p: MessagesPanel, r: Row) =
  let l = p.searchList
  if r.msg < 0:
    if p.fSearchNeedle.len > 0 and p.fSearchNeedle notin r.text.toLowerAscii: return
    let it = l.items.add(r.text)
    it.imageIndex = r.icon
    it.tag = -1
    return
  let m = p.searchHits[r.msg]
  if not p.searchShown(m): return
  let it = l.items.add(firstLine(m.text), m.file.extractFilename, $m.line & ":" & $m.col)
  it.imageIndex = icInfo
  it.tag = r.msg

proc rebuildSearchList(p: MessagesPanel) =
  p.searchList.beginUpdate()
  try:
    p.searchList.items.clear()
    for r in p.searchRows: p.addSearchItem r
  finally:
    p.searchList.endUpdate()

proc setSearchFilterText*(p: MessagesPanel, text: string) =
  ## Lists only the search results that contain `text` (case-insensitive; in
  ## the line, its file name or a note). The build messages are not affected.
  let needle = text.strip.toLowerAscii
  let changed = needle != p.fSearchNeedle
  p.fSearchNeedle = needle
  if p.searchFilterEdit != nil and p.searchFilterEdit.text != text:
    p.searchFilterEdit.text = text
  if changed: p.rebuildSearchList()

func searchFilterText*(p: MessagesPanel): string = p.fSearchNeedle

proc setSearchCancel*(p: MessagesPanel, cancel: proc(userInitiated: bool)) =
  p.onCancelSearch = cancel
  p.cancelSearchButton.visible = cancel != nil

proc cancelSearch*(p: MessagesPanel, userInitiated = true) =
  if p.onCancelSearch == nil: return
  let cancel = p.onCancelSearch
  p.setSearchCancel(nil)
  cancel(userInitiated)

proc requestSearch*(p: MessagesPanel): int =
  ## A search is asked for and answers later (Find Usages): returns its number
  ## and supersedes any running search.
  p.cancelSearch(userInitiated = false)
  inc p.searchGen
  p.searchGen

proc clearSearchRows*(p: MessagesPanel) =
  ## Keep the current tab, e.g. if the user returned to the build output.
  p.searchHits.setLen 0
  p.searchRows.setLen 0
  p.searchCursor = -1
  p.rebuildSearchList()

proc showSearchResults*(p: MessagesPanel) =
  p.clearSearchRows()
  p.root.activePageIndex = SearchPage

proc beginSearch*(p: MessagesPanel): int =
  ## A search starts at once (Find in Files): `requestSearch` and
  ## `showSearchResults`. A reply of an older search is `not isCurrentSearch`.
  result = p.requestSearch()
  p.showSearchResults()

func isCurrentSearch*(p: MessagesPanel, gen: int): bool = gen == p.searchGen

proc addSearchNote*(p: MessagesPanel, text: string, icon = icInfo) =
  ## A line of the IDE in the search results ("Find in Files: ...").
  let r = Row(msg: -1, text: text, icon: icon)
  p.searchRows.add r
  p.addSearchItem r

proc addMatch*(p: MessagesPanel, file: string, line, col: int, text: string) =
  ## A line found by a search: listed in the Search page (the file and line in
  ## their columns); a double click or F8 jumps to it.
  p.searchHits.add Message(kind: MessageKind.mkInfo, file: file, line: line, col: col, text: text)
  let r = Row(msg: p.searchHits.high)
  p.searchRows.add r
  p.addSearchItem r

template searchBulk*(p: MessagesPanel, body: untyped) =
  ## Rows added in `body` cost one layout and one repaint of the search list.
  p.searchList.beginUpdate()
  try:
    body
  finally:
    p.searchList.endUpdate()

proc searchRowOf*(p: MessagesPanel, hitIndex: int): int =
  for i in 0 ..< p.searchList.items.count:
    if p.searchList.items[i].tag == hitIndex: return i
  -1

proc selectSearch*(p: MessagesPanel, hitIndex: int) =
  let r = p.searchRowOf(hitIndex)
  if r >= 0:
    p.searchList.itemIndex = r
    p.searchList.makeVisible(r)

proc jumpSearch*(p: MessagesPanel, hitIndex: int) =
  ## Does what a double click on that search result does.
  if hitIndex >= 0 and hitIndex < p.searchHits.len and p.searchHits[hitIndex].hasLocation and
     p.onJump != nil:
    p.selectSearch hitIndex
    p.searchCursor = hitIndex
    let m = p.searchHits[hitIndex]
    p.onJump(m.file, m.line, m.col)

proc nextSearchJumpable*(p: MessagesPanel): int =
  ## The next listed search result after `searchCursor`, wrapping; -1 when none.
  let n = p.searchHits.len
  for k in 1 .. n:
    let i = (p.searchCursor + k + n) mod n
    if p.searchHits[i].hasLocation and p.searchShown(p.searchHits[i]): return i
  -1

proc showSearch*(p: MessagesPanel) = p.root.activePageIndex = SearchPage
proc showTests*(p: MessagesPanel) = p.root.activePageIndex = TestsPage

proc firstError*(p: MessagesPanel): int =
  ## Index into `msgs` of the first error with a location, or -1.
  for i, m in p.msgs:
    if m.kind == MessageKind.mkError and m.hasLocation: return i
  -1

proc rowOf*(p: MessagesPanel, msgIndex: int): int =
  for i in 0 ..< p.list.items.count:
    if p.list.items[i].tag == msgIndex: return i
  -1

proc setFixShortcut*(p: MessagesPanel, label: string) =
  if label == p.fixKey: return
  p.fixKey = label
  for i in 0 ..< p.list.items.count:
    let item = p.list.items[i]
    let idx = item.tag
    if idx >= 0 and idx < p.fixes.len and p.fixes[idx].len > 0:
      item.caption = p.itemText(idx)
  p.updateDetails()

proc clearFixes*(p: MessagesPanel, msgIndex: int) =
  ## Clears any quick fixes of message `msgIndex` and updates its row caption.
  if msgIndex < 0 or msgIndex >= p.fixes.len: return
  p.fixes[msgIndex] = @[]
  let r = p.rowOf(msgIndex)
  if r >= 0: p.list.items[r].caption = p.itemText(msgIndex)
  if p.selectedMessage == msgIndex: p.updateDetails()     # it names the fixes too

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
    p.jumpMessage(p.msgs[msgIndex])

proc nextJumpable*(p: MessagesPanel): int =
  ## The next message with a location (and a visible row) after `cursor`,
  ## wrapping around; -1 when there is none.
  let n = p.msgs.len
  for k in 1 .. n:
    let i = (p.cursor + k + n) mod n
    if p.msgs[i].hasLocation and p.shown(p.msgs[i]): return i
  -1

proc hasJumpTarget*(p: MessagesPanel): bool =
  ## F8 has somewhere to go: a build message or a search result.
  p.nextJumpable() >= 0 or p.nextSearchJumpable() >= 0

proc jumpNext*(p: MessagesPanel): bool {.discardable.} =
  ## F8: selects the next message and jumps to it (false: there is none). The
  ## list that is shown goes first: the search results on the Search page, the
  ## build messages elsewhere; when it has nothing, the other one.
  let searchFirst = p.root.activePageIndex == SearchPage
  for pass in 0 .. 1:
    if (pass == 0) == searchFirst:
      let i = p.nextSearchJumpable()
      if i >= 0:
        p.jumpSearch i
        return true
    else:
      let i = p.nextJumpable()
      if i >= 0:
        p.jump i
        return true
  false
