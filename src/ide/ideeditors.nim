## The editors of the window: tabs, the Object TreeView, the state of the
## actions, `sync`, and the Edit and Search commands that go to the active
## editor. `flush` (the idle hook) only refreshes what an editor reported.

import nimvcl
import nimvcl/controls/inspector
import std/[os, strutils, algorithm, times, tables, sets, monotimes, sequtils, math, unicode, options]
import nimvcl/dsl/[props, props_std, nfmsyntax]
import ./[bookmarks, project, folderproject, builder, ideconfig, icons, actions, palette,
          projecttree, messagespanel, uniteditor, ideform, codeinsight, codepicker,
          lspcmds, osshell, formatter, formatjob, navhistory, colorswatch, occurrences, gitdiff,
          recentfiles, breadcrumbs, fuzzy, formfile, filewatch, recoverycmds, changebatch]
from ./terminalpanel import isRunning
from ./fileio import writeFileAtomicNew, canonicalPath, relPosix
from ./fastsyms import FileSyms
from ./findinfiles import readSource
from ./gitchangespanel import resetPanel
from ./gitchangesworker import resetGitChangesWorker
from ./quickopen import QuickOpenItem, QuickOpenKind
from ./lspclient import lspReady
from ./nimsuggest import stopSuggest
from ./toolchain import toolchainWarming
from ./testworker import cancelDiscovery


# object tree -----------------------------------------------------------

proc classNameOfComp*(c: Component): string =
  let ci = classOf(Obj(c))
  if ci != nil: ci.name else: "?"

proc syncTreeSelection*(ide: IdeForm): bool {.discardable.} =
  ## Selects the Object TreeView node of the active form's selected component.
  ## Returns false when the selected component is not in the cached tree yet.
  let ed = ide.activeEditor
  if ed != nil and ed.isForm:
    let sel = ed.selection
    if sel.len > 0:
      let i = ide.treeComps.find(sel[0])
      if i >= 0 and i < ide.treeNodes.len:
        if ide.objTree.selected != ide.treeNodes[i]:
          ide.syncingTree = true
          ide.objTree.selected = ide.treeNodes[i]
          ide.syncingTree = false
        return true
      return false
  true

proc refreshTree*(ide: IdeForm) =
  ## Rebuilds the Object TreeView when the form's components changed, and
  ## selects the node of the selected component.
  let ed = ide.activeEditor
  var flat: seq[(Component, int)]
  # the structure tree shows nothing while the text view is shown: the form it
  # would edit is about to be replaced by the text
  if ed != nil and ed.isForm and not ed.textViewVisible: flat = ed.componentTree
  # the generation of the design: after a reload or rebase the components are
  # new objects (the old ones are freed) even when names and classes match
  var sig = if ed != nil and ed.isForm: $ed.designGen & "|" else: ""
  for (c, d) in flat: sig.add $d & ":" & c.name & ":" & classNameOfComp(c) & ";"
  if sig != ide.treeSig:
    ide.treeSig = sig
    # what the user collapsed, and where the tree was scrolled, survive a rebuild of the
    # same form's tree (by component name)
    let sameForm = ide.treeOwner == ed
    ide.treeOwner = ed
    var collapsed: seq[string]
    let scrollY = if sameForm: ide.objTree.scrollPosY else: 0.0
    if sameForm:
      for i, n in ide.treeNodes:
        if n.hasChildren and not n.expanded and i < ide.treeComps.len:
          collapsed.add ide.treeComps[i].name
    ide.syncingTree = true
    ide.objTree.beginUpdate()
    ide.objTree.items.clear()
    ide.treeComps.setLen 0
    ide.treeNodes.setLen 0
    var stack: seq[TreeNode]
    for (c, depth) in flat:
      let cls = classNameOfComp(c)
      let text = c.name & ": " & cls
      var n: TreeNode
      if depth <= 0 or stack.len == 0:
        n = ide.objTree.items.addChild(nil, text)
        stack = @[n]
      else:
        while stack.len > depth: stack.setLen stack.len - 1
        n = stack[^1].addChild(text)
        stack.add n
      n.tag = ide.treeComps.len
      n.imageIndex = ide.palIndex.iconOf(cls)
      n.selectedIndex = n.imageIndex
      ide.treeComps.add c
      ide.treeNodes.add n
    ide.objTree.expandAll()
    if collapsed.len > 0:
      for i, n in ide.treeNodes:
        if n.hasChildren and ide.treeComps[i].name in collapsed: n.collapse()
    ide.objTree.endUpdate()
    if scrollY > 0: ide.objTree.scrollTo(ide.objTree.scrollPosX, scrollY)
    ide.syncingTree = false
  ide.syncTreeSelection()

# editing ---------------------------------------------------------------

proc routeToDesigner*(ide: IdeForm): bool =
  let ed = ide.activeEditor
  ed != nil and ed.isForm and ed.hasDesigner and ed.designerVisible

proc dismissPopups*() =
  ## Closes the parameter hint and the completion list: they belong to the code
  ## view that is being left (another tab, the designer, a closed editor).
  hideTip()
  closePicker()

let editorDefaults = defaultBindings()

proc editUndo*(ide: IdeForm) =
  let ed = ide.activeEditor
  if ide.routeToDesigner and not ide.diskStepReady(false): discard ed.designer.undo()
  else: ide.stepHistory(ed, redo = false)

proc editRedo*(ide: IdeForm) =
  let ed = ide.activeEditor
  if ide.routeToDesigner and not ide.diskStepReady(true): discard ed.designer.redo()
  else: ide.stepHistory(ed, redo = true)

proc editCut*(ide: IdeForm) =
  let ed = ide.activeEditor
  if ed == nil: return
  if ide.routeToDesigner: ed.cutSelection() else: ed.activeCode.cutToClipboard()

proc editCopy*(ide: IdeForm) =
  let ed = ide.activeEditor
  if ed == nil: return
  if ide.routeToDesigner: ed.copySelection()
  elif ed.markdownPreviewVisible: ed.previewView.copyToClipboard()
  else: ed.activeCode.copyToClipboard()

proc editPaste*(ide: IdeForm) =
  let ed = ide.activeEditor
  if ed == nil: return
  if ide.routeToDesigner: ed.paste() else: ed.activeCode.pasteFromClipboard()

proc pasteText*(ide: IdeForm, text: string) =
  ## Pastes `text` where Paste would, without touching the system clipboard
  ## (one undo step), and gives the keyboard focus back to that editor.
  let ed = ide.activeEditor
  if ed == nil or text.len == 0: return
  if ide.routeToDesigner:
    ed.pasteText(text)
    ed.focusDesigner()
  else:
    ed.activeCode.pasteText(text)
    ed.activeCode.setFocus()

proc editDelete*(ide: IdeForm) =
  let ed = ide.activeEditor
  if ed == nil: return
  if ide.routeToDesigner: ed.deleteSelection()
  else: ed.activeCode.deleteSelection()

proc editSelectAll*(ide: IdeForm) =
  let ed = ide.activeEditor
  if ed == nil: return
  if ide.routeToDesigner and ed.designedForm != nil:
    var all: seq[Control]
    for c in ed.designedForm.children: all.add c
    if all.len > 0: ed.designer.select(all)
  elif ed.markdownPreviewVisible: ed.previewView.selectAll()
  else: ed.activeCode.selectAll()

proc editorFilePath*(ide: IdeForm, ed: UnitEditor): string

proc designCrumb(ide: IdeForm, ed: UnitEditor): string =
  ## `unit.nif › Form1 › Button1`: the trail shown while the designer is the
  ## only view (the bar keeps its height, so the editor area does not jump).
  let fp = ide.editorFilePath(ed)
  var formFile = ""
  if ide.project != nil:
    let k = ide.project.findUnit(ed.unitName)
    if k >= 0: formFile = ide.project.nfmPathOf(ide.project.units[k])
  result = (if formFile.len > 0: extractFilename(formFile)
            elif fp.len > 0: extractFilename(fp).changeFileExt("nif") else: ed.unitName & ".nif")
  let root = ed.designedForm
  if root != nil and root.name.len > 0: result.add "  ›  " & root.name
  if ed.hasDesigner:
    let c = ed.designer.primary
    if c != nil and c != Control(root):
      result.add "  ›  " & (if c.name.len > 0: c.name else: classNameOfComp(c))

proc updateBreadcrumbs*(ide: IdeForm) =
  ## The breadcrumbs bar above the editors: `file › symbol` of the caret line of
  ## the active code view, `file.nif › Form › Control` while the designer is the
  ## only view. The bar stays visible with an editor open (no layout jump when
  ## switching Design <-> Code); hidden with none.
  if ide.breadcrumbsBar == nil or ide.breadcrumbsLabel == nil: return
  let ed = ide.activeEditor
  if ed == nil:
    ide.breadcrumbsBar.visible = false
    ide.bcEd = nil
    return
  const codeHint = "Click to jump to a symbol in this file (Shift+Ctrl+O)"
  const textHint = "Form file text — press Alt+F12 to build the form from it"
  const designHint = "Form Designer — click or press F12 to switch to Code"
  if ed.isForm and ed.designerVisible and not ed.splitView:
    ide.bcEd = nil                       # the code trail is recomputed when it is back
    let text = ide.designCrumb(ed)
    if ide.breadcrumbsLabel.caption != text: ide.breadcrumbsLabel.caption = text
    if ide.breadcrumbsLabel.hint != designHint: ide.breadcrumbsLabel.hint = designHint
    ide.breadcrumbsBar.visible = true
    return
  if ed.isForm and ed.textViewVisible:
    ide.bcEd = nil
    let text = ide.designCrumb(ed)
    if ide.breadcrumbsLabel.caption != text: ide.breadcrumbsLabel.caption = text
    if ide.breadcrumbsLabel.hint != textHint: ide.breadcrumbsLabel.hint = textHint
    ide.breadcrumbsBar.visible = true
    return
  if ide.breadcrumbsLabel.hint != codeHint: ide.breadcrumbsLabel.hint = codeHint
  let p = ed.code.caretPos
  let ver = ed.code.model.version
  if ide.bcEd == ed and ide.bcLine == p.line and ide.bcVersion == ver and
     ide.breadcrumbsBar.visible:
    return
  ide.bcEd = ed
  ide.bcLine = p.line
  ide.bcVersion = ver
  let fp = ide.editorFilePath(ed)
  let fileName = if fp.len > 0: extractFilename(fp) else: ed.unitName & ".nim"
  let items = if ed.isNimFile: breadcrumbsAt(fileName, ed.codeSymbols, p.line)
              else: breadcrumbsAt(fileName, FileSyms(), p.line)
  let text = formatBreadcrumbs(items)
  if ide.breadcrumbsLabel.caption != text: ide.breadcrumbsLabel.caption = text
  ide.breadcrumbsBar.visible = true

proc syncDesignerChrome*(ide: IdeForm)   # forward, see "panels"

proc toggleView*(ide: IdeForm) =
  let ed = ide.activeEditor
  if ed != nil and ed.isForm:
    dismissPopups()
    ed.toggleView()
    ide.syncDesignerChrome()
    ide.actionsDirty = true     # the toolbar's Design | Code switch follows
    ide.updateBreadcrumbs()

proc toggleFormText*(ide: IdeForm) =
  ## View > Toggle Form/Text (Alt+F12): the text of the form file, or back to
  ## the form built from it. A text that does not build stays shown with the
  ## caret at the error (the message is in the status line).
  let ed = ide.activeEditor
  if ed != nil and ed.isForm and not ed.isExternal:
    dismissPopups()
    ed.toggleFormText()
    ide.applyEditorOptions ed             # the text view is made on first use
    ide.syncDesignerChrome()
    ide.actionsDirty = true
    ide.updateBreadcrumbs()

proc toggleSplitView*(ide: IdeForm): bool {.discardable.} =
  ## View > Split Form & Code (Ctrl+\): shows form designer and code side by side.
  let ed = ide.activeEditor
  if ed == nil or not ed.isForm or not ed.hasDesigner: return false
  dismissPopups()
  result = ed.toggleSplitView()
  ide.syncDesignerChrome()
  ide.actionsDirty = true
  ide.updateBreadcrumbs()

proc swapSplitPanes*(ide: IdeForm): bool {.discardable.} =
  ## View > Swap Split Panes: swaps the left and right panes across all split
  ## tabs, preserving each divider's physical position, and remembers the
  ## orientation globally for new and restored split tabs.
  let ed = ide.activeEditor
  if ed == nil or not ed.splitView: return false
  dismissPopups()
  let next = not ide.settings.splitCodeLeft
  ide.settings.splitCodeLeft = next
  for e in ide.editors:
    e.setSplitCodeLeft(next)
  ide.saveSettings()
  ide.actionsDirty = true
  true

# inherited forms -------------------------------------------------------

proc singleSelected(ide: IdeForm): Component =
  let ed = ide.activeEditor
  if ed == nil or not ed.isForm: return nil
  let sel = ed.selection
  if sel.len == 1: sel[0] else: nil

proc refreshActions*(ide: IdeForm)
proc openUnit*(ide: IdeForm, unitName: string, content = "", preloaded = false): UnitEditor

proc selectedLinkedFrame*(ide: IdeForm): Frame =
  ## The enclosing linked `Frame` of the single selected design control, or nil.
  let c = ide.singleSelected
  if c != nil and c of Control: enclosingLinkedFrame(Control(c)) else: nil

proc insertFrame*(ide: IdeForm, frameUnitName = ""): bool {.discardable.} =
  ## Component > Insert Frame...: inserts a live-linked instance of a project
  ## Frame unit onto the active form's designer.
  let ed = ide.activeEditor
  if ide.project == nil or ide.project.isFolder() or ed == nil or not ed.hasDesigner: return false
  var frames: seq[ProjectUnit] = @[]
  for u in ide.project.frameUnits:
    if u.name != ed.unitName: frames.add u
  if frames.len == 0:
    ide.say "The project has no other frame unit to insert."
    return false
  var chosen = default(ProjectUnit)
  var found = false
  if frameUnitName.len > 0:
    for u in frames:
      if u.name == frameUnitName:
        chosen = u
        found = true
        break
    if not found:
      ide.say "Frame unit `" & frameUnitName & "` not found."
      return false
  else:
    var labels: seq[string] = @[]
    for u in frames: labels.add u.name & " (" & u.formType & ")"
    let idx = if ide.pickItem != nil: ide.pickItem("Insert Frame", labels, 0) else: -1
    if idx < 0 or idx >= frames.len: return false
    chosen = frames[idx]
  result = ed.insertLinkedFrame(chosen)
  if result:
    ide.refreshTree()
    ide.refreshActions()

proc openSourceFrame*(ide: IdeForm): UnitEditor {.discardable.} =
  ## Opens the source Frame unit tab for the selected linked Frame instance.
  let ed = ide.activeEditor
  let lf = ide.selectedLinkedFrame
  if ide.project == nil or ed == nil or lf == nil: return nil
  let idx = ide.project.findUnit(ed.unitName)
  if idx < 0: return nil
  let hostDir = ide.project.nfmPathOf(ide.project.units[idx]).parentDir
  let targetKey = canonicalPath(normalizedPath(hostDir / lf.sourceNif))
  for u in ide.project.units:
    if u.isForm and u.nfmPath.len > 0 and
       canonicalPath(ide.project.nfmPathOf(u)) == targetKey:
      return ide.openUnit(u.name)
  ide.say "Source frame `" & lf.sourceNif & "` is not a unit of this project."
  nil

proc canRevertProperty*(ide: IdeForm, prop = ""): bool =
  ## The property (default: the Object Inspector's selected one) differs from
  ## the ancestor form's.
  let c = ide.singleSelected
  let prop = if prop.len > 0: prop else: ide.inspector.selectedProp
  c != nil and prop.len > 0 and ide.activeEditor.canRevert(c, prop, recheckAfter = 0.25)

