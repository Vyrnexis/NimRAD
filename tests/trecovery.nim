## Recovery copies of unsaved work: written from the idle hook after a pause
## (and while typing goes on), only on change; deleted on save, discard, clean
## close and a normal quit; offered again after a crash.
import std/[os, strutils, tempfiles, unittest, times, sequtils, json]
when defined(posix): import std/posix
when defined(windows): import std/winlean
import nimvcl
import ide/[mainform, project, uniteditor, session, recovery, fileio, ideconfig, localhistory, sha1hex]

let root = createTempDir("nimrad-recovery-", "")
Application.init()

var clock = 1000.0

proc tryCreateSymlink(src, dst: string): bool =
  when defined(windows):
    try:
      createSymlink(src, dst)
    except OSError as e:
      const errorPrivilegeNotHeld = OSErrorCode(1314)
      if OSErrorCode(e.errorCode) == errorPrivilegeNotHeld:
        return false
      raise
  else:
    createSymlink(src, dst)
  true

proc removeLink(p: string) =
  ## Removes a link made with `createSymlink` (on Windows a directory link,
  ## which `removeFile` and `removeDir` cannot remove).
  when defined(windows):
    if removeDirectoryW(newWideCString(p)) == 0: raiseOSError(osLastError(), p)
  else: removeFile p

proc newIde(base = root): IdeForm =
  result = newIdeForm(settingsFile = base / "settings.json", diskCheckDelay = 3600)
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
  ## What a crash leaves: the copies and the session marker stay (the editors
  ## no longer answer for them, the session is not running any more), the
  ## project is let go without saving.
  forgetSession(ide.recovery.session)
  ide.recovery.session = ""
  ide.recovery.docs.clear()
  doAssert ide.closeProject()                # askSave: Discard

proc copies(ide: IdeForm): seq[RecoveryManifest] = listRecovery(ide.projectRecoveryDir, all = true)

proc recovered(ide: IdeForm, unit: string, form = false): string =
  ## The text of the newest copy of `unit` (checked).
  for m in ide.copies:
    if m.unit == unit:
      doAssert readPayload(ide.projectRecoveryDir, if form: m.form else: m.code, result) == ""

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
    check ide.recovered("unit1").startsWith("# one\n")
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
    check ide.recovered("unit1").startsWith("# two\n# one\n")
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
    check ide.recovered("unit1").startsWith("yxxx")
    doAssert ide.closeProject()

  test "deleted on save":
    doAssert ide.newApplication(root / "Save", "Save")
    let ed = ide.openUnit("unit1")
    ed.code.insertAt((0, 0), "# saved\n")
    ide.recoveryFlush()
    check ide.copies.len == 1
    doAssert ide.trySave(ed)
    check ide.copies.len == 0
    let dir = ide.projectRecoveryDir
    doAssert ide.closeProject()
    check not dirExists(dir)                 # the session marker went too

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
      let oldXfsz = signal(SIGXFSZ, SIG_IGN)     # EFBIG instead of the signal
      var lim, saved: RLimit
      doAssert getrlimit(RLIMIT_FSIZE, saved) == 0
      lim = saved
      lim.rlim_cur = 64
      doAssert setrlimit(RLIMIT_FSIZE, lim) == 0
      var ok: bool
      try: ok = ide.trySave(ed)
      finally:
        doAssert setrlimit(RLIMIT_FSIZE, saved) == 0
        discard signal(SIGXFSZ, oldXfsz)           # as the other tests expect
      ide.showError = proc(text: string) = raise newException(ValueError, text)
      check not ok and errors.len == 1
      check ed.modified
      check readFile(ide.project.dir / "unit1.nim") == disk
      check ide.copies.len == 1                  # the copy is the only safe text
      check not dirExists(ide.projectHistoryRoot / "unit1")
      doAssert ide.closeProject()

  test "a form cut short after its save stays unsaved, with its text, until saved again":
    doAssert ide.newApplication(root / "Shortened", "Shortened")
    let ed = ide.openUnit("unit1")
    check ed.viewFormAsText()
    check replaceAllCode(ed.formText, ed.formText.text.replace("Form1", "FormLong"))
    ed.code.insertAt((0, 0), "# code\n")
    let nif = ide.project.dir / "unit1.nif"
    let nimP = ide.project.dir / "unit1.nim"
    var errors: seq[string]
    ide.showError = proc(text: string) = errors.add text
    let saved = atomicWriteHook
    atomicWriteHook = proc(path: string) =
      if path == nimP: writeFile(nif, "x")    # the form is cut short after its write
    var ok: bool
    try: ok = ide.trySave(ed)
    finally:
      atomicWriteHook = saved
      ide.showError = proc(text: string) = raise newException(ValueError, text)
    check not ok and errors.len == 1 and "unit1.nif" in errors[0]
    check ed.modified and ed.designModified
    ide.recoveryFlush()
    check "FormLong" in ide.recovered("unit1", form = true)
    check ide.trySave(ed)                      # the form is written again
    check "FormLong" in readFile(nif) and not ed.modified
    check ide.copies.len == 0
    doAssert ide.closeProject()

  test "a form whose save failed: newer form text is what the next save writes":
    # the text of the failed save was written again over the newer text (the
    # size matched, so the save counted as done and the newer form was lost)
    doAssert ide.newApplication(root / "Superseded", "Superseded")
    let ed = ide.openUnit("unit1")
    check ed.viewFormAsText()
    check replaceAllCode(ed.formText, ed.formText.text.replace("Form1", "FormLong"))
    ed.code.insertAt((0, 0), "# code\n")
    let nif = ide.project.dir / "unit1.nif"
    let nimP = ide.project.dir / "unit1.nim"
    var errors: seq[string]
    ide.showError = proc(text: string) = errors.add text
    let saved = atomicWriteHook
    atomicWriteHook = proc(path: string) =
      if path == nimP: writeFile(nif, "x")
    try: check not ide.trySave(ed)
    finally: atomicWriteHook = saved
    check ed.textViewVisible
    # same length, and it does not build: written as text
    let newer = ed.formText.text.replace("FormLong", "FormLonZ").replace("(caption", "(captioq")
    check "(captioq" in newer
    check replaceAllCode(ed.formText, newer)
    discard ide.trySave(ed)
    ide.showError = proc(text: string) = raise newException(ValueError, text)
    check readFile(nif).replace("\r\n", "\n") == newer
    check not ed.modified
    doAssert ide.closeProject()

  test "a file of the right size but other bytes after a save stays unsaved":
    # only the size was compared
    doAssert ide.newApplication(root / "SameSize", "SameSize")
    let ed = ide.openUnit("unit1")
    check ed.viewFormAsText()
    check replaceAllCode(ed.formText, ed.formText.text.replace("Form1", "FormSame"))
    ed.code.insertAt((0, 0), "# code\n")
    let nif = ide.project.dir / "unit1.nif"
    let nimP = ide.project.dir / "unit1.nim"
    var errors: seq[string]
    ide.showError = proc(text: string) = errors.add text
    let saved = atomicWriteHook
    atomicWriteHook = proc(path: string) =
      if path == nimP: writeFile(nif, "z".repeat(getFileSize(nif)))   # same size, other bytes
    var ok: bool
    try: ok = ide.trySave(ed)
    finally:
      atomicWriteHook = saved
      ide.showError = proc(text: string) = raise newException(ValueError, text)
    check not ok and errors.len == 1 and "unit1.nif" in errors[0]
    check ed.modified and ed.designModified
    check ide.trySave(ed)
    check "FormSame" in readFile(nif) and not ed.modified
    doAssert ide.closeProject()

  test "a large file of the right size but other bytes is not taken as saved":
    # files over 1 MB were checked by their size only
    doAssert ide.newApplication(root / "BigSame", "BigSame")
    let ed = ide.openUnit("unit1")
    let nimP = ide.project.dir / "unit1.nim"
    let content = "# x\n".repeat(400_000)          # 1.6 MB
    var bad = content
    bad[1_500_000] = 'y'
    writeFile(nimP, bad)
    ed.savedFiles = @[(nimP, content)]
    check "not what was saved" in savedIntact(ed)
    check ed.code.modified
    writeFile(nimP, content)
    ed.savedFiles = @[(nimP, content)]
    check savedIntact(ed) == ""
    ed.savedFiles.setLen 0
    discard ed.code.undo()
    doAssert ide.closeProject()

  test "the disk state is of the bytes the editor read, not of a second read":
    # the file was read for the editor and read again for its SHA-1: a change
    # in between gave the editor one text and the base another
    doAssert ide.newApplication(root / "OneRead", "OneRead")
    let ed = ide.openUnit("unit1")
    let nimP = ide.project.dir / "unit1.nim"
    let first = "# on disk\n" & readFile(nimP)
    writeFile(nimP, first)
    let prev = ed.code.onChange
    var once = false
    ed.code.onChange = proc(s: Control) =
      if not once:
        once = true
        writeFile(nimP, first & "# changed meanwhile\n")
      if prev != nil: prev(s)
    try: check ed.reloadFromDisk(nim = true, nfm = false)
    finally: ed.code.onChange = prev
    check once
    check ed.code.text.startsWith("# on disk\n") and "meanwhile" notin ed.code.text
    check ed.diskDigests.nim == sha1Hex(first)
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
    check "Form1X" in ide.recovered("unit1", form = true)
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
    check listRecovery(recoveryDir(root, path)).len == 0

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
    check listRecovery(recoveryDir(root, path)).len == 1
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
    check listRecovery(ide2.projectRecoveryDir, all = true).len == 0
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

  test "a process counts as the marker's unless its start time is known to differ":
    check aliveByToken("123", "123")
    check not aliveByToken("123", "456")       # the id was reused
    check aliveByToken("123", "")              # cannot be read now: running
    check aliveByToken("", "456")              # a marker from a system without it
    when defined(linux):
      let dir = root / "tokens"
      createDir dir
      writeFile(sessionPath(dir, "00000000000000aa"), "1\n")    # init, no token: running
      check sessionAlive(dir, "00000000000000aa")
      removeDir dir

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

  test "a file replaced by another text of the same size and time is changed":
    let f = root / "replaced.nim"
    writeFile(f, "echo 1\n")
    var st = diskState(f)
    writeFile(f, "echo 9\n")
    # the clock's resolution: the replacement has the size and time of then
    st.stamp = fileStamp(f)
    check diskStatus(st, f) == dsChanged
    # a large file: no SHA-1, so the size and time decide
    let big = root / "big.nim"
    writeFile(big, "x".repeat(MaxHashBytes + 1))
    let bs = diskState(big)
    check bs.sha1 == "" and bs.size == MaxHashBytes + 1
    check diskStatus(bs, big) == dsUnchanged
    writeFile(big, "y".repeat(MaxHashBytes + 2))
    check diskStatus(bs, big) == dsChanged
    removeFile f
    removeFile big

