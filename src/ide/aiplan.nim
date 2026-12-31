## Planning in AI Chat: what a reply in Plan means, and the way from the plan to Edit.
## A plan grants nothing. Its steps are ordinary requests that check their files again.

when defined(nimradNoAi):
  {.error: "AI-free builds must not import aiplan".}

import std/[json, os, strutils]
import nimvcl
import ./[aiapp, aicontext, aiedits, aihistory, aipanel, aipaths, aiplanbar, airoute, aitasks, ideconfig, ideform,
          project]

proc checkPlan*(ide: IdeForm, steps: openArray[AppStep]) =
  ## Every file must be one that a step may change, or a free name for a new one.
  ## Raises ValueError.
  var later: seq[string] = @[]
  for step in steps:
    checkStep(step)
    var form = ""
    var fresh = EditScope()
    var created: seq[string] = @[]
    for path in step.files:
      if ide.exists(path) or path in later:
        require(not path.endsWith(".md"), path & " exists. Documentation goes to a new file.")
        if path.endsWith(".nif"): form = path
        elif ide.exists(path): discard ide.captureEdits("@file " & path)
      else: created.add(path)
    require(form.len == 0 or step.files.len == 1, "The step \"" & step.title & "\" changes the form " & form &
      ", so it cannot name other files")
    if created.len > 0: ide.captureNew(fresh, created)
    later.add(fresh.creates())

proc resumePlan*(ide: IdeForm, chat: ChatPanel) =
  try:
    let text = loadPlan(ide.settingsFile.parentDir() / "ai", ide.project.dir(), chat.conversation.history.id)
    if text.len == 0: return
    chat.app = loadPlan(text)
    if chat.app.steps.len == 0 or chat.app.finished(): return
    chat.setMode("Plan")
    chat.appendMessage("Plan", redactContext(chat.app.markdown()))
  except CatchableError:
    chat.appendMessage("Plan not restored", "Its file is missing, changed or damaged.")

proc receivePlan*(ide: IdeForm, chat: ChatPanel, reply, used: string) =
  ## Questions, a plan or an ordinary answer. Nothing here changes the project.
  let part = planPart(reply)
  let app = chat.app
  if part.said.len > 0:
    chat.appendMessage("Assistant", part.said)
    if part.kind.len == 0:
      var stop = min(part.said.len, 2000)
      while stop > 0 and stop < part.said.len and part.said[stop] in '\x80'..'\xBF': dec stop
      app.say("Assistant", part.said[0 ..< stop])
  if part.kind.len == 0:
    chat.setBusy(false, "Ready · " & used)
    ide.keepPlan(chat)
    return
  try:
    if part.kind == "NIMRAD_QUESTIONS":
      chat.questions = parseQuestions(part.body)
      chat.setBusy(false, "Answer above the message box · " & used)
    else:
      let fresh = parseApp(app.goal, part.body)
      ide.checkPlan(fresh.steps)
      fresh.continues(app)
      chat.app = fresh
      chat.plan.grill.checked = false
      chat.appendMessage("Plan", redactContext(fresh.markdown()))
      chat.setBusy(false, "Plan ready · " & used)
  except CatchableError as e:
    chat.appendMessage("Not done", "The plan cannot be used. " & redactContext(e.msg))
    app.say("NimRAD", "Your last reply could not be used. " & e.msg)
    if chat.composer.text.strip().len == 0: chat.composer.text = "Correct the plan."
    chat.setBusy(false, "No usable plan")
  ide.keepPlan(chat)

proc startPlan*(ide: IdeForm, chat: ChatPanel): bool =
  ## The user follows the plan. Packages and library changes need their own answer.
  let app = chat.app
  let epoch = chat.epoch
  result = false
  proc allowed(question: string): bool =
    let answer = ide.askVerification != nil and ide.askVerification(redactContext(question))
    ide.settings.refreshTrust(ide.settingsFile)
    result = answer and ide.chat == chat and chat.epoch == epoch and chat.app == app and ide.canRead()
  proc without(what, instead: string) =
    if ide.chat != chat or chat.app != app: return
    chat.appendMessage("Not done", "The plan needs " & what & ", which you did not allow.")
    chat.setMode("Plan")
    if chat.composer.text.strip().len == 0: chat.composer.text = instead
  for item in app.packages:
    let name = item.name.split('/')[0]
    if name in chat.outside: continue
    if not allowed("Let this plan use the external package " & item.name & "?\n" & item.why &
        "\nNimRAD does not install it. Check it, then add it to the project yourself, or the build fails."):
      without(item.name, "Do not use the package " & item.name & ".")
      return
    chat.outside.add(name)
  if app.library.len > 0 and not app.started and not allowed("Follow a plan that needs a change of the nimvcl " &
      "library?\n" & app.library & "\nNimRAD does not change nimvcl. You would have to do that yourself first."):
    without("a change of nimvcl", "Do not change nimvcl.")
    return
  app.started = true
  chat.setMode("Edit")
  ide.draftStep(chat)
  result = true

proc editPlan*(ide: IdeForm, chat: ChatPanel) =
  let app = chat.app
  let epoch = chat.epoch
  let changed = app.changePlan(proc(steps: seq[AppStep]): string =
    result = ""
    try: ide.checkPlan(steps)
    except CatchableError as e: result = redactContext(e.msg))
  if not changed or ide.chat != chat or chat.epoch != epoch or chat.app != app: return
  app.rejected = ""
  chat.appendMessage("Plan changed", redactContext(app.markdown()))
  ide.keepPlan(chat)

proc writePlan*(ide: IdeForm, chat: ChatPanel) =
  ## A new Markdown file, through the same review and undo as any other new file.
  let app = chat.app
  var slug = ""
  for word in app.goal.toLowerAscii().split({' ', '\n', '\t'}):
    var clean = ""
    for c in word:
      if c in {'a'..'z', '0'..'9'}: clean.add(c)
    if clean.len == 0: continue
    if slug.len + clean.len > 40: break
    slug.add((if slug.len > 0: "-" else: "") & clean)
  if slug.len == 0: slug = "plan"
  var path = "docs/plan-" & slug & ".md"
  var n = 1
  while ide.exists(path):
    inc n
    path = "docs/plan-" & slug & "-" & $n & ".md"
  try:
    var scope = EditScope()
    ide.captureNew(scope, [path])
    chat.setBusy(true, "Reviewing the file")
    ide.finishEdits(chat, scope, $(%*[{"path": path, "new": "# " & app.goal.splitLines()[0] & "\n\n" &
      redactContext(app.markdown())}]), chat.epoch)
    if ide.chat == chat and chat.isBusy(): chat.setBusy(false, "Not saved")
  except CatchableError as e:
    if ide.chat == chat:
      chat.setBusy(false, "Not saved")
      chat.appendMessage("Not done", redactContext(e.msg))
