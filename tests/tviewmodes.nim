## Views of the workbench: focus mode and the split form and code view.
import std/[unittest]
import nimvcl
import ./ideproject
import ide/[mainform, actions, uniteditor, ideform]

const HelperCode = """proc greetUser*(name: string): string =
  let prefix = "Hello, "
  result = prefix & name

proc otherProc*() =
  let prefix = "Ignored"
  discard prefix
"""

const UnitCode = """import helper

const
  AccentCol = hex"#ff5500"
  # CommentCol = hex"#112233"

proc computeTotal*(a, b: int): int =
  let val = a + b
  # val in comment
  let msg = "val in string"
  discard msg
  result = val + val

proc runDemo*() =
  let s = greetUser("world")
  let t = computeTotal(1, 2)
  discard s
  discard t
"""

let demo = startIdeProject("viewmodes", UnitCode, HelperCode)
let ide = demo.ide

suite "Maximize Editor / Focus Mode":
  test "hides all visible panels and restores exact prior visibility":
    ide.pnlProject.show()
    ide.pnlMessages.show()
    ide.pnlTodo.hide()
    ide.pnlExplorer.hide()
    check not ide.focusMode

    ide.toggleMaximizeEditor()
    ide.refreshActions()
    check ide.focusMode
    check ide.acts[aMaximizeEditor].checked
    check ide.pnlProject.state == dpHidden
    check ide.pnlMessages.state == dpHidden
    check ide.pnlTodo.state == dpHidden
    check ide.pnlExplorer.state == dpHidden

    ide.toggleMaximizeEditor()
    ide.refreshActions()
    check not ide.focusMode
    check not ide.acts[aMaximizeEditor].checked
    check ide.pnlProject.state != dpHidden
    check ide.pnlMessages.state != dpHidden
    check ide.pnlTodo.state == dpHidden
    check ide.pnlExplorer.state == dpHidden

suite "Split Form & Code View":
  test "toggles side-by-side form and code view and syncs action state":
    let e1 = ide.openUnit("unit1")
    check e1.isForm and e1.hasDesigner
    check not e1.splitView
    check ide.toggleSplitView()
    ide.refreshActions()
    check e1.splitView
    check ide.acts[aSplitView].checked
    check ide.toggleSplitView()
    ide.refreshActions()
    check not e1.splitView
    check not ide.acts[aSplitView].checked

  test "split view keeps code active across dock focus and shows caret status":
    let e1 = ide.openUnit("unit1")
    e1.showDesigner()
    ide.updateStatus()
    check ide.status.panels[ord spCaret].text == ""

    check e1.showSplitView()
    ide.updateStatus()
    check ide.status.panels[ord spCaret].text.len > 0

    e1.code.setFocus()
    check not e1.designerVisible
    check not ide.routeToDesigner
    ide.inspector.setFocus()
    check Control(ide.inspector).focused
    check not Control(e1.code).focused
    check not e1.designerVisible
    check not ide.routeToDesigner
    ide.updateStatus()
    check ide.status.panels[ord spCaret].text.len > 0
    check e1.toggleSplitView()
    check not e1.splitView
    check e1.code.visible
    check not e1.designerVisible

    check e1.showSplitView()
    e1.focusDesigner()
    check e1.designerVisible
    check ide.routeToDesigner
    ide.updateStatus()
    check ide.status.panels[ord spCaret].text.len > 0
    e1.showDesigner()

demo.finish()
