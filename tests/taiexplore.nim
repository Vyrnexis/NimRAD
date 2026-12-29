## Project access through the full IDE: what is remembered, and changes to code and
## forms that the AI found itself.
when not defined(nimradNoAi) and defined(posix):
  import std/[assertions, json, os, strutils]
  import nimvcl
  import ide/[aihistory, aipanel, ideconfig, ideeditors, ideform, mainform, project, session, trustcmds, uniteditor]
  import ./faketeam

  when defined(checkAiTrust):
    static: doAssert not defined(nimradTrustAll)

  proc remembers() =
    ## Kept per project, beside the settings, and only while the project is trusted.
    let marker = prefs.parentDir() / "ai" / "explore" / projectKey(folder)
    doAssert not chat.readTools.checked and not fileExists(marker)
    chat.exploreItem.click()
    doAssert chat.readTools.checked and fileExists(marker) and getFileSize(marker) == 0
    doAssert getFilePermissions(marker) == {fpUserRead, fpUserWrite}
    chat.clearBtn.onClick(chat.clearBtn)
    doAssert chat.readTools.checked
    chat.exploreItem.click()
    doAssert not chat.readTools.checked and not fileExists(marker)
    chat.readTools.checked = true
    chat.readTools.onClick(chat.readTools)   # The same switch in Settings.
    doAssert fileExists(marker)

    # Another project starts without it, whatever its own folder contains.
    let other = root / "Other"
    doAssert ide.newApplication(other, "Other")
    createDir(other / "ai" / "explore")
    writeFile(other / "ai" / "explore" / projectKey(other), "")
    ide.trustFolder(other)
    ide.applyPrivacy()
    doAssert not chat.readTools.checked and chat.contextBtn.caption == "+ Context"
    doAssert ide.openProject(folder / "Demo.nimproj")
    ide.applyPrivacy()
    doAssert chat.readTools.checked

    # Turning AI off keeps the choice and writes nothing. Losing trust forgets it.
    ide.settings.aiEnabled = false
    ide.applyPrivacy()
    doAssert ide.chat == nil and fileExists(marker)
    ide.settings.aiEnabled = true
    ide.applyPrivacy()
    chat = ide.chat
    ide.chatItem.click()
    connect()
    doAssert chat.readTools.checked
    ide.trustFolder(folder, false)
    doAssert not chat.readTools.checked and not fileExists(marker)
    ide.trustFolder(folder)
    doAssert not chat.readTools.checked
    # The same when the trust ends while AI is off, or in another window.
    chat.exploreItem.click()
    ide.settings.aiEnabled = false
    ide.applyPrivacy()
    ide.trustFolder(folder, false)
    doAssert fileExists(marker)
    ide.settings.aiEnabled = true
    ide.applyPrivacy()
    doAssert not fileExists(marker)
    ide.trustFolder(folder)
    chat = ide.chat
    ide.chatItem.click()
    connect()
    doAssert not chat.readTools.checked
    var window = loadSettings(prefs)
    window.setTrust(folder, false)
    doAssert window.saveSettings(prefs)
    chat.exploreItem.click()
    doAssert not chat.readTools.checked and not fileExists(marker)
    ide.trustFolder(folder)
    # A local agent cannot explore, so it has nothing to remember.
    let provider = chat.provider.itemIndex
    chat.provider.itemIndex = 0
    chat.provider.onSelect(chat.provider)
    chat.readTools.checked = true
    chat.readTools.onClick(chat.readTools)
    doAssert not chat.readTools.checked and not fileExists(marker)
    doAssert not chat.readTools.parent.visible
    chat.provider.itemIndex = provider
    chat.provider.onSelect(chat.provider)
    connect()

  proc changes() =
    let one = readFile(folder / "one.nim")
    let good = "NIMRAD_CHANGE\n" & edit("one.nim", "one* = 1", "one* = 10")
    var reviews = 0
    ide.reviewChanges = proc(review: ChangeReview): bool =
      inc reviews
      result = allow
    template unchanged() =
      doAssert readFile(folder / "one.nim") == one and reviews == 0, chat.transcriptText()

    # Without project access, nothing outside the attachments can change.
    reset(stSingle)
    chat.noAuto = true
    reply("light", good)
    send("raise one")
    unchanged()
    doAssert "Read only" in asked[^1]

    # The file is read first, then reviewed. Rejecting keeps it as it was.
    chat.exploreItem.click()
    for mode in [4, 2]:
      reset(stSingle)
      chat.modeControl.itemIndex = mode
      doAssert chat.readTools.checked
      reply("light", "NIMRAD_READ @file one.nim\n", "I raised it.\n" & good)
      ide.reviewChanges = proc(review: ChangeReview): bool =
        inc reviews
        result = false
      send("raise one")
      doAssert reviews == 1 and readFile(folder / "one.nim") == one, chat.transcriptText()
      doAssert "Review before applying, any Nim file or form that the AI reads" in asked[0]
      doAssert "I raised it." in chat.transcriptText() and "NIMRAD_CHANGE" notin chat.transcriptText()
      reviews = 0
    ide.reviewChanges = proc(review: ChangeReview): bool =
      inc reviews
      result = allow
    reset(stSingle)
    reply("light", "NIMRAD_READ @file one.nim\n", good)
    send("raise one")
    doAssert reviews == 1 and "one* = 10" in readFile(folder / "one.nim"), chat.transcriptText()
    chat.undoBtn.onClick(chat.undoBtn)
    doAssert readFile(folder / "one.nim") == one
    reviews = 0

    # Not read in this question, read before it changed, or not allowed at all.
    reset(stSingle)
    reply("light", good)
    send("raise one")
    doAssert "without reading it first" in chat.transcriptText(), chat.transcriptText()
    unchanged()
    reset(stSingle)
    reply("light", "NIMRAD_READ @file one.nim\n", good)
    writeFile(root / "slow", "")
    submit("raise one")
    pump(proc(): bool = runs().len == 2)
    writeFile(folder / "one.nim", one & "# mine\n")
    pump()
    doAssert "changed after the AI read it" in chat.transcriptText(), chat.transcriptText()
    doAssert reviews == 0 and "# mine" in readFile(folder / "one.nim")
    writeFile(folder / "one.nim", one)
    writeFile(folder / ".aiignore", "hidden.nim\n")
    writeFile(folder / "hidden.nim", "let one* = 1\n")
    for path in ["hidden.nim", "../prefs/x.nim"]:
      reset(stSingle)
      reply("light", "NIMRAD_READ @file " & path & "\n",
        "NIMRAD_CHANGE\n" & edit(path, "one* = 1", "one* = 10"))
      send("raise it")
      doAssert "without reading it first" in chat.transcriptText(), chat.transcriptText()
      unchanged()
    doAssert "one* = 1\n" in readFile(folder / "hidden.nim")

    # An answer that only mentions the format stays an answer. Ask stays read-only.
    reset(stSingle)
    reply("light", "NimRAD uses this:\nNIMRAD_CHANGE\nthen JSON.")
    send("how do changes work?")
    doAssert "then JSON." in chat.transcriptText() and "Ready" in chat.statusLabel.caption
    reset(stSingle)
    reply("light", "NIMRAD_CHANGE_FORMAT is\n[documented](here).")
    send("where is it documented?")
    doAssert "documented" in chat.transcriptText() and "Conflict" notin chat.transcriptText()
    reset(stSingle)
    chat.modeControl.itemIndex = 0
    reply("light", "NIMRAD_READ @file one.nim\n", good)
    send("raise one")
    unchanged()
    doAssert "Read only" in asked[0]

  proc forms() =
    ## The form is opened in the designer, so the review and Undo work as usual.
    var reviews: seq[string] = @[]
    ide.reviewDesignProposal = proc(before, after, summary, diff: string): string =
      reviews.add(after & diff)
      result = if allow: "accept" else: "reject"
    let body = """{"edits":[{"add":"Edit","parent":"Form1","name":"Email","props":{"left":20,"top":40,"onChange":"emailChanged"}}]}"""
    for i, marker in ["NIMRAD_CHANGE unit1.nif\n", "NIMRAD_CHANGE\n"]:
      # First a closed form, then an open one.
      if i == 0:
        while ide.editors.len > 0: doAssert ide.closeEditor(ide.editors[^1])
      reset(stSingle)
      reply("light", "NIMRAD_READ @form unit1.nif\n", marker & body)
      send("add an email field")
      doAssert reviews.len == i + 1 and "emailChanged" in reviews[^1], chat.transcriptText()
      let ed = ide.activeEditor()
      doAssert "Email" in ed.designNfmText() and "emailChanged" in ed.code.text, chat.transcriptText()
      chat.undoBtn.onClick(chat.undoBtn)
      doAssert "Email" notin ed.designNfmText() and "emailChanged" notin ed.code.text
    reset(stSingle)
    reply("light", "NIMRAD_CHANGE unit1.nif\n" & body)
    send("add an email field")
    doAssert reviews.len == 2 and "without reading it first" in chat.transcriptText()

  proc teams() =
    ## The coordinator may choose files that nobody attached.
    let one = readFile(folder / "one.nim")
    ide.reviewChanges = proc(review: ChangeReview): bool = allow
    reset()
    reply("neon", "NIMRAD_READ @file one.nim\n", plan(
      task("first", "tests", "edit", "Raise one", @["one.nim"]),
      task("look", "explore", "answer", "Describe the project")))
    reply("helium", edit("one.nim", "one* = 1", "one* = 10"))
    send("raise one")
    doAssert "coordinator chooses which Nim files" in asked[0]
    doAssert "let one* = 1" in text("in.helium") and "let one* = 1" notin text("in.light")
    doAssert readFile(folder / "one.nim") == one and chat.reviewBtn.enabled, rows()
    chat.reviewBtn.onClick(chat.reviewBtn)
    doAssert "one* = 10" in readFile(folder / "one.nim"), chat.transcriptText()
    chat.undoBtn.onClick(chat.undoBtn)
    doAssert readFile(folder / "one.nim") == one
    # New files are part of the plan, the review and the undo. Forms are not.
    reset()
    let form = plan(task("first", "tests", "edit", "Make it", @["extra.nif"]))
    reply("neon", form, form, form, form)
    send("make a form")
    doAssert "/app" in text("in.neon") & chat.transcriptText() and text("in.helium").len == 0
    reset()
    reply("neon", plan(task("first", "tests", "edit", "Make it", @["lib/extra.nim", "docs/extra.md"]),
      task("second", "tests", "edit", "Extend it", @["lib/extra.nim"])))
    reply("helium", $(%*[{"path": "lib/extra.nim", "new": "let a* = 1\n"}, {"path": "docs/extra.md", "new": "# Extra\n"}]),
      edit("lib/extra.nim", "a* = 1", "a* = 2"))
    send("make it")
    doAssert "new file, create it" in text("in.helium") and not dirExists(folder / "lib"), rows()
    let manifest = readFile(folder / "Demo.nimproj")
    chat.reviewBtn.onClick(chat.reviewBtn)
    doAssert readFile(folder / "lib" / "extra.nim") == "let a* = 2\n" and ide.project.findUnit("extra") >= 0,
      chat.transcriptText()
    chat.undoBtn.onClick(chat.undoBtn)
    doAssert not dirExists(folder / "lib") and not fileExists(folder / "docs" / "extra.md") and
      ide.project.findUnit("extra") < 0 and readFile(folder / "Demo.nimproj") == manifest, chat.transcriptText()
    # An excluded file is refused, and so is the whole plan.
    reset()
    let bad = plan(task("first", "tests", "edit", "Raise it", @["hidden.nim"]))
    reply("neon", bad, bad, bad, bad)
    send("raise it")
    doAssert text("in.helium").len == 0 and not chat.reviewBtn.enabled, rows()

  withTeam(proc() =
    ide.showError = proc(text: string) = doAssert false, text
    ide.askSave = proc(unitName: string): SaveChoice = scDiscard
    connect()
    saveProfiles()
    addRoute("tests", "helium")
    addRoute("coordinator", "neon")
    addRoute("explore", "light")
    remembers()
    changes()
    forms()
    teams())
  echo "taiexplore ok, longest pump ", slowest, " us"
