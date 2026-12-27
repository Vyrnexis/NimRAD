## The Git Changes dock panel: displays Staged (HEAD vs Index), Unstaged
## (Index vs Disk), and Unsaved (Disk vs Editor) groups with live counts,
## multi-selection, explicit-disk staging/unstaging, and side-by-side diffs.
##
## No destructive actions (checkout, restore, reset --hard, discard, delete)
## exist anywhere in this panel.

import std/[sets, strutils]
import nimvcl
import ./[gitchanges, icons, treescroll]

const
  GroupTagBase = -10  ## group header tags: GroupTagBase - ord(group)

type
  EntryKey* = tuple[repo: string, group: GitChangeGroup, orig, path, abs: string]
    ## Identity of a row across refreshes: exact original and destination
    ## paths, never the display text (a rename `a -> b` differs from a file
    ## literally named "a -> b"). `abs` only disambiguates rows outside a repo.

  GitChangesPanel* = ref object
    root*: Panel
    toolbar*: Panel
    refreshButton*: Button
    stageButton*: Button
    unstageButton*: Button
    diffButton*: Button
    summaryBar*: Panel
    summaryLabel*: Label
    noticeBar*: Panel
    noticeLabel*: Label
    noticeText*: string
    noticeIsWarning*: bool
    tree*: TreeView
    menu*: PopupMenu
    stagedNode*, unstagedNode*, unsavedNode*: TreeNode
    snapshot*: GitStatusSnapshot
    entriesRepoRoot*: string          ## repository root `entries` were built from
    hasSnapshot*: bool
    refreshing*: bool
    opsInFlight*: int
    pendingStagePaths*: HashSet[string]
    pendingUnstagePaths*: HashSet[string]
    entries*: seq[GitChangeEntry]     ## flat entries backing `tree` (`node.tag = index`)
    onRefresh*: proc()
    onStage*: proc(entries: seq[GitChangeEntry])
    onUnstage*: proc(entries: seq[GitChangeEntry])
    onDiff*: proc(entry: GitChangeEntry)
    onOpenFile*: proc(entry: GitChangeEntry)
    collapsed: HashSet[GitChangeGroup]

func groupOfTag(tag: int): tuple[ok: bool, group: GitChangeGroup] =
  let idx = GroupTagBase - tag
  if idx >= ord(low(GitChangeGroup)) and idx <= ord(high(GitChangeGroup)):
    (true, GitChangeGroup(idx))
  else:
    (false, gcgStaged)

func groupCaption(group: GitChangeGroup, count: int): string =
  case group
  of gcgStaged: "Staged (" & $count & ")  -  HEAD vs Index"
  of gcgUnstaged: "Unstaged (" & $count & ")  -  Index vs Disk"
  of gcgUnsaved: "Unsaved (" & $count & ")  -  Disk vs Editor"

func entryLabel*(e: GitChangeEntry): string =
  result = "[" & e.statusCode & "] " & e.displayPath
  if e.kind == gckConflict:
    result.add "  (conflict)"
  if e.group != gcgUnsaved and e.hasUnsaved:
    result.add "  (unsaved edits in editor)"

func entryIcon(e: GitChangeEntry): int =
  case e.kind
  of gckAdded: icAdd
  of gckDeleted: icRemove
  of gckConflict: icError
  of gckUnsaved: icWarning
  of gckUntracked: icHint
  of gckRenamed, gckCopied: icToggle
  else:
    if e.group == gcgStaged: icSuccess else: icUnit

func groupIcon(group: GitChangeGroup): int =
  case group
  of gcgStaged: icSuccess
  of gcgUnstaged: icInfo
  of gcgUnsaved: icWarning

proc entryIndexOf*(p: GitChangesPanel, n: TreeNode): int =
  if n != nil and n.tag >= 0 and n.tag < p.entries.len: n.tag else: -1

proc selectedEntries*(p: GitChangesPanel): seq[GitChangeEntry] =
  ## All currently selected file entries (excluding group headers), in tree order.
  ## A focused row that is not selected (Ctrl+click deselected it) does not count.
  var seen = initHashSet[int]()
  for n in p.tree.selectedNodes:
    let idx = p.entryIndexOf(n)
    if idx >= 0 and idx notin seen:
      seen.incl idx
      result.add p.entries[idx]

