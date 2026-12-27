## New, delete and rename of folders in the Files panel of an opened folder.

import std/[options, os, strutils, unittest]
import nimvcl
import ide/[fileio, ideconfig, ideeditors, ideform, localhistory, mainform,
            project, projectcommands, projecttree, recoverycmds, session, trustcmds, uniteditor]

if not existsEnv("SDL_VIDEO_DRIVER"): putEnv("SDL_VIDEO_DRIVER", "offscreen")
putEnv("SDL_RENDER_DRIVER", "software")

let root = canonicalPath(getTempDir()) / ("nimrad-folderactions-" & $getCurrentProcessId())
removeDir(root)
createDir(root)
createDir(root / "locks")

Application.init()
let ide = newIdeForm(settingsFile = root / "settings.json")
ide.projectLockDir = root / "locks"
ide.lsp.autoStart = false
ide.showWindow(1360, 860)

var
  errors: seq[string]
  saveAnswer = scSave
  askedSave: seq[string]
  textAnswer = ""
  trashPrompts: seq[string]
  trashAnswer = true
  trashError = ""
  missingPrompts = 0

ide.showError = proc(text: string) = errors.add text
ide.askOverwrite = proc(text: string): bool = false
ide.askSave = proc(unitName: string): SaveChoice =
  askedSave.add unitName
  saveAnswer
ide.askConvertForms = proc(forms: seq[string], target: string, atOpen: bool): bool = false
ide.askText = proc(caption, prompt: string, value: var string): bool =
  if textAnswer.len == 0: return false
  value = textAnswer
  true
ide.askTrash = proc(unitName: string, files: seq[string]): bool =
  trashPrompts.add unitName
  trashAnswer
ide.trashPath = proc(path: string) =
  if trashError.len > 0: raise newException(OSError, trashError)
  removeDir(path)
ide.askMissing = proc(unitName: string, files: seq[string]): MissingChoice =
  inc missingPrompts
  mcCancel

const
  Form = "(.nif27)\n(form :Form1 Form\n (caption \"Hello\")\n)\n"
  FormUnit = "import nimvcl\nvar f = loadForm(\"Form1.nif\")\n"

proc makeApp(name: string, files: openArray[(string, string)]): string =
  let dir = root / name
  createDir(dir)
  for (rel, content) in files:
    createDir((dir / rel).parentDir)
    writeFile(dir / rel, content)
  result = canonicalPath(dir)
  doAssert ide.openFolder(result)

