## Headless IDE integration tests for Phase 1 features:
## 1. Clickable hex"#rrggbb" Color Swatches
## 2. Recent Files Switcher (Ctrl+E)
## 3. Editor Breadcrumbs Bar
## 4. Messages / Problems Filter Bar

import std/[unittest, os, strutils, tables]
import nimvcl
import ide/[mainform, session, uniteditor, messages, messagespanel,
            quickopen, gitdiff, fileio]

if not existsEnv("SDL_VIDEO_DRIVER"): putEnv("SDL_VIDEO_DRIVER", "offscreen")
putEnv("SDL_RENDER_DRIVER", "software")

let root = canonicalPath(getTempDir()) / ("nimrad-phase1-" & $getCurrentProcessId())
removeDir root
createDir root

Application.init()
let settingsFile = root / "settings.json"
let ide = newIdeForm(settingsFile = settingsFile)
ide.settings.newFormFormat = "nfm"
ide.showWindow(1360, 860)
ide.askSave = proc(unitName: string): SaveChoice = scDiscard

let projDir = root / "Phase1Proj"
doAssert ide.newApplication(projDir, "Phase1Proj")

let helperPath = projDir / "helper.nim"
writeFile(helperPath, """proc helperWork*(x: int): int =
  result = x * 2
""")
doAssert ide.addToProject(helperPath)

let unit1Code = """import helper

const
  Accent = hex"#ff5500"
  Translucent = hex"#ff550088"

proc computeTotal*(a, b: int): int =
  let s = a + b
  result = helperWork(s)
"""

let ed1 = ide.openUnit("unit1")
doAssert ed1 != nil
ed1.showCode()
discard replaceAllCode(ed1.code, unit1Code)
doAssert ide.trySave(ed1)
ide.sync()

suite "1. Clickable hex\"#rrggbb\" Color Swatches":
  test "pickColorSwatchAt replaces hex literal in one undo step":
    let e1 = ide.openUnit("unit1")
    e1.showCode()
    let before = e1.code.text
    ide.askColor = proc(initial: Color, chosen: var Color): bool =
      check initial.r == 0xff'u8 and initial.g == 0x55'u8 and initial.b == 0x00'u8
      chosen = rgb(0x00, 0xaa, 0x88)
      true
    check ide.pickColorSwatchAt(e1, 3)
    check "Accent = hex\"#00aa88\"" in e1.code.text
    check ide.colorSwatches[e1][3] == rgb(0x00, 0xaa, 0x88)
    e1.code.undo()
    check e1.code.text == before

  test "preserves alpha on 8-digit hex literal and skips unchanged color":
    let e1 = ide.openUnit("unit1")
    e1.showCode()
    let before = e1.code.text
    ide.askColor = proc(initial: Color, chosen: var Color): bool =
      chosen = rgb(0x00, 0xaa, 0x88)
      true
    check ide.pickColorSwatchAt(e1, 4)
    check "Translucent = hex\"#00aa8888\"" in e1.code.text
    e1.code.undo()
    check e1.code.text == before

    # Unchanged color does not modify the buffer
    ide.askColor = proc(initial: Color, chosen: var Color): bool =
      chosen = initial
      true
    check not ide.pickColorSwatchAt(e1, 3)

  test "cancelling color picker leaves code unchanged":
    let e1 = ide.openUnit("unit1")
    e1.showCode()
    let before = e1.code.text
    ide.askColor = proc(initial: Color, chosen: var Color): bool = false
    check not ide.pickColorSwatchAt(e1, 3)
    check e1.code.text == before

suite "2. Recent Files Switcher (Ctrl+E)":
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

suite "3. Editor Breadcrumbs Bar":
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
      check ide.breadcrumbsLabel.caption.startsWith("unit1.nfm")
      ide.toggleView()
      check ide.breadcrumbsBar.visible

suite "4. Messages / Problems Filter Bar":
  test "filters errors, warnings, live diagnostics, and text":
    let m = ide.messages
    m.clear()
    m.clearFilter()
    m.feed("unit1.nim(6, 5) Error: undeclared identifier: 'foo'")
    m.feed("unit1.nim(7, 5) Warning: unused variable 'bar'")
    m.finish()
    m.setLiveDiagnostics(@[
      Message(kind: MessageKind.mkError, file: "helper.nim", line: 2, col: 1, text: "live boom")
    ])
    check m.list.items.count == 3

    m.setFilterKind(mfErrors)
    check m.list.items.count == 2

    m.setFilterKind(mfWarnings)
    check m.list.items.count == 1

    m.setFilterKind(mfLive)
    check m.list.items.count == 1

    m.setFilterKind(mfAll)
    m.setFilterText("undeclared")
    check m.list.items.count == 1

    m.clearFilter()
    check m.list.items.count == 3

shutdownGitDiff()
ide.close()
removeDir root
