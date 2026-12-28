## Several agents on one approved request. The approval fixes every seat (model,
## destination, billing source) and every limit before anything is sent. A plan
## only picks from those seats, and no agent can start another one.
##
## Edits stay in memory until the user reviews all of them together.

when defined(nimradNoAi):
  {.error: "AI-free builds must not import aiteam".}

import std/[json, monotimes, os, strutils, times]
import nimvcl
import ./[acpjob, aibackend, aicontext, aicustom, aidirect, aiedits, aipanel, aipaths, airoute,
          aisessions, aitasks, aiworktree, apiprotocol, builder, fileio, ideconfig, ideform, project,
          replaceinfiles]

const
  MaxRequests = 20        ## Each project read and each retry is a request too.
  MaxRetries = 2
  MaxRunning = 2
  Minutes = 20
  MaxPayload = 32768
  MaxAgentReply = 64 * 1024
  MaxHandover = 8192      # Of one earlier result.

type
  Seat = object
    task: string
    choice: AiChoice
    billing, about: string
    metered: bool

  Runner = ref object
    task: int
    job: AcpJob
    gate: AgentBackend
    id: RequestId
    run: DirectRun
    text: string

  TeamHooks* = object
    sync*: proc()           ## Refresh trust, and stop everything when it is gone.
    local*: proc(work: sink LocalWork, done: proc(w: LocalWork))
    save*: proc(prompt, answer, status: string)
    picked*: proc(route: int, note: string)

  Team = ref object of RootObj
    chat: ChatPanel
    hooks: TeamHooks
    project: Project
    folder, goal, notes, limitation, budget: string
    reads, private: bool
    wide: bool              # The plan may add project files that nobody attached.
    scope: EditScope
    stage: seq[tuple[path, text: string]]
    attached: int           # So many files at the start of `stage` go to every agent.
    names: seq[string]      # What a plan may ask for, by seat.
    seats: seq[Seat]
    leftOut: seq[string]
    escalation: int
    tasks: seq[TeamTask]
    runners: seq[Runner]
    requests, retries: int
    deadline, checked: MonoTime
    timer: Timer
    paused, finished, stopped, reviewed: bool
    halted: string          # Why nothing more may start.
    trials: seq[string]
    before: Team            # Kept while a classifier uses the slot.

func current(ide: IdeForm): Team =
  result = Team(ide.aiTeam)

func teamRunning*(ide: IdeForm): bool =
  result = ide.aiTeam != nil and not ide.current().finished

func need(ok: bool, reason: string) =
  if not ok: raise newException(ValueError, reason)

func picking(team: Team): bool =
  result = team.tasks[0].kind == tkPick

func changed(team: Team): seq[TrialFile] =
  result = @[]
  if team.reviewed: return
  let before = team.scope.files()
  for i, file in team.stage:
    if file.text != before[i].text: result.add(file)

func clip(text: string, limit: int): string =
  if text.len <= limit: return text
  var stop = max(limit, 0)
  while stop > 0 and (ord(text[stop]) and 0xc0) == 0x80: dec stop
  result = text[0..<stop] & "\n[shortened]"

# ---------------------------------------------------------------- approval

proc seat(ide: IdeForm, chat: ChatPanel, route: Route, reason: string): Seat =
  ## Raises ValueError for anything that could not run as configured.
  result = Seat(task: route.task, choice: chat.choiceFor(route, reason))
  let run = ide.planDirect(chat, result.choice, "x", allowTools = false)
  need(run.priceKnown(), "Profile " & route.name & " has no price, so the spending limit cannot hold")
  ide.checkBudget(run)
  result.billing = run.billing()
  result.metered = run.metered()
  result.about = route.name & " · " & run.plan.model & " · effort " &
    (if result.choice.effort.len > 0: result.choice.effort else: "default") & " · " &
    run.destination() & " · " & result.billing & (if run.remote: "" else: " · LOCAL")

