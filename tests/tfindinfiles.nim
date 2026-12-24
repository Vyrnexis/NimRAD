import std/[unittest, os, strutils, sequtils, monotimes, times]
import nimvcl
import ide/[project, findinfiles, findjob, mainform, ideform, findcmds, messagespanel, uniteditor,
            ideeditors, projectcommands, session]

if not existsEnv("SDL_VIDEO_DRIVER"): putEnv("SDL_VIDEO_DRIVER", "offscreen")
putEnv("SDL_RENDER_DRIVER", "software")

let root = expandFilename(getTempDir()) / ("nimrad-fif-" & $getCurrentProcessId())

removeDir root
createDir root
let dir = root / "app"
createDir dir

proc put(rel, text: string) =
  createDir parentDir(dir / rel)
  writeFile(dir / rel, text)

put "app.nim", "import unit1\nlet Needle = 1\nlet needle2 = 2\n"
put "unit1.nim", "proc NeedleProc() = discard\n# a needle here and a needle there\n"
put "unit1.nif", "(.nif27)\n(form :Form1 Form\n  (caption \"needle\"))\n"
put "old.nfm", "object Form3: Form\n  caption = 'needle'\nend\n"       # retired: not searched
put "unit2.nif", "(.nif27)\n(form :Form2 Form\n  (caption \"needle\"))\n"
put "other/extra.nim", "var needle = 3\n"
put "build/out.nim", "var needle = 4\n"
put "build/nimcache/gen.nim", "var needle = 5\n"
put ".hidden/h.nim", "var needle = 6\n"
put "notes.txt", "needle\n"
put "big.nim", "x\n".repeat(10) & "needle\n"
let p = Project(filePath: dir / "app.nimproj", name: "app", mainFile: "app.nim",
                outputDir: "build", units: @[ProjectUnit(name: "unit1", nimPath: "unit1.nim")])

discard p.addBuildProfile("Inactive", outputDir = "artifacts/bin", nimcacheDir = "caches/other")
put "artifacts/bin/generated.nim", "var needle = 7\n"
put "caches/other/generated.nim", "var needle = 8\n"

proc rel(f: string): string = f.relativePath(dir).replace('\\', '/')
proc lines(r: FindResult): seq[string] = r.hits.mapIt(it.file.rel & ":" & $it.line)