proc primaryEntry*(p: GitChangesPanel): tuple[ok: bool, entry: GitChangeEntry] =
  ## Focused entry if it is a file row, else the first selected file row.
  let fIdx = p.entryIndexOf(p.tree.selected)
  if fIdx >= 0:
    return (true, p.entries[fIdx])
  let sel = p.selectedEntries()
  if sel.len > 0:
    return (true, sel[0])
  (false, GitChangeEntry())

proc selectedForGroup*(p: GitChangesPanel, group: GitChangeGroup): seq[GitChangeEntry] =
  for e in p.selectedEntries():
    if e.group == group:
      result.add e

proc isEntryPendingStage(p: GitChangesPanel, e: GitChangeEntry): bool =
  e.repoPath.len > 0 and e.repoPath in p.pendingStagePaths

proc isEntryPendingUnstage(p: GitChangesPanel, e: GitChangeEntry): bool =
  var hasPath = false
  if e.repoPath.len > 0:
    hasPath = true
    if e.repoPath notin p.pendingUnstagePaths: return false
  if e.origPath.len > 0:
    hasPath = true
    if e.origPath notin p.pendingUnstagePaths: return false
  hasPath

proc hasStageableSelection(p: GitChangesPanel): bool =
  for e in p.selectedEntries():
    if e.group == gcgUnstaged and e.repoPath.len > 0 and not p.isEntryPendingStage(e):
      return true
  false

proc hasUnstageableSelection(p: GitChangesPanel): bool =
  for e in p.selectedEntries():
    if e.group == gcgStaged and (e.repoPath.len > 0 or e.origPath.len > 0) and
       not p.isEntryPendingUnstage(e):
      return true
  false

proc syncButtons*(p: GitChangesPanel) =
  let ready = p.hasSnapshot and p.snapshot.state == grsReady
  p.refreshButton.enabled = p.onRefresh != nil
  p.stageButton.enabled = ready and p.hasStageableSelection() and p.onStage != nil
  p.unstageButton.enabled = ready and p.hasUnstageableSelection() and p.onUnstage != nil
  p.diffButton.enabled = p.primaryEntry().ok and p.onDiff != nil

proc setNotice*(p: GitChangesPanel, text: string, isWarning = false) =
  ## Displays an explicit status or warning banner (e.g. when staging an on-disk
  ## copy while an open editor holds unsaved changes).
  p.noticeText = text
  p.noticeIsWarning = isWarning
  if text.len == 0:
    p.noticeLabel.caption = ""
    p.noticeBar.visible = false
  else:
    p.noticeLabel.caption = if isWarning and not text.startsWith("Warning:"):
                              "Warning: " & text
                            else: text
    p.noticeBar.visible = true

proc clearNotice*(p: GitChangesPanel) =
  p.setNotice("", isWarning = false)

proc buildSummaryText(snap: GitStatusSnapshot): string =
  let counts = "Staged: " & $snap.staged.len &
               "  |  Unstaged: " & $snap.unstaged.len &
               "  |  Unsaved: " & $snap.unsaved.len
  case snap.state
  of grsReady:
    var headPart =
      if snap.hasHead:
        if snap.branch.len > 0: "Branch: " & snap.branch else: "Git repo"
      else:
        "Initial commit (unborn HEAD" &
          (if snap.branch.len > 0: " on " & snap.branch else: "") & ")"
    if snap.staged.len == 0 and snap.unstaged.len == 0 and snap.unsaved.len == 0:
      headPart & "  -  Working tree clean"
    else:
      headPart & "  -  " & counts
  of grsNoGit:
    "Git not found on PATH (showing unsaved editor changes only)  -  Unsaved: " & $snap.unsaved.len
  of grsNotARepo:
    "Outside a Git repository (showing unsaved editor changes only)  -  Unsaved: " & $snap.unsaved.len
  of grsError:
    let msg = if snap.error.len > 0: snap.error else: "Git status unavailable"
    msg & "  -  Unsaved: " & $snap.unsaved.len