suite "sessions and whole copies":
  proc offered(ide: IdeForm, path: string,
               act: var proc(i: int, a: RecoverAction): ActResult): seq[RecoverRow] =
    ## Opens the project in `ide`; the rows the Recover dialog gets.
    var rows: seq[RecoverRow]
    var got: proc(i: int, a: RecoverAction): ActResult
    ide.askRecover = proc(r: seq[RecoverRow], a: proc(i: int, a: RecoverAction): ActResult) =
      rows = r
      got = a
    doAssert ide.openProject(path)
    ide.askRecover = nil
    act = got
    rows

  test "a kept copy stays while the unit is edited and the edit discarded":
    doAssert ide.newApplication(root / "Kept", "Kept")
    let path = ide.project.filePath
    var ed = ide.openUnit("unit1")
    ed.code.insertAt((0, 0), "# kept\n")
    ide.recoveryFlush()
    ide.crash()
    var act: proc(i: int, a: RecoverAction): ActResult
    check ide.offered(path, act).len == 1    # closed without a choice: kept
    ed = ide.openUnit("unit1")
    ed.code.insertAt((0, 0), "# new\n")
    ide.tick(3)
    check ide.copies.len == 2                # the kept one and this window's
    doAssert ide.closeEditor(ed)             # askSave: Discard
    let left = listRecovery(ide.projectRecoveryDir)
    check left.len == 1
    var text: string
    check readPayload(ide.projectRecoveryDir, left[0].code, text) == ""
    check text.startsWith("# kept\n")
    check act(0, raDiscard).ok
    doAssert ide.closeProject()

  test "two windows on one project keep their own copies":
    doAssert ide.newApplication(root / "Two", "Two")
    let path = ide.project.filePath
    let a = ide.openUnit("unit1")
    a.code.insertAt((0, 0), "# a\n")
    ide.recoveryFlush()
    let other = newIde()
    var act: proc(i: int, a: RecoverAction): ActResult
    check other.offered(path, act).len == 0  # the first window is running
    let b = other.openUnit("unit1")
    b.code.insertAt((0, 0), "# b\n")
    other.recoveryFlush()
    check ide.copies.len == 2
    doAssert ide.trySave(a)                  # takes its own copy only
    let left = listRecovery(other.projectRecoveryDir, all = true)
    check left.len == 1 and left[0].session == other.recovery.session
    check other.recovered("unit1").startsWith("# b\n")
    doAssert other.closeProject()            # askSave: Discard
    check ide.copies.len == 0
    doAssert ide.closeProject()

  test "a copy cut short leaves the one before whole":
    doAssert ide.newApplication(root / "Short2", "Short2")
    let ed = ide.openUnit("unit1")
    check ed.viewFormAsText()
    let t = ed.formText.text
    ed.code.insertAt((0, 0), "# c1\n")
    check replaceAllCode(ed.formText, t.replace("Form1", "FormOne"))
    ide.recoveryFlush()
    let files = toSeq(walkDir(ide.projectRecoveryDir)).len
    ed.code.insertAt((0, 0), "# c2\n")
    check replaceAllCode(ed.formText, t.replace("Form1", "FormTwo"))
    let saved = atomicWriteHook
    atomicWriteHook = proc(path: string) =
      if path.endsWith(".nif"): raise newException(IOError, "disk full")
    try: ide.recoveryFlush()
    finally: atomicWriteHook = saved
    check ide.recovered("unit1").startsWith("# c1\n")
    check "FormOne" in ide.recovered("unit1", form = true)
    check toSeq(walkDir(ide.projectRecoveryDir)).len == files   # nothing of the new copy
    ide.recoveryFlush()                      # the next try writes it whole
    check ide.recovered("unit1").startsWith("# c2\n# c1\n")
    check "FormTwo" in ide.recovered("unit1", form = true)
    # the copy before stays (its payloads go with the next copy)
    check toSeq(walkDir(ide.projectRecoveryDir)).len == files + 2
    doAssert ide.closeProject()

  test "a damaged copy is reported and the editor left alone":
    doAssert ide.newApplication(root / "Damaged", "Damaged")
    let path = ide.project.filePath
    let ed = ide.openUnit("unit1")
    ed.code.insertAt((0, 0), "# fine\n")
    ide.recoveryFlush()
    let m = ide.copies[0]
    let dir = ide.projectRecoveryDir
    ide.crash()
    writeFile(dir / m.code.file, "# not what was written\n")
    var act: proc(i: int, a: RecoverAction): ActResult
    check ide.offered(path, act).len == 1
    let r = act(0, raRestore)
    check not r.ok and "damaged" in r.msg
    let e = ide.editorOf("unit1")           # the session may have reopened it
    check e == nil or not e.modified
    let s = act(0, raSaveCopy)
    check not s.ok and not fileExists(ide.project.dir / "unit1.recovered.nim")
    check act(0, raDiscard).ok
    doAssert ide.closeProject()

  test "a copy is not restored into a read-only code view: it stays":
    doAssert ide.newApplication(root / "ReadOnly", "ReadOnly")
    let path = ide.project.filePath
    let ed = ide.openUnit("unit1")
    ed.code.insertAt((0, 0), "# only copy of this edit\n")
    ide.recoveryFlush()
    let dir = ide.projectRecoveryDir
    check ide.copies.len == 1
    ide.crash()
    var act: proc(i: int, a: RecoverAction): ActResult
    check ide.offered(path, act).len == 1
    let e = ide.openUnit("unit1")
    let before = e.code.text
    e.code.readOnly = true
    let r = act(0, raRestore)
    check not r.ok and "read-only" in r.msg
    check e.code.text == before
    check ide.copies.len == 1                # nothing adopted, nothing deleted
    check ide.recovered("unit1").startsWith("# only copy of this edit")
    e.code.readOnly = false
    check act(0, raRestore).ok
    check e.code.text.startsWith("# only copy of this edit")
    check dir == ide.projectRecoveryDir
    doAssert ide.closeProject()

  test "an emptied form text is recovered":
    doAssert ide.newApplication(root / "Empty", "Empty")
    let path = ide.project.filePath
    let ed = ide.openUnit("unit1")
    check ed.viewFormAsText()
    check replaceAllCode(ed.formText, "")
    check ed.modified
    ide.tick(3)
    let ms = ide.copies
    check ms.len == 1 and ms[0].hasForm and not ms[0].hasCode
    ide.crash()
    var act: proc(i: int, a: RecoverAction): ActResult
    check ide.offered(path, act).len == 1
    check act(0, raRestore).ok
    let e = ide.editorOf("unit1")
    check e.textViewVisible and e.formText.text == "" and e.modified
    doAssert ide.closeProject()

  test "a restored copy is the window's own at once: another window's Discard cannot lose it":
    doAssert ide.newApplication(root / "Adopt", "Adopt")
    let path = ide.project.filePath
    let ed = ide.openUnit("unit1")
    ed.code.insertAt((0, 0), "# crashed\n")
    ide.recoveryFlush()
    ide.crash()
    var actA, actB: proc(i: int, a: RecoverAction): ActResult
    let other = newIde()
    check other.offered(path, actB).len == 1  # the second window sees it too
    check ide.offered(path, actA).len == 1
    check actA(0, raRestore).ok
    check actB(0, raDiscard).ok               # the crashed session's copy: gone
    let mine = listRecovery(ide.projectRecoveryDir, all = true)
    check mine.len == 1 and mine[0].session == ide.recovery.session
    check ide.recovered("unit1").startsWith("# crashed\n")
    doAssert other.closeProject()
    doAssert ide.closeProject()

  test "two crashed copies of one unit: the second is not restored over the first":
    doAssert ide.newApplication(root / "TwoCopies", "TwoCopies")
    let path = ide.project.filePath
    var ed = ide.openUnit("unit1")
    ed.code.insertAt((0, 0), "# first\n")
    ide.recoveryFlush()
    ide.crash()
    var act: proc(i: int, a: RecoverAction): ActResult
    check ide.offered(path, act).len == 1     # kept
    ed = ide.openUnit("unit1")
    ed.code.insertAt((0, 0), "# second\n")
    ide.recoveryFlush()
    ide.crash()
    check ide.offered(path, act).len == 2     # oldest first
    check act(0, raRestore).ok
    let r = act(1, raRestore)
    check not r.ok and "unsaved changes" in r.msg
    ide.recoveryFlush()
    var texts: seq[string]
    for m in listRecovery(ide.projectRecoveryDir, all = true):
      var t: string
      check readPayload(ide.projectRecoveryDir, m.code, t) == ""
      texts.add t.splitLines()[0]
    check texts.len == 2 and "# first" in texts and "# second" in texts
    check act(1, raDiscard).ok
    doAssert ide.closeProject()

  test "a U+FEFF the text starts with is restored as it was":
    doAssert ide.newApplication(root / "Feff", "Feff")
    let path = ide.project.filePath
    let ed = ide.openUnit("unit1")
    ed.code.insertAt((0, 0), "\xEF\xBB\xBF# zero width\n")
    ide.recoveryFlush()
    ide.crash()
    var act: proc(i: int, a: RecoverAction): ActResult
    check ide.offered(path, act).len == 1
    check act(0, raRestore).ok
    check ide.editorOf("unit1").code.text.startsWith("\xEF\xBB\xBF# zero width\n")
    doAssert ide.closeProject()

  test "the disk state is the one editing began with, not the one at the first copy":
    doAssert ide.newApplication(root / "Baseline", "Baseline")
    let path = ide.project.filePath
    let ed = ide.openUnit("unit1")
    let f = ide.project.dir / "unit1.nim"
    let st = fileStamp(f)
    let t = getLastModificationTime(f)
    let disk = readFile(f)
    # someone replaces the file with another text of the same size and time
    writeFile(f, disk.replace("unit1", "unitX"))
    setLastModificationTime(f, t)
    ed.code.insertAt((0, 0), "# edit\n")
    ide.recoveryFlush()
    ide.crash()
    var rows: seq[RecoverRow]
    var act: proc(i: int, a: RecoverAction): ActResult
    rows = ide.offered(path, act)
    check rows.len == 1
    if fileStamp(f) == st:                     # the file system kept the time exactly
      check rows[0].changed and rows[0].status == "file changed on disk since"
    check ide.copies[0].nimDisk.sha1 == sha1Hex(disk)
    check act(0, raDiscard).ok
    doAssert ide.closeProject()

  test "a new copy is synced to disk before older ones are deleted; the one before stays":
    doAssert ide.newApplication(root / "Durable", "Durable")
    let ed = ide.openUnit("unit1")
    ed.code.insertAt((0, 0), "# one\n")
    ide.recoveryFlush()
    let first = ide.copies[0]
    let dir = ide.projectRecoveryDir
    var oldThere: seq[bool]
    syncDirHook = proc(d: string): bool =
      if d == dir: oldThere.add fileExists(dir / first.code.file)
      true
    ed.code.insertAt((0, 0), "# two\n")
    try: ide.recoveryFlush()
    finally: syncDirHook = nil
    check oldThere == @[true]
    check fileExists(dir / first.code.file)     # the copy before: what a lost update falls back to
    ed.code.insertAt((0, 0), "# three\n")
    ide.recoveryFlush()
    check not fileExists(dir / first.code.file)
    doAssert ide.closeProject()

  test "a renamed unit keeps its old copy until the copy under the new name is durable":
    # An editor is never renamed in place by the commands; the state is made by hand:
    # `ed` is the editor whose earlier copy (under "unit1") `old` wrote.
    doAssert ide.newApplication(root / "RenCopy", "RenCopy")
    let old = ide.openUnit("unit1")
    old.code.insertAt((0, 0), "# kept through the rename\n")
    ide.recoveryFlush()
    check ide.copies.len == 1 and ide.copies[0].unit == "unit1"
    let ed = ide.newForm()                   # its unit is not "unit1"
    ed.code.insertAt((0, 0), "# renamed edit\n")
    var doc = ide.recovery.docs[old]
    doc.known = false                        # the editor's own text is not what the copy holds
    doc.written = (-1, -1, -1, -1, -1)
    ide.recovery.docs[ed] = doc
    ide.recovery.docs.del old
    let dir = ide.projectRecoveryDir
    # the write of the copy under the new name fails: nothing of the old one may be gone
    let before = atomicWriteHook
    atomicWriteHook = proc(p: string) =
      if (root / "recovery") in p: raise newException(IOError, "disk full (test)")
    ide.recoveryFlush()
    atomicWriteHook = before
    check ide.copies.len == 1 and ide.copies[0].unit == "unit1"
    check ide.recovered("unit1").startsWith("# kept through the rename")
    # a copy whose folder sync failed does not retire it either
    syncDirHook = proc(d: string): bool = d != dir
    try: ide.recoveryFlush()
    finally: syncDirHook = nil
    check ide.copies.len == 2
    # once a copy is durably there, the old name goes
    ed.code.insertAt((0, 0), "# even more\n")
    ide.recoveryFlush()
    check ide.copies.len == 1 and ide.copies[0].unit == ed.unitName
    check ide.recovered(ed.unitName).startsWith("# even more")
    ide.recoveryForget ed
    doAssert ide.closeProject()

  test "a folder sync that fails deletes no earlier copy":
    # the payloads of the copy before were deleted although the folder
    # update naming the new ones may not be on disk
    doAssert ide.newApplication(root / "SyncFail", "SyncFail")
    let ed = ide.openUnit("unit1")
    let dir = ide.projectRecoveryDir
    var gens: seq[RecoveryManifest]
    for i in 1 .. 2:
      ed.code.insertAt((0, 0), "# " & $i & "\n")
      ide.recoveryFlush()
      gens.add ide.copies[0]
    syncDirHook = proc(d: string): bool = d != dir
    ed.code.insertAt((0, 0), "# 3\n")
    try: ide.recoveryFlush()
    finally: syncDirHook = nil
    check fileExists(dir / gens[0].code.file) and fileExists(dir / gens[1].code.file)
    check ide.recovered("unit1").startsWith("# 3\n")
    doAssert ide.closeProject()

  test "Save Project As: the kept copies are offered under the new name, the old session ends":
    doAssert ide.newApplication(root / "PRen", "PRen")
    let path = ide.project.filePath
    var ed = ide.openUnit("unit1")
    ed.code.insertAt((0, 0), "# kept\n")
    ide.recoveryFlush()
    ide.crash()
    var act: proc(i: int, a: RecoverAction): ActResult
    check ide.offered(path, act).len == 1    # kept
    ed = ide.openUnit("unit1")
    ed.code.insertAt((0, 0), "# live\n")
    ide.recoveryFlush()                      # this window's session on the old key
    let oldDir = ide.projectRecoveryDir
    check ide.renameProject("PRen2")
    check listRecovery(oldDir, all = true).len == 1        # the kept one, where it was
    let left = ide.leftoverCopies
    check left.len == 1
    var t: string
    check readPayload(left[0].dir, left[0].code, t) == "" and t.startsWith("# kept\n")
    let newPath = ide.project.filePath
    doAssert ide.closeProject()
    check ide.offered(newPath, act).len == 1
    check act(0, raDiscard).ok
    doAssert ide.closeProject()
    check ide.offered(newPath, act).len == 0
    check not dirExists(oldDir)                # nothing left there
    check formers(ide.projectRecoveryDir).len == 1   # the old key stays the project's
    doAssert ide.closeProject()

  test "Save Project As in one window: the copies another window writes are not stranded":
    # the copies of a window still on the old name stayed under the old key,
    # where nothing looked once the project had the new name
    doAssert ide.newApplication(root / "PRenTwo", "PRenTwo")
    let path = ide.project.filePath
    doAssert ide.closeProject()
    let other = newIde()
    doAssert other.openProject(path)
    let edB = other.openUnit("unit1")
    edB.code.insertAt((0, 0), "# window B\n")
    other.recoveryFlush()
    doAssert ide.openProject(path)
    check ide.renameProject("PRenTwo2")
    let newPath = ide.project.filePath
    edB.code.insertAt((0, 0), "# later\n")
    other.recoveryFlush()                    # still on the old key
    other.crash()
    doAssert ide.closeProject()
    var act: proc(i: int, a: RecoverAction): ActResult
    let rows = ide.offered(newPath, act)
    check rows.len == 1 and rows[0].unit == "unit1"
    check act(0, raRestore).ok
    check ide.editorOf("unit1").code.text.startsWith("# later\n# window B\n")
    doAssert ide.closeProject()

  test "Save Project As copies no history: it is read from the earlier key, also after a rename back":
    # the history was copied to the new key on the UI thread (and copied
    # again on every opening after a rename back), and a version already at
    # the new place counted as copied while the old one was deleted
    doAssert ide.newApplication(root / "PRenHist", "PRenHist")
    var ed = ide.openUnit("unit1")
    for i in 1 .. 3:
      ed.code.insertAt((0, 0), "# v" & $i & "\n")
      check ide.trySave(ed)
      sleep 3                                    # versions are named by the millisecond
    let firstRoot = ide.projectHistoryRoot
    var historyWrites = 0
    let saved = atomicWriteHook
    atomicWriteHook = proc(path: string) =
      if (root / "history") in path: inc historyWrites
    try:
      check ide.renameProject("PRenHist2")
      ed = ide.openUnit("unit1")
      ed.code.insertAt((0, 0), "# v4\n")
      check ide.trySave(ed)                      # one version, under the new key
      sleep 3
      check ide.renameProject("PRenHist")        # and back
      let path = ide.project.filePath
      doAssert ide.closeProject()
      doAssert ide.openProject(path)
      doAssert ide.closeProject()
      doAssert ide.openProject(path)
    finally: atomicWriteHook = saved
    check historyWrites == 1
    check listVersions(firstRoot, "unit1").len == 3   # where they were
    ed = ide.openUnit("unit1")
    let vs = ide.historyOf(ed)
    check vs.len == 4                            # each version once
    var texts: seq[string]
    for v in vs:
      var t: string
      check readVersion(v, t) == ""
      texts.add t.splitLines()[0]
    check texts == @["# v4", "# v3", "# v2", "# v1"]
    doAssert ide.closeProject()

  test "a unit given the program's earlier name does not take the program's history":
    # the earlier key's history of the program "Alpha" was moved aside and
    # replaced by that of unit1, renamed "Alpha" after the project became Bravo
    doAssert ide.newApplication(root / "MapAlpha", "Alpha")
    let m = ide.openMain()
    m.code.insertAt((0, 0), "# main\n")
    check ide.trySave(m)
    var u = ide.openUnit("unit1")
    u.code.insertAt((0, 0), "# unit\n")
    check ide.trySave(u)
    check ide.renameProject("Bravo")
    check ide.renameUnit("unit1", "Alpha")
    proc firstLines(vs: seq[HistoryVersion]): seq[string] =
      for v in vs:
        var t: string
        doAssert readVersion(v, t) == ""
        result.add t.splitLines()[0]
    check ide.historyOf(ide.openMain()).firstLines == @["# main"]
    check ide.historyOf(ide.openUnit("Alpha")).firstLines == @["# unit"]
    let path = ide.project.filePath
    doAssert ide.closeProject()
    doAssert ide.openProject(path)
    check ide.historyOf(ide.openMain()).firstLines == @["# main"]
    check ide.historyOf(ide.openUnit("Alpha")).firstLines == @["# unit"]
    doAssert ide.closeProject()

  test "Clear History covers the history from before a Save Project As":
    # it cleared the new key only: the versions under the old one came back
    doAssert ide.newApplication(root / "PRenClear", "PRenClear")
    var ed = ide.openUnit("unit1")
    for i in 1 .. 3:
      ed.code.insertAt((0, 0), "# v" & $i & "\n")
      check ide.trySave(ed)
    let oldRoot = ide.projectHistoryRoot
    let saved = atomicWriteHook
    var cut = 0
    atomicWriteHook = proc(path: string) =   # a history copy, if any, cut short
      if (root / "history") in path and not path.startsWith(oldRoot):
        inc cut
        if cut == 2: raise newException(IOError, "disk full")
    try: check ide.renameProject("PRenClear2")
    finally: atomicWriteHook = saved
    ed = ide.openUnit("unit1")
    check ide.historyOf(ed).len == 3
    let (n, _) = ide.clearProjectHistory()
    check n == 3
    let path = ide.project.filePath
    doAssert ide.closeProject()
    doAssert ide.openProject(path)
    ed = ide.openUnit("unit1")
    check ide.historyOf(ed).len == 0
    check listVersions(oldRoot, "unit1").len == 0
    doAssert ide.closeProject()

  test "Save Project As: a window that first edits after the rename is not stranded":
    # the redirect went once the old key was empty, before that window had
    # written anything there
    doAssert ide.newApplication(root / "PRenLate", "PRenLate")
    let path = ide.project.filePath
    doAssert ide.closeProject()
    let other = newIde()
    doAssert other.openProject(path)
    doAssert ide.openProject(path)
    check ide.renameProject("PRenLate2")
    let newPath = ide.project.filePath
    doAssert ide.closeProject()
    var act: proc(i: int, a: RecoverAction): ActResult
    check ide.offered(newPath, act).len == 0     # the old key is empty now
    doAssert ide.closeProject()
    let edB = other.openUnit("unit1")
    edB.code.insertAt((0, 0), "# late\n")
    other.recoveryFlush()
    other.crash()
    let rows = ide.offered(newPath, act)
    check rows.len == 1 and rows[0].unit == "unit1"
    doAssert ide.closeProject()

  test "Save Project As stops when the store goes through a link":
    # the rename went on without a redirect: the copies kept under the old
    # name were not offered any more
    doAssert ide.newApplication(root / "PRenLink", "PRenLink")
    let path = ide.project.filePath
    let ed = ide.openUnit("unit1")
    ed.code.insertAt((0, 0), "# kept\n")
    ide.recoveryFlush()
    ide.crash()
    let hist = historyRoot(root, path)
    let elsewhere = root / "elsewhere-history"
    createDir elsewhere
    createDir hist.parentDir
    if not tryCreateSymlink(elsewhere, hist):
      skip()
    else:
      doAssert ide.openProject(path)
      var errors: seq[string]
      ide.showError = proc(text: string) = errors.add text
      var ok: bool
      try: ok = ide.renameProject("PRenLink2")
      finally: ide.showError = proc(text: string) = raise newException(ValueError, text)
      check not ok and errors.len == 1 and "link" in errors[0]
      check ide.project.filePath == path and fileExists(path)
      check not fileExists(ide.project.dir / "PRenLink2.nimproj")
      doAssert ide.closeProject()
      removeLink hist
      var act: proc(i: int, a: RecoverAction): ActResult
      check ide.offered(path, act).len == 1
      check act(0, raDiscard).ok
      doAssert ide.closeProject()

  test "Save Project As stops when the old name cannot be recorded":
    # the rename went on, and the copies under the old name were not found
    doAssert ide.newApplication(root / "PRenFail", "PRenFail")
    let path = ide.project.filePath
    var errors: seq[string]
    ide.showError = proc(text: string) = errors.add text
    let saved = atomicWriteHook
    atomicWriteHook = proc(path: string) =
      if path.endsWith(".former"): raise newException(IOError, "disk full")
    var ok: bool
    try: ok = ide.renameProject("PRenFail2")
    finally:
      atomicWriteHook = saved
      ide.showError = proc(text: string) = raise newException(ValueError, text)
    check not ok and errors.len == 1 and "recovery store" in errors[0]
    check ide.project.filePath == path and fileExists(path)
    check not fileExists(ide.project.dir / "PRenFail2.nimproj")
    doAssert ide.closeProject()

  test "a restored copy whose own copy cannot be written: another window's Discard refuses it":
    doAssert ide.newApplication(root / "AdoptFail", "AdoptFail")
    let path = ide.project.filePath
    let ed = ide.openUnit("unit1")
    ed.code.insertAt((0, 0), "# crashed\n")
    ide.recoveryFlush()
    ide.crash()
    var actA, actB: proc(i: int, a: RecoverAction): ActResult
    let other = newIde()
    check other.offered(path, actB).len == 1
    check ide.offered(path, actA).len == 1
    let saved = atomicWriteHook
    atomicWriteHook = proc(path: string) =
      if (root / "recovery") in path and not path.endsWith(".adopted"):
        raise newException(IOError, "disk full")
    var r: ActResult
    try: r = actA(0, raRestore)
    finally: atomicWriteHook = saved
    check r.ok and "kept" in r.msg
    let d = actB(0, raDiscard)
    check not d.ok and "another window" in d.msg
    check listRecovery(ide.projectRecoveryDir, all = true).len == 1   # the crashed copy
    check other.leftoverCopies.len == 0         # not offered as left behind either
    ide.recoveryFlush()                          # the window's own copy now
    let mine = listRecovery(ide.projectRecoveryDir, all = true)
    check mine.len == 1 and mine[0].session == ide.recovery.session
    check toSeq(walkDir(ide.projectRecoveryDir)).allIt(not it.path.endsWith(".adopted"))
    doAssert other.closeProject()
    doAssert ide.closeProject()

  test "a restored copy whose own copy's folder sync fails is kept and marked":
    # the crashed copy was deleted although the window's copy might not
    # survive a power loss
    doAssert ide.newApplication(root / "AdoptSync", "AdoptSync")
    let path = ide.project.filePath
    let ed = ide.openUnit("unit1")
    ed.code.insertAt((0, 0), "# crashed\n")
    ide.recoveryFlush()
    let crashed = ide.copies[0]
    ide.crash()
    var actA, actB: proc(i: int, a: RecoverAction): ActResult
    let other = newIde()
    check other.offered(path, actB).len == 1
    check ide.offered(path, actA).len == 1
    let dir = ide.projectRecoveryDir
    syncDirHook = proc(d: string): bool = d != dir
    var r: ActResult
    try: r = actA(0, raRestore)
    finally: syncDirHook = nil
    check r.ok and "kept" in r.msg
    check fileExists(manifestPath(dir, crashed.session, "unit1"))
    let d = actB(0, raDiscard)
    check not d.ok and "another window" in d.msg
    ide.editorOf("unit1").code.insertAt((0, 0), "# more\n")
    ide.recoveryFlush()                          # on disk for sure now
    check not fileExists(manifestPath(dir, crashed.session, "unit1"))
    doAssert other.closeProject()
    doAssert ide.closeProject()

  test "a copy whose manifest is damaged is put aside, not deleted":
    doAssert ide.newApplication(root / "Aside", "Aside")
    let path = ide.project.filePath
    let ed = ide.openUnit("unit1")
    ed.code.insertAt((0, 0), "# only here\n")
    ide.recoveryFlush()
    let m = ide.copies[0]
    let dir = ide.projectRecoveryDir
    ide.crash()
    writeFile(manifestPath(dir, m.session, m.unit), "{damaged")
    var act: proc(i: int, a: RecoverAction): ActResult
    check ide.offered(path, act).len == 0
    let kept = dir / "quarantine" / m.code.file
    check fileExists(kept) and readFile(kept).startsWith("# only here\n")
    check not fileExists(dir / m.code.file)
    doAssert ide.closeProject()
    setLastModificationTime(kept, getTime() - initDuration(days = 31))
    check ide.offered(path, act).len == 0    # aged out
    check not fileExists(kept)
    doAssert ide.closeProject()

  test "the writer publishes nothing the reader would reject":
    let d = root / "agree" / "recovery" / "key"
    var m = RecoveryManifest(session: newSessionId(), unit: "u", gen: 1, nimFile: root / "u.nim",
                             time: epochTime(), code: Payload(present: true),
                             nimDisk: DiskState(stamp: "1|-5.0", size: 1, mtime: -5.0))
    writeRecovery(d, m, "x", "")               # a file from before 1970 is still a file
    check listRecovery(d, all = true).len == 1
    var long = m
    long.unit = "u".repeat(201)
    long.gen = 2
    expect IOError: writeRecovery(d, long, "x", "")
    check listRecovery(d, all = true).len == 1 and toSeq(walkDir(d)).len == 2

  test "a session marker that is not one counts as ended, without a crash":
    doAssert ide.newApplication(root / "Marker", "Marker")
    let path = ide.project.filePath
    let ed = ide.openUnit("unit1")
    ed.code.insertAt((0, 0), "# marker\n")
    ide.recoveryFlush()
    let m = ide.copies[0]
    let dir = ide.projectRecoveryDir
    ide.crash()
    var act: proc(i: int, a: RecoverAction): ActResult
    for bad in ["9999999999999 1", "-5", "0", "abc", "1 2 3", "4294967297", "x".repeat(5000), ""]:
      writeFile(sessionPath(dir, m.session), bad)
      check ide.offered(path, act).len == 1
      check fileExists(dir / m.code.file)
      doAssert ide.closeProject()
    check ide.offered(path, act).len == 1
    check act(0, raDiscard).ok
    doAssert ide.closeProject()

  test "damaged or foreign manifests are skipped, never trusted":
    doAssert ide.newApplication(root / "Corrupt", "Corrupt")
    let path = ide.project.filePath
    let ed = ide.openUnit("unit1")
    ed.code.insertAt((0, 0), "# good\n")
    ide.recoveryFlush()
    let good = ide.copies[0]
    let dir = ide.projectRecoveryDir
    let text = readFile(manifestPath(dir, good.session, good.unit))
    ide.crash()
    var n = 0
    proc bad(edit: proc(j: JsonNode)) =
      ## A copy of the good manifest under another session, changed by `edit`.
      inc n
      let session = "00000000000000" & align($n, 2, '0')
      var j = parseJson(text)
      j["session"] = %session
      for k in ["code", "form"]:
        if j[k]["present"].getBool:
          j[k]["file"] = %(j[k]["file"].getStr.replace(good.session, session))
      edit(j)
      writeFile(manifestPath(dir, session, "unit1"), ($j).replace("\"@INF@\"", "1e309"))
      copyFile(dir / good.code.file, dir / j["code"]["file"].getStr.extractFilename)
    bad(proc(j: JsonNode) = j["time"] = %1e99)
    bad(proc(j: JsonNode) = j["time"] = %"@INF@")
    bad(proc(j: JsonNode) = j["time"] = %(-5.0))
    bad(proc(j: JsonNode) = j["time"] = %"yesterday")
    bad(proc(j: JsonNode) = j.delete("nimFile"))
    bad(proc(j: JsonNode) = j["nimFile"] = %"relative/unit1.nim")
    bad(proc(j: JsonNode) = j["gen"] = %0)
    bad(proc(j: JsonNode) = j["gen"] = %1e20)
    bad(proc(j: JsonNode) = j["code"]["file"] = %"../../outside.nim")
    bad(proc(j: JsonNode) = j["code"]["sha1"] = %"xyz")
    bad(proc(j: JsonNode) = j["code"]["present"] = %false)
    bad(proc(j: JsonNode) = j["nimDisk"]["mtime"] = %1e300)
    bad(proc(j: JsonNode) = j["nimDisk"] = %[1, 2])
    bad(proc(j: JsonNode) = j["version"] = %1)
    bad(proc(j: JsonNode) = j["unit"] = %("u".repeat(5000)))
    writeFile(dir / "0000000000000099.unit1.json", "{not json")
    writeFile(dir / "0000000000000098.unit1.json", "[]")
    check listRecovery(dir).len == 1
    var act: proc(i: int, a: RecoverAction): ActResult
    let rows = ide.offered(path, act)
    check rows.len == 1 and rows[0].time != "?"
    check act(0, raDiscard).ok
    check formatLocalTime(1e99) == "?" and formatLocalTime(NaN) == "?"
    doAssert ide.closeProject()

  test "two projects in one folder keep their copies apart":
    doAssert ide.newApplication(root / "Pair", "Pair")
    let path = ide.project.filePath
    let ed = ide.openUnit("unit1")
    ed.code.insertAt((0, 0), "# pair\n")
    ide.recoveryFlush()
    ide.crash()
    let other = path.parentDir / "Pair2.nimproj"
    copyFile(path, other)
    var act: proc(i: int, a: RecoverAction): ActResult
    check ide.offered(other, act).len == 0   # not the copy of the other project
    doAssert ide.closeProject()
    check ide.offered(path, act).len == 1
    check act(0, raDiscard).ok
    doAssert ide.closeProject()

  test "a copy of other files is not restored into the unit":
    doAssert ide.newApplication(root / "Moved", "Moved")
    let path = ide.project.filePath
    let ed = ide.openUnit("unit1")
    ed.code.insertAt((0, 0), "# moved\n")
    ide.recoveryFlush()
    let m = ide.copies[0]
    let dir = ide.projectRecoveryDir
    ide.crash()
    let mp = manifestPath(dir, m.session, m.unit)
    var j = parseJson(readFile(mp))
    j["nimFile"] = %(root / "elsewhere" / "unit1.nim")
    writeFile(mp, $j)
    var act: proc(i: int, a: RecoverAction): ActResult
    check ide.offered(path, act).len == 1
    let r = act(0, raRestore)
    check not r.ok and "Save as Copy" in r.msg
    let e = ide.editorOf("unit1")
    check e == nil or not e.modified
    check act(0, raSaveCopy).ok              # still to be had beside the unit
    check act(0, raDiscard).ok
    doAssert ide.closeProject()

  test "Save as Copy: never over the originals; asks before replacing":
    doAssert ide.newApplication(root / "Dest", "Dest")
    let path = ide.project.filePath
    let dir = ide.project.dir
    let ed = ide.openUnit("unit1")
    check ed.viewFormAsText()
    ed.code.insertAt((0, 0), "# dest\n")
    check replaceAllCode(ed.formText, ed.formText.text.replace("Form1", "FormD"))
    ide.recoveryFlush()
    ide.crash()
    let nim0 = readFile(dir / "unit1.nim")
    let nif0 = readFile(dir / "unit1.nif")
    var act: proc(i: int, a: RecoverAction): ActResult
    check ide.offered(path, act).len == 1
    var dest = ""
    ide.pickSavePath = proc(title, suggested: string): string = dest
    dest = dir / "unit1.nim"                     # the original
    check not act(0, raSaveCopy).ok
    dest = dir / "copy.nif"                      # the code would go where the form goes
    check not act(0, raSaveCopy).ok and not fileExists(dir / "copy.nif")
    dest = "unit1.recovered.nim"                 # relative: in the project folder
    writeFile(dir / "unit1.recovered.nif", "theirs\n")
    var asked = 0
    ide.askOverwrite = proc(text: string): bool =
      inc asked
      false
    check not act(0, raSaveCopy).ok and asked == 1
    check readFile(dir / "unit1.recovered.nif") == "theirs\n"
    check not fileExists(dir / "unit1.recovered.nim")
    check readFile(dir / "unit1.nim") == nim0 and readFile(dir / "unit1.nif") == nif0
    # the suggested name: free for both files
    ide.pickSavePath = nil
    check act(0, raSaveCopy).ok and asked == 1
    check readFile(dir / "unit1.recovered2.nim").startsWith("# dest\n")
    check "FormD" in readFile(dir / "unit1.recovered2.nif")
    ide.askOverwrite = proc(text: string): bool = true
    check act(0, raDiscard).ok
    doAssert ide.closeProject()

  when defined(posix):
    test "the store is readable by its owner only, and a link in it is refused":
      let oldMask = umask(0o022)
      defer: discard umask(oldMask)
      doAssert ide.newApplication(root / "Private", "Private")
      let ed = ide.openUnit("unit1")
      ed.code.insertAt((0, 0), "# secret\n")
      ide.recoveryFlush()
      let dir = ide.projectRecoveryDir
      let owner = {fpUserRead, fpUserWrite, fpUserExec}
      check getFilePermissions(dir) == owner
      check getFilePermissions(dir.parentDir) == owner
      var n = 0
      for kind, f in walkDir(dir):
        inc n
        check getFilePermissions(f) == {fpUserRead, fpUserWrite}
      check n == 3                                 # marker, payload, manifest
      doAssert ide.trySave(ed)
      let h = ide.projectHistoryRoot
      check getFilePermissions(h) == owner and getFilePermissions(h / "unit1") == owner
      for f in walkFiles(h / "unit1" / "*"):
        check getFilePermissions(f) == {fpUserRead, fpUserWrite}
      doAssert ide.closeProject()
      # the project's recovery folder is a link to somewhere else: not used
      doAssert ide.newApplication(root / "Linked", "Linked")
      let outside = root / "outside-store"
      createDir outside
      doAssert tryCreateSymlink(outside, ide.projectRecoveryDir)
      let e2 = ide.openUnit("unit1")
      e2.code.insertAt((0, 0), "# linked\n")
      ide.recoveryFlush()
      check toSeq(walkDir(outside)).len == 0
      check "recovery copy" in ide.status.panels[ord spMessage].text
      doAssert ide.closeProject()
      removeFile ide.storageBase / "recovery" / projectKey(root / "Linked" / "Linked.nimproj")

  test "Save All with one file that cannot be written: only the saved unit's copy goes":
    doAssert ide.newApplication(root / "Partial", "Partial")
    let a = ide.openUnit("unit1")
    let b = ide.openUnit(ide.project.name)
    a.code.insertAt((0, 0), "# a\n")
    b.code.insertAt((0, 0), "# b\n")
    ide.recoveryFlush()
    check ide.copies.len == 2
    let mainFile = ide.project.dir / ide.project.name & ".nim"
    var errors: seq[string]
    ide.showError = proc(text: string) = errors.add text
    let saved = atomicWriteHook
    atomicWriteHook = proc(path: string) =
      if path == mainFile: raise newException(IOError, "disk full")
    var ok: bool
    try: ok = ide.saveAll()
    finally:
      atomicWriteHook = saved
      ide.showError = proc(text: string) = raise newException(ValueError, text)
    check not ok and errors.len >= 1
    check not a.modified and b.modified
    let left = ide.copies
    check left.len == 1 and left[0].unit == ide.project.name
    check listVersions(ide.projectHistoryRoot, "unit1").len >= 1
    check listVersions(ide.projectHistoryRoot, ide.project.name).len == 0
    doAssert ide.closeProject()

