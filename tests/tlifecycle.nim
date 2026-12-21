## Project lifecycle locking (`projlock`) and OS file manager reveal (`osshell`)
## wired into `IdeForm`, `projectcommands`, `ideeditors`, `actions` and `ideui`.
import std/[unittest, os, strutils, algorithm, times]
when defined(posix): import std/posix
import nimvcl
import ide/[mainform, project, projlock, osshell, projecttree, actions, session, uniteditor, fileio, ideeditors, messagespanel, recovery, localhistory]

if not existsEnv("SDL_VIDEO_DRIVER"): putEnv("SDL_VIDEO_DRIVER", "offscreen")
putEnv("SDL_RENDER_DRIVER", "software")

let root = expandFilename(getTempDir()) / ("nimrad-lifecycle-" & $getCurrentProcessId())
removeDir root
createDir root
let lockDir = root / "locks"
createDir lockDir

Application.init()
let ide = newIdeForm(settingsFile = root / "settings.json")
ide.projectLockDir = lockDir
ide.showWindow(1000, 700)

var
  errors: seq[string]
  lockAsks: seq[tuple[name: string, pid: int]]
  allowLocked = false
  revealed: seq[string]
  revealRes: RevealResult = (true, "")
  trashAsks: seq[tuple[unit: string, files: seq[string]]]
  allowTrash = false
  trashed: seq[string]
  trashFailMsg = ""

ide.showError = proc(text: string) = errors.add text
ide.askSave = proc(unitName: string): SaveChoice = scDiscard
ide.askLocked = proc(projectName: string, pid: int): bool =
  lockAsks.add (projectName, pid)
  allowLocked
ide.revealPath = proc(path: string): RevealResult =
  revealed.add path
  revealRes
ide.askTrash = proc(unitName: string, files: seq[string]): bool =
  trashAsks.add (unitName, files)
  allowTrash
ide.trashPath = proc(path: string) =
  trashed.add path
  if trashFailMsg.len > 0:
    raise newException(OSError, trashFailMsg)

let projA = root / "ProjA"
let projB = root / "ProjB"
let projAFile = projA / "ProjA.nimproj"
let projBFile = projB / "ProjB.nimproj"

let extDir = root / "external"
createDir extDir
let extFile = extDir / "libmod.nim"
writeFile(extFile, "## external file\nproc hello*() = discard\n")

suite "legacy project names":
  test "View Source and a same-named unit open separate files in either order":
    let d = root / "legacy"
    createDir d
    let path = d / "App.nimproj"
    writeFile(path, """{"name":"App","mainFile":"start.nim","units":[{"name":"App","nim":"App.nim"}]}""")
    writeFile(d / "App.nim", "# unit\n")
    writeFile(d / "start.nim", "# program\n")
    require ide.openProject(path)
    var warned = false
    for i in 0 ..< ide.messages.list.items.count:
      if "shares the project name" in ide.messages.list.items[i].caption: warned = true
    check warned
    let unit = ide.openUnit("App")
    require unit != nil
    check ide.mainEditor == nil
    let main = ide.openMain()
    require main != nil
    check main != unit and main.code.text.startsWith("# program")
    check ide.editorFilePath(main) == d / "start.nim"
    check ide.pages.sheets()[ide.activeIndex].caption == "start.nim"
    check ide.editorFilePath(unit) == d / "App.nim"
    check ide.mainEditor == main
    check ide.openUnit(ide.project.unitOfFile(d / "start.nim")) == main
    check ide.closeEditor(unit)
    check ide.openUnit("App").code.text.startsWith("# unit")
    check ide.openMain() == main
    check ide.closeProject()

  test "resolving a name collision preserves program session, history and recovery":
    let ask = ide.askRecover
    ide.askRecover = nil
    defer: ide.askRecover = ask
    for action in ["rename", "remove"]:
      let d = root / action
      createDir d
      let path = d / "App.nimproj"
      writeFile(path, """{"name":"App","mainFile":"start.nim","units":[{"name":"App","nim":"App.nim"}]}""")
      writeFile(d / "App.nim", "# unit\n")
      writeFile(d / "start.nim", "# program\n")
      require ide.openProject(path)
      let main = ide.openMain()
      require main != nil
      let version = addVersion(ide.projectHistoryRoot, main.unitName, ".nim", "# previous")
      var copy = RecoveryManifest(session: newSessionId(), unit: main.unitName, gen: 1,
        nimFile: ide.project.mainPath, time: epochTime(), code: Payload(present: true))
      writeRecovery(ide.projectRecoveryDir, copy, "# recovered", "")
      if action == "rename":
        require ide.renameUnit("App", "Other")
      else:
        require ide.removeFromProject("App")
      discard ide.openMain()
      require ide.closeProject()
      require ide.openProject(path)
      require ide.mainEditor != nil
      check ide.activeEditor == ide.mainEditor
      let versions = ide.historyOf(ide.mainEditor)
      require versions.len > 0
      check versions[^1].path == version
      let copies = ide.leftoverCopies()
      require copies.len == 1
      check ide.recoverAct(copies[0], raRestore).ok
      check ide.mainEditor.code.text == "# recovered"
      require ide.closeProject()

