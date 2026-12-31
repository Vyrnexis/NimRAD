## A grant lasts for one inspected request. ACP only supplies text, never commands.
import std/[json, os, strutils]
import nimvcl
import ./[aiapp, aicontext, aidesign, aidesignpreview, aiedits, aihistory, aipanel, aipaths, builder, changebatch,
          ideconfig, ideeditors, ideform, messages, messagespanel, nimsource, project, replaceinfiles,
          uniteditor]

const EditInstructions* = """

Return ONLY a JSON array of edits [{"path":"relative.nim","old":"exact unique text","new":"replacement"}].
Use only attached @file Nim sources and non-overlapping, nonempty old strings.
No markdown or commands. Return [] if there is no safe fix.
"""

proc stillAllowed(ide: IdeForm, chat: ChatPanel, epoch: int): bool =
  ide.settings.refreshTrust(ide.settingsFile)
  result = ide.chat == chat and chat.epoch == epoch and ide.canRead()

const StdModules = ["algorithm", "asyncdispatch", "base64", "bitops", "cookies", "critbits", "deques",
  "enumutils", "hashes", "heapqueue", "intsets", "json", "lists", "locks", "logging", "macros", "marshal",
  "math", "md5", "memfiles", "monotimes", "options", "os", "osproc", "parsecfg", "parsecsv", "parseopt",
  "parseutils", "parsexml", "random", "re", "ropes", "sequtils", "sets", "setutils", "stats", "streams",
  "strformat", "strscans", "strtabs", "strutils", "sugar", "tables", "tempfiles", "terminal", "threadpool",
  "times", "typetraits", "unicode", "unittest", "uri", "with", "wrapnils", "xmlparser", "xmltree"]

proc imports(text: string): seq[string] =
  result = @[]
  ## Also behind `;` or `when x:`, from strings, and with `from` or `include`.
  let lexer = newNimHighlighter()
  var state = 0
  var code = ""
  for line in text.splitLines():
    let rest = lexer.codeOfLine(line, state)
    for part in rest.split(';'):
      var item = strutils.strip(part)
      let colon = item.rfind(':')
      if colon >= 0:
        let after = item[colon + 1 .. ^1].splitWhitespace()
        if after.len > 0 and after[0].cmpIgnoreStyle("import") * after[0].cmpIgnoreStyle("include") *
            after[0].cmpIgnoreStyle("from") == 0: item = strutils.strip(item[colon + 1 .. ^1])
      let words = item.splitWhitespace(maxsplit = 1)
      if words.len > 1:
        if words[0].cmpIgnoreStyle("from") == 0: item = "import " & words[1].split(" import ")[0]
        elif words[0].cmpIgnoreStyle("include") == 0 or words[0].cmpIgnoreStyle("import") == 0:
          item = "import " & words[1]
      code.add(item & "\n")
  for item in importedModules(code): result.add(item.replace("\"", ""))

proc askOutside(ide: IdeForm, chat: ChatPanel, review: ChangeReview, epoch: int): bool =
  ## Code that needs another package gets a question of its own. NimRAD never installs one.
  var names: seq[string] = @[]
  for file in review.files:
    if not file.path.endsWith(".nim"): continue
    let before = imports(file.current)
    for item in imports(file.proposed):
      let first = item.split('/')[0]
      if item in before or first in ["std", "nimvcl", ".", "..", "system"] or first in StdModules or
          first in chat.outside or first in names: continue
      var known = false
      for dir in ["", file.path.parentDir()]:
        let path = (if dir.len > 0: dir & "/" else: "") & item & ".nim"
        known = known or ide.exists(path)
        for other in review.files: known = known or other.path == path
      if not known: names.add(first)
  if names.len == 0: return true
  let list = names.join(", ")
  result = ide.askVerification != nil and ide.askVerification(redactContext("Allow code that needs " & list &
    "?\nThis is not part of Nim's standard library, nimvcl or this project. NimRAD installs nothing " &
    "and changes no dependencies. The build fails until you check and add the package yourself."))
  # Behind the dialog the project may have closed. The answer belongs to that one only.
  if not ide.stillAllowed(chat, epoch): return false
  if result: chat.outside.add(names)
  chat.appendMessage(if result: "Approved" else: "Denied", "External code " & list)

