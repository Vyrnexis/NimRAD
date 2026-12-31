import std/[os, sets, strutils, tables, unittest]
import nimnav

suite "nimnav standalone engine":
  test "cross-file gotoDefinition, hover, completion, signature help, and references":
    let tmp = getTempDir() / ("nimnav_test_" & $getCurrentProcessId())
    removeDir(tmp)
    createDir(tmp / "src")
    defer: removeDir(tmp)

    let modelPath = tmp / "src" / "model.nim"
    let appPath = tmp / "src" / "app.nim"

    let modelSrc = """
type
  Widget* = object
    width*: int
    title*: string

proc resize*(w: var Widget, width, height: int) =
  ## Resize a widget to the given dimensions.
  w.width = width + height

proc labelOf*(w: Widget): string =
  ## Return the widget's display title.
  result = w.title
"""
    let appSrc = """
import ./model

proc run*() =
  var w = Widget(width: 10, title: "ok")
  w.resize(100, 200)
  let s = w.labelOf()
  echo s

proc other() =
  let w = 42
  echo w
"""
    writeFile(modelPath, modelSrc)
    writeFile(appPath, appSrc)

    let appLines = appSrc.splitLines()
    var openBufs = initTable[string, seq[string]]()
    openBufs[appPath] = appLines

    setBufferHooks(
      stamp = proc(p: string): string =
        if p in openBufs: "v1" else: "",
      lines = proc(p: string): seq[string] =
        openBufs.getOrDefault(p)
    )
    defer: setBufferHooks(nil, nil)

    let nimonyActive = configureForProject(tmp)
    check not nimonyActive

    # Go to definition across module + UFCS (`w.resize(100, 200)` -> line 4, col 4 is `resize`)
    let defs = gotoDefinition(appPath, appLines, line = 4, col = 5)
    check defs.len >= 1
    check defs[0].path == modelPath
    check defs[0].line == 5

    # Hover shows doc comment / signature
    let h = hoverInfo(appPath, appLines, line = 4, col = 5)
    check "resize" in h
    check "Resize a widget" in h

    # Dot completion on `w.` offers fields and UFCS methods
    var compLines = appLines
    compLines[4] = "  w."
    openBufs[appPath] = compLines
    setBufferHooks(
      stamp = proc(p: string): string =
        if p in openBufs: "v2" else: "",
      lines = proc(p: string): seq[string] =
        openBufs.getOrDefault(p)
    )
    let comp = completeAt(appPath, compLines, line = 4, col = 4)
    check comp.member
    var labels: seq[string] = @[]
    for it in comp.items:
      labels.add it.label
    check "width" in labels
    check "title" in labels
    check "resize" in labels
    check "labelOf" in labels

    # Restore appLines for signature help & references
    openBufs[appPath] = appLines
    setBufferHooks(
      stamp = proc(p: string): string =
        if p in openBufs: "v3" else: "",
      lines = proc(p: string): seq[string] =
        openBufs.getOrDefault(p)
    )

    # Signature help at second argument of `w.resize(100, 200)`
    let sig = signatureHelpAt(appPath, appLines, line = 4, col = 16)
    check sig.overloads.len >= 1
    check "resize" in sig.overloads[0].signature
    check sig.activeParam == 1

    # References to `resize` across both files
    let refs = findReferences(appPath, appLines, line = 4, col = 5, @[appPath, modelPath])
    check refs.locations.len == 2
    var refPaths: seq[string] = @[]
    for r in refs.locations:
      refPaths.add r.path
    check appPath in refPaths
    check modelPath in refPaths

    # Local variable `w` in `run` does not leak to `w` in `other`
    let localRefs = findReferences(appPath, appLines, line = 3, col = 6, @[appPath, modelPath])
    check localRefs.locations.len == 3
    for r in localRefs.locations:
      check r.line <= 6

  test "Nimony project detection, case-sensitive matching, and answer line parsing":
    let tmp = getTempDir() / ("nimnav_nimony_" & $getCurrentProcessId())
    removeDir(tmp)
    createDir(tmp / "sub")
    defer: removeDir(tmp)

    writeFile(tmp / "nimony.args", "--define:demo\n")
    check isNimonyProject(tmp / "sub")
    check detectNimonyMarker(tmp / "sub") == tmp / "nimony.args"

    let isNim3 = configureForProject(tmp)
    check isNim3
    check isNimonyMode()
    check nxExact

    # Case-sensitive resolution in Nimony mode: `myVar` != `my_var`
    let nim3Path = tmp / "main.nim"
    let nim3Src = """
let myVar = 1
let my_var = 2
echo myVar
echo my_var
"""
    writeFile(nim3Path, nim3Src)
    let lines = nim3Src.splitLines()
    let d1 = gotoDefinition(nim3Path, lines, line = 2, col = 6)
    let d2 = gotoDefinition(nim3Path, lines, line = 3, col = 6)
    check d1.len == 1 and d1[0].line == 0
    check d2.len == 1 and d2[0].line == 1

    # Nimony CLI output parser
    let parsed = parseNimonyAnswerLines("sub/foo.nim(12, 5)\n/abs/bar.nim(1, 1)\n", tmp)
    check parsed.len == 2
    check parsed[0].path == tmp / "sub" / "foo.nim"
    check parsed[0].line == 11 and parsed[0].col == 4
    check parsed[1].path == "/abs/bar.nim"
    check parsed[1].line == 0 and parsed[1].col == 0

  test "platform defines, project define switching, style-insensitive refs, and budget truncation":
    let tmp = getTempDir() / ("nimnav_defs_" & $getCurrentProcessId())
    removeDir(tmp)
    createDir(tmp)
    defer: removeDir(tmp)

    let hostPlat =
      when defined(linux): "linux"
      elif defined(macosx): "macosx"
      elif defined(windows): "windows"
      else: "posix"

    let platPath = tmp / "plat.nim"
    let platSrc =
      "when defined(" & hostPlat & "):\n" &
      "  proc platFn*(a: int) = discard a\n" &
      "else:\n" &
      "  proc platFn*(a: string) = discard a\n" &
      "when defined(featA):\n" &
      "  proc featFn*(): int = 1\n" &
      "else:\n" &
      "  proc featFn*(): int = 2\n" &
      "when defined(level):\n" &
      "  proc levelFn*(): int = 10\n" &
      "else:\n" &
      "  proc levelFn*(): int = 20\n" &
      "platFn(1)\n" &
      "discard featFn()\n" &
      "discard levelFn()\n"
    writeFile(platPath, platSrc)
    let platLines = platSrc.splitLines()

    discard configureForProject(tmp, defines = @["featA", "level=2"])
    # Host platform branch is selected
    let pDefs = gotoDefinition(platPath, platLines, line = 12, col = 2)
    require pDefs.len >= 1
    check pDefs[0].line == 1
    # Project defines `featA` and `level=2` are active (only the `when` branch is indexed)
    check "featA" in nxDefines
    check "level" in nxDefines
    let fDefs1 = gotoDefinition(platPath, platLines, line = 13, col = 9)
    require fDefs1.len == 1
    check fDefs1[0].line == 5
    let lDefs1 = gotoDefinition(platPath, platLines, line = 14, col = 9)
    require lDefs1.len == 1
    check lDefs1[0].line == 9

    # Reconfiguring without `featA` does not leak old defines and invalidates cached files
    discard configureForProject(tmp, defines = @[])
    check "featA" notin nxDefines
    check "level" notin nxDefines
    let fDefs2 = gotoDefinition(platPath, platLines, line = 13, col = 9)
    check fDefs2.len == 2

    # Style-insensitive prefilter finds `run_counter` when searching for `runCounter`
    let styleA = tmp / "style_a.nim"
    let styleB = tmp / "style_b.nim"
    let styleASrc = "proc runCounter*() = discard\nrunCounter()\n"
    let styleBSrc = "import ./style_a\nrun_counter()\n"
    writeFile(styleA, styleASrc)
    writeFile(styleB, styleBSrc)
    let styleRefs = findReferences(styleA, styleASrc.splitLines(), line = 0, col = 6, @[styleA, styleB])
    check not styleRefs.truncated
    check styleRefs.locations.len == 3
    var refFiles: seq[string] = @[]
    for r in styleRefs.locations:
      refFiles.add r.path
    check styleA in refFiles
    check styleB in refFiles

    # Expired budget stops cleanly and sets `truncated = true` instead of adding unrelated matches
    let unA = tmp / "un_a.nim"
    let unB = tmp / "un_b.nim"
    let unASrc = "proc dupSym*() = discard\ndupSym()\n"
    let unBSrc = "proc dupSym*() = discard\ndupSym()\n"
    writeFile(unA, unASrc)
    writeFile(unB, unBSrc)
    let truncRefs = findReferences(unA, unASrc.splitLines(), line = 0, col = 6, @[unA, unB], budgetMs = -1)
    check truncRefs.truncated
    check truncRefs.locations.len == 0