suite "project lock lifecycle":
  test "newApplication acquires lock and closeProject releases it":
    check ide.newApplication(projA, "ProjA")
    check ide.project != nil
    check ide.projectLock.isHeld

    # Another holder cannot acquire the lock while ProjA is open
    var probe: ProjectLock
    check not tryAcquire(projAFile, probe, lockDir)
    check not probe.isHeld

    # Closing releases the lock so another holder can acquire it
    check ide.closeProject()
    check ide.project == nil
    check not ide.projectLock.isHeld
    check tryAcquire(projAFile, probe, lockDir)
    check probe.isHeld
    probe.release()

  test "openProject acquires lock and reopening the same project does not deadlock":
    check ide.newApplication(projB, "ProjB")
    check ide.closeProject()

    lockAsks.setLen 0
    check ide.openProject(projAFile)
    check ide.project != nil
    check ide.project.name == "ProjA"
    check ide.projectLock.isHeld
    check lockAsks.len == 0

    # Reopening the same canonical project succeeds without triggering askLocked
    check ide.openProject(projA / ".." / "ProjA" / "ProjA.nimproj")
    check ide.project != nil
    check ide.project.name == "ProjA"
    check ide.projectLock.isHeld
    check lockAsks.len == 0

  test "locked project: askLocked false cancels and keeps prior project open":
    var otherLock: ProjectLock
    check tryAcquire(projBFile, otherLock, lockDir)
    defer: otherLock.release()

    lockAsks.setLen 0
    allowLocked = false
    check not ide.openProject(projBFile)
    check lockAsks.len == 1
    check lockAsks[0].name == "ProjB"
    check lockAsks[0].pid == getCurrentProcessId()
    # Prior project stays open and still holds its lock
    check ide.project != nil
    check ide.project.name == "ProjA"
    check ide.projectLock.isHeld

  test "locked project: askLocked true opens the project anyway":
    var otherLock: ProjectLock
    check tryAcquire(projBFile, otherLock, lockDir)
    defer: otherLock.release()

    lockAsks.setLen 0
    allowLocked = true
    check ide.openProject(projBFile)
    check lockAsks.len == 1
    check lockAsks[0].name == "ProjB"
    check lockAsks[0].pid == getCurrentProcessId()
    check ide.project != nil
    check ide.project.name == "ProjB"
    # ProjA's lock was released when switching away
    var probeA: ProjectLock
    check tryAcquire(projAFile, probeA, lockDir)
    probeA.release()

