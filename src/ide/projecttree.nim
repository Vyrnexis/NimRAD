## The Project Manager: a TreeView with the project as the root and its units
## below it (form units carry a window icon) for manifest projects, or a
## hierarchical directory tree of workspace folders and files for folder
## projects. Double click or Enter on a file calls `onOpenFile(relPath)` (or
## `onOpenUnit(unitName)` for manifest units); on a manifest project root node
## it calls `onOpenMain()`.

import std/[algorithm, options, os, sets, strutils, tables]
import nimvcl
import ./[project, folderproject, icons, fileio, treescroll]

type
  ProjectNodeKind* = enum
    pnRoot, pnDirectory, pnFile

  ProjectNode* = object
    kind*: ProjectNodeKind
    relativePath*: string
    unitName*: string

  WorkspaceTree = ref object of TreeView
    rootDetail: string

  ProjectTree* = ref object
    tree*: TreeView
    onOpenUnit*: proc(unitName: string)
    onOpenFile*: proc(relativePath: string)
    onOpenMain*: proc()
    nodes: seq[ProjectNode]       ## node.tag = index into this
    fileCount: int
    folderMode: bool
    rootDir: string
    mainRel: string               ## the file labelled `[main]` (folder projects)

proc newWorkspaceTree*(): TreeView =
  ## Project and object trees share pointer and keyboard disclosure.
  let tree = WorkspaceTree()
  tree.initTreeView()
  result = tree

method hasKeyboardHint(tree: WorkspaceTree): bool = true

method clippedHint(tree: WorkspaceTree, local: PointF, keyboard: bool): tuple[text: string, anchor: RectF] =
  result = (text: "", anchor: RectF())
  let node = if keyboard: tree.selected else: tree.nodeAt(local)
  if node == nil: return
  let label = tree.labelRect(node)
  result.anchor = tree.nodeRect(node).intersect(tree.viewport)
  if result.anchor.isEmpty: return
  if node.parent == nil and tree.rootDetail.len > 0:
    result.text = tree.rootDetail
  elif label.x < tree.viewport.x or label.right > tree.viewport.right:
    result.text = node.text

proc nodeInfo(t: ProjectTree, n: TreeNode): Option[ProjectNode] =
  if n != nil and n.tag >= 0 and n.tag < t.nodes.len:
    some(t.nodes[n.tag])
  else:
    none(ProjectNode)

proc activateSelection(t: ProjectTree, fromKeyboard: bool) =
  let n = t.tree.selected
  let infoOpt = t.nodeInfo(n)
  if infoOpt.isNone: return
  let info = infoOpt.get()
  case info.kind
  of pnRoot:
    if t.folderMode:
      # TreeView.doDblClick already toggles nodes with children; only toggle on Enter.
      if fromKeyboard and n.hasChildren:
        n.expanded = not n.expanded
    elif t.onOpenMain != nil:
      t.onOpenMain()
  of pnDirectory:
    if fromKeyboard and n.hasChildren:
      n.expanded = not n.expanded
  of pnFile:
    if t.folderMode and t.onOpenFile != nil and info.relativePath.len > 0:
      t.onOpenFile(info.relativePath)
    elif info.unitName.len > 0 and t.onOpenUnit != nil:
      t.onOpenUnit(info.unitName)

proc newProjectTree*(parent: Container, images: ImageList): ProjectTree =
  result = ProjectTree()
  let t = result
  t.tree = newWorkspaceTree()
  t.tree.parent = parent
  t.tree.align = alClient
  t.tree.images = images
  t.tree.readOnly = true
  t.tree.showLines = false
  t.tree.onDblClick = proc(sender: Control) = t.activateSelection(fromKeyboard = false)
  t.tree.onKeyDown = proc(sender: Control, key: var Key, shift: ShiftState) =
    if key == keyEnter and shift == {}:
      t.activateSelection(fromKeyboard = true)
      key = Key(0)

proc parentRelOf(rel: string): string =
  let slash = rel.rfind('/')
  if slash < 0: "" else: rel[0 ..< slash]

proc cmpFolderEntry(a, b: FolderEntry): int =
  let aDir = a.kind == fekDir
  let bDir = b.kind == fekDir
  if aDir != bDir:
    return (if aDir: -1 else: 1)
  # .git*, .vscode, ... after the names people look for
  let aDot = a.name.startsWith('.')
  if aDot != b.name.startsWith('.'):
    return (if aDot: 1 else: -1)
  result = cmpIgnoreCase(a.name, b.name)
  if result == 0:
    result = cmp(a.name, b.name)

proc findNodeByRelPath(t: ProjectTree, relPath: string): TreeNode =
  let target = normalizeRelPath(relPath)
  if target.len == 0: return nil
  let root = t.tree.items.top(0)
  if root == nil: return nil
  var stack: seq[TreeNode] = @[root]
  while stack.len > 0:
    let cur = stack.pop()
    let infoOpt = t.nodeInfo(cur)
    if infoOpt.isSome:
      let info = infoOpt.get()
      if info.kind in {pnDirectory, pnFile} and info.relativePath == target:
        return cur
    for child in cur.children:
      stack.add child
  nil

