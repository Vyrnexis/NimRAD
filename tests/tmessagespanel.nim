## The Messages window: a right click selects the row under the mouse before
## the context menu opens, so Quick Fix acts on that message.
import std/[unittest, os, strutils]
import nimvcl
import ide/[testmodel, testscan, testparse, messagespanel, messages, icons, quickfix]

if not existsEnv("SDL_VIDEO_DRIVER"): putEnv("SDL_VIDEO_DRIVER", "offscreen")
putEnv("SDL_RENDER_DRIVER", "software")

Application.init()
let host = newForm(nil, 900, 400)
host.show()
let panel = newMessagesPanel(host, makeIdeIcons())
panel.root.align = alClient
host.syncMetrics()

proc fire(kind: EventKind, p: PointF, button: MouseButton) =
  Application.dispatch(PlatformEvent(kind: kind, windowId: host.win.id, x: p.x, y: p.y,
                                     button: button, clicks: 1))

proc rightClick(p: PointF) =
  discard host.paintIfDirty()
  fire(ekMouseDown, p, mbRight)
  fire(ekMouseUp, p, mbRight)
  Application.processMessages(0)
  # close the context menu again
  Application.dispatch(PlatformEvent(kind: ekKeyDown, windowId: host.win.id, key: keyEscape))
  Application.processMessages(0)

proc rowCentre(i: int): PointF =
  let r = panel.list.itemRect(i)
  panel.list.clientToForm(pointF(r.x + 40, r.y + r.h / 2))

suite "Messages context menu":
  test "a right click selects the row under the mouse":
    panel.feedLines(@["/p/unit1.nim(3, 5) Error: undeclared identifier: 'a'",
                      "/p/unit1.nim(4, 5) Error: undeclared identifier: 'b'",
                      "/p/unit1.nim(5, 5) Error: undeclared identifier: 'c'"])
    panel.finish()
    check panel.msgs.len == 3
    check panel.selectedMessage == -1
    discard host.paintIfDirty()
    rightClick(rowCentre(1))
    check panel.selectedMessage == 1
    rightClick(rowCentre(2))
    check panel.selectedMessage == 2
    rightClick(rowCentre(0))
    check panel.selectedMessage == 0

  test "a right click below the rows clears the selection":
    panel.list.itemIndex = 1
    let r = panel.list.itemRect(2)
    rightClick(panel.list.clientToForm(pointF(r.x + 40, r.bottom + 60)))
    check panel.selectedMessage == -1

  test "the fixes offered are those of the right-clicked row":
    panel.fixes[1] = @[QuickFix(kind: fkAddImport, title: "Add import x", ident: "b", modules: @["x"])]
    rightClick(rowCentre(1))
    check panel.selectedMessage == 1
    check panel.fixesOf(panel.selectedMessage).len == 1

# ---------------------------------------------------------------------------
# The filter bar

proc captions(): seq[string] =
  for i in 0 ..< panel.list.items.count: result.add panel.list.items[i].caption

proc tags(): seq[int] =
  for i in 0 ..< panel.list.items.count: result.add panel.list.items[i].tag

proc has(sub: string): bool =
  for c in captions():
    if sub in c: return true

proc liveMsg(kind: MessageKind, file, text: string): Message =
  Message(kind: kind, file: file, line: 7, col: 2, text: text)

proc resetPanel() =
  panel.clearFilter()
  panel.clearLiveDiagnostics()
  panel.showHints = true
  panel.clear()
  panel.onJump = nil

proc fill() =
  ## build: 0 error, 1 warning, 2 hint, 3 error in other.nim; a note; 2 live
  panel.feedLines(@["/p/unit1.nim(3, 5) Error: undeclared identifier: 'Alpha'",
                    "/p/unit1.nim(4, 5) Warning: unused import Beta [UnusedImport]",
                    "/p/unit1.nim(5, 5) Hint: gamma is declared but not used [XDeclaredButNotUsed]",
                    "/p/other.nim(6, 1) Error: type mismatch Delta"])
  panel.finish()
  panel.addNote("Build FAILED")
  panel.setLiveDiagnostics(@[liveMsg(MessageKind.mkError, "/p/live.nim", "live error Eps"),
                             liveMsg(MessageKind.mkWarning, "/p/live.nim", "live warning Zeta"),
                             liveMsg(MessageKind.mkHint, "/p/live.nim", "live hint Eta")])

