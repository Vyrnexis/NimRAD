## Quick Open (`Ctrl+P`) and Command Palette (`Shift+Ctrl+P`) tests:
## pure query/ranking engine + headless IDE integration via `askQuickOpen`.

import std/[unittest, os, strutils, sequtils]
import nimvcl
import ide/[mainform, session, quickopen, fastsyms, actions, uniteditor]

if not existsEnv("SDL_VIDEO_DRIVER"): putEnv("SDL_VIDEO_DRIVER", "offscreen")
putEnv("SDL_RENDER_DRIVER", "software")

suite "parseQuickQuery":
  test "action mode (>)":
    let q1 = parseQuickQuery(">")
    check q1.mode == qmActions and q1.text == "" and q1.line == 0
    let q2 = parseQuickQuery("  >  save all  ")
    check q2.mode == qmActions and q2.text == "save all" and q2.line == 0

  test "symbol mode (@)":
    let q1 = parseQuickQuery("@")
    check q1.mode == qmSymbols and q1.text == "" and q1.line == 0
    let q2 = parseQuickQuery(" @ calcTotal ")
    check q2.mode == qmSymbols and q2.text == "calcTotal" and q2.line == 0

  test "file symbol mode (#)":
    let q1 = parseQuickQuery("#foo")
    check q1.mode == qmFileSymbols and q1.text == "foo" and q1.line == 0
    let q2 = parseQuickQuery("#")
    check q2.mode == qmFileSymbols and q2.text == "" and q2.line == 0
    let q3 = parseQuickQuery("  # bar ")
    check q3.mode == qmFileSymbols and q3.text == "bar" and q3.line == 0

  test "file:line and plain text":
    let q1 = parseQuickQuery("unit1.nim:42")
    check q1.mode == qmAll and q1.text == "unit1.nim" and q1.line == 42
    let q2 = parseQuickQuery("src/main.nim")
    check q2.mode == qmAll and q2.text == "src/main.nim" and q2.line == 0
    let q3 = parseQuickQuery("unit1.nim:abc")
    check q3.mode == qmAll and q3.text == "unit1.nim:abc" and q3.line == 0
    let q4 = parseQuickQuery(":15")
    check q4.mode == qmAll and q4.text == "" and q4.line == 15