proc selectedNode*(t: ProjectTree): Option[ProjectNode] =
  ## Typed metadata for the currently selected node, or `none` when nothing is selected.
  t.nodeInfo(t.tree.selected)

proc selectedPath*(t: ProjectTree): string =
  ## Normalized workspace-relative path of the selected directory or file ("" for root/none).
  let infoOpt = t.selectedNode()
  if infoOpt.isSome:
    let info = infoOpt.get()
    if info.kind in {pnDirectory, pnFile}:
      return info.relativePath
  ""

proc collectExpandedDirs(t: ProjectTree): tuple[rootExpanded: bool, dirs: HashSet[string]] =
  result = (rootExpanded: true, dirs: initHashSet[string]())
  let root = t.tree.items.top(0)
  if root == nil: return
  result.rootExpanded = root.expanded
  var stack: seq[TreeNode] = @[root]
  while stack.len > 0:
    let cur = stack.pop()
    let infoOpt = t.nodeInfo(cur)
    if infoOpt.isSome and infoOpt.get().kind == pnDirectory and cur.expanded:
      result.dirs.incl infoOpt.get().relativePath
    for child in cur.children:
      stack.add child

proc addNodeInfo(t: ProjectTree, node: TreeNode, info: ProjectNode) =
  node.tag = t.nodes.len
  t.nodes.add info

proc revealSources(t: ProjectTree, p: Project) =
  ## Opens the folder that holds the code, so a freshly opened repository shows
  ## `.nim` files at once: the main file's, else `src`, else (when the root has
  ## no `.nim` file) that of the first one found.
  var dir = ""
  if p.hasMainFile(): dir = parentRelOf(normalizeRelPath(p.mainFile))
  elif t.findNodeByRelPath("src") != nil: dir = "src"
  else:
    for rel in p.folderIndex.nimFiles:
      if '/' notin rel: return
    if p.folderIndex.nimFiles.len > 0: dir = parentRelOf(p.folderIndex.nimFiles[0])
  var node = t.findNodeByRelPath(dir)
  while node != nil:
    node.expand()
    node = node.parent

proc fileLabel(name: string, isMain: bool): string =
  if isMain: name & " [main]" else: name

proc folderDetail(p: Project): string =
  if p.hasMainFile(): p.name & " (" & p.mainFile & ")" else: p.name

proc updateMain*(t: ProjectTree, p: Project) =
  ## Moves the `[main]` label of a folder tree to the main file `p` has now,
  ## without building the tree again.
  if not t.folderMode or p == nil: return
  WorkspaceTree(t.tree).rootDetail = folderDetail(p)
  let now = normalizeRelPath(p.mainFile)
  if now == t.mainRel: return
  for rel in [t.mainRel, now]:
    let node = t.findNodeByRelPath(rel)
    if node != nil: node.text = fileLabel(rel.extractFilename, rel == now)
  t.mainRel = now

proc rowKey(t: ProjectTree, n: TreeNode): string =
  let infoOpt = t.nodeInfo(n)
  if infoOpt.isSome: infoOpt.get().relativePath else: ""