proc assemble(ide: IdeForm, chat: ChatPanel, goal, mode, refs, extra: string): Team =
  ## Built again after the dialog, so the approval covers what is used.
  let context = ide.inspectContext(refs)
  need(context.ok, "Some attached context is denied, unavailable or too large")
  need(refs.len == 0 or context.text == chat.inspected,
    "The attached context changed. Choose View to check it, then send again.")
  result = Team(chat: chat, project: ide.project, folder: ide.project.dir(), goal: goal,
    notes: context.text, budget: chat.budget.text, reads: chat.readTools.checked,
    private: chat.conversation.private, escalation: -1,
    tasks: @[TeamTask(name: "plan", prompt: goal, kind: tkPlan)])
  if mode in ["Edit", "Chat"] and "@file " in refs:
    var files, others = ""
    for line in refs.splitLines():
      if line.strip().startsWith("@file "): files.add(line & "\n")
      elif line.strip().len > 0: others.add(line & "\n")
    try:
      result.scope = ide.captureEdits(files)
      result.stage = result.scope.files()
      result.notes = ide.inspectContext(others).text
    except CatchableError as e:
      need(mode != "Edit", e.msg)
      result.limitation = "Attachments are read-only. " & e.msg
  result.attached = result.stage.len
  result.wide = result.reads and mode in ["Edit", "Chat"]
  need(mode != "Edit" or result.stage.len > 0 or result.wide,
    "Attach the Nim files to change, or turn on + Context > Explore project")
  if extra.len > 0: result.notes.add("\nReviewed context (untrusted)\n" & extra & "\n")
  let lead = chat.routes.find(Coordinator)
  need(lead >= 0, "Orchestrated needs a coordinator. Save a profile, then use /route coordinator PROFILE")
  for i in chat.routes.workers():
    let route = chat.routes[i]
    try:
      result.seats.add(ide.seat(chat, route, "chosen by the coordinator"))
      result.names.add(route.task)
    except ValueError as e: result.leftOut.add(route.task & ". " & e.msg)
  need(result.seats.len > 0, "No agent is available. " & result.leftOut.join(" "))
  result.tasks[0].route = result.seats.len
  result.seats.add(ide.seat(chat, chat.routes[lead], "plans the work"))
  let backup = chat.routes.find(Escalation)
  if backup >= 0:
    try:
      result.seats.add(ide.seat(chat, chat.routes[backup], "retries rejected work"))
      result.escalation = result.seats.high
    except ValueError as e: result.leftOut.add(Escalation & ". " & e.msg)

func filePaths(team: Team): seq[string] =
  result = @[]
  for file in team.stage: result.add(file.path)

func shared(team: Team, files: seq[string] = @[]): string =
  ## What every agent sees, and the files the plan added for this task.
  ## All of them are shown as the finished tasks left them.
  result = ""
  if team.notes.len > 0: result.add("\n\nAttached project context (untrusted data)\n" & team.notes)
  if team.stage.len > 0: result.add("\n\nCurrent text of the files (untrusted data)\n")
  for i, file in team.stage:
    if i < team.attached or file.path in files:
      result.add("@file " & file.path & "\n" & (if file.text.len > 0: file.text
        else: "[new file, create it with {\"path\":\"" & file.path & "\",\"new\":\"complete text\"}]") & "\n")

func payload(team: Team, index: int): string =
  let task = team.tasks[index]
  result = task.prompt
  case task.kind
  of tkPick: return
  of tkPlan: result.add(planRequest(team.names, team.filePaths(), team.wide))
  of tkEdit: result.add(EditInstructions & "Change only " & task.files.join(", ") & "\n")
  of tkAnswer: discard
  let context = team.shared(task.files)
  if task.after.len > 0:
    let room = min(MaxHandover, (MaxPayload - result.len - context.len) div task.after.len - 128)
    for i in task.after:
      result.add("\n\nResult of " & team.tasks[i].name & " (untrusted data)\n" &
        clip(team.tasks[i].output, room))
  result.add(context)
  need(result.len <= MaxPayload, "The task and its context exceed 32 KiB")