suite "Messages filter bar":
  setup:
    resetPanel()

  test "the bar is built above the list with the default filter":
    check panel.filterBar != nil
    check panel.filterBar.align == alTop
    check panel.filterBar.height == 30
    check panel.filterKindCtrl.align == alLeft
    check panel.filterKindCtrl.width >= 220
    check panel.filterKindCtrl.items.len == 4
    check panel.filterKindCtrl.itemIndex == 0
    check panel.filterEdit.align == alClient
    check panel.filterEdit.placeholder == "Filter messages..."
    check panel.list.align == alClient
    check panel.filterKind == mfAll
    check panel.filterText == ""

  test "All lists the live rows, the build rows and the notes":
    fill()
    check panel.list.items.count == 8
    check tags() == @[-2, -3, -4, 0, 1, 2, 3, -1]
    check panel.msgs.len == 4
    check panel.errorCount == 2
    check panel.warningCount == 1

  test "Errors lists the live and build errors, no warnings, hints or notes":
    fill()
    panel.setFilterKind(mfErrors)
    check panel.filterKind == mfErrors
    check tags() == @[-2, 0, 3]
    check has("[live] Error: live error Eps")
    check not has("Build FAILED")
    check not has("Warning")

  test "Warnings lists the live and build warnings only":
    fill()
    panel.setFilterKind(mfWarnings)
    check tags() == @[-3, 1]
    check has("[live] Warning: live warning Zeta")
    check has("Warning: unused import Beta")
    check not has("Error")
    check not has("Build FAILED")

  test "Live lists only the live diagnostics":
    fill()
    panel.setFilterKind(mfLive)
    check tags() == @[-2, -3, -4]
    check not has("undeclared")
    check not has("Build FAILED")

  test "Live respects showHints":
    fill()
    panel.setFilterKind(mfLive)
    panel.showHints = false
    check tags() == @[-2, -3]
    panel.showHints = true
    check tags() == @[-2, -3, -4]

  test "showHints still hides the build hints under All":
    fill()
    panel.showHints = false
    check tags() == @[-2, -3, 0, 1, 3, -1]
    panel.showHints = true
    check panel.list.items.count == 8

  test "the text matches case-insensitively in the message":
    fill()
    panel.setFilterText("ALPHA")
    check panel.filterText == "ALPHA"
    check tags() == @[0]
    panel.setFilterText("live")
    check tags() == @[-2, -3, -4]

  test "the text matches the file name":
    fill()
    panel.setFilterText("OTHER.nim")
    check tags() == @[3]
    panel.setFilterText("unit1")
    check tags() == @[0, 1, 2]
    panel.setFilterText("live.nim")
    check tags() == @[-2, -3, -4]

  test "the directory is not matched, only the file name":
    fill()
    panel.setFilterText("/p/")
    check panel.list.items.count == 0

  test "the text matches the notes of the IDE":
    fill()
    panel.setFilterText("failed")
    check tags() == @[-1]
    check has("Build FAILED")

  test "surrounding blanks of the text are ignored, blank text filters nothing":
    fill()
    panel.setFilterText("  alpha  ")
    check tags() == @[0]
    panel.setFilterText("   ")
    check panel.list.items.count == 8

  test "the kind and the text combine":
    fill()
    panel.setFilterKind(mfErrors)
    panel.setFilterText("delta")
    check tags() == @[3]
    panel.setFilterText("eps")
    check tags() == @[-2]
    panel.setFilterText("beta")
    check panel.list.items.count == 0
    panel.setFilterKind(mfWarnings)
    check tags() == @[1]
    panel.setFilterKind(mfLive)
    check panel.list.items.count == 0

  test "a note is hidden by any kind but All":
    panel.addNote("Build succeeded")
    check panel.list.items.count == 1
    for k in [mfErrors, mfWarnings, mfLive]:
      panel.setFilterKind(k)
      check panel.list.items.count == 0
    panel.setFilterKind(mfAll)
    check panel.list.items.count == 1

  test "the filter changes the rows, not the messages":
    fill()
    panel.setFilterKind(mfLive)
    panel.setFilterText("zzz")
    check panel.list.items.count == 0
    check panel.msgs.len == 4
    check panel.liveDiags.len == 3
    check panel.errorCount == 2
    check panel.warningCount == 1
    check panel.fixes.len == 4
    panel.clearFilter()
    check panel.list.items.count == 8

  test "setFilterKind updates the segmented control without re-entry":
    fill()
    panel.setFilterKind(mfWarnings)
    check panel.filterKindCtrl.itemIndex == ord(mfWarnings)
    check tags() == @[-3, 1]
    panel.setFilterKind(mfWarnings)           # again: nothing changes
    check tags() == @[-3, 1]

  test "choosing a segment sets the filter":
    fill()
    panel.filterKindCtrl.itemIndex = ord(mfErrors)
    check panel.filterKind == mfErrors
    check tags() == @[-2, 0, 3]
    panel.filterKindCtrl.itemIndex = ord(mfLive)
    check panel.filterKind == mfLive
    check tags() == @[-2, -3, -4]
    panel.filterKindCtrl.itemIndex = ord(mfAll)
    check panel.filterKind == mfAll
    check panel.list.items.count == 8

  test "typing in the box sets the filter":
    fill()
    panel.filterEdit.text = "beta"
    check panel.filterText == "beta"
    check tags() == @[1]
    panel.filterEdit.text = ""
    check panel.filterText == ""
    check panel.list.items.count == 8

  test "setFilterText updates the box":
    fill()
    panel.setFilterText("gamma")
    check panel.filterEdit.text == "gamma"
    check tags() == @[2]

  test "clearFilter resets the kind, the text and both controls":
    fill()
    panel.setFilterKind(mfErrors)
    panel.setFilterText("delta")
    check panel.list.items.count == 1
    panel.clearFilter()
    check panel.filterKind == mfAll
    check panel.filterText == ""
    check panel.filterKindCtrl.itemIndex == 0
    check panel.filterEdit.text == ""
    check panel.list.items.count == 8
    panel.clearFilter()                       # idempotent
    check panel.list.items.count == 8

  test "each filter over a build and a live diagnostic together":
    let m = panel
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
    m.setLiveDiagnostics(@[])
    m.clear()

  test "clear keeps the filter and applies it to the next build":
    fill()
    panel.setFilterKind(mfErrors)
    panel.setFilterText("undeclared")
    check tags() == @[0]
    panel.clear()
    check panel.msgs.len == 0
    check panel.filterKind == mfErrors
    check panel.filterText == "undeclared"
    check panel.filterEdit.text == "undeclared"
    check panel.list.items.count == 0          # the live ones do not match
    panel.feedLines(@["/p/unit1.nim(1, 1) Error: undeclared identifier: 'q'",
                      "/p/unit1.nim(2, 1) Error: other problem",
                      "/p/unit1.nim(3, 1) Warning: undeclared thing"])
    panel.finish()
    check panel.msgs.len == 3
    check tags() == @[0]

  test "clear keeps the matching live rows listed":
    fill()
    panel.setFilterKind(mfLive)
    panel.clear()
    check tags() == @[-2, -3, -4]

  test "rows added while filtered are listed only when they match":
    panel.setFilterKind(mfWarnings)
    panel.feedLines(@["/p/a.nim(1, 1) Error: bad",
                      "/p/a.nim(2, 1) Warning: careful"])
    panel.finish()
    panel.addNote("Done")
    check panel.msgs.len == 2
    check tags() == @[1]
    panel.setFilterKind(mfAll)
    check tags() == @[0, 1, -1]

  test "changing the live diagnostics honours the filter":
    panel.setFilterKind(mfErrors)
    panel.setLiveDiagnostics(@[liveMsg(MessageKind.mkError, "/p/l.nim", "e"),
                               liveMsg(MessageKind.mkWarning, "/p/l.nim", "w")])
    check tags() == @[-2]
    panel.clearLiveDiagnostics()
    check panel.list.items.count == 0

  test "rowOf and select skip a hidden message":
    fill()
    panel.setFilterKind(mfErrors)
    check panel.rowOf(0) >= 0
    check panel.rowOf(1) == -1                 # the warning is hidden
    check panel.rowOf(3) >= 0
    panel.select(3)
    check panel.selectedMessage == 3
    panel.select(1)                            # not listed: selection stays
    check panel.selectedMessage == 3

  test "jumpNext visits only the listed messages":
    fill()
    var jumped: seq[string]
    panel.onJump = proc(file: string, line, col: int) = jumped.add file.extractFilename & ":" & $line
    panel.setFilterKind(mfErrors)
    check panel.nextJumpable() == 0
    check panel.jumpNext()
    check panel.jumpNext()
    check panel.jumpNext()                     # wraps
    check jumped == @["unit1.nim:3", "other.nim:6", "unit1.nim:3"]
    check panel.cursor == 0

  test "jumpNext follows the text filter":
    fill()
    var jumped: seq[string]
    panel.onJump = proc(file: string, line, col: int) = jumped.add file.extractFilename & ":" & $line
    panel.setFilterText("other.nim")
    check panel.jumpNext()
    check panel.jumpNext()
    check jumped == @["other.nim:6", "other.nim:6"]

  test "jumpNext finds nothing when no message is listed":
    fill()
    panel.setFilterKind(mfLive)
    check panel.nextJumpable() == -1
    check not panel.jumpNext()
    panel.setFilterKind(mfAll)
    panel.setFilterText("no such text")
    check panel.nextJumpable() == -1
    check not panel.jumpNext()
    panel.clearFilter()
    check panel.nextJumpable() == 0

  test "double click on a row of a filtered list jumps to that message":
    fill()
    var got: seq[string]
    panel.onJump = proc(file: string, line, col: int) = got.add file.extractFilename & ":" & $line
    panel.setFilterText("delta")
    check panel.list.items.count == 1
    check panel.selectedMessage == -1
    panel.list.itemIndex = 0
    check panel.selectedMessage == 3
    panel.list.onItemDblClick(panel.list, 0, 0)
    check got == @["other.nim:6"]
    check panel.cursor == 3
    var key = keyEnter                          # Enter does the same
    panel.list.doKeyDown(key, {})
    check key == Key(0) and got == @["other.nim:6", "other.nim:6"]
    panel.list.itemIndex = -1
    key = keyEnter
    panel.list.doKeyDown(key, {})
    check got.len == 2

  test "the matches of Find in Files have their own filter":
    discard panel.beginSearch()
    panel.addMatch("/p/needle.nim", 4, 1, "let x = 1")
    panel.addMatch("/p/hay.nim", 9, 1, "let needle = 2")
    check panel.searchList.items.count == 2
    panel.setSearchFilterText("needle")
    check panel.searchList.items.count == 2    # one by file name, one by text
    panel.setSearchFilterText("hay.nim")
    check panel.searchList.items.count == 1 and panel.searchList.items[0].tag == 1
    panel.setFilterKind(mfErrors)               # the build filter does not touch them
    check panel.searchList.items.count == 1
    check panel.msgs.len == 0
    panel.setSearchFilterText("")
    panel.clearFilter()

