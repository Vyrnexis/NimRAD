## Core lifecycle tests for opening folder-backed workspaces from menus,
## commands, Reopen, startup, and the command line.

import std/[options, os, strutils, tables, unittest]
import nimvcl
import ide/[actions, changebatch, codecmds, fileio, filewatch, findcmds, findinfiles, folderproject, ideconfig, ideeditors, ideform,
            localhistory, lspcmds, mainform, osshell, outlinecmds, project, projectcommands, projecttree,
            projlock, quickopen, recoverycmds, replaceinfiles, session, uniteditor]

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
  askTextQueue: seq[string]
  askTextAnswer = true
  trashPrompts: seq[tuple[unit: string, files: seq[string]]]
  trashAnswer = true
  trashedPaths: seq[string]
  trashError = ""
  revealedPaths: seq[string]
  missingAnswer = mcCancel
  missingPrompts: seq[tuple[unit: string, files: seq[string]]]

ide.showError = proc(text: string) = errors.add text
ide.askOverwrite = proc(text: string): bool = false
ide.askSave = proc(unitName: string): SaveChoice =
  askedSave.add unitName
  saveAnswer
ide.askLocked = proc(projectName: string, pid: int): bool =
  lockPrompts.add (projectName, pid)
  lockAnswer
ide.askConvertForms = proc(forms: seq[string], target: string, atOpen: bool): bool =
  inc convertPrompts
  false
ide.askText = proc(caption, prompt: string, value: var string): bool =
  if not askTextAnswer: return false
  if askTextQueue.len > 0:
    value = askTextQueue[0]
    askTextQueue.delete(0)
  true
ide.askTrash = proc(unitName: string, files: seq[string]): bool =
  trashPrompts.add (unitName, files)
  trashAnswer
ide.trashPath = proc(path: string) =
  if trashError.len > 0:
    raise newException(OSError, trashError)
  trashedPaths.add path
  removeFile(path)
ide.revealPath = proc(path: string): RevealResult =
  revealedPaths.add path
  (true, "")
ide.askMissing = proc(unitName: string, files: seq[string]): MissingChoice =
  missingPrompts.add (unitName, files)
  missingAnswer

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
    check pickedTitle.startsWith("Open Folder")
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
    var choices: seq[string] = @[]
    ide.pickItem = proc(title: string, items: seq[string], selected: int): int =
      choices = items
      return -1
    discard ide.viewUnits()
    ide.pickItem = nil
    check choices.len == ide.project.units.len
    check "main.nim" in choices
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

  test "session brings back text files, not only Nim units":
    let appDir = makePlainApp(root / "session_text_ws", @[
      ("main.nim", "echo 1\n"), ("docs/notes.md", "# notes\n"), ("gone.txt", "x\n")])
    check ide.openFolder(appDir)
    check ide.openWorkspaceFile(appDir / "gone.txt") != nil
    check ide.openWorkspaceFile(appDir / "docs/notes.md") != nil
    check ide.projectTree.selectedPath() == "docs/notes.md"     # the tree follows the tab
    check ide.closeProject()
    removeFile(appDir / "gone.txt")
    check ide.openFolder(appDir)
    check ide.editors.len == 2
    check ide.activeEditor.unitName == "docs/notes.md"
    check ide.closeProject()
    check errors.len == 0

  test "a tree refresh keeps the first visible path where the user has it":
    var files: seq[(string, string)]
    for i in 10 .. 90: files.add ("f" & $i & ".txt", "x")
    let appDir = makePlainApp(root / "scroll_ws", files)
    check ide.openFolder(appDir)
    Application.processMessages()
    let tree = ide.projectTree.tree
    proc topText(): string =
      let n = tree.nodeAt(pointF(tree.viewport.x + 1, tree.viewport.y + 1))
      if n != nil: n.text else: ""
    ide.projectTree.selectPath("f10.txt")
    let target = tree.items.find("f40.txt")
    check target != nil
    tree.scrollTo(0, 0)
    tree.scrollBy(0, float64(tree.nodeRect(target).y - tree.viewport.y))
    check topText() == "f40.txt"
    writeFile(appDir / "a1.txt", "x")        # sorts above the view
    ide.rescanFolder()
    ide.refreshProject()
    check topText() == "f40.txt"
    check ide.projectTree.selectedPath == "f10.txt"
    removeFile(appDir / "f20.txt")
    removeFile(appDir / "f40.txt")
    ide.rescanFolder()
    ide.refreshProject()
    check topText() == "f41.txt"
    check ide.closeProject()

  test "a repository opens with its source folder unfolded and dot folders last":
    let appDir = makePlainApp(root / "reveal_ws", @[
      ("src/one.nim", "echo 1\n"), ("src/two.nim", "echo 2\n"),
      ("zoo/z.txt", "z\n"), (".github/ci.yml", "x\n"), (".gitignore", "x\n"), ("LICENSE", "x\n")])
    check ide.openFolder(appDir)
    check ide.editors.len == 0                   # two candidates, no main file
    var labels: seq[string] = @[]
    for n in ide.projectTree.tree.items.top(0).children: labels.add n.text
    check labels == @["src", "zoo", ".github", "LICENSE", ".gitignore"]
    check ide.projectTree.nodeOf("src/one.nim").parent.expanded
    check ide.closeProject()

  test "opening a single source file brings its project":
    let repo = makePlainApp(root / "single_repo", @[
      ("single_repo.nimble", "srcDir = \"src\"\nbin = @[\"app\"]\n"),
      ("src/app.nim", "echo 1\n"), ("src/deep/util.nim", "discard\n")])
    check ide.openWorkspace(repo / "src/deep/util.nim")
    check ide.project.isFolder() and ide.project.dir == repo
    check ide.project.mainFile == "src/app.nim"
    check ide.activeEditor.unitName == "src/deep/util.nim"
    check not ide.activeEditor.isExternal
    let opened = ide.project
    check ide.openWorkspace(repo / "src/app.nim")
    check ide.project == opened                  # part of the open folder: nothing is reopened
    check ide.openWorkspace(repo / "single_repo.nimble")
    check ide.project == opened

    # no repository around it: the file's own folder
    let loose = makePlainApp(root / "loose", @[("script.nim", "echo 1\n")])
    check ide.openWorkspace(loose / "script.nim")
    check ide.project.dir == loose
    check ide.activeEditor.unitName == "script.nim"

    # a unit of a NimRAD project opens that project, with its designer
    let formDir = root / "single_form"
    discard newApplicationProject(formDir, "SingleForm")
    check ide.openWorkspace(formDir / "unit1.nim")
    check not ide.project.isFolder()
    check ide.activeEditor.isForm
    check ide.closeProject()
    check errors.len == 0

  test "Open passes the picked source file on and home is never indexed for one file":
    let repo = makePlainApp(root / "picked_file", @[("tool.nim", "echo 1\n")])
    ide.pickFile = proc(title: string, filters: seq[(string, string)]): string =
      check "nim" in filters[0][1].split(';')
      repo / "tool.nim"
    check ide.acts[aOpenProject].execute()
    check ide.activeEditor.unitName == "tool.nim"
    check ide.closeProject()
    ide.pickFile = proc(title: string, filters: seq[(string, string)]): string = ""
    check isHomeOrAbove(getHomeDir())
    check isHomeOrAbove(getHomeDir().parentDir)
    check not isHomeOrAbove(repo)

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
    check projectArg(@[currentSourcePath()]) == currentSourcePath()
    check commandLineProblems(@[currentSourcePath()]).len == 0
    check projectArg(@["missing_file.nim"]) == ""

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