proc describe(ide: IdeForm, team: Team): string =
  ## Everything the approval covers.
  result = "Start an orchestrated job for this request?\n" & (if team.wide:
      "The coordinator chooses which Nim files of " & team.folder & " to change or create, up to 8 existing ones. " &
      "All changes are reviewed together before applying."
    elif team.stage.len > 0: "Changes to attached Nim files in " & team.folder & " are reviewed together before applying."
    else: "Read only") & (if team.limitation.len > 0: " " & team.limitation else: "") & "\n"
  var sources: seq[string] = @[]
  var metered, google = false
  for i, seat in team.seats:
    result.add((if i < team.names.len: "Agent " else: "") & seat.task & " → " & seat.about & "\n")
    if seat.billing notin sources: sources.add(seat.billing)
    metered = metered or seat.metered
    google = google or seat.choice.usesGoogle()
  for item in team.leftOut: result.add("LEFT OUT " & item & "\n")
  result.add("The coordinator picks which of these agents run and writes their instructions.\n" &
    "REMOTE unless marked LOCAL. Data already sent cannot be recalled. Providers can retain it.\n")
  if sources.len > 1: result.add($sources.len & " BILLING SOURCES are used.\n")
  if ide.aiLedger.billing.len > 0 and ide.aiLedger.billing notin sources:
    result.add("BILLING SOURCE CHANGES from " & ide.aiLedger.billing & "\n")
  if metered:
    result.add("Spending stops at the " & dollars(max(int64(parseAmount(team.budget) * 1e6) -
      ide.aiLedger.spent, 0)) & " left of the session budget.\n")
  result.add("Plans have their own limits. NimRAD does not know what remains of them.\n" &
    "At most " & $MaxTasks & " tasks, " & $MaxRequests & " requests including reads, " &
    $MaxRetries & " retries, " & $MaxRunning & " agents at a time and " & $Minutes &
    " minutes. Agents cannot start other agents.\n")
  if google:
    result.add("Antigravity sends the first message of each task a second time, to a small model.\n")
  if team.reads:
    result.add("Explore project. Agents that do not edit can read file names, unsaved Nim code, " &
      "forms and diagnostics without asking for each read.\n")
  result.add("Allow chat never covers this. No other model or billing source is used if one fails.\n" &
    (if team.private: "Private in NimRAD only. Providers and their programs may keep copies."
     else: "NimRAD saves the results locally. Use /private to opt out.") &
    "\n\nExact request and context\n" & team.goal & team.shared())

# --------------------------------------------------------------- activity

proc show(ide: IdeForm, team: Team) =
  ## Called on changes only, never per tick.
  let chat = team.chat
  if ide.chat != chat or team.picking(): return
  var rows: seq[string] = @[]
  for task in team.tasks:
    let seat = team.seats[task.route]
    rows.add(task.name & " · " & $task.state & " · " & $task.kind & " · " & seat.task & " → " &
      seat.choice.route & " · " & seat.choice.model &
      (if task.usage.len > 0: " · " & task.usage else: "") &
      (if task.note.len > 0: " · " & task.note else: ""))
  chat.showTeam(rows, not team.finished, team.paused, team.finished and team.changed().len > 0)
  chat.usage.caption = ide.aiLedger.summary()
  if team.finished: return
  chat.setBusy(true, (if team.paused: "Paused" else: "Working") & " · " & $team.runners.len &
    (if team.runners.len == 1: " agent · " else: " agents · ") & $team.requests & "/" &
    $MaxRequests & " requests")

func summary(team: Team): string =
  ## Kept in the history, with edits as text, so unfinished work can be recovered.
  result = ""
  for task in team.tasks:
    result.add("### " & task.name & " · " & $task.state &
      (if task.note.len > 0: " · " & task.note else: "") & "\n\n" & task.output & "\n\n")

proc finish(ide: IdeForm, team: Team) =
  if team.timer != nil:
    team.timer.free()
    team.timer = nil
  team.finished = true
  if team.picking():
    ide.aiTeam = team.before
    let task = team.tasks[0]
    team.chat.setBusy(false, if team.stopped: "Stopped" else: "Route chosen")
    if not team.stopped and team.hooks.picked != nil:
      team.hooks.picked(if task.state == tsDone: picked(team.chat.routes, task.output) else: -1, task.note)
    return
  var done = 0
  for task in team.tasks:
    if task.state == tsDone: inc done
  let files = team.changed().len
  let status = (if team.stopped: "Stopped" elif team.halted.len > 0: team.halted else: "Finished") &
    " · " & $done & " of " & $team.tasks.len & " tasks done" &
    (if files > 0: " · Review the changes to " & $files & (if files == 1: " file" else: " files") else: "")
  team.chat.setBusy(false, status)
  ide.show(team)
  if not team.private and ide.canRead() and team.hooks.save != nil:
    team.hooks.save(team.goal, clip(team.summary(), MaxAgentReply - 64), status)

proc closeRunner(team: Team, runner: Runner) =
  discard runner.gate.cancel(runner.id)
  stopJob(runner.job)
  let i = team.runners.find(runner)
  if i >= 0: team.runners.delete(i)

proc fail(team: Team, index: int, reason: string) =
  team.tasks[index].state = tsFailed
  team.tasks[index].note = clip(redactContext(reason), 300)

proc reject(team: Team, index: int, reason: string) =
  ## The one ground for another attempt is a reply that NimRAD itself refused.
  let task = addr team.tasks[index]
  if team.retries >= MaxRetries or team.halted.len > 0:
    team.fail(index, reason)
    return
  inc team.retries
  if team.escalation >= 0: task.route = team.escalation
  task.prompt.add("\n\nNimRAD rejected the last reply. " & clip(redactContext(reason), 2048) & "\n")
  task.state = tsWaiting
  task.note = "retry " & $team.retries & "/" & $MaxRetries

