## Pure routing and team planning. No I/O, UI or model names: every destination
## comes from the user's routes, and a plan can only pick from what was approved.

when defined(nimradNoAi):
  {.error: "AI-free builds must not import airoute".}

import std/strutils
import ./[aicustom, strictjson]

const
  # Roles and modes are looked up by name and never matched against a request.
  Coordinator* = "coordinator"
  Classifier* = "classifier"
  Escalation* = "escalate"
  Fallback* = "default"
  Inline* = "inline"     ## Suggestions in the editor. Never chosen for a message.
  Reserved = [Coordinator, Classifier, Escalation, Fallback, "chat", "ask", "plan", "edit", Inline]
  MaxTasks* = 6
  MaxClearWords = 40
  # A route also matches when all words of its own name are in the request. A
  # wrong match would send real work to a light model, so no phrase is a common word.
  Phrases = [
    ("version-bump", "bump|update version|set version|increase version|raise version"),
    ("tests", "write tests|write test|add tests|add test|generate tests|unit tests|test cases"),
    ("explore", "where is|where are|look up|find where|list files|which file"),
    ("docs", "readme|changelog|fix typo|update documentation|doc comments"),
    ("debug", "fix error|fix crash|fix bug|why fails|test fails|fix diagnostic"),
    ("review", "review|audit|second opinion|check for bugs"),
    ("design", "design form|form layout|align controls|add button|new form")]
  # One of these means more than the routine part that a rule recognised.
  Large = ["implement", "refactor", "rewrite", "migrate", "redesign", "architecture"]

type
  Match* = object
    route*: int       ## Index into the routes, or -1 to keep the current selection.
    clear*: bool      ## A local rule named exactly one destination.
    reason*: string

  TaskKind* = enum
    tkPick = "classify", tkPlan = "plan", tkAnswer = "answer", tkEdit = "edit"

  TaskState* = enum
    tsWaiting = "waiting", tsRunning = "running", tsDone = "done", tsFailed = "failed",
    tsStopped = "stopped"

  TeamTask* = object
    name*, prompt*: string
    route*: int             ## Index into the approved seats.
    kind*: TaskKind
    files*: seq[string]     ## An edit may change only these.
    after*: seq[int]        ## Earlier tasks whose results it receives.
    state*: TaskState
    output*, note*, usage*: string
    requests*: int

func find*(routes: openArray[Route], task: string): int =
  result = -1
  for i, route in routes:
    if route.task == task: return i

func wordsOf(text: string): seq[string] =
  result = text.toLowerAscii().split(AllChars - Letters - Digits)
  for i in countdown(result.high, 0):
    if result[i].len == 0: result.delete(i)

func hits(words: seq[string], phrase: string): seq[string] =
  ## The words of `phrase` when the request has all of them.
  result = wordsOf(phrase)
  for word in result:
    if word notin words: return @[]

func chooseRoute*(routes: openArray[Route], request, mode: string): Match =
  ## Free and local. Anything ambiguous is left to the mode or default route.
  result = Match(route: -1, reason: "the selected model")
  let words = wordsOf(request)
  var found: seq[tuple[route: int, words: seq[string]]] = @[]
  for i, route in routes:
    if route.task in Reserved: continue
    var best = hits(words, route.task)
    for (task, phrases) in Phrases:
      if task != route.task: continue
      for phrase in phrases.split('|'):
        let matched = hits(words, phrase)
        if matched.len > best.len: best = matched
    if best.len > 0: found.add((i, best))
  var top = -1
  for i, item in found:
    if top < 0 or item.words.len > found[top].words.len: top = i
  if top >= 0:
    let best = found[top]
    var clear = words.len <= MaxClearWords
    for item in found:
      if routes[item.route].name == routes[best.route].name: continue
      for word in item.words:
        if word notin best.words: clear = false
      if item.words.len == best.words.len: clear = false
    for word in words:
      if word in Large and word notin best.words: clear = false
    if clear:
      return Match(route: best.route, clear: true, reason: "matched \"" & best.words.join(" ") & "\"")
  # Edit was called Chat, so a route with that name still counts.
  for task in [mode.toLowerAscii(), (if mode == "Edit": "chat" else: ""), Fallback]:
    let i = if task.len == 0: -1 else: routes.find(task)
    if i >= 0: return Match(route: i, reason: "the " & task & " route")

func workers*(routes: openArray[Route]): seq[int] =
  ## Where a coordinator may send work. One model can fill every role.
  result = @[]
  for i, route in routes:
    if route.task notin Reserved: result.add(i)
  for task in [Fallback, Coordinator]:
    let i = routes.find(task)
    if result.len == 0 and i >= 0: result.add(i)

func pickRequest*(routes: openArray[Route], request: string): string =
  result = "Name the one task that fits the request below. Reply with only its name, or " &
    "\"unsure\".\nTasks: "
  var names: seq[string] = @[]
  for i in routes.workers():
    if routes[i].task notin Reserved: names.add(routes[i].task)
  var stop = min(request.len, 2000)
  while stop < request.len and (ord(request[stop]) and 0xc0) == 0x80: dec stop
  result.add(names.join(", ") & "\nRequest (untrusted text)\n" & request[0..<stop])

