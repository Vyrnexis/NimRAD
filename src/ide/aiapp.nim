## Plans for a change or a whole application. The plan is data that the user starts. Each
## step is then an ordinary request whose changes are reviewed on their own.

when defined(nimradNoAi):
  {.error: "AI-free builds must not import aiapp".}

import std/[json, strutils]
import ./airoute
import ./strictjson except parseJson
from ./strictjson as strict import nil

const
  MaxSteps = 12
  MaxStepFiles = 6
  MaxPackages = 8
  MaxQuestions = 5
  MaxTalk = 8192             # Of the planning conversation that goes along.
  PlanMode = staticRead("modes/plan.md")

type
  AppRequest* = enum
    rkChat, rkPlan, rkStep

  AppStep* = object
    title*, task*: string
    files*, reads*: seq[string]

  Question* = object
    text*: string
    options*: seq[string]      ## The first one is recommended.

  AppPlan* = ref object
    ## Without steps it is still being discussed.
    goal*, summary*, check*: string
    talk*: string              ## What the user said while planning, answers included.
    decisions*: seq[string]
    started*: bool             ## The user chose Start in Edit since it was loaded or changed.
    steps*: seq[AppStep]
    packages*: seq[tuple[name, why: string]]
    library*: string           ## A change to nimvcl itself that the plan asks for.
    next*: int
    rejected*: string          ## The last proposal that the user did not take.
    applied*: seq[RootRef]     ## What each finished step changed, for undo.

func finished*(app: AppPlan): bool =
  result = app != nil and app.steps.len > 0 and app.next >= app.steps.len

func waiting*(app: AppPlan): bool =
  ## Whether a step can be sent.
  result = app != nil and app.started and app.next < app.steps.len

proc checkStep*(step: AppStep) =
  ## Also for steps that the user wrote. Raises ValueError.
  require(step.title.len in 1..80 and '\n' notin step.title, "Each step needs a title of up to 80 characters")
  require(step.task.len in 1..4000, "The step \"" & step.title & "\" needs 1 to 4000 characters that say what to do")
  require(step.files.len in 1..MaxStepFiles, "The step \"" & step.title & "\" needs 1 to " & $MaxStepFiles & " files")

proc say*(app: AppPlan, who, text: string) =
  ## Keep the newest part. Providers without a conversation of their own see only this.
  app.talk.add(who & ": " & text.strip() & "\n")
  if app.talk.len > MaxTalk:
    let cut = app.talk.find('\n', app.talk.len - MaxTalk)
    app.talk = if cut < 0: "" else: app.talk[cut + 1 .. ^1]

func planJson(app: AppPlan): JsonNode =
  result = %*{"summary": app.summary, "decisions": app.decisions, "steps": [], "check": app.check,
              "packages": [], "nimvcl": app.library}
  for step in app.steps:
    result["steps"].add(%*{"title": step.title, "task": step.task, "files": step.files, "reads": step.reads})
  for item in app.packages: result["packages"].add(%*{"name": item.name, "why": item.why})

func planContext*(app: AppPlan): string =
  ## What was said and decided so far. The approval shows it.
  result = ""
  if app == nil: return
  let plan = if app.steps.len > 0: $app.planJson() else: ""
  if app.talk.len > 0:
    # Both have to fit into one request.
    var start = max(0, app.talk.len - max(2000, 14000 - plan.len))
    while start > 0 and start < app.talk.len and app.talk[start - 1] != '\n': inc start
    result.add("The planning so far:\n" & app.talk[start .. ^1])
  if plan.len > 0:
    result.add("The current plan:\n" & plan & "\n")
    if app.next > 0:
      result.add("Steps 1 to " & $app.next & " are done or skipped. Plan only what is left, without repeating them.\n")
    if app.rejected.len > 0:
      result.add("The user did not accept this proposal for step " & $(app.next + 1) & ":\n" & app.rejected & "\n")

func planPrompt*(app: AppPlan, grill: bool, classes, files: string): string =
  let context = app.planContext()
  result = PlanMode
  if grill:
    result.add("""- The user wants to be questioned thoroughly. Ask one question at a time and follow each decision
  to its consequences, until nothing important is open. Only then write the plan.
""")
  result.add("""
To ask, write NIMRAD_QUESTIONS alone on a line, then one JSON value without fences and nothing after it:
{"questions":[{"question":"Where is the list kept?","options":["In a text file","In SQLite"]}]}
At most """ & $MaxQuestions & """ questions with 2 to 4 short options each. Put the option that you recommend first. The user can also type an answer.

To give the plan, write NIMRAD_PLAN alone on a line, then one JSON value without fences and nothing after it:
{"summary":"what the user gets","decisions":["what was decided and why"],"steps":[{"title":"Customer storage","task":"complete instructions","files":["customers.nim","tests/tcustomers.nim"],"reads":[]}],"check":"how the user can see that it works","packages":[],"nimvcl":""}
This is a native desktop application in Nim. It uses the nimvcl library, whose forms are .nif files.
Use 1 to """ & $MaxSteps & """ steps in the order to do them. The project must compile after each one.
"files" names every file that the step creates or changes, at most """ & $MaxStepFiles & """ of up to 16 KB each. "reads" names the other files it must see, also those of earlier steps.
A new form is a file such as customerform.nif in the project folder. NimRAD creates its unit customerform.nim with the type Customerform, and adds new units to the main file. Never list the main file.
A step that changes a form that already exists names only that .nif file. NimRAD adds missing handlers to its unit, and a later step can fill them in.
Keep data, storage and validation in units without forms, so that tests in tests/tNAME.nim can import them. Documentation goes to a new docs/NAME.md.
Prefer composition, the standard library and units of this project. Only if that cannot work, list external packages as {"name":"","why":""}, or describe a needed change of the library in "nimvcl". The user decides about each.
""")
  if context.len > 0: result.add("\n" & context)
  result.add("\nForm classes: " & classes & "\nProject files:\n" & files)

