## Tests for building plain Nim folder projects without nimvcl injection,
## target consistency, missing-target guards, profile/run-arg persistence,
## and same-basename executable freshness isolation.

import std/[os, strutils, unittest]
import nimvcl
import ide/[buildcheck, buildcontroller, builder, buildprofiles, configscan, fileio,
            folderproject, ideconfig, ideeditors, ideform, mainform, messagespanel,
            project, projectcommands, session, testcmds, testmodel, testscan]

if not existsEnv("SDL_VIDEO_DRIVER"): putEnv("SDL_VIDEO_DRIVER", "offscreen")
putEnv("SDL_RENDER_DRIVER", "software")

let root = canonicalPath(getTempDir()) / ("nimrad-folderbuild-" & $getCurrentProcessId())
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

var errors: seq[string]
ide.showError = proc(text: string) = errors.add text
ide.askOverwrite = proc(text: string): bool = false
ide.askSave = proc(unitName: string): SaveChoice = scDiscard
ide.askLocked = proc(projectName: string, pid: int): bool = false
ide.askOutsideFolders = proc(projectName: string, folders: seq[string]): bool = false
ide.askConvertForms = proc(forms: seq[string], target: string, atOpen: bool): bool = false
ide.askTrash = proc(unitName: string, files: seq[string]): bool = false
ide.askMissing = proc(unitName: string, files: seq[string]): MissingChoice = mcCancel

proc makeDirFiles(dir: string, files: openArray[(string, string)]): string =
  createDir(dir)
  for (rel, content) in files:
    let full = dir / rel
    createDir(full.parentDir)
    writeFile(full, content)
  canonicalPath(dir)

proc hasNimvclPathArg(args: openArray[string]): bool =
  for a in args:
    if a.startsWith("--path:") and "nimvcl" in a.toLowerAscii:
      return true
  false

proc hasSdlLinkArg(args: openArray[string]): bool =
  for a in args:
    if a.startsWith("--dynlibOverride:") and "SDL" in a: return true
    if a.startsWith("--passL:") and "SDL" in a: return true
    if "lSDL3" in a: return true
  false

proc messageCaptions(ide: IdeForm): seq[string] =
  for i in 0 ..< ide.messages.list.items.count:
    result.add ide.messages.list.items[i].caption

proc hasNoMainMessage(ide: IdeForm): bool =
  for c in ide.messageCaptions():
    if NoMainFileMsg in c: return true
  false

suite "plain folder compile args and buildPaths":
  test "compileArgs omits nimvcl path and SDL link flags for plain folder project":
    let dir = makeDirFiles(root / "plain_args", [
      ("main.nim", "echo \"hello plain\"\n"),
      ("nim.cfg", "--hints:off\n")
    ])
    let p = openFolderProject(dir)
    p.applyResolvedMain(p.resolveFolderMain())
    check not p.usesNimvcl()
    check p.nimvclSrc == ""
    let args = p.compileArgs()
    check not hasNimvclPathArg(args)
    check not hasSdlLinkArg(args)
    check "--skipCfg" notin args
    check "--skipProjCfg" notin args
    check args[^1] == p.mainPath

  test "compileArgs retains nimvcl path for manifest project":
    let dir = makeDirFiles(root / "manifest_args", [
      ("app.nim", "echo \"app\"\n")
    ])
    let p = Project(filePath: dir / "app.nimproj", name: "app", mainFile: "app.nim",
                    outputDir: "build", nimvclPath: dir / "fake_nimvcl_src")
    check p.usesNimvcl()
    let args = p.compileArgs()
    check ("--path:" & (dir / "fake_nimvcl_src")) in args
    check args[^1] == p.mainPath
    when defined(macosx):
      check hasSdlLinkArg(args)

  test "buildPaths handles empty filePath cleanly":
    let dir = makeDirFiles(root / "empty_filepath", [
      ("main.nim", "echo \"ok\"\n")
    ])
    let p = openFolderProject(dir)
    p.applyResolvedMain(p.resolveFolderMain())
    let bp = p.buildPaths()
    check bp.filePath == ""
    check bp.dir == dir
    check bp.exePath.endsWith("main".addFileExt(ExeExt))
    let snap = takeSnapshot(bp, p.compileArgs(), "nim")
    discard snap
    let r = p.compileProjectSync()
    check r.ok
    check p.isUpToDate()

  test "configscan skips safely when mainPath is empty":
    let dir = makeDirFiles(root / "empty_scan", [
      ("helper.nim", "proc foo*(): int = 1\n")
    ])
    let p = openFolderProject(dir)
    check not p.hasMainFile()
    check p.mainPath == ""
    check p.configModeDefines().len == 0
    check p.configOverrideNotes(p.activeBuildProfile).len == 0

  test "syncNimCfg never mutates nim.cfg for a folder even if it imports nimvcl":
    let dir = makeDirFiles(root / "nimvcl_folder_cfg", [
      ("main.nim", "import nimvcl\necho \"hi\"\n"),
      ("nim.cfg", "--path:\"../old-nimvcl/src\"\n# keep me\n")
    ])
    let origCfg = readFile(dir / "nim.cfg")
    let p = openFolderProject(dir)
    p.applyResolvedMain(p.resolveFolderMain())
    check p.usesNimvcl()
    check not p.syncNimCfg()
    check readFile(dir / "nim.cfg") == origCfg