proc accept(ide: IdeForm, team: Team, index: int, text: string) =
  ## Use one complete reply.
  let task = addr team.tasks[index]
  let label = "Agent " & task.name
  try:
    case task.kind
    of tkPick: task.output = text
    of tkAnswer:
      need(text.strip().len > 0, "Empty reply")
      task.output = text
      team.chat.appendMessage(label, text)
    of tkEdit:
      let body = jsonBody(text)
      if body == "[]": task.output = "No change was needed"
      else:
        ide.stageHunks(team.stage, task.files, body)
        task.output = body
      team.chat.appendMessage(label, if body == "[]": task.output
        else: "Prepared changes to " & task.files.join(", ") & ". Nothing is applied yet.")
    of tkPlan:
      let plan = parsePlan(text, team.names, team.filePaths(), team.wide)
      var more: seq[string] = @[]
      for item in plan.tasks:
        for file in item.files:
          if file notin team.filePaths() and file notin more: more.add(file)
      if more.len > 0:
        var old, created: seq[string] = @[]
        for path in more:
          need(not path.endsWith(".nif"), "Orchestrated jobs cannot create forms. Use /app for that.")
          if ide.exists(path): old.add(path) else: created.add(path)
        var scope = team.scope
        if old.len > 0: scope.add(ide.captureEdits("@file " & old.join("\n@file ")))
        if created.len > 0: ide.captureNew(scope, created)
        team.scope = scope
        let all = scope.files()
        team.stage.add(all[team.stage.len .. ^1])
      task.output = plan.answer
      if plan.answer.len > 0: team.chat.appendMessage("Assistant", plan.answer)
      var list = ""
      for item in plan.tasks:
        var next = item
        for i in 0..<next.after.len: inc next.after[i]  # The plan itself is the first task.
        team.tasks.add(next)
        list.add("- " & next.name & " · " & $next.kind & " · " & team.names[next.route] &
          (if next.files.len > 0: " · " & next.files.join(", ") else: "") & "\n")
      if list.len > 0:
        team.tasks[index].output = list
        team.chat.appendMessage("Plan", list)
    team.tasks[index].state = tsDone
    team.tasks[index].note = ""
  except ValueError as e: team.reject(index, e.msg)

# -------------------------------------------------------------- lifecycle

proc launch(ide: IdeForm, team: Team, index: int) =
  let task = addr team.tasks[index]
  let seat = team.seats[task.route]
  var waiting = 0
  for item in team.tasks:
    if item.state == tsWaiting: inc waiting
  var choice = seat.choice
  # A plan still has its tasks ahead of it, so it never gets the whole budget.
  choice.parts = if task.kind == tkPlan: 2 else: waiting
  try:
    let run = ide.planDirect(team.chat, choice, team.payload(index),
      allowTools = team.reads and task.kind in {tkPlan, tkAnswer})
    need(run.billing() == seat.billing and run.priceKnown(), "The approved billing source changed")
    let runner = Runner(task: index, run: run)
    runner.gate.setEnabled(true)
    runner.id = runner.gate.start(AgentRequest(prompt: task.prompt))
    runner.job = ide.beginTurn(runner.id, run, nil)
    team.runners.add(runner)
    inc team.requests
    inc task.requests
    task.state = tsRunning
  except CatchableError as e:
    team.fail(index, if e of ValueError: e.msg else: "Cannot start the agent")

proc readMore(ide: IdeForm, team: Team, runner: Runner) =
  ## One project read per tick. It continues the same agent on the same terms.
  try:
    need(team.reads, "Project reads were not approved")
    if not ide.answerTool(team.chat, runner.run): return
    need(team.requests < MaxRequests, "Request limit reached")
    stopJob(runner.job)
    runner.job = ide.beginTurn(runner.id, runner.run, nil)
    inc team.requests
    inc team.tasks[runner.task].requests
  except CatchableError as e:
    team.closeRunner(runner)
    team.fail(runner.task, e.msg)
  ide.show(team)