suite "editable workspace text files and routing":
  setup:
    errors.setLen 0

  test "openWorkspaceFile opens in-root text files editable with language highlighters":
    let appDir = makePlainApp(root / "text_types", @[
      ("main.nim", "echo \"main\"\n"),
      ("app.nimble", "version = \"0.1.0\"\n"),
      ("script.nims", "echo \"nims\"\n"),
      ("nim.cfg", "--hints:off\n"),
      ("README.md", "# Title\n"),
      ("data.json", "{\"a\": 1}\n"),
      ("page.html", "<html></html>\n"),
      ("style.css", "body { color: red; }\n"),
      ("config.xml", "<cfg/>\n"),
      ("loose.nif", "not a real nimvcl form\n")
    ])
    check ide.openFolder(appDir)
    let cases = [
      ("main.nim", "nim"),
      ("app.nimble", "nim"),
      ("script.nims", "nim"),
      ("nim.cfg", "text"),
      ("README.md", "markdown"),
      ("data.json", "json"),
      ("page.html", "html"),
      ("style.css", "css"),
      ("config.xml", "xml"),
      ("loose.nif", "text")
    ]
    for (rel, wantLang) in cases:
      let ed = ide.openWorkspaceFile(appDir / rel)
      check ed != nil
      check not ed.isExternal
      check not ed.code.readOnly
      check ed.unitName == rel
      check ed.code.language == wantLang
      check ide.project.findUnit(rel) >= 0

    # Non-.nim files keep Undo Branches enabled but gate Nim-only actions and formatting
    let nimbleEd = ide.openWorkspaceFile(appDir / "app.nimble")
    check not nimbleEd.isNimFile
    check not canFormat(nimbleEd)
    ide.refreshActions()
    check not ide.acts[aFormatUnit].enabled
    check not ide.acts[aCodeComplete].enabled
    check not ide.acts[aParamHints].enabled
    check not ide.acts[aGotoDef].enabled
    check not ide.acts[aFindUsages].enabled
    check not ide.acts[aRenameSymbol].enabled
    check not ide.acts[aFileSymbols].enabled
    check not ide.acts[aCodeTemplate].enabled
    check ide.acts[aUndoBranches].enabled
    check not ide.formatEditor(nimbleEd).ok
    check not ide.formatActiveUnit()

    let cfgEd = ide.openWorkspaceFile(appDir / "nim.cfg")
    check not cfgEd.isNimFile
    check not canFormat(cfgEd)
    cfgEd.code.text = "--hints:off\n--verbosity:0\n"
    cfgEd.code.modified = true
    check ide.trySave(cfgEd)
    check readFile(appDir / "nim.cfg") == "--hints:off\n--verbosity:0\n"

    let mainEd = ide.openWorkspaceFile(appDir / "main.nim")
    check mainEd.isNimFile
    check canFormat(mainEd)
    ide.refreshActions()
    check ide.acts[aFormatUnit].enabled
    check ide.acts[aCodeComplete].enabled
    check ide.acts[aGotoDef].enabled
    check ide.acts[aFindUsages].enabled
    check ide.acts[aRenameSymbol].enabled
    check ide.acts[aFileSymbols].enabled
    check mainEd.propHost.imagesDir == appDir / "images"
    check ide.closeProject()

  test "openWorkspaceFile routes recognized paired .nif and treats coincidental .nif as text":
    let pairNif = "(.nif27)\n(form :Form1 Form\n (caption \"Hello\")\n)\n"
    let pairNim = "import nimvcl\nvar f = loadForm(\"Form1.nif\")\n"
    let coincNif = "(.nif27)\n(form :Other Form\n (caption \"Coinc\")\n)\n"
    let coincNim = "echo \"no loadForm here\"\n"
    let appDir = makePlainApp(root / "paired_nif_ws", @[
      ("Form1.nim", pairNim),
      ("Form1.nif", pairNif),
      ("Coinc.nim", coincNim),
      ("Coinc.nif", coincNif)
    ])
    check ide.openFolder(appDir)
    let pairedEd = ide.openWorkspaceFile(appDir / "Form1.nif")
    check pairedEd != nil
    check not pairedEd.isExternal
    check pairedEd.isForm
    check pairedEd.unitName == "Form1.nim"
    check pairedEd.textViewVisible

    let coincEd = ide.openWorkspaceFile(appDir / "Coinc.nif")
    check coincEd != nil
    check not coincEd.isExternal
    check not coincEd.isForm
    check coincEd.unitName == "Coinc.nif"
    check coincEd.code.language == "text"
    check ide.closeProject()

  test "openWorkspaceFile refuses binary and NUL-containing files cleanly":
    let appDir = makePlainApp(root / "bin_ws", @[
      ("main.nim", "echo \"ok\"\n"),
      ("bad.bin", "abc\0def\n"),
      ("sneaky.nim", "echo 1\0echo 2\n")
    ])
    check ide.openFolder(appDir)
    let beforeCount = ide.editors.len
    check ide.openWorkspaceFile(appDir / "bad.bin") == nil
    check "binary" in ide.status.panels[ord spMessage].text.toLowerAscii
    check ide.openWorkspaceFile(appDir / "sneaky.nim") == nil
    check "binary" in ide.status.panels[ord spMessage].text.toLowerAscii
    check ide.editors.len == beforeCount
    check ide.closeProject()

  test "external files and escaping symlinks open read-only and save rejects escaping symlink":
    let outsideDir = makePlainApp(root / "outside_ro", @[
      ("ext.nim", "echo \"ext\"\n"),
      ("secret.nim", "echo \"secret\"\n")
    ])
    let appDir = makePlainApp(root / "link_ws", @[
      ("main.nim", "echo \"main\"\n"),
      ("victim.nim", "echo \"v1\"\n")
    ])
    check ide.openFolder(appDir)

    let extEd = ide.openWorkspaceFile(outsideDir / "ext.nim")
    check extEd != nil
    check extEd.isExternal
    check extEd.code.readOnly

    # jumpTo on in-root file opens editable; on external file opens read-only
    check ide.jumpTo(appDir / "main.nim", 1, 1)
    check not ide.activeEditor.isExternal
    check ide.jumpTo(outsideDir / "ext.nim", 1, 1)
    check ide.activeEditor.isExternal

    when defined(posix):
      let escapeLink = appDir / "escape.nim"
      createSymlink(outsideDir / "secret.nim", escapeLink)
      let escEd = ide.openWorkspaceFile(escapeLink)
      check escEd != nil
      check escEd.isExternal
      check escEd.code.readOnly

      # Replacing an already-open file with a symlink escaping the root blocks saving
      let victimEd = ide.openWorkspaceFile(appDir / "victim.nim")
      check victimEd != nil
      check not victimEd.isExternal
      removeFile(appDir / "victim.nim")
      createSymlink(outsideDir / "secret.nim", appDir / "victim.nim")
      victimEd.code.text = "echo \"pwned\"\n"
      victimEd.code.modified = true
      check not ide.trySave(victimEd)
      check readFile(outsideDir / "secret.nim") == "echo \"secret\"\n"
      victimEd.code.modified = false
    check ide.closeProject()

  test "nested duplicate basenames open in separate editable tabs and save independently":
    let appDir = makePlainApp(root / "dup_names", @[
      ("main.nim", "echo \"main\"\n"),
      ("src/utils.nim", "proc srcUtil*() = discard\n"),
      ("tests/utils.nim", "proc testUtil*() = discard\n")
    ])
    check ide.openFolder(appDir)
    let edA = ide.openWorkspaceFile(appDir / "src/utils.nim")
    let edB = ide.openWorkspaceFile(appDir / "tests/utils.nim")
    check edA != nil and edB != nil
    check edA != edB
    check not edA.isExternal and not edB.isExternal
    check ide.tabCaption(edA) != ide.tabCaption(edB)
    check edA.unitName == "src/utils.nim"
    check edB.unitName == "tests/utils.nim"

    edA.code.text = "proc srcUtil*() = echo 1\n"
    edA.code.modified = true
    edB.code.text = "proc testUtil*() = echo 2\n"
    edB.code.modified = true
    check ide.trySave(edA)
    check ide.trySave(edB)
    check readFile(appDir / "src/utils.nim") == "proc srcUtil*() = echo 1\n"
    check readFile(appDir / "tests/utils.nim") == "proc testUtil*() = echo 2\n"
    check ide.closeProject()

  test "a tab shows the file name, and only as many folders as tell two files apart":
    let appDir = makePlainApp(root / "tab_names", @[
      ("src/gui.nim", "echo 1\n"),
      ("src/a/util.nim", "echo 2\n"),
      ("lib/a/util.nim", "echo 3\n"),
      ("util.nim", "echo 4\n"),
      ("src/a-gui.nim", "echo 5\n")
    ])
    check ide.openFolder(appDir)
    proc captions(): seq[string] =
      for s in ide.sheets: result.add s.caption
    ide.closeAllEditors()
    discard ide.openWorkspaceFile(appDir / "src/gui.nim")
    discard ide.openWorkspaceFile(appDir / "src/a-gui.nim")
    discard ide.openWorkspaceFile(appDir / "src/a/util.nim")
    check captions() == @["gui.nim", "a-gui.nim", "util.nim"]
    let lib = ide.openWorkspaceFile(appDir / "lib/a/util.nim")
    check captions() == @["gui.nim", "a-gui.nim", "src/a/util.nim", "lib/a/util.nim"]
    discard ide.openWorkspaceFile(appDir / "util.nim")
    check captions()[^1] == "tab_names/util.nim"
    let outside = makePlainApp(root / "tab_outside", @[("gui.nim", "echo 6\n")])
    let ext = ide.openWorkspaceFile(outside / "gui.nim")
    check captions()[0] == "src/gui.nim"
    check captions()[^1] == "tab_outside/gui.nim [RO]"

    # the tooltip has the whole path (of the active tab: the strip may be scrolled)
    for x in 0 ..< int(ide.pages.width):
      if ide.pages.tabAt(float32(x), 8) == ide.pages.activePageIndex:
        ide.pages.onMouseMove(ide.pages, {}, float32(x), 8)
        break
    check ide.pages.hint == outside / "gui.nim"
    ide.pages.onMouseLeave(ide.pages)
    check ide.pages.hint == ""

    # names get short again when the other file is closed
    check ide.closeEditor(ext)
    check ide.closeEditor(lib)
    check captions() == @["gui.nim", "a-gui.nim", "a/util.nim", "tab_names/util.nim"]
    check ide.closeProject()

  test "openMain opens resolved main as an ordinary unit without shadow project or duplicate tab":
    let appDir = makePlainApp(root / "main_unit_ws", @[
      ("src/app.nim", "echo \"app\"\n"),
      ("main_unit_ws.nimble", "srcDir = \"src\"\nbin = @[\"app\"]\n")
    ])
    check ide.openFolder(appDir)
    check ide.editors.len == 1
    let initialEd = ide.activeEditor
    check initialEd.unitName == "src/app.nim"
    check initialEd.project == ide.project
    check not ide.isMainEditor(initialEd)

    let againEd = ide.openMain()
    check againEd == initialEd
    check ide.editors.len == 1
    check not ide.isMainEditor(againEd)
    check ide.closeProject()

    let emptyDir = makePlainApp(root / "no_main_ws", @[])
    check ide.openFolder(emptyDir)
    check ide.openMain() == nil
    check "No Nim main file" in ide.status.panels[ord spMessage].text
    check ide.closeProject()

