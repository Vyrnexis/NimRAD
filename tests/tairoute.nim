## Local routing rules and coordinator plans, without any I/O.
when not defined(nimradNoAi):
  import std/[assertions, strutils]
  import ide/[aicustom, airoute]

  func route(task: string, name = ""): Route =
    result = Route(task: task, name: if name.len > 0: name else: task)

  proc rejects(reply: string, names, files: openArray[string]): string =
    result = ""
    try: discard parsePlan(reply, names, files)
    except ValueError as e: result = e.msg
    doAssert result.len > 0, reply

  proc rules() =
    let routes = @[route("version-bump", "light"), route("tests", "helium"), route("review", "strong"),
      route("docs", "light"), route("coordinator", "lead"), route("classifier", "light"),
      route("escalate", "strong"), route("default", "main"), route("edit", "helium")]
    proc pick(text: string, mode = "Ask"): string =
      let m = chooseRoute(routes, text, mode)
      result = (if m.clear: "!" else: "") & (if m.route >= 0: routes[m.route].task else: "-")

    doAssert pick("Bump the version to 1.4.0") == "!version-bump"
    doAssert pick("please update version in the nimble file") == "!version-bump"
    doAssert pick("do a version bump and update the changelog") == "!version-bump"  # The same profile.
    doAssert pick("write tests for the parser") == "!tests"
    doAssert pick("review this unit") == "!review"
    # Two destinations, or more than the routine part, are never a clear match.
    doAssert pick("bump the version, then review everything") == "default"
    doAssert pick("Refactor the storage layer and bump the version") == "default"
    doAssert pick("bump " & "word ".repeat(60)) == "default"
    doAssert pick("hello") == "default" and pick("hello", "Edit") == "edit"
    doAssert chooseRoute([route("chat", "main"), route("default", "light")], "hello", "Edit").route == 0  # Its old name.
    # Roles are not topics, and a word must match as a whole.
    doAssert pick("explain the coordinator and the classifier default") == "default"
    doAssert pick("the previewer is slow") == "default"
    doAssert chooseRoute([], "bump the version", "Ask").route == -1
    doAssert routes.workers() == @[0, 1, 2, 3]
    doAssert [route("coordinator")].workers() == @[0]
    doAssert [route("coordinator"), route("default")].workers() == @[1]
    doAssert newSeq[Route]().workers().len == 0

    let asked = pickRequest(routes, "é".repeat(3000))
    doAssert "coordinator" notin asked and "version-bump, tests" in asked
    doAssert asked.len < 2300 and asked.endsWith("é")
    doAssert picked(routes, " `tests`.\n") == 1
    for reply in ["unsure", "coordinator", "I would pick tests", ""]:
      doAssert picked(routes, reply) == -1, reply

  proc plans() =
    let names = ["explore", "tests"]
    let files = ["a.nim", "b.nim"]
    let good = parsePlan("""```json
{"tasks":[{"name":"look","route":"explore","kind":"answer","prompt":"Read"},
{"name":"one","route":"tests","kind":"edit","prompt":"Do","files":["a.nim"],"after":["look"]}]}
```""", names, files)
    doAssert good.tasks.len == 2 and good.tasks[1].after == @[0] and good.tasks[1].route == 1
    doAssert parsePlan("""{"answer":"no split"}""", names, files).answer == "no split"
    let open = """{"tasks":[{"name":"a","route":"coder","kind":"edit","prompt":"p","files":["x.nim"],"after":[]}]}"""
    doAssert parsePlan(open, ["coder"], ["y.nim"], others = true).tasks[0].files == @["x.nim"]
    doAssertRaises ValueError: discard parsePlan(open, ["coder"], ["y.nim"])
    func task(fields: string): string = """{"tasks":[{"name":"x",""" & fields & "}]}"
    doAssert "not approved" in rejects(task(""""route":"opus","kind":"answer","prompt":"p""""), names, files)
    doAssert "not attached" in rejects(
      task(""""route":"tests","kind":"edit","prompt":"p","files":["../c.nim"]"""), names, files)
    doAssert "edits no file" in rejects(task(""""route":"tests","kind":"edit","prompt":"p""""), names, files)
    doAssert "later task" in rejects(
      task(""""route":"tests","kind":"answer","prompt":"p","after":["x"]"""), names, files)
    doAssert "Unknown task field" in rejects(
      task(""""route":"tests","kind":"answer","prompt":"p","model":"opus""""), names, files)
    for reply in ["", "text", "[]", "{}", """{"tasks":[]}""", """{"answer":""}""",
        """{"answer":"a","tasks":[]}""", task(""""route":"tests","kind":"shell","prompt":"p"""")]:
      discard rejects(reply, names, files)
    var many = """{"tasks":["""
    for i in 0..MaxTasks:
      many.add((if i > 0: "," else: "") & """{"name":"t""" & $i &
        """","route":"tests","kind":"answer","prompt":"p"}""")
    discard rejects(many & "]}", names, files)

  proc order() =
    var tasks = @[
      TeamTask(name: "a", kind: tkEdit, files: @["a.nim"]),
      TeamTask(name: "b", kind: tkEdit, files: @["a.nim", "b.nim"]),
      TeamTask(name: "c", kind: tkEdit, files: @["c.nim"]),
      TeamTask(name: "d", kind: tkAnswer, after: @[1])]
    doAssert tasks.nextTask() == 0
    tasks[0].state = tsRunning
    doAssert tasks.nextTask() == 2 and tasks.nextTask([2]) == -1  # b shares a file with a.
    tasks[2].state = tsRunning
    doAssert tasks.nextTask() == -1
    tasks[0].state = tsFailed
    doAssert tasks.nextTask() == 1  # A failed writer left nothing behind.
    tasks[1].state = tsFailed
    doAssert tasks.nextTask() == -1  # d needs b.
    tasks[1].state = tsDone
    doAssert tasks.nextTask() == 3
    # A writer given back later still waits for the one that is running.
    tasks[0].state = tsWaiting
    tasks[1].state = tsRunning
    doAssert tasks.nextTask() == -1

  rules()
  plans()
  order()
  echo "tairoute ok"