proc canRevertComponent*(ide: IdeForm): bool =
  let c = ide.singleSelected
  c != nil and ide.activeEditor.canRevertComponent(c, recheckAfter = 0.25)

proc revertProperty*(ide: IdeForm, prop = ""): bool {.discardable.} =
  ## Edit > Revert to Inherited (the Object Inspector's menu passes the row that
  ## was clicked): the property (default: the selected one) goes back to the
  ## ancestor's value and leaves the form file of this form when it is saved.
  let c = ide.singleSelected
  let prop = if prop.len > 0: prop else: ide.inspector.selectedProp
  if c == nil or prop.len == 0:
    ide.say "Select a property of an inherited component first"
    return false
  result = ide.activeEditor.revertProperty(c, prop)
  ide.say(if result: "Reverted " & c.name & "." & prop & " to the inherited value"
          else: c.name & "." & prop & " already is the inherited value")

proc revertComponent*(ide: IdeForm): bool {.discardable.} =
  ## Edit > Revert Component to Inherited: every property of the selected
  ## inherited component goes back to the ancestor's.
  let c = ide.singleSelected
  if c == nil:
    ide.say "Select an inherited component first"
    return false
  let n = ide.activeEditor.revertComponent(c)
  result = n > 0
  ide.say(if n > 0: "Reverted " & $n & " properties of " & c.name & " to the inherited values"
          else: c.name & " is the same as in the ancestor form")

# search ----------------------------------------------------------------

proc codeOfActive*(ide: IdeForm): CodeEdit =
  let ed = ide.activeEditor
  if ed == nil: return nil
  if ed.textViewVisible: return ed.activeCode      # find in the form's text
  if ed.isForm and ed.designerVisible: ed.revealCode()
  ed.code

proc findText*(ide: IdeForm, replace = false) =
  let c = ide.codeOfActive
  if c != nil:
    c.showFindBar(replace)

proc findNext*(ide: IdeForm) =
  let c = ide.codeOfActive
  if c != nil: discard c.findNext()

proc editorFilePath*(ide: IdeForm, ed: UnitEditor): string =
  ## The `.nim` file of an editor ("" when it has none).
  if ed == nil: return ""
  if ed.isExternal: return ed.externalPath
  if ide.project == nil: return ""
  if ide.isMainEditor(ed): return ide.project.mainPath
  let i = ide.project.findUnit(ed.unitName)
  if i >= 0: ide.project.nimPathOf(ide.project.units[i]) else: ""

# navigate back / forward -------------------------------------------------

proc jumpTo*(ide: IdeForm, file: string, line, col: int): bool   # forward, see "jumping"

proc currentNavLoc(ide: IdeForm): NavLocation =
  ## The caret of the active code view (0-based); an empty location (no file)
  ## when no code view is active.
  let ed = ide.activeEditor
  if ed == nil or not ed.codeShown: return
  let p = ed.code.caretPos
  NavLocation(file: ide.editorFilePath(ed), line: p.line, col: p.col)

proc recordNav*(ide: IdeForm) =
  ## Remembers the caret of the active code view as a place to go back to.
  if ide.navSuppress: return
  let loc = ide.currentNavLoc
  if loc.file.len == 0: return
  ide.navHistory.record(loc)
  ide.actionsDirty = true

proc applyNavLoc(ide: IdeForm, loc: NavLocation): bool =
  let was = ide.navSuppress
  ide.navSuppress = true
  try:
    result = ide.jumpTo(loc.file, loc.line + 1, loc.col + 1)
  finally:
    ide.navSuppress = was

proc navigateBack*(ide: IdeForm): bool {.discardable.} =
  ## Alt+Left: the previous caret location.
  let r = ide.navHistory.back(ide.currentNavLoc())
  if not r.ok:
    ide.actionsDirty = true
    return false
  result = ide.applyNavLoc(r.loc)
  ide.actionsDirty = true

proc navigateForward*(ide: IdeForm): bool {.discardable.} =
  ## Alt+Right: the caret location navigated back from.
  let r = ide.navHistory.forward()
  if not r.ok: return false
  result = ide.applyNavLoc(r.loc)
  ide.actionsDirty = true

proc gotoLineDialog*(ide: IdeForm) =
  let c = ide.codeOfActive
  if c == nil: return
  var v = $(c.caretPos.line + 1)
  let ok = ide.askText("Go to Line Number", "Enter new line number:", v)
  if ok:
    try:
      let n = parseInt(v.strip)
      ide.recordNav()
      c.gotoLine(max(n - 1, 0))
      ide.recordNav()
    except ValueError:
      ide.say "Not a line number: " & v

# bookmarks -------------------------------------------------------------

proc toggleBookmark*(ide: IdeForm, slot: int): bool {.discardable.} =
  ## Ctrl+Shift+0..9: bookmark `slot` on the caret line of the active editor, or
  ## off when it is there already. A slot is one for the whole IDE: setting it
  ## frees it in the other editors.
  if slot notin 0 ..< BookmarkSlots: return false
  let ed = ide.activeEditor
  if ed != nil and ed.textViewVisible:
    ide.say "Bookmarks are for the code view"
    return false
  let c = ide.codeOfActive
  if c == nil: return false
  if ed.bookmarks.lineOf(slot) != c.caretPos.line:
    for o in ide.editors:
      if o != ed: o.bookmarks.clear slot
  result = ed.bookmarks.toggle(slot, c.caretPos.line)
  ide.say(if result: "Bookmark " & $slot & " set" else: "Bookmark " & $slot & " removed")

proc gotoBookmark*(ide: IdeForm, slot: int): bool {.discardable.} =
  ## Ctrl+0..9: the line of bookmark `slot`, in whichever editor holds it.
  if slot notin 0 ..< BookmarkSlots: return false
  for i, o in ide.editors:
    let l = o.bookmarks.lineOf(slot)
    if l < 0: continue
    ide.recordNav()
    ide.pages.activePage = ide.sheets[i]
    o.revealCode()
    o.code.gotoLine(l)
    ide.activeControl = o.code
    ide.recordNav()
    ide.say "Bookmark " & $slot
    return true
  ide.say "Bookmark " & $slot & " is not set"

# panels ----------------------------------------------------------------

proc restoreStarterMessages*(ide: IdeForm) =
  if ide.starterMessagesHidden and not ide.focusMode:
    ide.starterMessagesHidden = false
    if ide.pnlMessages.state == dpHidden: ide.pnlMessages.show()

proc toggleDockPanel*(ide: IdeForm, p: DockPanel) =
  if p == ide.pnlMessages: ide.starterMessagesHidden = false
  if p.state == dpHidden: p.show() else: p.hide()

proc showPanel*(ide: IdeForm, p: DockPanel) =
  if p.state == dpHidden: p.show() else: p.activate()

proc toggleMaximizeEditor*(ide: IdeForm) =
  ## Shift+Ctrl+F12: hides every docked panel (Focus Mode); again restores the
  ## exact prior docking layout (splits, proportions, and visibility).
  var panels = @[ide.pnlProject, ide.pnlPalette, ide.pnlInspector, ide.pnlTree,
                ide.pnlMessages, ide.pnlTodo, ide.pnlGitChanges, ide.pnlTerminal, ide.pnlClipboard, ide.pnlExplorer]
  when not defined(nimradNoAi):
    if ide.pnlChat != nil: panels.add(ide.pnlChat)
  if not ide.focusMode:
    ide.focusSavedLayout = ide.site.saveLayout()
    ide.focusSavedPanels.setLen(0)
    for p in panels:
      if p != nil and p.state != dpHidden:
        ide.focusSavedPanels.add p
        p.hide()
    ide.focusMode = true
    let restore = ide.acts[aMaximizeEditor].shortcutLabel()
    ide.say(if restore.len > 0: "Focus mode on (" & restore & " to restore panels)"
            else: "Focus mode on")
  else:
    let restored = ide.focusSavedLayout.len > 0 and
                   ide.site.loadLayoutEx(ide.focusSavedLayout).ok
    if not restored:
      for p in ide.focusSavedPanels:
        if p != nil and p.state == dpHidden: p.show()
    ide.focusSavedLayout = ""
    ide.focusSavedPanels.setLen(0)
    ide.focusedSplit = nil
    ide.focusMode = false
    ide.say "Focus mode off"
  ide.actionsDirty = true

proc toggleFocusSplit*(ide: IdeForm) =
  ## Temporarily maximize one split editor. Leave ordinary Focus Mode alone.
  if ide.focusedSplit != nil:
    ide.toggleMaximizeEditor()
    return
  let ed = ide.activeEditor
  if ide.focusMode or ed == nil or not ed.hasDesigner: return
  if not ed.splitView and not ide.toggleSplitView(): return
  ide.toggleMaximizeEditor()
  ide.focusedSplit = ed

proc restoreSplitPanels(ide: IdeForm) =
  if ide.focusedSplit != nil and
      (ide.activeEditor != ide.focusedSplit or not ide.focusedSplit.splitView):
    ide.toggleMaximizeEditor()

proc editorShowsDesigner(ed: UnitEditor): bool =
  ed != nil and ed.isForm and ed.hasDesigner and not ed.textViewVisible and
    (ed.splitView or ed.designerVisible)

proc clearAutoCodeLayout(ide: IdeForm) =
  ide.autoCodeLayoutActive = false
  ide.autoSavedDesignLayout = ""

proc arrangeFolderLayout(ide: IdeForm) =
  ## The first arrangement of a folder workspace: Files down the left with the
  ## Code Explorer under it, no designer panels. Other panels that shared a
  ## group with a designer panel (Git Changes, say) become tabs beside Files, so
  ## hiding the designer does not leave them alone in a column of their own.
  let designers = [ide.pnlTree, ide.pnlInspector, ide.pnlPalette]
  var companions: seq[DockPanel] = @[]
  for d in designers:
    if d.state != dpDocked: continue
    for p in d.group.panels:
      if p notin designers and p notin [ide.pnlEditors, ide.pnlProject, ide.pnlExplorer]:
        companions.add p
  for d in designers:
    if d.state != dpHidden: d.hide()
  ide.site.dock(ide.pnlProject, nil, dsLeft, 0.18)
  ide.site.dock(ide.pnlExplorer, ide.pnlProject, dsBottom, 0.35)
  for p in companions: ide.site.dock(p, ide.pnlProject)
  ide.pnlProject.activate()

proc restoreAutoDesignerChrome(ide: IdeForm) =
  if not ide.autoCodeLayoutActive: return
  ide.settings.folderLayout = ide.site.saveLayout()   # the user's own sizes come back next time
  if not ide.site.loadLayoutEx(ide.autoSavedDesignLayout).ok:
    discard ide.site.loadLayoutEx(ide.defaultLayout)
  ide.clearAutoCodeLayout()
  ide.actionsDirty = true

proc syncDesignerChrome*(ide: IdeForm) =
  ## Switches a folder workspace to its own arrangement (`folderLayout`) while
  ## code is edited and back to the designer's for a recognized form in design
  ## or split view, without touching `settings.designLayout`. Manifest
  ## `.nimproj` projects keep their established default layout.
  if ide.focusMode: return
  let isFolder = ide.project != nil and ide.project.isFolder()
  if not isFolder:
    if ide.autoCodeLayoutActive:
      ide.restoreAutoDesignerChrome()
    return
  if ide.settings.designLayout.len > 0:
    # Manual Code Layout owns the dock arrangement.
    if ide.autoCodeLayoutActive:
      ide.clearAutoCodeLayout()
    return
  let wantAutoHide = not editorShowsDesigner(ide.activeEditor)
  if wantAutoHide == ide.autoCodeLayoutActive: return
  if wantAutoHide:
    ide.autoSavedDesignLayout = ide.site.saveLayout()
    if ide.settings.folderLayout.len == 0 or
       not ide.site.loadLayoutEx(ide.settings.folderLayout).ok:
      ide.arrangeFolderLayout()
    ide.autoCodeLayoutActive = true
    ide.actionsDirty = true
  else:
    ide.restoreAutoDesignerChrome()

proc toggleCodeLayout*(ide: IdeForm) =
  ## Preserve the user's dock arrangement independently of the active tab.
  if ide.focusMode: return
  if ide.settings.designLayout.len == 0:
    if ide.autoCodeLayoutActive:
      ide.settings.designLayout =
        if ide.autoSavedDesignLayout.len > 0: ide.autoSavedDesignLayout
        else: ide.site.saveLayout()
      ide.settings.folderLayout = ide.site.saveLayout()    # comes back when this mode is left
      ide.clearAutoCodeLayout()
    else:
      ide.settings.designLayout = ide.site.saveLayout()
    ide.showPanel(ide.pnlExplorer)
    for panel in [ide.pnlInspector, ide.pnlTree, ide.pnlPalette]:
      if panel.state != dpHidden: panel.hide()
  else:
    let restored = ide.site.loadLayoutEx(ide.settings.designLayout)
    if not restored.ok:
      ide.say "Cannot restore the previous layout (" & restored.reason & "). Use Reset Layout."
      return
    ide.settings.designLayout = ""
    ide.clearAutoCodeLayout()
  ide.settings.layout = ide.site.saveLayout()
  ide.actionsDirty = true

proc resetLayout*(ide: IdeForm) =
  ide.settings.designLayout = ""
  ide.settings.folderLayout = ""
  ide.clearAutoCodeLayout()
  ide.focusedSplit = nil
  ide.actionsDirty = true
  ide.focusMode = false
  ide.focusSavedLayout = ""
  ide.focusSavedPanels.setLen(0)
  discard ide.site.loadLayoutEx(ide.defaultLayout)
  for p in ide.site.panels:
    when not defined(nimradNoAi):
      if p == ide.pnlChat:
        p.hide()
        continue
    if p.state == dpHidden and p notin [ide.pnlTodo, ide.pnlGitChanges, ide.pnlTerminal, ide.pnlClipboard, ide.pnlExplorer]: p.show()   # these stay closed until asked for
  ide.syncDesignerChrome()

proc saveLayout*(ide: IdeForm) =
  ## Stores the docking layout in the settings (and writes them).
  if ide.autoCodeLayoutActive:
    ide.settings.folderLayout =
      if ide.focusMode: ide.focusSavedLayout else: ide.site.saveLayout()
  ide.settings.layout =
    if ide.autoCodeLayoutActive and ide.autoSavedDesignLayout.len > 0:
      ide.autoSavedDesignLayout
    elif ide.focusMode:
      ide.focusSavedLayout
    else:
      ide.site.saveLayout()
  ide.saveSettings()

# editor decorations ----------------------------------------------------

const OccurrencesLayer* = "occurrences"

proc refreshOccurrences*(ide: IdeForm, ed: UnitEditor) =
  ## Highlights the other occurrences of the identifier under the caret
  ## (decoration layer `occurrences`); nothing while text is selected.
  if ed == nil or not ed.codeShown: return
  let code = ed.code
  if code.hasSelection or code.lineCount > 20_000:
    code.clearDecorations(OccurrencesLayer)
    ide.occEd = nil                 # the layer is empty now: recompute next time
    return
  let p = code.caretPos
  let ver = code.model.version
  if ide.occEd == ed and ide.occLine == p.line and ide.occCol == p.col and
     ide.occVersion == ver:
    return
  ide.occEd = ed
  ide.occLine = p.line
  ide.occCol = p.col
  ide.occVersion = ver
  let spans = findOccurrences(code.text, p.line, p.col)
  if spans.len < 2:
    code.clearDecorations(OccurrencesLayer)
    return
  let col = currentTheme().accent.withAlpha(if ide.isDark: 55 else: 42)
  var items: seq[Decoration]
  for s in spans:
    items.add Decoration(startPos: (s.line, s.col), endPos: (s.line, s.endCol),
                         kind: dkBackground, color: col)
  code.setDecorations(OccurrencesLayer, items)