suite "Messages search results":
  setup:
    panel.clear()
    panel.clearFilter()
    discard panel.beginSearch()
    panel.setSearchFilterText("")
    panel.showMessages()

  test "a search during a streaming build keeps the build feedback":
    var quick = 0
    panel.fixProvider = proc(m: Message): seq[QuickFix] =
      inc quick
      @[QuickFix(title: "Add import")]
    panel.setFilterKind(mfErrors)
    panel.feedLines(["a.nim(3, 5) Error: undeclared identifier: 'x'"])
    panel.feed "a.nim(7, 1) Warning: unused"
    panel.addOutput "raw output"
    # the compiler line is still open when the search runs
    panel.feed "b.nim(9, 2) Error: type mismatch"
    let outputBefore = panel.output.lines.text
    let gen = panel.beginSearch()
    panel.addSearchNote("Find in Files: 'x'")
    panel.addMatch("/p/c.nim", 4, 1, "let x = 1")
    panel.addMatch("/p/d.nim", 8, 1, "x = 2")
    panel.feed "c.nim(1, 1) Error: more"            # the build goes on
    panel.finish()
    check panel.isCurrentSearch(gen)
    check panel.errorCount == 3 and panel.warningCount == 1
    check panel.msgs.len == 4
    check panel.fixesOf(0).len == 1 and panel.fixesOf(3).len == 1
    check panel.output.lines.text.startsWith(outputBefore)
    check panel.filterKind == mfErrors
    check panel.list.items.count == 3                # the errors still listed
    check panel.searchList.items.count == 3          # note + 2 hits, whatever the filter
    check panel.root.activePageIndex == SearchPage
    panel.fixProvider = nil

  test "a fix that was used leaves the details too":
    panel.clear()
    panel.setFilterKind(mfAll)
    panel.fixProvider = proc(m: Message): seq[QuickFix] = @[QuickFix(title: "Add import")]
    panel.feed "a.nim(3, 5) Error: undeclared identifier: 'x'"
    panel.finish()
    panel.fixProvider = nil
    panel.select 0
    panel.updateDetails()
    check "Quick fix" in panel.details.lines.text
    panel.clearFixes 0
    check "Quick fix" notin panel.details.lines.text

  test "F8 goes through the search hits on the Search page, F8 elsewhere through the build":
    var got: seq[string]
    panel.onJump = proc(file: string, line, col: int) = got.add file.extractFilename & ":" & $line
    panel.setFilterKind(mfErrors)
    panel.feed "a.nim(3, 5) Error: boom"
    panel.finish()
    discard panel.beginSearch()
    panel.addMatch("/p/c.nim", 4, 1, "let x = 1")
    panel.addMatch("/p/d.nim", 8, 1, "x = 2")
    check panel.hasJumpTarget()
    check panel.jumpNext() and panel.jumpNext() and panel.jumpNext()
    check got == @["c.nim:4", "d.nim:8", "c.nim:4"]      # wraps within the search
    check panel.cursor == -1
    got.setLen 0
    panel.showMessages()
    check panel.jumpNext()
    check got == @["a.nim:3"]
    check panel.searchCursor == 0

  test "the hits are listed and F8 works with only search results":
    panel.setFilterKind(mfErrors)
    panel.showMessages()
    discard panel.beginSearch()
    panel.addMatch("/p/c.nim", 4, 1, "let x = 1")
    check panel.nextJumpable() == -1
    var got: seq[string]
    panel.onJump = proc(file: string, line, col: int) = got.add file.extractFilename & ":" & $line
    check panel.jumpNext()
    check got == @["c.nim:4"]

  test "a reply of an older search is stale":
    let usages = panel.requestSearch()
    let second = panel.requestSearch()
    check not panel.isCurrentSearch(usages) and panel.isCurrentSearch(second)
    let find = panel.beginSearch()                  # Find in Files supersedes the request
    check not panel.isCurrentSearch(second) and panel.isCurrentSearch(find)

  test "starting a search empties only the search results":
    panel.feed "a.nim(3, 5) Error: boom"
    panel.finish()
    discard panel.beginSearch()
    panel.addMatch("/p/c.nim", 4, 1, "x")
    discard panel.beginSearch()
    check panel.searchHits.len == 0 and panel.searchList.items.count == 0
    check panel.searchCursor == -1
    check panel.errorCount == 1 and panel.msgs.len == 1


