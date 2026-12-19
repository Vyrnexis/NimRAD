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

type
  TestPanel* = ref object
    root*: Panel
    tree*: TreeView
    details*: Memo
    summary*: Label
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

proc stateIcon(s: TestState): int =
  case s
  of tsPassed: icSuccess
  of tsFailed: icError
  of tsSkipped: icHint
  of tsRunning: icRun
  of tsQueued, tsNotRun: icInfo

proc firstLine(s: string): string =
  let i = s.find('\n')
  if i < 0: s.strip else: s[0 ..< i].strip

proc failureText(f: TestFailure): string =
  let at = if f.file.len > 0: f.file.extractFilename & ":" & $f.line & "  " else: ""
  at & firstLine(f.text)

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
  ## The details pane for the focused row.
  let (id, failure) = p.identify()
  p.detailId = id
  var text = ""
  if id >= 0 and id < t.nodes.len and t.nodes[id].alive:
    if failure >= 0 and failure < t.nodes[id].failures.len:
      let f = t.nodes[id].failures[failure]
      text = (if f.file.len > 0: f.file & "(" & $f.line & ", " & $f.col & ")\n" else: "") & f.text
    else:
      text = t.detailText(id)
  if p.details.lines.text != text: p.details.text = text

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
    p.summary.caption = t.counts.summary & (if t.notice.len > 0: "  -  " & t.notice else: "")
    p.showDetails(t)
  finally:
    p.tree.endUpdate()
    p.syncing = false

proc setBusy*(p: TestPanel, busy: bool, hasProject = true) =
  ## While tests (or a build) run, only Stop is available.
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
  p.summary.caption = ""
  p.selectedId = -1
  p.selectedFailure = -1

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
  result = TestPanel(selectedId: -1, selectedFailure: -1, detailId: -1)
  let p = result
  p.root = newPanel(parent)
  p.root.align = alClient
  p.root.borderStyle = pbNone
  let bar = newPanel(p.root)
  bar.align = alTop
  bar.height = 30
  bar.borderStyle = pbNone
  bar.padding = spacing(4, 2, 4, 2)
  proc button(caption, hint: string, w: float32): Button =
    result = newButton(bar, caption, 0, 0, w, 26)
    result.align = alLeft
    result.margins = spacing(0, 0, 4, 0)
    result.hint = hint
  p.runButton = button("Run", "Run the selected file, suite or test (else the file in the editor)", 56)
  p.runAllButton = button("Run All", "Run every test file of the project", 72)
  p.rerunButton = button("Rerun Failed", "Run the failed tests again", 100)
  p.stopButton = button("Stop", "Stop the tests", 56)
  p.refreshButton = button("Refresh", "Look for test files, suites and tests again", 72)
  p.stopButton.enabled = false
  p.summary = newLabel(bar, "")
  p.summary.align = alClient
  p.summary.margins = spacing(8, 4, 0, 0)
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
  p.details.height = 110
  p.details.readOnly = true
  p.details.font = currentTheme().monoFont
  newSplitter(p.root, alBottom)
  p.tree = newTreeView(p.root)
  p.tree.align = alClient
  p.tree.images = images
  p.tree.rowSelect = true
  p.tree.showLines = false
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