proc refreshColorSwatches*(ide: IdeForm, ed: UnitEditor) =
  ## `hex"#rrggbb"` literals get a color swatch in the marker column.
  if ed == nil: return
  var m: Table[int, Color]
  for line, rgb in lineColorMap(ed.code.text):
    m[line] = rgba(rgb.r.int, rgb.g.int, rgb.b.int, 255)
  let known = ed in ide.colorSwatches
  if known and ide.colorSwatches[ed] == m:
    # A reload or a burst of line edits can move/drop markers even when the
    # final colors are identical to the last scan.
    let lines = ed.code.markerLines(MarkerKind.mkUser1)
    if lines.len == m.len and lines.allIt(it in m): return
  if not known and m.len == 0: return
  ide.colorSwatches[ed] = m
  ed.code.clearMarkers(MarkerKind.mkUser1)
  for line in m.keys: ed.code.addMarker(line, MarkerKind.mkUser1)

proc pickColorSwatchAt*(ide: IdeForm, ed: UnitEditor, line: int): bool {.discardable.} =
  ## Click on the color swatch of `line`: the color dialog opens on the first
  ## `hex"..."` of the line, and the chosen color replaces the text between the
  ## quotes (one undo step, the caret stays).
  if ed == nil or ed.isExternal or ed.code.readOnly or ide.askColor == nil: return false
  if line < 0 or line >= ed.code.lineCount: return false
  var sw: LineSwatch
  var found = false
  for s in scanColorSwatches(ed.code.text):
    if s.line == line:
      sw = s
      found = true
      break
    if s.line > line: break
  if not found: return false
  var chosen = rgba(sw.rgb.r.int, sw.rgb.g.int, sw.rgb.b.int, 255)
  if not ide.askColor(chosen, chosen): return false
  # the text is re-read: the span must still be the literal that was scanned
  if line >= ed.code.lineCount: return false
  let text = ed.code.lineAt(line)
  let startCol = sw.col + 4                  # after `hex"`
  let endCol = startCol + sw.raw.len
  if endCol > text.len or text[startCol ..< endCol] != sw.raw: return false
  var replacement = chosen.toHex
  let digits = if sw.raw.startsWith("#"): sw.raw[1 .. ^1] else: sw.raw
  if digits.len == 8:
    # preserve existing alpha channel of `#rrggbbaa` literals
    replacement.setLen(7)  # Drop any alpha supplied by the picker first.
    replacement.add digits[6 .. 7]
  if replacement.toLowerAscii == sw.raw.toLowerAscii:
    return false
  let caret = ed.code.caretPos
  ed.code.beginUndoGroup()
  try:
    result = ed.code.replaceRange((line, startCol), (line, endCol), replacement)
  finally:
    ed.code.endUndoGroup()
  if not result: return false
  let cl = clamp(caret.line, 0, max(ed.code.lineCount - 1, 0))
  ed.code.caretPos = (cl, clamp(caret.col, 0, ed.code.lineAt(cl).len))
  ide.refreshColorSwatches(ed)

proc applyGitDiffs*(ide: IdeForm, ed: UnitEditor, diffs: Table[int, GitLineKind]) =
  ide.gitDiffs[ed] = diffs
  ed.code.clearMarkers(MarkerKind.mkUser2)
  for line in diffs.keys:
    if line in 0 ..< ed.code.lineCount:
      ed.code.addMarker(line, MarkerKind.mkUser2)

proc refreshGitDiff*(ide: IdeForm, ed: UnitEditor) =
  ## Asks git (in the background) for the changed lines of the unit's file.
  if ed == nil: return
  let file = ide.editorFilePath(ed)
  if file.len == 0 or not fileExists(file) or not ide.gitAllowed(file.parentDir): return
  requestGitDiff(file, proc(f: string, inRepo: bool, diffs: Table[int, GitLineKind]) =
    if ide.editors.find(ed) < 0: return          # closed meanwhile
    if inRepo:
      ide.applyGitDiffs(ed, diffs)
    else:
      ed.code.clearMarkers(MarkerKind.mkUser2)
      ide.gitDiffs.del(ed))

proc gitTrusted*(ide: IdeForm): bool =
  ## Git may run in the project's folder (true without a project).
  ide.project == nil or ide.gitAllowed(ide.project.dir)

proc showGitBranch*(ide: IdeForm, branch: string) =
  ide.gitBranch = branch
  ide.setPart(spGit, if not ide.gitTrusted: "Not trusted"
                     elif branch.len > 0: "git: " & branch
                     else: "")

proc refreshGitBranch*(ide: IdeForm) =
  ## The branch of the project's repository in the status bar.
  if ide.project == nil:
    ide.gitBranch = ""
    ide.setPart(spGit, "")
    return
  if not ide.gitTrusted:
    ide.showGitBranch("")
    return
  requestGitBranch(ide.project.dir, proc(dir: string, inRepo: bool, branch: string) =
    if ide.project == nil or cmpPaths(ide.project.dir, dir) != 0: return
    ide.showGitBranch(if inRepo: branch else: ""))

proc clearGitState*(ide: IdeForm) =
  resetGitDiff()
  ide.gitBranch = ""
  ide.setPart(spGit, "")
  ide.gitDiffs.clear()
  ide.gitChangesDirty = true
  # Outstanding Git Changes replies belong to the closed project: drop them,
  # and discard queued stage/unstage requests so they cannot still change the
  # old repository's index after the project was closed.
  resetGitChangesWorker()
  inc ide.gitChangesGen
  ide.gitIndexPath = ""
  ide.gitIndexStamp = ""
  ide.gitChangesStatusInFlight = false
  ide.gitChangesDiffInFlight = false
  ide.gitChangesOpsInFlight = 0
  ide.gitChangesPendingOps.setLen(0)
  ide.gitChangesBatchUnsaved.setLen(0)
  if ide.gitChanges != nil: ide.gitChanges.resetPanel()
  for ed in ide.editors:
    ed.code.clearMarkers(MarkerKind.mkUser2)

# selection -------------------------------------------------------------

proc selectionChanged*(ide: IdeForm) =
  ide.actionsDirty = true
  if not ide.syncTreeSelection():
    ide.refreshTree()
  let ed = ide.activeEditor
  if ed != nil and ed.hasDesigner and ide.palette.picked.len > 0 and ed.designer.creating.len == 0:
    ide.palette.reset()      # the component was placed (or the placement was cancelled)
  if ed != nil and ed.isForm:
    let sel = ed.selection
    if sel.len == 1: ide.say sel[0].name & ": " & classNameOfComp(sel[0])
    elif sel.len > 1: ide.say $sel.len & " components selected"
  ide.updateBreadcrumbs()        # the Design trail shows the selected control

proc refreshBuildProfiles*(ide: IdeForm)

proc syncFolderMainTarget*(ide: IdeForm, reportWarning = false): tuple[changed: bool, res: MainFileResolution] =
  ## Re-resolves a folder project's effective main file from the stored
  ## override and active editable in-root `.nim` file. Deferred while `ide.busy`.
  let p = ide.project
  if p == nil or not p.isFolder() or ide.busy:
    return (false, MainFileResolution())
  let fs = ide.settings.folderStateOf(p.projectKeyPath())
  let ed = ide.activeEditor
  let activeFile =
    if ed != nil and not ed.isExternal and ed.isNimFile: ed.unitName
    elif p.mainFileSource == msActiveEditor and ide.editorOf(p.mainFile) != nil:
      p.mainFile             # another kind of file is active: the last Nim tab still runs
    else: ""
  let res = p.resolveFolderMain(overridePath = fs.mainFile, activeFile = activeFile)
  let changed = p.mainFile != res.relativePath or p.mainFileSource != res.source
  if res.staleOverride:
    ide.settings.setFolderMainFile(p.projectKeyPath(), "")
    ide.saveSettings()
  p.applyResolvedMain(res)
  if reportWarning and res.warning.len > 0:
    ide.messages.addNote(res.warning, icWarning)
  (changed, res)

proc syncFolderLanguageServices*(ide: IdeForm, prevMainPath: string) =
  ## Stops stale nimsuggest sessions and (re)starts or defers the LSP server
  ## when a folder workspace's effective main file changes.
  if ide.project == nil or not ide.project.isFolder(): return
  if cmpPaths(prevMainPath, ide.project.mainPath) == 0: return
  stopSuggest()
  if ide.project.hasMainFile():
    ide.startProjectLsp()
  else:
    ide.stopProjectLsp()

proc refreshMainTarget*(ide: IdeForm): MainFileResolution {.discardable.} =
  ## `syncFolderMainTarget`, with everything that shows or uses the main file
  ## brought up to date when it changed.
  result = MainFileResolution()
  let p = ide.project
  if p == nil or not p.isFolder(): return
  let prevMain = p.mainPath
  let followedTab = p.mainFileSource == msActiveEditor
  let allowed = ide.programsAllowed
  let (changed, res) = ide.syncFolderMainTarget()
  result = res
  if not changed: return
  # From one tab to the next the running server stays: it works from the folder,
  # and a restart per tab switch would clear its diagnostics each time. Unless
  # the new main file lies in a folder with another answer about its trust.
  if ide.programsAllowed != allowed or not (followedTab and p.mainFileSource == msActiveEditor):
    ide.syncFolderLanguageServices(prevMain)
  ide.refreshBuildProfiles()
  ide.projectTree.updateMain(p)

proc selectInProjectTree(ide: IdeForm, ed: UnitEditor) =
  ## The Project Manager follows the active tab. In a folder the unit name is the
  ## path; text files are found by it even before they are units.
  if ed == nil or ed.isExternal: return
  if ide.project != nil and ide.project.isFolder(): ide.projectTree.selectPath(ed.unitName)
  else: ide.projectTree.selectUnit(ed.unitName)

proc bindActive*(ide: IdeForm) =
  ## Makes the active editor the one the Object Inspector and TreeView show.
  let ed = ide.activeEditor
  if ide.bound != ed:
    dismissPopups()   # they belong to the editor left
    when not defined(nimradNoAi):
      if ide.inlineLeave != nil: ide.inlineLeave()
    if ide.onCancelAutoComplete != nil: ide.onCancelAutoComplete()
  if ide.bound != nil and ide.bound != ed:
    if ide.bound.hasDesigner: ide.bound.designer.cancelCreate()
    ide.bound.unbindInspector()
  ide.palette.reset()
  if ed != nil and ide.bound != ed:
    ed.bindInspector(ide.inspector)
  elif ed == nil:
    ide.inspector.inspect(newSeq[Obj]())
  ide.bound = ed
  ide.treeSig = "\0"
  ide.actionsDirty = true
  ide.refreshTree()
  if ide.project != nil and ide.project.isFolder() and not ide.busy and
     ide.project.mainFileSource in {MainFileSource.msNone, MainFileSource.msActiveEditor}:
    ide.refreshMainTarget()
  ide.selectInProjectTree(ed)
  if ed != nil:
    ide.recentFiles.touch(ide.editorFilePath(ed))
    ide.refreshOccurrences(ed)
  ide.syncDesignerChrome()
  ide.updateBreadcrumbs()

# actions state ---------------------------------------------------------

proc syncViewSwitch*(ide: IdeForm) =
  ## The toolbar's `Design | Code` switch shows the view of the active editor:
  ## enabled for a form unit only, 0 = Form Designer, 1 = Split, 2 = code. Setting it here
  ## does not run its `onChange` (`viewSwitchSyncing`).
  ide.restoreSplitPanels()
  ide.syncDesignerChrome()
  let sw = ide.viewSwitch
  if sw == nil: return
  let ed = ide.activeEditor
  let isForm = ed != nil and ed.isForm
  let want =
    if isForm and ed.splitView: 1
    elif isForm and ed.designerVisible: 0
    else: 2
  if sw.enabled != isForm: sw.enabled = isForm
  if sw.itemIndex != want:
    ide.viewSwitchSyncing = true
    try: sw.itemIndex = want
    finally: ide.viewSwitchSyncing = false

proc canRemoveUnit*(ide: IdeForm, unitName: string): bool =
  ## True when `unitName` is a unit of the open project that can be removed
  ## (not the main form and not the ancestor of another form).
  if ide.project == nil or unitName.len == 0: return false
  let i = ide.project.findUnit(unitName)
  if i < 0: return false
  let u = ide.project.units[i]
  not ide.project.isMainForm(u) and ide.project.inheritorsOf(unitName).len == 0

proc trashTargetUnit*(ide: IdeForm, unitName = ""): string =
  ## Resolves the target project unit for "Move Unit to Trash...": explicit
  ## `unitName`, else the Project Manager's selected unit, else the active
  ## project unit. Never resolves to the main program file or an external tab.
  if ide.project == nil: return ""
  if unitName.len > 0:
    return if ide.project.findUnit(unitName) >= 0: unitName else: ""
  let ed = ide.activeEditor
  if ed != nil and (ed.isExternal or ide.isMainEditor(ed)):
    return ""
  let sel = ide.projectTree.selectedUnit
  if sel.len > 0 and ide.project.findUnit(sel) >= 0:
    return sel
  if ed != nil and ide.project.findUnit(ed.unitName) >= 0:
    return ed.unitName
  ""

proc canFormat*(ed: UnitEditor): bool =
  ## A unit whose code can be formatted: open in the code view, Nim source, not read-only.
  ed != nil and not ed.isExternal and ed.isNimFile and not ed.code.readOnly and
    not (ed.isForm and (ed.designerVisible or ed.textViewVisible))

proc selectBuildProfile*(ide: IdeForm, id: string): bool {.discardable.}

proc profileClickHandler(ide: IdeForm, id: string): MenuItemEvent =
  result = proc(s: MenuItem) = discard ide.selectBuildProfile(id)

const MaxTargetChars = 32   ## longest target path shown beside Run (the hint has all of it)

proc fitProfileTarget*(ide: IdeForm) =
  ## Give the view switch priority over the optional executable path.
  let target = ide.profileTargetLabel
  if target == nil or ide.viewSwitch == nil or target.parent == nil: return
  let bar = target.parent
  var needed = bar.padding.horizontal
  for child in bar.children:
    if child.align == alCustom and (child.visible or child == target):
      needed += child.width + child.margins.horizontal
  target.visible = target.caption.len > 0 and needed <= bar.width

