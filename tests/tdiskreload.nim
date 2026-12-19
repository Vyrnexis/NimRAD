## Idle disk-change polling (`checkDiskChanges`): an editor without unsaved edits
## takes a file that someone else changed on disk (another editor, `git checkout`,
## a coding agent), one with unsaved edits keeps them and says so once.
import std/[unittest, os, strutils, times]
import nimvcl
import ide/[mainform, project, uniteditor, session, bookmarks, fileio]
import std/sha1

if not existsEnv("SDL_VIDEO_DRIVER"): putEnv("SDL_VIDEO_DRIVER", "offscreen")
putEnv("SDL_RENDER_DRIVER", "software")

let root = expandFilename(getTempDir()) / ("nimrad-diskreload-" & $getCurrentProcessId())
removeDir root
createDir root

Application.init()
let ide = newIdeForm(settingsFile = root / "settings.json", diskCheckDelay = 0.0)
ide.showWindow(1000, 700)

var errors: seq[string]
ide.showError = proc(text: string) = errors.add text
ide.askSave = proc(unitName: string): SaveChoice = scCancel
ide.askMissing = proc(unitName: string, files: seq[string]): MissingChoice = mcCancel

proc bump(path: string) =
  ## Another program wrote `path` a while ago: a different time even on a coarse clock.
  setLastModificationTime(path, getLastModificationTime(path) + initDuration(seconds = 5))

proc rewrite(path, text: string) =
  writeFile(path, text)
  bump path

const extText = "## outside\nproc one*() = discard\nproc two*() = discard\n"