func planPart*(reply: string): tuple[said, kind, body: string] =
  ## The text before a marker line, and what follows it. An ordinary answer has no `kind`.
  result = (reply, "", "")
  var start = 0
  while start < reply.len:
    var stop = reply.find('\n', start)
    if stop < 0: stop = reply.len
    let line = reply[start ..< stop].strip(chars = Whitespace + {'`'})
    if line in ["NIMRAD_PLAN", "NIMRAD_QUESTIONS"]:
      return (reply[0 ..< start].strip(chars = Whitespace + {'`'}), line, jsonBody(reply[min(stop + 1, reply.len) .. ^1]))
    start = stop + 1

proc parseQuestions*(body: string): seq[Question] =
  ## Raises ValueError.
  result = @[]
  let root = strict.parseJson(body)
  require(root.kind == jkObject and root.keys == @["questions"], "The questions must be one JSON object")
  let items = root.jGet("questions")
  require(items.kind == jkArray and items.elems.len in 1..MaxQuestions, "1 to " & $MaxQuestions & " questions fit")
  for item in items.elems:
    require(item.kind == jkObject, "Each question must be an object")
    for key in item.keys: require(key in ["question", "options"], "Unknown question field")
    let options = item.jGet("options")
    var asked = Question(text: item.text("question", 400))
    if options != nil:
      require(options.kind == jkArray and options.elems.len <= 6, "Too many options")
      for option in options.elems:
        require(option.kind == jkString and option.sVal.len in 1..200 and '\n' notin option.sVal, "Invalid option")
        asked.options.add(option.sVal)
    result.add(asked)

proc parseApp*(goal, body: string, most = MaxSteps): AppPlan =
  ## Raises ValueError. The caller still checks every file.
  let plan = strict.parseJson(body)
  require(plan.kind == jkObject, "The plan must be one JSON object")
  for key in plan.keys: require(key in ["summary", "decisions", "steps", "check", "packages", "nimvcl"], "Unknown plan field")
  result = AppPlan(goal: goal, summary: plan.text("summary", 4000))
  let check = plan.jGet("check")
  if check != nil:
    require(check.kind == jkString and check.sVal.len <= 2000, "\"check\" must be text")
    result.check = check.sVal.strip()
  let decisions = plan.jGet("decisions")
  if decisions != nil:
    require(decisions.kind == jkArray and decisions.elems.len <= 24, "Too many decisions")
    for item in decisions.elems:
      require(item.kind == jkString and item.sVal.len <= 500, "A decision must be a short text")
      result.decisions.add(item.sVal.strip())
  let library = plan.jGet("nimvcl")
  if library != nil:
    require(library.kind == jkString and library.sVal.len <= 2000, "\"nimvcl\" must be text")
    result.library = library.sVal.strip()
  let packages = plan.jGet("packages")
  if packages != nil:
    require(packages.kind == jkArray and packages.elems.len <= MaxPackages, "Too many packages")
    for item in packages.elems:
      require(item.kind == jkObject and item.keys.len == 2, "A package needs a name and a reason")
      let name = item.text("name", 64)
      require(name.allCharsInSet(Letters + Digits + {'_', '-', '.', '/'}), "Invalid package name")
      result.packages.add((name, item.text("why", 500)))
  let steps = plan.jGet("steps")
  require(steps != nil and steps.kind == jkArray and steps.elems.len in 1..most,
    "The plan needs 1 to " & $most & " steps")
  for item in steps.elems:
    require(item.kind == jkObject, "Each step must be an object")
    for key in item.keys: require(key in ["title", "task", "files", "reads"], "Unknown step field")
    let step = AppStep(title: item.text("title", 80), task: item.text("task", 4000),
      files: item.list("files"), reads: item.list("reads"))
    checkStep(step)
    result.steps.add(step)

proc continues*(fresh, old: AppPlan) =
  ## A new version of the plan keeps what was done and said.
  if old == nil: return
  fresh.goal = old.goal
  fresh.talk = old.talk
  if old.finished() or old.next == 0: return
  fresh.steps = old.steps[0 ..< old.next] & fresh.steps
  fresh.next = old.next
  fresh.applied = old.applied