proc buildSummaryCaption(p: GitChangesPanel): string =
  let opSuffix =
    if p.opsInFlight > 0:
      if p.pendingStagePaths.len > 0 and p.pendingUnstagePaths.len > 0:
        "  -  Updating index..."
      elif p.pendingUnstagePaths.len > 0:
        "  -  Unstaging..."
      else:
        "  -  Staging..."
    elif p.refreshing:
      "  (Updating...)"
    else:
      ""

  if not p.hasSnapshot:
    if p.refreshing:
      return "Updating Git status...  -  Unsaved: " & $p.snapshot.unsaved.len
    if p.snapshot.unsaved.len > 0:
      return "Git Changes  -  Unsaved: " & $p.snapshot.unsaved.len
    return "Git Changes"

  buildSummaryText(p.snapshot) & opSuffix

proc nodeFor*(p: GitChangesPanel, group: GitChangeGroup, displayPath: string): TreeNode =
  ## Finds the TreeNode for `(group, displayPath)` (matching either `displayPath`
  ## or `repoPath`), or nil if not present.
  let root =
    case group
    of gcgStaged: p.stagedNode
    of gcgUnstaged: p.unstagedNode
    of gcgUnsaved: p.unsavedNode
  if root == nil: return nil
  for n in root.children:
    let idx = p.entryIndexOf(n)
    if idx >= 0:
      let e = p.entries[idx]
      if e.displayPath == displayPath or (e.repoPath.len > 0 and e.repoPath == displayPath):
        return n
  nil

proc selectEntry*(p: GitChangesPanel, group: GitChangeGroup, displayPath: string): bool {.discardable.} =
  ## Selects the single entry matching `(group, displayPath)`.
  let n = p.nodeFor(group, displayPath)
  if n == nil: return false
  p.tree.selected = n
  p.syncButtons()
  true

proc selectEntries*(p: GitChangesPanel, targets: openArray[(GitChangeGroup, string)]): int {.discardable.} =
  ## Replaces the tree selection with all matching `(group, displayPath)` nodes.
  p.tree.clearSelection()
  var firstNode: TreeNode = nil
  for (grp, path) in targets:
    let n = p.nodeFor(grp, path)
    if n != nil:
      if firstNode == nil:
        firstNode = n
        p.tree.selected = n
      else:
        p.tree.setSelected(n, true)
      inc result
  p.syncButtons()

func entryKey*(repoRoot: string, e: GitChangeEntry): EntryKey =
  (repoRoot, e.group, e.origPath, e.repoPath, if e.repoPath.len == 0: e.absPath else: "")

proc rowKey(p: GitChangesPanel, n: TreeNode): string =
  let idx = p.entryIndexOf(n)
  if idx >= 0: $entryKey(p.entriesRepoRoot, p.entries[idx])
  else: $n.tag                        # group header

proc rebuildTree(p: GitChangesPanel) =
  ## Rebuilds tree nodes from `p.snapshot` while preserving group collapse state,
  ## the first visible row and matching selected rows.
  for n in p.tree.items.topNodes:
    let g = groupOfTag(n.tag)
    if g.ok:
      if n.expanded: p.collapsed.excl g.group
      else: p.collapsed.incl g.group

  var keepSel = initHashSet[EntryKey]()
  for e in p.selectedEntries():
    keepSel.incl entryKey(p.entriesRepoRoot, e)
  var focusKey: EntryKey
  let hadFocus = p.primaryEntry().ok
  if hadFocus: focusKey = entryKey(p.entriesRepoRoot, p.primaryEntry().entry)
  let keyOf = proc(n: TreeNode): string = p.rowKey(n)
  let anchor = p.tree.scrollAnchor(keyOf)

  p.entriesRepoRoot = p.snapshot.repoRoot
  p.entries.setLen(0)
  p.stagedNode = nil
  p.unstagedNode = nil
  p.unsavedNode = nil

  p.tree.beginUpdate()
  try:
    p.tree.items.clear()

    proc addGroup(group: GitChangeGroup, items: seq[GitChangeEntry]): TreeNode =
      let root = p.tree.items.addChild(nil, groupCaption(group, items.len))
      root.tag = GroupTagBase - ord(group)
      root.imageIndex = groupIcon(group)
      root.selectedIndex = root.imageIndex
      for e in items:
        let idx = p.entries.len
        p.entries.add e
        let n = root.addChild(entryLabel(e))
        n.tag = idx
        n.imageIndex = entryIcon(e)
        n.selectedIndex = n.imageIndex
      if group notin p.collapsed:
        root.expand()
      root

    p.stagedNode = addGroup(gcgStaged, p.snapshot.staged)
    p.unstagedNode = addGroup(gcgUnstaged, p.snapshot.unstaged)
    p.unsavedNode = addGroup(gcgUnsaved, p.snapshot.unsaved)
  finally:
    p.tree.endUpdate()

  if keepSel.len > 0:
    var matched: seq[TreeNode]
    var focus: TreeNode = nil
    for root in [p.stagedNode, p.unstagedNode, p.unsavedNode]:
      if root == nil: continue
      for n in root.children:
        let idx = p.entryIndexOf(n)
        if idx < 0: continue
        let k = entryKey(p.entriesRepoRoot, p.entries[idx])
        if k in keepSel:
          matched.add n
          if hadFocus and k == focusKey: focus = n
    if matched.len > 0:
      p.tree.clearSelection()
      p.tree.selected = (if focus != nil: focus else: matched[0])
      for n in matched:
        p.tree.setSelected(n, true)
    p.syncButtons()
  p.tree.restoreScroll(anchor, keyOf)

