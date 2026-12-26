## Quick Open preview tests:
## - Pure excerpt extraction, target line context, binary/large-file skipping,
##   and layout compactness rules.
## - Bounded single-worker async loader with coalescing, stale-result, and close guards.
## - Headless UI dialog tests (no disk IO on keystrokes, unsaved open editor
##   contents, commands/narrow compact layouts, keyboard navigation, and Esc
##   leaving tabs, navigation history, MRU, and caret unchanged).

import std/[importutils, math, unittest, os, strutils, sequtils, atomics, locks, monotimes, times]
import ./waits
import nimvcl
import ide/[mainform, session, project, idedialogs, quickopen, quickpreview, quickpreviewview,
            actions, uniteditor, navhistory, recentfiles, findinfiles]

if not existsEnv("SDL_VIDEO_DRIVER"): putEnv("SDL_VIDEO_DRIVER", "offscreen")
putEnv("SDL_RENDER_DRIVER", "software")

Application.init()

proc findQuickOpenWidgets(f: Form): tuple[filter: Edit, lb: ListBox,
                                          splitter: Splitter, pane: QuickPreviewPane] =
  var stack: seq[Control] = @[Control(f)]
  while stack.len > 0:
    let c = stack.pop()
    if c of Edit: result.filter = Edit(c)
    elif c of ListBox: result.lb = ListBox(c)
    elif c of Splitter: result.splitter = Splitter(c)
    elif c of QuickPreviewPane: result.pane = QuickPreviewPane(c)
    if c of Container:
      for ch in Container(c).children:
        stack.add ch

