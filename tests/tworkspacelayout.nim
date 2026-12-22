## Opt-in layouts preserve personal dock positions, even across a restart.
import std/[os, unittest]
import nimvcl
import ide/[mainform, session, projecttree, actions, uniteditor, ideconfig]

let root = getTempDir() / ("nimrad-workspace-" & $getCurrentProcessId())
createDir(root)
let settings = root / "settings.json"
Application.init()

suite "workspace layouts":
  let ide = newIdeForm(settingsFile = settings)
  ide.showWindow(1024, 720)
  ide.askSave = proc(name: string): SaveChoice = scDiscard
  doAssert ide.newApplication(root / "Demo", "Demo")
  let ed = ide.openUnit("unit1")
  ide.pnlMessages.hide()
  ide.pnlTodo.show()
  # DockSite normalizes unused tab fractions on its first load.
  doAssert ide.site.loadLayoutEx(ide.site.saveLayout()).ok
  let original = ide.site.saveLayout()

  test "short project title retains the main filename for keyboard and pointer":
    ide.layout()
    let tree = ide.projectTree.tree
    let node = tree.items.top(0)
    check node.text == "Demo"
    tree.selected = node
    let pos = tree.nodeRect(node).center
    check tree.clippedHint(pos, true).text == "Demo (Demo.nim)"
    check tree.clippedHint(pos, false).text == "Demo (Demo.nim)"

  test "clipped object names are available to mouse and keyboard":
    let tree = ide.objTree
    let node = tree.items.top(0)
    let old = node.text
    node.text = "FenêtrePrincipale : FormulaireDeConfiguration"
    tree.selected = node
    ide.layout()
    let pos = tree.nodeRect(node).intersect(tree.viewport).center
    check tree.clippedHint(pos, true).text == node.text
    check tree.clippedHint(pos, false).text == node.text
    node.text = old

  test "temporary focus restores a custom layout on exit and tab switch":
    ide.toggleFocusSplit()
    check ide.focusMode and ed.splitView
    ide.layout()
    ed.splitter.resizeTo(280)
    ide.swapSplitPanes()
    ide.toggleSplitView()
    ide.refreshActions()
    check not ide.focusMode
    check ide.site.saveLayout() == original
    ide.toggleFocusSplit()
    ide.layout()
    check ed.splitter.left == 280
    doAssert ide.newForm() != nil
    ide.refreshActions()
    check not ide.focusMode
    check ide.site.saveLayout() == original

  test "code layout survives tab changes and saving during focus":
    ide.toggleCodeLayout()
    check ide.pnlExplorer.state != dpHidden
    for p in [ide.pnlTree, ide.pnlInspector, ide.pnlPalette]:
      check p.state == dpHidden
    doAssert ide.site.loadLayoutEx(ide.site.saveLayout()).ok
    let code = ide.site.saveLayout()
    discard ide.openUnit("unit1")
    ide.refreshActions()
    check ide.acts[aCodeLayout].checked
    check ide.site.saveLayout() == code
    ide.toggleMaximizeEditor()
    ide.saveLayout()
    check loadSettings(settings).layout == code
    ide.toggleMaximizeEditor()
    check ide.site.saveLayout() == code
    ide.close()

  test "restore the previous layout after restarting":
    let next = newIdeForm(settingsFile = settings)
    next.showWindow(1024, 720)
    check next.pnlExplorer.state != dpHidden
    next.toggleCodeLayout()
    check next.site.saveLayout() == original
    next.toggleCodeLayout()
    next.resetLayout()
    check next.settings.designLayout.len == 0
    next.close()

removeDir(root)