proc refreshBuildProfiles*(ide: IdeForm) =
  ## Syncs the toolbar profile selector, exact target executable display,
  ## Run > Build Profile submenu, and Run / Rerun Last hints with `ide.project`.
  let p = ide.project
  let hasProject = p != nil
  let busy = ide.busy
  if ide.profileCombo != nil:
    ide.profileComboSyncing = true
    try:
      ide.profileCombo.items.clear()
      ide.profileComboIds.setLen 0
      if hasProject:
        let ordered = orderedProfiles(p.profiles)
        let activeId = p.activeProfileId
        var selIdx = 0
        for i, prof in ordered:
          let label = (if prof.favourite: "* " else: "") & prof.name
          ide.profileCombo.items.add label
          ide.profileComboIds.add prof.id
          if prof.id == activeId: selIdx = i
        if ordered.len > 0:
          ide.profileCombo.itemIndex = selIdx
      ide.profileCombo.enabled = hasProject and not busy
    finally:
      ide.profileComboSyncing = false

  if ide.profileTargetLabel != nil:
    if hasProject:
      let prof = p.activeBuildProfile
      let relExe = p.profileDisplayExe(prof)
      # a long path keeps its end (the file name decides), and `&` is text, not a mnemonic
      let shown = if relExe.len == 0: "(no main file)"
                  elif relExe.runeLen > MaxTargetChars:
                    "\u2026" & relExe.runeSubStr(relExe.runeLen - MaxTargetChars + 1)
                  else: relExe
      ide.profileTargetLabel.caption = shown.replace("&", "&&")
      ide.profileTargetLabel.width = clamp(float32(shown.runeLen * 7 + 14), 96'f32, 240'f32)
      if ide.profileTargetLabel.parent != nil:
        ide.profileTargetLabel.parent.requestLayout()
      let targetHint = if p.hasMainFile():
                         (if p.isFolder(): "Main file: " & p.mainFile & "\n" else: "") &
                         "Target executable: " & p.profileExePath(prof) & "\n"
                       else:
                         "Main file: (none — open a .nim file or choose Set as Main File)\n"
      ide.profileTargetLabel.hint =
        "Active profile: " & prof.name & " (" & prof.id & ")\n" &
        targetHint &
        "Nimcache: " & p.profileNimcachePath(prof) & "\n" &
        "Working dir: " & p.profileWorkingDir(prof) & "\n" &
        "Click to manage build profiles"
    else:
      ide.profileTargetLabel.caption = ""
      ide.profileTargetLabel.width = 0
      if ide.profileTargetLabel.parent != nil:
        ide.profileTargetLabel.parent.requestLayout()
      ide.profileTargetLabel.hint = ""
    ide.fitProfileTarget()

  if ide.profileMenu != nil:
    ide.profileMenu.clear()
    if not hasProject:
      let none = ide.profileMenu.addItem("(no project)")
      none.enabled = false
    else:
      let activeId = p.activeProfileId
      var favs, others: seq[BuildProfile]
      for prof in p.profiles:
        if prof.favourite: favs.add prof else: others.add prof
      proc addProfileEntry(prof: BuildProfile, starred: bool) =
        let relExe = p.profileDisplayExe(prof)
        let cap = ((if starred: "* " else: "") & prof.name & "   " & relExe).replace("&", "&&")
        let item = ide.profileMenu.addItem(cap, profileClickHandler(ide, prof.id))
        item.checked = prof.id == activeId
        item.enabled = not busy
      for prof in favs: addProfileEntry(prof, true)
      if favs.len > 0 and others.len > 0:
        ide.profileMenu.addSeparator()
      for prof in others: addProfileEntry(prof, false)
      ide.profileMenu.addSeparator()
      let pinItem = ide.profileMenu.addItem(ide.acts[aToggleProfileFav].caption)
      pinItem.action = ide.acts[aToggleProfileFav]
      let mgrItem = ide.profileMenu.addItem(ide.acts[aBuildProfiles].caption)
      mgrItem.action = ide.acts[aBuildProfiles]

  if ide.acts != nil:
    if hasProject:
      let active = p.activeBuildProfile
      let relExe = p.profileDisplayExe(active)
      ide.acts[aRun].hint = "Compile (if needed) and run [" & active.name & " -> " & relExe & "]"
      if p.lastRunProfile.len > 0:
        let last = p.profileById(p.lastRunProfile)
        if last.found:
          ide.acts[aRerunLast].hint = "Rerun last profile: " & last.prof.name & " (" &
                                      p.profileDisplayExe(last.prof) & ")"
        else:
          ide.acts[aRerunLast].hint = "Rerun last profile (removed: " & p.lastRunProfile & ")"
      else:
        ide.acts[aRerunLast].hint = "Rerun the last selected build/run profile"
    else:
      ide.acts[aRun].hint = "Compile (if needed) and run"
      ide.acts[aRerunLast].hint = "Rerun the last selected build/run profile"

proc selectBuildProfile*(ide: IdeForm, id: string): bool {.discardable.} =
  ## Switches the active build profile to `id`, updates the displayed target
  ## executable immediately, and remembers the choice in the user settings.
  if ide.project == nil: return false
  if ide.busy:
    ide.fail "Cannot switch build profiles while a build or program is running; use Program Reset first."
    ide.refreshBuildProfiles()
    return false
  let found = ide.project.profileById(id)
  if not found.found:
    ide.fail "Build profile '" & id & "' no longer exists."
    ide.refreshBuildProfiles()
    return false
  let prevActive = ide.project.activeProfile
  if not ide.project.setActiveProfile(id):
    ide.refreshBuildProfiles()
    return false
  # the choice is personal: it goes to the user settings, never into the shared .nimproj
  if not ide.persistProfileState():
    ide.project.activeProfile = prevActive
    ide.refreshBuildProfiles()
    return false
  ide.refreshBuildProfiles()
  ide.actionsDirty = true
  ide.say "Active build profile: " & found.prof.name & " (" & ide.project.profileDisplayExe(found.prof) & ")"
  true

proc syncTestButtons*(ide: IdeForm) =
  ## A project build blocks new tests, but the Tests Stop button only owns tests.
  let testing = ide.testDiscovering or ide.testActive
  ide.messages.tests.setBusy(testing, ide.project != nil and not ide.busy)

proc refreshActions*(ide: IdeForm) =
  ide.restoreSplitPanels()
  ide.syncDesignerChrome()
  let a = ide.acts
  let ed = ide.activeEditor
  let busy = ide.busy
  let hasProject = ide.project != nil
  let isFolder = hasProject and ide.project.isFolder()
  let isManifest = hasProject and not isFolder
  let designer = ide.routeToDesigner
  let codeView = not designer and not (ed != nil and ed.textViewVisible)
  let nimView = ed != nil and ed.isNimFile and codeView  # Nim code is what is shown
  let ro = ed != nil and ed.isExternal       # a read-only file outside the project
  let writable = ed != nil and not ro
  let hasSel = designer and ed.designer.selection.len > 0
  let canCopySel = designer and ed.canCopySelection()
  var hasCompSel = false
  if hasSel:
    for c in ed.designer.selection:
      if c != Control(ed.designedForm):
        hasCompSel = true
        break
  for id in [aNewApp, aOpenProject, aOpenFolder]: a[id].enabled = not busy     # the build belongs to this project
  a[aNewForm].enabled = isManifest
  a[aNewFrame].enabled = isManifest
  a[aNewDataModule].enabled = isManifest
  a[aNewInheritedForm].enabled = isManifest and ide.project.formUnits.len > 0
  a[aSave].enabled = writable
  a[aSaveAs].enabled = writable
  a[aSaveProjectAs].enabled = isManifest
  a[aSaveAll].enabled = hasProject
  a[aRevealFile].enabled = ed != nil or hasProject
  a[aCompareSaved].enabled = ed != nil
  a[aCompareHead].enabled = ed != nil
  a[aLocalHistory].enabled = writable
  a[aClose].enabled = ed != nil
  a[aUndo].enabled = ide.diskStepReady(false) or (writable and (not designer or ed.designer.canUndo))
  a[aRedo].enabled = ide.diskStepReady(true) or (writable and (not designer or ed.designer.canRedo))
  a[aUndoBranches].enabled = writable and codeView
  a[aCut].enabled = writable and (not designer or canCopySel)
  a[aCopy].enabled = ed != nil and (not designer or canCopySel)
  a[aPaste].enabled = writable
  a[aDelete].enabled = writable and (not designer or hasCompSel)
  a[aSelectAll].enabled = ed != nil
  let unlocked = not ide.settings.lockControls    # moving commands do nothing then
  for id in [aAlignDlg, aSizeDlg]: a[id].enabled = hasCompSel and unlocked
  a[aTabOrder].enabled = hasSel
  for e in ide.editors:        # the tab order mode ends when the designer is left
    if e.hasDesigner and e.designer.tabOrderMode and (e != ed or not e.designerVisible):
      e.designer.tabOrderMode = false
  a[aTabOrderBadges].enabled = designer and not ed.isDataModule
  a[aTabOrderBadges].checked = ed != nil and ed.hasDesigner and ed.designer.tabOrderMode
  a[aLockControls].checked = ide.settings.lockControls
  a[aAnchorEditor].enabled = designer and unlocked and not ed.isDataModule and
                             ed.designer.selection.len == 1 and
                             ed.designer.primary != nil and
                             ed.designer.primary != Control(ed.designedForm) and
                             not (ed.designer.primary of NonVisualTile)
  a[aRevertProp].enabled = designer and ide.canRevertProperty      # the Inspector's selected row differs
  a[aRevertComponent].enabled = designer and ide.canRevertComponent
  for id in [aFind, aReplace, aFindNext, aGotoLine]: a[id].enabled = ed != nil
  a[aRecentFiles].enabled = ide.recentFiles.len > 0 or ide.editors.len > 0
  a[aNavBack].enabled = ide.navHistory.canBack
  a[aNavForward].enabled = ide.navHistory.canForward
  a[aFileSymbols].enabled = ed != nil and nimView
  a[aFindUsages].enabled = ed != nil and nimView
  a[aRenameSymbol].enabled = writable and nimView
  a[aIntroduceVar].enabled = writable and nimView and ed.code.hasSelection
  a[aExtractProc].enabled = writable and nimView and ed.code.hasSelection
  a[aMaximizeEditor].checked = ide.focusMode
  a[aMaximizeEditor].enabled = true
  a[aCodeLayout].enabled = not ide.focusMode
  a[aCodeLayout].checked = ide.settings.designLayout.len > 0
  a[aFocusSplit].enabled = ed != nil and ed.isForm and ed.hasDesigner and
    (not ide.focusMode or ide.focusedSplit != nil)
  a[aFocusSplit].checked = ide.focusedSplit != nil
  a[aResetLayout].enabled = true
  for id in [aParamHints, aGotoDef]: a[id].enabled = ed != nil and nimView
  for id in [aCodeComplete, aCodeTemplate]: a[id].enabled = writable and nimView
  a[aFindUnit].enabled = writable
  a[aFindInFiles].enabled = hasProject
  a[aReplaceInFiles].enabled = hasProject
  a[aQuickOpen].enabled = hasProject
  a[aCommandPalette].enabled = true
  a[aHealthCheck].enabled = true
  for id in [aClearTerminalHistory, aClearAllTerminalHistory, aClearClipboardHistory]: a[id].enabled = true
  for i in 0 ..< BookmarkSlots:
    a[ActId(ord(aToggleBookmark0) + i)].enabled = ed != nil and not ed.textViewVisible
    a[ActId(ord(aGotoBookmark0) + i)].enabled = ide.editors.len > 0
  a[aQuickFix].enabled = hasProject and not (ed != nil and ed.textViewVisible) and
                         ide.messages.firstWithFix() >= 0
  a[aToggleView].enabled = ed != nil and ed.isForm
  a[aSplitView].enabled = ed != nil and ed.isForm and ed.hasDesigner
  a[aSwapSplitPanes].enabled = ed != nil and ed.splitView
  a[aViewFormAsText].enabled = ed != nil and ed.isForm and not ed.isExternal
  a[aViewFormAsText].checked = ed != nil and ed.textViewVisible
  a[aSplitView].checked = ed != nil and ed.splitView
  a[aAddToProject].enabled = isManifest
  a[aAddFont].enabled = isManifest
  a[aRemoveFont].enabled = isManifest and ide.project.fonts.len > 0
  a[aRemoveFromProject].enabled = isManifest and writable and not ide.isMainEditor(ed)
  a[aDeleteUnit].enabled = isManifest and not busy and ide.canRemoveUnit(ide.trashTargetUnit())
  a[aViewSource].enabled = hasProject
  a[aConvertForms].enabled = isManifest and not busy and ide.project.nfmFormUnits.len > 0
  a[aViewUnits].enabled = hasProject
  a[aViewForms].enabled = hasProject
  a[aRunParameters].enabled = hasProject
  a[aShowHints].checked = ide.settings.showHints
  a[aNextMessage].enabled = ide.messages.hasJumpTarget()
  a[aProjectOptions].enabled = isManifest
  a[aBuildProfiles].enabled = hasProject and not busy
  a[aFolderTrust].enabled = hasProject and not busy and not ide.testDiscovering
  a[aSwitchProfile].enabled = hasProject and not busy
  a[aToggleProfileFav].enabled = hasProject and not busy
  a[aToggleProfileFav].checked = hasProject and ide.project.activeBuildProfile.favourite
  let canBuild = hasProject and not busy and not ide.testDiscovering
  a[aCompile].enabled = canBuild
  for id in [aBuild, aSyntaxCheck]: a[id].enabled = canBuild
  a[aFormatUnit].enabled = canFormat(ed)
  a[aRun].enabled = canBuild
  a[aRerunLast].enabled = canBuild and ide.project.lastRunProfile.len > 0
  a[aReset].enabled = busy or ide.testDiscovering
  let testIdle = canBuild and not ide.testActive
  ide.syncTestButtons()
  a[aRunTestFile].enabled = testIdle
  a[aRunAllTests].enabled = testIdle
  a[aRerunFailedTests].enabled = testIdle
  a[aViewTests].enabled = hasProject
  if ide.profileCombo != nil:
    ide.profileCombo.enabled = hasProject and not busy
  if ide.profileMenu != nil:
    for item in ide.profileMenu.items:
      if item.action == nil and item.caption != "(no project)" and item.caption != "-":
        item.enabled = hasProject and not busy
  a[aPointer].enabled = designer
  a[aInsertFrame].enabled = designer and isManifest and not ed.isDataModule and ide.project.frameUnits.len > 0
  a[aOpenSourceFrame].enabled = designer and ide.selectedLinkedFrame != nil
  a[aDesignerPreview].enabled = designer and not ed.isDataModule
  for id in [aBringToFront, aSendToBack, aAlignLefts, aAlignTops, aCenterH, aCenterV]:
    a[id].enabled = hasCompSel and (unlocked or id in [aBringToFront, aSendToBack])
  a[aTerminalAllKeys].enabled = defined(posix)
  a[aTerminalAllKeys].checked = ide.settings.terminalKeys == "program"
  a[aSendNextKey].enabled = defined(posix) and ide.terminal != nil and ide.terminal.isRunning
  a[aViewProjectMgr].checked = ide.pnlProject.state != dpHidden
  a[aViewInspector].checked = ide.pnlInspector.state != dpHidden
  a[aViewTree].checked = ide.pnlTree.state != dpHidden
  a[aViewMessages].checked = ide.pnlMessages.state != dpHidden
  a[aViewTodo].checked = ide.pnlTodo.state != dpHidden
  a[aViewGitChanges].checked = ide.pnlGitChanges != nil and ide.pnlGitChanges.state != dpHidden
  a[aViewTerminal].checked = ide.pnlTerminal != nil and ide.pnlTerminal.state != dpHidden
  a[aViewTerminalHistory].checked = ide.terminal != nil and ide.terminal.historyList.visible
  a[aViewClipboard].checked = ide.pnlClipboard != nil and ide.pnlClipboard.state != dpHidden
  for i in 0 ..< 9:
    a[ActId(ord(aPasteClip1) + i)].enabled = ide.pnlClipboard != nil and
      ide.pnlClipboard.state != dpHidden and i < ide.clipboard.entries.len
  a[aViewExplorer].checked = ide.pnlExplorer.state != dpHidden
  a[aViewPalette].checked = ide.pnlPalette.state != dpHidden
  a[aTheme].checked = ide.isDark
  ide.syncViewSwitch()

proc cancelTestScan*(ide: IdeForm) =
  ## Cancel before a close prompt can dispatch the pending run.
  if not ide.testDiscovering: return
  cancelDiscovery()
  ide.testDiscovering = false
  ide.messages.tests.setDiscoveryStatus("")
  ide.say "Tests: discovery stopped"
  ide.refreshActions()

proc flushEditorScans(ide: IdeForm, force = false) =
  # Read the live buffer and caret only when due. No text snapshots or
  # results from an earlier version survive a second edit or a tab switch.
  let active = ide.activeEditor
  if ide.pendingScans.len > 0:
    let now = getMonoTime()
    for ed in ide.editors:
      if ed notin ide.pendingScans: continue
      if not force and (now - ide.pendingScans[ed]).inNanoseconds.float < ide.outlineDelay * 1e9:
        continue
      ide.pendingScans.del ed
      ide.refreshColorSwatches(ed)
      if ed == active: ide.refreshOccurrences(ed)
  # View changes can happen without a caret event. Keep the design trail
  # current even when a scan of the code view is pending.
  if active == nil or active notin ide.pendingScans or not active.codeShown:
    ide.updateBreadcrumbs()