suite "hierarchical project tree for folders":
  setup:
    errors.setLen 0
    revealedPaths.setLen 0

  test "populates directories before files sorted case-insensitively with stable ties and [main] label":
    let appDir = makePlainApp(root / "tree_sort_ws", @[
      ("main.nim", "echo \"main\"\n"),
      ("zeta.nim", "echo \"z\"\n"),
      ("Alpha.nim", "echo \"A\"\n"),
      ("alpha.nim", "echo \"a\"\n"),
      ("b_dir/nested.nim", "echo \"nested\"\n"),
      ("A_dir/sub/deep.nim", "echo \"deep\"\n"),
      ("README.md", "# hi\n")
    ])
    check ide.openFolder(appDir)
    let treeRoot = ide.projectTree.tree.items.top(0)
    check treeRoot != nil
    check treeRoot.text == "tree_sort_ws"

    var topLabels: seq[string] = @[]
    for ch in treeRoot.children:
      topLabels.add ch.text
    # on a case-insensitive disk `Alpha.nim` and `alpha.nim` are one file
    let lower = if sameFile(appDir / "Alpha.nim", appDir / "alpha.nim"): @[] else: @["alpha.nim"]
    check topLabels == @["A_dir", "b_dir", "Alpha.nim"] & lower & @["main.nim [main]", "README.md", "zeta.nim"]

    # Node metadata stays clean (no [main] suffix in relativePath or unitName)
    let mainNode = ide.projectTree.nodeOf("main.nim")
    check mainNode != nil
    check mainNode.text == "main.nim [main]"
    ide.projectTree.selectPath("main.nim")
    let mainInfo = ide.projectTree.selectedNode()
    check mainInfo.isSome
    check mainInfo.get().kind == pnFile
    check mainInfo.get().relativePath == "main.nim"
    check mainInfo.get().unitName == "main.nim"

    # Nested selection resolves recursively
    ide.projectTree.selectUnit("A_dir/sub/deep.nim")
    check ide.projectTree.selectedPath() == "A_dir/sub/deep.nim"
    check ide.projectTree.selectedUnit() == "A_dir/sub/deep.nim"

    # Enter toggles directory expansion and opens files via onOpenFile
    let bDirNode = treeRoot.children[1]
    ide.projectTree.tree.selected = bDirNode
    let wasExp = bDirNode.expanded
    var key = keyEnter
    ide.projectTree.tree.onKeyDown(ide.projectTree.tree, key, {})
    check bDirNode.expanded == (not wasExp)
    key = keyEnter
    ide.projectTree.tree.onKeyDown(ide.projectTree.tree, key, {})
    check bDirNode.expanded == wasExp

    # Selecting nested file and pressing Enter opens it editable
    ide.projectTree.selectPath("b_dir/nested.nim")
    key = keyEnter
    ide.projectTree.tree.onKeyDown(ide.projectTree.tree, key, {})
    check ide.activeEditor != nil
    check ide.activeEditor.unitName == "b_dir/nested.nim"
    check not ide.activeEditor.isExternal
    check ide.closeProject()

  test "preserves expanded directories and nested selection across refresh":
    let appDir = makePlainApp(root / "tree_preserve_ws", @[
      ("main.nim", "echo 1\n"),
      ("src/mod1.nim", "echo 1\n"),
      ("src/sub/deep.nim", "echo 2\n"),
      ("other/item.txt", "hello\n")
    ])
    check ide.openFolder(appDir)
    ide.projectTree.selectPath("src/sub/deep.nim")
    # Expand other/ explicitly too
    let otherNode = ide.projectTree.tree.items.top(0).children[0]
    otherNode.expand()
    check otherNode.expanded

    # Add a new file on disk and refresh workspace
    writeFile(appDir / "src/new_added.nim", "echo 3\n")
    check ide.refreshFolderWorkspace()

    check ide.projectTree.selectedPath() == "src/sub/deep.nim"
    let refreshedRoot = ide.projectTree.tree.items.top(0)
    var foundOtherExpanded = false
    var foundSrcExpanded = false
    for ch in refreshedRoot.children:
      if ch.text == "other": foundOtherExpanded = ch.expanded
      if ch.text == "src": foundSrcExpanded = ch.expanded
    check foundOtherExpanded
    check foundSrcExpanded
    check ide.projectTree.nodeOf("src/new_added.nim") != nil
    check ide.closeProject()

