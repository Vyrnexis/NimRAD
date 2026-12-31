## Test scoped AI edits through native ChangeReview, partial acceptance,
## Git-free coordinated undo/redo, validation, failures and conflicts.
when defined(checkAiTrust):
  static: doAssert not defined(nimradTrustAll)

when defined(linux) and not defined(nimradNoAi):
  import std/[assertions, json, os, strutils, tempfiles, times]
  import nimvcl
  import ide/[aiedits, changebatch, fileio, ideconfig, ideform, mainform,
              replaceinfiles, session, trustcmds, uniteditor]

  proc hunkJson(items: openArray[tuple[path, oldText, newText: string]]): string =
    var arr = newJArray()
    for (p, o, n) in items:
      arr.add(%*{"path": p, "old": o, "new": n})
    result = $arr

  proc expectValueError(body: proc()) =
    var raised = false
    try:
      body()
    except ValueError:
      raised = true
    doAssert raised, "Expected ValueError"

  proc run() =
    let root = createTempDir("aiedits-", "")
    defer: removeDir(root)
    let prefs = root / "settings.json"
    var settings = defaultSettings()
    settings.lspEnabled = false
    doAssert settings.saveSettings(prefs)
    Application.init()
    let ide = newIdeForm(settingsFile = prefs)
    ide.trustUnknown = false
    ide.askSave = proc(name: string): SaveChoice = scDiscard
    var errors: seq[string] = @[]
    ide.showError = proc(text: string) = errors.add(text)
    ide.showWindow(1000, 700)

    let folder = root / "Demo"
    doAssert ide.newApplication(folder, "Demo")
    doAssert not dirExists(folder / ".git")

    let ed = ide.activeEditor()
    let activePath = ed.watchedFiles()[0]
    let activeRel = relPosix(activePath, folder)
    let activeDiskOrig = readFile(activePath)
    let activeUnsaved = "proc alpha*() = echo 1\nproc beta*() = echo 2\nlet msg = \"é🐱\"\n"
    ed.code.text = activeUnsaved
    ed.code.modified = true
    ed.code.model.breakGroup()

    createDir(folder / "sub")
    let closedRel = "sub/closed.nim"
    let closedPath = folder / closedRel
    let closedOrig = "\xEF\xBB\xBF# header\r\nproc one*() = echo 10\r\nproc two*() = echo 20\r\n"
    writeFile(closedPath, closedOrig)

    let closed2Rel = "sub/second.nim"
    let closed2Path = folder / closed2Rel
    let closed2Orig = "let secondVal* = 100\r\n"
    writeFile(closed2Path, closed2Orig)

    let refs = "@file " & activeRel & "\n@file " & closedRel & "\n@file " & closed2Rel

    # 1. Off-by-default and trust gates.
    expectValueError(proc() = discard ide.captureEdits(refs))
    ide.settings.aiEnabled = true
    ide.saveSettings()
    ide.applyPrivacy()
    ide.trustFolder(folder, false)
    expectValueError(proc() = discard ide.captureEdits(refs))
    ide.trustFolder(folder)

    # 2. captureEdits attachment restrictions.
    writeFile(folder / "note.txt", "hello\n")
    writeFile(folder / "hidden.nim", "let x = 1\n")
    writeFile(folder / "secret.nim", "let apiKey = \"sk-proj-1234567890abcdefghij\"\n")
    writeFile(folder / "big.nim", "a".repeat(65 * 1024))
    writeFile(folder / "badutf8.nim", "\xff\xfe\n")
    writeFile(folder / "nul.nim", "a\0b\n")
    writeFile(folder / "linksrc.nim", "let v = 1\n")
    createSymlink(folder / "linksrc.nim", folder / "sym.nim")
    createSymlink(prefs, folder / "escape.nim")
    createHardlink(folder / "linksrc.nim", folder / "hard.nim")
    createDir(folder / ".secrets")
    writeFile(folder / ".secrets/priv.nim", "let k = 1\n")
    writeFile(folder / ".aiignore", "hidden.nim\n")

    for badRef in [
      "",
      "   \n\t ",
      "@selection",
      "@symbol alpha",
      "@search alpha",
      "@diagnostics",
      "@form unit1.nif",
      "@schema Button",
      activeRel,
      "@file missing.nim",
      "@file note.txt",
      "@file unit1.nif",
      "@file " & activePath,
      "@file ../escape.nim",
      "@file sub/../" & closedRel,
      "@file ./" & closedRel,
      "@file sub//closed.nim",
      "@file sub\\closed.nim",
      "@file sub/",
      "@file " & closedRel & "\n@file " & closedRel,
      "@file hidden.nim",
      "@file sym.nim",
      "@file escape.nim",
      "@file hard.nim",
      "@file .secrets/priv.nim",
      "@file secret.nim",
      "@file big.nim",
      "@file badutf8.nim",
      "@file nul.nim",
      "@file " & activeRel & "\n@file hidden.nim"
    ]:
      doAssertRaises(ValueError): discard ide.captureEdits(badRef)

    # Over attachment count limit (max 8).
    var manyRefs = ""
    for i in 1 .. 9:
      let name = "m" & $i & ".nim"
      writeFile(folder / name, "let v" & $i & " = " & $i & "\n")
      manyRefs.add("@file " & name & "\n")
    expectValueError(proc() = discard ide.captureEdits(manyRefs))
    for i in 1 .. 9:
      removeFile(folder / ("m" & $i & ".nim"))

    # Malformed .aiignore fails closed.
    writeFile(folder / ".aiignore", "hidden.nim\n[unterminated\n")
    expectValueError(proc() = discard ide.captureEdits("@file " & closedRel))
    writeFile(folder / ".aiignore", "hidden.nim\n")

    # External / read-only editor is rejected.
    let roPath = folder / "ro.nim"
    writeFile(roPath, "let ro = 1\n")
    let ext = ide.openExternalFile(roPath)
    doAssert ext != nil and ext.isExternal
    expectValueError(proc() = discard ide.captureEdits("@file ro.nim"))
    doAssert ide.closeEditor(ext, promptSave = false)
    removeFile(roPath)

    # Valid capture succeeds.
    let scope = ide.captureEdits(refs)
    ide.validateEdits(scope)

    # 3. prepareEdits strict JSON, uniqueness, overlap, bounds.
    let validReply = hunkJson([
      (activeRel, "proc alpha*() = echo 1", "proc alpha*() = echo 101"),
      (activeRel, "proc beta*() = echo 2", "proc beta*() = echo 202"),
      (closedRel, "proc one*() = echo 10\r\n", "proc one*() = echo 11\r\n"),
      (closedRel, "proc two*() = echo 20\r\n", "proc two*() = echo 22\r\n")
    ])

    for badReply in [
      "",
      "[]",
      "not json",
      "```json\n" & validReply & "\n```",
      validReply & " trailing",
      """{"path":"sub/closed.nim","old":"a","new":"b"}""",
      """[{"path":"sub/closed.nim","old":"one","new":"ONE","extra":"x"}]""",
      """[{"path":"sub/closed.nim","old":"one"}]""",
      """[{"path":"sub/closed.nim","old":"one","old":"two","new":"x"}]""",
      """[{"path":"sub/closed.nim","old":123,"new":"x"}]""",
      """[{"path":"sub/closed.nim","old":"one","new":null}]""",
      """[{"path":"sub/closed.nim","old":"","new":"x"}]""",
      """[{"path":"sub/closed.nim","old":"one","new":"one"}]""",
      """[{"path":"sub/closed.nim","old":"one\u0000","new":"x"}]""",
      """[{"path":"sub/closed.nim","old":"one","new":"x",}]""",
      """[{"path":"sub/closed.nim","old":"one","new":"x"},]""",
      """[{'path':'sub/closed.nim','old':'one','new':'x'}]""",
      """[{"path":"unattached.nim","old":"one","new":"x"}]""",
      """[{"path":"./sub/closed.nim","old":"one","new":"x"}]""",
      hunkJson([(closedRel, "NOT PRESENT", "x")]),
      hunkJson([(closedRel, "echo ", "print ")]),
      hunkJson([(closedRel, "proc one", "proc A"), (closedRel, "one*()", "B*()")]),
      hunkJson([(activeRel, "alpha", "A"), (activeRel, "echo 1\nproc beta", "echo 9\nproc beta")])
    ]:
      doAssertRaises(ValueError): discard ide.prepareEdits(scope, badReply)

    # Ambiguous overlapping occurrence ("aa" in "aaa").
    writeFile(folder / "aaa.nim", "let s = \"aaa\"\n")
    let aaaScope = ide.captureEdits("@file aaa.nim")
    expectValueError(proc() = discard ide.prepareEdits(aaaScope, hunkJson([("aaa.nim", "aa", "bb")])))
    removeFile(folder / "aaa.nim")

    for oldText in ["\xEF\xBB\xBF# header", "# header\r", "\nproc one"]:
      doAssertRaises(ValueError):
        discard ide.prepareEdits(scope, hunkJson([(closedRel, oldText, "oops")]))
    let lines = ide.prepareEdits(scope, hunkJson([(closedRel, "# header", "# a\n# b")]))
    doAssert lines.selectedBatch().targets[0].after == closedOrig.replace("# header", "# a\r\n# b")

    # Deletion hunk (empty new) works.
    let delPlan = ide.prepareEdits(scope, hunkJson([(closed2Rel, "let secondVal* = 100\r\n", "")]))
    doAssert delPlan.review.files.len == 1 and delPlan.review.files[0].changes == 1
    doAssert delPlan.selectedBatch().targets[0].after == ""

    # Over hunk count bound (> 64).
    var tooMany = newJArray()
    for i in 0 ..< 65:
      tooMany.add(%*{"path": closed2Rel, "old": "secondVal", "new": "v" & $i})
    expectValueError(proc() = discard ide.prepareEdits(scope, $tooMany))

    # Over hunk byte limit (> 64 KiB).
    let hugeNew = hunkJson([(closed2Rel, "secondVal", "x".repeat(65 * 1024))])
    expectValueError(proc() = discard ide.prepareEdits(scope, hugeNew))

    # 4. Partial acceptance (unsaved + closed) through native ChangeReview and Git-free undo.
    let plan = ide.prepareEdits(scope, validReply)
    doAssert plan.review.title == "AI Edits"
    doAssert plan.review.files.len == 2 and plan.review.totalChanges == 4
    var sawActive, sawClosed = false
    for f in plan.review.files:
      f.refresh()
      if f.path == activeRel:
        sawActive = true
        doAssert not f.onDisk and f.matches.len == 2
        doAssert f.matches[0].label.startsWith("1:1")
        doAssert f.matches[1].label.startsWith("2:1")
      elif f.path == closedRel:
        sawClosed = true
        doAssert f.onDisk and f.matches.len == 2
        doAssert f.matches[0].label.startsWith("2:1")
        doAssert f.matches[1].label.startsWith("3:1")
    doAssert sawActive and sawClosed

    # Modal ChangeReview cancel leaves everything untouched.
    block modalReview:
      let savedVersion = ed.code.model.version
      let savedStep = ed.code.model.undoTopId
      let oldLoop = modalLoopProc
      defer: modalLoopProc = oldLoop
      var reviews = 0
      modalLoopProc = proc(d: Form) =
        inc reviews
        d.syncMetrics()
        doAssert d.caption == "Review Changes - AI Edits"
        var tree: TreeView = nil
        for c in d.children:
          if c of TreeView: tree = TreeView(c)
        doAssert tree != nil and tree.checkboxes and tree.items.topCount == 2
        if reviews == 1:
          var key = keyEscape
          d.onKeyDown(d, key, {})
        else:
          # Uncheck 2nd hunk in active file and 1st hunk in closed file.
          tree.toggleCheck(tree.items[0].child(1))
          tree.toggleCheck(tree.items[1].child(0))
          d.modalResult = mrOk
      doAssert not ide.reviewChanges(plan.review)
      doAssert ed.code.text == activeUnsaved and ed.code.model.version == savedVersion
      doAssert ed.code.model.undoTopId == savedStep
      doAssert readFile(activePath) == activeDiskOrig
      doAssert readFile(closedPath) == closedOrig

      # Accept partial selection.
      doAssert ide.reviewChanges(plan.review)
    ide.validateEdits(scope)
    let partialBatch = plan.selectedBatch()
    doAssert partialBatch.count == 2 and partialBatch.targets.len == 2
    doAssert ide.applyBatch(partialBatch)
    let activeExpected = "proc alpha*() = echo 101\nproc beta*() = echo 2\nlet msg = \"é🐱\"\n"
    let closedExpected = "\xEF\xBB\xBF# header\r\nproc one*() = echo 10\r\nproc two*() = echo 22\r\n"
    doAssert ed.code.text == activeExpected and ed.code.modified
    doAssert readFile(activePath) == activeDiskOrig
    doAssert readFile(closedPath) == closedExpected

    # Git-free Undo & Redo across unsaved buffer and closed file.
    doAssert ide.undoCheckpoint(partialBatch) == ""
    doAssert ed.code.text == activeUnsaved and ed.code.modified
    doAssert readFile(activePath) == activeDiskOrig
    doAssert readFile(closedPath) == closedOrig

    ide.stepHistory(ed, redo = true)
    doAssert ed.code.text == activeExpected and ed.code.modified
    doAssert readFile(closedPath) == closedExpected

    # Intervening user edit in open buffer must be undone first.
    ed.code.insertAt((0, 0), "# user\n")
    doAssert ide.undoCheckpoint(partialBatch).len > 0
    doAssert ed.code.text == "# user\n" & activeExpected and readFile(closedPath) == closedExpected
    ide.stepHistory(ed, redo = false)
    doAssert ed.code.text == activeExpected and readFile(closedPath) == closedExpected
    ide.stepHistory(ed, redo = false)
    doAssert ed.code.text == activeUnsaved and readFile(closedPath) == closedOrig

    # 5. Disk-only partial acceptance (uncheck active editor completely).
    let scope2 = ide.captureEdits(refs)
    let plan2 = ide.prepareEdits(scope2, validReply)
    for f in plan2.review.files:
      if f.path == activeRel: f.setChecked(-1, false)
    doAssert plan2.review.totalChanges == 2
    let diskOnlyBatch = plan2.selectedBatch()
    doAssert diskOnlyBatch.targets.len == 1
    doAssert ide.applyBatch(diskOnlyBatch)
    doAssert ed.code.text == activeUnsaved
    doAssert readFile(closedPath) == "\xEF\xBB\xBF# header\r\nproc one*() = echo 11\r\nproc two*() = echo 22\r\n"
    ed.code.insertAt((0, 0), "# unrelated\n")
    doAssert ide.undoCheckpoint(diskOnlyBatch) == ""
    doAssert readFile(closedPath) == closedOrig and ed.code.text == "# unrelated\n" & activeUnsaved
    ide.stepHistory(ed, redo = false)
    doAssert readFile(closedPath) == closedOrig and ed.code.text == activeUnsaved

    # 6. Write failure rolls back closed writes and leaves open editor untouched.
    let scopeFail = ide.captureEdits(refs)
    let planFail = ide.prepareEdits(scopeFail, hunkJson([
      (activeRel, "proc alpha*() = echo 1", "proc alpha*() = echo 999"),
      (closedRel, "proc one*() = echo 10\r\n", "proc one*() = echo 999\r\n"),
      (closed2Rel, "let secondVal* = 100\r\n", "let secondVal* = 999\r\n")
    ]))
    let failVer = ed.code.model.version
    let failStep = ed.code.model.undoTopId
    errors.setLen(0)
    var writes: seq[string] = @[]
    atomicWriteHook = proc(path: string) =
      writes.add(path)
      if path == closed2Path:
        raise newException(IOError, "simulated disk full")
    let failOk = ide.applyBatch(planFail.selectedBatch())
    atomicWriteHook = nil
    doAssert not failOk
    doAssert writes == @[closedPath, closed2Path, closedPath]
    doAssert errors.len == 1 and "restored" in errors[0]
    doAssert ed.code.text == activeUnsaved and ed.code.model.version == failVer
    doAssert ed.code.model.undoTopId == failStep
    doAssert readFile(closedPath) == closedOrig and readFile(closed2Path) == closed2Orig

    # 7. Undo conflict preserves user's external edit and keeps the step.
    var forgetPrompts = 0
    ide.askForgetStep = proc(text, choice: string): bool =
      inc forgetPrompts
      doAssert "file changed on disk" in text
      false
    let scopeConflict = ide.captureEdits(refs)
    let planConflict = ide.prepareEdits(scopeConflict, validReply)
    doAssert ide.applyBatch(planConflict.selectedBatch())
    let externalDisk = closedExpected & "# external edit\r\n"
    writeFile(closedPath, externalDisk)
    errors.setLen(0)
    ide.stepHistory(ed, redo = false)
    doAssert forgetPrompts == 1
    doAssert readFile(closedPath) == externalDisk
    doAssert ed.code.text == "proc alpha*() = echo 101\nproc beta*() = echo 202\nlet msg = \"é🐱\"\n"
    # Resolve conflict by restoring the written bytes, then retry Undo.
    writeFile(closedPath, "\xEF\xBB\xBF# header\r\nproc one*() = echo 11\r\nproc two*() = echo 22\r\n")
    errors.setLen(0)
    ide.stepHistory(ed, redo = false)
    doAssert forgetPrompts == 1 and errors.len == 0
    doAssert ed.code.text == activeUnsaved and readFile(closedPath) == closedOrig

    # 8. validateEdits mutation-time checks.
    # Editor edited and undone back to identical text (version bumped).
    let sVer = ide.captureEdits("@file " & activeRel)
    ed.code.insertAt((0, 0), "#")
    ed.code.undo()
    doAssert ed.code.text == activeUnsaved
    expectValueError(proc() = ide.validateEdits(sVer))

    # Closed file touched (mtime/content changed).
    let sDisk = ide.captureEdits("@file " & closed2Rel)
    writeFile(closed2Path, "let secondVal* = 101\r\n")
    expectValueError(proc() = ide.validateEdits(sDisk))
    writeFile(closed2Path, closed2Orig)

    # Closed file touched to same bytes with new mtime.
    let sMtime = ide.captureEdits("@file " & closed2Rel)
    setLastModificationTime(closed2Path, getTime() + initDuration(seconds = 2))
    expectValueError(proc() = ide.validateEdits(sMtime))

    # Secret added to open buffer after capture.
    let sSec = ide.captureEdits("@file " & activeRel)
    ed.code.insertAt((0, 0), "let token = \"ghp_1234567890abcdefghij1234\"\n")
    expectValueError(proc() = ide.validateEdits(sSec))
    ed.code.undo()

    # .aiignore excludes file after capture.
    let sIgn = ide.captureEdits("@file " & closed2Rel)
    writeFile(folder / ".aiignore", "hidden.nim\nsub/second.nim\n")
    expectValueError(proc() = ide.validateEdits(sIgn))
    writeFile(folder / ".aiignore", "hidden.nim\n")

    # Closed file replaced with symlink after capture.
    let sSym = ide.captureEdits("@file " & closed2Rel)
    removeFile(closed2Path)
    createSymlink(folder / "linksrc.nim", closed2Path)
    expectValueError(proc() = ide.validateEdits(sSym))
    removeFile(closed2Path)
    writeFile(closed2Path, closed2Orig)

    # Closed file gains a hard link after capture.
    let sHard = ide.captureEdits("@file " & closed2Rel)
    let hardCopy = folder / "second_hard.nim"
    createHardlink(closed2Path, hardCopy)
    expectValueError(proc() = ide.validateEdits(sHard))
    removeFile(hardCopy)

    # Uninitialized scope fails closed.
    expectValueError(proc() = ide.validateEdits(EditScope()))

    # Apply-time conflict on closed file leaves open buffer untouched.
    let sApplyConflict = ide.captureEdits(refs)
    let pApplyConflict = ide.prepareEdits(sApplyConflict, validReply)
    writeFile(closedPath, closedOrig & "# concurrent\r\n")
    expectValueError(proc() = ide.validateEdits(sApplyConflict))
    errors.setLen(0)
    doAssert not ide.applyBatch(pApplyConflict.selectedBatch())
    doAssert errors.len == 1 and "file changed on disk" in errors[0]
    doAssert ed.code.text == activeUnsaved
    writeFile(closedPath, closedOrig)

    # Closed file opened in editor after capture.
    let sOpen = ide.captureEdits("@file " & closed2Rel)
    doAssert ide.addToProject(closed2Path)
    let opened = ide.openUnit("second")
    doAssert opened != nil
    expectValueError(proc() = ide.validateEdits(sOpen))
    doAssert ide.closeEditor(opened, promptSave = false)

    # Closing the unrelated anchor must leave disk-only recovery available.
    let checkpointScope = ide.captureEdits("@file " & closedRel)
    let closedPlan = ide.prepareEdits(checkpointScope, hunkJson([(closedRel, "one", "first")]))
    let checkpoint = closedPlan.selectedBatch()
    doAssert ide.applyBatch(checkpoint)
    ide.aiCheckpoint = checkpoint
    ide.detachHistory(ed, closing = true)
    doAssert ide.undoCheckpoint(checkpoint) == ""
    doAssert readFile(closedPath) == closedOrig
    ide.aiCheckpoint = nil

    # Several agents' edits are staged in memory, then planned as one change.
    # Insertions only, line endings and a BOM must survive the line diff.
    let bomPath = folder / "sub" / "bom.nim"
    let bomOrig = "\xEF\xBB\xBFlet b = 1\r\nlet c = 2\r\n"
    writeFile(bomPath, bomOrig)
    let staged = ide.captureEdits("@file sub/bom.nim\n@file " & closed2Rel & "\n@file " & activeRel)
    let unsaved = ed.code.text
    var files = staged.files()
    doAssert files[0] == ("sub/bom.nim", bomOrig) and files[2].text == unsaved
    let allowed = ["sub/bom.nim"]
    stageHunks(ide, files, allowed, hunkJson([("sub/bom.nim", "let c = 2", "let x = 3\nlet c = 4")]))
    doAssert files[0].text == "\xEF\xBB\xBFlet b = 1\r\nlet x = 3\r\nlet c = 4\r\n", files[0].text
    let before = files
    for reply in [hunkJson([(closed2Rel, closed2Orig, "x")]),       # Not its file.
        hunkJson([("sub/bom.nim", "let b = 1", "let q = 1"), ("sub/bom.nim", "missing", "x")]),
        hunkJson([("sub/bom.nim", "let b = 1", "let token = \"ghp_1234567890abcdefghij1234\"")]), "[]", "no"]:
      let bad = reply
      expectValueError(proc() = stageHunks(ide, files, allowed, bad))
      doAssert files == before
    files[0].text = files[0].text.replace("let b", "# top\r\nlet b")
    files[1].text = files[1].text & "# end\n"
    files[2].text = "# first line\n" & unsaved & "# last line\n"
    let combined = ide.prepareTexts(staged, files)
    doAssert combined.review.files.len == 3
    let merged = combined.selectedBatch()
    doAssert ide.applyBatch(merged)
    doAssert readFile(bomPath) == files[0].text, readFile(bomPath).escape()
    doAssert readFile(closed2Path) == files[1].text and ed.code.text == files[2].text, ed.code.text
    ide.aiCheckpoint = merged
    doAssert ide.undoCheckpoint(merged) == ""
    doAssert readFile(bomPath) == bomOrig and readFile(closed2Path) == closed2Orig and
      ed.code.text == unsaved
    ide.aiCheckpoint = nil
    let changedSince = ide.captureEdits("@file sub/bom.nim")
    writeFile(bomPath, bomOrig & "# mine\r\n")
    expectValueError(proc() = discard ide.prepareTexts(changedSince, files[0..0]))

    # A proposal inside an answer is held back while it streams in.
    let answer = "Done.\nNIMRAD_CHANGE a.nif\n```json\n{}\n```"
    for cut in 0..answer.len:
      let stop = visibleEnd(answer[0..<cut], 0)
      doAssert stop == min(cut, "Done.\n".len), $cut
    doAssert foundProposal(answer) == ("a.nif", "{}")
    doAssert foundProposal("NIMRAD_CHANGE\n[]") == ("", "[]")
    doAssert visibleEnd("NIMRAD", 0) == 0 and visibleEnd("NIMBLE", 0) == 6
    doAssert visibleEnd("NIMRAD_CHANGE", 0) == 0 and visibleEnd("NIMRAD_CHANGES\n[1]", 0) == 18
    doAssert foundProposal("No NIMRAD_CHANGE here\n").body == ""
    # One file cannot join a scope twice.
    var both = ide.captureEdits("@file sub/bom.nim")
    both.add(ide.captureEdits("@file " & closed2Rel))
    doAssert both.files().len == 2
    expectValueError(proc() = both.add(ide.captureEdits("@file sub/bom.nim")))

    # Trust revoked after capture.
    let sTrust = ide.captureEdits("@file " & closed2Rel)
    ide.trustFolder(folder, false)
    expectValueError(proc() = ide.validateEdits(sTrust))
    ide.trustFolder(folder)

    # AI disabled after capture.
    let sAiOff = ide.captureEdits("@file " & closed2Rel)
    ide.settings.aiEnabled = false
    ide.saveSettings()
    ide.applyPrivacy()
    expectValueError(proc() = ide.validateEdits(sAiOff))
    ide.settings.aiEnabled = true
    ide.saveSettings()
    ide.applyPrivacy()

    # Project switch after capture.
    let sProj = ide.captureEdits("@file " & closed2Rel)
    doAssert ide.newApplication(root / "Other", "Other")
    ide.trustFolder(root / "Other")
    expectValueError(proc() = ide.validateEdits(sProj))

    ide.close()
    echo "taiedits passed"

  run()
