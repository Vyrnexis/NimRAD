## Recovery copies of unsaved work: written from the idle hook after a pause
## (and while typing goes on), only on change; deleted on save, discard, clean
## close and a normal quit; offered again after a crash.
import std/[os, strutils, tempfiles, unittest, times]
when defined(linux): import std/posix
import nimvcl
import ide/[mainform, project, uniteditor, session, recovery, fileio, ideconfig]

let root = createTempDir("nimrad-recovery-", "")
Application.init()

var clock = 1000.0

proc newIde(): IdeForm =
  result = newIdeForm(settingsFile = root / "settings.json", diskCheckDelay = 3600)
  result.showWindow(1200, 800)
  result.showError = proc(text: string) = raise newException(ValueError, text)
  result.askSave = proc(name: string): SaveChoice = scDiscard
  result.askOverwrite = proc(text: string): bool = true
  result.askLocked = proc(projectName: string, pid: int): bool = true
  result.askRecover = nil
  result.pickSavePath = nil                  # Save as copy takes the suggested name
  result.recovery.clock = proc(): float = clock

var writes: seq[string]
atomicWriteHook = proc(path: string) =
  if (root / "recovery") in path: writes.add path

proc tick(ide: IdeForm, advance = 0.0) =
  ## The idle hook right after the last edit, then `advance` seconds later.
  ide.recoveryTick(clock)
  clock += advance
  ide.recoveryTick(clock)

proc crash(ide: IdeForm) =
  ## What a crash leaves: the copies stay (the editors no longer answer for
  ## them), the project is let go without saving.
  ide.recovery.docs.clear()
  doAssert ide.closeProject()                # askSave: Discard

proc copies(ide: IdeForm): seq[RecoveryManifest] = listRecovery(ide.projectRecoveryDir)

let ide = newIde()