suite "find in files":
  test "the files of the two scopes":
    check p.projectFiles(fsUnits).map(rel) == @["app.nim", "unit1.nim"]
    check p.projectFiles(fsFolder).map(rel) == @["app.nim", "big.nim", "other/extra.nim",
                                                 "unit1.nif", "unit1.nim", "unit2.nif"]

  test "case, whole word and a line only once":
    let files = p.projectFiles(fsUnits)
    var o = FindOptions(text: "needle")
    check findInFiles(files, o).lines == @["app.nim:2", "app.nim:3", "unit1.nim:1", "unit1.nim:2"]
    o.caseSensitive = true
    check findInFiles(files, o).lines == @["app.nim:3", "unit1.nim:2"]
    o = FindOptions(text: "needle", wholeWord: true)
    let r = findInFiles(files, o)
    check r.lines == @["app.nim:2", "unit1.nim:2"] and r.files == 2 and r.scanned == 2
    check r.hits[1].col == 5 and r.hits[1].text == "# a needle here and a needle there"

  test "regular expression, and a bad one":
    let files = p.projectFiles(fsFolder)
    var o = FindOptions(text: r"^var\s+needle\s*=", regex: true)
    check findInFiles(files, o).lines == @["other/extra.nim:1"]
    o = FindOptions(text: "(", regex: true)
    let r = findInFiles(files, o)
    check r.error.len > 0 and r.hits.len == 0
    check findInFiles(files, FindOptions(text: "")).hits.len == 0

  test "the form files are searched in the folder scope":
    let r = findInFiles(p.projectFiles(fsFolder), FindOptions(text: "needle", caseSensitive: true))
    check "unit1.nif:3" in r.lines and "unit2.nif:3" in r.lines
    check not r.lines.anyIt(it.startsWith("old.nfm"))
    check not r.lines.anyIt(it.startsWith("build/") or it.startsWith(".hidden"))

  test "an edited text replaces the file, big files are skipped, hits are capped":
    let files = p.projectFiles(fsUnits)
    let edit = proc(f: string, text: var string): bool =
      if f.extractFilename == "app.nim":
        text = "nothing\nNEEDLE\n"
        return true
    check findInFiles(files, FindOptions(text: "needle"), edit).lines ==
      @["app.nim:2", "unit1.nim:1", "unit1.nim:2"]
    put "huge.nim", "needle\n".repeat(MaxFileSize div 7 + 10)
    let r = findInFiles(@[dir / "huge.nim", dir / "app.nim"], FindOptions(text: "needle"))
    check r.skipped == 1 and r.scanned == 1
    put "many.nim", "needle\n".repeat(MaxHits + 50)
    let m = findInFiles(@[dir / "many.nim"], FindOptions(text: "needle"))
    check m.truncated and m.hits.len == MaxHits
    removeFile dir / "huge.nim"
    removeFile dir / "many.nim"

  test "an edited text belongs to the file it names, not to its spelling":
    when defined(posix):
      # `lnk/..` is the parent of the link's target to the system, not `dir`.
      let ext = root / "elsewhere"
      createDir ext / "inner"
      writeFile(ext / "app.nim", "var needle = 9\n")
      createSymlink(ext / "inner", dir / "lnk")
      var input = searchInput(p, FindOptions(text: "needle"))
      input.addBuffer(dir & "/lnk/../app.nim", "nothing\n", skCode)
      var text = ""
      check not input.editedText()(dir / "app.nim", text)
      check input.editedText()(ext / "app.nim", text) and text == "nothing\n"
      removeFile dir / "lnk"
      removeDir ext

  test "an edited unit whose file is gone is still searched":
    let gone = Project(filePath: dir / "gone.nimproj", name: "gone", mainFile: "gone.nim")
    for scope in [fsUnits, fsFolder]:
      var input = searchInput(gone, FindOptions(text: "token", scope: scope))
      input.addBuffer(gone.mainPath, "token", skCode)
      input.replaceWith("item")
      let r = searchProject(input)
      check r.sources.len == 1 and r.sources[0].file == gone.mainPath
      check r.skipped == 0 and not r.incomplete

  test "symbolic links are followed once, unreadable folders are skipped":
    when defined(posix):
      let ext = root / "outside"
      createDir ext
      writeFile(ext / "linked.nim", "var needle = 7\n")
      createSymlink(ext, dir / "lnk")                        # a linked folder
      createSymlink(ext / "linked.nim", dir / "alias.nim")  # a linked file
      createSymlink(dir, dir / "other" / "loop")             # a loop back to the top
      createDir dir / "locked"
      writeFile(dir / "locked" / "secret.nim", "var needle = 8\n")
      setFilePermissions(dir / "locked", {})
      let files = p.projectFiles(fsFolder).map(rel)
      setFilePermissions(dir / "locked", {fpUserRead, fpUserWrite, fpUserExec})
      check "alias.nim" in files and "lnk/linked.nim" in files
      # Replacing never walks through a folder link (a junction on Windows).
      var input = searchInput(p, FindOptions(text: "needle", scope: fsFolder))
      input.replaceWith("pin")
      let r = searchProject(input)
      check r.hits.len > 0 and not r.hits.anyIt(it.file.rel.startsWith("lnk/"))
      check not r.sources.anyIt(it.file.rel.startsWith("lnk/"))
      check not files.anyIt(it.startsWith("other/loop"))
      check files.len == files.deduplicate.len
      removeFile dir / "lnk"
      removeFile dir / "alias.nim"
      removeFile dir / "other" / "loop"
      removeDir dir / "locked"

  test "the output folder is skipped however its path is spelled":
    when defined(posix):
      let alias = root / "app-alias"
      createSymlink(dir, alias)
      let q = Project(filePath: p.filePath, name: p.name, mainFile: p.mainFile, units: p.units,
                      outputDir: alias / "sub" / ".." / "build")  # the same folder through a link
      let files = q.projectFiles(fsFolder).map(rel)
      removeFile alias
      check not files.anyIt(it.startsWith("build/"))
      check "other/extra.nim" in files

  test "folder scope respects .gitignore":
    put ".gitignore", "ignored/\n*.gen.nim\n!keep.gen.nim\n"
    put "ignored/skip.nim", "var needle = 9\n"
    put "auto.gen.nim", "var needle = 10\n"
    put "keep.gen.nim", "var needle = 11\n"
    let files = p.projectFiles(fsFolder).map(rel)
    removeFile dir / ".gitignore"
    removeFile dir / "auto.gen.nim"
    removeFile dir / "keep.gen.nim"
    removeDir dir / "ignored"
    check "keep.gen.nim" in files
    check "auto.gen.nim" notin files
    check "ignored/skip.nim" notin files
    check "app.nim" in files

