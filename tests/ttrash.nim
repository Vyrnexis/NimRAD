## R4: Move Unit to Trash preserves dirty edits via askSave/trySave, keeps
## edits recoverable if project write or second Trash move fails, and reports
## remaining files accurately.
import std/[unittest, os, strutils]
import nimvcl
import ide/[mainform, project, session, uniteditor, fileio]

if not existsEnv("SDL_VIDEO_DRIVER"): putEnv("SDL_VIDEO_DRIVER", "offscreen")
putEnv("SDL_RENDER_DRIVER", "software")

let root = expandFilename(getTempDir()) / ("nimrad-trash-" & $getCurrentProcessId())
removeDir root
createDir root
let lockDir = root / "locks"
createDir lockDir
let simTrash = root / "Trash"
createDir simTrash

Application.init()
let ide = newIdeForm(settingsFile = root / "settings.json", diskCheckDelay = 3600)
ide.projectLockDir = lockDir
ide.showWindow(1000, 700)

var
  errors: seq[string]
  trashAsks: seq[tuple[unit: string, files: seq[string]]]
  saveAsks: seq[string]
  overwriteAsks: seq[string]
  trashed: seq[string]
  saveAnswer = scCancel
  overwriteAnswer = false
  failOnMoveIndex = 0        # 1-based call index to fail on, 0 = never fail
  moveCallCount = 0

ide.showError = proc(text: string) = errors.add text
ide.askTrash = proc(unitName: string, files: seq[string]): bool =
  trashAsks.add (unitName, files)
  true
ide.askSave = proc(unitName: string): SaveChoice =
  saveAsks.add unitName
  saveAnswer
ide.askMissing = proc(unitName: string, files: seq[string]): MissingChoice = mcCancel
ide.askOverwrite = proc(text: string): bool =
  overwriteAsks.add text
  overwriteAnswer
ide.trashPath = proc(path: string) =
  inc moveCallCount
  trashed.add path
  if failOnMoveIndex > 0 and moveCallCount == failOnMoveIndex:
    raise newException(OSError, "simulated second move failure")
  let dst = simTrash / extractFilename(path)
  if fileExists(dst): removeFile(dst)
  moveFile(path, dst)

proc resetHooks(save = scCancel, overwrite = false, failMove = 0) =
  errors.setLen 0
  trashAsks.setLen 0
  saveAsks.setLen 0
  overwriteAsks.setLen 0
  trashed.setLen 0
  saveAnswer = save
  overwriteAnswer = overwrite
  failOnMoveIndex = failMove
  moveCallCount = 0

proc newFixture(name: string): tuple[ed: UnitEditor, unitName, nimPath, nfmPath: string] =
  removeDir simTrash
  createDir simTrash
  doAssert ide.newApplication(root / name, name)
  let ed = ide.newForm()
  doAssert ed != nil
  let u = ide.project.units[ide.project.findUnit(ed.unitName)]
  (ed, ed.unitName, ide.project.nimPathOf(u), ide.project.nfmPathOf(u))

proc setFormText(ed: UnitEditor, oldStr, newStr: string) =
  check ed.viewFormAsText()
  let t = ed.formText.text
  check oldStr in t
  ed.formText.text = t.replace(oldStr, newStr)
  ed.formText.modified = true