proc askForms(ide: IdeForm, review: ChangeReview, valid: proc(): bool): string =
  ## Show each new form before the list of files.
  result = "accept"
  for file in review.files:
    if not file.path.endsWith(".nif"): continue
    var code = ""
    for other in review.files:
      if other.path == file.path.changeFileExt(".nim"): code = other.proposed
    var summary = "New form " & file.path & "\nNothing is created until you apply all files."
    for finding in reviewDesign(file.proposed, code):
      summary.add("\n" & finding.component & " " & finding.message)
    result = if ide.reviewDesignProposal == nil: "reject"
             else: ide.reviewDesignProposal("", file.proposed, summary, code)
    if not valid(): return "expired"
    if result != "accept": return

proc finishPlan*(ide: IdeForm, chat: ChatPanel, scope: EditScope, epoch: int,
                 prepare: proc(): ReplacementPlan): bool =
  ## Revalidate after modal review as well as on receipt. True once applied.
  result = false
  template available(): bool =
    ide.stillAllowed(chat, epoch) and not ide.steppingHistory and
      ide.historyDialogs == 0 and modalForm() == nil
  template mine(): bool = ide.chat == chat and chat.epoch == epoch
  if not available(): return
  try:
    let plan = prepare()
    let review = plan.review
    for file in review.files:
      file.refresh()
      if redactContext(file.proposed) != file.proposed:
        raise newException(ValueError, "Sensitive proposal blocked")
    if not ide.askOutside(chat, review, epoch):
      if mine(): chat.setBusy(false, "Changes rejected")
      return
    if not available(): return
    let answer = ide.askForms(review, proc(): bool = available())
    if not available(): return
    if answer != "accept":
      chat.setBusy(false, if answer == "refine": "Say what to change, then send again" else: "Design rejected")
      return
    if ide.reviewChanges == nil or not ide.reviewChanges(review):
      if mine(): chat.setBusy(false, "Changes rejected")
      return
    if not available(): return
    ide.validateEdits(scope)
    let batch = plan.selectedBatch()
    if not review.canApply or batch.count == 0:
      chat.setBusy(false, "No changes selected")
      return
    for file in review.files:
      if redactContext(file.proposed) != file.proposed:
        raise newException(ValueError, "Sensitive selection blocked")
    if not ide.applyBatch(batch):
      chat.setBusy(false, "Apply failed. Check the reported conflicts.")
      return
    ide.aiCheckpoint = batch
    chat.setCheckpoint(true)
    chat.inspected = ""
    chat.preview.text = ""
    chat.appendMessage("Checkpoint", "Applied " & $batch.count & " changes to " &
      $batch.targets.len & " files. Open files are not saved yet. Undo restores code only" &
      (if scope.creates().len > 0: " and deletes new files that did not change since." else: "."))
    chat.setBusy(false, "Applied")
    result = true
  except CatchableError as e:
    if not mine(): return
    chat.setBusy(false, "Proposal rejected")
    chat.appendMessage("Conflict", redactContext(e.msg))

proc finishEdits*(ide: IdeForm, chat: ChatPanel, scope: EditScope, reply: string,
                  epoch: int) =
  if reply.strip() == "[]":
    if ide.stillAllowed(chat, epoch):
      chat.retryPrompt = ""
      chat.setBusy(false, "No changes proposed")
    return
  discard ide.finishPlan(chat, scope, epoch,
    proc(): ReplacementPlan = ide.prepareEdits(scope, reply))