proc sync*(ide: IdeForm) =
  ## Brings all the derived UI state up to date at once (scripts and tests;
  ## the idle hook only does what changed, see `flush`).
  ide.flushEditorScans(force = true)
  ide.refreshTree()
  ide.refreshActions()
  ide.updateStatus()
  ide.updateTabs()
  ide.treeDirty = false
  ide.actionsDirty = false
  let ed = ide.activeEditor
  if ed != nil and ed.hasDesigner and ide.palette.picked.len > 0 and ed.designer.creating.len == 0:
    ide.palette.reset()

proc watchedState(ide: IdeForm): WatchedState =
  ## The few things the action states depend on that nobody tells us about.
  result.msgs = ide.messages.msgs.len
  result.units = if ide.project == nil: -1 else: ide.project.units.len
  result.state = buildState()
  result.prop = ide.inspector.selectedProp     # Revert to Inherited follows the selected row
  let ed = ide.activeEditor
  result.designer = ide.routeToDesigner
  result.hasSel = ed != nil and not result.designer and ed.code.hasSelection

proc flush*(ide: IdeForm) =
  ## The idle hook: refreshes the Object TreeView and the actions only when
  ## something they show changed (the editors tell us, see `hookEditor`).
  let w = ide.watchedState
  if w != ide.watched:
    ide.watched = w
    ide.actionsDirty = true
  ide.updateStatus()
  ide.syncViewSwitch()          # the view can change without an event of ours (F12, a jump)
  ide.flushEditorScans()
  if ide.treeDirty:
    ide.treeDirty = false
    ide.refreshTree()
  if ide.actionsDirty:
    ide.actionsDirty = false
    ide.refreshActions()

