## Read-only tabs of files outside the project (Go to Definition into nimvcl or
## the standard library, a traceback line in a library unit): `openExternalFile`,
## `jumpTo`, `jumpToLocation`, and that such a tab is never saved, never asks to
## be saved and is not remembered in the session.
import std/[unittest, os, strutils]
import nimvcl
import ide/[mainform, session, project, ideconfig, uniteditor, lspproto, actions]

if not existsEnv("SDL_VIDEO_DRIVER"): putEnv("SDL_VIDEO_DRIVER", "offscreen")
putEnv("SDL_RENDER_DRIVER", "software")

let root = expandFilename(getTempDir()) / ("nimrad-external-" & $getCurrentProcessId())
removeDir root
createDir root

Application.init()
let ide = newIdeForm(settingsFile = root / "settings.json")
ide.showWindow(1000, 700)

var
  errors: seq[string]
  asked: seq[string]
ide.showError = proc(text: string) = errors.add text
ide.askSave = proc(unitName: string): SaveChoice =
  asked.add unitName
  scCancel

# a file outside the project, with a non-ASCII line to check the UTF-16 column
let extDir = root / "lib" / "deps"
createDir extDir
let extFile = extDir / "outside.nim"
const extText = "## outside\nproc äb*(x: int): int =\n  x + 1\n\nproc other*() = discard\n"
writeFile(extFile, extText)

suite "external read-only tabs":
  test "a project to work in":
    check ide.newApplication(root / "Proj", "Proj")
    check ide.project != nil
    check ide.editors.len > 0

  test "openExternalFile opens a read-only tab":
    let before = ide.editors.len
    let ed = ide.openExternalFile(extFile)
    check ed != nil
    check ed.isExternal
    check ed.externalPath == normalizedPath(absolutePath(extFile))
    check ed.unitName == "outside.nim [RO]"
    check not ed.isForm
    check not ed.hasDesigner
    check ed.code.readOnly
    check ed.code.text == extText
    check not ed.modified
    check ide.editors.len == before + 1
    check ide.activeEditor == ed
    check ide.sheets[ide.editors.high].caption == "outside.nim [RO]"
    check errors.len == 0

  test "a preloaded tab shows the bytes it was given, without reading the file again":
    let other = extDir / "preloaded.nim"
    writeFile(other, "# what is on disk now\n")
    let ed = ide.openExternalFile(other, "kept [RO]", "# what was checked\r\n", preloaded = true)
    check ed != nil and ed.isExternal and ed.code.readOnly
    check ed.code.text == "# what was checked\n"
    check not ed.modified
    discard ide.closeEditor(ed)

  test "the same file again reuses the tab, however its path is spelled":
    let before = ide.editors.len
    let a = ide.openExternalFile(extFile)
    let b = ide.openExternalFile(extDir / ".." / "deps" / "outside.nim")
    check a == b
    check ide.editors.len == before
    check ide.openExternalFile(root / "missing.nim") == nil
    check ide.editors.len == before

  test "typing does nothing and the editor stays unmodified":
    let ed = ide.openExternalFile(extFile)
    check not ed.code.insertAt((0, 0), "xx")
    check ed.code.text == extText
    check not ed.modified
    check not ed.editCode(proc(s: string): string = s & "x")
    check ed.code.text == extText

  test "actions: Save and the editing commands are off, the read-only ones stay":
    let ed = ide.openExternalFile(extFile)
    ide.sync()
    check ide.activeEditor == ed
    for id in [aSave, aSaveAs, aCut, aPaste, aDelete, aUndo, aRedo, aRemoveFromProject,
               aToggleView, aCodeTemplate, aCodeComplete]:
      check not ide.acts[id].enabled
    for id in [aCopy, aSelectAll, aFind, aGotoLine, aGotoDef, aClose]:
      check ide.acts[id].enabled
    # a project unit brings Save back
    discard ide.openUnit(ide.project.units[0].name)
    ide.sync()
    check ide.acts[aSave].enabled

  test "save is a safe no-op":
    let ed = ide.openExternalFile(extFile)
    ed.save()
    check ide.trySave(ed)
    ide.saveEditor(ed)
    ide.saveActive()
    check ide.saveAll()
    check readFile(extFile) == extText
    check ed.changedOnDisk.len == 0
    check errors.len == 0

  test "it is not remembered in the session":
    let ed = ide.openExternalFile(extFile)
    check ide.activeEditor == ed
    ide.rememberOpenUnits()
    let s = ide.settings.sessionOf(ide.project.filePath)
    check s.units.len > 0
    for u in s.units: check "[RO]" notin u
    check s.active.len == 0 or "[RO]" notin s.active

  test "jumpTo opens a file outside the project at the line and column":
    ide.sync()
    check ide.jumpTo(extFile, 3, 3)
    let ed = ide.activeEditor
    check ed.isExternal
    check ed.code.caretPos == (2, 2)
    check not ide.jumpTo(root / "nowhere.nim", 1, 1)
    # not a source file: still refused
    writeFile(root / "notes.txt", "x")
    check not ide.jumpTo(root / "notes.txt", 1, 1)

  test "jumpToLocation (Go to Definition) opens it, columns in UTF-16":
    let ed0 = ide.openExternalFile(extFile)
    let n = ide.editors.len
    ide.jumpToLocation(LspLocation(file: extFile, line: 1, col: 6))   # the `b` after `ä` (one UTF-16 unit)
    check ide.editors.len == n                                       # the tab was reused
    let ed = ide.activeEditor
    check ed == ed0
    check ed.code.caretPos.line == 1
    check ed.code.caretPos.col == 7                                    # bytes: `proc ` and the two of `ä`
    ide.jumpToLocation(LspLocation(file: root / "gone.nim", line: 0, col: 0))
    check ide.activeEditor == ed                                       # only a message

  test "closing it does not ask":
    let before = asked.len
    let ed = ide.openExternalFile(extFile)
    check ide.closeEditor(ed)
    check asked.len == before
    check ide.editors.find(ed) < 0
    check ide.activeEditor != nil

  test "closing the project closes the external tabs too":
    discard ide.openExternalFile(extFile)
    check ide.closeProject()
    check ide.editors.len == 0
    check ide.project == nil
    # and a file can be shown without any project
    let ed = ide.openExternalFile(extFile)
    check ed != nil and ed.isExternal
    check ide.closeEditor(ed)

removeDir root
