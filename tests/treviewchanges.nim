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

shutdownGitDiff()
ide.close()
removeDir root