suite "queryQuickOpen":
  let projDir = "/tmp/demo_proj"
  let files = @[
    projDir / "main.nim",
    projDir / "src/unit1.nim",
    projDir / "src/utils/math_helpers.nim",
    projDir / "src/unit1_extra.nim"
  ]
  let mathSrc = """
type
  Vector2* = object
    x*, y*: float

proc computeSum*(a, b: int): int =
  let localTemp = a + b
  result = localTemp

proc helperSub(a: int): int = a - 1
"""
  let syms = @[(projDir / "src/utils/math_helpers.nim", extractNimSyms(mathSrc))]
  let acts = @[
    QuickActionInfo(id: ord(aSave), caption: "&Save", hint: "Save the current unit", shortcut: "Ctrl+S", enabled: true),
    QuickActionInfo(id: ord(aSaveAll), caption: "Save &All", hint: "Save every unit and the project", shortcut: "Shift+Ctrl+S", enabled: true),
    QuickActionInfo(id: ord(aCompile), caption: "&Compile", hint: "Compile the project", shortcut: "Ctrl+F9", enabled: false),
    QuickActionInfo(id: ord(aTheme), caption: "&Dark Theme", hint: "Switch between the light and dark theme", shortcut: "", enabled: true)
  ]

  test "file matching and :line":
    let res = queryQuickOpen("unit1.nim:42", files, projDir, syms, acts)
    check res.len >= 1
    check res[0].kind == qkFile
    check res[0].label == "unit1.nim"
    check res[0].line == 42
    check res[0].detail == "src/unit1.nim:42"
    check res.allIt(it.kind == qkFile)
    check formatQuickRow(res[0]) == "[File] unit1.nim   src/unit1.nim:42"
    check formatQuickRow(QuickOpenItem(kind: qkFile, label: "unit1.nim", detail: "unit1.nim")) ==
      "[File] unit1.nim"           # in the project folder: no repeated name

  test "all mode includes top-level routines and types when query len >= 2":
    let res = queryQuickOpen("compute", files, projDir, syms, acts)
    check res.anyIt(it.kind == qkSymbol and it.label == "computeSum")
    let shortRes = queryQuickOpen("c", files, projDir, syms, acts)
    check not shortRes.anyIt(it.kind == qkSymbol)

  test "@ symbol mode returns top-level symbols only and excludes locals":
    let res = queryQuickOpen("@", files, projDir, syms, acts)
    let names = res.mapIt(it.label)
    check "Vector2" in names
    check "computeSum" in names
    check "helperSub" in names
    check "localTemp" notin names
    let cs = res.filterIt(it.label == "computeSum")[0]
    check cs.kind == qkSymbol
    check "(a, b: int): int" in cs.detail
    check "src/utils/math_helpers.nim" in cs.detail
    check formatQuickRow(cs).startsWith("[Sym] computeSum   ")

  test "> action mode matches enabled actions, strips &, shows shortcut":
    let res = queryQuickOpen(">save", files, projDir, syms, acts)
    check res.len == 2
    check res[0].kind == qkAction
    check res[0].label == "Save"
    check res[0].detail == "Ctrl+S"
    check res[1].label == "Save All"
    check res[1].detail == "Shift+Ctrl+S"
    check formatQuickRow(res[0]) == "[Cmd] Save   Ctrl+S"

    # disabled actions are excluded
    let comp = queryQuickOpen(">compile", files, projDir, syms, acts)
    check comp.len == 0

    # hint matching works too
    let theme = queryQuickOpen(">light", files, projDir, syms, acts)
    check theme.len == 1 and theme[0].actId == ord(aTheme)

    # case-insensitive fallback in file, symbol and action modes
    check queryQuickOpen("Main", files, projDir, syms, acts).anyIt(it.kind == qkFile and it.label == "main.nim")
    check queryQuickOpen("@COMPUTESUM", files, projDir, syms, acts).anyIt(it.kind == qkSymbol and it.label == "computeSum")
    check queryQuickOpen(">SAVE", files, projDir, syms, acts).anyIt(it.kind == qkAction and it.actId == ord(aSave))

  test "limit caps results":
    let res = queryQuickOpen("", files, projDir, syms, acts, limit = 2)
    check res.len == 2

  test "bounded top-K limit matches full sorted prefix across modes and ties":
    let tieFiles = @[
      projDir / "a/same.nim",
      projDir / "b/same.nim",
      projDir / "c/z.nim",
      projDir / "d/ab.nim",
      projDir / "e/longname.nim",
      projDir / "f/unit1.nim"
    ]
    for q in ["", "same", "unit", "compute", "@", "@compute", ">", ">s"]:
      let full = queryQuickOpen(q, tieFiles, projDir, syms, acts, limit = 0)
      if full.len > 2:
        let top2 = queryQuickOpen(q, tieFiles, projDir, syms, acts, limit = 2)
        check top2 == full[0 ..< 2]

  let activeFile = projDir / "src/unit1.nim"
  let activeSrc = """
const magicFlag = 42

type
  ZebraBox* = object
    width*, height*: int

proc zebraRun*(n: int): int =
  let localVar = n * 2
  proc innerHelper(k: int): int = k + 1
  result = innerHelper(localVar)

proc alpha*() = discard
proc bareProc* = discard
proc fooB*() = discard
proc fooA*() = discard
"""
  let activeSyms = extractNimSyms(activeSrc)

  test "# empty query returns active file symbols in declaration order":
    let res = queryQuickOpen("#", files, projDir, syms, acts,
                             activeFile = activeFile, activeSyms = activeSyms)
    let names = res.mapIt(it.label)
    check names == @["magicFlag", "ZebraBox", "width", "height", "zebraRun", "innerHelper", "alpha", "bareProc", "fooB", "fooA"]
    check "localVar" notin names
    check "computeSum" notin names
    check res.allIt(it.kind == qkSymbol and it.file == activeFile)
    # Empty typeDetail uses plain "L<line>" while typed symbols use "<detail> · L<line>"
    let magic = res.filterIt(it.label == "magicFlag")[0]
    check magic.detail == "int · L1"
    check magic.line == 0
    let bare = res.filterIt(it.label == "bareProc")[0]
    check bare.detail == "L13"
    check bare.line == 12
    let zrun = res.filterIt(it.label == "zebraRun")[0]
    check zrun.detail == "(n: int): int · L7"
    check zrun.line == 6
    let zbox = res.filterIt(it.label == "ZebraBox")[0]
    check zbox.detail == "object · L4"
    check formatQuickRow(zrun).startsWith("[Sym] zebraRun   (n: int): int · L7")

  test "# fuzzy query is scoped strictly to activeFile":
    # Symbols from other project files in `syms` must not leak into `#` mode.
    let miss = queryQuickOpen("#compute", files, projDir, syms, acts,
                              activeFile = activeFile, activeSyms = activeSyms)
    check miss.len == 0

    let hit = queryQuickOpen("#zeb", files, projDir, syms, acts,
                             activeFile = activeFile, activeSyms = activeSyms)
    let hitNames = hit.mapIt(it.label)
    check "ZebraBox" in hitNames
    check "zebraRun" in hitNames
    check hit.allIt(it.kind == qkSymbol and it.file == activeFile)

    let innerHit = queryQuickOpen("#INNER", files, projDir, syms, acts,
                                  activeFile = activeFile, activeSyms = activeSyms)
    check innerHit.len == 1
    check innerHit[0].label == "innerHelper"
    check innerHit[0].file == activeFile

    # Tied score & label length break by declaration line (`fooB` before `fooA`).
    let tied = queryQuickOpen("#foo", files, projDir, syms, acts,
                              activeFile = activeFile, activeSyms = activeSyms)
    check tied.mapIt(it.label) == @["fooB", "fooA"]

  test "# with empty activeFile returns empty cleanly":
    let res = queryQuickOpen("#", files, projDir, syms, acts,
                             activeFile = "", activeSyms = activeSyms)
    check res.len == 0
    let res2 = queryQuickOpen("#zebra", files, projDir, syms, acts)
    check res2.len == 0

