## Moving around in the code: Back and Forward, the symbols of the current
## file, Recent Files and the breadcrumbs bar.
import std/[unittest, os, strutils]
import nimvcl
import ./ideproject
import ide/[mainform, actions, uniteditor, quickopen, navhistory, ideform]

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

let demo = startIdeProject("navigationide", UnitCode, HelperCode)
let ide = demo.ide
let helperPath = demo.projDir / "helper.nim"
let unit1Path = demo.projDir / "unit1.nim"

suite "Navigate Back / Forward":
  test "records jumps and navigates back and forward":
    ide.navHistory.clear()
    let e1 = ide.openUnit("unit1")
    e1.showCode()
    e1.gotoLine(1, 1)
    ide.recordNav()
    check ide.jumpTo(unit1Path, 14, 1)
    check ide.jumpTo(helperPath, 3, 1)
    ide.refreshActions()
    check ide.acts[aNavBack].enabled
    check not ide.acts[aNavForward].enabled

    check ide.navigateBack()
    check ide.activeEditor.unitName == "unit1"
    check ide.activeEditor.code.caretPos.line == 13
    ide.refreshActions()
    check ide.acts[aNavForward].enabled

    check ide.navigateBack()
    check ide.activeEditor.unitName == "unit1"
    check ide.activeEditor.code.caretPos.line == 0

    check ide.navigateForward()
    check ide.activeEditor.unitName == "unit1"
    check ide.activeEditor.code.caretPos.line == 13

    check ide.navigateForward()
    check ide.activeEditor.unitName == "helper"
    check ide.activeEditor.code.caretPos.line == 2

suite "Current-File Symbol Jump (# / Shift+Ctrl+O)":
  test "lists only active file symbols and jumps on selection":
    let e1 = ide.openUnit("unit1")
    e1.showCode()
    e1.gotoLine(1, 1)
    var seenItems: seq[QuickOpenItem]
    ide.askQuickOpen = proc(initialQuery: string,
                            search: proc(q: string): seq[QuickOpenItem]): tuple[ok: bool, item: QuickOpenItem] =
      check initialQuery == "#"
      seenItems = search("#")
      for it in seenItems:
        if it.label == "runDemo":
          return (true, it)
      (false, QuickOpenItem())
    check ide.openQuickOpen("#")
    var labels: seq[string]
    for it in seenItems: labels.add it.label
    check "computeTotal" in labels
    check "runDemo" in labels
    check "otherProc" notin labels
    check e1.code.caretPos.line == 13

suite "Recent Files Switcher (Ctrl+E)":
  test "orders previous file first and preserves caret on open tabs":
    let eh = ide.openUnit("helper")
    doAssert eh != nil
    eh.showCode()
    eh.gotoLine(2, 1)
    let e1 = ide.openUnit("unit1")
    doAssert e1 != nil
    e1.showCode()

    var seen: seq[QuickOpenItem]
    ide.askQuickOpen = proc(initialQuery: string,
                            search: proc(q: string): seq[QuickOpenItem]): tuple[ok: bool, item: QuickOpenItem] =
      seen = search("")
      if seen.len > 0: (true, seen[0])
      else: (false, QuickOpenItem())
    check ide.openRecentFiles()
    check seen.len >= 2
    check seen[0].label == "helper.nim"
    check ide.activeEditor.unitName == "helper"
    check ide.activeEditor.code.caretPos.line == 1

suite "Editor Breadcrumbs Bar":
  test "shows file and enclosing symbol in code view, hides in designer":
    let e1 = ide.openUnit("unit1")
    e1.showCode()
    e1.code.caretPos = (7, 2)  # inside computeTotal
    ide.updateBreadcrumbs()
    check ide.breadcrumbsBar.visible
    check ide.breadcrumbsLabel.caption == "unit1.nim  ›  computeTotal"

    e1.code.caretPos = (0, 0)  # top-level import
    ide.updateBreadcrumbs()
    check ide.breadcrumbsLabel.caption == "unit1.nim"

    if e1.isForm:
      ide.toggleView()
      check ide.breadcrumbsBar.visible
      check ide.breadcrumbsLabel.caption.startsWith("unit1.nif")
      ide.toggleView()
      check ide.breadcrumbsBar.visible

demo.finish()