suite "quickpreview excerpt and guards":
  test "preview carries CSS comment state and clears tokens when the file changes":
    privateAccess(QuickPreviewView)
    let view = newQuickPreviewView()
    defer: view.free()
    view.setExcerpt(QuickPreviewExcerpt(status: psReady, path: "site.CSS",
      firstLine: 2, lexPrefixLines: @["/*"], lines: @["inside */", ".box {}"]))
    check view.fTokens[0][0].kind == tkComment
    check view.fTokens[1][0].kind == tkType
    view.setExcerpt(QuickPreviewExcerpt(status: psReady, path: "notes.txt",
      firstLine: 1, lines: @["plain"]))
    check view.fTokens[0].len == 0

  test "previewRequestForItem maps files, symbols, and skips commands":
    let projDir = "/tmp/demo"
    let fItem = QuickOpenItem(kind: qkFile, label: "unit1.nim",
                              file: projDir / "src/unit1.nim", line: 17)
    let fReq = previewRequestForItem(fItem, projDir)
    check fReq.ok
    check fReq.req.displayPath == "src/unit1.nim"
    check fReq.req.targetLine == 17
    check fReq.req.targetCol == 0
    check fReq.req.symbolName == ""

    let sItem = QuickOpenItem(kind: qkSymbol, label: "computeSum",
                              file: projDir / "src/math.nim", line: 7, col: 5)
    let sReq = previewRequestForItem(sItem, projDir)
    check sReq.ok
    check sReq.req.displayPath == "src/math.nim"
    check sReq.req.targetLine == 8   # 0-based -> 1-based
    check sReq.req.targetCol == 6    # 0-based -> 1-based
    check sReq.req.symbolName == "computeSum"

    let aItem = QuickOpenItem(kind: qkAction, label: "Save", actId: ord(aSave))
    check not previewRequestForItem(aItem, projDir).ok

  test "extractPreviewExcerpt slices head, target context, and clamps out-of-range":
    var lines: seq[string]
    for i in 1 .. 100:
      lines.add "let line" & $i & " = " & $i
    let text = lines.join("\n") & "\n"

    # Head preview (targetLine = 0)
    let headReq = QuickPreviewRequest(path: "a.nim", displayPath: "a.nim",
                                      targetLine: 0, headLines: 15)
    let headEx = extractPreviewExcerpt(text, headReq)
    check headEx.status == psReady
    check headEx.firstLine == 1
    check headEx.targetLine == 0
    check headEx.totalLines == 100
    check headEx.lines.len == 15
    check headEx.lines[0] == "let line1 = 1"
    check not headEx.truncatedAbove
    check headEx.truncatedBelow

    # Mid-file target with context and bounded lex prefix
    let midReq = QuickPreviewRequest(path: "a.nim", displayPath: "a.nim",
                                     targetLine: 80, contextBefore: 5, contextAfter: 8)
    let midEx = extractPreviewExcerpt(text, midReq)
    check midEx.status == psReady
    check midEx.firstLine == 75
    check midEx.targetLine == 80
    check midEx.lines.len == 14   # 75..88
    check midEx.lines[midEx.targetLine - midEx.firstLine] == "let line80 = 80"
    check midEx.truncatedAbove and midEx.truncatedBelow
    check midEx.lexPrefixLines.len == DefaultPreviewLexLookback
    check midEx.lexPrefixLines[^1] == "let line74 = 74"

    # Near-start extends window downward
    let nearStart = extractPreviewExcerpt(text, QuickPreviewRequest(
      path: "a.nim", displayPath: "a.nim", targetLine: 2, contextBefore: 5, contextAfter: 8))
    check nearStart.firstLine == 1
    check nearStart.targetLine == 2
    check nearStart.lines.len == 14

    # Out-of-range clamps to EOF and pulls window up
    let pastEof = extractPreviewExcerpt(text, QuickPreviewRequest(
      path: "a.nim", displayPath: "a.nim", targetLine: 999, contextBefore: 5, contextAfter: 8))
    check pastEof.targetLine == 100
    check pastEof.firstLine == 87
    check pastEof.lines[^1] == "let line100 = 100"

  test "BOM, CRLF/CR, valid UTF-8, invalid UTF-8, and long-line capping":
    let raw = "\xEF\xBB\xBF# café 日本語 🚀\r\n" &
              "let bad = \"\xFF\xFE\"\r" &
              "let longLine = \"" & repeat("ä", 600) & "\""
    let ex = extractPreviewExcerpt(raw, QuickPreviewRequest(path: "u.nim", displayPath: "u.nim"))
    check ex.status == psReady
    check ex.lines.len == 3
    check ex.lines[0] == "# café 日本語 🚀"
    check "\xEF\xBF\xBD" in ex.lines[1]
    check ex.lines[2].endsWith("…")
    check ex.lines[2].len < raw.len

  test "binary, large, empty, missing, and directory files are guarded cleanly":
    let root = expandFilename(getTempDir()) / ("nimrad-qp-disk-" & $getCurrentProcessId())
    removeDir root
    createDir root
    defer: removeDir root

    # Binary (NUL bytes)
    let binPath = root / "blob.bin"
    writeFile(binPath, "\x89PNG\r\n\x1A\n\0\0\0\rIHDR")
    let binEx = loadDiskPreviewExcerpt(QuickPreviewRequest(path: binPath, displayPath: "blob.bin"))
    check binEx.status == psBinary
    check "Binary" in binEx.message

    # Binary (high control-byte density without NUL)
    let ctrlPath = root / "ctrl.dat"
    writeFile(ctrlPath, repeat("\x01\x02\x03\x04\x05a", 64))
    check loadDiskPreviewExcerpt(QuickPreviewRequest(path: ctrlPath, displayPath: "ctrl.dat")).status == psBinary

    # Valid UTF-8 text is NOT binary
    let utfPath = root / "utf8.nim"
    writeFile(utfPath, "# naïve résumé — 日本語\necho \"hello\"\n")
    let utfEx = loadDiskPreviewExcerpt(QuickPreviewRequest(path: utfPath, displayPath: "utf8.nim"))
    check utfEx.status == psReady
    check utfEx.lines[0] == "# naïve résumé — 日本語"

    # Large file skipped before full read
    let bigPath = root / "big.nim"
    writeFile(bigPath, repeat("echo 1\n", 120))  # 840 bytes
    let bigEx = loadDiskPreviewExcerpt(QuickPreviewRequest(
      path: bigPath, displayPath: "big.nim", maxBytes: 256))
    check bigEx.status == psTooLarge
    check "Large file" in bigEx.message

    # Empty file
    let emptyPath = root / "empty.nim"
    writeFile(emptyPath, "")
    check loadDiskPreviewExcerpt(QuickPreviewRequest(path: emptyPath, displayPath: "empty.nim")).status == psEmpty

    # Missing file
    let missEx = loadDiskPreviewExcerpt(QuickPreviewRequest(path: root / "nope.nim", displayPath: "nope.nim"))
    check missEx.status == psMissing

    # Directory (non-regular)
    let subDir = root / "sub"
    createDir subDir
    check loadDiskPreviewExcerpt(QuickPreviewRequest(path: subDir, displayPath: "sub")).status == psUnreadable

  test "compact layout policy for commands and narrow dimensions":
    check not shouldStartWithPreview(">", 1360)
    check not shouldStartWithPreview("  > save", 1360)
    check not shouldStartWithPreview("", 640)
    check shouldStartWithPreview("", 1200)
    check shouldStartWithPreview("#", 1200)

    check not shouldShowPreview(">save", 940)
    check not shouldShowPreview("unit1", 600)
    check shouldShowPreview("unit1", 720)
    check shouldShowPreview("#foo", 940)

    let cmdSz = quickOpenInitialSize(">", 1360, 860)
    check not cmdSz.showPreview
    check cmdSz.w == QuickOpenCompactW and cmdSz.h == QuickOpenCompactH

    let narrowSz = quickOpenInitialSize("", 640, 500)
    check not narrowSz.showPreview
    check narrowSz.w == QuickOpenCompactW

    let wideSz = quickOpenInitialSize("", 1360, 860)
    check wideSz.showPreview
    check wideSz.w == QuickOpenPreviewW and wideSz.h == QuickOpenPreviewH

