## Core lifecycle tests for opening folder-backed workspaces from menus,
## commands, Reopen, startup, and the command line.

import std/[os, strutils, tables, unittest]
import nimvcl
import ide/[actions, fileio, ideconfig, ideform, mainform, project, projlock, session, uniteditor]

if not existsEnv("SDL_VIDEO_DRIVER"): putEnv("SDL_VIDEO_DRIVER", "offscreen")
putEnv("SDL_RENDER_DRIVER", "software")

let root = canonicalPath(getTempDir()) / ("nimrad-folderide-" & $getCurrentProcessId())
removeDir(root)
createDir(root)

let settingsFile = root / "settings.json"
let lockDir = root / "locks"
createDir(lockDir)

Application.init()
let ide = newIdeForm(settingsFile = settingsFile)
ide.projectLockDir = lockDir
ide.lsp.autoStart = false
ide.showWindow(1360, 860)

var
  errors: seq[string]
  saveAnswer = scSave
  askedSave: seq[string]
  lockPrompts: seq[tuple[name: string, pid: int]]
  lockAnswer = false
  convertPrompts = 0

ide.showError = proc(text: string) = errors.add text
ide.askSave = proc(unitName: string): SaveChoice =
  askedSave.add unitName
  saveAnswer
ide.askLocked = proc(projectName: string, pid: int): bool =
  lockPrompts.add (projectName, pid)
  lockAnswer
ide.askConvertForms = proc(forms: seq[string], target: string, atOpen: bool): bool =
  inc convertPrompts
  false

proc snapshotDir(dir: string): Table[string, string] =
  result = initTable[string, string]()
  for path in walkDirRec(dir, yieldFilter = {pcFile, pcDir}):
    let rel = toPosixPath(relativePath(path, dir))
    if dirExists(path):
      result[rel] = "<DIR>"
    else:
      result[rel] = readFile(path)

proc makePlainApp(dir: string, files: openArray[(string, string)]): string =
  createDir(dir)
  for (rel, content) in files:
    let full = dir / rel
    createDir(full.parentDir)
    writeFile(full, content)
  canonicalPath(dir)

proc findFileMenu(ide: IdeForm): MenuItem =
  for i in 0 ..< ide.menu.items.count:
    let item = ide.menu.items[i]
    if item.caption == "&File":
      return item
  nil

suite "open folder action and menu":
  setup:
    errors.setLen 0
    convertPrompts = 0

  test "aOpenFolder metadata, shortcut, menu order, and idle enabled state":
    let act = ide.acts[aOpenFolder]
    check act != nil
    check act.caption == "Open &Folder..."
    check act.shortcut == noShortcut
    check act.imageIndex == ide.acts[aOpenProject].imageIndex
    ide.refreshActions()
    check act.enabled

    let fileMenu = findFileMenu(ide)
    check fileMenu != nil
    var openProjIdx = -1
    var openFolderIdx = -1
    for i in 0 ..< fileMenu.count:
      let item = fileMenu[i]
      if item.action == ide.acts[aOpenProject]: openProjIdx = i
      elif item.action == ide.acts[aOpenFolder]: openFolderIdx = i
    check openProjIdx >= 0
    check openFolderIdx == openProjIdx + 1

  test "aOpenFolder invokes pickFolder hook and opens selected folder":
    let appDir = makePlainApp(root / "picked.app", @[
      ("main.nim", "echo \"hello\"\n")
    ])
    var pickedTitle = ""
    ide.pickFolder = proc(title: string): string =
      pickedTitle = title
      appDir
    check ide.acts[aOpenFolder].execute()
    check pickedTitle == "Open Folder"
    check ide.project != nil
    check ide.project.isFolder()
    check ide.project.projectKeyPath() == appDir
    check ide.project.name == "picked.app"
    check ide.project.mainFile == "main.nim"
    check ide.editors.len == 1
    check ide.activeEditor.unitName == "main.nim"
    check ide.closeProject()