suite "the sweep of ended sessions":
  var n = 0
  proc store(): string =
    inc n
    root / ("sweep" & $n) / "recovery" / "0123456789012345678901234567890123456789"

  proc copyOf(dir, session, unit: string, gen: int, text: string): RecoveryManifest =
    result = RecoveryManifest(session: session, unit: unit, gen: gen, nimFile: root / (unit & ".nim"),
                              time: epochTime(), code: Payload(present: true))
    writeRecovery(dir, result, text, "")

  test "a file put aside is kept QuarantineDays from when it was put aside":
    # it kept the time it was written: a payload older than that went at once
    let d = store()
    let s = newSessionId()
    privateStore(d, 2)
    let orphan = d / (s & ".u.3.nim")             # written, never published
    writeFile(orphan, "only text")
    setLastModificationTime(orphan, getTime() - initDuration(days = 40))
    discard sweepDeadSessions(d)
    check readFile(d / "quarantine" / (s & ".u.3.nim")) == "only text"
    discard sweepDeadSessions(d, getTime() + initDuration(days = QuarantineDays + 1))
    check not fileExists(d / "quarantine" / (s & ".u.3.nim"))

  test "a manifest under another copy's name: that copy's payloads are put aside, not deleted":
    # the sweep read it as the copy of its file name and deleted that copy's payloads
    let d = store()
    let s = newSessionId()
    let b = copyOf(d, s, "b", 1, "text of b")
    let other = store()
    discard copyOf(other, s, "a", 1, "text of a")
    copyFile(manifestPath(other, s, "a"), manifestPath(d, s, "b"))   # names a's payloads
    check listRecovery(d).len == 0
    discard sweepDeadSessions(d)
    let q = d / "quarantine"
    check readFile(q / b.code.file) == "text of b"
    check fileExists(q / extractFilename(manifestPath(d, s, "b")))

  test "a generation newer than the published one is put aside, an older one deleted":
    # generation 2 written whole, the crash before its manifest: it was
    # deleted as "older" than the published generation 1
    let d = store()
    let s = newSessionId()
    let m1 = copyOf(d, s, "u", 1, "one")
    let newer = d / m1.code.file.replace(".1.nim", ".2.nim")
    writeFile(newer, "two, unpublished")
    let m3 = d / m1.code.file   # stays: the published one
    discard sweepDeadSessions(d)
    check readFile(m3) == "one"
    check readFile(d / "quarantine" / newer.extractFilename) == "two, unpublished"
    check listRecovery(d).len == 1
    # an older generation (kept by the writer) goes
    var m4 = RecoveryManifest(session: s, unit: "u", gen: 4, nimFile: root / "u.nim",
                              time: epochTime(), code: Payload(present: true))
    writeRecovery(d, m4, "four", "")
    check fileExists(m3)                         # the one before stays with the writer
    discard sweepDeadSessions(d)
    check not fileExists(m3) and readFile(d / m4.code.file) == "four"

  test "an older generation is not deleted while the copy's own payload is missing":
    # the sweep deleted it: no payload of the copy was left
    let d = store()
    let s = newSessionId()
    let m1 = copyOf(d, s, "u", 1, "one")
    let m2 = copyOf(d, s, "u", 2, "two")      # the writer keeps generation 1
    check fileExists(d / m1.code.file)
    removeFile d / m2.code.file
    discard sweepDeadSessions(d)
    let q = d / "quarantine"
    check readFile(q / m1.code.file) == "one"
    check fileExists(q / extractFilename(manifestPath(d, s, "u")))

  test "temporary files a crash left are deleted after a day, then the marker":
    let d = store()
    let s = newSessionId()
    startSession(d, s)
    forgetSession(s)                             # its process "died"
    writeFile(sessionPath(d, s), "2147480000 x\n")
    let stale = d / (s & ".u.json.1234-1.tmp")
    let fresh = d / (s & ".u.json.1234-2.tmp")
    writeFile(stale, "{")
    writeFile(fresh, "{")
    setLastModificationTime(stale, getTime() - initDuration(days = 2))
    discard sweepDeadSessions(d)
    check not fileExists(stale) and fileExists(fresh)
    check fileExists(sessionPath(d, s))          # something of it is left
    removeFile fresh
    discard sweepDeadSessions(d)
    check not fileExists(sessionPath(d, s))