suite "folder file operations":
  setup:
    errors.setLen 0
    askedSave.setLen 0
    saveAnswer = scSave
    askTextQueue.setLen 0
    askTextAnswer = true
    trashPrompts.setLen 0
    trashAnswer = true
    trashedPaths.setLen 0
    trashError = ""
    revealedPaths.setLen 0

  test "newFolderFile creates in selected dir, selected file parent, and root, and rejects traversal/overwrite":
    let appDir = makePlainApp(root / "ops_new_ws", @[
      ("main.nim", "echo \"main\"\n"),
      ("src/a.nim", "echo \"a\"\n")
    ])
    check ide.openFolder(appDir)

    # Selected directory -> creates inside src/
    ide.projectTree.selectPath("src")
    let ed1 = ide.newFolderFile(name = "created_in_dir.nim")
    check ed1 != nil
    check ed1.unitName == "src/created_in_dir.nim"
    check fileExists(appDir / "src/created_in_dir.nim")
    check readFile(appDir / "src/created_in_dir.nim") == ""

    # Selected file -> creates in parent dir (src/)
    ide.projectTree.selectPath("src/a.nim")
    let ed2 = ide.newFolderFile(name = "sibling.txt")
    check ed2 != nil
    check ed2.unitName == "src/sibling.txt"
    check fileExists(appDir / "src/sibling.txt")

    # Selected root -> creates in workspace root
    ide.projectTree.tree.selected = ide.projectTree.tree.items.top(0)
    let ed3 = ide.newFolderFile(name = "root_note.md")
    check ed3 != nil
    check ed3.unitName == "root_note.md"
    check fileExists(appDir / "root_note.md")

    # Reject traversal, absolute path, and overwrite
    check ide.newFolderFile(name = "../escape.nim") == nil
    check ide.newFolderFile(name = "/tmp/escape.nim") == nil
    check ide.newFolderFile(name = "root_note.md") == nil
    check errors.len == 3
    check not fileExists(root / "escape.nim")
    check ide.closeProject()

  test "renameFolderFile updates open editor identity, session, local history, and mainFile override":
    let appDir = makePlainApp(root / "ops_rename_ws", @[
      ("main.nim", "import src/old_util\necho \"main\"\n"),
      ("src/old_util.nim", "echo \"v1\"\n"),
      ("src/sub/keep.nim", "echo \"keep\"\n")
    ])
    check ide.openFolder(appDir)
    # Set explicit mainFile override to src/old_util.nim
    check ide.setFolderMainFileCmd("src/old_util.nim")
    check ide.project.mainFile == "src/old_util.nim"
    check ide.settings.folderStateOf(appDir).mainFile == "src/old_util.nim"

    # Open and save once to record local history under src/old_util.nim
    let ed = ide.openWorkspaceFile(appDir / "src/old_util.nim")
    check ed != nil
    ed.code.text = "echo \"v2\"\n"
    ed.code.modified = true
    check ide.trySave(ed)
    check listVersions(ide.projectHistoryRoot, "src/old_util.nim", ".nim", isFolder = true).len >= 1

    # Reject directory rename, traversal, overwrite, and cancel on dirty editor
    check not ide.renameFolderFile("src", "src2")
    check not ide.renameFolderFile("src/old_util.nim", "../bad.nim")
    check not ide.renameFolderFile("src/old_util.nim", "sub/keep.nim")
    check not ide.renameFolderFile("src/old_util.nim", "a/b.nim")
    writeFile(appDir / "src/existing.nim", "echo \"exists\"\n")
    check ide.refreshFolderWorkspace()
    check not ide.renameFolderFile("src/old_util.nim", "existing.nim")
    when defined(linux):      # another case of the name, but not the same directory entry
      createHardlink(appDir / "src/existing.nim", appDir / "src/Existing.nim")
      check ide.refreshFolderWorkspace()
      check not ide.renameFolderFile("src/existing.nim", "Existing.nim")
      check fileExists(appDir / "src/existing.nim") and fileExists(appDir / "src/Existing.nim")
      check not fileExists(appDir / "src/existing.nim.renaming")
      removeFile(appDir / "src/Existing.nim")
      writeFile(appDir / "src/existing.nim.renaming", "mine")
      check renameCase(appDir / "src/existing.nim", appDir / "src/Existing.nim")
      check readFile(appDir / "src/existing.nim.renaming") == "mine"
      removeFile(appDir / "src/existing.nim.renaming")
      check not fileExists(appDir / "src/existing.nim")
      check renameCase(appDir / "src/Existing.nim", appDir / "src/existing.nim")
      check ide.refreshFolderWorkspace()

    ed.code.text = "echo \"v3 dirty\"\n"
    ed.code.modified = true
    saveAnswer = scCancel
    check not ide.renameFolderFile("src/old_util.nim", "new_util.nim")
    check fileExists(appDir / "src/old_util.nim")
    check not fileExists(appDir / "src/new_util.nim")

    # Save & rename
    saveAnswer = scSave
    check ide.renameFolderFile("src/old_util.nim", "new_util.nim")
    check not fileExists(appDir / "src/old_util.nim")
    check fileExists(appDir / "src/new_util.nim")
    check readFile(appDir / "src/new_util.nim") == "echo \"v3 dirty\"\n"
    # Imports are NOT rewritten for arbitrary folders
    check "import src/old_util" in readFile(appDir / "main.nim")
    # Open editor identity, session state, local history, and mainFile override updated
    check ed.unitName == "src/new_util.nim"
    check ide.editorFilePath(ed) == appDir / "src/new_util.nim"
    check ide.project.mainFile == "src/new_util.nim"
    check ide.settings.folderStateOf(appDir).mainFile == "src/new_util.nim"
    check "src/new_util.nim" in ide.settings.sessionOf(appDir).units
    check "src/old_util.nim" notin ide.settings.sessionOf(appDir).units
    check listVersions(ide.projectHistoryRoot, "src/new_util.nim", ".nim", isFolder = true).len >= 1

    # Renaming overridden main .nim to non-.nim clears override and re-resolves
    check ide.renameFolderFile("src/new_util.nim", "notes.txt")
    check ide.settings.folderStateOf(appDir).mainFile == ""
    check ide.project.mainFile == "main.nim"
    check ide.closeProject()

  test "deleteFolderFile moves to trash, closes editor, and re-resolves mainFile override":
    let appDir = makePlainApp(root / "ops_delete_ws", @[
      ("main.nim", "echo \"main\"\n"),
      ("src/alt.nim", "echo \"alt\"\n"),
      ("src/sub/x.nim", "echo \"x\"\n")
    ])
    check ide.openFolder(appDir)
    check ide.setFolderMainFileCmd("src/alt.nim")
    check ide.openWorkspaceFile(appDir / "src/alt.nim") != nil

    # Reject deleting a directory
    check not ide.deleteFolderFile("src")
    check dirExists(appDir / "src")

    # Cancel leaves file untouched
    trashAnswer = false
    check not ide.deleteFolderFile("src/alt.nim")
    check fileExists(appDir / "src/alt.nim")

    # Confirm moves file to trash, closes editor, clears override, and re-resolves main
    trashAnswer = true
    check ide.deleteFolderFile("src/alt.nim")
    check trashedPaths == @[appDir / "src/alt.nim"]
    check not fileExists(appDir / "src/alt.nim")
    check ide.editorOf("src/alt.nim") == nil
    check ide.settings.folderStateOf(appDir).mainFile == ""
    check ide.project.mainFile == "main.nim"
    check ide.closeProject()

  test "setFolderMainFileCmd and clearFolderMainFile persist in FolderState and reveal uses selected path":
    let appDir = makePlainApp(root / "ops_main_ws", @[
      ("main.nim", "echo \"main\"\n"),
      ("src/cli.nim", "echo \"cli\"\n"),
      ("README.md", "# docs\n")
    ])
    check ide.openFolder(appDir)
    check ide.project.mainFile == "main.nim"
    check ide.project.mainFileSource == msConvention

    # Reject non-.nim file as main
    check not ide.setFolderMainFileCmd("README.md")
    check ide.project.mainFile == "main.nim"

    # Set explicit override
    check ide.setFolderMainFileCmd("src/cli.nim")
    check ide.project.mainFile == "src/cli.nim"
    check ide.project.mainFileSource == msUser
    check loadSettings(settingsFile).folderStateOf(appDir).mainFile == "src/cli.nim"
    check ide.projectTree.nodeOf("src/cli.nim").text == "cli.nim [main]"
    check ide.projectTree.nodeOf("main.nim").text == "main.nim"

    # Clear override restores automatic resolution
    check ide.clearFolderMainFile()
    check loadSettings(settingsFile).folderStateOf(appDir).mainFile == ""
    check ide.project.mainFile == "main.nim"
    check ide.project.mainFileSource == msConvention

    # Reveal works for selected file, selected dir, and root
    ide.projectTree.selectPath("src/cli.nim")
    check ide.revealProjectSelection()
    check revealedPaths[^1] == appDir / "src/cli.nim"
    ide.projectTree.selectPath("src")
    check ide.revealProjectSelection()
    check revealedPaths[^1] == appDir / "src"
    ide.projectTree.tree.selected = ide.projectTree.tree.items.top(0)
    check ide.revealProjectSelection()
    check revealedPaths[^1] == appDir

    # Popup menu switches between folder and manifest actions
    let pm = ide.projectTree.tree.popupMenu
    pm.onPopup(pm)
    var sawNewFile = false
    var sawSetMain = false
    var sawNewFormVisible = false
    for i in 0 ..< pm.items.count:
      let item = pm.items[i]
      if item.caption == "New File..." and item.visible: sawNewFile = true
      if item.caption == "Set as Main File" and item.visible: sawSetMain = true
      if item.action == ide.acts[aNewForm] and item.visible: sawNewFormVisible = true
    check sawNewFile
    check sawSetMain
    check not sawNewFormVisible
    check ide.closeProject()