suite "R4 move unit to trash":
  test "clean unit moves to trash without prompting askSave":
    let (ed, uName, nimPath, nfmPath) = newFixture("CleanProj")
    check not ed.modified

    resetHooks(save = scCancel)
    check ide.deleteUnitToTrash(uName)
    check trashAsks.len == 1
    check saveAsks.len == 0
    check errors.len == 0
    check ide.editorOf(uName) == nil
    check ide.project.findUnit(uName) < 0
    check not fileExists(nimPath)
    check not fileExists(nfmPath)
    check fileExists(simTrash / extractFilename(nimPath))
    check fileExists(simTrash / extractFilename(nfmPath))
    check ide.closeProject()

  test "cancel on askSave preserves dirty code and pending form text":
    let (ed, uName, nimPath, nfmPath) = newFixture("CancelProj")
    let origNim = readFile(nimPath)
    let origNfm = readFile(nfmPath)

    # 1. Modified code -> scCancel
    ed.code.insertAt((0, 0), "# unsaved code edit\n")
    check ed.modified
    resetHooks(save = scCancel)
    check not ide.deleteUnitToTrash(uName)
    check trashAsks.len == 1
    check saveAsks == @[uName]
    check trashed.len == 0
    check ide.editorOf(uName) == ed
    check ed.modified
    check "# unsaved code edit" in ed.code.text
    check ide.project.findUnit(uName) >= 0
    check readFile(nimPath) == origNim
    check readFile(nfmPath) == origNfm

    # 2. Pending form text (Alt+F12) only -> scCancel
    let ed2 = ide.newForm()
    check ed2 != nil
    let u2Name = ed2.unitName
    let u2 = ide.project.units[ide.project.findUnit(u2Name)]
    let u2Nim = ide.project.nimPathOf(u2)
    let u2Nfm = ide.project.nfmPathOf(u2)
    let origU2Nfm = readFile(u2Nfm)
    ed2.setFormText("(caption \"Form3\")", "(caption \"PendingCancel\")")
    check ed2.textPending
    check ed2.modified

    resetHooks(save = scCancel)
    check not ide.deleteUnitToTrash(u2Name)
    check saveAsks == @[u2Name]
    check trashed.len == 0
    check ide.editorOf(u2Name) == ed2
    check ed2.textPending
    check "PendingCancel" in ed2.formText.text
    check ide.project.findUnit(u2Name) >= 0
    check fileExists(u2Nim)
    check readFile(u2Nfm) == origU2Nfm
    ed2.formText.modified = false
    ed.code.modified = false
    check ide.closeProject()

  test "Save and Move uses checked trySave and trashes edited code and pending form text":
    let (ed, uName, nimPath, nfmPath) = newFixture("SaveMoveProj")

    ed.code.insertAt((0, 0), "# saved before trash\n")
    ed.setFormText("(caption \"Form2\")", "(caption \"SavedPendingForm\")")
    check ed.modified

    # First check: external disk conflict declined via askOverwrite aborts safely
    let diskNimBefore = readFile(nimPath)
    writeFile(nimPath, diskNimBefore & "\n# external edit\n")
    resetHooks(save = scSave, overwrite = false)
    check not ide.deleteUnitToTrash(uName)
    check overwriteAsks.len == 1
    check trashed.len == 0
    check ide.editorOf(uName) == ed
    check ed.modified
    check ide.project.findUnit(uName) >= 0
    check "# external edit" in readFile(nimPath)

    # Second check: allow overwrite -> trySave writes both edits, then moves to Trash
    resetHooks(save = scSave, overwrite = true)
    check ide.deleteUnitToTrash(uName)
    check overwriteAsks.len == 1
    check errors.len == 0
    check ide.editorOf(uName) == nil
    check ide.project.findUnit(uName) < 0
    check not fileExists(nimPath)
    check not fileExists(nfmPath)
    let trashedNim = simTrash / extractFilename(nimPath)
    let trashedNfm = simTrash / extractFilename(nfmPath)
    check fileExists(trashedNim)
    check fileExists(trashedNfm)
    check "# saved before trash" in readFile(trashedNim)
    check "SavedPendingForm" in readFile(trashedNfm)
    let reloaded = loadProject(ide.project.filePath)
    check reloaded.findUnit(uName) < 0
    check ide.closeProject()

  test "Discard and Move closes dirty unit and moves disk versions to Trash":
    let (ed, uName, nimPath, nfmPath) = newFixture("DiscardMoveProj")
    let origNim = readFile(nimPath)
    let origNfm = readFile(nfmPath)

    ed.code.insertAt((0, 0), "# discarded edit\n")
    ed.setFormText("(caption \"Form2\")", "(caption \"DiscardedForm\")")

    resetHooks(save = scDiscard)
    check ide.deleteUnitToTrash(uName)
    check saveAsks == @[uName]
    check errors.len == 0
    check ide.editorOf(uName) == nil
    check ide.project.findUnit(uName) < 0
    check not fileExists(nimPath)
    check not fileExists(nfmPath)
    check readFile(simTrash / extractFilename(nimPath)) == origNim
    check readFile(simTrash / extractFilename(nfmPath)) == origNfm
    check ide.closeProject()

  test "failed project write preserves dirty code, pending form text, and rolls back main file":
    let (ed, uName, nimPath, nfmPath) = newFixture("FailProjWrite")
    let projPath = ide.project.filePath
    let origProj = readFile(projPath)
    let origMain = readFile(ide.project.mainPath)

    ed.code.insertAt((0, 0), "# keep on proj fail\n")
    ed.setFormText("(caption \"Form2\")", "(caption \"KeepOnProjFail\")")

    # writeFileAtomic(projPath, ...) fails
    atomicWriteHook = proc(path: string) =
      if path == projPath: raise newException(IOError, "cannot write " & path)
    defer: atomicWriteHook = nil

    resetHooks(save = scDiscard)
    check not ide.deleteUnitToTrash(uName)
    check errors.len == 1
    check trashed.len == 0
    check ide.editorOf(uName) == ed
    check ed.modified
    check "# keep on proj fail" in ed.code.text
    check ed.textPending
    check "KeepOnProjFail" in ed.formText.text
    check ide.project.findUnit(uName) >= 0
    check readFile(projPath) == origProj
    check readFile(ide.project.mainPath) == origMain
    check fileExists(nimPath)
    check fileExists(nfmPath)

    ed.code.modified = false
    ed.formText.modified = false
    check ide.closeProject()

  test "failed second Trash move with Discard preserves unsaved code and pending form text and reports remaining file":
    let (ed, uName, nimPath, nfmPath) = newFixture("FailSecondDiscard")

    ed.code.insertAt((0, 0), "# recoverable code\n")
    ed.setFormText("(caption \"Form2\")", "(caption \"RecoverableForm\")")

    resetHooks(save = scDiscard, failMove = 2)
    check not ide.deleteUnitToTrash(uName)
    check saveAsks == @[uName]
    check trashed == @[nimPath, nfmPath]
    check errors.len == 1
    check "simulated second move failure" in errors[0]
    check extractFilename(nfmPath) in errors[0]
    check "remaining files: " & extractFilename(nfmPath) in errors[0]

    # First file moved to Trash; second file remains on disk
    check not fileExists(nimPath)
    check fileExists(simTrash / extractFilename(nimPath))
    check fileExists(nfmPath)

    # Open tab and unsaved edits remain intact and recoverable via trySave
    check ide.editorOf(uName) == ed
    check ed.modified
    check "# recoverable code" in ed.code.text
    check ed.textPending
    check "RecoverableForm" in ed.formText.text
    check not ide.trySave(ed)                     # the file left for the Trash is not recreated silently
    check not fileExists(nimPath)
    ide.askMissing = proc(unitName: string, files: seq[string]): MissingChoice = mcRecreate
    check ide.trySave(ed)
    check fileExists(nimPath)
    check "# recoverable code" in readFile(nimPath)
    check "RecoverableForm" in readFile(nfmPath)
    check ide.closeProject()

  test "failed second Trash move with Save preserves saved edits in Trash, remaining file, and open tab":
    let (ed, uName, nimPath, nfmPath) = newFixture("FailSecondSave")

    ed.code.insertAt((0, 0), "# saved code before partial trash\n")
    ed.setFormText("(caption \"Form2\")", "(caption \"SavedFormBeforeFail\")")

    resetHooks(save = scSave, failMove = 2)
    check not ide.deleteUnitToTrash(uName)
    check saveAsks == @[uName]
    check trashed == @[nimPath, nfmPath]
    check errors.len == 1
    check "remaining files: " & extractFilename(nfmPath) in errors[0]

    # First file in Trash has the saved code; second file on disk has the saved form
    check not fileExists(nimPath)
    check fileExists(simTrash / extractFilename(nimPath))
    check "# saved code before partial trash" in readFile(simTrash / extractFilename(nimPath))
    check fileExists(nfmPath)
    check "SavedFormBeforeFail" in readFile(nfmPath)

    # Tab remains open with saved contents in memory
    check ide.editorOf(uName) == ed
    check "# saved code before partial trash" in ed.code.text
    check ide.closeProject()