proc verify(ide: IdeForm, chat: ChatPanel, tests: bool) =
  let epoch = chat.epoch
  if not ide.stillAllowed(chat, epoch) or chat.isBusy() or ide.busy() or
      chat.selectedMode() != "Edit" or ide.verifyTask == nil:
    chat.refuse("Building and testing need a trusted project, Edit mode and an idle IDE")
    return
  let project = ide.project
  let folder = project.dir()
  let profile = project.activeBuildProfile()
  let compiler = ide.settings.nimPath
  let trust = ide.settings.folderTrust
  proc command(): seq[string] =
    let opts = BuildOptions(force: not tests, hints: ide.settings.showHints,
                            styleCheck: ide.settings.styleCheck)
    result = project.commandArgs(profile, opts)
  let args = command()
  let workingDir = project.profileWorkingDir(profile)
  let action = if tests: "Run all tests" else: "Build (-f)"
  let description = action & " in " & folder & " [" & profile.name & "] using " &
    (if compiler.len == 0: "nim" else: compiler)
  let target = if tests: "tests/ and test/ · run in " & workingDir else: project.mainPath()
  let flags = project.nimFlags & profile.compilerArgs
  let details = description & "?\nTarget " & target &
    "\nCompiler flags " & $(%flags) & " · Defines " & $(%project.defines) &
    "\nSave All and execute project code outside the sandbox. " &
    "Saves, generated files and other external effects cannot be undone by Undo."
  let approved = ide.askVerification != nil and ide.askVerification(redactContext(details))
  proc valid(): bool =
    result = ide.stillAllowed(chat, epoch) and ide.project == project and
      project.dir() == folder and project.activeBuildProfile() == profile and
      ide.settings.nimPath == compiler and command() == args and
      project.profileWorkingDir(profile) == workingDir and
      ide.settings.folderTrust == trust and chat.selectedMode() == "Edit"
  if not valid(): return
  chat.appendMessage(if approved: "Approved" else: "Denied", redactContext(details))
  if approved:
    let started = ide.verifyTask(tests, valid)
    if ide.chat == chat:
      chat.statusLabel.caption = if started: "See Messages for results"
                                 else: "Verification did not start"

proc draftCode*(ide: IdeForm, chat: ChatPanel, instruction: string, edit: bool) =
  ## Prepare a message about the code at the caret. The user still sends it, so
  ## routing, consent and review stay those of any other message.
  if not ide.stillAllowed(chat, chat.epoch) or chat.isBusy():
    ide.say("AI needs a trusted project and an idle chat for this")
    return
  let ed = ide.activeEditor()
  let files = if ed == nil: @[] else: ed.watchedFiles()
  if files.len == 0 or not files[0].endsWith(".nim"): return
  ide.chatItem.click()
  if chat.hasOwnDraft():
    chat.refuse("Clear the message and its context before starting on this code")
    return
  let path = relativePath(files[0], ide.project.dir())
  if '\n' in path or '\r' in path or ide.readTool("read_file", path).len == 0:
    chat.refuse("This file is excluded from AI, empty or too large")
    return
  var refs = "@file " & path
  var place = ":" & $(ed.code.caretPos().line + 1)
  if ed.code.hasSelection():
    let sel = ed.code.selection()
    refs.add("\n@selection")
    place = ":" & $(sel.startPos().line + 1) & "-" & $(sel.endPos().line + 1)
  chat.setMode(if edit: "Edit" else: "Ask")
  chat.autoRefs = ""  # The draft's context must not follow the editor.
  chat.references.text = refs
  chat.inspector.visible = true
  chat.composer.text = instruction & " " & path & place & ". "
  chat.inspectBtn.onClick(chat.inspectBtn)
  chat.composer.setFocus()

proc draftFix(ide: IdeForm, chat: ChatPanel) =
  if not ide.stillAllowed(chat, chat.epoch) or chat.isBusy(): return
  ide.chatItem.click()
  if chat.hasOwnDraft():
    chat.refuse("Clear the message and its context before starting a fix")
    return
  let m = ide.messages
  let live = m.selectedLive()
  let index = m.selectedMessage()
  let msg = if live in 0..<m.liveDiags.len: m.liveDiags[live]
            elif index in 0..<m.msgs.len: m.msgs[index]
            else: return
  if msg.designComponent.len > 0:
    ide.draftDesign(chat, "Fix " & msg.designComponent & ". " & msg.text, msg.file)
    return
  if msg.line <= 0 or msg.file.len == 0: return
  let root = ide.project.dir()
  let path = relativePath(absolutePath(msg.file, root), root)
  if not path.endsWith(".nim") or '\n' in path or '\r' in path or
      ide.readTool("read_file", path).len == 0: return
  chat.setMode("Edit")
  chat.autoRefs = ""
  chat.references.text = "@file " & path & "\n@diagnostics"
  chat.inspector.visible = true
  chat.composer.text = "Fix the diagnostic at " & path & ":" & $msg.line & ":" & $msg.col
  chat.inspectBtn.onClick(chat.inspectBtn)