suite "file watching refresh for folders":
  setup:
    errors.setLen 0
    missingPrompts.setLen 0
    missingAnswer = mcCancel

  test "watcher refresh picks up added and deleted files while preserving dirty editors":
    let appDir = makePlainApp(root / "watch_folder_ws", @[
      ("main.nim", "echo \"main\"\n"),
      ("src/tracked.nim", "echo \"v1\"\n")
    ])
    check ide.openFolder(appDir)
    let dirtyEd = ide.openWorkspaceFile(appDir / "src/tracked.nim")
    check dirtyEd != nil
    dirtyEd.code.text = "echo \"unsaved\"\n"
    dirtyEd.code.modified = true

    # File addition triggers folder rescan and tree update
    writeFile(appDir / "src/added_ext.nim", "echo \"new\"\n")
    ide.onFileWatchBatch(WatchBatch(paths: @["src/added_ext.nim"]))
    ide.flushFileWatch()
    check ide.projectTree.nodeOf("src/added_ext.nim") != nil

    # Deferred while checkingDiskChanges is active
    writeFile(appDir / "src/deferred.nim", "echo \"deferred\"\n")
    ide.checkingDiskChanges = true
    ide.onFileWatchBatch(WatchBatch(paths: @["src/deferred.nim"]))
    ide.flushFileWatch()
    check ide.watchDeferred
    check ide.projectTree.nodeOf("src/deferred.nim") == nil
    ide.checkingDiskChanges = false
    ide.pollDiskIdle()
    check not ide.watchDeferred
    check ide.projectTree.nodeOf("src/deferred.nim") != nil

    # File deletion runs checkDiskChanges first, removes from tree, preserves dirty editor & unit record
    removeFile(appDir / "src/tracked.nim")
    ide.onFileWatchBatch(WatchBatch(paths: @["src/tracked.nim"]))
    ide.flushFileWatch()
    check missingPrompts.len >= 1
    check ide.projectTree.nodeOf("src/tracked.nim") == nil
    check ide.editorOf("src/tracked.nim") == dirtyEd
    check dirtyEd.modified
    check dirtyEd.code.text == "echo \"unsaved\"\n"
    check ide.project.findUnit("src/tracked.nim") >= 0

    # Overflow batch triggers full rescan
    writeFile(appDir / "src/after_overflow.nim", "echo \"ov\"\n")
    ide.onFileWatchBatch(WatchBatch(overflow: true))
    ide.flushFileWatch()
    check ide.projectTree.nodeOf("src/after_overflow.nim") != nil

    dirtyEd.code.modified = false
    check ide.closeProject()