suite "reveal in file manager":
  test "revealActiveFile resolves unit, main file, external [RO] file, and project dir":
    check ide.openProject(projAFile)
    ide.sync()
    check ide.acts[aRevealFile].enabled

    # 1. Project unit .nim
    let edUnit = ide.openUnit("unit1")
    check edUnit != nil
    let expectedUnit = ide.project.nimPathOf(ide.project.units[ide.project.findUnit("unit1")])
    revealed.setLen 0
    revealRes = (true, "")
    check ide.revealActiveFile()
    check revealed == @[expectedUnit]

    # 2. Main program .nim
    let edMain = ide.openMain()
    check edMain != nil
    revealed.setLen 0
    check ide.revealActiveFile()
    check revealed == @[ide.project.mainPath]

    # 3. External [RO] file
    let edExt = ide.openExternalFile(extFile)
    check edExt != nil
    revealed.setLen 0
    check ide.revealActiveFile()
    check revealed == @[normalizedPath(absolutePath(extFile))]

    # 4. No active editor -> project root dir
    check ide.closeAllEditors()
    ide.sync()
    check ide.activeEditor == nil
    check ide.acts[aRevealFile].enabled
    revealed.setLen 0
    check ide.revealActiveFile()
    check revealed == @[ide.project.dir]

  test "revealProjectSelection resolves selected unit and project root":
    check ide.project != nil
    let expectedUnit = ide.project.nimPathOf(ide.project.units[ide.project.findUnit("unit1")])

    # Select unit in ProjectTree
    ide.projectTree.selectUnit("unit1")
    revealed.setLen 0
    revealRes = (true, "")
    check ide.revealProjectSelection()
    check revealed == @[expectedUnit]

    # Select project root in ProjectTree
    let rootNode = ide.projectTree.tree.items.top(0)
    check rootNode != nil
    ide.projectTree.tree.selected = rootNode
    revealed.setLen 0
    check ide.revealProjectSelection()
    check revealed == @[ide.project.dir]

    # Context menu is wired on ProjectTree
    check ide.projectTree.tree.popupMenu != nil

  test "reveal failure reports error cleanly and action disables with no project/editor":
    errors.setLen 0
    revealed.setLen 0
    revealRes = (false, "file manager unavailable")
    check not ide.revealActiveFile()
    check revealed.len == 1
    check errors.len == 1
    check "file manager unavailable" in errors[0]

    # Close project -> aRevealFile is disabled
    revealRes = (true, "")
    check ide.closeProject()
    ide.sync()
    check not ide.acts[aRevealFile].enabled

suite "delete unit to trash":
  test "cancel via askTrash leaves unit, editor, and files untouched":
    check ide.openProject(projAFile)
    let ed2 = ide.newForm()
    check ed2 != nil
    let u2Name = ed2.unitName
    let idx = ide.project.findUnit(u2Name)
    check idx >= 0
    let u2 = ide.project.units[idx]
    let u2Nim = ide.project.nimPathOf(u2)
    let u2Nfm = ide.project.nfmPathOf(u2)
    check fileExists(u2Nim)
    check fileExists(u2Nfm)

    ide.sync()
    check ide.acts[aDeleteUnit].enabled

    trashAsks.setLen 0
    trashed.setLen 0
    trashFailMsg = ""
    allowTrash = false
    check not ide.deleteUnitToTrash()
    check trashAsks.len == 1
    check trashAsks[0].unit == u2Name
    check trashAsks[0].files == @[u2Nim, u2Nfm]
    check trashed.len == 0
    check ide.project.findUnit(u2Name) >= 0
    check ide.editorOf(u2Name) != nil
    check fileExists(u2Nim)
    check fileExists(u2Nfm)

  test "confirm closes open editor, removes unit from project, and trashes .nim and .nif":
    let u2Name = "unit2"
    let idx = ide.project.findUnit(u2Name)
    check idx >= 0
    let u2 = ide.project.units[idx]
    let u2Nim = ide.project.nimPathOf(u2)
    let u2Nfm = ide.project.nfmPathOf(u2)
    check ide.editorOf(u2Name) != nil

    trashAsks.setLen 0
    trashed.setLen 0
    trashFailMsg = ""
    allowTrash = true
    check ide.deleteUnitToTrash()
    check trashAsks.len == 1
    check trashAsks[0].unit == u2Name
    check trashAsks[0].files == @[u2Nim, u2Nfm]
    check ide.editorOf(u2Name) == nil
    check ide.project.findUnit(u2Name) < 0
    check trashed == @[u2Nim, u2Nfm]
    check ide.status.panels[ord spMessage].text == "Moved " & u2Name & " to Trash"

    # Reloaded project from disk also no longer contains unit2
    let reloaded = loadProject(projAFile)
    check reloaded.findUnit(u2Name) < 0

  test "refuses deleting main file, project root, external [RO] tab, and main form":
    let ed3 = ide.newForm()
    check ed3 != nil
    let u3Name = ed3.unitName

    trashAsks.setLen 0
    trashed.setLen 0
    allowTrash = true

    # 1. Main program file (active editor and explicit name)
    check ide.openMain() != nil
    ide.sync()
    check not ide.acts[aDeleteUnit].enabled
    check not ide.deleteUnitToTrash()
    check not ide.deleteUnitToTrash(ide.project.name)
    check trashAsks.len == 0
    check trashed.len == 0

    # 2. External [RO] tab (active editor and explicit name)
    let edExt = ide.openExternalFile(extFile)
    check edExt != nil
    ide.sync()
    check not ide.acts[aDeleteUnit].enabled
    check not ide.deleteUnitToTrash()
    check not ide.deleteUnitToTrash(edExt.unitName)
    check trashAsks.len == 0
    check trashed.len == 0

    # 3. Project root selected with no active editor
    check ide.closeAllEditors()
    let rootNode = ide.projectTree.tree.items.top(0)
    check rootNode != nil
    ide.projectTree.tree.selected = rootNode
    ide.sync()
    check not ide.acts[aDeleteUnit].enabled
    check not ide.deleteUnitToTrash()
    check trashAsks.len == 0
    check trashed.len == 0

    # 4. Main form (unit1) cannot be removed
    errors.setLen 0
    check not ide.deleteUnitToTrash("unit1")
    check errors.len == 1
    check "main form" in errors[0]
    check trashAsks.len == 0
    check trashed.len == 0

    # 5. ProjectTree selection of removable unit enables action
    ide.projectTree.selectUnit(u3Name)
    ide.sync()
    check ide.acts[aDeleteUnit].enabled

  test "handles trashPath OSError gracefully via showError without crashing":
    let u3Name = ide.projectTree.selectedUnit
    check u3Name.len > 0
    errors.setLen 0
    trashAsks.setLen 0
    trashed.setLen 0
    allowTrash = true
    trashFailMsg = "trash permission denied"

    check not ide.deleteUnitToTrash()
    check trashAsks.len == 1
    check trashed.len == 2
    check errors.len == 1
    check "trash permission denied" in errors[0]
    check ide.project.findUnit(u3Name) < 0

    trashFailMsg = ""
    check ide.closeProject()
    ide.sync()
    check not ide.acts[aDeleteUnit].enabled