suite "recovery copies":
  test "written after a pause, only when the text changed":
    doAssert ide.newApplication(root / "Pause", "Pause")
    let ed = ide.openUnit("unit1")
    ide.tick(10)
    check ide.copies.len == 0               # nothing modified: nothing written
    writes.setLen 0
    ed.code.insertAt((0, 0), "# one\n")
    ide.tick(0.5)
    check ide.copies.len == 0               # still typing
    check ide.recovery.timer != nil and ide.recovery.timer.enabled   # wakes the loop
    ide.tick(2.0)
    let ms = ide.copies
    check ms.len == 1 and ms[0].unit == "unit1" and ms[0].hasCode and not ms[0].hasForm
    check readRecoveredCode(ide.projectRecoveryDir, "unit1").startsWith("# one\n")
    check ms[0].nimFile == ide.project.dir / "unit1.nim"
    check ms[0].nimDisk.stamp.len > 0 and ms[0].nimDisk.sha1.len == 40
    check not ide.recovery.timer.enabled  # nothing due any more
    let n = writes.len
    ide.tick(5)
    ide.tick(5)
    check writes.len == n                    # unchanged: no new copy
    ed.code.insertAt((0, 0), "# two\n")
    ide.tick(2.5)
    check writes.len > n
    check readRecoveredCode(ide.projectRecoveryDir, "unit1").startsWith("# two\n# one\n")
    # nothing in the project folder
    for f in walkDirRec(ide.project.dir):
      check "recover" notin f.extractFilename
    doAssert ide.closeProject()

  test "at least every 30 s while typing goes on":
    doAssert ide.newApplication(root / "Typing", "Typing")
    let ed = ide.openUnit("unit1")
    for i in 0 ..< 29:
      ed.code.insertAt((0, 0), "x")
      ide.tick(1.0)                          # never a 2 s pause
    check ide.copies.len == 0
    ed.code.insertAt((0, 0), "y")
    ide.tick(1.5)
    check ide.copies.len == 1
    check readRecoveredCode(ide.projectRecoveryDir, "unit1").startsWith("yxxx")
    doAssert ide.closeProject()

  test "deleted on save":
    doAssert ide.newApplication(root / "Save", "Save")
    let ed = ide.openUnit("unit1")
    ed.code.insertAt((0, 0), "# saved\n")
    ide.recoveryFlush()
    check ide.copies.len == 1
    doAssert ide.trySave(ed)
    check ide.copies.len == 0
    check not dirExists(ide.projectRecoveryDir)
    doAssert ide.closeProject()

  when defined(linux):
    test "a save cut short by a file size limit keeps the copy and the edit":
      var RLIMIT_FSIZE {.importc: "RLIMIT_FSIZE", header: "<sys/resource.h>".}: cint
      doAssert ide.newApplication(root / "Short", "Short")
      let ed = ide.openUnit("unit1")
      let disk = readFile(ide.project.dir / "unit1.nim")
      ed.code.insertAt((0, 0), "# " & "x".repeat(620) & "\n")
      ide.recoveryFlush()
      check ide.copies.len == 1
      var errors: seq[string]
      ide.showError = proc(text: string) = errors.add text
      discard signal(SIGXFSZ, SIG_IGN)
      var lim, saved: RLimit
      doAssert getrlimit(RLIMIT_FSIZE, saved) == 0
      lim = saved
      lim.rlim_cur = 64
      doAssert setrlimit(RLIMIT_FSIZE, lim) == 0
      var ok: bool
      try: ok = ide.trySave(ed)
      finally: doAssert setrlimit(RLIMIT_FSIZE, saved) == 0
      ide.showError = proc(text: string) = raise newException(ValueError, text)
      check not ok and errors.len == 1
      check ed.modified
      check readFile(ide.project.dir / "unit1.nim") == disk
      check ide.copies.len == 1                  # the copy is the only safe text
      check not dirExists(ide.projectHistoryRoot / "unit1")
      doAssert ide.closeProject()

  test "deleted when the tab is discarded, and when the edit is undone":
    doAssert ide.newApplication(root / "Discard", "Discard")
    var ed = ide.openUnit("unit1")
    ed.code.insertAt((0, 0), "# gone\n")
    ide.tick(3)
    check ide.copies.len == 1
    doAssert ide.closeEditor(ed)             # askSave: Discard
    check ide.copies.len == 0
    ed = ide.openUnit("unit1")
    ed.code.insertAt((0, 0), "# undone\n")
    ide.tick(3)
    check ide.copies.len == 1
    discard ed.code.undo()
    check not ed.modified
    ide.tick(1)
    check ide.copies.len == 0
    doAssert ide.closeEditor(ed)
    check ide.copies.len == 0
    doAssert ide.closeProject()

  test "a form: the form text is copied too":
    doAssert ide.newApplication(root / "Form", "Form")
    let ed = ide.openUnit("unit1")
    check ed.isForm and ed.viewFormAsText()
    let t = ed.formText.text
    check "Form1" in t
    check replaceAllCode(ed.formText, t.replace("Form1", "Form1X"))
    check ed.designModified
    ide.tick(3)
    let ms = ide.copies
    check ms.len == 1 and ms[0].hasForm and ms[0].formFile.endsWith("unit1.nif")
    check "Form1X" in readRecoveredForm(ide.projectRecoveryDir, "unit1")
    check ms[0].formDisk.sha1.len == 40
    let path = ide.project.filePath
    let diskForm = readFile(ide.project.dir / "unit1.nif")
    ide.crash()
    var act: proc(i: int, a: RecoverAction): ActResult
    ide.askRecover = proc(r: seq[RecoverRow], a: proc(i: int, a: RecoverAction): ActResult) =
      check r.len == 1 and r[0].file == "unit1.nif"
      act = a
    doAssert ide.openProject(path)
    ide.askRecover = nil
    check act(0, raRestore).ok
    let e = ide.editorOf("unit1")
    check e.textViewVisible and "Form1X" in e.formText.text and e.modified
    check readFile(ide.project.dir / "unit1.nif") == diskForm
    discard e.formText.undo()
    check not e.modified
    doAssert ide.closeProject()
    check listRecovery(recoveryDir(root, root / "Form")).len == 0

  test "external read-only tabs are never recovered":
    doAssert ide.newApplication(root / "Ext", "Ext")
    let outside = root / "outside.nim"
    writeFile(outside, "echo 1\n")
    let ed = ide.openExternalFile(outside)
    check ed != nil and ed.isExternal
    ed.code.readOnly = false                 # even if its text were changed somehow
    ed.code.insertAt((0, 0), "# x\n")
    ide.tick(5)
    ide.recoveryFlush()
    check ide.copies.len == 0
    check not ide.recovery.docs.hasKey(ed)
    doAssert ide.closeProject()