var gLoadCount: Atomic[int]
var gGateOpen: Atomic[bool]
var gFirstStarted: Atomic[bool]
var gSlowPath: string
var gSlowLock: Lock
initLock(gSlowLock)

proc gatedLoader(req: QuickPreviewRequest,
                 isCancelled: QuickPreviewCancelCheck): QuickPreviewExcerpt {.nimcall, gcsafe.} =
  discard gLoadCount.fetchAdd(1)
  var isSlow = false
  {.cast(gcsafe).}:
    withLock gSlowLock:
      isSlow = (gSlowPath.len > 0 and req.path == gSlowPath)
  if isSlow:
    gFirstStarted.store true
    let deadline = getMonoTime() + initDuration(seconds = 60)
    while not gGateOpen.load and getMonoTime() < deadline:
      sleep 5
    if isCancelled != nil and isCancelled():
      return statusExcerpt(psEmpty, req, "")
  loadDiskPreviewExcerpt(req, isCancelled)

suite "quickpreview async guards (worker thread)":
  let root = expandFilename(getTempDir()) / ("nimrad-qp-async-" & $getCurrentProcessId())
  removeDir root
  createDir root

  test "rapid burst coalesces to bounded work and delivers only latest":
    for i in 0 ..< 15:
      writeFile(root / ("f" & $i & ".nim"), "let fileNum = " & $i & "\n")
    gLoadCount.store 0
    gGateOpen.store false
    gFirstStarted.store false
    withLock gSlowLock:
      gSlowPath = root / "f0.nim"
    setQuickPreviewLoader(gatedLoader)
    defer:
      gGateOpen.store true
      setQuickPreviewLoader(nil)
      discard waitQuickPreviewIdle(60_000)

    var delivered: seq[string]
    proc onDelivered(ex: QuickPreviewExcerpt) =
      delivered.add ex.displayPath

    # First request blocks on the worker
    discard requestQuickPreview(QuickPreviewRequest(path: root / "f0.nim", displayPath: "f0.nim"),
                                onDelivered)
    check waitUntil(proc(): bool = gFirstStarted.load)

    # Burst 14 newer requests while worker is busy with f0: queue depth stays 1
    for i in 1 ..< 15:
      discard requestQuickPreview(
        QuickPreviewRequest(path: root / ("f" & $i & ".nim"), displayPath: "f" & $i & ".nim"),
        onDelivered)

    # Release f0; f0 is stale and must NOT be delivered, only f14 runs and delivers
    gGateOpen.store true
    check waitUntil(proc(): bool = delivered.len > 0)
    check waitQuickPreviewIdle(60_000)
    Application.processMessages(20)
    check delivered == @["f14.nim"]
    check gLoadCount.load == 2    # only f0 (in-flight) + f14 (coalesced final)

  test "cancelQuickPreview drops late reply without blocking":
    let slowFile = root / "slow.nim"
    writeFile(slowFile, "let slow = true\n")
    gLoadCount.store 0
    gGateOpen.store false
    gFirstStarted.store false
    withLock gSlowLock:
      gSlowPath = slowFile
    setQuickPreviewLoader(gatedLoader)
    defer:
      gGateOpen.store true
      setQuickPreviewLoader(nil)
      discard waitQuickPreviewIdle(60_000)

    var delivered = 0
    discard requestQuickPreview(QuickPreviewRequest(path: slowFile, displayPath: "slow.nim"),
                                proc(ex: QuickPreviewExcerpt) = inc delivered)
    check waitUntil(proc(): bool = gFirstStarted.load)

    let t0 = getMonoTime()
    cancelQuickPreview()
    check inMilliseconds(getMonoTime() - t0) < 5_000   # the worker is held far longer

    gGateOpen.store true
    check waitQuickPreviewIdle(60_000)
    Application.processMessages(20)
    check delivered == 0

  removeDir root