proc setSnapshot*(p: GitChangesPanel, snap: GitStatusSnapshot, keepNotice = false) =
  ## Replaces the displayed snapshot while preserving group expand/collapse state
  ## and matching selected rows.
  p.hasSnapshot = true
  p.snapshot = snap
  p.rebuildTree()
  p.summaryLabel.caption = p.buildSummaryCaption()
  if not keepNotice:
    p.clearNotice()
  p.syncButtons()

proc updateUnsavedOnly*(p: GitChangesPanel, baseDir: string,
                        unsavedBuffers: openArray[UnsavedBuffer]) =
  ## Updates only the in-memory unsaved buffer group and `hasUnsaved` markers
  ## without touching `hasSnapshot` or active notices.
  mergeUnsaved(p.snapshot, baseDir, unsavedBuffers)
  p.rebuildTree()
  p.summaryLabel.caption = p.buildSummaryCaption()
  p.syncButtons()

proc setBusyState*(p: GitChangesPanel, refreshing: bool,
                   pendingStagePaths: HashSet[string],
                   pendingUnstagePaths: HashSet[string],
                   opsInFlight: int) =
  ## Updates live refreshing / staging / unstaging indicators and button states.
  p.refreshing = refreshing
  p.pendingStagePaths = pendingStagePaths
  p.pendingUnstagePaths = pendingUnstagePaths
  p.opsInFlight = opsInFlight
  p.summaryLabel.caption = p.buildSummaryCaption()
  p.syncButtons()

proc resetPanel*(p: GitChangesPanel) =
  ## Clears project-specific Git state, busy indicators, and notices.
  p.hasSnapshot = false
  p.refreshing = false
  p.opsInFlight = 0
  p.pendingStagePaths.clear()
  p.pendingUnstagePaths.clear()
  p.snapshot = GitStatusSnapshot()
  p.entries.setLen(0)
  p.stagedNode = nil
  p.unstagedNode = nil
  p.unsavedNode = nil
  p.tree.beginUpdate()
  try:
    p.tree.items.clear()
  finally:
    p.tree.endUpdate()
  p.summaryLabel.caption = p.buildSummaryCaption()
  p.clearNotice()
  p.syncButtons()

