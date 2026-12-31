## What AI Chat shows above the message box while planning: questions to answer, the steps
## of the plan as a checklist, and what can be done with them. Everything here is local.

when defined(nimradNoAi):
  {.error: "AI-free builds must not import aiplanbar".}

import std/[math, strutils]
import nimvcl
import ./aiapp

type
  PlanAction* = enum
    paStart, paChange, paSave, paNext, paSkip, paBack, paAnswer, paRecommend, paEnough

  PlanBar* = ref object
    root*, ask*: Panel
    grill*: CheckBox           ## Ask thoroughly, one question at a time.
    steps*: ListBox
    buttons*: array[PlanAction, Button]
    answers*: seq[ComboBox]
    onAction*: proc(action: PlanAction) {.closure.}
    questions: ScrollBox
    asked: seq[Question]
    rows, texts: Panel
    fitted: float32            ## The width that the questions were wrapped for.

proc row(parent: Container, height: float32, align: Align): Panel =
  result = newPanel(parent)
  result.height = height
  result.align = align
  result.borderStyle = pbNone

proc fit(bar: PlanBar) =
  ## Questions wrap, so their height follows from the width of the panel.
  # A hidden panel has no width of its own yet.
  bar.fitted = if bar.root.parent != nil: bar.root.parent.width else: bar.ask.width
  let width = max(bar.fitted - 32, 80)
  var total = 0'f32
  for c in bar.questions.children:
    if c of Label:
      c.height = if c.canMeasure: ceil(c.measure(c.caption, c.font, width).h) + 6 else: 24
    total += c.height
  let limit = if bar.root.parent == nil: 260'f32 else: max(bar.root.parent.height * 0.45'f32, 110)
  bar.ask.height = min(total + 8, limit) + 34

proc newPlanBar*(parent: Container): PlanBar =
  let bar = PlanBar()
  result = bar
  proc button(row: Panel, action: PlanAction, caption, hint: string, width: float32) =
    let b = newButton(row, caption, width = width, height = 28)
    b.align = alLeft
    b.hint = hint
    b.onClick = proc(sender: Control) =
      if bar.onAction != nil: bar.onAction(action)
    bar.buttons[action] = b
  bar.root = row(parent, 34, alBottom)
  bar.root.padding = spacing(6, 2, 6, 2)
  bar.root.visible = false
  bar.rows = row(bar.root, 30, alBottom)
  bar.rows.padding = spacing(0, 1, 0, 1)
  button(bar.rows, paStart, "Start in Edit", "Do the steps one by one. You approve and review each of them.", 100)
  button(bar.rows, paChange, "Change…", "Edit, add, remove or move steps", 76)
  button(bar.rows, paSave, "Save to project…", "Write the plan as a Markdown file, after showing it", 126)
  button(bar.rows, paNext, "Next step", "Send the next step. What you typed in the message box goes along.", 84)
  button(bar.rows, paSkip, "Skip", "Leave this step out", 52)
  button(bar.rows, paBack, "Back to Plan", "Keep what is done and plan the rest again", 100)
  bar.grill = newCheckBox(bar.rows, "Grill me", width = 96, height = 28)
  bar.grill.align = alLeft
  bar.grill.hint = "Question me thoroughly, one decision after another, before writing the plan"
  bar.steps = newListBox(bar.root)
  bar.steps.align = alClient
  bar.steps.showClippedHints = true
  bar.steps.name = "Steps of the plan"

  bar.ask = row(parent, 120, alBottom)
  bar.ask.padding = spacing(6, 2, 6, 2)
  bar.ask.visible = false
  bar.texts = row(bar.ask, 30, alBottom)
  bar.texts.padding = spacing(0, 1, 0, 1)
  button(bar.texts, paAnswer, "Send answers", "Send the answers above", 104)
  button(bar.texts, paRecommend, "Use recommendations", "Send the recommended answer to every question", 172)
  button(bar.texts, paEnough, "Plan now", "Stop asking and write the plan from the answers so far", 78)
  bar.questions = newScrollBox(bar.ask)
  bar.questions.align = alClient
  bar.questions.padding = spacing(0, 0, 8, 0)
  bar.ask.onResize = proc(sender: Control) =
    if bar.ask.visible and bar.root.parent.width != bar.fitted: bar.fit()

proc show*(bar: PlanBar, app: AppPlan, questions: seq[Question], mode: string, idle, room: bool) =
  ## `room` is false while the chat shows something else, such as the setup.
  let planned = app != nil and app.steps.len > 0 and not (app.finished() and mode == "Plan")
  let working = app.waiting() and mode == "Edit"
  let asking = questions.len > 0 and mode == "Plan"
  let actions = {paStart: planned and not working and not app.finished(), paChange: planned and not working and
    not app.finished(), paSave: planned and not working, paNext: working, paSkip: working, paBack: working}
  for (action, on) in actions:
    bar.buttons[action].visible = on
    bar.buttons[action].enabled = idle
  bar.buttons[paStart].caption = if planned and app.next > 0: "Go on in Edit" else: "Start in Edit"
  bar.grill.visible = mode == "Plan" and not planned
  bar.grill.enabled = idle
  var lines: seq[string] = @[]
  if planned:
    for i, step in app.steps:
      lines.add((if i < app.next: "✓ " elif i == app.next: "▸ " else: "   ") & $(i + 1) & ". " & step.title &
        " · " & step.files.join(", "))
  if bar.steps.items.count != lines.len or (block:
      var same = true
      for i, line in lines: same = same and bar.steps.items[i] == line
      not same):
    bar.steps.clear()
    for line in lines: bar.steps.add(line)
    if planned: bar.steps.itemIndex = min(app.next, lines.high)
  bar.steps.visible = planned
  bar.root.height = 34 + (if planned: float32(min(lines.len, 5)) * bar.steps.itemHeight + 6 else: 0)
  bar.root.visible = room and not asking and (planned and mode in ["Plan", "Edit"] or bar.grill.visible)
  if bar.asked != questions:
    bar.asked = questions
    bar.answers = @[]
    while bar.questions.controlCount > 0: bar.questions[0].free()
    for i, question in questions:
      let label = newLabel(bar.questions, (if questions.len > 1: $(i + 1) & ". " else: "") & question.text,
        width = 100, height = 24)     # A given size turns autoSize off.
      label.align = alTop
      label.wordWrap = true
      let answer = newComboBox(bar.questions, height = 30)
      answer.align = alTop
      for option in question.options: discard answer.addItem(option)
      if question.options.len > 0: answer.text = question.options[0]
      answer.hint = "Pick an answer or type your own. The first one is recommended."
      label.focusControl = answer
      bar.answers.add(answer)
  for action in [paAnswer, paRecommend, paEnough]: bar.buttons[action].enabled = idle
  bar.buttons[paEnough].visible = bar.grill.checked
  bar.ask.visible = room and asking
  if bar.ask.visible: bar.fit()