suite "after a crash":
  var path: string
  var unitText: string

  test "the copies are left; a fresh IDE offers them on open":
    doAssert ide.newApplication(root / "Crash", "Crash")
    path = ide.project.filePath
    let ed = ide.openUnit("unit1")
    unitText = ed.code.text
    ed.code.insertAt((0, 0), "# recovered\n")
    ide.recoveryFlush()
    check ide.copies.len == 1
    ide.crash()
    check listRecovery(recoveryDir(root, root / "Crash")).len == 1
    let ide2 = newIde()
    var rows: seq[RecoverRow]
    var act: proc(i: int, a: RecoverAction): ActResult
    ide2.askRecover = proc(r: seq[RecoverRow], a: proc(i: int, a: RecoverAction): ActResult) =
      rows = r
      act = a
    doAssert ide2.openProject(path)
    check rows.len == 1
    check rows[0].unit == "unit1" and rows[0].file == "unit1.nim"
    check rows[0].status == "file unchanged since" and not rows[0].changed
    # Save as copy: beside the original, editor and file alone
    let r1 = act(0, raSaveCopy)
    check r1.ok
    let copyPath = ide2.project.dir / "unit1.recovered.nim"
    check fileExists(copyPath) and readFile(copyPath).startsWith("# recovered\n")
    check readFile(ide2.project.dir / "unit1.nim") == unitText
    # Restore: in the editor, unsaved; one undo back to the disk text
    let r2 = act(0, raRestore)
    check r2.ok
    let e2 = ide2.editorOf("unit1")
    check e2 != nil and e2.modified
    check e2.code.text.startsWith("# recovered\n")
    check readFile(ide2.project.dir / "unit1.nim") == unitText
    discard e2.code.undo()
    check e2.code.text == unitText and not e2.modified
    discard e2.code.redo()
    check e2.modified
    # the restored editor answers for the copy now: saving deletes it
    doAssert ide2.trySave(e2)
    check listRecovery(ide2.projectRecoveryDir).len == 0
    doAssert ide2.closeProject()

  test "disk status: changed on disk since; Discard deletes the copy":
    let ide3 = newIde()
    doAssert ide3.openProject(path)
    let ed = ide3.openUnit("unit1")
    ed.code.insertAt((0, 0), "# again\n")
    ide3.recoveryFlush()
    let dir = ide3.project.dir
    ide3.crash()
    # someone changes the file after the crash
    writeFile(dir / "unit1.nim", "# theirs\n")
    let ide4 = newIde()
    var rows: seq[RecoverRow]
    var act: proc(i: int, a: RecoverAction): ActResult
    ide4.askRecover = proc(r: seq[RecoverRow], a: proc(i: int, a: RecoverAction): ActResult) =
      rows = r
      act = a
    doAssert ide4.openProject(path)
    check rows.len == 1 and rows[0].status == "file changed on disk since" and rows[0].changed
    # closing the dialog without choosing keeps the copy for next time
    check listRecovery(ide4.projectRecoveryDir).len == 1
    # a clean tab of the unit closing does not take the kept copy
    let e4 = ide4.openUnit("unit1")
    doAssert ide4.closeEditor(e4)
    check listRecovery(ide4.projectRecoveryDir).len == 1
    # the same content with a new time counts as unchanged (SHA-1)
    let m = listRecovery(ide4.projectRecoveryDir)[0]
    check diskStatus(m.nimDisk, m.nimFile) == dsChanged
    check act(0, raDiscard).ok
    check listRecovery(ide4.projectRecoveryDir).len == 0
    doAssert ide4.closeProject()

  test "a touched file with the same content is unchanged":
    let f = root / "touched.nim"
    writeFile(f, "echo 1\n")
    let st = diskState(f)
    check st.sha1.len == 40
    setLastModificationTime(f, fromUnixFloat(st.mtime - 100))
    check fileStamp(f) != st.stamp
    check diskStatus(st, f) == dsUnchanged
    writeFile(f, "echo 2\n")
    check diskStatus(st, f) == dsChanged
    removeFile f
    check diskStatus(st, f) == dsMissing

suite "normal quit and options":
  test "a normal quit leaves no copies":
    let q = newIde()
    doAssert q.newApplication(root / "Quit", "Quit")
    let ed = q.openUnit("unit1")
    ed.code.insertAt((0, 0), "# quit\n")
    q.recoveryFlush()
    check listRecovery(q.projectRecoveryDir).len == 1
    var can = true
    q.onCloseQuery(q, can)                   # askSave: Discard
    check can
    check listRecovery(q.projectRecoveryDir).len == 0
    q.recoveryTick(clock + 100)
    check listRecovery(q.projectRecoveryDir).len == 0

  test "recovery off: nothing is written":
    let o = newIde()
    o.settings.recoveryEnabled = false
    o.settings.historyEnabled = false
    removeDir root / "recovery"
    removeDir root / "history"
    doAssert o.newApplication(root / "Off", "Off")
    let ed = o.openUnit("unit1")
    ed.code.insertAt((0, 0), "# off\n")
    o.recoveryTick(clock + 10)
    o.recoveryTick(clock + 100)
    o.recoveryFlush()
    o.settle()
    check o.recovery.timer == nil
    doAssert o.trySave(ed)
    check not dirExists(root / "recovery")
    check not dirExists(root / "history")
    doAssert o.closeProject()

removeDir root