proc keepPlan*(ide: IdeForm, chat: ChatPanel) =
  ## Beside the saved conversation, so that /resume brings it back.
  let h = chat.conversation.history
  if chat.app == nil or chat.conversation.private or h.id.len == 0 or h.unsaved or h.damaged: return
  try: savePlan(ide.settingsFile.parentDir() / "ai", ide.project.dir(), h.id, chat.app.saved())
  except CatchableError as e:
    chat.appendMessage("Plan not saved", redactContext(e.msg) & ". It is lost when you close NimRAD.")

proc draftStep*(ide: IdeForm, chat: ChatPanel) =
  ## Attach what the next step needs and name it. The user still sends it.
  let app = chat.app
  if app == nil: return
  ide.keepPlan(chat)
  if app.next >= app.steps.len:
    chat.dropPictures()
    chat.references.text = ""
    chat.appendMessage("Plan", "All " & $app.steps.len & " steps are done. Build it and run its tests." &
      (if app.check.len > 0: "\n\n" & redactContext(app.check) else: ""))
    return
  let step = app.steps[app.next]
  var refs: seq[string] = @[]
  for path in step.files & step.reads:
    let line = (if path.endsWith(".nif"): "@form " else: "@file ") & path
    if ide.exists(path) and line notin refs: refs.add(line)
  chat.references.text = refs.join("\n")
  if refs.len > 0: chat.inspectBtn.onClick(chat.inspectBtn)
  chat.appendMessage("Next step", "Step " & $(app.next + 1) & " of " & $app.steps.len & " · " & step.title &
    ". Choose Next step to send it. What you type in the message box goes along.")

proc stepDone*(ide: IdeForm, chat: ChatPanel) =
  let app = chat.app
  if app == nil: return
  app.applied.add(ide.aiCheckpoint)
  app.rejected = ""
  inc app.next
  ide.draftStep(chat)

proc undoTask(ide: IdeForm, chat: ChatPanel) =
  if not ide.stillAllowed(chat, chat.epoch) or chat.isBusy(): return
  let batch = ide.aiCheckpoint
  if batch != nil:
    for target in batch.targets:
      if not target.fresh: continue
      # A file that is about to go away cannot stay open.
      let open = ide.editors
      for ed in open:
        if target.path notin ed.watchedFiles(): continue
        if ed.modified() or not ide.closeEditor(ed, promptSave = false):
          chat.appendMessage("Conflict", extractFilename(target.path) & " has unsaved changes. Close it first.")
          return
  let failure = ide.undoCheckpoint(batch)
  if failure.len > 0:
    chat.appendMessage("Conflict", redactContext(failure))
    return
  chat.appendMessage("Undo", "Restored task edits. External effects remain.")
  ide.aiCheckpoint = nil
  chat.setCheckpoint(false)
  let app = chat.app
  if app != nil and app.applied.len > 0 and app.applied[^1] == batch:
    app.applied.setLen(app.applied.len - 1)
    dec app.next
    ide.draftStep(chat)

proc bindTasks*(ide: IdeForm, chat: ChatPanel) =
  ## Install commands only on a live opt-in panel.
  ide.fixItem = ide.messages.list.popupMenu.items.addItem("Fix with AI…",
    proc(item: MenuItem) = ide.draftFix(chat))
  chat.buildBtn.onClick = proc(sender: Control) = ide.verify(chat, false)
  chat.testsBtn.onClick = proc(sender: Control) = ide.verify(chat, true)
  chat.undoBtn.onClick = proc(sender: Control) = ide.undoTask(chat)
