## Folder workspaces never lose or misdirect the user's files: vanished files,
## symbolic links, renames that race with other programs, text that is not UTF-8.

import std/[os, strutils, unittest]
import nimvcl
import nimvcl/controls/linediff
import ide/[actions, fileio, folderproject, ideconfig, ideeditors, ideform, mainform, project,
            projectcommands, projecttree, recoverycmds, restorecmds, session, uniteditor]

if not existsEnv("SDL_VIDEO_DRIVER"): putEnv("SDL_VIDEO_DRIVER", "offscreen")
putEnv("SDL_RENDER_DRIVER", "software")

let root = canonicalPath(getTempDir()) / ("nimrad-foldersafety-" & $getCurrentProcessId())
removeDir(root)
createDir(root / "locks")

Application.init()
let ide = newIdeForm(settingsFile = root / "settings.json")
ide.projectLockDir = root / "locks"
ide.lsp.autoStart = false
ide.showWindow(1200, 800)

var
  errors: seq[string] = @[]
  missingAnswer = mcCancel
  saveAnswer = scSave
  onAskSave: proc()

ide.showError = proc(text: string) = errors.add text
ide.askOverwrite = proc(text: string): bool = false
ide.askTrash = proc(unitName: string, files: seq[string]): bool = true
ide.trashPath = proc(path: string) = removeFile(path)
ide.showDiff = proc(file, caption: string, data: sink LineDiff) = discard
ide.askMissing = proc(unitName: string, files: seq[string]): MissingChoice = missingAnswer
ide.askSave = proc(unitName: string): SaveChoice =
  if onAskSave != nil: onAskSave()
  saveAnswer

proc makeFolder(name: string, files: openArray[(string, string)]): string =
  result = root / name
  createDir(result)
  for (rel, content) in files:
    createDir((result / rel).parentDir)
    writeFile(result / rel, content)

proc edit(ed: UnitEditor, text: string) =
  ed.code.text = text
  ed.code.modified = true

