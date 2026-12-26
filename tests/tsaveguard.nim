## A save replaces a file only when it is still the one the editor read or wrote,
## checked right before the replacement (not just before formatting, and by the
## bytes, not only by size and time).
import std/[os, strutils, tempfiles, times]
import nimvcl
import ide/[mainform, project, uniteditor, session, fileio, ideeditors, projectcommands]

# canonical, as the project folder is (macOS: /var is /private/var)
let root = canonicalPath(createTempDir("nimrad-saveguard-", ""))
Application.init()
Application.reraiseErrors = true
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
  # the cheap pre-check sees nothing (same size and time) ...
  doAssert fileStamp(path) == ed.diskStamps.nim
  doAssert ed.changedOnDisk.len == 0
  # ... the bytes are compared before the user is asked, and they stop the save
  doAssert not ide.trySave(ed)
  doAssert prompts.len == 1 and "unit1.nim changed on disk" in prompts[0]
  doAssert readFile(path) == theirs
  doAssert ed.modified
  # an approved retry succeeds (it used to fail for good with "changed on disk")
  answer = true
  doAssert ide.trySave(ed)
  doAssert prompts.len == 2
  doAssert readFile(path).startsWith("# mine")
  doAssert not ed.modified
  doAssert errors.len == 0

block changeDuringPrompt:
  reset()
  ed.code.insertAt((0, 0), "# mine\n")
  writeFile(path, "# theirs\n")
  setLastModificationTime(path, getLastModificationTime(path) + initDuration(seconds = 5))
  let later = "# theirs, changed while the prompt was open\n"
  ide.askOverwrite = proc(text: string): bool =
    prompts.add text
    writeFile(path, later)           # not what the answer was about
    true
  doAssert not ide.trySave(ed)
  doAssert readFile(path) == later
  doAssert ed.modified
  doAssert errors.len == 1 and "changed on disk" in errors[0]
  ide.askOverwrite = proc(text: string): bool =
    prompts.add text
    answer

block largeFileChangedDuringPrompt:
  reset()
  ed.code.insertAt((0, 0), "# mine\n")
  let fixed = fromUnix(1_700_000_000)
  let prefix = repeat('x', DigestBytes)
  writeFile(path, prefix & "a")
  setLastModificationTime(path, fixed)
  ide.askOverwrite = proc(text: string): bool =
    prompts.add text
    writeFile(path, prefix & "b")
    setLastModificationTime(path, fixed)
    true
  doAssert not ide.trySave(ed)
  doAssert prompts.len == 1 and ed.modified
  doAssert errors.len == 1 and "changed on disk" in errors[0]
  doAssert readFile(path) == prefix & "b"
  doAssert ed.diskConflicts.len == 1
  ed.acceptDiskState(ed.diskConflicts)
  doAssert ed.diskConflicts.len == 0
  ide.askOverwrite = proc(text: string): bool =
    prompts.add text
    answer
  doAssert ide.trySave(ed)
  doAssert prompts.len == 1

block secondFileChangedDuringPrompt:
  reset()
  let u = ide.project.units[ide.project.findUnit("unit1")]
  let nfmPath = ide.project.nfmPathOf(u)
  let nfmOriginal = readFile(nfmPath)
  doAssert ed.viewFormAsText()
  ed.formText.text = ed.formText.text & " "
  ed.formText.modified = true
  doAssert ed.viewFormAsForm()
  ed.code.insertAt((0, 0), "# mine\n")
  writeFile(path, "# theirs\n")
  setLastModificationTime(path, getLastModificationTime(path) + initDuration(seconds = 5))
  let nfmLater = nfmOriginal & "\n; theirs, changed while the prompt was open\n"
  ide.askOverwrite = proc(text: string): bool =
    prompts.add text
    doAssert nfmPath.extractFilename notin text   # the prompt did not name it
    writeFile(nfmPath, nfmLater)
    setLastModificationTime(nfmPath, getLastModificationTime(nfmPath) + initDuration(seconds = 9))
    true
  doAssert not ide.trySave(ed)
  doAssert readFile(nfmPath) == nfmLater
  doAssert readFile(path) == "# theirs\n"
  doAssert ed.modified
  ide.askOverwrite = proc(text: string): bool =
    prompts.add text
    answer
  writeFile(nfmPath, nfmOriginal)
  ed.reloadFromDisk(nim = true, nfm = true)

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