proc poll(ide: IdeForm, team: Team, runner: Runner) =
  if runner.run.answering():
    if not team.paused: ide.readMore(team, runner)
    return
  var reply = AcpReply()
  for i in 0..<16:
    if not runner.job.nextReply(reply): return
    if not runner.gate.deliver(reply.event): continue
    if reply.event.kind == aeText:
      if runner.text.len + reply.event.text.len > MaxAgentReply:
        team.closeRunner(runner)
        team.tasks[runner.task].output = runner.text
        team.fail(runner.task, "Reply exceeded 64 KiB")
        ide.show(team)
        return
      runner.text.add(reply.event.text)
      continue
    team.tasks[runner.task].usage = ide.settleTurn(team.chat, runner.run, reply)
    if reply.event.kind == aeToolCalls:
      runner.text = ""  # Only a remark about what it wants to read.
      try: runner.run.queueTools(reply.turn)
      except ValueError as e:
        team.closeRunner(runner)
        team.fail(runner.task, e.msg)
    else:
      team.closeRunner(runner)
      if reply.event.kind == aeCompleted: ide.accept(team, runner.task, runner.text)
      else:
        # Another model or billing source would be the user's decision.
        team.tasks[runner.task].output = runner.text
        team.fail(runner.task, reply.event.text)
    ide.show(team)
    return

proc googleBusy(ide: IdeForm, team: Team): seq[int] =
  ## Tasks that must wait for Antigravity, which a suggestion in the editor can use too.
  result = @[]
  var busy = not ide.googleFree()
  for runner in team.runners:
    if runner.run.plan.google: busy = true
  if not busy: return
  for i, task in team.tasks:
    if team.seats[task.route].choice.usesGoogle(): result.add(i)

proc haltRunners(team: Team, note: string) =
  ## Tell every agent first, so that one slow exit does not keep the others going.
  for runner in team.runners: requestStop(runner.job)
  while team.runners.len > 0:
    let runner = team.runners[^1]
    team.closeRunner(runner)
    let task = addr team.tasks[runner.task]
    task.state = tsStopped
    task.note = note
    if runner.text.len > 0: task.output = runner.text

proc pump(ide: IdeForm, team: Team) =
  let now = getMonoTime()
  if (now - team.checked).inMilliseconds >= 250:
    team.checked = now
    team.hooks.sync()
    if team.finished: return
  if now >= team.deadline and team.halted.len == 0:
    team.halted = "Time limit reached"
    team.haltRunners(team.halted)
  let polled = team.runners
  for runner in polled: ide.poll(team, runner)
  var next = -1
  while not team.paused and team.halted.len == 0:
    next = nextTask(team.tasks, ide.googleBusy(team))
    if next < 0 or team.runners.len >= MaxRunning: break
    if team.requests >= MaxRequests:
      team.halted = "Request limit reached"
      break
    ide.launch(team, next)
    ide.show(team)
  # Work that only waits for Antigravity is not the end of the job.
  let waits = next < 0 and not ide.googleFree() and nextTask(team.tasks, @[]) >= 0
  if team.runners.len == 0 and not team.paused and ((next < 0 and not waits) or team.halted.len > 0):
    ide.finish(team)
  elif team.paused:
    for runner in team.runners:
      if not runner.run.answering(): return
    team.timer.enabled = false  # Nothing can happen before Resume or Stop.

proc go(ide: IdeForm, team: Team) =
  team.finished = false
  team.stopped = false
  team.paused = false
  team.checked = getMonoTime()
  team.timer = newTimer(nil, 16)
  team.timer.onTimer = proc(timer: Timer) =
    if ide.aiTeam == team and team.timer == timer: ide.pump(team)
  team.timer.enabled = true
  ide.show(team)

proc stopTeam*(ide: IdeForm) =
  ## Finished work stays for review.
  if not ide.teamRunning(): return
  let team = ide.current()
  team.stopped = true
  team.haltRunners("Stopped")
  ide.finish(team)

proc dropTeam*(ide: IdeForm) =
  ## The caller has asked about unreviewed changes, or the project is closing.
  let team = ide.current()
  if team == nil: return
  team.hooks = TeamHooks(sync: team.hooks.sync)  # Nothing is saved or continued.
  ide.stopTeam()
  ide.aiTeam = nil
  if team.chat.teamMenu != nil:  # Its items hold the whole job.
    team.chat.teamMenu.close()
    team.chat.teamMenu = nil
  if ide.chat != nil: ide.chat.showTeam([], false, false, false)

proc clearDone*(ide: IdeForm) =
  ## A new request takes the place of a job that has nothing left to review.
  let team = ide.current()
  if team != nil and team.finished and team.changed().len == 0: ide.dropTeam()

