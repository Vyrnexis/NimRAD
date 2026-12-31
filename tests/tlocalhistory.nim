## Local history: a version per save (identical saves skipped), retention by
## count, age and size, and the Local History window's actions.
import std/[os, strutils, tempfiles, unittest, times, atomics, monotimes]
import nimvcl
import ide/[mainform, project, uniteditor, session, localhistory, ideconfig, fileio]

let root = createTempDir("nimrad-history-", "")

var raceRoot: string                   # for the hooks (plain procs)
var holdWorker, inHook: Atomic[bool]

proc saveDuringCleanup(dir: string) {.nimcall, gcsafe.} =
  {.cast(gcsafe).}:
    if dir.extractFilename == "u":
      discard addVersion(raceRoot, "u", ".nim", "saved meanwhile\n")

proc blockCleanup(dir: string) {.nimcall, gcsafe.} =
  inHook.store true
  let deadline = getMonoTime() + initDuration(seconds = 60)
  while holdWorker.load and getMonoTime() < deadline: sleep 5

suite "history store":
  let store = root / "store"

  test "a version per add; identical content is skipped":
    let t0 = fromUnix(1_700_000_000)
    check addVersion(store, "unit1", ".nim", "a\n", t0).len > 0
    check addVersion(store, "unit1", ".nim", "a\n", t0 + 1.minutes) == ""
    check addVersion(store, "unit1", ".nim", "b\n", t0 + 2.minutes).len > 0
    check addVersion(store, "unit1", ".nif", "a\n", t0 + 3.minutes).len > 0   # another file
    let vs = listVersions(store, "unit1")
    check vs.len == 3
    check vs[0].ext == ".nif" and vs[1].ext == ".nim" and readFile(vs[1].path) == "b\n"
    check listVersions(store, "unit1", ".nim").len == 2
    check vs[2].time < vs[1].time and vs[2].size == 2
    # a clock that goes back still keeps the save order
    let p = addVersion(store, "unit1", ".nim", "c\n", t0)
    check listVersions(store, "unit1", ".nim")[0].path == p

  test "a save compares with the newest version without reading it again":
    let r = root / "cache"
    let p1 = addVersion(r, "u", ".nim", "same\n")
    check p1.len > 0
    setFilePermissions(p1, {})               # could not be read now
    check addVersion(r, "u", ".nim", "same\n") == ""
    check listVersions(r, "u").len == 1
    setFilePermissions(p1, {fpUserRead, fpUserWrite})
    removeFile p1                            # gone: the same text is kept again
    check addVersion(r, "u", ".nim", "same\n").len > 0

  test "a version another IDE kept meanwhile is not taken for this one":
    let r = root / "two-ides"
    let t0 = fromUnix(1_700_000_000)
    check addVersion(r, "u", ".nim", "A\n", t0).len > 0
    # another IDE process saves B (its own cache, the same folder)
    writeFile(r / "u" / "20231114T231000000Z.nim", "B\n")
    check addVersion(r, "u", ".nim", "A\n", t0 + 20.minutes).len > 0   # A again: kept
    let vs = listVersions(r, "u")
    check vs.len == 3 and readFile(vs[0].path) == "A\n"

  test "retention: count per file, age, size per project":
    let r = root / "ret"
    let now = fromUnix(1_800_000_000)
    for i in 0 ..< 10:
      discard addVersion(r, "a", ".nim", "v" & $i & "\n", now - (10 - i).hours)
    discard addVersion(r, "a", ".nif", "form\n", now - 1.hours)
    discard addVersion(r, "none", ".nim", "v\n", now - 1.hours)
    check pruneUnit(r, "none", ".nim", 0) == 1
    check pruneUnit(r, "a", ".nim", 4) == 6
    check listVersions(r, "a", ".nim").len == 4
    check readFile(listVersions(r, "a", ".nim")[0].path) == "v9\n"
    # age: older than 2 days goes
    discard addVersion(r, "b", ".nim", "old\n", now - 5.days)
    discard addVersion(r, "b", ".nim", "new\n", now - 1.days)
    var removed = applyRetention(r, RetentionLimits(maxVersions: 50, maxDays: 2, maxBytes: 0), now)
    check removed == 1
    check listVersions(r, "b").len == 1 and readFile(listVersions(r, "b")[0].path) == "new\n"
    # count through applyRetention, per file
    removed = applyRetention(r, RetentionLimits(maxVersions: 2, maxDays: 30, maxBytes: 0), now)
    check removed == 2
    check listVersions(r, "a", ".nim").len == 2 and listVersions(r, "a", ".nif").len == 1
    # size: the oldest go first until the project fits
    let big = "x".repeat(1000)
    let s = root / "size"
    for i in 0 ..< 5:
      discard addVersion(s, "u" & $i, ".nim", big & $i, now - (5 - i).hours)
    removed = applyRetention(s, RetentionLimits(maxVersions: 50, maxDays: 30, maxBytes: 3100), now)
    check removed == 2
    check listVersions(s, "u0").len == 0 and listVersions(s, "u1").len == 0
    check listVersions(s, "u2").len == 1 and listVersions(s, "u4").len == 1
    check not dirExists(s / "u0")           # empty unit folders go
    check clearHistory(s).deleted == 3
    check not dirExists(s)

  test "a version another process keeps in the same millisecond is not replaced":
    # the version was renamed over a file another process had just published
    let r = root / "samems"
    let t = fromUnix(1_800_000_000)
    var theirs = ""
    atomicWriteHook = proc(path: string) =
      if theirs.len == 0 and path.endsWith(".nim"):
        theirs = path
        writeFile(path, "theirs\n")              # published just before ours
    var ours: string
    try: ours = addVersion(r, "u", ".nim", "ours\n", t)
    finally: atomicWriteHook = nil
    check theirs.len > 0 and ours != theirs
    check readFile(theirs) == "theirs\n" and readFile(ours) == "ours\n"
    check listVersions(r, "u").len == 2

  test "retention deletes temporary files a crash left, after a day":
    let r = root / "tmpleft"
    discard addVersion(r, "a", ".nim", "v\n")
    let d = unitDir(r, "a")
    writeFile(d / "x.nim.1-1.tmp", "cut")
    writeFile(d / "x.nim.1-2.tmp", "writing")
    setLastModificationTime(d / "x.nim.1-1.tmp", getTime() - 2.days)
    discard applyRetention(r, RetentionLimits(maxVersions: 50, maxDays: 30, maxBytes: 0))
    check not fileExists(d / "x.nim.1-1.tmp") and fileExists(d / "x.nim.1-2.tmp")

  test "a version saved while the cleanup empties its folder stays":
    raceRoot = root / "race"
    let now = getTime()
    discard addVersion(raceRoot, "u", ".nim", "ancient\n", now - 400.days)
    retentionUnitHook = saveDuringCleanup
    let removed = applyRetention(raceRoot, RetentionLimits(maxVersions: 50, maxDays: 30), now)
    retentionUnitHook = nil
    check removed == 1
    let vs = listVersions(raceRoot, "u")
    check vs.len == 1 and readFile(vs[0].path) == "saved meanwhile\n"

  test "saves go on while the cleanup runs on its thread":
    let r = root / "busy"
    let now = getTime()
    for u in 0 ..< 20:
      for i in 0 ..< 5:
        discard addVersion(r, "u" & $u, ".nim", "old " & $i & "\n", now - (400 + i).days)
    check startRetention(r, RetentionLimits(maxVersions: 50, maxDays: 30))
    var added: seq[string]
    for u in 0 ..< 20:
      added.add addVersion(r, "u" & $u, ".nim", "new " & $u & "\n")
    check waitRetention(60_000)
    for p in added: check fileExists(p)
    for u in 0 ..< 20: check listVersions(r, "u" & $u).len == 1

  test "retention on a worker thread":
    let r = root / "bg"
    let now = getTime()
    for i in 0 ..< 6:
      discard addVersion(r, "a", ".nim", $i, now - (6 - i).minutes)
    check startRetention(r, RetentionLimits(maxVersions: 3, maxDays: 30, maxBytes: 0))
    check waitRetention(60_000)
    check listVersions(r, "a").len == 3
    check not startRetention(root / "none", RetentionLimits(maxVersions: 3, maxDays: 30))