suite "folder actions":
  setup:
    errors.setLen 0
    askedSave.setLen 0
    trashPrompts.setLen 0
    saveAnswer = scSave
    trashAnswer = true
    trashError = ""
    textAnswer = ""
    missingPrompts = 0

  teardown:
    for ed in ide.editors: ed.code.modified = false
    check ide.closeProject()

  test "new folder is listed while empty, selected, and refuses bad or taken names":
    let dir = makeApp("new", [("main.nim", "discard\n"), ("src/a.nim", "discard\n")])
    check ide.newFolderDir(name = "docs")
    check dirExists(dir / "docs")
    check ide.projectTree.selectedPath == "docs"

    # a selected file: beside it; a selected folder: inside it
    ide.projectTree.selectPath("src/a.nim")
    textAnswer = "beside"
    check ide.newFolderDir()
    check dirExists(dir / "src/beside")
    check ide.projectTree.selectedPath == "src/beside"
    check ide.newFolderDir("src/beside", "x/y")
    check dirExists(dir / "src/beside/x/y")
    check ide.projectTree.selectedPath == "src/beside/x/y"
    check ide.projectTree.tree.selected.parent.expanded

    for bad in ["", "..", "../out", "/tmp/x", "a//b", "docs", "main.nim", "build", "src/beside"]:
      check not ide.newFolderDir(".", if bad.len == 0: "  " else: bad)
    check errors.len == 9
    textAnswer = ""
    check not ide.newFolderDir()      # cancelled
    check errors.len == 9

  test "delete says how much is inside, can be cancelled, and closes the tabs":
    let dir = makeApp("delete", [("main.nim", "discard\n"), ("src/a.nim", "discard\n"),
                                 ("src/sub/b.nim", "discard\n"), ("src/build/c.o", "x"),
                                 ("keep.nim", "discard\n")])
    check ide.setFolderMainFileCmd("src/a.nim")
    let a = ide.openWorkspaceFile(dir / "src/a.nim")
    check ide.openWorkspaceFile(dir / "keep.nim") != nil

    check not ide.deleteFolderDir("")
    check not ide.deleteFolderDir("main.nim")
    trashAnswer = false
    check not ide.deleteFolderDir("src")
    check trashPrompts == @["the folder src with 3 files"]
    check dirExists(dir / "src")

    trashAnswer = true
    discard a.code.insertAt((0, 0), "# unsaved\n")
    saveAnswer = scCancel
    check not ide.deleteFolderDir("src")
    check askedSave == @["src/a.nim"]
    check dirExists(dir / "src")
    check a.modified

    saveAnswer = scDiscard
    trashError = "no trash here"
    errors.setLen 0
    check not ide.deleteFolderDir("src")
    check errors.len == 1
    check dirExists(dir / "src")
    check ide.editorOf("src/a.nim") == a
    check ide.project.mainFile == "src/a.nim"

    trashError = ""
    ide.projectTree.selectPath("src")
    check ide.deleteFolderDir()
    check not dirExists(dir / "src")
    check ide.editorOf("src/a.nim") == nil
    check ide.editorOf("keep.nim") != nil
    check ide.project.findUnit("src/sub/b.nim") < 0
    check ide.projectTree.nodeOf("src/a.nim") == nil
    check ide.project.mainFile == "main.nim"
    check ide.settings.folderStateOf(dir).mainFile == ""

  test "rename keeps tabs, unsaved edits, undo, history and the main file":
    let dir = makeApp("rename", [("main.nim", "discard\n"), ("src/a.nim", "# v1\n"),
                                 ("src/sub/b.nim", "# b\n"), ("src/notes.txt", "n\n")])
    check ide.setFolderMainFileCmd("src/sub/b.nim")
    let a = ide.openWorkspaceFile(dir / "src/a.nim")
    discard a.code.insertAt((0, 0), "# v2\n")
    check ide.trySave(a)
    let notes = ide.openWorkspaceFile(dir / "src/notes.txt")
    discard a.code.insertAt((0, 0), "# unsaved\n")
    let text = a.code.text
    check ide.recoveryPublish(a)
    ide.projectTree.selectPath("src/sub")
    ide.projectTree.tree.selected.expand()
    ide.projectTree.selectPath("src")
    textAnswer = "lib"
    let watched = ide.fileWatchActive
    check ide.renameFolderDir()
    check ide.fileWatchActive == watched
    ide.flushFileWatch()

    check askedSave.len == 0
    check not dirExists(dir / "src")
    check readFile(dir / "lib/a.nim") == "# v2\n# v1\n"
    check ide.editorOf("lib/a.nim") == a
    check ide.editorOf("lib/notes.txt") == notes
    check ide.editorFilePath(a) == dir / "lib/a.nim"
    check a.modified
    check a.code.text == text
    check ide.project.mainFile == "lib/sub/b.nim"
    check ide.settings.folderStateOf(dir).mainFile == "lib/sub/b.nim"
    check "lib/a.nim" in ide.settings.sessionOf(dir).units
    check "src/a.nim" notin ide.settings.sessionOf(dir).units
    check listVersions(ide.projectHistoryRoot, "lib/a.nim", ".nim", isFolder = true).len >= 1
    check ide.projectTree.selectedPath == "lib"
    ide.projectTree.selectPath("lib/sub")
    check ide.projectTree.tree.selected.expanded

    discard ide.checkDiskChanges(force = true)
    check missingPrompts == 0
    check a.code.undo()
    check a.code.text == "# v2\n# v1\n"
    discard a.code.insertAt((0, 0), "# v3\n")
    check ide.trySave(a)
    check readFile(dir / "lib/a.nim") == "# v3\n# v2\n# v1\n"
    check not dirExists(dir / "src")

    # a nested folder, and another case of a name
    check ide.renameFolderDir("lib/sub", "deep")
    check ide.project.mainFile == "lib/deep/b.nim"
    check ide.renameFolderDir("lib", "Lib")
    var names: seq[string] = @[]        # `dirExists` ignores the case on Windows
    for kind, path in walkDir(dir, relative = true): names.add path
    check "Lib" in names and "lib" notin names
    check ide.editorOf("Lib/a.nim") == a
    check missingPrompts == 0

  test "a folder that is not trusted stays so under its new name":
    let app = makeApp("trust", [("main.nim", "echo 1\n"), ("vendor/sub/a.nim", "echo 2\n")])
    ide.settings.setTrust(app, true)
    ide.settings.setTrust(app / "vendor", false)
    ide.settings.setTrust(app / "vendor/sub", true)
    check ide.renameFolderDir("vendor", "thirdparty")
    for s in [ide.settings, loadSettings(root / "settings.json")]:
      check s.trustOf(app / "thirdparty") == tsRestricted
      check s.trustOf(app / "thirdparty/sub") == tsTrusted
      check s.trustOf(app / "vendor") == tsTrusted      # the name is free again
    check ide.closeProject()

  test "renaming never trusts what a link points to":
    when defined(posix):
      let app = makeApp("trustlink", [("main.nim", "echo 1\n"), ("vendor/sub/a.nim", "echo 2\n")])
      let outside = root / "outside"
      createDir(outside)
      ide.settings.setTrust(app / "vendor/sub", true)
      removeDir(app / "vendor/sub")
      createSymlink(outside, app / "vendor/sub")
      check ide.renameFolderDir("vendor", "thirdparty")
      check ide.settings.trustOf(outside) == tsUnknown
      check ide.closeProject()

  test "a refusal given in another window moves along":
    let app = makeApp("trustother", [("main.nim", "echo 1\n"), ("vendor/a.nim", "echo 2\n")])
    ide.trustFolder(app)
    var other = loadSettings(root / "settings.json")
    other.setTrust(app / "vendor", false)
    check other.saveSettings(root / "settings.json")
    check ide.renameFolderDir("vendor", "thirdparty")
    check ide.settings.trustOf(app / "thirdparty") == tsRestricted
    check ide.closeProject()

  test "a paired form stays paired, also with unsaved edits":
    let dir = makeApp("forms", [("main.nim", "discard\n"), ("ui/Form1.nim", FormUnit),
                                ("ui/Form1.nif", Form)])
    let ed = ide.openWorkspaceFile(dir / "ui/Form1.nim")
    check ed.isForm
    discard ed.code.insertAt((0, 0), "# unsaved\n")
    check ide.renameFolderDir("ui", "views")
    check ide.editorOf("views/Form1.nim") == ed
    check ed.isForm
    check ed.modified
    check ed.watchedFiles == @[dir / "views/Form1.nim", dir / "views/Form1.nif"]
    check ide.project.unitOfFormFile(dir / "views/Form1.nif") == "views/Form1.nim"
    discard ide.checkDiskChanges(force = true)
    check missingPrompts == 0

  test "an outside unit's unsaved edits survive the move of its form":
    let dir = makeApp("outside", [("Form1.nim", "import nimvcl\nvar f = loadForm(\"ui/Form1.nif\")\n"),
                                  ("ui/Form1.nif", Form)])
    let ed = ide.openWorkspaceFile(dir / "Form1.nim")
    check ed.isForm
    discard ed.code.insertAt((0, 0), "# unsaved\n")
    check ide.renameFolderDir("ui", "views")
    check ide.editorOf("Form1.nim") == ed
    check ed.modified
    check ed.watchedFiles[^1] == dir / "views/Form1.nif"

  test "a rename that fails or is refused changes nothing":
    let dir = makeApp("refused", [("main.nim", "discard\n"), ("src/a.nim", "discard\n"),
                                  ("taken/t.nim", "discard\n"), ("box/in/x.nim", "discard\n")])
    createSymlink(dir / "src", dir / "link")
    let a = ide.openWorkspaceFile(dir / "src/a.nim")
    let x = ide.openWorkspaceFile(dir / "box/in/x.nim")
    discard a.code.insertAt((0, 0), "# unsaved\n")
    for bad in ["taken", "main.nim", "link", "a/b", "..", "build"]:
      check not ide.renameFolderDir("src", bad)
    check not ide.renameFolderDir("", "x")
    check not ide.renameFolderDir("link", "other")
    check not ide.renameFolderDir("link/sub", "other")
    check not ide.deleteFolderDir("link")
    check errors.len == 10
    when defined(posix):
      setFilePermissions(dir / "box", {fpUserRead, fpUserExec})
      var readOnly = true
      try: writeFile(dir / "box/probe", "") ; readOnly = false     # root may write anyway
      except IOError: discard
      if readOnly:
        check not ide.renameFolderDir("box/in", "out")
        check errors.len == 11
        check ide.editorOf("box/in/x.nim") == x
      setFilePermissions(dir / "box", {fpUserRead, fpUserWrite, fpUserExec})
    check dirExists(dir / "src") and dirExists(dir / "box/in")
    check symlinkExists(dir / "link")
    check ide.editorOf("src/a.nim") == a
    check a.modified
    check trashPrompts.len == 0
    when defined(windows):              # `removeDir` cannot delete a link to a folder
      check execShellCmd("rmdir " & quoteShell(dir / "link")) == 0

saveAnswer = scDiscard
doAssert ide.closeProject()             # Windows cannot delete files that are in use
removeDir(root)
