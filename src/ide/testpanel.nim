## The "Tests" page of the Messages window: a tree of the test files, suites
## and tests with their state, the failed checks below each failed test, a
## details pane with the output of the selected row, and the toolbar (Run,
## Run All, Rerun Failed, Stop, Refresh).
##
## The tree shows a `TestTree` (see `testmodel`) and keeps one `TreeNode` per
## model node, so a refresh or a rerun that changes states, times and failures
## does not move the selection, the scroll position or what is expanded: rows
## are updated in place, and only when nodes were added, removed or moved
## (`takeStructure`) is the tree built again, putting back the expanded rows
## and the selection by id. The first time a file fails it is opened to show
## the failed tests; after that the user decides.
##
## A double click on a row calls `onActivate(nodeId, failure)`: `failure` is the
## index of the failed check of that node, or -1 for the node itself.

import std/[os, tables, sets, strutils]
import nimvcl
import ./[icons, testmodel, testparse]

const
  BarPadX = 4'f32
  BarPadY = 2'f32
  BarGapX = 4'f32
  BarGapY = 2'f32
  BarBtnHeight = 24'f32
  BarSummaryHeight = 20'f32
  MinSummaryWidth = 96'f32
  DefaultDetailsHeight = 76'f32
  MinDetailsHeight = 36'f32
  MinVisibleRows = 3
  MinTreeFallback = 24'f32
  DefaultEmptyPrompt = "Choose Refresh to find tests or Run All to run them."

type
  TestPanel* = ref object
    root*: Panel
    bar*: Panel
    tree*: TreeView
    details*: Memo
    splitter*: Splitter
    summary*: Label
    emptyLabel*: Label
    runButton*, runAllButton*, rerunButton*, stopButton*, refreshButton*: Button
    onRun*: proc(nodeId: int)          ## nodeId -1: nothing selected
    onRunAll*, onRerunFailed*, onStop*, onRefresh*: proc()
    onActivate*: proc(nodeId, failure: int)
    onSelect*: proc()                  ## the focused row changed (show its details)
    nodes: Table[int, TreeNode]        ## model id -> row
    failRows: Table[int, seq[TreeNode]]
    failData: Table[int, seq[TestFailure]]
    expanded: HashSet[int]             ## ids of the rows the user has open
    opened: HashSet[int]               ## files that were opened by their first failure
    selectedId: int
    selectedFailure: int
    syncing: bool
    detailId: int
    desiredDetailsHeight: float32
    detailsOpen: bool
    clamping: bool
    layingOutBar: bool
    normalSummary: string
    discoveryStatus: string

proc stateIcon(s: TestState): int =
  case s
  of tsPassed: icSuccess
  of tsFailed: icError
  of tsSkipped: icHint
  of tsRunning: icRun
  of tsQueued, tsNotRun: icInfo

proc firstLine(s: string): string =
  let i = s.find('\n')
  if i < 0: s.strip() else: s[0 ..< i].strip()

proc failureText(f: TestFailure): string =
  let at = if f.file.len > 0: f.file.extractFilename & ":" & $f.line & "  " else: ""
  at & firstLine(f.text)

proc minTreeHeight(p: TestPanel): float32 =
  ceil(MinVisibleRows.float32 * p.tree.itemHeight() + p.tree.padding.vertical)

