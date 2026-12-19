## A save replaces a file only when it is still the one the editor read or wrote,
## checked right before the replacement (not just before formatting, and by the
## bytes, not only by size and time).
import std/[os, strutils, tempfiles, times]
import nimvcl
import ide/[mainform, project, uniteditor, session, fileio]

let root = createTempDir("nimrad-saveguard-", "")
Application.init()
Application.reraiseDefects = true
let ide = newIdeForm(settingsFile = root / "settings.json", diskCheckDelay = 3600)
ide.showWindow(1200, 800)
var errors: seq[string]
ide.showError = proc(text: string) = errors.add text
ide.askSave = proc(name: string): SaveChoice = scDiscard
ide.askMissing = proc(name: string, files: seq[string]): MissingChoice = mcCancel
var prompts: seq[string]
var answer = false
ide.askOverwrite = proc(text: string): bool =
  prompts.add text
  answer

let dir = root / "Guard"
doAssert ide.newApplication(dir, "Guard")
let ed = ide.openUnit("unit1")
let path = dir / "unit1.nim"
let original = readFile(path)

proc reset() =
  errors.setLen 0
  prompts.setLen 0
  answer = false
  atomicWriteHook = nil
  writeFile(path, original)
  ed.reloadFromDisk(nim = true, nfm = false)

block sameSizeAndTime:
  reset()
  let fixed = fromUnix(1_700_000_000)         # whole seconds survive any clock's resolution
  setLastModificationTime(path, fixed)
  ed.reloadFromDisk(nim = true, nfm = false)
  ed.code.insertAt((0, 0), "# mine\n")
  var theirs = original
  theirs[theirs.high - 1] = if theirs[theirs.high - 1] == 'X': 'Y' else: 'X'
  writeFile(path, theirs)
  setLastModificationTime(path, fixed)
  # the pre-check sees nothing (same size and time) ...
  doAssert fileStamp(path) == ed.diskStamps.nim
  doAssert ed.changedOnDisk.len == 0
  # ... the bytes still stop the save
  doAssert not ide.trySave(ed)
  doAssert readFile(path) == theirs
  doAssert ed.modified
  doAssert errors.len == 1 and "changed on disk" in errors[0]

block changeDuringFormat:
  reset()
  ed.code.insertAt((0, 0), "# mine\n")
  doAssert ed.modified
  let theirs = "# theirs, written while the IDE formats and saves\n" & original
  atomicWriteHook = proc(p: string) =
    atomicWriteHook = nil
    if p == path: writeFile(path, theirs)
  doAssert not ide.trySave(ed)
  doAssert readFile(path) == theirs
  doAssert ed.modified and ed.code.text.startsWith("# mine")
  doAssert errors.len == 1 and "changed on disk" in errors[0]

block approvedOverwriteStillSaves:
  reset()
  ed.code.insertAt((0, 0), "# mine\n")
  let theirs = "# theirs\n"
  writeFile(path, theirs)
  setLastModificationTime(path, getLastModificationTime(path) + initDuration(seconds = 5))
  answer = true
  doAssert ide.trySave(ed)
  doAssert prompts.len == 1
  doAssert readFile(path).startsWith("# mine")
  doAssert not ed.modified

block changeAfterApprovalStops:
  reset()
  ed.code.insertAt((0, 0), "# mine\n")
  writeFile(path, "# theirs\n")
  setLastModificationTime(path, getLastModificationTime(path) + initDuration(seconds = 5))
  answer = true
  let later = "# theirs, once more\n"
  atomicWriteHook = proc(p: string) =
    atomicWriteHook = nil
    if p == path: writeFile(path, later)
  doAssert not ide.trySave(ed)
  doAssert readFile(path) == later
  doAssert ed.modified

block missingFileIsOnlyMade:
  reset()
  ed.code.insertAt((0, 0), "# mine\n")
  removeFile path
  ide.askMissing = proc(name: string, files: seq[string]): MissingChoice = mcRecreate
  let theirs = "# restored by a branch switch\n"
  atomicWriteHook = proc(p: string) =
    atomicWriteHook = nil
    if p == path: writeFile(path, theirs)
  doAssert not ide.trySave(ed)
  doAssert readFile(path) == theirs
  doAssert ed.modified
  ide.askMissing = proc(name: string, files: seq[string]): MissingChoice = mcCancel

atomicWriteHook = nil
doAssert ide.closeProject()
removeDir root
echo "ok"