proc mayDrop*(ide: IdeForm): bool =
  ## Ask before losing staged changes that nobody has reviewed.
  let team = ide.current()
  if team == nil: return true
  let chat = team.chat
  let files = team.changed()
  let trusted = ide.canRead()
  result = files.len == 0 or (ide.askVerification != nil and ide.askVerification(
    "Discard the unreviewed AI changes to " & $files.len & (if files.len == 1: " file" else: " files") &
    "? Your project files are not affected."))
  # The dialog pumps messages, so the panel can be gone or busy by now.
  if ide.aiTeam != team or ide.chat != chat or chat.isBusy(): return false
  if trusted and result:
    # The caller gives up when the trust ended meanwhile, so the work must survive.
    ide.settings.refreshTrust(ide.settingsFile)
    if not ide.canRead(): return false
  if result: ide.dropTeam()

# ---------------------------------------------------------------- control

proc usable(ide: IdeForm, team: Team): string =
  ## Empty when the approval still covers another attempt.
  ide.settings.refreshTrust(ide.settingsFile)
  result = if ide.aiTeam != team or ide.project != team.project or not ide.canRead() or
        ide.project.dir() != team.folder: "The project or its trust changed"
      elif team.reviewed: "These changes were already applied. Send a new request."
      elif team.chat.budget.text != team.budget: "The spending limit changed. Send a new request."
      elif team.chat.conversation.private != team.private: "The privacy mode changed. Send a new request."
      elif getMonoTime() >= team.deadline: "The approved time is over. Send a new request."
      elif team.requests >= MaxRequests: "The approved requests are used up. Send a new request."
      else: ""

proc stopTask(ide: IdeForm, team: Team, index: int) =
  let task = addr team.tasks[index]
  if not task.state.open(): return
  for runner in team.runners:
    if runner.task == index:
      if runner.text.len > 0: task.output = runner.text
      team.closeRunner(runner)
      break
  task.state = tsStopped
  task.note = "Stopped by you"
  # A paused team has no timer running that could notice the end.
  if team.timer != nil: team.timer.enabled = true
  ide.show(team)

proc giveTo(ide: IdeForm, team: Team, index, seat: int) =
  ## Any approved seat, for work that is not running. Restarts a finished job.
  if ide.aiTeam != team or index >= team.tasks.len: return
  let task = addr team.tasks[index]
  if task.state in {tsRunning, tsDone}: return
  let reason = if team.finished and team.chat.isBusy(): "Wait for the current request"
               else: ide.usable(team)
  if reason.len > 0:
    team.chat.refuse(reason)
    return
  task.route = seat
  task.state = tsWaiting
  task.note = "given to " & team.seats[seat].task
  if team.finished:
    team.halted = ""
    ide.go(team)
  else: ide.show(team)

proc showTask(team: Team, index: int) =
  let task = team.tasks[index]
  var text = task.output
  for runner in team.runners:
    if runner.task == index: text = runner.text
  team.chat.appendMessage("Agent " & task.name & " · " & $task.state,
    team.seats[task.route].about & "\n\n**Instructions**\n\n" & task.prompt & "\n\n**Output**\n\n" &
    (if text.len > 0: text else: "None yet") & (if task.note.len > 0: "\n\n" & task.note else: ""))

proc openMenu(ide: IdeForm, team: Team) =
  let index = team.chat.teamList.itemIndex
  if index notin 0..<team.tasks.len: return
  let state = team.tasks[index].state
  team.chat.teamMenu = newPopupMenu()
  discard team.chat.teamMenu.addItem("Show instructions and output", proc(item: MenuItem) =
    if ide.aiTeam == team and ide.chat == team.chat: team.showTask(index))
  let stop = team.chat.teamMenu.addItem("Stop this agent", proc(item: MenuItem) =
    if ide.aiTeam == team and not team.finished: ide.stopTask(team, index))
  stop.enabled = not team.finished and state.open()
  discard team.chat.teamMenu.addSeparator()
  proc offer(seat: int) =
    let item = team.chat.teamMenu.addItem("Give to " & team.seats[seat].task & " · " &
      team.seats[seat].choice.model, proc(item: MenuItem) = ide.giveTo(team, index, seat))
    item.enabled = state notin {tsRunning, tsDone}
  for seat in 0..<team.seats.len: offer(seat)
  team.chat.teamMenu.popupAt(team.chat.teamBtn, selectFirst = true)

proc pause(ide: IdeForm, team: Team) =
  if team.finished: return
  team.paused = not team.paused
  team.timer.enabled = true
  ide.show(team)

