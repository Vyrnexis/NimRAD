## Customer-form exit case through the offline ACP transport and the native IDE.
when defined(linux) and defined(amd64) and not defined(nimradNoAi):
  import std/[assertions, json, monotimes, os, strutils, tempfiles, times]
  import nimvcl
  import nimvcl/dsl/props
  import ide/[aidesign, aipanel, changebatch, ideconfig, ideform, ideeditors, mainform,
              messagespanel, occurrences, project, session, trustcmds, uniteditor]

  when defined(checkAiTrust):
    static: doAssert not defined(nimradTrustAll)

  proc run() =
    let root = createTempDir("aidesign-", "")
    defer: removeDir(root)
    let prefs = root / "settings.json"
    var settings = defaultSettings()
    settings.lspEnabled = false
    doAssert settings.saveSettings(prefs)
    Application.init()
    let ide = newIdeForm(settingsFile = prefs)
    ide.trustUnknown = false
    ide.showWindow(1000, 700)
    let folder = root / "Customer"
    doAssert ide.newApplication(folder, "Customer")
    doAssert ide.designItem == nil
    let ed = ide.activeEditor()
    ide.showError = proc(text: string) = raise newException(ValueError, text)
    ed.showDesigner()
    let btn = newButton(ed.designedForm())
    btn.name = "saveButton"
    btn.setBounds(32, 24, 140, 32)
    ed.designer.setProp(Obj(btn), "caption", pvString("Customer draft"))
    ed.selectComponent(btn)
    ed.editCode(proc(src: string): string = src & "\n# unsaved\n")
    let original = ed.designNfmText()
    let code = ed.code.text
    let paths = ed.watchedFiles()
    doAssert ed.designModified() and ed.code.modified
    doAssert "Customer draft" in original and "Customer draft" notin readFile(paths[1])
    ide.settings.aiEnabled = true
    ide.saveSettings()
    ide.applyPrivacy()
    let chat = ide.chat
    doAssert ide.designItem != nil
    ide.trustFolder(folder, false)
    ide.draftDesign(chat, "Add email")
    doAssert chat.references.text == ""
    ide.trustFolder(folder)
    ide.draftDesign(chat, "Add email")
    doAssert chat.selectedMode() == "Edit" and "saveButton" in chat.inspected
    let refs = chat.references.text
    doAssertRaises ValueError: discard ide.captureDesign("@file unrelated.nim")
    var review: MenuItem = nil
    for item in ide.designItem:
      if item.caption.startsWith("Review its picture"): review = item
    let attach = chat.onAttach
    var pictured = 0
    chat.onAttach = proc(what: string) = inc pictured
    review.click()  # refused, the earlier draft is still there and inspected
    doAssert pictured == 0 and chat.inspected.len > 0 and chat.composer.text == "Add email"
    chat.composer.text = ""
    chat.references.text = ""
    review.click()
    doAssert pictured == 1
    chat.onAttach = attach
    chat.composer.text = ""
    chat.references.text = ""
    ide.followEditor(chat)
    doAssert chat.references.text == refs and chat.autoRefs == refs
    ide.draftDesign(chat, "Add email")
    doAssert chat.composer.text == "Add email" and chat.autoRefs == ""
    # Real bookmarks: the IDE drops markers that no bookmark slot owns.
    let lastLine = ed.code.model.lineCount - 2
    doAssert ed.code.lineAt(lastLine) == "# unsaved"
    for (slot, line) in [(1, 0), (2, lastLine)]:
      ed.code.gotoLine(line)
      doAssert ide.toggleBookmark(slot)
    ed.showDesigner()             # bookmarking reveals the code view
    let proposal = """{"edits":[{"name":"saveButton","props":{"top":35}}]}"""
    for step in ["trust", "stop", "edit"]:
      let action = step          # an owned copy the closure may capture
      chat.inspectBtn.click()
      let pending = ide.captureDesign(refs)
      ide.reviewDesignProposal = proc(before, after, summary, diff: string): string =
        case action
        of "trust": ide.trustFolder(folder, false)
        of "stop": chat.requestStop()
        else: ed.editCode(proc(src: string): string = src & "# changed")
        result = "accept"
      ide.finishDesign(chat, pending, proposal, chat.epoch)
      doAssert ed.designNfmText() == original and ide.aiCheckpoint == nil
      if action == "trust": ide.trustFolder(folder)
      if action == "edit":
        doAssert "# changed" in ed.code.text
        discard ed.code.undo()
    chat.inspectBtn.click()
    var reviews = 0
    ide.reviewDesignProposal = proc(before, after, summary, diff: string): string =
      inc reviews
      doAssert before == original and "emailEdit" in after and "emailChanged" in diff
      doAssert ed.designNfmText() == original and ed.code.text == code
      result = if reviews == 1: "refine" else: "accept"
    if fileExists("/usr/bin/bwrap"):
      let fixture = root / "fakeacp"
      let source = currentSourcePath().parentDir() / "fakeacp.nim"
      doAssert execShellCmd("nim c --hints:off --nimcache:" & quoteShell(root / "cache") &
        " --out:" & quoteShell(fixture) & " " & quoteShell(source)) == 0
      chat.command.text = fixture
      chat.arguments.text = $(%["fixture", prefs])
      ide.askAgentLaunch = proc(details: string): bool =
        result = "this form and unit" in details or "Form is read-only" in details
      proc send(prompt: string) =
        chat.composer.text = prompt
        chat.submitPrompt()
        doAssert ide.chatJob != nil, chat.statusLabel.caption
        let start = getMonoTime()
        while ide.chatJob != nil and (getMonoTime() - start).inSeconds < 15:
          Application.processMessages(5)
        doAssert ide.chatJob == nil and ide.chatTimer == nil, chat.statusLabel.caption
      send("invalid event")
      doAssert reviews == 0 and ed.designNfmText() == original and ed.code.text == code
      doAssert "onImaginary" in chat.transcriptText(), chat.transcriptText()
      chat.setMode("Edit")
      chat.references.text = ""
      chat.onAttach("design")
      doAssert chat.references.text == refs and chat.selectedMode() == "Edit"
      # The open form goes along by itself until the user removes it.
      chat.references.text = ""
      ide.followEditor(chat)
      doAssert chat.references.text == refs and "saveButton" in chat.inspected
      ed.editCode(proc(src: string): string = src & "# followed")
      ide.followEditor(chat)
      doAssert "# followed" in chat.inspected
      discard ed.code.undo()
      chat.references.text = refs & "\n@schema Button"
      ide.followEditor(chat)
      doAssert chat.references.text == refs & "\n@schema Button", "the user's own choice stays"
      chat.references.text = ""
      chat.noAuto = true
      ide.followEditor(chat)
      doAssert chat.references.text == ""
      chat.noAuto = false
      chat.setMode("Edit")
      send("Add email")
      doAssert reviews == 1 and "emailEdit" in chat.composer.text, chat.transcriptText()
      reviews = 0
      chat.composer.text = ""
      chat.setMode("Edit")
      var codeReviews = 0
      ide.reviewChanges = proc(review: ChangeReview): bool =
        inc codeReviews
        result = false
      send("explain this form")
      doAssert "Ready" in chat.statusLabel.caption and reviews == 0 and codeReviews == 0
      doAssert chat.transcriptText().count(repeat('.', 99)) == 1, "the streamed answer shows once"
      send("code only")
      doAssert codeReviews == 1 and reviews == 0 and ed.code.text == code, chat.statusLabel.caption & chat.transcriptText()
      chat.references.text = refs & "\n@schema Button"
      chat.inspectBtn.click()
      send("code only")
      doAssert codeReviews == 2 and "Form is read-only" in chat.transcriptText()
      chat.onAttach("design")
      send("Add email")
      doAssert reviews == 1 and "emailEdit" in chat.composer.text, chat.transcriptText()
      send(chat.composer.text & "move down")
      doAssert reviews == 2 and chat.undoBtn.enabled, chat.transcriptText()
      doAssert "emailEdit" in chat.inspected and chat.selectedMode() == "Edit"
    else:
      # The rest still tests review, undo and saving, with the reply given directly.
      echo "SKIP the offline agent of taidesign (Bubblewrap unavailable)"
      reviews = 1
      ide.finishDesign(chat, ide.captureDesign(refs), """{"edits":[{"add":"Edit","parent":"Form1","name":"emailEdit",
        "props":{"left":32,"top":116,"width":180,"height":28,"onChange":"emailChanged"}}]}""", chat.epoch)
      doAssert reviews == 2 and chat.undoBtn.enabled, chat.transcriptText()
    let accepted = ed.designNfmText()
    let acceptedCode = ed.code.text
    doAssert "116" in accepted and "emailChanged" in accepted and "Customer draft" in accepted
    doAssert "emailChanged" in acceptedCode and "# unsaved" in acceptedCode
    doAssert "emailEdit" notin readFile(paths[1]) and "emailChanged" notin readFile(paths[0])
    let marks = ed.code.markerLines(mkBookmark)
    doAssert marks.len == 2 and marks[0] == 0, $marks
    doAssert ed.code.lineAt(marks[1]) == "# unsaved", $marks
    ide.askForgetStep = proc(message, choice: string): bool =
      doAssert false, "Design conflicts must never offer partial undo"
      result = false
    ed.editCode(proc(src: string): string = src & "# later")
    ide.editUndo()
    doAssert "# later" in ed.code.text and ed.designNfmText() == accepted
    ed.showCode()
    ide.editUndo()
    ed.showDesigner()
    doAssert ed.code.text == acceptedCode
    ide.reportDesign()
    var jumped = false
    for i, msg in ide.messages.msgs:
      if msg.designComponent == "emailEdit":
        ide.messages.jump(i)
        doAssert ed.selection()[0].name == "emailEdit"
        jumped = true
        break
    doAssert jumped
    ide.editUndo()
    doAssert ed.designNfmText() == original and ed.code.text == code
    doAssert ed.designModified() and ed.code.modified
    ide.editRedo()
    doAssert ed.designNfmText() == accepted and ed.code.text == acceptedCode
    chat.undoBtn.click()
    doAssert ed.designNfmText() == original and ed.code.text == code
    ide.editRedo()
    ed.save()
    let reopened = newUnitEditor(ide.project, ed.unitName, newPanel(nil))
    doAssert reopened.designNfmText() == accepted
    doAssert reopened.code.text == acceptedCode
    reopened.view().free()
    # The designer aligns the panel afterwards. That is not an edit that blocks Undo.
    let settled = ed.designNfmText()
    ide.reviewDesignProposal = proc(before, after, summary, diff: string): string = "accept"
    chat.references.text = ""
    ide.followEditor(chat)
    ide.finishDesign(chat, ide.captureDesign(chat.references.text), """{"edits":[{"add":"Panel",
      "parent":"Form1","name":"dockedPanel","props":{"align":"alBottom","top":3,"width":50,"height":40}}]}""", chat.epoch)
    doAssert chat.undoBtn.enabled, chat.transcriptText()
    for i in 0..3: Application.processMessages(5)
    doAssert "dockedPanel" in ed.designNfmText() and "(width 50)" notin ed.designNfmText()
    ide.editUndo()
    doAssert ed.designNfmText() == settled
    ide.editRedo()
    for i in 0..3: Application.processMessages(5)
    chat.undoBtn.click()
    doAssert ed.designNfmText() == settled, chat.transcriptText()
    ide.settings.aiEnabled = false
    ide.applyPrivacy()
    doAssert ide.designItem == nil and ide.chat == nil
    ide.editUndo()
    doAssert ed.designNfmText() == original and ed.code.text == code
    for (item, _) in ed.componentTree():
      if item.name == "saveButton":
        ed.designer.setProp(Obj(item), "caption", pvString("Different draft"))
        break
    doAssert not ed.code.canRedo and not ed.formText().canRedo
    doAssert "Different draft" in ed.designNfmText()

    # A second enable gets a fresh panel and the same guarantees.
    ide.settings.aiEnabled = true
    ide.saveSettings()
    ide.applyPrivacy()
    let again = ide.chat
    ide.draftDesign(again, "Improve layout")
    ide.reviewDesignProposal = proc(before, after, summary, diff: string): string = "accept"
    proc accept(reply: string) =
      let was = ed.designNfmText()
      again.inspectBtn.click()
      ide.finishDesign(again, ide.captureDesign(refs), reply, again.epoch)
      doAssert ed.designNfmText() != was, again.transcriptText()

    # A form that cannot be built rolls the paired code back with it.
    let form = ed.designNfmText()
    let unit = ed.code.text
    let buffer = ed.designBuffer()
    let stop = buffer.model.docEnd()
    let broken = ChangeBatch(project: ide.project, targets: @[
      ChangeTarget(path: paths[0], editor: ed, model: ed.code.model,
        version: ed.code.model.version, before: unit, after: unit & "# half\n", designCode: true),
      ChangeTarget(path: paths[1], editor: ed, model: buffer.model,
        version: buffer.model.version, before: form, after: "(.nif27)\n(form :Form1 Nope)\n",
        formText: true, liveDesign: true, edits: @[TextEditSpan(endLine: stop.line,
          endCol: stop.col, newText: "(.nif27)\n(form :Form1 Nope)\n")])])
    var reported = ""
    ide.showError = proc(text: string) = reported = text
    doAssert not ide.applyBatch(broken)
    doAssert "Design not applied" in reported, reported
    doAssert ed.designNfmText() == form and ed.code.text == unit
    ide.showError = proc(text: string) = raise newException(ValueError, text)

    # A designer edit between two designs ends the first group. Undo must say so,
    # and must not take the code of that group away behind the designer.
    accept("""{"edits":[{"add":"Edit","parent":"Form1","name":"phoneEdit","props":{"left":32,"top":130,"onChange":"phoneChanged"}}]}""")
    for (item, _) in ed.componentTree():
      if item.name == "phoneEdit":
        ed.designer.setProp(Obj(item), "width", pvFloat(200))
        break
    let between = ed.designNfmText()
    accept("""{"edits":[{"name":"saveButton","props":{"top":50}}]}""")
    ide.editUndo()
    doAssert ed.designNfmText() == between
    let kept = ed.code.text
    ide.status.panels[ord spMessage].text = ""
    ide.editUndo()
    doAssert ed.designNfmText() == between and ed.code.text == kept and "phoneChanged" in kept
    doAssert "lost its history" in ide.status.panels[ord spMessage].text, ide.status.panels[ord spMessage].text
    # The code view may still split the lost group, or older steps stay blocked.
    var asked = 0
    ide.askForgetStep = proc(message, choice: string): bool =
      inc asked
      result = true
    ed.showCode()
    ide.editUndo()
    doAssert asked == 1 and "phoneChanged" notin ed.code.text
    doAssert ed.designNfmText() == between
    ed.showDesigner()

    # Custom controls and inherited forms are never offered for a proposal.
    discard registerStandIn("CustomerBadge", classByName("Panel"))
    let custom = ed.designNfmText()
    let held = ed.designBuffer()
    held.text = custom[0 ..< custom.rfind(')')] & "  (object :badge CustomerBadge))\n"
    doAssert ed.publishDesign(), held.text
    let withBadge = ed.designNfmText()
    doAssertRaises ValueError: discard ide.captureDesign(refs)
    doAssert ed.designNfmText() == withBadge and "CustomerBadge" in withBadge
    ide.askSave = proc(name: string): SaveChoice = scSave
    let child = ide.newInheritedForm(ed.unitName)
    doAssert child != nil and ide.activeEditor() == child and child.isInherited()
    let childNif = child.designNfmText()
    let own = child.watchedFiles()
    try:
      discard ide.captureDesign("@form " & relativePath(own[1], folder) & "\n@file " &
                                relativePath(own[0], folder))
      doAssert false, "inherited forms are read-only in Design"
    except ValueError as e: doAssert "standalone form" in e.msg, e.msg
    doAssert child.designNfmText() == childNif
    ide.askSave = proc(name: string): SaveChoice = scDiscard
    ide.close()
    echo "taidesign OK"

  run()