suite "missing target guards and active editor resolution":
  setup:
    errors.setLen 0

  test "Compile, Build, Run, and Syntax Check guard empty folder with clear message":
    let dir = makeDirFiles(root / "no_target", [
      ("README.md", "# No nim files here\n")
    ])
    check ide.openFolder(dir)
    check not ide.project.hasMainFile()
    check not ide.compile()
    check ide.hasNoMainMessage()
    check ide.status.panels[ord spMessage].text == NoMainFileMsg

    check not ide.build()
    check ide.hasNoMainMessage()

    check not ide.run()
    check ide.hasNoMainMessage()

    check not ide.syntaxCheck()
    check ide.hasNoMainMessage()

    check ide.project.compileProjectSync().exitCode == -1
    check ide.project.compileProjectSync().lines == @[NoMainFileMsg]
    check not ide.project.isUpToDate()
    check ide.closeProject()

  test "switching active editor refreshes transient target when unresolved":
    let dir = makeDirFiles(root / "active_fallback", [
      ("alpha.nim", "echo \"alpha\"\n"),
      ("beta.nim", "echo \"beta\"\n")
    ])
    check ide.openFolder(dir)
    check not ide.project.hasMainFile()
    check ide.project.mainFileSource == MainFileSource.msNone

    let edA = ide.openWorkspaceFile(dir / "alpha.nim")
    check edA != nil
    check ide.project.mainFile == "alpha.nim"
    check ide.project.mainFileSource == msActiveEditor
    check "alpha" in ide.profileTargetLabel.caption

    let edB = ide.openWorkspaceFile(dir / "beta.nim")
    check edB != nil
    check ide.project.mainFile == "beta.nim"
    check ide.project.mainFileSource == msActiveEditor
    check "beta" in ide.profileTargetLabel.caption

    # Build/Run resolves and executes the active fallback target.
    check ide.compile()
    check ide.waitIdle()
    check ide.lastBuildOk
    let (code, output) = runCapture(ide.project.profileExePath(ide.project.activeBuildProfile))
    check code == 0
    check output == @["beta"]
    check ide.closeProject()