Application.init()
let ide = newIdeForm(settingsFile = root / "settings.json", diskCheckDelay = 3600)
ide.showWindow(1200, 800)
ide.showError = proc(text: string) = raise newException(ValueError, text)
ide.askSave = proc(name: string): SaveChoice = scDiscard
ide.askOverwrite = proc(text: string): bool = true
ide.pickSavePath = nil

var title: string
var rows: seq[HistoryRow]
var act: proc(i: int, a: HistoryAction): ActResult
ide.showHistory = proc(t: string, r: seq[HistoryRow], a: proc(i: int, a: HistoryAction): ActResult) =
  title = t
  rows = r
  act = a

suite "local history in the IDE":
  test "every save keeps a version; an identical save is skipped":
    doAssert ide.newApplication(root / "Hist", "Hist")
    let ed = ide.openUnit("unit1")
    let disk0 = readFile(ide.project.dir / "unit1.nim")
    let h = ide.projectHistoryRoot
    check h.startsWith(root / "history")
    ed.code.insertAt((0, 0), "# v1\n")
    doAssert ide.trySave(ed)
    var vs = listVersions(h, "unit1", ".nim")
    check vs.len == 1 and readFile(vs[0].path) == readFile(ide.project.dir / "unit1.nim")
    # modified, but the same text again: no new version
    ed.code.insertAt((0, 0), "x")
    ed.code.replaceRange((0, 0), (0, 1), "")
    check ed.modified
    doAssert ide.trySave(ed)
    check listVersions(h, "unit1", ".nim").len == 1
    ed.code.insertAt((0, 0), "# v2\n")
    doAssert ide.trySave(ed)
    vs = listVersions(h, "unit1", ".nim")
    check vs.len == 2 and readFile(vs[0].path).startsWith("# v2\n# v1\n")
    check disk0 notin [readFile(vs[0].path), readFile(vs[1].path)]
    # Save All of clean editors writes nothing, keeps nothing
    doAssert ide.saveAll()
    check listVersions(h, "unit1").len == 2

  test "a form's file is kept too":
    let ed = ide.openUnit("unit1")
    check ed.viewFormAsText()
    check replaceAllCode(ed.formText, ed.formText.text.replace("Form1", "Form1Y"))
    doAssert ide.trySave(ed)
    let vs = listVersions(ide.projectHistoryRoot, "unit1", ".nif")
    check vs.len == 1 and "Form1Y" in readFile(vs[0].path)

  test "Compare reads versions without applying code or pending form edits":
    let ed = ide.openUnit("unit1")
    let oldDiff = ide.showDiff
    defer: ide.showDiff = oldDiff
    var file, left, right: string
    ide.showDiff = proc(name, caption: string, data: sink LineDiff) =
      check caption.startsWith("History ")
      file = name
      left = data.left.join("\n")
      right = data.right.join("\n")
    ed.showCode()
    check ide.showLocalHistory(ed)
    check act(1, haCompare).msg == "No changes"
    let before = ed.code.text
    ed.code.insertAt((0, 0), "# new\n")
    check act(2, haCompare).ok
    check file == "unit1.nim" and left.startsWith("# v1\n")
    check right == "# new\n" & before and ed.code.text == right
    discard ed.code.undo()
    check not ed.modified and ed.code.text == before
    check ed.viewFormAsText()
    let path = ide.project.dir / "unit1.nif"
    let saved = readFile(path)
    ed.formText.insertAt((0, 0), "pending\n")
    check act(0, haCompare).ok
    check file == "unit1.nif" and left == decodeFileText(saved)
    check right == ed.formText.text and right.startsWith("pending\n")
    check ed.textPending and ed.textViewVisible and readFile(path) == saved
    discard ed.formText.undo()
    check not ed.modified

  test "the Local History window: Open, Restore, Save as copy":
    let ed = ide.openUnit("unit1")
    ed.showCode()
    rows.setLen 0
    check ide.showLocalHistory(ed)
    check title == "Local History - unit1"
    check rows.len == 3
    check rows[0].file == "unit1.nif" and rows[1].file == "unit1.nim" and rows[2].file == "unit1.nim"
    check rows[1].size.endsWith(" B")
    let before = ed.code.text
    let saved = readFile(ide.project.dir / "unit1.nim")
    # Open: a read-only tab
    let n = ide.editors.len
    check act(2, haOpen).ok
    check ide.editors.len == n + 1
    let tab = ide.activeEditor
    check tab.isExternal and tab.unitName.startsWith("unit1.nim @ ") and tab.code.readOnly
    check tab.code.text.startsWith("# v1\n") and not tab.code.text.startsWith("# v2")
    doAssert ide.closeEditor(tab)
    # Restore: the editor's text, unsaved; one undo back
    let r = act(2, haRestore)
    check r.ok
    check ed.modified and ed.code.text.startsWith("# v1\n")
    check readFile(ide.project.dir / "unit1.nim") == saved
    discard ed.code.undo()
    check ed.code.text == before and not ed.modified
    # Save as copy: beside the original
    let c = act(2, haSaveCopy)
    check c.ok
    var found = ""
    for f in walkFiles(ide.project.dir / "unit1.*.nim"): found = f
    check found.len > 0 and readFile(found).startsWith("# v1\n")
    removeFile found
    check ed.code.text == before

  test "Save as copy: never over the unit's own files; asks before replacing":
    let ed = ide.openUnit("unit1")
    check ide.showLocalHistory(ed)
    let unitFile = ide.project.dir / "unit1.nim"
    let saved = readFile(unitFile)
    var answer = false
    var asked = 0
    ide.askOverwrite = proc(text: string): bool =
      inc asked
      answer
    var dest = unitFile
    ide.pickSavePath = proc(title, suggested: string): string = dest
    let r = act(2, haSaveCopy)
    check not r.ok and readFile(unitFile) == saved
    dest = ide.project.dir / "unit1.nif"           # the unit's form file
    check not act(2, haSaveCopy).ok
    when defined(posix):
      # a link and a `..` after it: the system goes up from where the link points
      createDir ide.project.dir / "sub"
      createDir root / "other"
      createSymlink(ide.project.dir / "sub", root / "other" / "alias")
      dest = root / "other" / "alias" & "/../unit1.nim"   # not joined: `/` drops the ..
      check not act(2, haSaveCopy).ok and readFile(unitFile) == saved
      removeFile root / "other" / "alias"
      removeDir ide.project.dir / "sub"
    dest = ide.project.dir / "other.nim"
    writeFile(dest, "mine\n")
    check not act(2, haSaveCopy).ok and asked == 1 and readFile(dest) == "mine\n"
    answer = true
    check act(2, haSaveCopy).ok and readFile(dest).startsWith("# v1\n")
    removeFile dest
    ide.askOverwrite = proc(text: string): bool = true
    ide.pickSavePath = nil

  test "a version gone since the window opened: said, the editor left alone":
    let ed = ide.openUnit("unit1")
    ed.showCode()
    check ide.showLocalHistory(ed)
    let before = ed.code.text
    let vs = listVersions(ide.projectHistoryRoot, "unit1")
    removeFile vs[2].path
    for a in [haRestore, haOpen, haSaveCopy, haCompare]:
      let r = act(2, a)
      check not r.ok and "no longer" in r.msg
    check ed.code.text == before and not ed.modified
    discard addVersion(ide.projectHistoryRoot, "unit1", ".nim", "")   # an empty file is a version
    check ide.showLocalHistory(ed)
    check act(0, haRestore).ok and ed.code.text == "" and ed.modified
    discard ed.code.undo()
    check ed.code.text == before and not ed.modified

  test "Restore of a file with a BOM: the BOM is not doubled":
    var ed = ide.openUnit("unit1")
    doAssert ide.closeEditor(ed)
    let f = ide.project.dir / "unit1.nim"
    writeFile(f, "\xEF\xBB\xBF" & readFile(f).replace("\n", "\r\n"))
    ed = ide.openUnit("unit1")
    ed.showCode()
    ed.code.insertAt((0, 0), "# bom1\n")
    doAssert ide.trySave(ed)
    ed.code.insertAt((0, 0), "# bom2\n")
    doAssert ide.trySave(ed)
    let vs = listVersions(ide.projectHistoryRoot, "unit1", ".nim")
    check readFile(vs[1].path).startsWith("\xEF\xBB\xBF# bom1\r\n")
    check ide.showLocalHistory(ed)
    var i = -1                               # the window lists all of the unit's versions
    for k, v in listVersions(ide.projectHistoryRoot, "unit1"):
      if v.path == vs[1].path: i = k
    check i >= 0 and act(i, haRestore).ok
    check ed.code.text.startsWith("# bom1\n") and '\r' notin ed.code.text
    doAssert ide.trySave(ed)
    let disk = readFile(f)
    check disk.startsWith("\xEF\xBB\xBF# bom1\r\n") and not disk[3 .. ^1].startsWith("\xEF\xBB\xBF")

  test "a renamed unit keeps its history; a reused name does not inherit":
    let h = ide.projectHistoryRoot
    let before = listVersions(h, "unit1").len
    check before > 0
    discard addVersion(h, "unitB", ".nim", "an earlier unitB\n")
    require ide.openUnit("unit1").showSplitView()
    check ide.renameUnit("unit1", "unitB")
    check ide.editorOf("unitB").splitView
    let vs = listVersions(h, "unitB")
    check vs.len == before
    for v in vs: check readFile(v.path) != "an earlier unitB\n"
    check listVersions(h, "unit1").len == 0
    check ide.renameUnit("unitB", "unit1")
    check listVersions(h, "unit1").len == before and listVersions(h, "unitB").len == 0

  test "a unit renamed onto a name with old versions does not show them":
    let h = ide.projectHistoryRoot
    discard addVersion(h, "unitC", ".nim", "an earlier unitC\n")
    let ed = ide.newForm()
    check ed != nil
    let name = ed.unitName
    check listVersions(h, name).len == 0
    check ide.renameUnit(name, "unitC")
    check listVersions(h, "unitC").len == 0

  test "Save Project As keeps the history (read from where it is)":
    let oldRoot = ide.projectHistoryRoot
    let n1 = listVersions(oldRoot, "unit1").len
    check n1 > 0
    let oldName = ide.project.name
    let m = ide.openMain()
    check m != nil
    m.code.insertAt((0, 0), "# main\n")
    doAssert ide.trySave(m)
    check listVersions(oldRoot, oldName).len == 1
    check ide.renameProject(oldName & "2")
    check ide.projectHistoryRoot != oldRoot
    check listVersions(oldRoot, "unit1").len == n1          # nothing moved
    check ide.historyOf(ide.openUnit("unit1")).len == n1
    check ide.historyOf(ide.openMain()).len == 1           # the program unit, under its new name

  test "the count limit applies at each save; cleanup runs at project open":
    ide.settings.historyMaxVersions = 2
    let ed = ide.openUnit("unit1")
    for i in 0 ..< 4:
      ed.code.insertAt((0, 0), "# more " & $i & "\n")
      doAssert ide.trySave(ed)
    check listVersions(ide.projectHistoryRoot, "unit1", ".nim").len == 2
    # an old version is deleted by the cleanup when the project opens again
    discard addVersion(ide.projectHistoryRoot, "unit2", ".nim", "ancient\n", getTime() - 400.days)
    let path = ide.project.filePath
    doAssert ide.closeProject()
    doAssert ide.openProject(path)
    check waitRetention(60_000)
    check listVersions(ide.projectHistoryRoot, "unit2").len == 0
    check listVersions(ide.projectHistoryRoot, "unit1", ".nim").len == 2

  test "Clear does not start while a cleanup it cannot stop still runs":
    discard addVersion(ide.projectHistoryRoot, "unit2", ".nim", "kept\n")
    holdWorker.store true
    inHook.store false
    retentionUnitHook = blockCleanup
    check ide.startHistoryCleanup()
    let deadline = getMonoTime() + initDuration(seconds = 60)
    while not inHook.load and getMonoTime() < deadline: sleep 5
    check inHook.load
    let r = ide.clearProjectHistory(waitMs = 100)
    check r.deleted == -1 and "still running" in r.msg
    check listVersions(ide.projectHistoryRoot, "unit2").len == 1
    holdWorker.store false
    check waitRetention(60_000)
    retentionUnitHook = nil
    removeFile listVersions(ide.projectHistoryRoot, "unit2")[0].path

  test "Clear history for this project":
    check listVersions(ide.projectHistoryRoot, "unit1").len > 0
    var total = 0                              # retired folders included
    for (root, _) in ide.historySources(ide.project.name):   # also from before a Save Project As
      for kind, d in walkDir(root):
        if kind == pcDir:
          for f in walkFiles(d / "*"): inc total
    check total > 0 and ide.clearProjectHistory().deleted == total
    check not dirExists(ide.projectHistoryRoot)
    let ed = ide.openUnit("unit1")
    check not ide.showLocalHistory(ed)

  test "history off: saves keep nothing":
    ide.settings.historyEnabled = false
    let ed = ide.openUnit("unit1")
    ed.code.insertAt((0, 0), "# off\n")
    doAssert ide.trySave(ed)
    check not dirExists(ide.projectHistoryRoot)
    doAssert ide.closeProject()

removeDir root