# ---------------------------------------------------------------------------
# The context menus (Messages list and Output log)

proc popupOf(c: Control): PopupMenu =
  let pm = c.popupMenu
  doAssert pm != nil
  if pm.onPopup != nil: pm.onPopup(pm)
  pm

suite "Messages context menus":
  setup:
    panel.clear()
    resetPanel()

  test "list menu has Quick Fix, Jump, Copy, separator, Clear":
    let pm = panel.list.popupMenu
    check pm != nil
    check pm.items.count == 5
    check pm.items[0].caption.startsWith("&Quick Fix")
    check pm.items[1].caption == "&Jump to Source"
    check pm.items[2].caption == "&Copy Message"
    check pm.items[3].isSeparator
    check pm.items[4].caption == "C&lear Messages"

  test "nothing selected: Quick Fix, Jump and Copy are disabled":
    let pm = popupOf(panel.list)
    check not pm.items[0].enabled
    check not pm.items[1].enabled
    check not pm.items[2].enabled
    check pm.items[4].enabled

  test "a located message enables Jump and Copy; Jump and Copy act on it":
    panel.feedLines(@["/p/unit1.nim(3, 5) Error: undeclared identifier: 'a'"])
    panel.finish()
    var got: seq[string]
    panel.onJump = proc(file: string, line, col: int) = got.add file.extractFilename & ":" & $line
    panel.select 0
    let pm = popupOf(panel.list)
    check pm.items[1].enabled
    check pm.items[2].enabled
    check not pm.items[0].enabled                 # no fix provided
    pm.items[1].click()
    check got == @["unit1.nim:3"]
    check panel.cursor == 0
    pm.items[2].click()
    check Application.clipboard == panel.msgs[0].text
    panel.onJump = nil
    discard popupOf(panel.list)
    check not pm.items[1].enabled                 # no jump callback

  test "a live diagnostic can be jumped to and copied":
    panel.setLiveDiagnostics(@[liveMsg(MessageKind.mkError, "/p/live.nim", "live problem")])
    var got: seq[string]
    panel.onJump = proc(file: string, line, col: int) = got.add file.extractFilename & ":" & $line
    panel.list.itemIndex = 0
    let pm = popupOf(panel.list)
    check pm.items[1].enabled
    pm.items[1].click()
    check got == @["live.nim:7"]
    pm.items[2].click()
    check Application.clipboard == "live problem"
    panel.onJump = nil

  test "a note can be copied but not jumped to":
    panel.addNote("Build succeeded")
    panel.list.itemIndex = 0
    let pm = popupOf(panel.list)
    check not pm.items[1].enabled
    check pm.items[2].enabled
    pm.items[2].click()
    check Application.clipboard == "Build succeeded"

  test "Clear Messages empties the list and the output":
    panel.feedLines(@["/p/unit1.nim(3, 5) Error: undeclared identifier: 'a'"])
    panel.finish()
    check panel.list.items.count == 1
    let pm = popupOf(panel.list)
    pm.items[4].click()
    check panel.list.items.count == 0
    check panel.msgs.len == 0
    check panel.output.lines.text.len == 0

  test "Output menu: Copy needs a selection, Copy All needs text":
    let om = popupOf(panel.output)
    check om.items.count == 4
    check om.items[0].caption == "&Copy"
    check om.items[1].caption == "Copy &All"
    check om.items[2].isSeparator
    check om.items[3].caption == "C&lear Output"
    check not om.items[0].enabled
    check not om.items[1].enabled
    panel.addOutputLines(@["alpha", "beta"])
    discard popupOf(panel.output)
    check not om.items[0].enabled
    check om.items[1].enabled
    panel.output.select(0, 5)
    discard popupOf(panel.output)
    check om.items[0].enabled
    om.items[0].click()
    check Application.clipboard == "alpha"
    om.items[1].click()
    check Application.clipboard == panel.output.lines.text
    check "beta" in Application.clipboard

  test "Clear Output empties only the output":
    panel.feedLines(@["/p/unit1.nim(3, 5) Error: undeclared identifier: 'a'"])
    panel.finish()
    let om = popupOf(panel.output)
    om.items[3].click()
    check panel.output.lines.text.len == 0
    check panel.list.items.count == 1