suite "closing a project asks everything first":
  var answers: seq[SaveChoice]
  var asked: seq[string]
  proc scripted() =
    ide.askSave = proc(unitName: string): SaveChoice =
      asked.add unitName
      if answers.len > 0:
        result = answers[0]
        answers.delete 0
      else: result = scCancel

  proc twoDirty(name: string): tuple[a, b: UnitEditor] =
    ide.askSave = proc(unitName: string): SaveChoice = scDiscard
    discard ide.closeProject()
    doAssert ide.newApplication(root / name, name)
    let a = ide.openUnit("unit1")
    let b = ide.newForm()
    a.code.insertAt((0, 0), "# edit a\n")
    b.code.insertAt((0, 0), "# edit b\n")
    asked.setLen 0
    (a, b)

  test "discard the first tab, cancel the second: nothing is closed":
    let (a, b) = twoDirty("CancelSecond")
    scripted()
    let activeBefore = ide.activeEditor
    answers = @[scDiscard, scCancel]
    check not ide.closeProject()
    check asked.len == 2
    check ide.project != nil
    check ide.editors.len >= 2
    check ide.editorOf(a.unitName) == a and ide.editorOf(b.unitName) == b
    check "# edit a" in a.code.text and "# edit b" in b.code.text
    check a.modified and b.modified
    check a.code.canUndo and b.code.canUndo
    check ide.activeEditor == activeBefore

  test "a save that fails keeps every tab and edit":
    # root writes into a read-only folder, so the failure can't be forced (CI containers)
    if (when defined(posix): geteuid() == 0 else: true):
      skip()
    else:
      let (a, b) = twoDirty("FailedSave")
      let dir = ide.project.nimPathOf(ide.project.units[ide.project.findUnit(b.unitName)]).parentDir
      scripted()
      errors.setLen 0
      answers = @[scDiscard, scSave]
      let perm = getFilePermissions(dir)
      setFilePermissions(dir, {fpUserRead, fpUserExec})
      defer: setFilePermissions(dir, perm)
      check not ide.closeProject()
      setFilePermissions(dir, perm)
      check ide.project != nil
      check ide.editorOf(a.unitName) == a and ide.editorOf(b.unitName) == b
      check "# edit a" in a.code.text and "# edit b" in b.code.text
      check a.code.canUndo and b.code.canUndo
      check errors.len >= 1

  test "everything chosen: saved in order, then closed":
    let (a, b) = twoDirty("AllChosen")
    scripted()
    answers = @[scSave, scDiscard]
    check ide.closeProject()
    check ide.project == nil
    check ide.editors.len == 0
    ide.askSave = proc(unitName: string): SaveChoice = scDiscard