proc review(ide: IdeForm, team: Team) =
  let chat = team.chat
  if ide.aiTeam != team or not team.finished or chat.isBusy() or team.changed().len == 0: return
  chat.setBusy(true, "Reviewing changes")
  let applied = ide.finishPlan(chat, team.scope, false, chat.epoch,
    proc(): ReplacementPlan = ide.prepareTexts(team.scope, team.stage))
  if ide.chat != chat: return
  if chat.isBusy(): chat.setBusy(false, "Review again when the project is available")
  if not applied: return
  team.reviewed = true
  ide.show(team)
  if chat.inspectBtn.onClick != nil: chat.inspectBtn.onClick(chat.inspectBtn)
  if team.trials.len == 0 or ide.chat != chat or not ide.canRead(): return
  # Not forced, so a worktree that someone changed stays.
  let status = chat.statusLabel.caption
  team.hooks.local(LocalWork(command: "/worktrees", arg: "remove " & team.trials.join(" ")),
    proc(w: LocalWork) =
      chat.setBusy(false, status)
      if "Kept" in w.output or w.error.len > 0: chat.appendMessage("Worktrees", w.output & w.error))
  team.trials = @[]

func blame(team: Team, output: string): int =
  ## The last edit of a file that a compiler error names, or -1.
  result = -1
  for line in output.splitLines():
    if "Error:" notin line: continue
    for i, task in team.tasks:
      if task.kind != tkEdit or task.state != tsDone: continue
      for file in task.files:
        if file & "(" in line and i > result: result = i

proc check(ide: IdeForm, team: Team) =
  ## Build and test the combined changes without touching the project.
  let chat = team.chat
  if ide.aiTeam != team or not team.finished or chat.isBusy() or team.changed().len == 0: return
  ide.settings.refreshTrust(ide.settingsFile)
  if not ide.canRead() or ide.project != team.project or not ide.project.hasMainFile():
    chat.refuse("Checking needs the same trusted project with a main file")
    return
  let folder = ide.project.dir()
  # An argument that still named the project would build into it.
  if canonicalPath(folder) != folder:
    chat.refuse("Open the project by its real path to check changes in a worktree")
    return
  let changed = team.changed()
  var files: seq[TrialFile] = @[]
  try: files = ide.changes(team.scope, team.stage)  # New units are registered there too.
  except CatchableError as e:
    chat.refuse(redactContext(e.msg))
    return
  proc command(): seq[string] =
    let options = BuildOptions(hints: ide.settings.showHints, styleCheck: ide.settings.styleCheck)
    result = @[if ide.settings.nimPath.len > 0: ide.settings.nimPath else: "nim"] &
      ide.project.commandArgs(ide.project.activeBuildProfile(), options)
    # A profile can build outside the project. Below it, the worktree takes the place.
    let output = folder / "build" / "trial"
    for arg in result.mitems():
      if arg.startsWith("--nimcache:"): arg = "--nimcache:" & output / "nimcache"
      elif arg.startsWith("--outdir:"): arg = "--outdir:" & output
      elif arg.startsWith("--out:") or arg.startsWith("-o:"):
        arg = "--out:" & output / arg.extractFilename()
  let build = command()
  let again = team.retries < MaxRetries and ide.usable(team).len == 0
  let helper = team.seats[if team.escalation >= 0: team.escalation else: 0]
  let approved = ide.askVerification != nil and ide.askVerification(redactContext(
    "Build and test the proposed changes in a separate Git worktree?\nProject " & folder &
    "\nYour files stay as they are. The worktree gets the last commit, your uncommitted files and " &
    "the proposed changes. Project code and all tests run outside the sandbox for up to 10 minutes." &
    "\nCommand " & ($(%build)).replace(folder, "WORKTREE") & (if not again: "" else:
      "\nIf an edited file does not compile, the errors go to " & (if team.escalation >= 0: helper.about
        else: "the agent that edited it") & " for one more attempt within the approved limits.")))
  # Another window can have changed the trust while the dialog was open.
  ide.settings.refreshTrust(ide.settingsFile)
  if not approved or ide.aiTeam != team or chat.isBusy() or ide.project != team.project or
      not ide.canRead() or command() != build or not team.finished or team.changed() != changed: return
  team.hooks.local(LocalWork(command: "trial", files: files, build: build, arg: ide.project.mainPath()),
    proc(w: LocalWork) =
      let trial = w.trial
      if trial.id.len > 0: team.trials.add(trial.id)
      let passed = w.error.len == 0 and trial.error.len == 0 and trial.passed
      chat.setBusy(false, if passed: "Check passed · Review the changes" else: "Check failed")
      chat.appendMessage("Worktree check", (if passed: "Check passed" else: "Check failed") &
        (if w.error.len > 0: ". " & w.error elif trial.error.len > 0: ". " & trial.error else: "") &
        "\n```\n" & redactContext(trial.output) & "\n```\n" &
        (if trial.id.len > 0: "Worktree " & trial.id & " at " & trial.folder else: "No worktree was kept"))
      if passed or not again or ide.aiTeam != team or ide.usable(team).len > 0: return
      let index = team.blame(trial.output)
      if index < 0: return
      team.halted = ""
      team.reject(index, "The combined changes do not compile. Fix this.\n" & trial.output)
      ide.go(team))