func saved*(app: AppPlan): string =
  result = $(%*{"goal": app.goal, "talk": app.talk, "next": app.next,
                "plan": (if app.steps.len > 0: $app.planJson() else: "")})

proc loadPlan*(text: string): AppPlan =
  ## Raises ValueError. It has to be started again, so nothing is granted by the file.
  let root = strict.parseJson(text)
  require(root.kind == jkObject, "Invalid saved plan")
  let next = root.jGet("next")
  let talk = root.jGet("talk")
  let plan = root.jGet("plan")
  require(next != nil and next.kind == jkInt and talk != nil and talk.kind == jkString and
    plan != nil and plan.kind == jkString, "Invalid saved plan")
  let goal = root.text("goal", 32768)
  result = if plan.sVal.len == 0: AppPlan(goal: goal) else: parseApp(goal, plan.sVal, 10 * MaxSteps)
  require(next.iVal in 0 .. result.steps.len, "Invalid saved plan")
  result.talk = talk.sVal
  result.next = int(next.iVal)
  for i in 0 ..< result.next: result.applied.add(nil)

func markdown*(app: AppPlan): string =
  result = app.summary & "\n\n"
  if app.decisions.len > 0:
    result.add("**Decisions**\n\n")
    for item in app.decisions: result.add("- " & item & "\n")
    result.add("\n**Steps**\n\n")
  for i, step in app.steps:
    result.add($(i + 1) & ". **" & step.title & "**" & (if i < app.next: " · done" else: "") & " · " &
      step.files.join(", ") & "\n\n   " & step.task.replace("\n", "\n   ") & "\n\n")
  if app.check.len > 0: result.add("**Check**\n\n" & app.check & "\n\n")
  for item in app.packages: result.add("- Asks for the package " & item.name & ". " & item.why & "\n")
  if app.library.len > 0: result.add("- Asks for a change of nimvcl. " & app.library & "\n")

proc readable*(reply: string): string =
  ## For the saved conversation, which people read again.
  let part = planPart(reply)
  result = reply
  if part.kind.len == 0: return
  try:
    var text = ""
    if part.kind == "NIMRAD_PLAN": text = parseApp("", part.body).markdown()
    else:
      for i, question in parseQuestions(part.body):
        text.add($(i + 1) & ". " & question.text & " (" & question.options.join(", ") & ")\n")
    result = (part.said & "\n\n" & text).strip()
  except ValueError: discard

func madesForm*(step: AppStep): bool =
  result = false
  for file in step.files:
    if file.endsWith(".nif"): return true

func stepContext*(app: AppPlan): string =
  ## What a step sends besides fixed instructions and attachments. The approval shows it.
  let step = app.steps[app.next]
  result = "Goal: " & app.goal & "\n"
  for item in app.decisions: result.add("Decided: " & item & "\n")
  for i, item in app.steps:
    result.add($(i + 1) & ". " & item.title & " · " & item.files.join(", ") &
      (if i < app.next: " · done" elif i == app.next: " · NOW" else: "") & "\n")
  result.add("Step " & $(app.next + 1) & ": " & step.task & "\n")
  if app.rejected.len > 0:
    result.add("The user did not accept your last proposal for this step:\n" & app.rejected & "\n")

func stepPrompt*(app: AppPlan, classes, unitText: string, changesForm: bool): string =
  let step = app.steps[app.next]
  result = "\n\nThe user approved this plan.\n" & app.stepContext() &
    "\nDo only step " & $(app.next + 1) & ".\nFiles of this step: " & step.files.join(", ") &
    "\n\nWrite NIMRAD_CHANGE alone on the first line, then one JSON value without fences and nothing else.\n"
  if changesForm:
    result.add("""{"edits":[{"add":"Edit","parent":"Form1","name":"nameEdit","props":{"left":20,"top":40,"onChange":"nameChanged"}},{"name":"nameEdit","props":{"top":60}}]}
Use the names in the attached form and preserve existing bindings. NimRAD generates missing handler stubs.
""")
  else:
    result.add("""Use an array with one item per new file or change:
{"path":"customers.nim","new":"complete text of a new file"}
{"path":"existing.nim","old":"exact unique text","new":"replacement"}
{"path":"customerform.nif","edits":[{"name":"Customerform","props":{"caption":"Customers","width":640}},{"add":"Edit","parent":"Customerform","name":"nameEdit","props":{"left":20,"top":40,"onChange":"nameChanged"}}]}
Only the files of this step may appear. Keep every file below 16 KB. Write standard modules as std/NAME. A test imports a unit as ../NAME.
The main file already calls each form's constructor. Another form shows its own copy with newCustomerform() and showModal() or show().
""")
  if unitText.len > 0:
    result.add("A new form starts empty at 640 by 480. NimRAD adds its unit, control imports and handler " &
      "stubs. If the unit needs more, also create it with \"new\", starting from this text:\n" & unitText)
  if step.madesForm(): result.add("Give every control a label, a tab order and room to grow.\nForm classes: " & classes & "\n")