suite "folder workspace file safety":
  setup:
    errors.setLen 0
    saveAnswer = scSave
    onAskSave = nil

  test "a vanished file is made again with Recreate, its folder too":
    let ws = makeFolder("gone", [("main.nim", "echo 1\n"), ("lib/util.nim", "discard\n")])
    check ide.openFolder(ws)
    let ed = ide.openWorkspaceFile(ws / "lib/util.nim")
    ed.edit("echo 2\n")
    removeDir(ws / "lib")
    missingAnswer = mcCancel
    check not ide.trySave(ed)
    check errors.len == 0
    missingAnswer = mcRecreate
    check ide.trySave(ed)
    check readFile(ws / "lib/util.nim") == "echo 2\n"
    check errors.len == 0
    check ide.closeProject()

  test "text that is not UTF-8 opens read-only and is never rewritten":
    let latin = "echo 1 # caf\xE9\n"
    let ws = makeFolder("latin", [("main.nim", latin), ("notes.txt", "caf\xE9\n"), ("ok.txt", "café\n")])
    check ide.openFolder(ws)
    for rel in ["main.nim", "notes.txt"]:
      let ed = ide.openWorkspaceFile(ws / rel)
      check ed.notUtf8 and ed.code.readOnly
      check ide.tabCaption(ed) == rel & " [RO]"
      ed.edit("lost\n")                       # whatever got past the read-only view
      check not ide.trySave(ed)
      check errors.len == 1
      errors.setLen 0
      ed.reloadFromDisk()
    check readFile(ws / "main.nim") == latin
    check readFile(ws / "notes.txt") == "caf\xE9\n"
    let ok = ide.openWorkspaceFile(ws / "ok.txt")
    check not ok.notUtf8 and not ok.code.readOnly

    let notes = ide.openWorkspaceFile(ws / "notes.txt")
    writeFile(ws / "notes.txt", "converted café\n")   # by another program
    discard ide.checkDiskChanges(force = true)
    check not notes.notUtf8 and not notes.code.readOnly
    notes.edit("saved é\n")
    check ide.trySave(notes)
    check readFile(ws / "notes.txt") == "saved é\n"
    check ide.closeProject()

  test "a rename never replaces a file made while its prompt was open":
    let ws = makeFolder("race", [("main.nim", "echo 1\n"), ("a.nim", "echo 2\n")])
    check ide.openFolder(ws)
    let ed = ide.openWorkspaceFile(ws / "a.nim")
    ed.edit("echo 3\n")
    onAskSave = proc() = writeFile(ws / "b.nim", "precious\n")
    check not ide.renameFolderFile("a.nim", "b.nim")
    check readFile(ws / "b.nim") == "precious\n"
    check readFile(ws / "a.nim") == "echo 3\n"
    check ed.unitName == "a.nim"
    check ide.closeProject()

  test "a rename takes an edit another program just made, not hides it":
    let ws = makeFolder("foreign", [("main.nim", "echo 1\n"), ("a.nim", "echo 2\n")])
    check ide.openFolder(ws)
    let ed = ide.openWorkspaceFile(ws / "a.nim")
    writeFile(ws / "a.nim", "echo \"from outside\"\n")
    check ide.renameFolderFile("a.nim", "b.nim")
    check ed.unitName == "b.nim"
    check ed.code.text == "echo \"from outside\"\n"
    check ide.closeProject()

  test "a rename onto the name of an open tab whose file is gone is refused":
    let ws = makeFolder("ghost", [("main.nim", "echo 1\n"), ("a.nim", "echo 2\n"), ("b.nim", "echo 3\n")])
    check ide.openFolder(ws)
    check ide.openWorkspaceFile(ws / "b.nim") != nil
    removeFile(ws / "b.nim")
    check not ide.renameFolderFile("a.nim", "b.nim")
    check fileExists(ws / "a.nim")
    check ide.closeEditor(ide.editorOf("b.nim"), promptSave = false)
    check ide.renameFolderFile("a.nim", "b.nim")
    check ide.closeProject()

  test "Save As gives the active file its new name":
    let ws = makeFolder("save_as", [("main.nim", "echo 1\n"), ("docs/a.md", "# a\n")])
    check ide.openFolder(ws)
    let ed = ide.openWorkspaceFile(ws / "docs/a.md")
    ed.edit("# b\n")
    check ide.saveAs("b.md")
    check ide.activeEditor.unitName == "docs/b.md"
    check readFile(ws / "docs/b.md") == "# b\n"
    check not fileExists(ws / "docs/a.md")
    check ide.closeProject()
    check errors.len == 0

  test "Local History compares and restores files that are not Nim":
    let ws = makeFolder("history", [("main.nim", "echo 1\n"), ("README.md", "one\n")])
    check ide.openFolder(ws)
    let ed = ide.openWorkspaceFile(ws / "README.md")
    for text in ["two\n", "three\n"]:
      ed.edit(text)
      check ide.trySave(ed)
    let vs = ide.historyOf(ed)
    check vs.len == 2
    check ide.historyRows(ed, vs)[1].file == "README.md"
    check ide.historyAct(ed, vs[1], haCompare).ok
    let restored = ide.historyAct(ed, vs[1], haRestore)
    check restored.ok and "README.md" in restored.msg
    check ed.code.text == "two\n"
    check ide.historyAct(ed, vs[1], haOpen).ok
    check ide.activeEditor.isExternal and ide.activeEditor.code.language == "markdown"
    check ide.trySave(ed)
    check ide.closeProject()
    check errors.len == 0

  test "without a main file the last Nim tab runs, also behind another file":
    let ws = makeFolder("no_main", [("src/a.nim", "echo 1\n"), ("src/b.nim", "echo 2\n"), ("notes.txt", "x\n")])
    check ide.openFolder(ws)
    discard ide.openWorkspaceFile(ws / "src/a.nim")
    ide.lsp.docs.setLen 1                    # a restart of the server forgets its documents
    discard ide.openWorkspaceFile(ws / "src/b.nim")
    check ide.lsp.docs.len == 1
    ide.lsp.docs.setLen 0
    check ide.project.mainFile == "src/b.nim"
    check ide.projectTree.nodeOf("src/b.nim").text == "b.nim [main]"
    check ide.projectTree.nodeOf("src/a.nim").text == "a.nim"
    discard ide.openWorkspaceFile(ws / "notes.txt")
    check ide.project.mainFile == "src/b.nim"
    check ide.closeEditor(ide.editorOf("src/b.nim"))
    discard ide.openWorkspaceFile(ws / "src/a.nim")
    discard ide.openWorkspaceFile(ws / "notes.txt")
    check ide.project.mainFile == "src/a.nim"
    check ide.renameFolderFile("src/a.nim", "c.nim")
    check ide.project.mainFile == "src/c.nim"
    check ide.projectTree.nodeOf("src/c.nim").text == "c.nim [main]"
    discard ide.openWorkspaceFile(ws / "src/c.nim")
    removeFile(ws / "src/c.nim")
    discard ide.openWorkspaceFile(ws / "notes.txt")
    check not ide.project.hasMainFile()                # its tab is open, the file is gone
    check ide.closeEditor(ide.editorOf("src/c.nim"), promptSave = false)
    check ide.closeProject()

  test "only changes the Files panel shows make the folder be read again":
    let ws = makeFolder("watch", [("main.nim", "echo 1\n"), ("bin/tool", "x\n")])
    let outside = makeFolder("watch_outside", [("o.txt", "x\n")])
    check ide.openFolder(ws)
    proc rereads(rel: string): bool =
      ide.project.folderIndex.truncated = true            # a scan clears it
      ide.watchPendingPaths = @[ws / rel]
      ide.flushFileWatch()
      result = not ide.project.folderIndex.truncated
    check not rereads("main.nim")
    writeFile(ws / "bin/tool2", "x\n")
    check not rereads("bin/tool2")
    when defined(posix):
      createSymlink(outside, ws / "dirlink")
      createSymlink(outside / "o.txt", ws / "o.txt")
      check not rereads("dirlink") and not rereads("o.txt")
    createDir(ws / "build")
    check not rereads("build")
    removeDir(ws / "build")
    writeFile(ws / "build", "a file, so it is listed\n")
    check rereads("build")
    writeFile(ws / "new.nim", "echo 2\n")
    check rereads("new.nim")
    removeFile(ws / "new.nim")
    check rereads("new.nim")
    check ide.closeProject()

  test "the main file opens with its form when the folder is opened":
    let src = root / "main_src"
    discard newApplicationProject(src, "MainSrc")
    let ws = makeFolder("main_form", [("main.nim", readFile(src / "unit1.nim")),
                                      ("unit1.nif", readFile(src / "unit1.nif"))])
    check ide.openFolder(ws)
    check ide.activeEditor.unitName == "main.nim"
    check ide.activeEditor.isForm and ide.activeEditor.hasDesigner
    check ide.closeProject()

  test "renaming or deleting a form file turns its open unit into plain code":
    let src = root / "form_src"
    discard newApplicationProject(src, "FormSrc")
    for verb in ["rename", "delete"]:
      let ws = makeFolder("form_" & verb, [("unit1.nim", readFile(src / "unit1.nim")),
                                           ("unit1.nif", readFile(src / "unit1.nif")),
                                           ("other.nim", "discard\n")])
      check ide.openFolder(ws)
      let ed = ide.openWorkspaceFile(ws / "unit1.nim")
      check ed.isForm and ed.hasDesigner
      ed.edit(ed.code.text & "# mine\n")
      if verb == "rename": check ide.renameFolderFile("unit1.nif", "old.nif")
      else: check ide.deleteFolderFile("unit1.nif")
      check "# mine" in readFile(ws / "unit1.nim")       # Save was the answer
      let now = ide.editorOf("unit1.nim")
      check now != nil and not now.isForm
      check now.vanishedFiles.len == 0
      check not fileExists(ws / "unit1.nif")
      check ide.closeProject()
    check errors.len == 0

  when defined(posix):
    test "rename and delete refuse a symbolic link and leave its target alone":
      let ws = makeFolder("links", [("main.nim", "echo 1\n"), ("src/util.nim", "discard\n")])
      createSymlink(ws / "src/util.nim", ws / "link.nim")
      check ide.openFolder(ws)
      check not ide.deleteFolderFile("link.nim")
      check not ide.renameFolderFile("link.nim", "other.nim")
      check errors.len == 2 and "symbolic link" in errors[0] and "symbolic link" in errors[1]
      check symlinkExists(ws / "link.nim") and fileExists(ws / "src/util.nim")
      check ide.closeProject()

    test "delete looks again after its prompt":
      let ws = makeFolder("swap", [("main.nim", "echo 1\n"), ("lib/a.nim", "discard\n")])
      let outside = makeFolder("swap_outside", [("a.nim", "precious\n")])
      check ide.openFolder(ws)
      let ask = ide.askTrash
      ide.askTrash = proc(unitName: string, files: seq[string]): bool =
        removeDir(ws / "lib")
        createSymlink(outside, ws / "lib")
        true
      check not ide.deleteFolderFile("lib/a.nim")
      ide.askTrash = ask
      check fileExists(outside / "a.nim")
      check ide.closeProject()

    test "Recreate refuses a folder replaced by a link out of the workspace":
      let ws = makeFolder("gone_link", [("main.nim", "echo 1\n"), ("lib/util.nim", "discard\n")])
      let outside = makeFolder("gone_outside", [("keep.txt", "x\n")])
      check ide.openFolder(ws)
      let ed = ide.openWorkspaceFile(ws / "lib/util.nim")
      ed.edit("echo 2\n")
      removeDir(ws / "lib")
      createSymlink(outside, ws / "lib")
      missingAnswer = mcRecreate
      check not ide.trySave(ed)
      check not fileExists(outside / "util.nim")
      check errors.len == 1
      check ide.closeEditor(ed, promptSave = false)
      check ide.closeProject()

ide.close()
removeDir(root)