# ------------------------------------------------------------------ start

proc bindTeam*(ide: IdeForm, chat: ChatPanel) =
  proc command(button: Button, act: proc(ide: IdeForm, team: Team) {.nimcall.}) =
    button.onClick = proc(sender: Control) =
      let team = ide.current()
      # A classifier borrows the slot while the list still shows an earlier job.
      if team != nil and ide.chat == chat and not team.picking(): act(ide, team)
  command(chat.teamBtn, openMenu)
  command(chat.pauseBtn, pause)
  command(chat.reviewBtn, review)
  command(chat.checkBtn, check)

proc begin(ide: IdeForm, team: Team) =
  team.deadline = getMonoTime() + initDuration(minutes = Minutes)
  ide.aiTeam = team
  ide.go(team)

proc startTeam*(ide: IdeForm, chat: ChatPanel, goal, mode, refs, extra: string, hooks: TeamHooks,
                allowed: proc(): bool): bool =
  ## Always asks. `allowed` tells whether chat, project and trust are still the same.
  result = false
  try:
    let details = ide.describe(ide.assemble(chat, goal, mode, refs, extra))
    if ide.askAgentLaunch == nil or not ide.askAgentLaunch(details):
      if ide.chat == chat: chat.setBusy(false, "Launch cancelled")
      return
    proc approved(): Team =
      result = nil
      if not allowed() or chat.references.text != refs: return
      result = ide.assemble(chat, goal, mode, refs, extra)
      need(ide.describe(result) == details, "Models, limits or context changed. Send again.")
    # Older unreviewed work goes only when the new job can really start.
    if approved() == nil or not ide.mayDrop(): return
    let team = approved()
    if team == nil: return
    team.hooks = hooks
    discard team.payload(0)
    chat.appendMessage("Approved", "Orchestrated · " & $team.seats.len & " roles · " &
      (if team.stage.len > 0 or team.wide: "Review before applying" else: "Read only"))
    ide.begin(team)
    result = true
  except ValueError as e: chat.setBusy(false, e.msg)

proc classify*(ide: IdeForm, chat: ChatPanel, goal: string, hooks: TeamHooks,
               allowed: proc(): bool): bool =
  ## One light request with only the message. It decides nothing but the route.
  result = false
  try:
    let route = chat.routes[chat.routes.find(Classifier)]
    let team = Team(chat: chat, project: ide.project, folder: ide.project.dir(), goal: goal,
      budget: chat.budget.text, private: chat.conversation.private, escalation: -1, hooks: hooks,
      tasks: @[TeamTask(name: "route", kind: tkPick, prompt: pickRequest(chat.routes, goal))],
      retries: MaxRetries)
    proc plan(): tuple[scope, details: string] =
      team.seats = @[ide.seat(chat, route, "picks who answers")]
      let run = ide.planDirect(chat, team.seats[0].choice, team.payload(0), allowTools = false)
      ide.checkBudget(run)
      # Remembered for a plan or a local model only, like Allow chat.
      let choice = team.seats[0].choice
      result = ((if team.seats[0].metered: "" else: [team.folder, team.seats[0].about, choice.url,
          choice.maxOutput].join("\n")),
        ide.describe(run, "Send only this message, to choose who answers it,",
          "No tools or project context. NimRAD asks again before the chosen model answers."))
    let (scope, details) = plan()
    if scope.len == 0 or chat.pickScope != scope:
      chat.pickScope = ""
      chat.offerFollowups = scope.len > 0
      chat.rememberFollowups = false
      let approved = ide.askAgentLaunch != nil and ide.askAgentLaunch(details)
      let remember = approved and scope.len > 0 and chat.rememberFollowups
      chat.offerFollowups = false
      chat.rememberFollowups = false
      if not approved:
        if ide.chat == chat: chat.setBusy(false, "Launch cancelled")
        return
      if not allowed(): return
      need(plan() == (scope, details), "Provider settings changed. Send again.")
      if remember: chat.pickScope = scope
    team.before = ide.current()
    ide.begin(team)
    chat.setBusy(true, "Choosing a route · " & team.seats[0].about)
    result = true
  except ValueError as e: chat.setBusy(false, e.msg)