suite "openFolder and openWorkspace lifecycle":
  setup:
    errors.setLen 0
    lockPrompts.setLen 0
    askedSave.setLen 0
    convertPrompts = 0
    saveAnswer = scSave
    lockAnswer = false

  test "opening a folder leaves workspace contents byte-for-byte unchanged":
    let appDir = makePlainApp(root / "unchanged", @[
      ("main.nim", "echo \"hi\"\n"),
      ("nim.cfg", "# user config\n--hints:off\n"),
      ("config.nims", "echo \"nims\"\n"),
      ("legacy.nfm", "object Form1: TForm\nend\n")
    ])
    let before = snapshotDir(appDir)
    check ide.openFolder(appDir)
    check errors.len == 0
    check convertPrompts == 0
    check ide.project.isFolder()
    check ide.project.mainFile == "main.nim"
    check snapshotDir(appDir) == before
    check ide.trySaveProject()
    check ide.trySaveProject(closing = true)
    check ide.closeProject()
    check snapshotDir(appDir) == before

  test "empty folder opens cleanly with no editor":
    let emptyDir = makePlainApp(root / "empty_ws", @[])
    check ide.openFolder(emptyDir)
    check errors.len == 0
    check ide.project.isFolder()
    check not ide.project.hasMainFile()
    check ide.editors.len == 0
    check ide.closeProject()

  test "ambiguous folder without conventional main opens with no editor":
    let libDir = makePlainApp(root / "lib_only", @[
      ("src/alpha.nim", "proc a*() = discard\n"),
      ("src/beta.nim", "proc b*() = discard\n")
    ])
    check ide.openFolder(libDir)
    check ide.project.isFolder()
    check not ide.project.hasMainFile()
    check ide.editors.len == 0
    check ide.closeProject()

  test "nimble folder resolves srcDir/bin target and opens it":
    let nbDir = makePlainApp(root / "nb_app", @[
      ("nb_app.nimble", "srcDir = \"src\"\nbin = @[\"tool\"]\n"),
      ("src/tool.nim", "echo \"tool\"\n"),
      ("src/other.nim", "proc x*() = discard\n")
    ])
    check ide.openFolder(nbDir)
    check ide.project.isFolder()
    check ide.project.mainFile == "src/tool.nim"
    check ide.project.mainFileSource == msNimble
    check ide.editors.len == 1
    check ide.activeEditor.unitName == "src/tool.nim"
    check ide.closeProject()

  test "openFolder always opens directory as folder even when it contains a .nimproj":
    let projDir = root / "dual_ws"
    check ide.newApplication(projDir, "DualApp")
    let projFile = ide.project.filePath
    check fileExists(projFile)
    check ide.closeProject()

    let canonDir = canonicalPath(projDir)
    check ide.openFolder(canonDir)
    check ide.project.isFolder()
    check ide.project.filePath == ""
    check ide.project.projectKeyPath() == canonDir
    check ide.project.name == "dual_ws"
    check ide.closeProject()

    # openWorkspace dispatches file to openProject and directory to openFolder
    check ide.openWorkspace(projFile)
    check not ide.project.isFolder()
    check ide.project.filePath == projFile
    check ide.openWorkspace(canonDir)
    check ide.project.isFolder()
    check ide.project.projectKeyPath() == canonDir
    check ide.closeProject()

  test "trySaveProject is a no-op and saveProjectAs is disabled on folders":
    let appDir = makePlainApp(root / "save_guards", @[
      ("main.nim", "echo 1\n")
    ])
    check ide.openFolder(appDir)
    ide.refreshActions()
    check not ide.acts[aSaveProjectAs].enabled
    check ide.trySaveProject()
    check not ide.saveProjectAs("Renamed")
    check errors.len == 1
    check "not available for folder" in errors[0]
    check ide.project.name == "save_guards"
    check ide.closeProject()

  test "restores FolderState before profile state and handles stale mainFile override":
    let appDir = makePlainApp(root / "prefs_ws", @[
      ("main.nim", "echo \"main\"\n"),
      ("src/alt.nim", "echo \"alt\"\n")
    ])
    let customProf = BuildProfile(
      id: "custom_opt",
      name: "Custom Opt",
      outputDir: "build/custom_opt",
      nimcacheDir: "build/custom_opt/nimcache"
    )
    ide.settings.rememberFolderState(FolderState(
      root: appDir,
      mainFile: "src/deleted.nim",
      buildProfiles: @[defaultDebugProfile(), defaultReleaseProfile(), customProf],
      runArgs: @["--flag", "val"]
    ))
    ide.settings.rememberProfileState((appDir, "custom_opt", "", "", "", @[]))
    ide.saveSettings()

    check ide.openFolder(appDir)
    check ide.project.isFolder()
    check ide.project.activeProfile == "custom_opt"
    check ide.project.runArgs == @["--flag", "val"]
    check ide.project.mainFile == "main.nim"
    check ide.settings.folderStateOf(appDir).mainFile == ""
    check loadSettings(settingsFile).folderStateOf(appDir).mainFile == ""
    var sawWarning = false
    for i in 0 ..< ide.messages.list.items.count:
      if "src/deleted.nim" in ide.messages.list.items[i].caption:
        sawWarning = true
    check sawWarning
    check "src/deleted.nim" in ide.status.panels[ord spMessage].text
    check ide.closeProject()

  test "restores previous session tabs before falling back to main file":
    let appDir = makePlainApp(root / "session_ws", @[
      ("main.nim", "echo \"main\"\n"),
      ("src/helper.nim", "proc h*() = discard\n")
    ])
    check ide.openFolder(appDir)
    check ide.activeEditor.unitName == "main.nim"
    check ide.closeAllEditors()
    check ide.openUnit("src/helper.nim") != nil
    check ide.closeProject()

    check ide.settings.sessionOf(appDir).units == @["src/helper.nim"]
    check ide.settings.sessionOf(appDir).active == "src/helper.nim"

    check ide.openFolder(appDir)
    check ide.editors.len == 1
    check ide.activeEditor.unitName == "src/helper.nim"
    check ide.closeProject()

  test "lock conflict and cancel preserve current project and distinct lock identity":
    let projDir = root / "lock_host"
    check ide.newApplication(projDir, "LockHost")
    let projFile = ide.project.filePath
    let canonDir = canonicalPath(projDir)

    # Hold a separate lock on the folder identity (simulating another IDE window)
    var otherLock: ProjectLock
    check tryAcquire(canonDir, otherLock, lockDir)
    try:
      lockAnswer = false
      check not ide.openFolder(canonDir)
      check lockPrompts.len == 1
      check lockPrompts[0].name == "lock_host"
      check not ide.project.isFolder()
      check ide.project.filePath == projFile

      # Declining save while switching cancels openFolder without dropping current project
      lockAnswer = true
      let ed = ide.activeEditor
      ed.showCode()
      ide.activeControl = ed.code
      ide.typeText "\n# unsaved edit\n"
      check ed.modified
      saveAnswer = scCancel
      check not ide.openFolder(canonDir)
      check askedSave.len == 1
      check not ide.project.isFolder()
      check ide.project.filePath == projFile

      # Discarding allows switching to the folder even though the .nimproj inside has its own lock
      saveAnswer = scDiscard
      check ide.openFolder(canonDir)
      check ide.project.isFolder()
      check ide.project.projectKeyPath() == canonDir
      check ide.closeProject()
    finally:
      otherLock.release()