proc newGitChangesPanel*(parent: Container, images: ImageList): GitChangesPanel =
  result = GitChangesPanel()
  let p = result

  p.root = newPanel(parent)
  p.root.align = alClient
  p.root.borderStyle = pbNone

  p.toolbar = newPanel(p.root)
  p.toolbar.align = alTop
  p.toolbar.height = 34
  p.toolbar.borderStyle = pbNone

  p.refreshButton = newButton(p.toolbar, "Refresh", 6, 4, 80, 26)
  p.refreshButton.hint = "Refresh Git status and unsaved editor buffers"
  p.refreshButton.onClick = proc(s: Control) =
    if p.onRefresh != nil: p.onRefresh()

  p.stageButton = newButton(p.toolbar, "Stage Selected", 92, 4, 118, 26)
  p.stageButton.hint = "Stage selected unstaged files from disk (never saves open editors)"
  p.stageButton.onClick = proc(s: Control) =
    if p.onStage != nil: p.onStage(p.selectedEntries())

  p.unstageButton = newButton(p.toolbar, "Unstage Selected", 216, 4, 130, 26)
  p.unstageButton.hint = "Unstage selected staged files from the index (keeps disk files intact)"
  p.unstageButton.onClick = proc(s: Control) =
    if p.onUnstage != nil: p.onUnstage(p.selectedEntries())

  p.diffButton = newButton(p.toolbar, "Compare Diff", 352, 4, 110, 26)
  p.diffButton.hint = "Open side-by-side diff (HEAD vs Index, Index vs Disk, or Disk vs Editor)"
  p.diffButton.onClick = proc(s: Control) =
    let prim = p.primaryEntry()
    if prim.ok and p.onDiff != nil: p.onDiff(prim.entry)

  p.summaryBar = newPanel(p.root)
  p.summaryBar.align = alTop
  p.summaryBar.height = 24
  p.summaryBar.borderStyle = pbNone
  p.summaryBar.padding = spacing(8, 2, 8, 2)
  p.summaryLabel = newLabel(p.summaryBar, "Git Changes", 0, 0, 600)
  p.summaryLabel.align = alClient
  p.summaryLabel.muted = true

  p.noticeBar = newPanel(p.root)
  p.noticeBar.align = alTop
  p.noticeBar.height = 26
  p.noticeBar.borderStyle = pbNone
  p.noticeBar.padding = spacing(8, 2, 8, 2)
  p.noticeBar.visible = false
  p.noticeLabel = newLabel(p.noticeBar, "", 0, 0, 600)
  p.noticeLabel.align = alClient

  p.tree = newTreeView(p.root)
  p.tree.align = alClient
  p.tree.images = images
  p.tree.readOnly = true
  p.tree.showLines = false
  p.tree.rowSelect = true
  p.tree.multiSelect = true

  let openDiff = proc() =
    let prim = p.primaryEntry()
    if prim.ok and p.onDiff != nil:
      p.onDiff(prim.entry)

  p.tree.onChange = proc(sender: Control, node: TreeNode) =
    p.syncButtons()

  p.tree.onDblClick = proc(sender: Control) =
    openDiff()

  p.tree.onKeyDown = proc(sender: Control, key: var Key, shift: ShiftState) =
    if key == keyEnter and shift == {}:
      openDiff()
      key = Key(0)

  let pm = newPopupMenu(p.tree)
  p.menu = pm
  let diffItem = pm.addItem("&Compare Diff", proc(m: MenuItem) = openDiff())
  let openItem = pm.addItem("&Open File", proc(m: MenuItem) =
    let prim = p.primaryEntry()
    if prim.ok and p.onOpenFile != nil: p.onOpenFile(prim.entry))
  pm.addSeparator()
  let stageItem = pm.addItem("&Stage Selected (from Disk)", proc(m: MenuItem) =
    if p.onStage != nil: p.onStage(p.selectedEntries()))
  let unstageItem = pm.addItem("&Unstage Selected", proc(m: MenuItem) =
    if p.onUnstage != nil: p.onUnstage(p.selectedEntries()))
  pm.addSeparator()
  let refreshItem = pm.addItem("&Refresh", proc(m: MenuItem) =
    if p.onRefresh != nil: p.onRefresh())

  pm.onPopup = proc(m: PopupMenu) =
    let prim = p.primaryEntry()
    let ready = p.hasSnapshot and p.snapshot.state == grsReady
    diffItem.enabled = prim.ok and p.onDiff != nil
    openItem.enabled = prim.ok and p.onOpenFile != nil and prim.entry.kind != gckDeleted
    stageItem.enabled = ready and p.hasStageableSelection() and p.onStage != nil
    unstageItem.enabled = ready and p.hasUnstageableSelection() and p.onUnstage != nil
    refreshItem.enabled = p.onRefresh != nil

  p.tree.popupMenu = pm
  p.syncButtons()
