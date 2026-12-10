## Project lifecycle locking (`projlock`) and OS file manager reveal (`osshell`)
## wired into `IdeForm`, `projectcommands`, `ideeditors`, `actions` and `ideui`.
import std/[unittest, os, strutils]
import nimvcl
import ide/[mainform, project, projlock, osshell, projecttree, actions, session]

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

ide.showError = proc(text: string) = errors.add text
ide.askSave = proc(unitName: string): SaveChoice = scDiscard
ide.askLocked = proc(projectName: string, pid: int): bool =
  lockAsks.add (projectName, pid)
  allowLocked
ide.revealPath = proc(path: string): RevealResult =
  revealed.add path
  revealRes

let projA = root / "ProjA"
let projB = root / "ProjB"
let projAFile = projA / "ProjA.nimproj"
let projBFile = projB / "ProjB.nimproj"

let extDir = root / "external"
createDir extDir
let extFile = extDir / "libmod.nim"
writeFile(extFile, "## external file\nproc hello*() = discard\n")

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

discard ide.closeProject()
removeDir root
