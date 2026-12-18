## Workspace transactions with real editors and files, including failures at
## the atomic write boundary. No language server or interactive dialogs.
import std/[assertions, os, strutils]
import nimvcl
import ide/[mainform, session, ideform, uniteditor, codecmds, fileio, occurrences, gitdiff]

let root = canonicalPath(getTempDir()) / ("nimrad-review-" & $getCurrentProcessId())
removeDir root
createDir root
Application.init()
let ide = newIdeForm(settingsFile = root / "settings.json")
ide.showWindow(1200, 760)
var errors: seq[string]
ide.showError = proc(msg: string) = errors.add msg
ide.askSave = proc(name: string): SaveChoice = scDiscard
let dir = root / "Demo"
doAssert ide.newApplication(dir, "Demo")

let
  first = dir / "first.nim"
  second = dir / "second.nim"
  active = dir / "unit1.nim"
  raw = "\xEF\xBB\xBFlet token* = \"é😃\"\r\necho token\r\n"
  other = "echo \"😃\", token\r\n"
  src = "echo token\n"
for (path, content) in [(first, raw), (second, other)]:
  writeFile(path, content)
  doAssert ide.addToProject(path)
  let tab = ide.editorOf(path.splitFile.name)
  if tab != nil: doAssert ide.closeEditor(tab, promptSave = false)
let ed = ide.openUnit("unit1")
ed.showCode()
ed.code.text = src
let saved = readFile(active)

proc span(line, col: int): TextEditSpan =
  TextEditSpan(line: line, col: col, endLine: line, endCol: col + 5, newText: "item")
let plans = @[
  FileRenamePlan(file: first, edits: @[span(0, 4), span(1, 5)]),
  FileRenamePlan(file: second, edits: @[span(0, other.find("token"))]),
  FileRenamePlan(file: active, edits: @[span(0, 5)])]

proc apply(): tuple[files, edits: int] = ide.applyRenamePlans(plans, "token", "item")

block changedDuringWrite:
  atomicWriteHook = proc(path: string) =
    if path == second: writeFile(second, other & "# someone else\n")
  doAssert apply() == (0, 0)
  atomicWriteHook = nil
  doAssert readFile(first) == raw and readFile(second) == other & "# someone else\n"
  doAssert ed.code.text == src and readFile(active) == saved
  doAssert "restored" in errors[^1]
  writeFile(second, other)

block staleEditorAfterDiskWrite:
  atomicWriteHook = proc(path: string) =
    if path == second and ed.code.text == src: ed.code.insertAt((0, 0), "#")
  doAssert apply() == (0, 0)
  atomicWriteHook = nil
  doAssert readFile(first) == raw and readFile(second) == other
  doAssert ed.code.text == "#" & src
  ed.code.undo()
  doAssert ed.code.text == src

block rollbackPreservesNewerWrites:
  atomicWriteHook = proc(path: string) =
    if path == second:
      writeFile(first, "newer")
      raise newException(IOError, "disk full")
  doAssert apply() == (0, 0)
  atomicWriteHook = nil
  doAssert "could not restore first.nim" in errors[^1]
  doAssert readFile(first) == "newer" and readFile(second) == other
  doAssert ed.code.text == src
  writeFile(first, raw)

block preservesEncoding:
  doAssert apply() == (3, 4)
  doAssert readFile(first) == raw.replace("token", "item")
  doAssert readFile(second) == other.replace("token", "item")
  doAssert ed.code.text == "echo item\n" and readFile(active) == saved

proc unchanged() =
  doAssert ed.code.text == src and readFile(active) == saved
  doAssert readFile(first) == raw and readFile(second) == other

proc changed() =
  doAssert ed.code.text == "echo item\n" and readFile(active) == saved
  doAssert readFile(first) == raw.replace("token", "item")
  doAssert readFile(second) == other.replace("token", "item")

block ordinaryAndSharedHistory:
  ed.code.insertAt((0, 0), "#")
  ide.activeControl = ed.code
  ide.pressKey('z'.key, {ssCtrl})
  changed()
  ide.pressKey('z'.key, {ssCtrl})
  unchanged()
  ide.pressKey('z'.key, {ssCtrl, ssShift})
  changed()
  ide.pressKey('y'.key, {ssCtrl})
  doAssert ed.code.text == "#echo item\n"
  ide.editUndo()
  changed()

block blockedAndFailedUndo:
  writeFile(first, "newer")
  ide.editUndo()
  doAssert readFile(first) == "newer" and ed.code.text == "echo item\n"
  writeFile(first, raw.replace("token", "item"))
  atomicWriteHook = proc(path: string) =
    if path == second: raise newException(IOError, "disk full")
  ide.editUndo()
  changed()
  atomicWriteHook = nil
  ide.editUndo()
  unchanged()
  writeFile(second, "newer")
  ide.editRedo()
  doAssert readFile(second) == "newer" and ed.code.text == src
  writeFile(second, other)
  ide.editRedo()
  changed()
  ide.editUndo()
  unchanged()

block multipleOpenBuffers:
  let peer = ide.openUnit("second")
  let peerBefore = peer.code.text
  peer.showCode()
  doAssert apply() == (3, 4)
  doAssert peer.code.text == peerBefore.replace("token", "item")
  doAssert readFile(second) == other
  ed.code.insertAt((0, 0), "#")
  ide.editUndo()  # cannot undo through unreviewed typing in a peer
  doAssert peer.code.text == peerBefore.replace("token", "item")
  doAssert ed.code.text == "#echo item\n"
  ide.openUnit("unit1").showCode()
  ide.editUndo()
  doAssert ed.code.text == "echo item\n"
  ide.editUndo()
  unchanged()
  doAssert peer.code.text == peerBefore
  ide.editRedo()
  doAssert peer.code.text == peerBefore.replace("token", "item")
  doAssert ed.code.text == "echo item\n"
  ide.openUnit("second").showCode()
  ide.editUndo()
  unchanged()

shutdownGitDiff()
ide.close()
removeDir root