suite "file identity of units":
  test "Add to Project refuses the program file, however it is named":
    doAssert ide.newApplication(root / "IdentProj", "IdentProj")
    let p = ide.project
    p.mainFile = "start.nim"
    writeFile(p.dir / "start.nim", "echo 1\n")
    resetHooks()
    check not ide.addToProject(p.dir / "start.nim")
    check errors.len == 1 and "program file" in errors[0]
    check p.findUnit("start") < 0
    when defined(posix):
      createSymlink(p.dir / "start.nim", p.dir / "alias.nim")
      resetHooks()
      check not ide.addToProject(p.dir / "alias.nim")     # one file under another name
      check p.findUnit("alias") < 0
    writeFile(p.dir / "helper.nim", "proc h*(): int = 1\n")
    check ide.addToProject(p.dir / "helper.nim")
    when defined(posix):
      createSymlink(p.dir / "helper.nim", p.dir / "twin.nim")
      resetHooks()
      check not ide.addToProject(p.dir / "twin.nim")
      check errors.len == 1 and "unit helper" in errors[0]
      check p.findUnit("twin") < 0

  test "a project file that lists the program file or a file twice does not load":
    let p = ide.project
    check p.fileClash("start.nim") == "the program file"
    p.units.add ProjectUnit(name: "sneaky", nimPath: "start.nim")
    p.save()
    expect ProjectError: discard loadProject(p.filePath)
    p.units.setLen p.units.len - 1
    p.units.add ProjectUnit(name: "dup", nimPath: "helper.nim")
    p.save()
    expect ProjectError: discard loadProject(p.filePath)
    p.units.setLen p.units.len - 1

  test "Delete Unit never trashes the program file, the project file or a shared file":
    let p = ide.project
    p.units.add ProjectUnit(name: "sneaky", nimPath: "start.nim")
    resetHooks()
    check not ide.deleteUnitToTrash("sneaky")
    check trashAsks.len == 0 and trashed.len == 0
    check errors.len == 1 and "program file" in errors[0]
    check fileExists(p.dir / "start.nim") and p.findUnit("sneaky") >= 0
    p.units[^1] = ProjectUnit(name: "sneaky", nimPath: "IdentProj.nimproj")
    resetHooks()
    check not ide.deleteUnitToTrash("sneaky")
    check trashed.len == 0 and errors.len == 1 and "project file" in errors[0]
    p.units[^1] = ProjectUnit(name: "sneaky", nimPath: "helper.nim")
    resetHooks()
    check not ide.deleteUnitToTrash("sneaky")
    check trashed.len == 0 and errors.len == 1 and "unit helper" in errors[0]
    check fileExists(p.dir / "helper.nim")
    p.units.setLen p.units.len - 1
    check ide.closeProject()