suite "Tests page":
  # a page of its own: a build never touches it, and it keeps its rows
  var tree: TestTree
  let ta = TestFile(path: "/p/tests/ta.nim", rel: "tests/ta.nim", usesUnittest: true, scanned: true,
                    suites: @[DeclaredSuite(name: "A", line: 2)],
                    tests: @[DeclaredTest(suite: "A", name: "one", line: 3),
                             DeclaredTest(suite: "A", name: "two", line: 5)])
  tree.applyDiscovery(@[ta])
  let tp = panel.tests
  tp.sync tree
  let fid = tree.findFile("tests/ta.nim")
  let one = tree.findTest(fid, "A", "one")
  let two = tree.findTest(fid, "A", "two")

  test "the page is the fourth and shows the discovered tree":
    check panel.root.pageCount == 4
    check TestsPage == 3
    check tp.rowOf(fid) != nil and tp.rowOf(one) != nil
    check tp.summary.caption == "2 not run"
    check tp.rowOf(one).imageIndex == icInfo

  test "results update the rows in place and keep expansion and selection":
    let row = tp.rowOf(one)
    let suiteRow = tp.rowOf(tree.nodes[fid].children[0])
    suiteRow.expanded = true
    tp.select two
    tree.applyEvent(fid, TestEvent(kind: ekResult, suite: "A", name: "one", status: tsPassed, durationMs: 12))
    tree.applyEvent(fid, TestEvent(kind: ekResult, suite: "A", name: "two", status: tsFailed, durationMs: -1,
                                   failures: @[TestFailure(file: "/p/tests/ta.nim", line: 6, col: 4, text: "Check failed: x\nx was 1")]))
    tp.sync tree
    check tp.rowOf(one) == row
    check row.imageIndex == icSuccess and "12 ms" in row.text
    check tp.rowOf(two).imageIndex == icError
    check suiteRow.expanded
    check tp.selectedNodeId() == two
    check tp.rowOf(fid).imageIndex == icError
    check tp.rowOf(fid).expanded                     # the file opened when it first failed
    check tp.rowOf(two, 0) != nil and "ta.nim:6" in tp.rowOf(two, 0).text
    check tp.summary.caption == "1 passed, 1 failed"
    tp.showDetails tree
    check "Check failed: x" in tp.details.text and "x was 1" in tp.details.text

  test "a new test is added without losing the selection":
    tree.applyEvent(fid, TestEvent(kind: ekResult, suite: "A", name: "dynamic", status: tsSkipped, durationMs: -1))
    tp.sync tree
    let dyn = tree.findTest(fid, "A", "dynamic")
    check tp.rowOf(dyn) != nil
    check tp.rowOf(dyn).imageIndex == icHint
    check tp.selectedNodeId() == two
    check tp.rowOf(tree.nodes[fid].children[0]).expanded

  test "a double click calls onActivate with the failed check":
    var got = (-9, -9)
    tp.onActivate = proc(id, failure: int) = got = (id, failure)
    tp.activate(two, 0)
    check got == (two, 0)

  test "a build does not touch the page":
    panel.clear()
    panel.addNote("Build succeeded")
    check tp.rowOf(one) != nil
    check tp.summary.caption.len > 0

  test "busy state of the buttons":
    tp.setBusy(true)
    check tp.stopButton.enabled and not tp.runAllButton.enabled and not tp.rerunButton.enabled
    tp.setBusy(false)
    check not tp.stopButton.enabled and tp.runAllButton.enabled