suite "Quick Open preview dialog (headless UI)":
  let root = expandFilename(getTempDir()) / ("nimrad-qp-dlg-" & $getCurrentProcessId())
  removeDir root
  createDir root

  let fAlpha = root / "alpha.nim"
  let fBeta = root / "beta.nim"
  let fGamma = root / "gamma.nim"
  let fBin = root / "binary.nim"
  let fBig = root / "large.nim"
  writeFile(fAlpha, "# alpha file\nlet alphaVal = 1\n")
  var betaLines: seq[string]
  for i in 1 .. 50:
    if i == 25: betaLines.add "proc targetProc*(x: int): int = x * 2"
    else: betaLines.add "# beta line " & $i
  writeFile(fBeta, betaLines.join("\n") & "\n")
  writeFile(fGamma, "# gamma file\nlet gammaVal = 3\n")
  writeFile(fBin, "ELF\0\0\0\x01\x02binary")
  writeFile(fBig, repeat("let bigLine = 1234567890\n", 80))

  let items = @[
    QuickOpenItem(kind: qkFile, label: "alpha.nim", detail: "alpha.nim", file: fAlpha, line: 0),
    QuickOpenItem(kind: qkFile, label: "beta.nim", detail: "beta.nim:25", file: fBeta, line: 25),
    QuickOpenItem(kind: qkFile, label: "gamma.nim", detail: "gamma.nim", file: fGamma, line: 0),
    QuickOpenItem(kind: qkFile, label: "binary.nim", detail: "binary.nim", file: fBin, line: 0),
    QuickOpenItem(kind: qkFile, label: "large.nim", detail: "large.nim", file: fBig, line: 0)
  ]
  let cmdItems = @[
    QuickOpenItem(kind: qkAction, label: "Save", detail: "Ctrl+S", actId: ord(aSave)),
    QuickOpenItem(kind: qkAction, label: "Dark Theme", detail: "", actId: ord(aTheme))
  ]

  proc testSearch(q: string): seq[QuickOpenItem] =
    let s = q.strip
    if s.startsWith(">"): return cmdItems
    if s.len == 0: return items
    for it in items:
      if s.toLowerAscii in it.label.toLowerAscii:
        result.add it

  test "delayed selection avoids disk IO on keystrokes and loads only settled item":
    gLoadCount.store 0
    gGateOpen.store true
    withLock gSlowLock: gSlowPath = ""
    setQuickPreviewLoader(gatedLoader)
    let prevLoop = modalLoopProc
    defer:
      modalLoopProc = prevLoop
      setQuickPreviewLoader(nil)
      discard waitQuickPreviewIdle(60_000)

    var sawExcerpt: QuickPreviewExcerpt
    var callsDuringKeys = -1
    var callsAfterSettle = -1
    modalLoopProc = proc(f: Form) =
      f.syncMetrics()
      let w = findQuickOpenWidgets(f)
      check w.filter != nil and w.lb != nil and w.pane != nil
      check w.pane.visible

      # Rapidly type and navigate without pausing: ZERO disk IO!
      w.filter.text = "a"
      w.filter.text = "b"
      w.filter.text = ""
      var k = keyDown
      w.filter.onKeyDown(w.filter, k, {})
      k = keyDown
      w.filter.onKeyDown(w.filter, k, {})
      check w.lb.itemIndex == 2   # gamma.nim
      callsDuringKeys = gLoadCount.load

      # Wait for debounce + worker reply
      check waitUntil(proc(): bool = w.pane.excerpt.status == psReady and
                                            w.pane.excerpt.path == fGamma)
      callsAfterSettle = gLoadCount.load
      sawExcerpt = w.pane.excerpt

      # Paint in both light and dark themes
      discard f.paintIfDirty()
      let prevTheme = Application.theme
      Application.theme = themeDark()
      f.invalidate()
      discard f.paintIfDirty()
      Application.theme = prevTheme
      f.modalResult = mrCancel

    let picked = askQuickOpenWithPreview("", testSearch,
      QuickPreviewOptions(projectDir: root, hostWidth: 1200, hostHeight: 800, delayMs: 80))
    check not picked.ok
    check callsDuringKeys == 0
    check callsAfterSettle == 1
    check sawExcerpt.status == psReady
    check sawExcerpt.lines.len >= 2
    check sawExcerpt.lines[1] == "let gammaVal = 3"

  test "target line context highlight, binary skip, and large file skip in dialog":
    let prevLoop = modalLoopProc
    defer: modalLoopProc = prevLoop

    var betaEx, binEx, bigEx: QuickPreviewExcerpt
    var betaScrolled = false
    modalLoopProc = proc(f: Form) =
      f.syncMetrics()
      let w = findQuickOpenWidgets(f)
      # Select beta.nim:25
      w.lb.itemIndex = 1
      check waitUntil(proc(): bool = w.pane.excerpt.status == psReady and
                                            w.pane.excerpt.path == fBeta)
      discard f.paintIfDirty()
      betaEx = w.pane.excerpt
      betaScrolled = w.pane.codeView.scrollPosY > 0.0

      # Select binary.nim
      w.lb.itemIndex = 3
      check waitUntil(proc(): bool = w.pane.excerpt.status == psBinary)
      discard f.paintIfDirty()
      binEx = w.pane.excerpt

      # Select large.nim
      w.lb.itemIndex = 4
      check waitUntil(proc(): bool = w.pane.excerpt.status == psTooLarge)
      discard f.paintIfDirty()
      bigEx = w.pane.excerpt
      f.modalResult = mrCancel

    discard askQuickOpenWithPreview("", testSearch,
      QuickPreviewOptions(projectDir: root, hostWidth: 1200, hostHeight: 800,
                          delayMs: 30, maxBytes: 1200))
    check betaEx.status == psReady
    check betaEx.targetLine == 25
    check betaEx.firstLine < 25
    check betaEx.firstLine + betaEx.lines.len - 1 > 25
    check "proc targetProc*" in betaEx.lines[betaEx.targetLine - betaEx.firstLine]
    check betaScrolled
    check binEx.status == psBinary
    check bigEx.status == psTooLarge

  test "the keyboard moves the line between list and preview":
    let prevLoop = modalLoopProc
    defer: modalLoopProc = prevLoop
    var seen: seq[string]
    modalLoopProc = proc(f: Form) =
      f.syncMetrics()
      let w = findQuickOpenWidgets(f)
      proc tap(k: Key) =
        for kind in [ekKeyDown, ekKeyUp]:
          Application.dispatch(PlatformEvent(kind: kind, windowId: f.win.id, key: k))
      discard f.paintIfDirty()                    # lays the dialog out
      f.activeControl = w.lb
      tap(keyTab)
      if f.activeControl != Control(w.splitter): seen.add "Tab does not reach it"
      let width = w.lb.width
      if width != round((f.width - 24) * QuickOpenListRatio): seen.add "opens at " & $width
      tap(keyRight)
      if w.lb.width != width + SplitterKeyStep: seen.add "Right does not move it"
      tap(keyEscape)
      if w.lb.width != width or f.modalResult != mrNone: seen.add "Escape does not go back"
      tap(keyEscape)
      if f.modalResult != mrCancel: seen.add "Escape does not close"
      f.modalResult = mrCancel
    discard askQuickOpenWithPreview("", testSearch,
      QuickPreviewOptions(projectDir: root, hostWidth: 1200, hostHeight: 800, delayMs: 30))
    check seen == newSeq[string]()

  test "commands and narrow layouts stay compact and resize cleanly":
    let prevLoop = modalLoopProc
    defer: modalLoopProc = prevLoop

    # 1. Command Palette (>) starts compact with preview hidden
    var cmdWidth = 0'f32
    var cmdPaneVis = true
    var cmdAlign = alLeft
    modalLoopProc = proc(f: Form) =
      f.syncMetrics()
      let w = findQuickOpenWidgets(f)
      cmdWidth = f.width
      cmdPaneVis = w.pane.visible
      cmdAlign = w.lb.align
      discard f.paintIfDirty()
      f.modalResult = mrCancel
    discard askQuickOpenWithPreview(">", testSearch,
      QuickPreviewOptions(projectDir: root, hostWidth: 1200, hostHeight: 800, delayMs: 30))
    check cmdWidth == QuickOpenCompactW
    check not cmdPaneVis
    check cmdAlign == alClient

    # 2. Narrow host starts compact with preview hidden
    var narrowW = 0'f32
    var narrowVis = true
    modalLoopProc = proc(f: Form) =
      f.syncMetrics()
      let w = findQuickOpenWidgets(f)
      narrowW = f.width
      narrowVis = w.pane.visible
      f.modalResult = mrCancel
    discard askQuickOpenWithPreview("", testSearch,
      QuickPreviewOptions(projectDir: root, hostWidth: 640, hostHeight: 500, delayMs: 30))
    check narrowW == QuickOpenCompactW
    check not narrowVis

    # 3. Switching to > hides preview; clearing > restores it; narrowing dialog hides it
    var visStart, visCmd, visBack, visNarrow, visWide: bool
    modalLoopProc = proc(f: Form) =
      f.syncMetrics()
      let w = findQuickOpenWidgets(f)
      visStart = w.pane.visible
      w.filter.text = ">"
      visCmd = w.pane.visible
      w.filter.text = ""
      visBack = w.pane.visible
      f.setBounds(f.left, f.top, 560, f.height)
      f.syncMetrics()
      visNarrow = w.pane.visible
      f.setBounds(f.left, f.top, 920, f.height)
      f.syncMetrics()
      visWide = w.pane.visible
      f.modalResult = mrCancel
    discard askQuickOpenWithPreview("", testSearch,
      QuickPreviewOptions(projectDir: root, hostWidth: 1200, hostHeight: 800, delayMs: 30))
    check visStart
    check not visCmd
    check visBack
    check not visNarrow
    check visWide

  test "stale result and close guards protect dialog against slow async loads":
    gLoadCount.store 0
    gGateOpen.store false
    gFirstStarted.store false
    withLock gSlowLock: gSlowPath = fAlpha
    setQuickPreviewLoader(gatedLoader)
    let prevLoop = modalLoopProc
    defer:
      gGateOpen.store true
      modalLoopProc = prevLoop
      setQuickPreviewLoader(nil)
      discard waitQuickPreviewIdle(60_000)

    # Stale guard: slow fAlpha finishes after selecting fast fGamma
    var finalPath = ""
    modalLoopProc = proc(f: Form) =
      f.syncMetrics()
      let w = findQuickOpenWidgets(f)
      check waitUntil(proc(): bool = gFirstStarted.load)
      # Move selection to gamma while alpha is blocked
      w.lb.itemIndex = 2
      gGateOpen.store true
      check waitUntil(proc(): bool = w.pane.excerpt.status == psReady and
                                            w.pane.excerpt.path == fGamma)
      Application.processMessages(30)
      finalPath = w.pane.excerpt.path
      f.modalResult = mrCancel
    discard askQuickOpenWithPreview("", testSearch,
      QuickPreviewOptions(projectDir: root, hostWidth: 1200, hostHeight: 800, delayMs: 25))
    check finalPath == fGamma

    # Close guard: Esc while fAlpha is blocked closes immediately and drops late reply
    gGateOpen.store false
    gFirstStarted.store false
    var closeElapsedMs = 9999'i64
    modalLoopProc = proc(f: Form) =
      f.syncMetrics()
      let w = findQuickOpenWidgets(f)
      check waitUntil(proc(): bool = gFirstStarted.load)
      let t0 = getMonoTime()
      var esc = keyEscape
      w.filter.onKeyDown(w.filter, esc, {})
      check f.modalResult == mrCancel
      closeElapsedMs = inMilliseconds(getMonoTime() - t0)
    discard askQuickOpenWithPreview("", testSearch,
      QuickPreviewOptions(projectDir: root, hostWidth: 1200, hostHeight: 800, delayMs: 25))
    check closeElapsedMs < 5_000
    gGateOpen.store true
    check waitQuickPreviewIdle(60_000)
    Application.processMessages(30)

  test "keyboard navigation and Enter preserve ranking and return selected item":
    let prevLoop = modalLoopProc
    defer: modalLoopProc = prevLoop
    modalLoopProc = proc(f: Form) =
      f.syncMetrics()
      let w = findQuickOpenWidgets(f)
      var k = keyDown
      w.filter.onKeyDown(w.filter, k, {})
      check w.lb.itemIndex == 1
      k = keyEnter
      w.filter.onKeyDown(w.filter, k, {})
    let picked = askQuickOpenWithPreview("", testSearch,
      QuickPreviewOptions(projectDir: root, hostWidth: 1200, hostHeight: 800, delayMs: 200))
    check picked.ok
    check picked.item.label == "beta.nim"
    check picked.item.line == 25

  removeDir root