proc refresh*(t: ProjectTree, p: Project) =
  ## Rebuilds the tree, preserving expanded directories, selection and the
  ## first visible row across refreshes of the same project.
  let keepOpt = t.selectedNode()
  let wasFolder = t.folderMode
  let prevRootDir = t.rootDir
  let sameProject = p != nil and p.isFolder() == wasFolder and prevRootDir == p.dir
  let sameFolder = sameProject and wasFolder
  let keyOf = proc(n: TreeNode): string = t.rowKey(n)
  let anchor = t.tree.scrollAnchor(keyOf)
  let expandedState = if sameFolder: t.collectExpandedDirs()
                      else: (rootExpanded: true, dirs: initHashSet[string]())

  t.tree.beginUpdate()
  t.tree.items.clear()
  t.nodes.setLen 0
  t.fileCount = 0
  t.folderMode = p != nil and p.isFolder()
  t.rootDir = if p != nil: p.dir else: ""

  if p != nil and p.isFolder():
    WorkspaceTree(t.tree).rootDetail = folderDetail(p)
    let root = t.tree.items.addChild(nil, p.name)
    root.imageIndex = icProject
    root.selectedIndex = icProject
    t.addNodeInfo(root, ProjectNode(kind: pnRoot, relativePath: "", unitName: ""))

    var byParent = initTable[string, seq[FolderEntry]]()
    for entry in p.folderIndex.entries:
      let normRel = normalizeRelPath(entry.relativePath)
      if normRel.len == 0: continue
      let clean = FolderEntry(
        relativePath: normRel,
        name: if entry.name.len > 0: entry.name else: normRel.extractFilename,
        kind: entry.kind,
        isSymlink: entry.isSymlink
      )
      byParent.mgetOrPut(parentRelOf(normRel), @[]).add clean

    for list in byParent.mvalues:
      list.sort(cmpFolderEntry)

    t.mainRel = normalizeRelPath(p.mainFile)
    var unitAt = initTable[string, int]()       # `findUnit` per file is quadratic
    for i, u in p.units: unitAt[u.name] = i
    var dirQueue: seq[tuple[rel: string, node: TreeNode]] = @[("", root)]
    var dirNodesToExpand: seq[TreeNode] = @[]
    var qi = 0
    while qi < dirQueue.len:
      let (parentRel, parentNode) = dirQueue[qi]
      inc qi
      if not byParent.hasKey(parentRel): continue
      for entry in byParent[parentRel]:
        if entry.kind == fekDir:
          let n = parentNode.addChild(entry.name)
          n.imageIndex = icOpen
          n.selectedIndex = icOpen
          t.addNodeInfo(n, ProjectNode(kind: pnDirectory, relativePath: entry.relativePath, unitName: ""))
          dirQueue.add (entry.relativePath, n)
          if sameFolder and entry.relativePath in expandedState.dirs:
            dirNodesToExpand.add n
        else:
          let label = fileLabel(entry.name, entry.relativePath == t.mainRel)
          let uIdx = unitAt.getOrDefault(entry.relativePath, -1)
          let isFormUnit = uIdx >= 0 and p.units[uIdx].isForm
          let unitName = if uIdx >= 0: p.units[uIdx].name else: ""
          let n = parentNode.addChild(label)
          n.imageIndex = if isFormUnit: icFormUnit else: icUnit
          n.selectedIndex = n.imageIndex
          t.addNodeInfo(n, ProjectNode(kind: pnFile, relativePath: entry.relativePath, unitName: unitName))
          inc t.fileCount

    if expandedState.rootExpanded:
      root.expand()
    for dn in dirNodesToExpand:
      dn.expand()
    if not sameFolder: t.revealSources(p)

    if sameFolder and keepOpt.isSome:
      let keep = keepOpt.get()
      case keep.kind
      of pnRoot:
        t.tree.selected = root
      of pnDirectory, pnFile:
        let found = t.findNodeByRelPath(keep.relativePath)
        if found != nil:
          t.tree.selected = found
  elif p != nil:
    let detail = p.name & " (" & p.mainFile & ")"
    WorkspaceTree(t.tree).rootDetail = detail
    let title = if p.mainFile == p.name & ".nim": p.name else: detail
    let root = t.tree.items.addChild(nil, title)
    root.imageIndex = icProject
    root.selectedIndex = icProject
    t.addNodeInfo(root, ProjectNode(kind: pnRoot, relativePath: "", unitName: ""))
    let keepName = if keepOpt.isSome and keepOpt.get().kind == pnFile: keepOpt.get().unitName else: ""
    for u in p.units:
      let label = if u.isForm: u.name & " (" & u.formType & ")" else: u.name
      let n = root.addChild(label)
      n.imageIndex = if u.isForm: icFormUnit else: icUnit
      n.selectedIndex = n.imageIndex
      t.addNodeInfo(n, ProjectNode(kind: pnFile, relativePath: u.nimPath, unitName: u.name))
      if u.name == keepName: t.tree.selected = n
      inc t.fileCount
    root.expand()

  t.tree.endUpdate()
  if sameProject: t.tree.restoreScroll(anchor, keyOf)

proc unitOfNode(t: ProjectTree, n: TreeNode): string =
  let infoOpt = t.nodeInfo(n)
  if infoOpt.isSome and infoOpt.get().kind == pnFile:
    infoOpt.get().unitName
  else:
    ""

proc nodeOf*(t: ProjectTree, name: string): TreeNode =
  ## The node of unit `name` (nil when there is none). Searches nested nodes recursively.
  let root = t.tree.items.top(0)
  if root == nil: return nil
  var stack: seq[TreeNode] = @[root]
  while stack.len > 0:
    let cur = stack.pop()
    if t.unitOfNode(cur) == name: return cur
    for child in cur.children:
      stack.add child
  nil

proc selectedUnit*(t: ProjectTree): string = t.unitOfNode(t.tree.selected)

proc selectUnit*(t: ProjectTree, name: string) =
  ## Selects the node of `name` (no `onOpenUnit`).
  let n = t.nodeOf(name)
  if n != nil: t.tree.selected = n

proc selectPath*(t: ProjectTree, relativePath: string) =
  ## Selects the directory or file node matching `relativePath` (no `onOpenFile`).
  let n = t.findNodeByRelPath(relativePath)
  if n != nil: t.tree.selected = n

proc revealPath*(t: ProjectTree, relativePath: string) =
  ## `selectPath`, with the folders above it unfolded.
  t.selectPath(relativePath)
  var n = t.findNodeByRelPath(relativePath)
  while n != nil and n.parent != nil:
    n = n.parent
    n.expand()

proc pathMoved*(t: ProjectTree, oldRel, newRel: string) =
  ## Before `refresh` after a rename: unfolded folders and the selection are
  ## remembered by path, so the nodes take the new one.
  for info in t.nodes.mitems:
    info.relativePath = movedPath(info.relativePath, oldRel, newRel)

proc unitCount*(t: ProjectTree): int = t.fileCount