suite "Messages build feedback and details":
  setup:
    resetPanel()
    panel.showMessages()
    host.setBounds(0, 0, 900, 400)
    host.syncMetrics()
    discard host.paintIfDirty()

  test "summary shows error and warning counts and hides on clear":
    let longPath = "/workspace/very/deep/nested/project/src/module_long_name.nim"
    panel.feedLines(@[
      longPath & "(14, 9) Error: type mismatch:",
      "  got <string>",
      "  but expected one of:",
      "  proc render(x: int)",
      longPath & "(22, 3) Warning: unused import foo [UnusedImport]",
      longPath & "(25, 3) Warning: unused local bar [UnusedImport]"
    ])
    panel.finish()
    check panel.summaryText() == "1 error, 2 warnings"
    check panel.summaryLabel.visible
    check panel.summaryLabel.caption == "1 error, 2 warnings"
    panel.clear()
    check panel.summaryText() == ""
    check not panel.summaryLabel.visible

  test "selecting a multiline error opens details with full path and preserves source jump":
    let longPath = "/workspace/very/deep/nested/project/src/module_long_name.nim"
    panel.feedLines(@[
      longPath & "(14, 9) Error: type mismatch:",
      "  got <string>",
      "  but expected one of:",
      "  proc render(x: int)",
      longPath & "(22, 3) Warning: unused import foo [UnusedImport]"
    ])
    panel.finish()
    panel.addNote("Build failed")
    check not panel.details.visible

    panel.select(0)
    discard host.paintIfDirty()
    check panel.details.visible
    check panel.detailsSplitter.visible
    check longPath & "(14, 9)" in panel.details.text
    check "got <string>" in panel.details.text
    check "proc render(x: int)" in panel.details.text

    var jumped = ("", 0, 0)
    panel.onJump = proc(f: string, l, c: int) = jumped = (f, l, c)
    panel.jump(0)
    check jumped == (longPath, 14, 9)

    # Selecting a plain note collapses details again.
    panel.list.itemIndex = panel.list.items.count - 1
    discard host.paintIfDirty()
    check not panel.details.visible
    check not panel.detailsSplitter.visible

  test "compact height hides details when two list rows would not fit":
    let longPath = "/workspace/very/deep/nested/project/src/module_long_name.nim"
    panel.feedLines(@[
      longPath & "(14, 9) Error: type mismatch:",
      "  got <string>",
      longPath & "(22, 3) Warning: unused import foo [UnusedImport]"
    ])
    panel.finish()
    panel.select(0)
    host.setBounds(0, 0, 620, 140)
    host.syncMetrics()
    discard host.paintIfDirty()
    check not panel.details.visible
    host.setBounds(0, 0, 900, 320)
    host.syncMetrics()
    discard host.paintIfDirty()
    check panel.details.visible
    check panel.list.height >= panel.list.itemHeight() * 2'f32
