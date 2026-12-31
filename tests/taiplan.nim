## Plan mode through the full IDE: questions, the plan, its steps in Edit and back again.
## A recording stand-in for Claude Code answers. Nothing reaches a provider.
when not defined(nimradNoAi) and defined(posix):
  import std/[assertions, json, os, strutils]
  import nimvcl
  import ide/[aiapp, aicustom, aihistory, aipanel, aiplanbar, ideform, trustcmds]
  import ./faketeam

  when defined(checkAiTrust):
    static: doAssert not defined(nimradTrustAll)

  func planned(titles: varargs[string]): string =
    ## One step per title, each with a new file of that name.
    var steps = newJArray()
    for title in titles:
      steps.add(%*{"title": title, "task": "Write " & title, "files": [title.toLowerAscii() & ".nim"], "reads": ["one.nim"]})
    result = "NIMRAD_PLAN\n" & $(%*{"summary": "Better lists", "decisions": ["Use a text file"], "steps": steps,
      "check": "Open the list"})

  func made(name: string): string =
    result = "NIMRAD_CHANGE\n" & $(%*[{"path": name & ".nim", "new": "let " & name & "Done* = true\n"}])

  const Questions = "Two things are open.\nNIMRAD_QUESTIONS\n" & """{"questions":[{"question":"Where is it kept?","options":["Text file","SQLite"]},{"question":"Who uses it?"}]}"""

  proc showing(c: Control): bool =
    result = c.visible
    if result and Control(c.parent) != Control(chat.root) and c.parent != nil: result = c.parent.showing()

  proc press(action: PlanAction) =
    let button = chat.plan.buttons[action]
    doAssert button.showing() and button.enabled, $action & "\n" & chat.transcriptText()
    button.click()
    pump()

  proc given(model: string): string =
    ## What the model got in the last request.
    result = text("in." & model)
    removeFile(root / ("in." & model))

  proc formats() =
    ## The data that a model or a file can hold. Nothing here touches the IDE.
    doAssert planPart("Say NIMRAD_PLAN when done.").kind == ""
    doAssert parseQuestions(planPart(Questions).body).len == 2
    for bad in ["{}", "[]", """{"questions":[]}""", """{"questions":[{"question":""}]}""",
        """{"questions":[{"question":"a","options":[1]}]}""", """{"questions":[{"question":"a","run":"x"}]}"""]:
      doAssertRaises(ValueError): discard parseQuestions(bad)
    let app = parseApp("Goal", planPart(planned("Alpha", "Beta")).body)
    app.say("User", "Text file")
    app.next = 1
    app.started = true
    let again = loadPlan(app.saved())
    doAssert again.steps == app.steps and again.next == 1 and again.talk == app.talk and not again.started
    for bad in ["", "{}", app.saved().replace("\"next\":1", "\"next\":9")]:
      doAssertRaises(ValueError): discard loadPlan(bad)
    for i in 0..400: app.say("User", "A longer remark number " & $i)
    doAssert app.talk.len <= 8192 and "number 400" in app.talk
    doAssert "**Alpha**" in readable(planned("Alpha")) and "NIMRAD" notin readable(Questions)

  proc planning() =
    reset(stSingle)
    chat.setMode("Plan")
    reply("light", repeat("x", 1999) & "😀")
    send("Discuss the lists")
    doAssert chat.app.talk.endsWith(repeat("x", 1999) & "\n")
    reset(stSingle)
    chat.setMode("Plan")
    doAssert chat.plan.grill.showing() and not chat.plan.ask.showing()
    let before = readFile(folder / "one.nim")
    reply("light", Questions)
    send("Improve the lists")
    doAssert asked.len == 1 and "Read only" in asked[0] and "unit1.nim" in asked[0], asked[0]
    doAssert "Mode: Plan" in given("light")
    doAssert chat.plan.ask.showing() and chat.plan.answers.len == 2 and chat.plan.answers[0].text == "Text file"
    doAssert "NIMRAD" notin chat.transcriptText() and "Two things are open" in chat.transcriptText()

    for i in 0..5: Application.processMessages(0)
    let second = chat.plan.answers[1]
    doAssert second.top + second.height <= second.parent.height, "The answers do not fit"

    # A draft is not overwritten. A refused request keeps the questions and the answers.
    chat.composer.text = "a draft"
    press(paAnswer)
    doAssert chat.composer.text == "a draft" and chat.plan.ask.showing()
    chat.composer.text = ""
    chat.plan.answers[0].text = "My own database"
    chat.rememberFollowups = false
    allow = false
    chat.followups = @[]
    press(paAnswer)
    doAssert chat.plan.ask.showing() and chat.plan.answers[0].text == "My own database" and chat.composer.text == ""
    allow = true
    reply("light", planned("Alpha", "Beta", "Gamma"))
    press(paAnswer)
    let got = given("light")
    doAssert "My own database" in got and "Decide for me" in got and "Improve the lists" in got, got
    doAssert not chat.plan.ask.showing() and chat.app.steps.len == 3 and chat.app.goal == "Improve the lists"
    doAssert chat.plan.steps.items.count == 3 and chat.plan.buttons[paStart].showing()
    doAssert not chat.plan.buttons[paNext].showing() and not chat.undoBtn.enabled
    doAssert readFile(folder / "one.nim") == before and not fileExists(folder / "alpha.nim")

    # The recommendations need no typing. Grill me asks for more and can be ended.
    reset(stSingle)
    chat.setMode("Plan")
    chat.plan.grill.checked = true
    reply("light", Questions, Questions, planned("Alpha"))
    send("Improve the lists")
    doAssert "one question at a time" in given("light") and chat.plan.buttons[paEnough].showing()
    press(paRecommend)
    doAssert "Text file" in given("light") and chat.plan.ask.showing()
    press(paEnough)
    let last = given("light")
    doAssert "write the plan now" in last and "one question at a time" notin last and chat.app.steps.len == 1, last

    # An answer that cannot be used says so and leaves the old plan alone.
    reply("light", planned("nim.cfg/../x"))
    send("Now with more")
    doAssert "cannot be used" in chat.transcriptText() and chat.app.steps.len == 1
    chat.composer.text = ""

  proc building() =
    ## Planned by one model, built by another, replanned halfway and undone step by step.
    reset(stSingle)
    chat.modelCombo.selectedValue = "neon"
    chat.setMode("Plan")
    reply("neon", planned("Alpha", "Beta", "Gamma"))
    send("Three files")
    asked.setLen(0)
    press(paStart)
    doAssert chat.selectedMode() == "Edit" and chat.app.started and asked.len == 0 and verified.len == 0
    chat.modelCombo.selectedValue = "strong"
    chat.composer.text = "Keep it short"
    reply("strong", made("alpha"))
    press(paNext)
    let step = given("strong")
    doAssert asked.len == 1 and "only these files" in asked[0] and "alpha.nim" in asked[0], asked[0]
    doAssert "Keep it short" in step and "Decided: Use a text file" in step and "Write Alpha" in step, step
    doAssert "The planning so far" notin step
    doAssert fileExists(folder / "alpha.nim") and chat.app.next == 1 and "✓ 1. Alpha" in chat.plan.steps.items[0]

    # A message of the user's own in Edit does not use up a step.
    reply("strong", "It is fine.")
    chat.references.text = ""
    send("Is it good?")
    doAssert chat.app.next == 1 and chat.app.waiting()

    press(paBack)
    doAssert chat.selectedMode() == "Plan" and not chat.app.started and not chat.plan.buttons[paNext].showing()
    reply("strong", planned("Delta", "Epsilon"))
    send("Two others instead")
    doAssert "Steps 1 to 1 are done" in text("in.strong")
    doAssert chat.app.steps.len == 3 and chat.app.steps[0].title == "Alpha" and chat.app.steps[1].title == "Delta" and
      chat.app.next == 1, chat.transcriptText()
    doAssert chat.plan.buttons[paStart].caption == "Go on in Edit"

    # Resumed after a restart, it has to be started again.
    let id = chat.conversation.history.id
    send("/resume " & id)
    doAssert "not saved" notin chat.transcriptText()
    doAssert chat.app != nil and chat.app.next == 1 and chat.app.steps.len == 3, chat.transcriptText()
    doAssert not chat.app.started and chat.selectedMode() == "Plan" and "NIMRAD_PLAN" notin chat.conversation.summary
    press(paStart)
    reply("strong", made("delta"))
    press(paNext)
    press(paSkip)
    doAssert chat.app.finished() and "All 3 steps are done" in chat.transcriptText() and
      "Open the list" in chat.transcriptText()
    chat.undoBtn.onClick(chat.undoBtn)
    # Only the latest step can be undone, and a skipped one has nothing to undo.
    doAssert not fileExists(folder / "delta.nim") and fileExists(folder / "alpha.nim")

    # It goes with its conversation.
    let plan = prefs.parentDir() / "ai" / "ai-history" / projectKey(folder) / (id & ".plan")
    doAssert fileExists(plan) and getFilePermissions(plan) == {fpUserRead, fpUserWrite}
    send("/resume " & id)
    send("/delete")
    doAssert not fileExists(plan) and chat.app == nil, chat.transcriptText()
    removeFile(folder / "alpha.nim")

  proc changing() =
    ## Edited by the user, written to the project, and offered from Ask.
    reset(stSingle)
    chat.modelCombo.selectedValue = "light"
    chat.setMode("Plan")
    reply("light", planned("Alpha", "Beta"))
    send("Two files")
    proc problem(steps: seq[AppStep]): string =
      result = ""
      for step in steps:
        if "bad" in step.title: return "Not this one"
    proc walk(c: Control, visit: proc(c: Control)) =
      visit(c)
      if c of Container:
        for child in Container(c).children: walk(child, visit)
    # The dialog is driven from a timer, as a user would do it.
    var ticks = 0
    let timer = newTimer(nil, 20)
    timer.onTimer = proc(t: Timer) =
      let d = modalForm()
      if d == nil: return
      inc ticks
      var edits: seq[Edit] = @[]
      var pressed: seq[Button] = @[]
      walk(d, proc(c: Control) =
        if c of Edit: edits.add(Edit(c))
        elif c of Button: pressed.add(Button(c)))
      proc press(caption: string) =
        for b in pressed:
          if b.caption == caption: b.click()
      if ticks == 1:
        edits[0].text = "bad"
        press("OK")
        doAssert d.modalResult == mrNone
        edits[0].text = "Better"
        press("Down")
        press("OK")
    timer.enabled = true
    doAssert changePlan(chat.app, problem)
    timer.free()
    doAssert chat.app.steps.len == 2 and chat.app.steps[0].title == "Beta" and chat.app.steps[1].title == "Better"
    doAssert not chat.app.started

    var review: seq[string] = @[]
    ide.reviewChanges = proc(r: ChangeReview): bool =
      for file in r.files: review.add(file.path)
      result = allow
    allow = false
    press(paSave)
    doAssert "docs/plan-two-files.md" in review and not dirExists(folder / "docs"), chat.transcriptText()
    allow = true
    press(paSave)
    doAssert "**Better**" in readFile(folder / "docs" / "plan-two-files.md") and not chat.isBusy(), chat.transcriptText()
    chat.undoBtn.onClick(chat.undoBtn)
    doAssert not dirExists(folder / "docs") and chat.app.steps.len == 2

    # Nothing is kept of a private chat.
    send("/private")
    chat.setMode("Plan")
    reply("light", planned("Alpha"))
    send("Secret files")
    doAssert chat.app.steps.len == 1 and chat.conversation.history.id == ""
    let store = prefs.parentDir() / "ai" / "ai-history" / projectKey(folder)
    for file in walkDirRec(store): doAssert "Secret files" notin readFile(file), file

    reset(stSingle)
    chat.setMode("Ask")
    reply("light", "I would split it.\n\nNIMRAD_EDIT", planned("Alpha"))
    send("Split the lists")
    chat.planBtn.click()
    pump()
    doAssert chat.selectedMode() == "Plan" and chat.app.goal == "Split the lists" and chat.app.steps.len == 1

  proc consent() =
    ## Allow chat covers the modes of one conversation, but only what it named.
    reset(stSingle)
    chat.setMode("Plan")
    send("first")
    doAssert asked.len == 1
    send("second")
    doAssert asked.len == 1, asked[^1]
    chat.setMode("Ask")           # File names were part of the consent for Plan only.
    send("third")
    doAssert asked.len == 2
    chat.setMode("Plan")
    send("fourth")
    chat.setMode("Ask")
    send("fifth")
    doAssert asked.len == 2, asked[^1]

    # The user's own words for a mode are named in the approval.
    let own = prefs.parentDir() / "ai" / "modes"
    createDir(own)
    writeFile(own / "plan.md", "Always plan a test.")
    chat.setMode("Plan")
    discard given("light")
    send("sixth")
    doAssert asked.len == 3 and "Always plan a test." in asked[2] and own / "plan.md" in asked[2]
    doAssert "Always plan a test." in given("light")
    chat.setMode("Ask")
    send("seventh")
    doAssert "Always plan a test." notin given("light")
    writeFile(own / "plan.md", repeat('x', 9000))
    chat.setMode("Plan")
    send("eighth")
    doAssert "Limit " in chat.transcriptText() and not chat.isBusy()
    removeFile(own / "plan.md")

    # Trust that ends takes the plan and its buttons away.
    reply("light", planned("Alpha"))
    send("ninth")
    doAssert chat.plan.buttons[paStart].showing(), chat.transcriptText()
    ide.trustFolder(folder, false)
    doAssert chat.app == nil and not chat.plan.buttons[paStart].showing()
    ide.trustFolder(folder)

  formats()
  withTeam(proc() =
    connect()
    planning()
    building()
    changing()
    consent()
  , jobs = false)
  echo "ok"