suite "IDE Quick Open preview integration":
  let root = expandFilename(getTempDir()) / ("nimrad-qp-ide-" & $getCurrentProcessId())
  removeDir root
  createDir root
  let ide = newIdeForm(settingsFile = root / "settings.json")
  ide.showWindow(1200, 800)
  ide.showError = proc(text: string) = discard

  let projDir = root / "AppPreview"
  check ide.newApplication(projDir, "AppPreview")
  let helperPath = projDir / "helper.nim"
  writeFile(helperPath, """# helper header
type
  Box* = object
    w*, h*: int

proc computeSum*(a, b: int): int =
  result = a + b
""")
  let extraPath = projDir / "extra.nim"
  writeFile(extraPath, """# extra unit (closed on disk)
proc extraWork*(n: int): int =
  n * 10
""")
  check ide.addToProject(helperPath)
  check ide.addToProject(extraPath)
  # Close extra so it stays a closed disk file for preview testing
  let extraEd = ide.editorOf("extra")
  if extraEd != nil:
    discard ide.closeEditor(extraEd, promptSave = false)
  let firstUnit = ide.project.units[0].name
  discard ide.openUnit(firstUnit)
  ide.sync()

  test "Quick Open includes highlighted resources without widening Find in Files":
    let savedPicker = ide.askQuickOpen
    defer: ide.askQuickOpen = savedPicker
    ide.askQuickOpen = proc(q: string, search: proc(q: string): seq[QuickOpenItem]):
        tuple[ok: bool, item: QuickOpenItem] =
      for item in search(q):
        if item.kind == qkFile and item.file.extractFilename == q:
          return (true, item)
      result = (false, QuickOpenItem())
    for (name, lang) in [("view.HTML", "html"), ("layout.xml", "xml"),
                         ("data.json", "json"), ("site.css", "css")]:
      let path = projDir / name
      writeFile(path, "test")
      check path notin projectFiles(ide.project, fsFolder)
      require ide.openQuickOpen(name)
      let ed = ide.activeEditor
      check ed.isExternal and ed.code.readOnly and ed.code.language == lang
      check ide.closeEditor(ed, promptSave = false)
      removeFile(path)
    writeFile(projDir / "binary.json", "data\0data")
    check not ide.openQuickOpen("binary.json")
    removeFile(projDir / "binary.json")
    discard ide.openUnit(firstUnit)
    ide.sync()

  test "uses unsaved open editor contents (.nim and .nif) with zero disk IO":
    let u1 = ide.activeEditor
    check u1 != nil and u1.unitName == firstUnit
    u1.showCode()
    let origText = u1.code.text
    u1.code.text = origText & "\nproc unsavedPreviewMarker*(): int =\n  42\n"
    u1.code.modified = true

    # Verify unsaved form text lookup too
    check u1.viewFormAsText()
    let origForm = u1.formText.text
    u1.formText.text = origForm & "\n# unsaved form comment\n"
    u1.formText.modified = true
    let formPath = u1.watchedFiles[1]
    let formBuf = ide.lookupOpenBuffer(formPath)
    check formBuf.found and formBuf.unsaved
    check "# unsaved form comment" in formBuf.text
    when defined(posix):
      # a symlinked spelling of the same file finds the same buffer
      let lnk = getTempDir() / ("nrx-lookup-" & $getCurrentProcessId() & ".lnk")
      removeFile lnk
      createSymlink(formPath, lnk)
      defer: removeFile lnk
      let viaLink = ide.lookupOpenBuffer(lnk)
      check viaLink.found and viaLink.unsaved
    # Restore form view cleanly
    u1.formText.text = origForm
    u1.formText.modified = false
    u1.showCode()

    gLoadCount.store 0
    gGateOpen.store true
    withLock gSlowLock: gSlowPath = ""
    setQuickPreviewLoader(gatedLoader)
    let prevLoop = modalLoopProc
    defer:
      modalLoopProc = prevLoop
      setQuickPreviewLoader(nil)
      discard waitQuickPreviewIdle(60_000)

    var symEx: QuickPreviewExcerpt
    var diskCalls = -1
    modalLoopProc = proc(f: Form) =
      f.syncMetrics()
      let w = findQuickOpenWidgets(f)
      w.filter.text = "#unsavedPreviewMarker"
      check w.lb.count >= 1
      check waitUntil(proc(): bool = w.pane.excerpt.status == psReady and
                                            w.pane.excerpt.symbolName == "unsavedPreviewMarker")
      symEx = w.pane.excerpt
      diskCalls = gLoadCount.load
      discard f.paintIfDirty()
      f.modalResult = mrCancel

    check not ide.openQuickOpen("#")
    check diskCalls == 0
    check symEx.status == psReady
    check symEx.fromOpenBuffer
    check symEx.fromUnsaved
    check headerBadgeText(symEx) == "Unsaved"
    check symEx.targetLine > 0
    check "unsavedPreviewMarker" in symEx.lines[symEx.targetLine - symEx.firstLine]

    # Restore Unit1 text
    u1.code.text = origText
    u1.code.modified = false

  test "Esc leaves tabs, navigation history, MRU, and caret unchanged":
    # Create meaningful state across tabs, nav history, MRU, and caret
    check ide.jumpTo(helperPath, 6, 3)
    check ide.jumpTo(ide.project.nimPathOf(ide.project.units[0]), 3, 4)
    ide.sync()

    let tabsBefore = ide.editors.mapIt(it.unitName)
    let activeIdxBefore = ide.pages.activePageIndex
    let activeUnitBefore = ide.activeEditor.unitName
    let caretBefore = ide.activeEditor.code.caretPos
    let modBefore = ide.activeEditor.modified
    let navLenBefore = ide.navHistory.len
    let navBackBefore = ide.navHistory.canBack
    let navFwdBefore = ide.navHistory.canForward
    let navCurBefore = ide.navHistory.current
    let mruBefore = ide.recentFiles.items()

    let prevLoop = modalLoopProc
    defer: modalLoopProc = prevLoop

    # 1. Quick Open (Ctrl+P): preview a closed disk file + symbol, then press Esc
    modalLoopProc = proc(f: Form) =
      f.syncMetrics()
      let w = findQuickOpenWidgets(f)
      w.filter.text = "extra.nim"
      check waitUntil(proc(): bool = w.pane.excerpt.status == psReady and
                                            w.pane.excerpt.path == extraPath)
      w.filter.text = "@computeSum"
      check waitUntil(proc(): bool = w.pane.excerpt.status == psReady and
                                            w.pane.excerpt.symbolName == "computeSum")
      var esc = keyEscape
      w.filter.onKeyDown(w.filter, esc, {})
      check f.modalResult == mrCancel

    check not ide.openQuickOpen("")
    check ide.editors.mapIt(it.unitName) == tabsBefore
    check ide.pages.activePageIndex == activeIdxBefore
    check ide.activeEditor.unitName == activeUnitBefore
    check ide.activeEditor.code.caretPos == caretBefore
    check ide.activeEditor.modified == modBefore
    check ide.navHistory.len == navLenBefore
    check ide.navHistory.canBack == navBackBefore
    check ide.navHistory.canForward == navFwdBefore
    check ide.navHistory.current == navCurBefore
    check ide.recentFiles.items() == mruBefore

    # 2. Recent Files (Ctrl+E): preview another recent file, then press Esc
    modalLoopProc = proc(f: Form) =
      f.syncMetrics()
      let w = findQuickOpenWidgets(f)
      check w.lb.count >= 1
      check waitUntil(proc(): bool = w.pane.excerpt.status == psReady)
      var esc = keyEscape
      w.filter.onKeyDown(w.filter, esc, {})
      check f.modalResult == mrCancel

    check not ide.openRecentFiles()
    check ide.editors.mapIt(it.unitName) == tabsBefore
    check ide.pages.activePageIndex == activeIdxBefore
    check ide.activeEditor.unitName == activeUnitBefore
    check ide.activeEditor.code.caretPos == caretBefore
    check ide.activeEditor.modified == modBefore
    check ide.navHistory.len == navLenBefore
    check ide.navHistory.canBack == navBackBefore
    check ide.navHistory.canForward == navFwdBefore
    check ide.navHistory.current == navCurBefore
    check ide.recentFiles.items() == mruBefore

  test "closing the IDE releases the preview project before cleanup":
    # Closing also stops the file watcher and joins the other IDE workers.
    ide.askSave = proc(name: string): SaveChoice = scDiscard
    ide.close()
    require ide.editors.len == 0
    Application.shutdown()
    removeDir root