suite "R2 linked frame removal guard":
  test "closed host, unsaved insertion, and final removal after deleting last instance":
    doAssert ide.newApplication(root / "FrameGuardProj", "FrameGuardProj")
    let p = ide.project
    let formEd = ide.activeEditor
    let frameEd = ide.newFrameUnit()
    check frameEd != nil and frameEd.unitName == "unit2"
    ide.saveEditor(frameEd)
    check ide.closeEditor(frameEd, promptSave = false)

    # 1. Insert frame into unit1, save, and close unit1 (closed host test)
    check ide.openUnit("unit1") == formEd
    check ide.insertFrame("unit2")
    ide.saveEditor(formEd)
    check ide.closeEditor(formEd, promptSave = false)

    resetHooks()
    check not ide.deleteUnitToTrash("unit2")
    check trashAsks.len == 0 and trashed.len == 0
    check errors.len == 1 and "unit1" in errors[0]
    check p.findUnit("unit2") >= 0
    resetHooks()
    check not ide.removeFromProject("unit2")
    check errors.len == 1 and "unit1" in errors[0]
    check p.findUnit("unit2") >= 0
    expect ProjectError: p.removeUnit("unit2")

    # 2. Unsaved insertion into a second open host unit3
    let host2Ed = ide.newForm()
    check host2Ed != nil and host2Ed.unitName == "unit3"
    check ide.insertFrame("unit2")
    check host2Ed.designModified
    # Remove the instance from unit1 and save so ONLY unsaved unit3 holds it
    let reopened1 = ide.openUnit("unit1")
    check reopened1 != nil
    let f1 = block:
      var found: Control = nil
      for (comp, _) in reopened1.componentTree:
        if comp of Frame and Frame(comp).isLinked:
          found = Control(comp)
          break
      found
    check f1 != nil
    reopened1.designer.select(f1)
    check reopened1.deleteSelection()
    # Discarding the open draft would restore the saved link.
    resetHooks()
    check not ide.deleteUnitToTrash("unit2")
    check errors.len == 1 and "unit1" in errors[0]
    check trashAsks.len == 0 and trashed.len == 0
    ide.saveEditor(reopened1)

    resetHooks()
    check not ide.deleteUnitToTrash("unit2")
    check trashAsks.len == 0 and trashed.len == 0
    check errors.len == 1 and "unit3" in errors[0] and "unit1" notin errors[0]
    check p.findUnit("unit2") >= 0

    # 3. Delete the last instance from unit3 and succeed in removing unit2
    check ide.openUnit("unit3") == host2Ed
    let f2 = block:
      var found: Control = nil
      for (comp, _) in host2Ed.componentTree:
        if comp of Frame and Frame(comp).isLinked:
          found = Control(comp)
          break
      found
    check f2 != nil
    host2Ed.designer.select(f2)
    check host2Ed.deleteSelection()
    ide.saveEditor(host2Ed)

    resetHooks()
    check ide.deleteUnitToTrash("unit2")
    check errors.len == 0
    check p.findUnit("unit2") < 0
    check ide.closeProject()