suite "folder build profiles and run args persistence":
  setup:
    errors.setLen 0

  test "custom profiles, favourite flag, and runArgs persist across close and reopen":
    let dir = makeDirFiles(root / "profile_persist", [
      ("main.nim", "import std/os\nfor a in commandLineParams(): echo \"arg:\" & a\n")
    ])
    check ide.openFolder(dir)
    ide.setRunParameters("--one \"two words\"")
    check ide.project.runArgs == @["--one", "two words"]

    var profiles = ide.project.profiles
    profiles.add BuildProfile(
      id: "fast",
      name: "Fast",
      builtin: false,
      buildMode: bmCustom,
      compilerArgs: @["-d:customTag=YES"],
      runArgs: @["--prof-arg"],
      favourite: true
    )
    check ide.applyBuildProfiles(profiles, "fast")
    check ide.toggleBuildProfileFavourite(DefaultProfileId)
    check ide.closeProject()

    # No .nimproj file was ever created in the folder.
    for kind, path in walkDir(dir):
      check not path.endsWith(ProjectExt)

    # Reload from disk into a fresh Settings instance to verify serialization.
    let reloaded = loadSettings(settingsFile)
    let fs = reloaded.folderStateOf(dir)
    check fs.runArgs == @["--one", "two words"]
    check fs.buildProfiles.len == 3

    check ide.openFolder(dir)
    check ide.project.runArgs == @["--one", "two words"]
    check ide.project.activeProfileId == "fast"
    check ide.project.profileById("fast").found
    check ide.project.profileById("fast").prof.favourite
    check ide.project.profileById(DefaultProfileId).prof.favourite
    check ide.project.profileRunArgs(ide.project.activeBuildProfile) ==
      @["--one", "two words", "--prof-arg"]
    check ide.closeProject()

suite "same-basename targets and end-to-end plain console build":
  setup:
    errors.setLen 0

  test "same basename executables in different subdirectories do not reuse each other":
    let dir = makeDirFiles(root / "same_base", [
      ("a/app.nim", "echo \"from-a\"\n"),
      ("b/app.nim", "echo \"from-b\"\n")
    ])
    let p = openFolderProject(dir)
    p.applyResolvedMain(MainFileResolution(relativePath: "a/app.nim", source: msUser))
    let rA = p.compileProjectSync()
    check rA.ok
    check p.isUpToDate()
    let (codeA, outA) = runCapture(rA.exe)
    check codeA == 0 and outA == @["from-a"]

    # Switch to b/app.nim: executable basename is identical (`app`), but mainPath differs.
    p.applyResolvedMain(MainFileResolution(relativePath: "b/app.nim", source: msUser))
    check p.profileExePath(p.activeBuildProfile) == rA.exe
    check not p.isUpToDate()

    let rB = p.compileProjectSync()
    check rB.ok
    check p.isUpToDate()
    let (codeB, outB) = runCapture(rB.exe)
    check codeB == 0 and outB == @["from-b"]

  test "legacy console app with custom nim.cfg compiles and runs with nim.cfg unchanged":
    let cfgText = "# custom project config\n-d:customMsg=\"hello from cfg\"\n--hints:off\n"
    let dir = makeDirFiles(root / "legacy_console", [
      ("main.nim", "const customMsg {.strdefine.} = \"missing\"\necho \"hello\"\necho customMsg\n"),
      ("nim.cfg", cfgText)
    ])
    check ide.openFolder(dir)
    check ide.project.mainFile == "main.nim"
    check not ide.project.usesNimvcl()
    check ide.run()
    check ide.waitIdle()
    check ide.lastBuildOk
    check ide.lastExitCode == 0
    let exe = ide.project.profileExePath(ide.project.activeBuildProfile)
    let (code, output) = runCapture(exe)
    check code == 0
    check output == @["hello", "hello from cfg"]
    check readFile(dir / "nim.cfg") == cfgText
    check ide.closeProject()

  test "Test Explorer discovers and runs plain folder tests without mainFile or nimvcl flags":
    let dir = makeDirFiles(root / "tests_only_folder", [
      ("src/mathlib.nim", "proc addTwo*(a, b: int): int = a + b\n"),
      ("tests/tmathlib.nim", """
import std/unittest
import ../src/mathlib

test "addTwo works":
  check addTwo(2, 3) == 5
""")
    ])
    check ide.openFolder(dir)
    check not ide.project.hasMainFile()
    check not ide.project.usesNimvcl()
    let disc = discoverTests(ide.project.dir)
    check disc.files.len == 1
    check disc.files[0].rel == "tests/tmathlib.nim"

    ide.testTree = TestTree()
    ide.testProject = ide.project
    ide.testTree.applyDiscovery(disc.files)
    check ide.testTree.files.len == 1
    let fid = ide.testTree.files[0]
    check ide.startTests(@[RunSelector(fileId: fid, whole: true)])
    check ide.waitTests()
    check ide.testTree.counts.failed == 0
    check ide.testTree.counts.passed >= 1
    check ide.closeProject()

shutdownBuilder()
removeDir root