suite "idle disk-change polling":
  test "a project to work in":
    check ide.newApplication(root / "Proj", "Proj")
    check ide.editors.len > 0
    check ide.openUnit("unit1") != nil
    ide.sync()

  test "nothing changed: nothing happens":
    check ide.checkDiskChanges(force = true) == 0
    for e in ide.editors: check e.diskChanged == (nim: false, nfm: false)

  test "an unmodified unit takes the new .nim, the caret stays, it is not modified":
    let ed = ide.openUnit("unit1")
    let path = ide.project.nimPathOf(ide.project.units[ide.project.findUnit("unit1")])
    let old = readFile(path)
    ed.code.caretPos = (2, 1)
    check not ed.modified
    rewrite(path, old & "\nproc agentMadeThis*() = discard\n")
    check ed.diskChanged.nim
    check not ed.diskChanged.nfm
    check ide.checkDiskChanges(force = true) == 1
    check "agentMadeThis" in ed.code.text
    check not ed.modified
    check ed.code.caretPos == (2, 1)
    check ide.status.panels[ord spMessage].text == "Reloaded unit1 from disk"
    check ed.diskChanged == (nim: false, nfm: false)
    check ide.checkDiskChanges(force = true) == 0        # up to date now

  test "the caret is clamped when the new text is shorter":
    let ed = ide.openUnit("unit1")
    let path = ide.project.nimPathOf(ide.project.units[ide.project.findUnit("unit1")])
    ed.code.caretPos = (ed.code.lineCount - 1, 0)
    rewrite(path, "import nimvcl\n")
    check ide.checkDiskChanges(force = true) == 1
    check ed.code.text == "import nimvcl\n"
    check ed.code.caretPos.line <= ed.code.lineCount - 1
    check ed.code.caretPos.col <= ed.code.lineAt(ed.code.caretPos.line).len
    check not ed.modified

  test "an unmodified form takes the new form file: components, tree and inspector follow":
    let ed = ide.openUnit("unit1")
    check ed.isForm and ed.hasDesigner
    let nfmPath = ide.project.nfmPathOf(ide.project.units[ide.project.findUnit("unit1")])
    let gen = ed.designGen
    check ed.componentTree.len == 1
    var structure = 0
    let before = ed.onStructureChanged
    ed.onStructureChanged = proc(e: UnitEditor) =
      inc structure
      before(e)
    let nfm = readFile(nfmPath)
    let at = nfm.rfind(")")
    rewrite(nfmPath, nfm[0 ..< at] &
            "\n  (object :Button9 Button (left 10) (top 12) (caption \"Hi\"))" & nfm[at .. ^1])
    check ed.diskChanged.nfm
    check ide.checkDiskChanges(force = true) == 1
    var names: seq[string]
    for (c, _) in ed.componentTree: names.add c.name
    check "Button9" in names
    check ed.designGen > gen
    check structure > 0
    check not ed.modified and not ed.designModified
    check ide.status.panels[ord spMessage].text == "Reloaded unit1 from disk"
    ide.sync()
    var inTree = false
    for c in ide.treeComps:
      if c.name == "Button9": inTree = true
    check inTree
    check ed.diskChanged == (nim: false, nfm: false)
    # the baseline is the bytes that were validated and built, committed on success
    check ed.diskStamps.nfm == fileStamp(nfmPath)
    check ed.diskDigests.nfm == ($secureHash(readFile(nfmPath))).toLowerAscii
    check errors.len == 0

  test "a form file that cannot be loaded leaves the form alone":
    let ed = ide.openUnit("unit1")
    let nfmPath = ide.project.nfmPathOf(ide.project.units[ide.project.findUnit("unit1")])
    let gen = ed.designGen
    let good = readFile(nfmPath)
    rewrite(nfmPath, "(.nif27)\n(form :Broken NoSuchClassAtAll)\n")
    check ide.checkDiskChanges(force = true) == 0
    check ed.hasDesigner and ed.loadError == ""
    check ed.designGen == gen
    var names: seq[string]
    for (c, _) in ed.componentTree: names.add c.name
    check "Button9" in names
    check ide.checkDiskChanges(force = true) == 0        # not tried again until it changes
    check ide.editors.find(ed) >= 0
    # The rejected file is still foreign: saving a form edit must notice it.
    check ed.viewFormAsText()
    ed.formText.text = ed.formText.text.replace("\"Hi\"", "\"Mine\"")
    ed.formText.modified = true
    check ed.viewFormAsForm() and ed.designModified
    check nfmPath.extractFilename in ed.changedOnDisk
    check not ed.diskChanged.nfm                         # (retry suppression only)
    ed.reloadFromDisk(nim = false, nfm = true)           # discard the edit again
    rewrite(nfmPath, good)                                # the other program finished
    check ide.checkDiskChanges(force = true) == 1
    check ed.designGen > gen

  test "a unit whose file is gone is left alone":
    let ed = ide.openUnit("unit1")
    let path = ide.project.nimPathOf(ide.project.units[ide.project.findUnit("unit1")])
    let text = ed.code.text
    let keep = readFile(path)
    removeFile path
    check not ed.diskChanged.nim
    check ide.checkDiskChanges(force = true) == 0
    check ed.code.text == text
    check ed.vanishedFiles == @[path]                     # a save asks first (see below)
    writeFile(path, keep)
    bump path

  test "a modified unit keeps its edits and is told about once per change":
    let ed = ide.openUnit("unit1")
    let path = ide.project.nimPathOf(ide.project.units[ide.project.findUnit("unit1")])
    ed.code.insertAt((0, 0), "# mine\n")
    check ed.modified
    let mine = ed.code.text
    ide.say "quiet"
    rewrite(path, "# theirs\n")
    check ide.checkDiskChanges(force = true) == 0
    check ed.code.text == mine and ed.modified
    check ide.status.panels[ord spMessage].text == "unit1 changed on disk (unsaved edits kept)"
    ide.say "quiet"
    check ide.checkDiskChanges(force = true) == 0
    check ide.status.panels[ord spMessage].text == "quiet"       # same stamp: not again
    # another change on disk: told again
    rewrite(path, "# theirs, again!\n")
    check ide.checkDiskChanges(force = true) == 0
    check ide.status.panels[ord spMessage].text == "unit1 changed on disk (unsaved edits kept)"
    check ed.code.text == mine
    # saving asks (the file is not the one read) and the answer wins
    var asked = 0
    ide.askOverwrite = proc(text: string): bool =
      inc asked
      true
    check ide.trySave(ed)
    check asked == 1
    check readFile(path) == mine
    check not ed.modified
    check ed.diskChanged == (nim: false, nfm: false)

  test "a modified code view does not hold back the form (and the other way round)":
    let ed = ide.openUnit("unit1")
    let u = ide.project.units[ide.project.findUnit("unit1")]
    ed.code.insertAt((0, 0), "# mine\n")
    let nfm = readFile(ide.project.nfmPathOf(u))
    rewrite(ide.project.nfmPathOf(u), nfm.replace("Button9", "Button8"))
    check ide.checkDiskChanges(force = true) == 1
    var names: seq[string]
    for (c, _) in ed.componentTree: names.add c.name
    check "Button8" in names
    check ed.code.text.startsWith("# mine\n")
    check ed.modified
    discard ide.trySave(ed)

  test "throttled by diskCheckDelay":
    let ed = ide.openUnit("unit1")
    let path = ide.project.nimPathOf(ide.project.units[ide.project.findUnit("unit1")])
    ide.diskCheckDelay = 3600.0
    rewrite(path, "# slow\n")
    ide.lastDiskCheck = epochTime()
    check ide.checkDiskChanges() == 0                     # looked a moment ago
    check ed.code.text != "# slow\n"
    ide.lastDiskCheck = epochTime() - 7200
    check ide.checkDiskChanges() == 1                     # long enough ago
    check ed.code.text == "# slow\n"
    # `force` ignores the delay
    rewrite(path, "# forced\n")
    check ide.checkDiskChanges() == 0
    check ide.checkDiskChanges(force = true) == 1
    check ed.code.text == "# forced\n"
    ide.diskCheckDelay = 0.0
    rewrite(path, "# zero\n")
    check ide.checkDiskChanges() == 1                     # delay 0: every idle
    check ed.code.text == "# zero\n"

  test "an external read-only tab follows its file and stays read-only":
    let extDir = root / "lib"
    createDir extDir
    let extFile = extDir / "outside.nim"
    writeFile(extFile, extText)
    let ed = ide.openExternalFile(extFile)
    check ed != nil and ed.isExternal
    ed.code.caretPos = (1, 5)
    let gen = ed.code.model.version
    rewrite(extFile, extText & "proc three*() = discard\n")
    check ed.diskChanged.nim
    check ide.checkDiskChanges(force = true) == 1
    check "proc three" in ed.code.text
    check ed.code.readOnly
    check not ed.modified
    check ed.code.caretPos == (1, 5)
    check ed.code.model.version != gen
    check ide.status.panels[ord spMessage].text == "Reloaded outside.nim [RO] from disk"
    check ed.diskChanged == (nim: false, nfm: false)
    check ed.changedOnDisk.len == 0
    # its file gone: the tab keeps what it has
    removeFile extFile
    check ide.checkDiskChanges(force = true) == 0
    check "proc three" in ed.code.text

  test "an inherited form is rebuilt on its ancestor's new form file":
    let anc = ide.openUnit("unit1")
    let kid = ide.newInheritedForm("unit1")
    check kid != nil
    ide.saveAll()
    let kidName = kid.unitName
    var kidNames: seq[string]
    for (c, _) in kid.componentTree: kidNames.add c.name
    check "Button8" in kidNames
    let u = ide.project.units[ide.project.findUnit("unit1")]
    let nfm = readFile(ide.project.nfmPathOf(u))
    check "Button8" in nfm
    let gen = kid.designGen
    rewrite(ide.project.nfmPathOf(u), nfm.replace("Button8", "Button7"))
    check ide.checkDiskChanges(force = true) >= 1
    kidNames.setLen 0
    for (c, _) in kid.componentTree: kidNames.add c.name
    check "Button7" in kidNames and "Button8" notin kidNames
    check kid.designGen > gen
    check not kid.modified
    check ide.editorOf(kidName) == kid
    check errors.len == 0

  test "auto-reload keeps numbered bookmarks on the lines that stay; undo brings the others back":
    let ed = ide.openUnit("unit1")
    check ed != nil
    let u = ide.project.units[ide.project.findUnit("unit1")]
    let nimFile = ide.project.nimPathOf(u)
    rewrite(nimFile, "# line 0\n# line 1\n# line 2\n# line 3\n# line 4\n")
    check ide.checkDiskChanges(force = true) == 1
    ed.bookmarks.set(3, 2)
    ed.bookmarks.set(7, 4)
    check ed.bookmarks.lineOf(3) == 2
    check ed.bookmarks.lineOf(7) == 4
    # reload with fewer lines (3 lines: 0..2): the reload is one undo step, slot 3 stays on
    # line 2, slot 7's line is gone with it and comes back with the undo
    rewrite(nimFile, "# zero\n# one\n# two")
    check ide.checkDiskChanges(force = true) == 1
    check ed.bookmarks.lineOf(3) == 2
    check ed.bookmarks.lineOf(7) == -1
    check ed.code.hasMarker(2, MarkerKind.mkBookmark)
    check ed.code.undo()
    check ed.bookmarks.lineOf(3) == 2
    check ed.bookmarks.lineOf(7) == 4

  test "a reload that must load the file as a whole clamps numbered bookmarks":
    let ed = ide.openUnit("unit1")
    let u = ide.project.units[ide.project.findUnit("unit1")]
    let nimFile = ide.project.nimPathOf(u)
    check ed.reloadFromDisk()                  # the undo above left the text unsaved
    check not ed.modified
    rewrite(nimFile, "# line 0\n# line 1\n# line 2\n# line 3\n# line 4\n")
    check ide.checkDiskChanges(force = true) == 1
    ed.bookmarks.set(3, 2)
    ed.bookmarks.set(7, 4)
    rewrite(nimFile, "# zero\r\n# one\r\n# two")      # CRLF: the history is dropped
    check ide.checkDiskChanges(force = true) == 1
    check ed.bookmarks.lineOf(3) == 2
    check ed.bookmarks.lineOf(7) == 2
    check ed.code.hasMarker(2, MarkerKind.mkBookmark)
    check not ed.code.model.canUndo