proc dropComponent*(ide: IdeForm, className: string): bool {.discardable.} =
  ## Puts a `className` on the current form without the mouse: into the
  ## selected container (else the form), at a default spot that steps down and
  ## right with every control already there. Non-visual classes become tiles.
  let ed = ide.activeEditor
  if ed == nil or not ed.isForm:
    ide.say "Open a form to place components"
    return false
  let ci = classByName(className)
  if ci == nil: return false
  if not ed.hasDesigner:
    ide.say "The form of " & ed.unitName & " could not be loaded"
    return false
  dismissPopups()
  ed.revealDesigner()
  let d = ed.designer
  if d.createControl == nil: return false
  let c = if ci.name == "MainMenu": nil else: d.createControl(className)
  if c == nil:                           # not a control: a tile, added at once
    ed.beginCreate(className)
    return true
  let target = d.targetContainer(c)
  if target == nil:
    c.free()
    if ed.isDataModule:
      ide.say "DataModules hold non-visual components only."
    elif d.primary of PageControl:
      ide.say "Double-click the PageControl to add a page before placing controls."
    else:
      ide.say "Place dock panels directly inside a DockSite and other controls inside its panels."
    return false
  let step = max(d.grid, 8'f32)
  let off = 2 * step + step * float32(target.controlCount mod 10)
  c.setBounds(off, off, c.width, c.height)
  d.insertNew(target, c, className)
  true

# units -----------------------------------------------------------------

proc hookEditor(ide: IdeForm, ed: UnitEditor) =
  ed.setDesignerMenu(ide.designerMenu)
  ed.controlsLocked = ide.settings.lockControls
  ed.onTabOrderModeChanged = proc(e: UnitEditor) =
    const hint = "Click the controls in the order Tab should visit them; Esc ends"
    ide.actionsDirty = true
    if e.designer.tabOrderMode: ide.say hint
    elif ide.status.panels[ord spMessage].text == hint: ide.say ""
  ed.onSelectionChanged = proc(e: UnitEditor) = ide.selectionChanged()
  ed.onModifiedChanged = proc(e: UnitEditor) =
    ide.actionsDirty = true
    ide.gitChangesDirty = true
    ide.updateTabs()
    ide.updateStatus()
  ed.onDesignChanged = proc(e: UnitEditor) =
    when not defined(nimradNoAi): ide.discardDesignRedo(e)
    ide.actionsDirty = true       # not the tree: it shows names and classes, see onStructureChanged
    ide.gitChangesDirty = true
    ide.updateTabs()
  ed.onStructureChanged = proc(e: UnitEditor) = ide.treeDirty = true   # components added, removed, renamed, moved
  ed.onMessage = proc(e: UnitEditor, msg: string) = ide.say msg
  ed.openDescendant = proc(unitName: string): tuple[open: bool, nfm, code: string] =
    let o = ide.editorOf(unitName)
    if o == nil: return (false, "", "")
    let nfm = if o.hasDesigner: o.designNfmText else: ""
    (true, nfm, o.code.text)
  ed.code.onCaretMove = proc(s: Control, line, col: int) =
    when not defined(nimradNoAi):
      if ide.inlineCaret != nil: ide.inlineCaret(ed)
    ide.updateStatus()
    # CodeEdit reports the change first, then the resulting caret move.
    if ed notin ide.pendingScans:
      ide.refreshOccurrences(ed)
      ide.updateBreadcrumbs()
    ide.lspShowLineDiag(ed)
    if tipOpen() and (line >= ed.code.lineCount or callAt(ed.code.lineAt(line), col).name != tipKey()):
      hideTip()                  # the caret left the call the parameter hint is about
  if ide.codeMenu != nil: ed.code.popupMenu = ide.codeMenu
  ed.code.onCtrlClick = proc(c: CodeEdit, line, col: int) =
    # the click moved the caret already; Go to Definition acts on it
    ide.refreshActions()
    let a = ide.acts[aGotoDef]
    if a != nil and a.enabled: a.execute()
  ed.code.onHover = proc(e: CodeEdit, pos: CodePos, area: HoverArea, pt: PointF) =
    ide.lspHover(ed, pos, area)
  ed.code.onHoverEnd = proc(e: CodeEdit) = ide.lspHoverEnd(ed)
  ed.code.onKeyDown = proc(s: Control, key: var Key, shift: ShiftState) =
    # CodeEdit handles these before menu shortcuts.
    let c = CodeEdit(s)
    if ssSuper in shift: return
    when not defined(nimradNoAi):
      # The text view of a form shares this handler and gets no suggestions.
      if ide.inlineKey != nil and c == ed.code:
        ide.inlineKey(ed, key, shift)
        if key == Key(0): return
    let sc = shortcut(normalizeKey(key), shift)
    let undo = ide.acts[aUndo].hasShortcut(sc)
    let redo = ide.acts[aRedo].hasShortcut(sc) or
      (aRedo notin ide.acts.customized and
       (sc == shortcut('y', {ssCtrl}) or sc == shortcut('y', {ssCtrl, ssShift})))
    if ide.changeHistory.len > 0 and (undo or redo):
      if c.inChord: c.cancelChord()
      ide.stepHistory(ed, redo = redo)
      key = Key(0)
      return
    if c.inChord: return
    # Give remapped commands and these Shift combinations precedence over
    # CodeEdit's less specific Ctrl handlers (e.g. Ctrl+Shift+V must not paste).
    for id in ide.acts.customized + {aFindInFiles, aReplaceInFiles, aFindUnit, aIntroduceVar}:
      let act = ide.acts[id]
      if act.hasShortcut(sc):
        key = Key(0)
        if id in {aUndo, aRedo}: ide.refreshActions()
        if act.enabled and act.visible: act.execute()
        return
    # Do not let native editing re-trigger a command (or its Shift/alias
    # variant in CodeEdit) that the user has moved or unbound.
    proc isSuppressedDefault(id: ActId, keySc: Shortcut): bool =
      if keySc in editorDefaults[ord(id)].keys: return true
      case id
      of aRedo:
        keySc == shortcut('y', {ssCtrl}) or keySc == shortcut('y', {ssCtrl, ssShift})
      of aCut:
        keySc == shortcut('x', {ssCtrl, ssShift}) or keySc == shortcut(keyDelete, {ssShift})
      of aCopy:
        keySc == shortcut('c', {ssCtrl, ssShift}) or keySc == shortcut(keyInsert, {ssCtrl})
      of aPaste:
        keySc == shortcut('v', {ssCtrl, ssShift}) or keySc == shortcut(keyInsert, {ssShift})
      of aSelectAll:
        keySc == shortcut('a', {ssCtrl, ssShift})
      of aFind:
        keySc == shortcut('f', {ssCtrl, ssShift})
      of aReplace:
        keySc == shortcut('h', {ssCtrl, ssShift})
      else: false
    if ide.acts.customized != {}:
      for id in ide.acts.customized:
        if id in {aUndo, aRedo, aCut, aCopy, aPaste, aSelectAll, aFind, aFindNext, aReplace,
                  aFindInFiles, aReplaceInFiles, aFindUnit, aIntroduceVar} and
           isSuppressedDefault(id, sc):
          key = Key(0)
          return
  ed.onFormTextEdit = proc() = ide.detachHistory(ed, formText = true)
  ed.code.onChange = proc(s: Control) =
    ide.detachHistory(ed)
    ide.pendingScans[ed] = getMonoTime()
    ed.code.clearDecorations(OccurrencesLayer)
    if ide.onCodeEdit != nil: ide.onCodeEdit(ed)
    when not defined(nimradNoAi):
      if ide.inlineEdit != nil: ide.inlineEdit(ed)
  ed.code.onGutterClick = proc(s: Control, line: int, area: GutterArea,
                               button: MouseButton, handled: var bool) =
    if area == gaMarkers and button == mbLeft and
       ed.code.hasMarker(line, MarkerKind.mkUser1) and
       not (ed.code.hasMarker(line, MarkerKind.mkBookmark) or
            ed.code.hasMarker(line, MarkerKind.mkError) or
            ed.code.hasMarker(line, MarkerKind.mkUser0)):
      if ide.pickColorSwatchAt(ed, line): handled = true
  ed.code.markerPainter = proc(c: Canvas, r: RectF, kind: MarkerKind): bool =
    if kind notin {MarkerKind.mkUser1, MarkerKind.mkUser2}: return false
    let line = ed.code.posAtPoint(r.x, r.y + r.h * 0.5'f32).line
    if kind == MarkerKind.mkUser1:
      # Never obscure bookmarks, build errors, or live LSP diagnostics on the same line
      if ed.code.hasMarker(line, MarkerKind.mkBookmark) or
         ed.code.hasMarker(line, MarkerKind.mkError) or
         ed.code.hasMarker(line, MarkerKind.mkUser0):
        return true
      let sw = ide.colorSwatches.getOrDefault(ed)
      if line notin sw: return true
      let s = clamp(min(r.w, r.h) - 6'f32, 6'f32, 12'f32)
      let box = rectF(r.x + (r.w - s) * 0.5'f32 + 1.5'f32, r.y + (r.h - s) * 0.5'f32, s, s)
      let col = sw[line]
      c.fillRect(box, col)
      c.frameRect(box, swatchOutline((r: col.r, g: col.g, b: col.b), currentTheme().surface), 1)
      return true
    let gd = ide.gitDiffs.getOrDefault(ed)
    if line notin gd: return true
    case gd[line]
    of glAdded:
      c.fillRect(rectF(r.x + 1'f32, r.y + 1'f32, 3'f32, max(r.h - 2'f32, 2'f32)), hex"#22c55e")
    of glModified:
      c.fillRect(rectF(r.x + 1'f32, r.y + 1'f32, 3'f32, max(r.h - 2'f32, 2'f32)), hex"#3b82f6")
    of glDeleted:
      let y = r.y + r.h
      c.fillPolygon([pointF(r.x + 1'f32, y - 7'f32), pointF(r.x + 7'f32, y),
                     pointF(r.x + 1'f32, y)], hex"#ef4444")
    true

proc attachEditor(ide: IdeForm, ed: UnitEditor, sheet: TabSheet) =
  ed.view.align = alClient
  ide.editors.add ed
  ide.sheets.add sheet
  ide.hookEditor ed
  ide.applyEditorOptions ed
  ide.lspOpenEditor ed
  ide.refreshColorSwatches ed
  ide.refreshGitDiff ed
  ide.updateTabs()                           # a second file of one name shows its folder, and so does the first
  ide.pages.activePage = sheet
  ide.bindActive()

proc mainEditor*(ide: IdeForm): UnitEditor =
  for ed in ide.editors:
    if ide.isMainEditor(ed): return ed

proc openUnit*(ide: IdeForm, unitName: string, content = "", preloaded = false): UnitEditor =
  ## Opens (or activates) the editor tab of a unit; nil when there is no such unit.
  if ide.project == nil or unitName.len == 0: return nil
  let isMain = not ide.project.isFolder() and unitName == ide.project.mainEditorName and
               ide.project.findUnit(unitName) < 0
  let i = if isMain: ide.editors.find(ide.mainEditor) else: ide.editorIndex(unitName)
  if i >= 0:
    ide.recordNav()
    ide.pages.activePageIndex = i
    ide.bindActive()
    return ide.editors[i]
  ide.recordNav()
  if ide.project.findUnit(unitName) < 0 and not isMain: return nil
  let sheet = newTabSheet(ide.pages, unitName)
  var ed: UnitEditor
  try:
    if isMain:
      # the program file is not a unit: the editor gets a one-unit project of its own
      let p = ide.project
      let shadow = Project(filePath: p.filePath, name: p.name, mainFile: p.mainFile,
                           units: @[ProjectUnit(name: unitName, nimPath: p.mainFile)])
      ed = newUnitEditor(shadow, unitName, sheet, content, preloaded)
    else:
      ed = newUnitEditor(ide.project, unitName, sheet, content, preloaded)
  except CatchableError as e:
    sheet.free()
    ide.fail "Cannot open " & unitName & ": " & e.msg
    return nil
  ide.attachEditor(ed, sheet)
  ide.say(if ed.notUtf8: "Opened " & unitName & " read-only: it is not UTF-8 text"
          else: "Opened " & unitName)
  ed

proc externalKey(path: string): string =
  let real = try: expandFilename(path) except OSError: normalizedPath(absolutePath(path))
  when defined(windows) or defined(macosx): real.toLowerAscii
  else: real

proc openExternalFile*(ide: IdeForm, filePath: string, title = "",
                       content = "", preloaded = false): UnitEditor =
  ## Opens (or activates) a read-only tab of a file outside the project (a
  ## nimvcl or standard library unit); nil when the file is not there or cannot
  ## be read. A file that is a unit of the project opens as that unit. The same
  ## file is one tab, whichever way its path is spelled. `title` replaces the
  ## tab's usual `<file> [RO]` label. With `preloaded` the tab shows `content`, the
  ## bytes the caller already read and checked, instead of reading the file again.
  if filePath.len == 0 or not fileExists(filePath): return nil
  let path = normalizedPath(absolutePath(filePath))
  if ide.project == nil or not ide.project.isFolder() or
     resolveContainedPath(ide.project.rootDir, path).len > 0:
    let unit = ide.unitOfFile(path)
    if unit.len > 0: return ide.openUnit(unit)
  let key = externalKey(path)
  for i, e in ide.editors:
    if e.isExternal and externalKey(e.externalPath) == key:
      ide.pages.activePageIndex = i
      ide.bindActive()
      return e
  # a label of its own when another read-only tab has the same file name
  var label = if title.len > 0: title else: path.extractFilename & " [RO]"
  for e in ide.editors:
    if title.len == 0 and e.isExternal and e.unitName == label:
      label = path.parentDir.extractFilename / path.extractFilename & " [RO]"
      break
  let sheet = newTabSheet(ide.pages, label)
  var ed: UnitEditor
  try:
    ed = newExternalEditor(sheet, path, label, content, preloaded)
  except CatchableError as e:
    sheet.free()
    ide.fail "Cannot open " & path & ": " & e.msg
    return nil
  ide.attachEditor(ed, sheet)
  if ed.hasMarkdownPreview:
    ed.onLinkClick = proc(href: string) =
      let trimmed = href.strip()
      if trimmed.len == 0: return
      if trimmed.startsWith("http://") or trimmed.startsWith("https://"):
        ide.say "External link: " & trimmed
        return
      let cleanPath =
        if '#' in trimmed: trimmed[0 ..< trimmed.find('#')]
        else: trimmed
      if cleanPath.len == 0: return
      if cleanPath.isAbsolute or ':' in cleanPath or '\0' in cleanPath or
          cleanPath.startsWith("\\") or languageForFile(cleanPath) != "markdown":
        ide.say "Only relative Markdown links can be opened: " & cleanPath
        return
      let target = normalizedPath(ed.externalPath.parentDir / cleanPath)
      var data = ""
      if not readSource(target, data) or '\0' in data:
        ide.say "Cannot open binary, oversized or unreadable file: " & cleanPath
        return
      let linked = ide.openExternalFile(target, content = data, preloaded = true)
      if linked != nil: linked.showMarkdownPreview(true)
  ide.say "Opened " & path & " (read-only)"
  ed

proc ensureFolderFormUnit(ide: IdeForm, nimPath, nifPath: string): string =
  ## Registers `nimPath` in the active folder project if needed and attaches
  ## its recognized paired `.nif` form metadata so the designer/form-text
  ## views can open it. Returns the unit name.
  let p = ide.project
  let u = p.registerFolderFile(nimPath)
  let relNif = normalizeRelPath(relPosix(nifPath, p.rootDir))
  let idx = p.findUnit(u.name)
  if idx >= 0 and (not p.units[idx].isForm or p.units[idx].nfmPath != relNif):
    p.units[idx].isForm = true
    p.units[idx].nfmPath = relNif
    p.units[idx].formType = formTypeOfNfm(nifPath)
  u.name

proc openWorkspaceFile*(ide: IdeForm, path: string): UnitEditor =
  ## Shared entry point for opening a file within the active workspace.
  ## - In folder projects, in-root text files open editable (non-`.nim`
  ##   files are lazily registered in `project.units`), recognized paired
  ##   `.nif` files route to their paired form unit's form-text view,
  ##   binary/NUL/oversized/unreadable files are refused, and files outside
  ##   the workspace (including escaping symlinks) open read-only external.
  ## - In `.nimproj` projects, existing units open editable, form files open
  ##   their unit's form-text view, and external files open read-only.
  if path.len == 0: return nil
  if ide.project == nil:
    if not fileExists(path): return nil
    let lang = languageForFile(path)
    if lang == "nim":
      return ide.openExternalFile(path)
    var data = ""
    if not readSource(path, data) or '\0' in data:
      ide.say "Cannot open binary, oversized or unreadable file: " & path.extractFilename
      return nil
    return ide.openExternalFile(path, content = data, preloaded = true)
  if not ide.project.isFolder():
    let unit = ide.unitOfFile(path)
    if unit.len > 0:
      return ide.openUnit(unit)
    if isFormFile(path):
      let formUnit = ide.project.unitOfFormFile(path)
      if formUnit.len > 0:
        let ed = ide.openUnit(formUnit)
        if ed == nil: return nil
        discard ed.viewFormAsText(preferFile = true)
        ide.applyEditorOptions ed
        return ed
    if fileExists(path):
      let lang = languageForFile(path)
      var data = ""
      if lang != "nim" and (not readSource(path, data) or '\0' in data):
        ide.say "Cannot open binary, oversized or unreadable file: " & path.extractFilename
        return nil
      return ide.openExternalFile(path, content = data, preloaded = lang != "nim")
    return nil

  # Folder project
  let p = ide.project
  let absPath = if path.isAbsolute: normalizedPath(path) else: normalizedPath(p.rootDir / path)
  let resolved = resolveContainedPath(p.rootDir, absPath)
  if resolved.len == 0:
    if fileExists(absPath):
      let lang = languageForFile(absPath)
      if lang != "nim":
        var extData = ""
        if not readSource(absPath, extData) or '\0' in extData:
          ide.say "Cannot open binary, oversized or unreadable file: " & absPath.extractFilename
          return nil
        return ide.openExternalFile(absPath, content = extData, preloaded = true)
      return ide.openExternalFile(absPath)
    return nil

  var data = ""
  if not readSource(resolved, data) or '\0' in data:
    ide.say "Cannot open binary, oversized or unreadable file: " & path.extractFilename
    return nil

  if isFormFile(resolved):
    var formUnit = p.unitOfFormFile(resolved)
    if formUnit.len > 0:
      let ed = ide.openUnit(formUnit)
      if ed == nil: return nil
      discard ed.viewFormAsText(preferFile = true)
      ide.applyEditorOptions ed
      return ed
    var pairedNim = ""
    let siblingNim = resolved.changeFileExt(".nim")
    if fileExists(siblingNim) and isRecognizedFormPair(p.rootDir, siblingNim, resolved):
      pairedNim = resolveContainedPath(p.rootDir, siblingNim)
    else:
      for u in p.units:
        if not isNimFilePath(u.nimPath): continue
        let cand = p.nimPathOf(u)
        if isRecognizedFormPair(p.rootDir, cand, resolved):
          pairedNim = resolveContainedPath(p.rootDir, cand)
          break
    if pairedNim.len > 0:
      formUnit = ide.ensureFolderFormUnit(pairedNim, resolved)
      let ed = ide.openUnit(formUnit)
      if ed == nil: return nil
      discard ed.viewFormAsText(preferFile = true)
      ide.applyEditorOptions ed
      return ed
    # Unpaired .nif: fall through to open as editable text.

  let u = p.registerFolderFile(resolved)
  if isNimFilePath(resolved):
    let pairedNif = findPairedForm(p.rootDir, resolved)
    if pairedNif.len > 0:
      let idx = p.findUnit(u.name)
      let fullNif = p.resolve(pairedNif)
      if idx >= 0 and (not p.units[idx].isForm or p.units[idx].nfmPath != pairedNif):
        p.units[idx].isForm = true
        p.units[idx].nfmPath = pairedNif
        p.units[idx].formType = formTypeOfNfm(fullNif)
  ide.openUnit(u.name, content = data, preloaded = true)

proc openMain*(ide: IdeForm): UnitEditor =
  ## Project > View Source: the program file in the editor.
  if ide.project == nil: return nil
  if ide.project.isFolder():
    if not ide.project.hasMainFile():
      ide.say "No Nim main file found. Open a .nim file or choose Set as Main File in Project Manager."
      return nil
    return ide.openWorkspaceFile(ide.project.mainPath())
  ide.openUnit(ide.project.mainEditorName)

proc afterMainEdit*(ide: IdeForm, ed: UnitEditor) =
  if ed != nil: ed.reloadFromDisk()

proc replaceAllCode*(code: CodeEdit, text: string): bool =
  ## Replaces the whole text with `text` as one undo step; the caret and the
  ## scroll position stay where they were (clamped to the new text). False when
  ## nothing changed (same text or read-only).
  if code.readOnly or code.text == text: return false
  let caret = code.caretPos
  let sx = code.scrollPosX
  let sy = code.scrollPosY
  let last = max(code.lineCount - 1, 0)
  code.beginUndoGroup()
  try:
    result = code.replaceRange((0, 0), (last, code.lineAt(last).len), text)
  finally:
    code.endUndoGroup()
  let line = clamp(caret.line, 0, max(code.lineCount - 1, 0))
  code.caretPos = (line, clamp(caret.col, 0, code.lineAt(line).len))
  code.scrollTo(sx, sy)                # clamped by the control to the new extent

proc formatEditor*(ide: IdeForm, ed: UnitEditor): tuple[ok: bool, changed: bool, error: string] =
  ## Runs the formatter of the settings on the unit's code (one undo step) and
  ## waits for it: only for Save, which must finish the file before anything
  ## reads it. The wait is bounded (`SaveFormatTimeoutMs`) and never waits for
  ## toolchain discovery. Edit > Format Unit uses `formatActiveUnit` instead.
  if ed == nil or ed.isExternal or ed.code.readOnly:
    return (false, false, "The unit is read-only")
  if not ed.isNimFile:
    return (false, false, ed.unitName & " is not a Nim source file")
  let kind = parseFormatterKind(ide.settings.formatter)
  if kind == fkNone:
    return (false, false, "No formatter is selected (Tools > Options > Toolchain & Lint)")
  let r = formatNimSource(ed.code.text, kind, ide.settings.editorTabWidth,
                          timeoutMs = SaveFormatTimeoutMs, cachedLookup = true)
  if not r.ok: return (false, false, r.error)
  (true, replaceAllCode(ed.code, r.text), "")

proc formatActiveUnit*(ide: IdeForm): bool =
  ## Edit > Format Unit: the code of the active unit through `nimpretty` or
  ## `nph` (Tools > Options), as one undo step. The formatter runs in a worker
  ## thread (`formatjob`), so the IDE keeps taking input; the result is applied
  ## only while the unit still holds exactly the text that was formatted,
  ## otherwise it is dropped and reported. A Save of the unit cancels the running
  ## job; closing the unit drops its result. True when the job started;
  ## false (reported) when the tab is read-only, no formatter is set, a format
  ## is still running or the formatter cannot start.
  let ed = ide.activeEditor
  if ed == nil: return false
  if ed.isExternal or ed.code.readOnly:
    ide.say ed.unitName & " is read-only"
    return false
  if not ed.isNimFile:
    ide.say ed.unitName & " is not a Nim source file"
    return false
  let kind = parseFormatterKind(ide.settings.formatter)
  if kind == fkNone:
    ide.fail "Cannot format " & ed.unitName & ": No formatter is selected (Tools > Options > Toolchain & Lint)"
    return false
  let name = ed.unitName
  let onDone = proc(source: string, r: FormatResult) =
    ide.actionsDirty = true
    if r.cancelled: return                    # whoever cancelled it said why
    if ide.editors.find(ed) < 0:
      return                                  # the tab was closed meanwhile
    if not r.ok:
      ide.fail "Cannot format " & name & ": " & r.error
      return
    if ed.code.text != source or ed.code.readOnly:
      ide.say "Format of " & name & " dropped: the text changed while formatting"
      return
    let changed = replaceAllCode(ed.code, r.text)
    ide.say (if changed: "Formatted " & name else: name & " is already formatted")
  var started = false
  try:
    started = startFormatJob(ed.code.text, kind, ide.settings.editorTabWidth, onDone, tag = name)
  except CatchableError as e:
    ide.fail "Cannot format " & name & ": " & e.msg
    return false
  if not started:
    ide.say "Still formatting " & formatJobTag()
    return false
  # nimpretty is looked up through the toolchain discovery, which can take a
  # few seconds on the first use: say so instead of a bare "Formatting..."
  if kind == fkNimpretty and toolchainWarming():
    ide.say "Finding the Nim toolchain, then formatting " & name & "..."
  else:
    ide.say "Formatting " & name & "..."
  true

proc unitFormText(ide: IdeForm, u: ProjectUnit): string =
  ## Use pending edits or the saved file. Serializing a clean inherited
  ## designer would require its ancestor even while recreating that file.
  let openEd = ide.editorOf(u.name)
  if openEd != nil and openEd.isForm:
    let pending = openEd.pendingFormText()
    if pending.len > 0: return pending
  let f = ide.project.nfmPathOf(u)
  if f.len > 0 and fileExists(f):
    try: readFile(f) except CatchableError: ""
  else: ""

proc openDescendants(ide: IdeForm, unitName: string): seq[tuple[ed: UnitEditor, pending: string]] =
  ## Open form editors that inherit from or embed `unitName` (directly or
  ## transitively through closed intermediate units), ordered so every frame
  ## and ancestor precedes its hosts and descendants.
  result = @[]
  if ide.project == nil: return
  var pathToUnit = initTable[string, string]()
  for u in ide.project.units:
    if u.isForm and u.nfmPath.len > 0:
      pathToUnit[canonicalPath(ide.project.nfmPathOf(u))] = u.name
  var dependents = initTable[string, seq[string]]()
  template addEdge(src, dst: string) =
    if src.len > 0 and dst.len > 0 and src != dst:
      let list = dependents.mgetOrPut(src, @[])
      if dst notin list:
        dependents[src].add dst
  for u in ide.project.units:
    if u.ancestor.len > 0:
      addEdge(u.ancestor, u.name)
    if not u.isForm or u.nfmPath.len == 0: continue
    let nfmFile = ide.project.nfmPathOf(u)
    try:
      let src = ide.unitFormText(u)
      if src.len == 0: continue
      for frameKey in nfmFrameSources(src, nfmFile):
        if frameKey in pathToUnit:
          addEdge(pathToUnit[frameKey], u.name)
    except CatchableError: discard
  # Collect all transitively affected units (open or closed).
  var affected = initHashSet[string]()
  var queue: seq[string] = @[unitName]
  var qi = 0
  while qi < queue.len:
    let cur = queue[qi]
    inc qi
    if cur notin dependents: continue
    for dep in dependents[cur]:
      if dep == unitName or dep in affected: continue
      affected.incl dep
      queue.add dep
  if affected.len == 0: return
  # Topologically order affected units so frames/ancestors refresh before hosts.
  var indeg = initTable[string, int]()
  for name in affected: indeg[name] = 0
  for name in affected:
    if name notin dependents: continue
    for dep in dependents[name]:
      if dep in affected: indeg[dep] = indeg[dep] + 1
  var ready: seq[string] = @[]
  for name in affected:
    if indeg[name] == 0: ready.add name
  var order: seq[string] = @[]
  var ri = 0
  while ri < ready.len:
    let cur = ready[ri]
    inc ri
    order.add cur
    if cur notin dependents: continue
    for dep in dependents[cur]:
      if dep in affected:
        indeg[dep] = indeg[dep] - 1
        if indeg[dep] == 0: ready.add dep
  for name in affected:
    if name notin order: order.add name
  for name in order:
    let k = ide.editorOf(name)
    if k != nil and k.isForm:
      result.add (k, k.pendingDesign())

proc saveEditor*(ide: IdeForm, ed: UnitEditor) =
  ## Saves one unit. When its form file is about to change, the open forms that
  ## inherit from it are rebuilt on top of the new file afterwards (see
  ## `UnitEditor.rebaseOnAncestor`); their own unsaved form changes are taken
  ## before the file is written, so they are kept.
  if ed.isExternal: return      # read-only: nothing to write
  # a Format Unit still running for this unit would answer for text that is
  # about to be saved: drop it, the save is complete before anything reads the file
  if formatJobTag() == ed.unitName:
    cancelFormatJob()
    ide.say "Format of " & ed.unitName & " cancelled by Save"
  if ide.settings.formatOnSave and canFormat(ed) and ed.code.modified and
     parseFormatterKind(ide.settings.formatter) != fkNone:
    let r = ide.formatEditor(ed)   # a failure never blocks the save
    if not r.ok: ide.say "Not formatted: " & r.error.splitLines()[0]
  let wasModified = ed.modified
  # Snapshot before the ancestor changes. UnitEditor applies pending form text
  # before it reconciles handler bindings and code.
  var kids = if ed.isForm and ed.mayWriteForm: ide.openDescendants(ed.unitName) else: @[]
  var saveErr: ref CatchableError
  try: ed.save()
  except CatchableError as e: saveErr = e
  if kids.len > 0 and ed.formPublished:
    # The form file is on disk, so the descendants inherit from it now, whether or not
    # the rest of the save (the code) reached the disk: a retry writes no form again.
    for (k, pending) in kids: k.rebaseOnAncestor(pending)
    kids.setLen 0
  # Also after a failed save: a form file it did publish may have been replaced
  # since, and its unsaved state is already cleared. Every file the save wrote is
  # checked before the error leaves; those that are not intact stay unsaved.
  let broken = ed.savedIntact
  if saveErr != nil:
    if broken.len > 0: saveErr.msg.add "; " & broken
    raise saveErr
  if broken.len > 0:              # those files stay unsaved, and so does their copy
    raise newException(IOError, broken)
  ide.recoveryForget ed           # the saved text is on disk now
  ide.recordHistory ed
  ide.todoDirty = true
  ide.gitChangesDirty = true
  ide.refreshGitDiff ed
  ide.lspNotifySaved ed
  if wasModified and ide.settings.checkOnSave and not lspReady():
    ide.checkOnSavePending = true      # `runCheckOnSave` once the IDE is idle
  for (k, pending) in kids: k.rebaseOnAncestor(pending)

proc closeEditor*(ide: IdeForm, ed: UnitEditor, promptSave = true): bool
proc trySave*(ide: IdeForm, ed: UnitEditor): bool

proc resolveMissing*(ide: IdeForm, ed: UnitEditor): bool =
  ## A unit whose files were loaded and have vanished from disk (deleted outside,
  ## a branch switch) is never written again silently: asks Recreate, Locate or
  ## Close (`askMissing`; no hook counts as Cancel). True only when the files may
  ## be written now (Recreate); the editor is then ready for `save`. Locate puts
  ## a copy at the expected path and lets the disk poll take it; Close drops the
  ## tab and its unsaved edits.
  let gone = ed.vanishedFiles
  if gone.len == 0: return true
  let choice = if ide.askMissing == nil: mcCancel else: ide.askMissing(ed.unitName, gone)
  # The parent folders may have changed too (one replaced by a link that leads
  # out of the workspace, say): checked again before anything is made there.
  proc prepare(f: string): bool =
    if ide.project != nil and ide.project.isFolder() and
       not isInsideWorkspace(ide.project.rootDir, f):
      ide.fail "Cannot restore " & f.extractFilename & ": it resolves outside workspace root"
      return false
    try:
      createDir f.parentDir
      result = true
    except CatchableError as e:
      ide.fail "Cannot restore " & f.extractFilename & ": " & e.msg
  case choice
  of mcRecreate:
    for f in gone:
      if not prepare(f): return false
    ed.recreateVanished()
    result = true
  of mcLocate:
    if ide.pickFile == nil: return false
    for f in gone:
      let src = ide.pickFile("Locate " & f.extractFilename, @[("All files", "*")])
      if src.len == 0 or not prepare(f): return false
      try:
        # Staged beside the destination and published only while nothing is
        # there: the file may have come back (a branch switch) while the picker was open.
        if not writeFileAtomicNew(f, readFile(src)):
          ide.fail f.extractFilename & " is on disk again (kept as it is): not replaced by the located copy"
          return false
      except CatchableError as e:
        ide.fail "Cannot restore " & f.extractFilename & ": " & e.msg
        return false
    ide.say "Located " & ed.unitName
  of mcClose:
    discard ide.closeEditor(ed, promptSave = false)
  of mcCancel:
    ide.sayWarning ed.unitName & " is missing on disk: not saved"

proc isCompiling(ide: IdeForm): bool =
  ide.buildPhase in {bpCompiling, bpCompilingForRun, bpRetrying,
                     bpRetryingForRun, bpChecking}

proc hasUnwatchedFiles(ide: IdeForm): bool =
  ## An open editor shows a file outside the watched project folder (an
  ## external tab, a unit kept elsewhere): the watcher cannot see it change.
  if ide.project == nil: return ide.editors.len > 0
  let root = normalizedPath(absolutePath(ide.project.dir))
  for ed in ide.editors:
    for f in ed.watchedFiles:
      let nf = normalizedPath(absolutePath(f))
      if not (nf.len > root.len and nf[root.len] in {'/', '\\'} and
              cmpPaths(nf[0 ..< root.len], root) == 0):
        return true

proc effectiveDiskCheckDelay*(ide: IdeForm): float =
  ## Effective periodic poll interval: `0.0` always means every idle; when OS
  ## file watching is active and covers every open file, backs off to
  ## `safetyPollDelay` (slow safety poll); otherwise uses `diskCheckDelay`.
  if ide.diskCheckDelay <= 0.0: return 0.0
  if ide.fileWatchActive and not ide.hasUnwatchedFiles:
    max(ide.diskCheckDelay, ide.safetyPollDelay)
  else: ide.diskCheckDelay

proc editorMatchesWatchPaths(ed: UnitEditor, normPaths: seq[string]): bool =
  for f in ed.watchedFiles:
    let nf = normalizedPath(absolutePath(f))
    for p in normPaths:
      if cmpPaths(nf, p) == 0: return true
      # Directory move/delete: event path `p` is an ancestor directory of `nf`
      if nf.len > p.len and nf[p.len] in {'/', '\\'} and
         cmpPaths(nf[0 ..< p.len], p) == 0:
        return true
  false

proc checkDiskChanges*(ide: IdeForm, force = false, onlyPaths: seq[string] = @[]): int =
  ## Checks open files for external changes (another editor, `git checkout`,
  ## a coding agent). Driven immediately (debounced) by the OS file watcher,
  ## by fallback polling when watching cannot start, and by a slow safety poll.
  ## When `onlyPaths` is non-empty, only editors whose files match those paths
  ## are inspected; the reload/conflict/R12 missing-file logic is shared.
  ## Gives how many editors were reloaded.
  if ide.checkingDiskChanges: return 0
  let now = epochTime()
  let compiling = ide.isCompiling
  let delay = ide.effectiveDiskCheckDelay
  if not force and (compiling or now - ide.lastDiskCheck < delay): return 0
  if onlyPaths.len == 0:
    ide.lastDiskCheck = now
  inc ide.diskCheckRuns
  ide.checkingDiskChanges = true
  defer: ide.checkingDiskChanges = false
  var normPaths: seq[string]
  for p in onlyPaths:
    if p.len > 0: normPaths.add normalizedPath(absolutePath(p))
  let eds = ide.editors
  for ed in eds:
    if ide.editors.find(ed) < 0: continue            # closed meanwhile
    if normPaths.len > 0 and not editorMatchesWatchPaths(ed, normPaths): continue
    if ed.newlyVanished.len > 0:
      # remembered so a branch switch cannot bring the files back unnoticed
      if ide.resolveMissing(ed) and ide.editors.find(ed) >= 0: discard ide.trySave(ed)
      if ide.editors.find(ed) < 0: continue
    let ch = ed.diskChanged
    if not (ch.nim or ch.nfm): continue
    # unsaved form changes of a descendant are taken before the ancestor is read
    let kids = if ch.nfm and ed.isForm and not ed.designModified: ide.openDescendants(ed.unitName) else: @[]
    let r = ed.reloadCleanFromDisk()
    if r.nim or r.nfm:
      inc result
      if r.nfm:
        for (k, pending) in kids: k.rebaseOnAncestor(pending)
      if r.nim:
        ide.refreshColorSwatches ed
        ide.refreshGitDiff ed
      if ed.isExternal:
        ide.lspSyncEditorNow ed
      else:
        ide.todoDirty = true
        ide.lspNotifySaved ed
      ide.gitChangesDirty = true
      if ide.outlineEd == ed: ide.outlineVersion = -1   # the Code Explorer follows at the next idle
      ide.treeDirty = true
      ide.actionsDirty = true
      ide.updateTabs()
      ide.say "Reloaded " & ed.unitName & " from disk"
    if ed.diskConflict:
      ide.sayWarning ed.unitName & " changed on disk (unsaved edits kept)"

proc syncDiskPollTimer*(ide: IdeForm) =
  ## Keeps `ide.diskPollTimer` aligned with `effectiveDiskCheckDelay` (fallback
  ## polling when watching is inactive, or the slow safety poll while active).
  ## Disabled when delay <= 0 or when no project/editor is open.
  let delay = ide.effectiveDiskCheckDelay
  if delay <= 0.0 or (ide.project == nil and ide.editors.len == 0):
    if ide.diskPollTimer != nil: ide.diskPollTimer.enabled = false
    return
  let ms = clamp(int(round(delay * 1000.0)), 50, 3_600_000)
  if ide.diskPollTimer == nil:
    ide.diskPollTimer = newTimer(nil, ms)
    ide.diskPollTimer.onTimer = proc(s: Timer) =
      ide.syncDiskPollTimer()
      discard ide.checkDiskChanges()
  elif ide.diskPollTimer.interval != ms:
    ide.diskPollTimer.interval = ms
  if not ide.diskPollTimer.enabled:
    try: ide.diskPollTimer.enabled = true
    except CatchableError: discard

proc refreshProject*(ide: IdeForm)

proc rescanFolder*(ide: IdeForm) =
  ## Reads the folder workspace's files again; the units of open editors stay,
  ## also when their file is gone.
  var open: seq[string] = @[]
  for ed in ide.editors:
    if not ed.isExternal: open.add ed.unitName
  ide.project.refreshFolderFiles(open)

proc folderWatchNeedsRescan(ide: IdeForm, all: bool, paths: openArray[string]): bool =
  ## True when a watcher batch for a folder project could change filesystem
  ## membership (overflow, or any added/removed/changed directory or file entry).
  if ide.project == nil or not ide.project.isFolder(): return false
  if all: return true
  let root = ide.project.rootDir
  var kinds = initTable[string, FolderEntryKind]()
  for e in ide.project.folderIndex.entries: kinds[e.relativePath] = e.kind
  for absPath in paths:
    if absPath.len == 0: continue
    let rel = normalizeRelPath(relPosix(absPath, root))
    if rel.len == 0 or rel.startsWith("..") or isBelowIgnoredDir(rel): continue
    if rel in kinds:
      let there = if kinds[rel] == fekDir: dirExists(absPath) else: fileExists(absPath)
      if not there: return true
    elif dirExists(absPath):
      # links to folders are not listed, nor folders skipped by name
      if not symlinkExists(absPath) and not isIgnoredDirName(rel.extractFilename): return true
    elif fileExists(absPath) and resolveContainedPath(root, absPath).len > 0:
      return true
  false

proc flushFileWatch*(ide: IdeForm) =
  ## Runs the coalesced watcher batch through `checkDiskChanges` (and refreshes
  ## git branch state when `.git/` changed). For folder projects, also rescans
  ## directory membership on additions, removals, renames, or overflow. Deferred
  ## while compiling, while a build/run is busy (for folder projects), or while
  ## another disk check (e.g. a modal missing-file prompt) is already running.
  if ide.watchDebounceTimer != nil:
    ide.watchDebounceTimer.enabled = false
  if not ide.watchPendingAll and not ide.watchPendingGit and ide.watchPendingPaths.len == 0:
    ide.watchDeferred = false
    ide.watchFirstEventAt = 0.0
    return
  let folderBusy = ide.project != nil and ide.project.isFolder() and ide.busy
  if ide.isCompiling or ide.checkingDiskChanges or folderBusy:
    ide.watchDeferred = true
    return
  let all = ide.watchPendingAll or ide.watchPendingGit
  let overflow = ide.watchPendingAll
  let gitChanged = ide.watchPendingGit
  let paths = move ide.watchPendingPaths
  ide.watchPendingPaths.setLen 0
  ide.watchPendingAll = false
  ide.watchPendingGit = false
  ide.watchDeferred = false
  ide.watchFirstEventAt = 0.0
  if all:
    discard ide.checkDiskChanges(force = true)
  elif paths.len > 0:
    discard ide.checkDiskChanges(force = true, onlyPaths = paths)
  if ide.project != nil and ide.project.isFolder() and ide.folderWatchNeedsRescan(overflow, paths):
    ide.rescanFolder()
    ide.refreshProject()
  if gitChanged:
    ide.refreshGitBranch()
  ide.gitChangesDirty = true

proc onFileWatchBatch*(ide: IdeForm, batch: WatchBatch) =
  ## UI-thread consumer for dmon batches: merges paths and arms/restarts the
  ## short debounce timer (capped at `DefaultWatchMaxCoalesceMs`).
  if ide.project == nil: return
  let root = ide.project.dir
  if batch.overflow: ide.watchPendingAll = true
  if batch.gitChanged: ide.watchPendingGit = true
  if not ide.watchPendingAll:
    for rel in batch.paths:
      if rel.len == 0: continue
      if isRelevantGitPath(rel):
        ide.watchPendingGit = true
        continue
      let absPath = normalizedPath(root / rel)
      if absPath notin ide.watchPendingPaths:
        ide.watchPendingPaths.add absPath
        if ide.watchPendingPaths.len > 128:
          ide.watchPendingAll = true
          ide.watchPendingPaths.setLen 0
          break
  if not ide.watchPendingAll and not ide.watchPendingGit and ide.watchPendingPaths.len == 0:
    return
  let now = epochTime()
  if ide.watchFirstEventAt == 0.0:
    ide.watchFirstEventAt = now
  let debounceMs = max(ide.watchDebounceMs, 0)
  let elapsedMs = int((now - ide.watchFirstEventAt) * 1000.0)
  if debounceMs == 0 or elapsedMs >= DefaultWatchMaxCoalesceMs:
    ide.flushFileWatch()
    return
  let waitMs = min(debounceMs, max(DefaultWatchMaxCoalesceMs - elapsedMs, 10))
  if ide.watchDebounceTimer == nil:
    ide.watchDebounceTimer = newTimer(nil, waitMs)
    ide.watchDebounceTimer.onTimer = proc(s: Timer) =
      ide.flushFileWatch()
  else:
    ide.watchDebounceTimer.enabled = false
    ide.watchDebounceTimer.interval = waitMs
  try:
    ide.watchDebounceTimer.enabled = true
  except CatchableError:
    ide.flushFileWatch()

proc extraIgnoreForProject(p: Project): string =
  if p == nil or p.outputDir.len == 0: return ""
  let outDir = p.outputDir.strip()
  if outDir.len == 0 or isAbsolute(outDir): return ""
  let norm = normalizeWatchRel(outDir)
  if norm.len == 0 or norm == "." or norm.startsWith(".."): return ""
  norm

proc stopFileWatch*(ide: IdeForm, shutdown = false) =
  ## Stops watching the project directory and clears pending watch state.
  ## When `shutdown` is true, also frees timers and joins dmon's thread.
  if ide.watchDebounceTimer != nil:
    ide.watchDebounceTimer.enabled = false
    if shutdown:
      ide.watchDebounceTimer.free()
      ide.watchDebounceTimer = nil
  if ide.diskPollTimer != nil:
    ide.diskPollTimer.enabled = false
    if shutdown:
      ide.diskPollTimer.free()
      ide.diskPollTimer = nil
  ide.watchPendingPaths.setLen 0
  ide.watchPendingAll = false
  ide.watchPendingGit = false
  ide.watchFirstEventAt = 0.0
  ide.watchDeferred = false
  ide.fileWatchActive = false
  setWatchHandler(nil)
  if shutdown:
    shutdownFileWatch()
  else:
    filewatch.stopFileWatch()

proc startFileWatch*(ide: IdeForm): bool {.discardable.} =
  ## Starts recursive OS watching on the open project directory. Falls back to
  ## periodic polling (`fileWatchActive == false`) when unavailable or failed.
  ide.stopFileWatch(shutdown = false)
  if ide.project == nil:
    ide.syncDiskPollTimer()
    return false
  setWatchHandler(proc(batch: WatchBatch) = ide.onFileWatchBatch(batch))
  let ok = filewatch.startFileWatch(ide.project.dir, extraIgnoreForProject(ide.project))
  ide.fileWatchActive = ok
  if not ok:
    setWatchHandler(nil)
  ide.syncDiskPollTimer()
  ok

proc pollDiskIdle*(ide: IdeForm) =
  ## Idle hook: flushes watch events deferred during a build or modal check,
  ## and runs the fallback / slow safety poll when due.
  let folderBusy = ide.project != nil and ide.project.isFolder() and ide.busy
  if ide.watchDeferred and not ide.isCompiling and not ide.checkingDiskChanges and not folderBusy:
    ide.flushFileWatch()
  discard ide.checkDiskChanges()

proc trySave*(ide: IdeForm, ed: UnitEditor): bool =
  ## `saveEditor`, but a failure (read-only file, disk full) is reported and
  ## gives false instead of raising. A file that someone else changed since it was
  ## read is only overwritten when `askOverwrite` agrees; if not, nothing is
  ## written and the answer is false (a failed save).
  if ed.isExternal: return true         # read-only: nothing to save
  if ide.project != nil and ide.project.isFolder():
    let targetPath = ide.editorFilePath(ed)
    # a file that is gone still belongs here (`resolveMissing` below)
    if targetPath.len > 0 and not isInsideWorkspace(ide.project.rootDir, targetPath):
      ide.fail "Cannot save " & ed.unitName & ": file resolves outside workspace root"
      return false
  if ed.vanishedFiles.len > 0:
    # Recreate saves below; Locate, Close and Cancel write nothing
    if not ide.resolveMissing(ed): return false
  # What the user is asked about is captured now and is all the answer covers:
  # a change during the prompt, also to a file it did not name, stops the save.
  let seen = ed.diskConflicts
  if seen.len > 0:
    var names: seq[string]
    for c in seen: names.add c.path.extractFilename
    let what = names.join(" and ")
    if ide.askOverwrite == nil or not ide.askOverwrite(what & " changed on disk. Overwrite?"):
      ide.sayWarning "Not saved: " & what & " changed on disk"
      return false
    ed.acceptDiskState(seen)
  try:
    ide.saveEditor(ed)
    result = true
  except CatchableError as e:
    ide.fail "Cannot save " & ed.unitName & ": " & e.msg

proc beforeMainEdit*(ide: IdeForm): tuple[ok: bool, ed: UnitEditor] =
  ## Call before the project edits the main file on disk: an open editor of it
  ## is saved first, so no change of the user is lost, and returned for
  ## `afterMainEdit`. `(true, nil)` when the main file is not open; `(false, nil)`
  ## when its save failed (reported): the caller must not edit the file then,
  ## or the editor's unsaved text and the file would disagree.
  # Reject stale metadata before a command can create a unit or rewrite main.
  # Project.save checks again at the write boundary.
  try:
    if ide.project != nil and ide.project.projectChangedOnDisk and not ide.trySaveProject():
      return (false, nil)
  except IOError, OSError:
    ide.fail "Cannot check project changes: " & getCurrentExceptionMsg()
    return (false, nil)
  let ed = ide.mainEditor
  if ed == nil: (true, nil)
  elif ide.trySave(ed): (true, ed)
  else: (false, nil)

proc closeEditor*(ide: IdeForm, ed: UnitEditor, promptSave = true): bool =
  ## Closes a unit's tab; asks what to do with unsaved changes when `promptSave`
  ## is true (false = the user cancelled).
  if ide.editors.find(ed) < 0: return true
  if ed.modified:
    if promptSave:
      let choice = ide.askSave(ed.unitName)
      if ide.editors.find(ed) < 0: return true     # closed behind the question: nothing to save
      case choice
      of scCancel: return false
      of scSave:
        if not ide.trySave(ed): return false     # a failed save counts as Cancel
      of scDiscard:
        ide.todoDirty = true         # the unsaved text no longer counts
        ide.gitChangesDirty = true
    else:
      ide.todoDirty = true
      ide.gitChangesDirty = true
  let i = ide.editors.find(ed)     # only now: tabs can open and close behind the questions
  if i < 0: return true
  when not defined(nimradNoAi):
    if ide.inlineLeave != nil: ide.inlineLeave()
  if ide.bound == ed:
    dismissPopups()
    if ed.hasDesigner: ed.designer.cancelCreate()
    ed.unbindInspector()
    ide.bound = nil
  let keep = if ide.activeIndex == i: nil else: ide.activeEditor  # a background tab stays active
  let sheet = ide.sheets[i]
  ide.recoveryForget ed           # saved, discarded or unchanged: no copy is kept
  ide.lspCloseEditor ed
  if ide.occEd == ed: ide.occEd = nil
  if ide.bcEd == ed: ide.bcEd = nil
  ide.pendingScans.del ed
  ide.colorSwatches.del ed
  ide.gitDiffs.del ed
  ide.detachHistory(ed, closing = true)
  ide.editors.delete i
  ide.sheets.delete i
  ed.dispose()
  sheet.free()
  ide.updateTabs()
  if ide.editors.len > 0:
    let k = if keep != nil: ide.editors.find(keep) else: -1
    ide.pages.activePageIndex = if k >= 0: k else: min(i, ide.editors.len - 1)
  ide.bindActive()
  true

proc saveEditors*(ide: IdeForm, eds: seq[UnitEditor]): bool

proc closeAllEditors*(ide: IdeForm): bool {.discardable.} =
  ## Closes every unit. Like closing the window, every decision is gathered
  ## first (Cancel at any prompt closes nothing), the chosen units are saved in
  ## inheritance order (a failed save closes nothing) and only then are the tabs
  ## disposed. False on cancel or a failed save, with every tab, edit and undo
  ## history as it was.
  var chosen: seq[UnitEditor]
  for e in ide.editors:
    if e.modified:
      case ide.askSave(e.unitName)
      of scCancel: return false
      of scSave: chosen.add e
      of scDiscard: discard
  if chosen.len > 0 and not ide.saveEditors(chosen): return false
  while ide.editors.len > 0:
    if not ide.closeEditor(ide.editors[^1], promptSave = false): return false
  true

proc closeOtherEditors*(ide: IdeForm, keep: UnitEditor) =
  ## Tab menu > Close Others: every tab but `keep`; stops at a cancelled prompt.
  let snapshot = ide.editors             # `closeEditor` edits the list
  for e in snapshot:
    if e != keep and not ide.closeEditor(e): return

proc closeSavedEditors*(ide: IdeForm) =
  ## Tab menu > Close Saved: every tab without unsaved changes.
  let snapshot = ide.editors
  for e in snapshot:
    if not e.modified: discard ide.closeEditor(e)

proc saveActive*(ide: IdeForm) =
  let ed = ide.activeEditor
  if ed == nil: return
  if ed.isExternal:
    ide.say ed.unitName & " is read-only"
    return
  let ok = ide.trySave(ed)
  ide.updateTabs()
  if ok: ide.say "Saved " & ed.unitName

proc depth(ide: IdeForm, ed: UnitEditor): int =
  ## How many forms the unit's form inherits from, one after the other.
  if ide.project == nil: return 0
  var name = ed.unitName
  while result < 16:
    let i = ide.project.findUnit(name)
    if i < 0 or ide.project.units[i].ancestor.len == 0: break
    name = ide.project.units[i].ancestor
    inc result

proc saveEditors*(ide: IdeForm, eds: seq[UnitEditor]): bool =
  ## Saves the given units in an order that is safe for inheritance; false
  ## (reported) at the first one that cannot be written.
  # descendants first: their form files hold differences from the ancestor file as
  # it is on disk, so they are written before an ancestor changes it
  var order = eds
  order.sort(proc(a, b: UnitEditor): int = cmp(ide.depth(b), ide.depth(a)))
  for e in order:
    if not ide.trySave(e): return false
  true

proc saveAll*(ide: IdeForm): bool {.discardable.} =
  ## Saves every unit and the project; false (reported) when one cannot be written.
  result = ide.saveEditors(ide.editors) and ide.trySaveProject()
  ide.updateTabs()
  if result: ide.say "All saved"

proc refreshProject*(ide: IdeForm) =
  ide.todoDirty = true
  ide.gitChangesDirty = true
  ide.projectTree.refresh(ide.project)
  let isFolder = ide.project != nil and ide.project.isFolder()
  ide.pnlProject.caption = if isFolder: "Files" else: "Project Manager"
  ide.acts[aViewProjectMgr].caption = if isFolder: "&Files" else: "&Project Manager"
  ide.refreshBuildProfiles()
  ide.updateCaption()
  ide.updateTabs()
  ide.actionsDirty = true
  if not isFolder or ide.projectTree.selectedNode().isNone:
    ide.selectInProjectTree(ide.activeEditor)

# jumping ---------------------------------------------------------------

proc jumpToImpl(ide: IdeForm, file: string, line, col: int): bool =
  ## Opens `file` in the editor with the caret at `line`, `col` (1-based, as
  ## the compiler prints them) via `openWorkspaceFile`. In folder projects,
  ## in-root text files open editable and external files open read-only.
  if file.len == 0: return false
  if ide.project != nil and ide.project.isFolder():
    let resolved = resolveContainedPath(ide.project.rootDir, file)
    if resolved.len == 0:
      let lang = languageForFile(file)
      if lang == "text" or not fileExists(file):
        ide.say "Not a unit of this project: " & file.extractFilename
        return false
    let ed = ide.openWorkspaceFile(file)
    if ed == nil: return false
    if ed.isForm and isFormFile(file) and not ed.isExternal and
       ide.project.unitOfFormFile(file).len > 0:
      ed.gotoFormText(line, col)
      ide.applyEditorOptions ed
      ide.activeControl = ed.activeCode
      ide.say file.extractFilename & " line " & $line & ": the form of " & ed.unitName
      return true
    if line == 0 and ed.hasMarkdownPreview:
      ed.showMarkdownPreview(true)
    else:
      ed.gotoLine(line, col)
      ide.activeControl = ed.code
    return true
  let name = ide.unitOfFile(file)
  if name.len == 0 and isFormFile(file) and ide.project != nil:
    # a line of a form file: the text view of that unit's form, at the line
    let formUnit = ide.project.unitOfFormFile(file)
    if formUnit.len > 0:
      let ed = ide.openWorkspaceFile(file)
      if ed == nil: return false
      ed.gotoFormText(line, col)
      ide.applyEditorOptions ed
      ide.activeControl = ed.activeCode
      ide.say file.extractFilename & " line " & $line & ": the form of " & formUnit
      return true
  if name.len == 0:
    # outside the project (nimvcl, the standard library...): a read-only tab
    let lang = languageForFile(file)
    if lang != "text" and fileExists(file):
      let ed = ide.openWorkspaceFile(file)
      if ed == nil: return false
      if line == 0 and ed.hasMarkdownPreview:
        ed.showMarkdownPreview(true)
      else:
        ed.gotoLine(line, col)
        ide.activeControl = ed.code
      return true
    ide.say "Not a unit of this project: " & file.extractFilename
    return false
  let ed = ide.openWorkspaceFile(file)
  if ed == nil: return false
  ed.gotoLine(line, col)
  ide.activeControl = ed.code
  true

proc jumpTo*(ide: IdeForm, file: string, line, col: int): bool =
  ide.recordNav()
  result = ide.jumpToImpl(file, line, col)
  if result: ide.recordNav()

# recent files ----------------------------------------------------------

proc openRecentFiles*(ide: IdeForm): bool {.discardable.} =
  ## Ctrl+E: the files visited last (newest first, the current one last), with
  ## fuzzy filtering; switching to a file that is open keeps its caret.
  if ide.askQuickOpen == nil: return false
  let cur = if ide.activeEditor != nil: ide.editorFilePath(ide.activeEditor) else: ""
  var openPaths: seq[string]
  for e in ide.editors:
    let f = ide.editorFilePath(e)
    if f.len > 0: openPaths.add f
  proc isOpenPath(f: string): bool =
    for o in openPaths:
      if cmpPaths(o, f) == 0: return true
  var recents: seq[string]
  for f in ide.recentFiles.items(excludeCurrent = cur):
    if fileExists(f) or isOpenPath(f): recents.add f
  if recents.len == 0:
    ide.say "No recent files"
    return false
  let projectDir = if ide.project != nil: ide.project.dir else: ""
  proc relOf(f: string): string =
    if projectDir.len > 0:
      try:
        let rel = relativePath(f, projectDir).replace('\\', '/')
        if rel.len > 0 and not rel.startsWith(".."): return rel
      except ValueError, OSError: discard
    f.replace('\\', '/')
  let picked = ide.askQuickOpen("", proc(q: string): seq[QuickOpenItem] =
    let pat = q.strip
    var scored: seq[(int, int, QuickOpenItem)]   # (score, MRU index, item)
    for i, f in recents:
      let rel = relOf(f)
      var score = 0
      if pat.len > 0:
        let m = pathMatch(pat, rel)
        if not m.ok: continue
        score = m.score
      scored.add (score, i, QuickOpenItem(kind: qkFile, label: extractFilename(f),
                                          detail: rel, file: f, line: 0, col: 0,
                                          score: score))
    if pat.len > 0:
      scored.sort(proc(a, b: (int, int, QuickOpenItem)): int =
        if a[0] != b[0]: cmp(b[0], a[0]) else: cmp(a[1], b[1]))
    for t in scored: result.add t[2])
  if not picked.ok: return false
  let f = picked.item.file
  for i, e in ide.editors:
    let ef = ide.editorFilePath(e)
    if ef.len > 0 and cmpPaths(normalizedPath(ef), f) == 0:
      # already a tab (even if deleted on disk): activate it, keeping its caret
      ide.recordNav()
      ide.pages.activePageIndex = i
      ide.bindActive()
      if not (e.isForm and e.designerVisible): ide.activeControl = e.activeCode
      ide.recordNav()
      return true
  ide.jumpTo(f, 1, 1)

# messages --------------------------------------------------------------

proc setShowHints*(ide: IdeForm, on: bool) =
  ## Run > Show Hints: asks the compiler for hints (from the next build) and
  ## shows or hides the ones listed.
  ide.settings.showHints = on
  ide.messages.showHints = on
  ide.saveSettings()
  ide.refreshActions()
  ide.say(if on: "Hints are shown (they come with the next build)" else: "Hints are hidden")

proc nextMessage*(ide: IdeForm): bool =
  ## F8 / Ctrl+Alt+Down: the next message that has a location, opened in the
  ## editor (after the last one it starts again at the first).
  result = ide.messages.jumpNext()
  if not result: ide.say "No more messages"

# file manager ----------------------------------------------------------

proc revealFile*(ide: IdeForm, path: string): bool {.discardable.} =
  ## Opens the OS file manager on `path` through the `revealPath` hook.
  if path.len == 0:
    ide.say "Nothing to reveal"
    return false
  let res =
    if ide.revealPath != nil: ide.revealPath(path)
    else: revealInFileManager(path)
  if not res.ok:
    let msg = "Cannot reveal " & path & (if res.err.len > 0: ": " & res.err else: "")
    ide.fail msg
    return false
  true

proc revealActiveFile*(ide: IdeForm): bool {.discardable.} =
  ## Reveals the active editor's file (external `[RO]` file, unit `.nim`, or
  ## main program `.nim`), or the project folder if no editor is active.
  let ed = ide.activeEditor
  if ed != nil:
    let path = ide.editorFilePath(ed)
    if path.len > 0:
      return ide.revealFile(path)
  if ide.project != nil:
    return ide.revealFile(ide.project.dir)
  ide.say "Nothing to reveal"
  false

proc revealProjectSelection*(ide: IdeForm): bool {.discardable.} =
  ## Reveals the selected file/folder in the Project Manager, or the project
  ## folder when the project root (or nothing) is selected.
  if ide.project == nil:
    ide.say "No project is open"
    return false
  if ide.project.isFolder():
    let rel = ide.projectTree.selectedPath()
    if rel.len > 0:
      let target = resolveContainedPath(ide.project.rootDir, rel)
      if target.len > 0:
        return ide.revealFile(target)
    return ide.revealFile(ide.project.rootDir)
  let unit = ide.projectTree.selectedUnit
  if unit.len > 0:
    let i = ide.project.findUnit(unit)
    if i >= 0:
      return ide.revealFile(ide.project.nimPathOf(ide.project.units[i]))
  ide.revealFile(ide.project.dir)