proc detailsLimits(p: TestPanel): tuple[show: bool, minH, maxH: float32, feasible: bool] =
  let barH = if p.bar.visible: p.bar.height + p.bar.margins.vertical else: 0'f32
  let splitH = p.splitter.height + p.splitter.margins.vertical
  let avail = max(p.root.height - p.root.padding.vertical - barH, 0'f32)
  let room = max(avail - splitH - p.details.margins.vertical, 0'f32)
  let minTree = p.minTreeHeight()
  if room >= minTree + MinDetailsHeight:
    (true, MinDetailsHeight, room - minTree, true)
  elif room > MinTreeFallback:
    let maxH = room - MinTreeFallback
    let minH = min(MinDetailsHeight, maxH)
    (true, minH, maxH, false)
  else:
    (false, 0'f32, 0'f32, false)

proc updateDetailsLayout(p: TestPanel) =
  if p.clamping: return
  p.clamping = true
  try:
    if not p.detailsOpen:
      p.details.visible = false
      p.splitter.visible = false
      return
    if p.root.height <= 0:
      p.details.visible = true
      p.splitter.visible = true
      p.details.height = round(p.desiredDetailsHeight)
      return
    let lim = p.detailsLimits()
    if not lim.show:
      p.details.visible = false
      p.splitter.visible = false
      return
    p.details.visible = true
    p.splitter.visible = true
    p.splitter.minSize = lim.minH
    let cap = if lim.feasible: lim.maxH else: lim.minH
    let target = clamp(round(p.desiredDetailsHeight), lim.minH, cap)
    p.details.height = target
  finally:
    p.clamping = false

proc layoutToolbar(p: TestPanel) =
  if p.layingOutBar: return
  var heightChanged = false
  p.layingOutBar = true
  try:
    let rootAvailW = max(p.root.width - p.root.padding.horizontal - p.bar.margins.horizontal, 0'f32)
    let barW = if p.root.width > 0: rootAvailW else: p.bar.width
    if barW <= 0: return
    let availW = max(barW - 2 * BarPadX, 0'f32)
    let btns = [p.runButton, p.runAllButton, p.rerunButton, p.stopButton, p.refreshButton]
    var x = BarPadX
    var y = BarPadY
    for b in btns:
      if x > BarPadX and x + b.width > BarPadX + availW:
        x = BarPadX
        y += BarBtnHeight + BarGapY
      b.setBounds(x, y, b.width, BarBtnHeight)
      x += b.width + BarGapX
    let remW = BarPadX + availW - (x + BarGapX)
    let wrap = p.summary.caption.len > 0 and remW < MinSummaryWidth
    if wrap:
      y += BarBtnHeight + BarGapY
      p.summary.setBounds(BarPadX, y, availW, BarSummaryHeight)
    else:
      p.summary.setBounds(x + BarGapX, y, max(0'f32, remW), BarBtnHeight)
    let newH = y + p.summary.height + BarPadY
    if p.bar.height != newH:
      p.bar.height = newH
      heightChanged = true
  finally:
    p.layingOutBar = false
  if heightChanged:
    p.updateDetailsLayout()

proc refreshStatus(p: TestPanel) =
  let hasOverride = p.discoveryStatus.len > 0
  let summaryText = if hasOverride: p.discoveryStatus else: p.normalSummary
  if p.summary.caption != summaryText:
    p.summary.caption = summaryText
    p.layoutToolbar()
  let prompt =
    if hasOverride: p.discoveryStatus
    elif p.normalSummary.len > 0: "No tests found. Add a file such as tests/texample.nim, then choose Refresh."
    else: DefaultEmptyPrompt
  if p.emptyLabel.caption != prompt:
    p.emptyLabel.caption = prompt
  let isEmpty = p.tree.items.count == 0
  if p.emptyLabel.visible != isEmpty:
    p.emptyLabel.visible = isEmpty
  if p.summary.hint != summaryText:
    p.summary.hint = summaryText

proc setDiscoveryStatus*(p: TestPanel, text: string) =
  ## Nonempty `text` overrides the toolbar summary and empty-tree prompt (e.g.
  ## scanning or discovery error). Empty `text` restores the normal values.
  p.discoveryStatus = text.strip()
  p.refreshStatus()

proc identify(p: TestPanel): tuple[id, failure: int] =
  ## What the focused row stands for.
  let n = p.tree.selected
  if n == nil: return (-1, -1)
  if n.tag >= 0: (n.tag, -1)
  else:
    let owner = if n.parent != nil: n.parent.tag else: -1
    (owner, -n.tag - 1)

proc selectedNodeId*(p: TestPanel): int = p.identify().id

proc showDetails*(p: TestPanel, t: TestTree) =
  ## The details pane for the focused row; collapses when empty.
  let (id, failure) = p.identify()
  p.detailId = id
  var text = ""
  if id >= 0 and id < t.nodes.len and t.nodes[id].alive:
    let n = t.nodes[id]
    if failure >= 0 and failure < n.failures.len:
      let f = n.failures[failure]
      text = (if f.file.len > 0: f.file & "(" & $f.line & ", " & $f.col & ")\n" else: "") & f.text
    else:
      text = t.detailText(id)
      if n.kind == nkFile and n.failures.len > 0:
        var extra: seq[string] = @[]
        for f in n.failures:
          let snippet = firstLine(f.text)
          if snippet.len > 0 and snippet notin text:
            let loc = if f.file.len > 0: f.file & "(" & $f.line & ", " & $f.col & "): " else: ""
            extra.add loc & f.text
        if extra.len > 0:
          text = (if text.strip().len > 0: extra.join("\n") & "\n\n" & text else: extra.join("\n"))
  let hasContent = text.strip().len > 0
  if not hasContent:
    text = ""
  if p.details.lines.text != text:
    p.details.text = text
  p.detailsOpen = hasContent
  p.updateDetailsLayout()

proc setRow(p: TestPanel, t: TestTree, id: int) =
  let row = p.nodes.getOrDefault(id)
  if row == nil: return
  let st = t.derivedState(id)
  row.text = t.label(id)
  let icon = stateIcon(st)
  if row.imageIndex != icon:
    row.imageIndex = icon
    row.selectedIndex = icon
  # the failed checks below it
  let failures = t.nodes[id].failures
  var rows = p.failRows.getOrDefault(id)
  if p.failData.getOrDefault(id) != failures or rows.len != failures.len:
    for r in rows: r.delete()
    rows = @[]
    for i, f in failures:
      let r = row.addChild(failureText(f))
      r.tag = -(i + 1)
      r.imageIndex = icError
      r.selectedIndex = icError
      rows.add r
    p.failRows[id] = rows
    p.failData[id] = failures
  # open a file at its first failure
  if t.nodes[id].kind == nkFile and st == tsFailed and id notin p.opened:
    p.opened.incl id
    row.expanded = true
    p.expanded.incl id

proc rebuild(p: TestPanel, t: TestTree) =
  ## Builds the rows again after nodes were added, removed or moved.
  let keepSelected = p.selectedId
  let keepFailure = p.selectedFailure
  p.nodes.clear()
  p.failRows.clear()
  p.failData.clear()
  p.tree.items.clear()
  proc add(p: TestPanel, t: TestTree, id: int, parent: TreeNode) =
    let row = p.tree.items.addChild(parent, t.nodes[id].name)
    row.tag = id
    p.nodes[id] = row
    for c in t.nodes[id].children: p.add(t, c, row)
  for f in t.files: p.add(t, f, nil)
  for id, row in p.nodes:
    p.setRow(t, id)
  for id in p.expanded:
    if id in p.nodes: p.nodes[id].expanded = true
  if keepSelected >= 0 and keepSelected in p.nodes:
    var sel = p.nodes[keepSelected]
    if keepFailure >= 0:
      let rows = p.failRows.getOrDefault(keepSelected)
      if keepFailure < rows.len: sel = rows[keepFailure]
    p.tree.selected = sel

proc sync*(p: TestPanel, t: var TestTree) =
  ## Brings the rows up to date with the model.
  p.syncing = true
  p.tree.beginUpdate()
  try:
    let structural = t.takeStructure()
    let changed = t.takeChanged()
    if structural:
      p.rebuild(t)
    else:
      for id in changed:
        if id >= 0 and id < t.nodes.len and t.nodes[id].alive: p.setRow(t, id)
    p.normalSummary = t.counts.summary & (if t.notice.len > 0: "  -  " & t.notice else: "")
    p.refreshStatus()
    p.showDetails(t)
  finally:
    p.tree.endUpdate()
    p.syncing = false

proc setBusy*(p: TestPanel, busy: bool, hasProject = true) =
  ## Only a pending scan or test run can be stopped from this panel.
  p.runButton.enabled = hasProject and not busy
  p.runAllButton.enabled = hasProject and not busy
  p.rerunButton.enabled = hasProject and not busy
  p.refreshButton.enabled = hasProject and not busy
  p.stopButton.enabled = busy

proc clear*(p: TestPanel) =
  p.nodes.clear()
  p.failRows.clear()
  p.failData.clear()
  p.expanded.clear()
  p.opened.clear()
  p.tree.items.clear()
  p.details.text = ""
  p.detailsOpen = false
  p.normalSummary = ""
  p.discoveryStatus = ""
  p.selectedId = -1
  p.selectedFailure = -1
  p.detailId = -1
  p.refreshStatus()
  p.updateDetailsLayout()

proc rowOf*(p: TestPanel, id: int, failure = -1): TreeNode =
  ## The row of node `id` (or of its failed check `failure`), nil when it has none.
  result = p.nodes.getOrDefault(id)
  if failure >= 0 and result != nil:
    let rows = p.failRows.getOrDefault(id)
    result = if failure < rows.len: rows[failure] else: nil

proc select*(p: TestPanel, id: int) =
  let row = p.nodes.getOrDefault(id)
  if row != nil: p.tree.selected = row

proc activate*(p: TestPanel, id, failure: int) =
  ## What a double click on that row does.
  if id >= 0 and p.onActivate != nil: p.onActivate(id, failure)

proc newTestPanel*(parent: Container, images: ImageList): TestPanel =
  result = TestPanel(selectedId: -1, selectedFailure: -1, detailId: -1,
                     desiredDetailsHeight: DefaultDetailsHeight)
  let p = result
  p.root = newPanel(parent)
  p.root.align = alClient
  p.root.borderStyle = pbNone
  p.bar = newPanel(p.root)
  p.bar.align = alTop
  p.bar.height = BarBtnHeight + 2 * BarPadY
  p.bar.borderStyle = pbNone
  p.bar.padding = spacing(BarPadX, BarPadY, BarPadX, BarPadY)
  var bx = BarPadX
  proc button(caption, hint: string, w: float32): Button =
    result = newButton(p.bar, caption, bx, BarPadY, w, BarBtnHeight)
    result.hint = hint
    bx += w + BarGapX
  p.runButton = button("Run", "Run the selected file, suite or test (else the file in the editor)", 56)
  p.runAllButton = button("Run All", "Run every test file of the project", 72)
  p.rerunButton = button("Rerun Failed", "Run the failed tests again", 100)
  p.stopButton = button("Stop", "Stop the tests", 56)
  p.refreshButton = button("Refresh", "Look for test files, suites and tests again", 72)
  p.stopButton.enabled = false
  p.summary = newLabel(p.bar, "", bx + BarGapX, BarPadY, 100, BarBtnHeight)
  p.summary.layout = vaCenter
  p.summary.autoSize = false
  p.runButton.onClick = proc(s: Control) =
    if p.onRun != nil: p.onRun(p.selectedNodeId())
  p.runAllButton.onClick = proc(s: Control) =
    if p.onRunAll != nil: p.onRunAll()
  p.rerunButton.onClick = proc(s: Control) =
    if p.onRerunFailed != nil: p.onRerunFailed()
  p.stopButton.onClick = proc(s: Control) =
    if p.onStop != nil: p.onStop()
  p.refreshButton.onClick = proc(s: Control) =
    if p.onRefresh != nil: p.onRefresh()

  # the details pane first and its splitter after it, before the alClient tree
  p.details = newMemo(p.root)
  p.details.align = alBottom
  p.details.height = DefaultDetailsHeight
  p.details.readOnly = true
  p.details.font = currentTheme().monoFont
  p.details.visible = false
  p.splitter = newSplitter(p.root, alBottom)
  p.splitter.minSize = MinDetailsHeight
  p.splitter.visible = false
  p.splitter.onMoved = proc(s: Control) =
    if p.clamping or not p.details.visible: return
    p.clamping = true
    try:
      let lim = p.detailsLimits()
      if not lim.show: return
      let clamped = clamp(round(p.details.height), lim.minH, lim.maxH)
      p.desiredDetailsHeight = clamped
      if p.details.height != clamped:
        p.details.height = clamped
    finally:
      p.clamping = false
  p.tree = newTreeView(p.root)
  p.tree.align = alClient
  p.tree.images = images
  p.tree.rowSelect = true
  p.tree.showLines = false
  p.emptyLabel = newLabel(p.tree, DefaultEmptyPrompt)
  p.emptyLabel.align = alClient
  p.emptyLabel.margins = spacing(12, 4, 12, 4)
  p.emptyLabel.alignment = taCenter
  p.emptyLabel.layout = vaCenter
  p.emptyLabel.wordWrap = true
  p.emptyLabel.autoSize = false
  p.emptyLabel.muted = true
  p.tree.onChange = proc(s: Control, n: TreeNode) =
    if p.syncing: return
    let (id, failure) = p.identify()
    p.selectedId = id
    p.selectedFailure = failure
    if p.onSelect != nil: p.onSelect()
  p.tree.onExpanded = proc(s: Control, n: TreeNode) =
    if not p.syncing and n != nil and n.tag >= 0: p.expanded.incl n.tag
  p.tree.onCollapsed = proc(s: Control, n: TreeNode) =
    if not p.syncing and n != nil and n.tag >= 0: p.expanded.excl n.tag
  p.tree.onDblClick = proc(s: Control) =
    let (id, failure) = p.identify()
    p.activate(id, failure)
  p.tree.onKeyDown = proc(s: Control, key: var Key, shift: ShiftState) =
    if key == keyEnter and shift == {}:
      let (id, failure) = p.identify()
      p.activate(id, failure)
      key = Key(0)
  p.bar.onResize = proc(s: Control) =
    p.layoutToolbar()
  p.root.onResize = proc(s: Control) =
    p.layoutToolbar()
    p.updateDetailsLayout()
  p.refreshStatus()
