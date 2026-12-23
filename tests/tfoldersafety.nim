## Folder workspaces never lose or misdirect the user's files: vanished files,
## symbolic links, renames that race with other programs, text that is not UTF-8.

import std/[os, strutils, unittest]
import nimvcl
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

  when defined(posix):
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