proc answerText*(bar: PlanBar, recommended: bool): string =
  ## One message that makes sense without the questions.
  result = ""
  for i, question in bar.asked:
    let answer = if recommended: (if question.options.len > 0: question.options[0] else: "Decide for me")
                 else: bar.answers[i].text.strip()
    result.add(question.text & "\n→ " & (if answer.len > 0: answer else: "Decide for me") & "\n")
  result = result.strip()

proc names(text: string): seq[string] =
  result = @[]
  for part in text.split({',', '\n'}):
    if part.strip().len > 0: result.add(part.strip())

proc changePlan*(app: AppPlan, problem: proc(steps: seq[AppStep]): string): bool =
  ## Edit the steps that are not done. `problem` says why they cannot be used.
  var steps = app.steps[app.next .. ^1]
  let d = newForm(nil, 760, 500)
  d.caption = "Change Plan"
  d.borderStyle = bsSizeable
  d.position = poScreenCenter
  d.constraints = constraints(minWidth = 560, minHeight = 380)
  let foot = row(d, 48, alBottom)
  foot.padding = spacing(12, 8, 12, 8)
  let cancel = newButton(foot, "Cancel", width = 90, height = 32)
  cancel.align = alRight
  cancel.modalResult = mrCancel
  cancel.isCancel = true
  let ok = newButton(foot, "OK", width = 90, height = 32)
  ok.align = alRight
  let note = newLabel(foot, "Finished steps are not shown.", width = 100, height = 32)
  note.align = alClient
  note.layout = vaCenter
  note.wordWrap = true
  let left = row(d, 0, alLeft)
  left.width = 240
  left.padding = spacing(12, 12, 6, 0)
  let tools = row(left, 34, alBottom)
  tools.padding = spacing(0, 4, 0, 0)
  let list = newListBox(left)
  list.align = alClient
  list.name = "Steps"
  let right = row(d, 0, alClient)
  right.padding = spacing(6, 12, 12, 0)
  proc field(caption, hint: string): Edit =
    let label = newLabel(right, caption, width = 100, height = 24)
    label.align = alTop
    result = newEdit(right, height = 30)
    result.align = alTop
    result.placeholder = hint
    label.focusControl = result
  let title = field("&Title", "")
  let files = field("&Files it creates or changes", "customers.nim, tests/tcustomers.nim")
  let reads = field("&Other files it needs to see", "")
  let label = newLabel(right, "&What to do", width = 100, height = 24)
  label.align = alTop
  let task = newMemo(right)
  task.align = alClient
  task.wordWrap = true
  label.focusControl = task

  var at = -1
  var filling = false
  proc keep() =
    if at notin 0 .. steps.high: return
    steps[at] = AppStep(title: title.text.strip(), task: task.text.strip(), files: names(files.text),
                        reads: names(reads.text))
    list.items[at] = steps[at].title
  proc open(index: int) =
    at = index
    filling = true
    let step = if at in 0 .. steps.high: steps[at] else: AppStep()
    title.text = step.title
    files.text = step.files.join(", ")
    reads.text = step.reads.join(", ")
    task.text = step.task
    list.itemIndex = at
    filling = false
  proc refill(index: int) =
    filling = true
    list.clear()
    for step in steps: list.add(step.title)
    filling = false
    open(clamp(index, 0, steps.high))
  list.onChange = proc(sender: Control) =
    if filling or list.itemIndex == at: return
    let index = list.itemIndex
    keep()
    open(index)
  proc tool(caption, hint: string, width: float32, act: proc()) =
    let b = newButton(tools, caption, width = width, height = 28)
    b.align = alLeft
    b.hint = hint
    b.onClick = proc(sender: Control) =
      keep()
      act()
  tool("Add", "Add a step after this one", 48, proc() =
    steps.insert(AppStep(title: "New step"), at + 1)
    refill(at + 1))
  tool("Remove", "Remove this step", 68, proc() =
    if steps.len > 1:
      steps.delete(at)
      refill(at))
  tool("Up", "Move this step up", 40, proc() =
    if at > 0:
      swap(steps[at], steps[at - 1])
      refill(at - 1))
  tool("Down", "Move this step down", 54, proc() =
    if at < steps.high:
      swap(steps[at], steps[at + 1])
      refill(at + 1))
  ok.onClick = proc(sender: Control) =
    keep()
    let why = problem(steps)
    if why.len > 0: note.caption = why
    else: d.modalResult = mrOk
  refill(0)
  result = false
  withModal(d):
    if dlgResult == mrOk:
      app.steps = app.steps[0 ..< app.next] & steps
      app.started = false
      result = true