suite "CLI, Reopen menu, and startup with folders":
  setup:
    errors.setLen 0

  test "projectArg and commandLineProblems accept directories and dot":
    let dirArg = makePlainApp(root / "cli.proj", @[("main.nim", "echo 1\n")])
    check projectArg(@[dirArg]) == dirArg
    check projectArg(@["."]) == "."
    check projectArg(@["--project", dirArg]) == dirArg
    check projectArg(@["--project=" & dirArg]) == dirArg
    check projectArg(@[dirArg, "--project", "other.nimproj"]) == "other.nimproj"
    check projectArg(@["a.nimproj", "--project", dirArg]) == dirArg
    check projectArg(@["nonexistent_notes.txt"]) == ""

    check commandLineProblems(@[dirArg]).len == 0
    check commandLineProblems(@["."]).len == 0
    check commandLineProblems(@["--project", dirArg]).len == 0
    check commandLineProblems(@["--project=" & dirArg]).len == 0
    check commandLineProblems(@["--bogus", "missing.txt"]).len == 2

  test "rebuildRecentMenu preserves dots in folder names and dispatches via openWorkspace":
    let dotDir = makePlainApp(root / "my.v1.2.app", @[("main.nim", "echo \"dot\"\n")])
    let projDir = root / "manifest_ws"
    check ide.newApplication(projDir, "ManApp")
    let projFile = ide.project.filePath
    check ide.closeProject()

    ide.settings.recentProjects = @[dotDir, projFile]
    ide.rebuildRecentMenu()
    check ide.recentMenu.count == 2
    check "my.v1.2.app/" in ide.recentMenu[0].caption
    check "ManApp" in ide.recentMenu[1].caption
    check not ide.recentMenu[1].caption.contains("ManApp/")

    ide.recentMenu[0].click()
    check ide.project != nil
    check ide.project.isFolder()
    check ide.project.projectKeyPath() == dotDir
    ide.recentMenu[1].click()
    check ide.project != nil
    check not ide.project.isFolder()
    check ide.project.filePath == projFile
    check ide.closeProject()

  test "startup opens folder argument and reopens recent folder":
    let folderDir = makePlainApp(root / "start_ws", @[("main.nim", "echo \"start\"\n")])
    ide.settings.recentProjects = @[]
    ide.startup(defaultDir = root / "fallback_unused", project = folderDir)
    check ide.project != nil
    check ide.project.isFolder()
    check ide.project.projectKeyPath() == folderDir
    check not dirExists(root / "fallback_unused")
    check ide.closeProject()

    # Reopen from recentProjects while pruning genuinely missing entries
    let missingDir = root / "definitely_missing_ws"
    ide.settings.recentProjects = @[missingDir, folderDir]
    ide.saveSettings()
    ide.startup(defaultDir = root / "fallback_unused2")
    check ide.project != nil
    check ide.project.isFolder()
    check ide.project.projectKeyPath() == folderDir
    check missingDir notin ide.settings.recentProjects
    check missingDir notin loadSettings(settingsFile).recentProjects
    check ide.closeProject()

  test "startup retains inaccessible recent folder and falls back to Project1":
    let missingDir = root / "gone_before_fallback"
    var recents = @[missingDir]
    when defined(posix):
      let restrictedParent = root / "no_exec_parent"
      let restrictedFolder = restrictedParent / "secret_ws"
      createDir(restrictedFolder)
      setFilePermissions(restrictedParent, {})
      try:
        # Only assert permission retention when not running as root.
        let nonRoot = not dirExists(restrictedFolder)
        if nonRoot:
          recents.add restrictedFolder
        ide.settings.recentProjects = recents
        ide.saveSettings()
        ide.startup(defaultDir = root / "fallback_ws")
        check ide.project != nil
        check not ide.project.isFolder()
        check ide.project.name == "Project1"
        check missingDir notin ide.settings.recentProjects
        if nonRoot:
          check restrictedFolder in ide.settings.recentProjects
          check restrictedFolder in loadSettings(settingsFile).recentProjects
        check ide.closeProject()
      finally:
        setFilePermissions(restrictedParent, {fpUserRead, fpUserWrite, fpUserExec})
    else:
      ide.settings.recentProjects = recents
      ide.saveSettings()
      ide.startup(defaultDir = root / "fallback_ws")
      check ide.project != nil
      check ide.project.name == "Project1"
      check missingDir notin ide.settings.recentProjects
      check ide.closeProject()

removeDir(root)