suite "IDE openQuickOpen integration":
  let root = expandFilename(getTempDir()) / ("nimrad-quickopen-" & $getCurrentProcessId())
  removeDir root
  createDir root
  Application.init()
  let ide = newIdeForm(settingsFile = root / "settings.json")
  ide.showWindow(1200, 800)
  ide.showError = proc(text: string) = discard

  test "no project: Command Palette enabled, Quick Open disabled, > action works":
    ide.refreshActions()
    check not ide.acts[aQuickOpen].enabled
    check ide.acts[aCommandPalette].enabled
    let wasDark = ide.isDark
    var seenInit = ""
    ide.askQuickOpen = proc(initialQuery: string,
                            search: proc(q: string): seq[QuickOpenItem]): tuple[ok: bool, item: QuickOpenItem] =
      seenInit = initialQuery
      let items = search(">Dark Theme")
      if items.len > 0: (true, items[0]) else: (false, QuickOpenItem())
    check ide.acts[aCommandPalette].execute()
    check seenInit == ">"
    check ide.isDark != wasDark

  test "with project: jump to unit:line, jump to @symbol, and run >action":
    let projDir = root / "App1"
    check ide.newApplication(projDir, "App1")
    let helperPath = projDir / "helper.nim"
    writeFile(helperPath, """# line 1
# line 2
# line 3
type
  Box* = object
    w*: int

proc computeSum*(a, b: int): int =
  a + b
""")
    check ide.addToProject(helperPath)
    # Switch back to Unit1 so jumps to helper are observable
    discard ide.openUnit("Unit1")
    ide.refreshActions()
    check ide.acts[aQuickOpen].enabled
    check ide.acts[aCommandPalette].enabled

    # 1. Jump to helper.nim:5
    ide.askQuickOpen = proc(initialQuery: string,
                            search: proc(q: string): seq[QuickOpenItem]): tuple[ok: bool, item: QuickOpenItem] =
      let items = search("helper.nim:5")
      if items.len > 0: (true, items[0]) else: (false, QuickOpenItem())
    check ide.openQuickOpen()
    check ide.activeEditor != nil
    check ide.activeEditor.unitName == "helper"
    check ide.activeEditor.code.caretPos.line == 4  # 0-based line 4 == 1-based line 5

    # 2. Jump to @computeSum from Unit1
    discard ide.openUnit("Unit1")
    ide.askQuickOpen = proc(initialQuery: string,
                            search: proc(q: string): seq[QuickOpenItem]): tuple[ok: bool, item: QuickOpenItem] =
      let items = search("@computeSum")
      if items.len > 0: (true, items[0]) else: (false, QuickOpenItem())
    check ide.openQuickOpen()
    check ide.activeEditor.unitName == "helper"
    check ide.activeEditor.code.caretPos.line == 7  # 0-based line 7 == line 8 (`proc computeSum*...`)
    check ide.activeEditor.code.caretPos.col == 5   # column of `computeSum` after `proc `

    # 3. Invoke action via `>`
    let darkBefore = ide.isDark
    ide.askQuickOpen = proc(initialQuery: string,
                            search: proc(q: string): seq[QuickOpenItem]): tuple[ok: bool, item: QuickOpenItem] =
      let items = search(">Dark Theme")
      if items.len > 0: (true, items[0]) else: (false, QuickOpenItem())
    check ide.openQuickOpen(">")
    check ide.isDark != darkBefore

    # 4. Transitioning from empty/action queries lazily loads files and symbols
    ide.askQuickOpen = proc(initialQuery: string,
                            search: proc(q: string): seq[QuickOpenItem]): tuple[ok: bool, item: QuickOpenItem] =
      let actItems = search(">Dark Theme")
      check actItems.len >= 1
      let fileItems = search("")
      check fileItems.anyIt(it.kind == qkFile and it.label == "helper.nim")
      let symItems = search("computeSum")
      check symItems.anyIt(it.kind == qkSymbol and it.label == "computeSum")
      (false, QuickOpenItem())
    check not ide.openQuickOpen(">")

    # 5. Cancel returns false
    ide.askQuickOpen = proc(initialQuery: string,
                            search: proc(q: string): seq[QuickOpenItem]): tuple[ok: bool, item: QuickOpenItem] =
      (false, QuickOpenItem())
    check not ide.openQuickOpen()

  removeDir root
