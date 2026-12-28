## Plans for a whole application. The plan is data that the user approves. Each step
## is then an ordinary request whose changes are reviewed on their own.

when defined(nimradNoAi):
  {.error: "AI-free builds must not import aiapp".}

import std/strutils
import ./[airoute, strictjson]

const
  MaxSteps = 12
  MaxStepFiles = 6
  MaxPackages = 8

type
  AppRequest* = enum
    rkChat, rkPlan, rkStep

  AppStep* = object
    title*, task*: string
    files*, reads*: seq[string]

  AppPlan* = ref object
    goal*, summary*: string
    steps*: seq[AppStep]
    packages*: seq[tuple[name, why: string]]
    library*: string           ## A change to nimvcl itself that the plan asks for.
    next*: int
    rejected*: string          ## The last proposal that the user did not take.
    applied*: seq[RootRef]     ## What each finished step changed, for undo.

func planPrompt*(classes, files: string): string =
  result = """

Plan a native desktop application inside this Nim project. It uses the nimvcl library, whose forms
are .nif files. Do not write the code yet. Write NIMRAD_PLAN alone on a line, then one JSON value
without fences and nothing else:
{"summary":"what the user gets","steps":[{"title":"Customer storage","task":"complete instructions","files":["customers.nim","tests/tcustomers.nim"],"reads":[]}],"packages":[],"nimvcl":""}
Cover the forms, how the user moves between them, storage, validation, tests and documentation, as far as the request needs them.
Use 1 to """ & $MaxSteps & """ steps in the order to build them. The project must compile after each one.
"files" names every file that the step creates or changes, at most """ & $MaxStepFiles & """ of up to 16 KB each. "reads" names the other files it must see, also those of earlier steps.
A new form is a file such as customerform.nif in the project folder. NimRAD creates its unit customerform.nim with the type Customerform, and adds new units to the main file. Never list the main file.
A step that changes a form that already exists names only that .nif file. NimRAD adds missing handlers to its unit, and a later step can fill them in.
Keep data, storage and validation in units without forms, so that tests in tests/tNAME.nim can import them. Documentation goes to a new docs/NAME.md.
Prefer composition, the standard library and units of this project. Only if that cannot work, list external packages as {"name":"","why":""}, or describe a needed change of the library in "nimvcl". The user decides about each.
Form classes: """
  result.add(classes & "\nProject files:\n" & files)

func planBody*(reply: string): string =
  ## Empty when the reply is an ordinary answer.
  let start = reply.find("NIMRAD_PLAN")
  if start < 0 or (start > 0 and reply[start - 1] notin {'\n', '`', ' '}): return ""
  let stop = reply.find('\n', start)
  result = if stop < 0: "" else: jsonBody(reply[stop + 1 .. ^1])

proc parseApp*(goal, body: string): AppPlan =
  ## Raises ValueError. The caller still checks every file.
  let plan = parseJson(body)
  require(plan.kind == jkObject, "The plan must be one JSON object")
  for key in plan.keys: require(key in ["summary", "steps", "packages", "nimvcl"], "Unknown plan field")
  result = AppPlan(goal: goal, summary: plan.text("summary", 4000))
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
  require(steps != nil and steps.kind == jkArray and steps.elems.len in 1..MaxSteps,
    "The plan needs 1 to " & $MaxSteps & " steps")
  for item in steps.elems:
    require(item.kind == jkObject, "Each step must be an object")
    for key in item.keys: require(key in ["title", "task", "files", "reads"], "Unknown step field")
    let step = AppStep(title: item.text("title", 80), task: item.text("task", 4000),
      files: item.list("files"), reads: item.list("reads"))
    require(step.files.len in 1..MaxStepFiles, "Each step needs 1 to " & $MaxStepFiles & " files")
    require('\n' notin step.title, "A step title must be one line")
    result.steps.add(step)

func markdown*(app: AppPlan): string =
  result = app.summary & "\n\n"
  for i, step in app.steps:
    result.add($(i + 1) & ". **" & step.title & "**" & (if i < app.next: " · done" else: "") & " · " &
      step.files.join(", ") & "\n\n   " & step.task.replace("\n", "\n   ") & "\n\n")
  for item in app.packages: result.add("- Asks for the package " & item.name & ". " & item.why & "\n")
  if app.library.len > 0: result.add("- Asks for a change of nimvcl. " & app.library & "\n")

func madesForm*(step: AppStep): bool =
  result = false
  for file in step.files:
    if file.endsWith(".nif"): return true

func stepContext*(app: AppPlan): string =
  ## What a step sends besides fixed instructions and attachments. The approval shows it.
  let step = app.steps[app.next]
  result = "Application: " & app.goal & "\n"
  for i, item in app.steps:
    result.add($(i + 1) & ". " & item.title & " · " & item.files.join(", ") &
      (if i < app.next: " · done" elif i == app.next: " · NOW" else: "") & "\n")
  result.add("Step " & $(app.next + 1) & ": " & step.task & "\n")
  if app.rejected.len > 0:
    result.add("The user did not accept your last proposal for this step:\n" & app.rejected & "\n")

func stepPrompt*(app: AppPlan, classes, unitText: string, changesForm: bool): string =
  let step = app.steps[app.next]
  result = "\n\nThe user approved this plan for an application.\n" & app.stepContext() &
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