suite "files removed outside the IDE":
  var kidName = ""
  var ed: UnitEditor
  var nimP, nfmP: string

  proc setup() =
    ed = ide.openUnit("unit1")
    let u = ide.project.units[ide.project.findUnit("unit1")]
    nimP = ide.project.nimPathOf(u)
    nfmP = ide.project.nfmPathOf(u)
    check ed.modified == false

  proc vanish() =
    removeFile nimP
    removeFile nfmP

  test "a loaded unit that vanishes is told apart from a new unsaved one":
    setup()
    check ed.vanishedFiles.len == 0
    vanish()
    check ed.vanishedFiles.len == 2

  test "Save All and F9 do not silently recreate the files; Cancel keeps them gone":
    var asked = 0
    ide.askMissing = proc(unitName: string, files: seq[string]): MissingChoice =
      inc asked
      mcCancel
    check not ide.saveAll()
    check asked >= 1
    check not fileExists(nimP) and not fileExists(nfmP)
    ide.askMissing = nil                                  # no hook: Cancel
    check not ide.saveAll()
    check not fileExists(nimP) and not fileExists(nfmP)

  test "the idle poll asks once per loss":
    var asked = 0
    ide.askMissing = proc(unitName: string, files: seq[string]): MissingChoice =
      inc asked
      mcCancel
    discard ide.checkDiskChanges(force = true)
    discard ide.checkDiskChanges(force = true)
    check asked == 1
    check not fileExists(nimP)

  test "Recreate writes the source and the form again":
    ide.askMissing = proc(unitName: string, files: seq[string]): MissingChoice = mcRecreate
    check ide.saveAll()
    check fileExists(nimP) and fileExists(nfmP)
    check ed.vanishedFiles.len == 0

  test "Locate restores a copy and the editor takes it":
    let keep = readFile(nimP)
    vanish()
    let copy = root / "elsewhere.nim"
    writeFile(copy, keep & "\n# located\n")
    ide.askMissing = proc(unitName: string, files: seq[string]): MissingChoice = mcLocate
    ide.pickFile = proc(title: string, filters: seq[(string, string)]): string =
      if title.endsWith(nimP.extractFilename): copy else: ""
    discard ide.trySave(ed)
    check not fileExists(nfmP)               # the form was not located: nothing invented
    removeFile nimP
    ide.pickFile = proc(title: string, filters: seq[(string, string)]): string =
      if title.endsWith(nimP.extractFilename): copy
      else: root / "elsewhere.nif"
    writeFile(root / "elsewhere.nif", "(.nif27)\n")
    discard ide.trySave(ed)
    check fileExists(nimP)
    ide.pickFile = nil

  test "Locate never replaces a file that came back while the picker was open":
    vanish()
    errors.setLen 0
    let copy = root / "stale-copy.nim"
    writeFile(copy, "# the located copy\n")
    let theirs = "# restored by a branch switch\n"
    ide.askMissing = proc(unitName: string, files: seq[string]): MissingChoice = mcLocate
    ide.pickFile = proc(title: string, filters: seq[(string, string)]): string =
      if title.endsWith(nimP.extractFilename):
        writeFile(nimP, theirs)               # it is back before the user chose
        copy
      else: ""
    check not ide.trySave(ed)
    ide.pickFile = nil
    check readFile(nimP) == theirs
    check errors.len == 1 and "on disk again" in errors[0]
    check not fileExists(nimP & ".tmp")
    for f in walkFiles(nimP.parentDir / "*.tmp"): check false
    errors.setLen 0
    removeFile nimP                           # as the next tests expect it

  test "Close drops the tab without writing anything":
    let n = ide.editors.len
    vanish()
    ide.askMissing = proc(unitName: string, files: seq[string]): MissingChoice = mcClose
    discard ide.checkDiskChanges(force = true)
    check ide.editors.len == n - 1
    check not fileExists(nimP) and not fileExists(nfmP)
    ide.askMissing = proc(unitName: string, files: seq[string]): MissingChoice = mcCancel


removeDir root