suite "find in files in the IDE":
  Application.init()
  let ide = newIdeForm(settingsFile = root / "settings.json")
  ide.showWindow(1360, 860)
  ide.showError = proc(text: string) = discard
  let proj = root / "ide"
  doAssert ide.newApplication(proj, "ide")
  let nif = proj / "unit1.nif"

  proc run(text: string, scope = fsFolder) =
    discard ide.findInFilesRun(FindOptions(text: text, scope: scope))

  proc waitForSearch() =
    let deadline = getMonoTime() + initDuration(seconds = 60)
    while findJobRunning() and getMonoTime() < deadline:
      Application.processMessages(5)
    doAssert not findJobRunning()
    doAssert not ide.messages.cancelSearchButton.visible

  proc captions(): seq[string] =
    for i in 0 ..< ide.messages.searchList.items.count:
      result.add ide.messages.searchList.items[i].caption

  test "pending text of the form text view is found before saving, F8 opens the line":
    let e = ide.openUnit("unit1")
    check e.viewFormAsText()
    let t = e.formText.text
    check "(caption \"Form1\")" in t
    e.formText.text = ""
    e.formText.modified = true
    check e.textPending
    let cleared = searchProject(ide.searchInput(FindOptions(text: "Form1", scope: fsFolder), true))
    check cleared.sources.allIt(it.file != nif)
    check cleared.hits.allIt(it.file != nif)
    e.formText.text = t.replace("(caption \"Form1\")", "(caption \"Zebrafish\")")
    e.formText.modified = true
    check e.modified and e.textPending
    check "Zebrafish" notin readFile(nif)
    let o = FindOptions(text: "Zebrafish", scope: fsFolder)
    let sources = searchProject(ide.searchInput(o, true)).sources
    require sources.len == 1
    check sources[0].kind == skFormText and sources[0].original == e.formText.text
    ide.startFindInFiles(o)
    waitForSearch()
    check ide.messages.searchHits.len == 1
    check ide.messages.searchHits[0].file.extractFilename == "unit1.nif"
    check ide.messages.searchHits[0].text.contains("Zebrafish")
    e.showCode()                                  # leave the text view, F8 brings it back
    check ide.nextMessage()
    check ide.activeEditor.textViewVisible
    let c = ide.activeEditor.formText
    check c.lineAt(c.caretPos.line).contains("Zebrafish")
    check c.caretPos.line + 1 == ide.messages.searchHits[0].line

  test "the unsaved design is found before saving":
    let e = ide.openUnit("unit1")
    check e.viewFormAsText()
    e.formText.text = e.formText.text.replace("Zebrafish", "Quokka")
    e.formText.modified = true
    check e.viewFormAsForm()
    check not e.textPending and e.designModified
    check "Quokka" notin readFile(nif)
    let o = FindOptions(text: "Quokka", scope: fsFolder)
    let sources = searchProject(ide.searchInput(o, true)).sources
    require sources.len == 1
    check sources[0].kind == skDesign and sources[0].original == e.pendingFormText
    ide.startFindInFiles(o)
    waitForSearch()
    check ide.messages.searchHits.len == 1
    check ide.messages.searchHits[0].file.extractFilename == "unit1.nif"
    run "Zebrafish"
    check ide.messages.searchHits.len == 0        # the replaced pending text is gone
    e.save()
    check "Quokka" in readFile(nif)
    run "Quokka"
    check ide.messages.searchHits.len == 1        # the file, after the save

  test "skipped files are reported even without a hit":
    writeFile(proj / "bigfile.nim", "x\n".repeat(MaxFileSize div 2 + 10))
    run "no-such-word-anywhere"
    check ide.messages.searchHits.len == 0
    check captions().anyIt("Nothing found" in it and "skipped" in it)
    removeFile proj / "bigfile.nim"

  test "search keeps the build messages and reveals the hidden dock":
    ide.messages.setFilterKind(mfErrors)
    ide.messages.feed "a.nim(3, 5) Error: boom"
    ide.messages.finish()
    ide.messages.addOutput "raw"
    let out0 = ide.messages.output.lines.text
    ide.pnlMessages.hide()
    check ide.pnlMessages.state == dpHidden
    run "Form1"
    check ide.pnlMessages.state != dpHidden
    check ide.messages.root.activePageIndex == SearchPage
    check ide.messages.errorCount == 1 and ide.messages.msgs.len == 1
    check ide.messages.output.lines.text == out0
    check ide.messages.searchHits.len >= 1
    check ide.messages.filterKind == mfErrors
    ide.messages.setFilterKind(mfAll)
    ide.messages.clear()

  test "the command snapshots code before edits and does not steal the active tab":
    let ed = ide.openUnit("unit1")
    let old = ed.code.text
    ed.code.text = old & "\n# snapcode snapcode"
    ed.code.modified = true
    ide.askFindInFiles = proc(o: var FindOptions): bool =
      o = FindOptions(text: "snapcode")
      true
    check ide.findInFilesCommand()
    check findJobRunning() and ide.messages.cancelSearchButton.visible
    check ide.messages.searchHits.len == 0
    ed.code.text = old
    ide.messages.root.activePageIndex = 1
    waitForSearch()
    check ide.messages.root.activePageIndex == 1
    require ide.messages.searchHits.len == 1
    check ide.messages.searchHits[0].text == "# snapcode snapcode"

  test "a later request, cancellation and a different search own their results":
    let m = ide.messages
    let o = FindOptions(text: "Quokka", scope: fsFolder)
    ide.startFindInFiles(o)
    ide.startFindInFiles(FindOptions(text: "absent___", scope: fsFolder))
    waitForSearch()
    check m.searchHits.len == 0 and captions().anyIt("Nothing found" in it)
    ide.startFindInFiles(o)
    m.cancelSearchButton.onClick(m.cancelSearchButton)
    waitForSearch()
    check captions() == @["Find in Files: cancelled"]
    ide.startFindInFiles(o)
    discard m.beginSearch()
    m.addSearchNote("another request")
    waitForSearch()
    check captions() == @["another request"]
    ide.startFindInFiles(o)
    run "absent___"
    waitForSearch()
    check m.searchHits.len == 0 and captions().anyIt("Nothing found" in it)

  test "closing the project invalidates queued replies":
    ide.startFindInFiles(FindOptions(text: "Quokka", scope: fsFolder))
    check ide.closeProject()
    waitForSearch()
    check ide.project == nil and captions().len == 0
    shutdownFindJob()

removeDir root