suite "project updates are all or nothing":
  var writes = 0
  var failAt: seq[int]          ## the writes (counted from 1) that fail
  var failed = 0

  proc armWrites(at: varargs[int]) =
    writes = 0
    failed = 0
    failAt = @at
    atomicWriteHook = proc(path: string) =
      inc writes
      if writes in failAt:
        inc failed
        raise newException(IOError, "injected failure writing " & path.extractFilename)

  proc disarm() =
    atomicWriteHook = nil

  type State = tuple[files: seq[(string, string)], units: seq[string],
                     tabs: seq[string], active: string]

  proc stateOf(): State =
    for kind, f in walkDir(ide.project.dir):
      if kind == pcFile: result.files.add (f.extractFilename, readFile(f))
    result.files.sort(proc(a, b: (string, string)): int = cmp(a[0], b[0]))
    for u in ide.project.units: result.units.add u.name
    for e in ide.editors: result.tabs.add e.unitName
    result.active = if ide.activeEditor != nil: ide.activeEditor.unitName else: ""

  proc fresh(name: string) =
    disarm()
    ide.askSave = proc(unitName: string): SaveChoice = scDiscard
    discard ide.closeProject()
    doAssert ide.newApplication(root / name, name)

  test "New Form: a failure at any write leaves files, project and tabs as they were":
    fresh("AtomicNew")
    for k in 1 .. 4:
      let before = stateOf()
      errors.setLen 0
      armWrites(k)
      check ide.newForm() == nil
      disarm()
      check failed == 1
      check errors.len == 1
      check "injected failure" in errors[0]
      check "Could not put back" notin errors[0]
      check stateOf() == before
    # no failure: it works (the same four writes)
    armWrites()
    check ide.newForm() != nil
    disarm()
    check writes == 4

  test "New Form: a rollback that fails is reported":
    fresh("AtomicNewRb")
    let before = stateOf()
    errors.setLen 0
    armWrites(4, 5)             # the project file, then putting the main file back
    check ide.newForm() == nil
    disarm()
    check errors.len == 1
    check "Could not put back" in errors[0] and "injected failure" in errors[0]
    check ide.editors.len == before.tabs.len
    check ide.project.units.len == before.units.len

  test "Remove: a failure at the main file or the project file changes nothing":
    fresh("AtomicRemove")
    let kid = ide.newForm()
    check kid != nil
    ide.sync()
    for k in 1 .. 2:
      let before = stateOf()
      errors.setLen 0
      armWrites(k)
      check not ide.removeFromProject(kid.unitName)
      disarm()
      check failed == 1
      check errors.len == 1 and "Cannot remove" in errors[0]
      check stateOf() == before
      check ide.editorOf(kid.unitName) == kid
    check ide.removeFromProject(kid.unitName)

  test "import mode: a failure at any write puts sources, options and tabs back":
    fresh("AtomicImports")
    discard ide.newForm()
    let startMode = ide.project.importAll
    var injected = 0
    for k in 1 .. 8:
      let before = stateOf()
      var o = ide.currentOptions
      o.importAll = not startMode
      errors.setLen 0
      armWrites(k)
      ide.applyOptions(o)
      disarm()
      if failed == 0:
        check k > 2                 # more than one source file and the project
        ide.applyOptions(ide.currentOptions)
        break
      inc injected
      check errors.len >= 1
      check ide.project.importAll == startMode
      check stateOf() == before
    check injected >= 2
    disarm()


discard ide.closeProject()
removeDir root
