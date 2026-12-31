## New files and whole applications through the full IDE. A recording stand-in for
## Claude Code answers, and the real compiler builds and tests the result.
when not defined(nimradNoAi) and defined(posix):
  import std/[algorithm, assertions, base64, json, os, osproc, strutils]
  import nimvcl
  import ide/[aiapp, aiimage, aipanel, aiplanbar, buildcontroller, ideeditors, ideform, mainform, project,
    projectcommands, testcmds, trustcmds, testmodel, uniteditor]
  import ./faketeam

  when defined(checkAiTrust):
    static: doAssert not defined(nimradTrustAll)

  const
    Storage = """## Customers and their file.
import std/[os, strutils]

type CustomerInfo* = object
  name*, email*: string

func problem*(c: CustomerInfo): string =
  ## Empty when the customer can be saved.
  result = if c.name.strip().len == 0: "Enter a name"
           elif '@' notin c.email: "Enter an email address"
           else: ""

proc load*(path: string): seq[CustomerInfo] =
  result = @[]
  if not fileExists(path): return
  for line in lines(path):
    let parts = line.split('\t')
    if parts.len == 2: result.add(CustomerInfo(name: parts[0], email: parts[1]))

proc save*(path: string, items: seq[CustomerInfo]) =
  var text = ""
  for c in items: text.add(c.name & "\t" & c.email & "\n")
  writeFile(path, text)
"""
    StorageTest = """import std/[os, tempfiles]
import ../customers

let dir = createTempDir("customers", "")
let c = CustomerInfo(name: "Ada", email: "ada@example.com")
doAssert c.problem() == "" and CustomerInfo(name: "Ada").problem().len > 0
save(dir / "list", @[c])
doAssert load(dir / "list") == @[c] and load(dir / "none").len == 0
removeDir(dir)
"""

  var shown: seq[string] = @[]      # New forms and pictures, in the order the user saw them.
  var designAnswer = "accept"

  let realPath = getEnv("PATH")

  func handlerBody(unit, name: string): string =
    ## The generated stub, whatever comment it holds.
    let start = unit.find("proc " & name & "(")
    doAssert start >= 0, unit
    let body = unit.find('\n', start) + 1
    var stop = body
    while stop < unit.len and unit[stop] == ' ':
      stop = unit.find('\n', stop) + 1
    result = unit[body ..< stop]

  proc marked(items: JsonNode): string = "NIMRAD_CHANGE\n" & $items

  proc customerForm(): JsonNode =
    result = %*{"path": "customerform.nif", "edits": [
      {"name": "Customerform", "props": {"caption": "Customers", "width": 420, "height": 220}},
      {"add": "Label", "parent": "Customerform", "name": "nameLabel",
       "props": {"left": 16, "top": 16, "width": 80, "height": 28, "caption": "&Name"}},
      {"add": "Edit", "parent": "Customerform", "name": "nameEdit",
       "props": {"left": 104, "top": 16, "width": 280, "height": 30}},
      {"add": "Label", "parent": "Customerform", "name": "emailLabel",
       "props": {"left": 16, "top": 60, "width": 80, "height": 28, "caption": "&Email"}},
      {"add": "Edit", "parent": "Customerform", "name": "emailEdit",
       "props": {"left": 104, "top": 60, "width": 280, "height": 30}},
      {"add": "Label", "parent": "Customerform", "name": "statusLabel",
       "props": {"left": 16, "top": 156, "width": 240, "height": 28, "caption": "Ready"}},
      {"add": "Button", "parent": "Customerform", "name": "saveButton",
       "props": {"left": 288, "top": 152, "width": 96, "height": 34, "caption": "&Save", "onClick": "saveClicked"}},
      {"name": "nameLabel", "props": {"focusControl": "nameEdit"}},
      {"name": "emailLabel", "props": {"focusControl": "emailEdit"}}]}

  proc useExplore(on: bool) =
    if chat.readTools.checked != on: chat.exploreItem.click()
    doAssert chat.readTools.checked == on

  proc showNewForms() =
    ide.reviewDesignProposal = proc(before, after, summary, diff: string): string =
      doAssert before.len == 0 and "nameEdit" in after and "saveClicked" in diff
      shown.add(summary)
      result = designAnswer

  proc tree(): seq[string] =
    result = @[]
    for path in walkDirRec(folder, relative = true): result.add(path)
    result.sort()  # Atomic replacement may change directory iteration order.

  proc filesInChat() =
    ## Project access: the AI can propose new files, under one review and one undo.
    reset(stSingle)
    useExplore(true)
    let before = tree()
    let manifest = readFile(folder / "Demo.nimproj")
    let main = readFile(ide.project.mainPath())
    var paths: seq[string] = @[]
    ide.reviewChanges = proc(review: ChangeReview): bool =
      paths = @[]
      for file in review.files:
        paths.add(file.path)
        doAssert file.rebuild == nil    # All or nothing.
      result = allow
    let good = marked(%*[{"path": "lib/tools.nim", "new": "proc twice*(x: int): int = 2 * x\n"},
      {"path": "docs/tools.md", "new": "# Tools"}, customerForm()])
    allow = false
    ide.askAgentLaunch = proc(details: string): bool =
      asked.add(details)
      result = true
    showNewForms()
    template send(text: string, why: string) =
      reset(stSingle)
      allow = false
      reply("light", text)
      send("add it")
      doAssert why in chat.transcriptText() & chat.statusLabel.caption, why & "\n" & chat.transcriptText()
      doAssert tree() == before and readFile(folder / "Demo.nimproj") == manifest and
        readFile(ide.project.mainPath()) == main, chat.transcriptText()
    send(good, "Changes rejected")
    doAssert "new files" in asked[0] and shown.len == 1
    doAssert "lib/tools.nim" in paths and "customerform.nim" in paths and "Demo.nimproj" in paths, $paths
    designAnswer = "reject"
    send(good, "Design rejected")
    designAnswer = "accept"

    # Names that exist, leave the project, are hidden or could configure a build.
    for (path, why) in [("one.nim", "already exists"), ("../out.nim", "Invalid folder"),
        ("/tmp/out.nim", "must be plain"), ("nim.cfg", "must be plain"), ("config.nims", "must be plain"),
        ("x.nimble", "must be plain"), (".git/x.nim", "Invalid folder"), ("a b.nim", "must be plain"),
        ("1x.nim", "valid Nim module"), ("lib/form.nif", "bad unit name"), ("unit_1.nim", "unit")]:
      let item = if path.endsWith(".nif"): %*{"path": path, "edits": []}
                 else: %*{"path": path, "new": "discard\n"}
      reset(stSingle)
      reply("light", marked(%*[item]))
      faketeam.send("add it")
      doAssert why.toLowerAscii() in chat.transcriptText().toLowerAscii(), path & "\n" & chat.transcriptText()
      doAssert tree() == before, path
    createSymlink(root, folder / "link")
    reset(stSingle)
    reply("light", marked(%*[{"path": "link/x.nim", "new": "discard\n"}]))
    faketeam.send("add it")
    doAssert tree() == before and not fileExists(root / "x.nim"), chat.transcriptText()
    removeFile(folder / "link")

    # Someone else makes the file while the review is open.
    ide.reviewChanges = proc(review: ChangeReview): bool =
      createDir(folder / "lib")
      writeFile(folder / "lib" / "tools.nim", "mine\n")
      result = true
    reset(stSingle)
    reply("light", good)
    faketeam.send("add it")
    doAssert readFile(folder / "lib" / "tools.nim") == "mine\n" and not fileExists(folder / "customerform.nif")
    doAssert "already exists" in chat.transcriptText(), chat.transcriptText()
    removeDir(folder / "lib")

    # Applied, registered, then undone and redone as one step.
    ide.reviewChanges = proc(review: ChangeReview): bool = true
    reset(stSingle)
    reply("light", good)
    faketeam.send("add it")
    doAssert ide.project.findUnit("customerform") >= 0 and ide.project.findUnit("tools") >= 0, chat.transcriptText()
    doAssert not ide.project.projectModified() and not ide.project.projectChangedOnDisk()
    doAssert "customerform.nif" in readFile(folder / "Demo.nimproj")
    let mainText = ide.activeEditor().code.text & readFile(ide.project.mainPath())
    doAssert "newCustomerform()" in mainText and "import lib/tools" in mainText, mainText
    doAssert "proc saveClicked(self: Customerform" in readFile(folder / "customerform.nim")
    doAssert loadProject(folder / "Demo.nimproj").findUnit("tools") >= 0
    # An open copy that was edited is never deleted.
    let ed = ide.openUnit("tools")
    ed.editCode(proc(src: string): string = src & "# mine\n")
    chat.undoBtn.onClick(chat.undoBtn)
    doAssert "unsaved changes" in chat.transcriptText() and fileExists(folder / "lib" / "tools.nim")
    discard ed.code.undo()
    # Neither is one that changed on disk, or whose way out is blocked.
    let tools = folder / "lib" / "tools.nim"
    doAssert ide.closeEditor(ed, promptSave = false)
    let made = readFile(tools)
    for (path, text) in [(tools, made & "# theirs\n"), (tools & ".nimrad-undo", "theirs")]:
      writeFile(path, text)
      chat.undoBtn.onClick(chat.undoBtn)
      doAssert readFile(path) == text and fileExists(folder / "customerform.nif") and
        ide.project.findUnit("tools") >= 0, chat.transcriptText()
      if path == tools: writeFile(tools, made) else: removeFile(path)
    doAssert ide.openUnit("customerform") != nil
    chat.undoBtn.onClick(chat.undoBtn)
    doAssert tree() == before, $tree() & " expected " & $before & chat.transcriptText()
    doAssert not dirExists(folder / "lib"), chat.transcriptText()
    doAssert readFile(folder / "Demo.nimproj") == manifest and ide.project.findUnit("tools") < 0
    doAssert not ide.project.projectModified()

    # Another package gets its own question. Nothing is installed.
    for agree in [false, true]:
      reset(stSingle)
      allow = agree
      reply("light", marked(%*[{"path": "net.nim", "new": (if agree: "import std/os\nimport chronos/apps\ndiscard\n"
        else: "import std/os; when true: import chronos\ndiscard\n")}]))
      faketeam.send("add it")
      doAssert verified.len == 1 and "chronos" in verified[0] and "installs nothing" in verified[0]
      doAssert fileExists(folder / "net.nim") == agree, chat.transcriptText()
    chat.undoBtn.onClick(chat.undoBtn)
    doAssert tree() == before
    allow = true

    # A main file without the usual blocks is left alone, and the review says so.
    let mainPath = ide.project.mainPath()
    writeFile(mainPath, "import nimvcl\nimport unit1\nApplication.run()\n")
    var notice = ""
    ide.reviewChanges = proc(review: ChangeReview): bool =
      notice = review.notice
      result = false
    reset(stSingle)
    reply("light", marked(%*[{"path": "extra.nim", "new": "discard\n"}]))
    faketeam.send("add it")
    doAssert "no place for extra" in notice, notice & chat.transcriptText()
    writeFile(mainPath, main)
    ide.reviewChanges = proc(review: ChangeReview): bool = allow

    # Pictures without a form or without one on the clipboard say why.
    while ide.activeEditor() != nil: doAssert ide.closeEditor(ide.activeEditor(), promptSave = false)
    chat.onAttach("picture form")
    doAssert "Open a native NIF form" in chat.transcriptText() & chat.statusLabel.caption
    chat.onAttach("picture clipboard")
    doAssert "no PNG or JPEG" in chat.transcriptText() & chat.statusLabel.caption
    ide.reviewPicture = proc(encoded, about: string): bool = true
    Application.clipboardImage = newImage(64, 32, rgb(1, 2, 3))
    chat.onAttach("picture clipboard")
    pump()
    doAssert chat.pictures.len == 1 and chat.pictures[0].describe().startsWith("64×32"), chat.transcriptText()
    chat.dropPictures()
    useExplore(false)

  proc interruptions() =
    ## What happens elsewhere in the IDE while a request runs or a question is open.
    reset(stSingle)
    putEnv("PATH", root / "bin" & PathSep & "/usr/bin" & PathSep & "/bin")
    # Opening read access must not look like the end of a running request.
    writeFile(root / "hang.light", "")
    submit("wait")
    pump(proc(): bool = fileExists(root / "pids"))
    doAssert not chat.mcpBtn.enabled
    chat.mcpBtn.onClick(chat.mcpBtn)
    doAssert chat.isBusy() and ide.chatJob != nil and chat.mcpBtn.caption == "Copy command"
    chat.requestStop()
    doAssert not chat.isBusy() and chat.mcpBtn.enabled

    # A proposal waits until the user has closed an unrelated dialog.
    reset(stSingle)
    chat.setMode("Edit")
    attach("@file one.nim")
    var reviews = 0
    var open = false
    ide.reviewChanges = proc(review: ChangeReview): bool =
      doAssert not open
      inc reviews
      result = allow
    writeFile(root / "slow", "")
    reply("light", "NIMRAD_CHANGE\n" & edit("one.nim", "one* = 1", "one* = 7"))
    submit("change it")
    let dialog = newForm(width = 200, height = 100)
    var ticks = 0
    let timer = newTimer(nil, 50)
    timer.onTimer = proc(t: Timer) =
      # The program ends after 0.3 seconds. Leave the reply time to arrive.
      if "light end" in text("runs"): inc ticks
      if ticks == 10: dialog.modalResult = mrOk
    timer.enabled = true
    open = true
    discard dialog.showModal()
    open = false
    timer.free()
    doAssert "Close the open dialog" in chat.statusLabel.caption and chat.stopBtn.enabled
    doAssert reviews == 0 and chat.isBusy() and "one* = 1\n" in readFile(folder / "one.nim")
    pump()
    doAssert reviews == 1 and chat.undoBtn.enabled, chat.transcriptText()
    chat.undoBtn.onClick(chat.undoBtn)
    ide.reviewChanges = proc(review: ChangeReview): bool = allow

    # Trust that ends behind a question also ends the question's answer.
    reset(stSingle)
    chat.setMode("Edit")
    attach("@file one.nim")
    let ask = ide.askVerification
    ide.askVerification = proc(details: string): bool =
      verified.add(details)
      ide.trustFolder(folder, false)
      result = true
    reply("light", "NIMRAD_CHANGE\n" & edit("one.nim", "let one* = 1", "import chronos\nlet one* = 1"))
    send("use chronos")
    doAssert verified.len == 1 and "chronos" in verified[0], chat.transcriptText()
    doAssert chat.outside.len == 0 and "chronos" notin readFile(folder / "one.nim")
    doAssert "External code" notin chat.transcriptText() and not chat.isBusy()
    ide.askVerification = ask
    ide.trustFolder(folder)

  proc runApp(mockup: bool) =
    ## The exit case, from a picture or from words alone.
    reset(stSingle)
    showNewForms()
    let goal = "Keep a list of customers"
    let picture = newImage(420, 220, rgb(245, 245, 245))
    for x in 104..384:
      picture.setPixel(x, 16, rgb(0, 0, 0))
      picture.setPixel(x, 60, rgb(0, 0, 0))
    putEnv("PATH", root / "bin" & PathSep & "/usr/bin" & PathSep & "/bin")
    ide.pickFile = proc(title: string, filters: seq[(string, string)]): string =
      result = root / "mockup.png"
      writeFile(result, picture.encode(ifPng))
    var sent = ""
    ide.reviewPicture = proc(encoded, about: string): bool =
      shown.add(about)
      sent = encoded
      result = allow
    if mockup:
      allow = false
      chat.onAttach("picture file")
      pump()
      doAssert chat.pictures.len == 0 and shown[^1].startsWith("420×220")
      allow = true
      chat.onAttach("picture file")
      pump()
      doAssert chat.pictures.len == 1 and imageFromMemory(decode(sent)).width == 420
    let steps = %*[
      {"title": "Storage", "task": "Store and validate customers", "files": ["customers.nim", "tests/tcustomers.nim"]},
      {"title": "Customer form", "task": "Build the form", "files": ["customerform.nif", "docs/customers.md"],
       "reads": ["customers.nim"]},
      {"title": "Saving", "task": "Save on click", "files": ["customerform.nim"], "reads": ["customers.nim", "customerform.nif"]},
      {"title": "Navigation", "task": "Open the form from the main form", "files": ["unit1.nif"]},
      {"title": "Open it", "task": "Fill in the handler", "files": ["unit1.nim"], "reads": ["customerform.nim"]}]
    let before = tree()

    # A package or library change that the plan wants can be refused when it starts.
    if not mockup:
      for (extra, why) in [(%*{"packages": [{"name": "chronos", "why": "async"}]}, "chronos"),
                           (%*{"nimvcl": "Add a map control"}, "map control")]:
        var plan = %*{"summary": "A customer list", "steps": steps}
        for key, value in extra: plan[key] = value
        reply("light", "NIMRAD_PLAN\n" & $plan)
        allow = true
        ide.askVerification = proc(details: string): bool =
          verified.add(details)
          result = false
        faketeam.send("/app " & goal)
        doAssert verified.len == 0 and chat.app.steps.len == 5, chat.transcriptText()
        chat.plan.buttons[paStart].click()
        doAssert why in verified[^1] and not chat.app.started, chat.transcriptText()
        doAssert chat.selectedMode() == "Plan" and chat.composer.text.startsWith("Do not")
        verified.setLen(0)
      ide.askVerification = proc(details: string): bool =
        verified.add(details)
        result = allow
      for broken in ["{}", """{"summary":"x","steps":[]}""",
          """{"summary":"x","steps":[{"title":"a","task":"b","files":["../x.nim"]}]}""",
          """{"summary":"x","steps":[{"title":"a","task":"b","files":["nim.cfg"]}]}""",
          """{"summary":"x","steps":[{"title":"a","task":"b","files":["unit1.nif","unit1.nim"]}]}"""]:
        reply("light", "NIMRAD_PLAN\n" & broken)
        faketeam.send("/app " & goal)
        doAssert chat.app.steps.len == 0 and "cannot be used" in chat.transcriptText()
        doAssert not chat.plan.buttons[paStart].visible
      reply("light", "Which customers do you mean?")
      faketeam.send("/app " & goal)
      doAssert chat.app.steps.len == 0 and "Which customers" in chat.transcriptText()

    asked.setLen(0)
    removeFile(root / "in.light")
    reply("light", "Here is a plan.\nNIMRAD_PLAN\n" & $(%*{"summary": "A customer list", "steps": steps}))
    faketeam.send("/app " & goal)
    doAssert chat.app.steps.len == 5 and not chat.app.started and tree() == before, chat.transcriptText()
    doAssert "Names of the project files" in asked[0] and "unit1.nim" in asked[0], asked[0]
    doAssert "Read only" in asked[0] and ("1 picture" in asked[0]) == mockup
    doAssert (sent in text("in.light")) == mockup or not mockup
    doAssert "image/png" in text("in.light") == mockup
    doAssert chat.pictures.len == ord(mockup) and chat.composer.text.len == 0

    proc step(items: JsonNode, remarks = "") =
      removeFile(root / "in.light")
      reply("light", marked(items))
      faketeam.send("/step " & remarks)

    # A step may only touch its own files. Text typed meanwhile is kept.
    let at = tree()
    writeFile(root / "slow", "")
    reply("light", marked(%*[{"path": "other.nim", "new": "discard\n"}]))
    submit("/step")
    chat.composer.text = "typed meanwhile"
    pump()
    doAssert chat.composer.text == "typed meanwhile" and chat.app.next == 0, chat.composer.text
    chat.composer.text = ""
    removeFile(root / "slow")
    step(%*[{"path": "other.nim", "new": "discard\n"}])
    doAssert chat.app.next == 0 and tree() == at, chat.transcriptText()
    step(%*[{"path": "customers.nim", "new": Storage}, {"path": "tests/tcustomers.nim", "new": StorageTest}], "small")
    doAssert "other.nim" in text("in.light")    # The refused proposal goes along.
    doAssert "other.nim" in asked[^1] and goal in asked[^1]    # Shown before it is sent.
    doAssert "only these files" in asked[^1] and "customers.nim, tests/tcustomers.nim" in asked[^1]
    doAssert "image/png" notin text("in.light")
    doAssert chat.app.next == 1 and "@file customers.nim" == chat.references.text, chat.transcriptText()
    doAssert ide.project.findUnit("customers") >= 0 and ide.project.findUnit("tcustomers") < 0

    # The form is shown before it exists. Undo takes the step back, too.
    let count = shown.len
    for i in 0..1:
      step(%*[customerForm(), {"path": "docs/customers.md", "new": "# Customers\n"}])
      doAssert chat.app.next == 2 and shown.len == count + i + 1, chat.transcriptText()
      doAssert "image/png" in text("in.light") == mockup
      if i == 0:
        chat.undoBtn.onClick(chat.undoBtn)
        doAssert chat.app.next == 1 and not fileExists(folder / "customerform.nif") and
          fileExists(folder / "customers.nim"), chat.transcriptText()
    doAssert "[layout]" notin shown[^1] and "[handlers]" notin shown[^1], shown[^1]

    step(%*[{"path": "customerform.nim", "old": "\nloadForm Customerform", "new": "\nimport ./customers\nloadForm Customerform"},
      {"path": "customerform.nim", "old": handlerBody(readFile(folder / "customerform.nim"), "saveClicked"),
       "new": """
  let c = CustomerInfo(name: self.nameEdit.text, email: self.emailEdit.text)
  self.statusLabel.caption = c.problem()
  if c.problem().len == 0: save("customers.txt", load("customers.txt") & c)
"""}])
    doAssert chat.app.next == 3, chat.transcriptText()

    # An existing form goes through the design review, with its open editor.
    let designs = shown.len
    ide.reviewDesignProposal = proc(before, after, summary, diff: string): string =
      shown.add(summary)
      doAssert "Form1" in before and "customersButton" in after
      result = "accept"
    removeFile(root / "in.light")
    reply("light", "NIMRAD_CHANGE\n" & $(%*{"edits": [{"add": "Button", "parent": "Form1", "name": "customersButton",
      "props": {"left": 24, "top": 24, "width": 140, "height": 34, "caption": "&Customers…", "onClick": "openCustomers"}}]}))
    faketeam.send("/step")
    doAssert shown.len == designs + 1 and chat.app.next == 4, chat.transcriptText()
    doAssert ide.saveAll()
    chat.inspectBtn.onClick(chat.inspectBtn)
    let unit = readFile(folder / "unit1.nim")
    step(%*[{"path": "unit1.nim", "old": "\nloadForm Form1", "new": "\nimport ./customerform\nloadForm Form1"},
      {"path": "unit1.nim", "old": handlerBody(unit, "openCustomers"), "new": "  let list = newCustomerform()\n  discard list.showModal()\n"}])
    doAssert chat.app.next == 5 and "All 5 steps are done" in chat.transcriptText(), chat.transcriptText()
    doAssert chat.pictures.len == 0
    chat.setMode("Edit")

    # The picture of the finished form is itself something the AI can be asked about.
    doAssert ide.openUnit("customerform") != nil
    ide.activeEditor().showDesigner()
    chat.onAttach("picture form")
    pump()
    doAssert chat.pictures.len == 1 and shown[^1].startsWith("420×220"), chat.transcriptText()
    let view = imageFromMemory(decode(sent))
    var inks = 0
    for x in 0..<view.width:
      if view.getPixel(x, 169) != view.getPixel(0, 169): inc inks
    doAssert inks > 50     # The Save button crosses this line.
    removeFile(root / "in.light")
    faketeam.send("Look at this form")
    doAssert "image/png" in text("in.light") and "untrusted data" in text("in.light"),
      chat.statusLabel.caption & chat.transcriptText()[^600..^1] & text("in.light")[0 ..< min(600, text("in.light").len)]
    doAssert chat.pictures.len == 0 and sent notin chat.transcriptText()

    # Build the approved application and run its tests with the real compiler.
    putEnv("PATH", realPath)
    chat.buildBtn.onClick(chat.buildBtn)
    doAssert ide.waitIdle(600.0), chat.statusLabel.caption
    let program = ide.project.exePath()
    var said = ""
    for m in ide.messages.msgs: said.add(m.text & "\n")
    doAssert fileExists(program), said
    let app = startProcess(program, workingDir = folder, options = {poStdErrToStdOut})
    sleep(1500)
    let code = app.peekExitCode()
    app.terminate()
    discard app.waitForExit(5000)
    app.close()
    doAssert code == -1, "The application stopped with " & $code
    chat.testsBtn.onClick(chat.testsBtn)
    doAssert ide.waitTests(600.0)
    let counts = ide.testTree.counts()
    doAssert counts.passed > 0 and counts.failed == 0 and counts.filesFailed == 0, counts.summary()

  withTeam(proc() =
    connect()
    filesInChat()
    interruptions()
    runApp(mockup = true)
    folder = folder.parentDir() / "Words"
    doAssert ide.newApplication(folder, "Demo")
    ide.trustFolder(folder)
    ide.applyPrivacy()
    chat = ide.chat
    runApp(mockup = false)
  , jobs = false)
  echo "ok"