when defined(posix):
  import std/posix

suite "adding is one step":
  test "a main file that cannot be written leaves the unit unregistered everywhere":
    when defined(posix):
      if getuid() == 0:
        skip()
      else:
        doAssert ide.newApplication(root / "TxProj", "TxProj")
        let p = ide.project
        # the program file lives in a folder that cannot be written; the project file can
        createDir p.dir / "sub"
        let main = p.dir / "sub" / "TxProj.nim"
        moveFile(p.dir / "TxProj.nim", main)
        p.mainFile = "sub/TxProj.nim"
        p.save()
        let projectBefore = readFile(p.filePath)
        let mainBefore = readFile(main)
        writeFile(p.dir / "helper.nim", "proc h*(): int = 1\n")
        check chmod((p.dir / "sub").cstring, 0o555.Mode) == 0
        resetHooks()
        check not ide.addToProject(p.dir / "helper.nim")
        check errors.len == 1 and "Cannot add" in errors[0]
        check p.findUnit("helper") < 0                   # not left in memory
        check readFile(p.filePath) == projectBefore      # nor in the project file
        check readFile(main) == mainBefore
        check chmod((p.dir / "sub").cstring, 0o755.Mode) == 0
        resetHooks()
        check ide.addToProject(p.dir / "helper.nim")     # a retry is not a duplicate
        check errors.len == 0 and p.findUnit("helper") >= 0
        check "import" in readFile(main) and "helper" in readFile(main)
        check ide.closeProject()
    else:
      skip()

discard ide.closeProject()
removeDir root