suite "folder subsystem integration":
  setup:
    errors.setLen 0

  test "Find in Files defaults to fsFolder, skips ignored dirs, and retains unsaved overlays":
    let appDir = makePlainApp(root / "search_folder_ws", @[
      ("main.nim", "let token = \"disk-main\"\n"),
      ("src/nested/mod_a.nim", "let token = \"disk-nested\"\n"),
      ("bin/gen.nim", "let token = \"ignored-bin\"\n"),
      ("node_modules/pkg/dep.nim", "let token = \"ignored-node\"\n"),
      ("build/out.nim", "let token = \"ignored-build\"\n"),
      ("nimcache/cache.nim", "let token = \"ignored-cache\"\n"),
      (".git/hook.nim", "let token = \"ignored-git\"\n"),
      ("README.md", "# token in readme\n")
    ])
    check ide.openFolder(appDir)
    check ide.findOptions.scope == fsFolder

    # Open and modify nested file without saving (unsaved buffer overlay)
    let nestedEd = ide.openWorkspaceFile(appDir / "src/nested/mod_a.nim")
    check nestedEd != nil
    nestedEd.code.text = "let token = \"unsaved-nested\"\n"
    nestedEd.code.modified = true

    let res = ide.findInFilesRun(FindOptions(text: "token", scope: fsFolder))
    var hitFiles: seq[string] = @[]
    var sawUnsaved = false
    for h in res.hits:
      let rel = normalizeRelPath(relPosix(h.file, appDir))
      hitFiles.add rel
      if rel == "src/nested/mod_a.nim" and "unsaved-nested" in h.text:
        sawUnsaved = true
    check "main.nim" in hitFiles
    check "src/nested/mod_a.nim" in hitFiles
    check sawUnsaved
    check "bin/gen.nim" notin hitFiles
    check "node_modules/pkg/dep.nim" notin hitFiles
    check "build/out.nim" notin hitFiles
    check "nimcache/cache.nim" notin hitFiles
    check ".git/hook.nim" notin hitFiles

    nestedEd.code.modified = false
    check ide.closeProject()

  test "Replace in Files updates nested folder files including closed and open buffers":
    let appDir = makePlainApp(root / "replace_folder_ws", @[
      ("main.nim", "let oldSym = 1\n"),
      ("src/deep/helper.nim", "let oldSym = 2\n"),
      ("src/closed.nim", "let oldSym = 3\n")
    ])
    check ide.openFolder(appDir)
    let openEd = ide.openWorkspaceFile(appDir / "src/deep/helper.nim")
    check openEd != nil
    let snap = ReplaceSnapshot()
    var input = ide.searchInput(FindOptions(text: "oldSym", scope: fsFolder),
                                keepMatches = true, snapshot = snap)
    input.replaceWith("newSym")
    let found = searchProject(input)
    check found.hits.len == 3
    let plan = prepareReplacements(ide.project, found, snap, fsFolder)
    check plan.review.files.len == 3
    check plan.review.canApply
    let batch = plan.selectedBatch()
    check ide.applyBatch(batch)
    check "newSym" in openEd.code.text
    check "newSym" in ide.editorOf("main.nim").code.text
    check "newSym" in readFile(appDir / "src/closed.nim")
    openEd.code.modified = false
    ide.editorOf("main.nim").code.modified = false
    check ide.closeProject()

  test "Quick Open reuses folder index and opens editable non-Nim files":
    let appDir = makePlainApp(root / "quickopen_folder_ws", @[
      ("main.nim", "echo \"main\"\n"),
      ("src/utils.nim", "proc myFolderSym*(): int = 42\n"),
      ("notes.txt", "plain editable note\n"),
      ("bin/skip.nim", "proc skipped*(): int = 0\n")
    ])
    check ide.openFolder(appDir)
    let qoFiles = quickOpenFiles(ide.project)
    var qoRels: seq[string] = @[]
    for f in qoFiles: qoRels.add normalizeRelPath(relPosix(f, appDir))
    check "main.nim" in qoRels
    check "src/utils.nim" in qoRels
    check "notes.txt" in qoRels
    check "bin/skip.nim" notin qoRels

    ide.askQuickOpen = proc(initialQuery: string,
                            search: proc(q: string): seq[QuickOpenItem]): tuple[ok: bool, item: QuickOpenItem] =
      let items = search("notes.txt")
      if items.len > 0: (true, items[0]) else: (false, QuickOpenItem())
    check ide.openQuickOpen()
    check ide.activeEditor != nil
    check not ide.activeEditor.isExternal
    check ide.activeEditor.unitName == "notes.txt"
    check not ide.activeEditor.code.readOnly
    check ide.closeProject()

  test "code insight, TODOs, and Code Explorer exclude non-Nim files and deduplicate main":
    let appDir = makePlainApp(root / "insight_folder_ws", @[
      ("main.nim", "# TODO: from main\nproc mainProc*(): int = 1\n"),
      ("src/helper.nim", "# TODO: from helper\nproc helperProc*(): int = 2\n"),
      ("README.md", "# TODO: ignore in nim todo\nproc fakeMarkdownProc() = discard\n")
    ])
    check ide.openFolder(appDir)
    let mdEd = ide.openWorkspaceFile(appDir / "README.md")
    check mdEd != nil
    check not mdEd.isNimFile

    # Code Explorer clears outline for non-Nim file
    ide.refreshExplorer()
    check ide.explorer.tree.items.count == 0

    # projectUnitSyms has no duplicate main entry and excludes README.md
    let syms = ide.projectUnitSyms()
    var seenKeys: seq[string] = @[]
    var mainCount = 0
    for (f, _) in syms:
      let rel = normalizeRelPath(relPosix(f, appDir))
      check rel != "README.md"
      check rel notin seenKeys
      seenKeys.add rel
      if rel == "main.nim": inc mainCount
    check mainCount == 1
    check "src/helper.nim" in seenKeys

    # TODO scan skips lazily-registered non-Nim README.md
    let todos = ide.collectTodos()
    var todoUnits: seq[string] = @[]
    for t in todos: todoUnits.add t.unitName
    check "main.nim" in todoUnits
    check "src/helper.nim" in todoUnits
    check "README.md" notin todoUnits

    # Code Explorer populates for Nim file
    let mainEd = ide.openWorkspaceFile(appDir / "main.nim")
    check mainEd != nil
    ide.refreshExplorer()
    check ide.explorer.tree.items.count > 0
    check ide.closeProject()

  test "LSP defers startup without main file and skips non-Nim files":
    let appDir = makePlainApp(root / "lsp_defer_ws", @[
      ("README.md", "# Docs only\n")
    ])
    check ide.openFolder(appDir)
    check not ide.project.hasMainFile()
    let prevAuto = ide.lsp.autoStart
    let prevEnabled = ide.settings.lspEnabled
    ide.lsp.autoStart = true
    ide.settings.lspEnabled = true
    try:
      check not ide.startProjectLsp()
      let mdEd = ide.openWorkspaceFile(appDir / "README.md")
      check mdEd != nil
      ide.lspOpenEditor(mdEd)
      check ide.lsp.docs.len == 0
    finally:
      ide.lsp.autoStart = prevAuto
      ide.settings.lspEnabled = prevEnabled
    check ide.closeProject()

removeDir(root)