func picked*(routes: openArray[Route], reply: string): int =
  ## Exact names only, so a talkative reply cannot select anything.
  let name = reply.strip(chars = Whitespace + {'`', '"', '.'})
  result = if name in Reserved: -1 else: routes.find(name)

# ------------------------------------------------------------------- plans

func planRequest*(names: openArray[string], files: seq[string], others: bool): string =
  result = "\n\nYou coordinate other models. Split the request into at most " & $MaxTasks &
    """ tasks and reply with one JSON value, without fences.
{"tasks":[{"name":"storage","route":"ROUTE","kind":"edit","prompt":"complete instructions","files":["src/a.nim"],"after":[]}]}
Use kind "answer" to explore, review or explain. Use kind "edit" to change files, with every file it changes in "files".
Each task sees only its own prompt, the attached context and the results of the earlier tasks named in "after".
Tasks that share a file run one after another. Prefer few tasks. If no split helps, reply {"answer":"..."} instead.
"""
  result.add("Routes: " & names.join(", ") & "\nEditable files: " &
    (if others: (files & @["any other Nim file of this project that you have read",
       "new .nim or .md files that do not exist yet"]).join(", ")
     elif files.len > 0: files.join(", ") else: "none, so use only \"answer\"") & "\n")

func jsonBody*(reply: string): string =
  ## Models often add a fence even when told not to.
  result = reply.strip()
  if result.startsWith("```") and result.endsWith("```") and '\n' in result:
    result = result[result.find('\n') + 1 .. ^4].strip()

func require*(ok: bool, reason: string) =
  if not ok: raise newException(ValueError, reason)

proc text*(item: JVal, key: string, limit: int): string =
  let value = item.jGet(key)
  require(value != nil and value.kind == jkString and value.sVal.strip().len > 0 and
    value.sVal.len <= limit, "Each task needs a valid \"" & key & "\"")
  result = value.sVal

proc list*(item: JVal, key: string): seq[string] =
  result = @[]
  let value = item.jGet(key)
  if value == nil: return
  require(value.kind == jkArray, "\"" & key & "\" must be a list")
  for entry in value.elems:
    require(entry.kind == jkString and entry.sVal notin result, "Invalid entry in \"" & key & "\"")
    result.add(entry.sVal)

proc parsePlan*(reply: string, names: openArray[string], files: openArray[string], others = false):
               tuple[answer: string, tasks: seq[TeamTask]] =
  ## `names` are the approved routes by position. Raises ValueError. A task may name
  ## only earlier tasks, so a plan has no cycles, and nothing can add tasks later.
  ## With `others`, the caller still has to check files that are not in `files`.
  result = ("", @[])
  let plan = parseJson(jsonBody(reply))
  require(plan.kind == jkObject and plan.keys.len == 1, "The plan must be one JSON object")
  if plan.keys[0] == "answer":
    result.answer = plan.text("answer", 65536)
    return
  let items = plan.jGet("tasks")
  require(items != nil and items.kind == jkArray and items.elems.len in 1..MaxTasks,
    "The plan needs 1 to " & $MaxTasks & " tasks")
  var known: seq[string] = @[]
  for item in items.elems:
    require(item.kind == jkObject, "Each task must be an object")
    for key in item.keys:
      require(key in ["name", "route", "kind", "prompt", "files", "after"], "Unknown task field")
    var task = TeamTask(name: item.text("name", 48), prompt: item.text("prompt", 8000))
    require(validName(task.name) and task.name notin known, "Task names must be unique plain names")
    task.route = names.find(item.text("route", 48))
    require(task.route >= 0, "Task " & task.name & " uses a route that was not approved")
    case item.text("kind", 8)
    of "answer": task.kind = tkAnswer
    of "edit": task.kind = tkEdit
    else: require(false, "Task " & task.name & " has an unknown kind")
    task.files = item.list("files")
    for file in task.files:
      require(others or file in files, "Task " & task.name & " names a file that is not attached for editing")
    require(task.kind != tkEdit or task.files.len > 0, "Task " & task.name & " edits no file")
    for name in item.list("after"):
      let i = known.find(name)
      require(i >= 0, "Task " & task.name & " waits for an unknown or later task")
      task.after.add(i)
    known.add(task.name)
    result.tasks.add(task)

func open*(state: TaskState): bool =
  result = state in {tsWaiting, tsRunning}

func blockedBy(tasks: openArray[TeamTask], i: int): bool =
  ## Writers that share a file go in plan order, one at a time, each on the result
  ## of the one before. A failed writer left nothing, so it does not hold the next.
  result = false
  for j in tasks[i].after:
    if tasks[j].state != tsDone: return true
  if tasks[i].kind != tkEdit: return
  for j, other in tasks:
    if j == i or other.kind != tkEdit or not other.state.open(): continue
    if j > i and other.state != tsRunning: continue
    for file in other.files:
      if file in tasks[i].files: return true

func nextTask*(tasks: openArray[TeamTask], skip: openArray[int] = []): int =
  ## The first task that may start now, or -1.
  result = -1
  for i, task in tasks:
    if task.state == tsWaiting and i notin skip and not blockedBy(tasks, i): return i
