## Optional Linux accessibility publishing. Each session has its own ID table.
import nimvcl
import ./[ideform, palette, projecttree, messagespanel, terminalpanel, clippanel,
          todopanel, gitchangespanel, codeexplorer]

proc ideAccessibilityBuilder*(ide: IdeForm): A11yBuilder =
  ## Label the workspace and keep terminal input and saved histories private.
  result = newA11yBuilder()
  template label(c: Control, title: string) =
    result.setA11yMeta(c, A11yOverride(name: some(title)))
  label(ide.viewSwitch, "Editor view")
  label(ide.objTree, "Object TreeView")
  label(ide.inspector, "Object Inspector")
  label(ide.projectTree.tree, "Project Manager")
  label(ide.palette.filter, "Filter components")
  label(ide.messages.list, "Build messages")
  label(ide.messages.output, "Program output")
  label(ide.messages.tests.tree, "Tests")
  label(ide.messages.searchList, "Search results")
  label(ide.todo.list, "To-Do List")
  label(ide.gitChanges.tree, "Git Changes")
  label(ide.explorer.tree, "Code Explorer")
  result.setA11yMeta(ide.terminal.cmdEdit,
    A11yOverride(name: some("Terminal command"), value: some("")))
  result.setA11yMeta(ide.terminal.historyList, A11yOverride(hidden: true))
  result.setA11yMeta(ide.clipboard.root, A11yOverride(hidden: true))

proc publishAccessibility*(ide: IdeForm): AtspiBridge =
  ## Pump even when there is no keyboard or mouse activity. The form owns
  ## the timer and the caller closes the bridge when the event loop exits.
  result = newAtspiBridge("NimRAD")
  if not result.isAvailable: return
  let bridge = result
  let builder = ide.ideAccessibilityBuilder()
  let timer = newTimer(ide, 100)
  timer.onTimer = proc(sender: Timer) =
    if not bridge.isAvailable:
      sender.enabled = false
      return
    var windows: seq[Form] = @[]
    for f in openForms():
      if f.visible: windows.add f
    bridge.update(builder.buildA11ySnapshot(windows, "NimRAD"))
    bridge.pump()
  timer.enabled = true