suite "scheduling":
  test "an editor whose copy fails waits longer each time, is said once, holds up no other":
    doAssert ide.newApplication(root / "Fail", "Fail")
    let a = ide.openUnit("unit1")
    let b = ide.openUnit(ide.project.name)  # the program file: a second editor
    check b != nil and ide.editors.find(a) < ide.editors.find(b)
    a.code.insertAt((0, 0), "# a\n")
    b.code.insertAt((0, 0), "# b\n")
    ide.recovery.cursor = 0                  # the look starts at the first tab
    var tries = 0
    let saved = atomicWriteHook
    atomicWriteHook = proc(path: string) =
      if ".unit1." in path.extractFilename:
        inc tries
        raise newException(IOError, "disk full")
    ide.tick(3)
    check tries == 1
    check "Cannot write the recovery copy of unit1" in ide.status.panels[ord spMessage].text
    ide.status.panels[ord spMessage].text = ""
    for i in 0 ..< 20: ide.tick(0.25)       # 5 s of idle looks
    var others = 0
    for m in ide.copies:
      if m.unit == ide.project.name: inc others
    check others == 1                       # the other editor got its turn
    check tries in 2 .. 3                   # 2 s, then 4 s later: not every look
    check ide.status.panels[ord spMessage].text == ""   # said once
    atomicWriteHook = saved
    for i in 0 ..< 40: ide.tick(0.25)
    check ide.recovered("unit1").startsWith("# a\n")
    check ide.recovery.docs[a].failures == 0
    doAssert ide.closeProject()

  test "a session marker that could not be written is written with the next copy":
    doAssert ide.newApplication(root / "NoMarker", "NoMarker")
    let ed = ide.openUnit("unit1")
    ed.code.insertAt((0, 0), "# marker later\n")
    let saved = atomicWriteHook
    atomicWriteHook = proc(path: string) =
      if path.endsWith(".session"): raise newException(IOError, "disk full")
    try: ide.tick(3)
    finally: atomicWriteHook = saved
    check ide.copies.len == 0
    for i in 0 ..< 20: ide.tick(0.25)
    check ide.copies.len == 1
    check ide.recovery.session.len == 16
    check fileExists(sessionPath(ide.projectRecoveryDir, ide.recovery.session))
    check sessionAlive(ide.projectRecoveryDir, ide.recovery.session)
    doAssert ide.closeProject()

  test "the real idle loop writes the copy after a pause":
    let r = newIde()                         # the window the IDE's idle hook is for
    r.recovery.clock = nil                   # the monotonic clock
    r.recovery.pauseDelay = 0.3
    doAssert r.newApplication(root / "Idle", "Idle")
    let ed = r.openUnit("unit1")
    ed.code.insertAt((0, 0), "# idle\n")
    let deadline = epochTime() + 60
    while r.copies.len == 0 and epochTime() < deadline:
      Application.processMessages(50)
    check r.copies.len == 1
    check r.recovered("unit1").startsWith("# idle\n")
    doAssert r.closeProject()

  test "a store reached through a link is left alone":
    let base = root / "linkbase"
    let outside = root / "outside-store2"
    createDir base
    createDir outside / "recovery"
    createDir outside / "history"
    block linkedStores:
      if not tryCreateSymlink(outside / "recovery", base / "recovery"):
        skip()
        break linkedStores
      defer: removeLink base / "recovery"
      if not tryCreateSymlink(outside / "history", base / "history"):
        skip()
        break linkedStores
      defer: removeLink base / "history"
      let w = newIde(base)
      doAssert w.newApplication(root / "LinkStore", "LinkStore")
      let path = w.project.filePath
      let key = projectKey(path)
      let orphan = outside / "recovery" / key / "0000000000000001.unit1.1.nim"
      createDir orphan.parentDir
      writeFile(orphan, "not the IDE's to delete\n")
      let old = outside / "history" / key / "unit1" / "20000101T000000000Z.nim"
      createDir old.parentDir
      writeFile(old, "ancient but not the IDE's\n")
      doAssert w.closeProject()
      doAssert w.openProject(path)
      check waitRetention(60_000)
      check fileExists(orphan) and fileExists(old)
      check w.recovery.storeWarned            # said (once)
      check w.clearProjectHistory().deleted == 0
      check fileExists(old)
      doAssert w.closeProject()

suite "normal quit and options":
  test "a normal quit leaves no copies":
    let q = newIde()
    doAssert q.newApplication(root / "Quit", "Quit")
    let ed = q.openUnit("unit1")
    ed.code.insertAt((0, 0), "# quit\n")
    q.recoveryFlush()
    check listRecovery(q.projectRecoveryDir, all = true).len == 1
    var can = true
    q.onCloseQuery(q, can)                   # askSave: Discard
    check can
    check listRecovery(q.projectRecoveryDir, all = true).len == 0
    q.recoveryTick(clock + 100)
    check listRecovery(q.projectRecoveryDir, all = true).len == 0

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
