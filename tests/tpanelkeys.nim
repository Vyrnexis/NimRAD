## Exercise the global panel shortcuts through actual keyboard dispatch.
import std/[os, unittest]
import nimvcl
import ide/[ideaccessibility, terminalpanel]
import ide/[mainform, session, uniteditor, ideui, messagespanel, palette, projecttree,
            ideform, todopanel, gitchangespanel, codeexplorer, clippanel]

let root = getTempDir() / ("nimrad-keys-" & $getCurrentProcessId())
createDir(root)
Application.init()
let ide = newIdeForm(settingsFile = root / "settings.json")
ide.showWindow(1024, 720)
doAssert ide.newApplication(root / "project", "project")
let ed = ide.activeEditor
ed.showCode()
ide.sync()
ide.settle()

suite "keyboard panel navigation":
  test "F6 and Shift+F6 wrap in both themes":
    for dark in [false, true]:
      ide.setDark(dark)
      ide.activeControl = ed.code
      let targets = [Control(ide.objTree), ide.inspector, ide.projectTree.tree,
                     ide.palette.filter, ide.messages.list, ed.code]
      for target in targets:
        ide.pressKey(keyF6)
        check ide.activeControl == target
      for i in countdown(targets.high, 0):
        ide.pressKey(keyF6, {ssShift})
        check ide.activeControl == targets[(i + targets.high) mod targets.len]

  test "hidden panels stay hidden and the selected output page keeps focus":
    ide.pnlTree.hide()
    ide.settle()
    ide.activeControl = ed.code
    ide.pressKey(keyF6)
    check ide.activeControl == ide.inspector
    check ide.pnlTree.state == dpHidden
    ide.messages.showOutput()
    ide.activeControl = ed.code
    ide.pressKey(keyF6, {ssShift})
    check ide.activeControl == ide.messages.output
    ide.pressKey(keyF6)
    check ide.activeControl == ed.code

  test "F6 reaches every panel that is shown":
    ed.showCode()
    let extra = [(ide.pnlTerminal, Control(ide.terminal.cmdEdit)), (ide.pnlTodo, Control(ide.todo.list)),
                 (ide.pnlGitChanges, Control(ide.gitChanges.tree)), (ide.pnlExplorer, Control(ide.explorer.tree)),
                 (ide.pnlClipboard, Control(ide.clipboard.list))]
    for (panel, target) in extra:
      panel.show()
      panel.activate()
      ide.settle()
      ide.activeControl = ed.code
      var reached = false
      for i in 0 ..< 11:
        ide.pressKey(keyF6)
        if ide.activeControl == target: reached = true
        if ide.activeControl == ed.code: break
      checkpoint panel.caption
      check reached
      check ide.activeControl == ed.code
      panel.hide()
      ide.settle()

  test "return to the designer without toggling its view":
    ed.showDesigner()
    ide.settle()
    ide.activeControl = ide.inspector
    ide.pressKey(keyF6, {ssShift})
    check ide.activeControl != nil and ide.pnlEditors.isAncestorOf(ide.activeControl)
    check ed.designerVisible

  test "terminal input stays private in workspace snapshots":
    let builder = ide.ideAccessibilityBuilder()
    ide.pnlTerminal.show()
    ide.pnlTerminal.activate()
    ide.terminal.cmdEdit.text = "private draft"
    ide.settle()
    let snap = builder.buildA11ySnapshot(ide)
    var found = false
    for node in snap.nodes:
      if node.control == ide.terminal.cmdEdit:
        found = true
        check node.name == "Terminal command"
        check node.value == ""
    check found

ide.close()
Application.shutdown()
removeDir(root)