block publishedFormReplacedBeforeCodeFails:
  reset()
  let u = ide.project.units[ide.project.findUnit("unit1")]
  let nfmPath = ide.project.nfmPathOf(u)
  let nfmOriginal = readFile(nfmPath)
  doAssert ed.viewFormAsText()
  ed.formText.text = ed.formText.text & " "
  ed.formText.modified = true
  doAssert ed.viewFormAsForm()
  doAssert ed.designModified
  ed.code.insertAt((0, 0), "# mine\n")
  let foreign = nfmOriginal & "\n; another program replaced the form just after it was saved\n"
  atomicWriteHook = proc(p: string) =
    if p == path:
      atomicWriteHook = nil
      writeFile(nfmPath, foreign)
      raise newException(IOError, "code write failed")
  doAssert not ide.trySave(ed)
  doAssert readFile(nfmPath) == foreign
  doAssert ed.designModified            # the form was not on disk as saved: still unsaved
  doAssert ed.modified
  doAssert errors.len == 1 and "code write failed" in errors[0] and "unit1.nif on disk is not what was saved" in errors[0]
  atomicWriteHook = nil
  writeFile(nfmPath, nfmOriginal)
  ed.reloadFromDisk(nim = true, nfm = true)

when defined(posix):
  block formatOnSaveRoundTrip:
    # a real format-on-save: the unit goes through an external formatter (a stand-in
    # `nph` found on PATH) and is saved with its BOM and CRLF; neither that save nor
    # the next one finds a conflict with what the first one wrote
    reset()
    let bin = root / "fakebin"
    createDir bin
    writeFile(bin / "nph", "#!/bin/sh\nsed 's/foo/bar/g' \"$1\" > \"$1.tmp\" && mv \"$1.tmp\" \"$1\"\n")
    setFilePermissions(bin / "nph", {fpUserRead, fpUserWrite, fpUserExec})
    let oldPath = getEnv("PATH")
    putEnv("PATH", bin & ":" & oldPath)
    defer: putEnv("PATH", oldPath)
    ide.settings.formatter = "nph"
    ide.settings.formatOnSave = true
    defer:
      ide.settings.formatOnSave = false
    writeFile(path, "\xEF\xBB\xBFlet foo = 1\r\nlet other = 2\r\n")
    ed.reloadFromDisk(nim = true, nfm = false)
    ed.showCode()                        # a form's code is formatted from the code view only
    doAssert canFormat(ed)
    ed.code.insertAt((1, 0), "echo foo\n")
    doAssert ed.modified
    doAssert ide.trySave(ed)
    doAssert readFile(path) == "\xEF\xBB\xBFlet bar = 1\r\necho bar\r\nlet other = 2\r\n"
    doAssert not ed.modified and prompts.len == 0 and errors.len == 0
    doAssert fileStamp(path) == ed.diskStamps.nim
    # the baseline is what the save wrote: another save needs no overwrite answer
    ed.code.insertAt((0, 0), "# again, foo\n")
    doAssert ide.trySave(ed)
    doAssert readFile(path) == "\xEF\xBB\xBF# again, bar\r\nlet bar = 1\r\necho bar\r\nlet other = 2\r\n"
    doAssert not ed.modified and prompts.len == 0 and errors.len == 0

atomicWriteHook = nil

block tabClosedBehindTheQuestion:
  writeFile(root / "a.txt", "a")
  let first = ide.openExternalFile(root / "a.txt")
  doAssert first != nil
  discard ide.newForm()
  let changed = ide.activeEditor
  changed.code.insertAt((0, 0), "# changed\n")
  doAssert changed.modified and changed != first and changed != ed
  let before = ide.editors.len
  let prev = ide.askSave
  ide.askSave = proc(name: string): SaveChoice =
    doAssert ide.closeEditor(first)
    scDiscard
  doAssert ide.closeEditor(changed)
  ide.askSave = prev
  doAssert ide.editors.len == before - 2 and ide.sheets.len == ide.editors.len
  doAssert first notin ide.editors and changed notin ide.editors and ed in ide.editors
  # the tab itself is closed behind the question: Save has nothing to save any more
  writeFile(root / "b.txt", "b")
  let gone = ide.openExternalFile(root / "b.txt")
  gone.code.insertAt((0, 0), "changed")
  ide.askSave = proc(name: string): SaveChoice =
    doAssert ide.closeEditor(gone, promptSave = false)
    scSave
  doAssert ide.closeEditor(gone)
  ide.askSave = prev
  doAssert readFile(root / "b.txt") == "b"

doAssert ide.closeProject()
removeDir root
echo "ok"
