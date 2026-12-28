## A grant lasts for one inspected request. ACP only supplies text, never commands.
import std/[json, os, strutils]
import nimvcl
import ./[aicontext, aidesign, aiedits, aipanel, aipaths, builder, changebatch, ideconfig, ideform,
          messages, messagespanel, project, replaceinfiles, uniteditor]

const EditInstructions* = """

Return ONLY a JSON array of edits [{"path":"relative.nim","old":"exact unique text","new":"replacement"}].
Use only attached @file Nim sources and non-overlapping, nonempty old strings.
No markdown or commands. Return [] if there is no safe fix.
"""

proc stillAllowed(ide: IdeForm, chat: ChatPanel, epoch: int): bool =
  ide.settings.refreshTrust(ide.settingsFile)
  result = ide.chat == chat and chat.epoch == epoch and ide.canRead()

proc finishPlan*(ide: IdeForm, chat: ChatPanel, scope: EditScope, auto: bool, epoch: int,
                 prepare: proc(): ReplacementPlan): bool =
  ## Revalidate after modal review as well as on receipt. True once applied.
  result = false
  template available(): bool =
    ide.stillAllowed(chat, epoch) and not ide.steppingHistory and
      ide.historyDialogs == 0 and modalForm() == nil
  if not available(): return
  try:
    let plan = prepare()
    let review = plan.review
    for file in review.files:
      file.refresh()
      if redactContext(file.proposed) != file.proposed:
        raise newException(ValueError, "Sensitive proposal blocked")
    if not auto and (ide.reviewChanges == nil or not ide.reviewChanges(review)):
      if ide.chat == chat: chat.setBusy(false, "Changes rejected")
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
      $batch.targets.len & " files. Open files are not saved yet. Undo restores code only.")
    chat.setBusy(false, "Applied")
    result = true
  except CatchableError as e:
    chat.setBusy(false, "Proposal rejected")
    chat.appendMessage("Conflict", redactContext(e.msg))

proc finishEdits*(ide: IdeForm, chat: ChatPanel, scope: EditScope, reply: string,
                  auto: bool, epoch: int) =
  if reply.strip() == "[]":
    if ide.stillAllowed(chat, epoch):
      chat.retryPrompt = ""
      chat.setBusy(false, "No changes proposed")
    return
  discard ide.finishPlan(chat, scope, auto, epoch,
    proc(): ReplacementPlan = ide.prepareEdits(scope, reply))

proc verify(ide: IdeForm, chat: ChatPanel, tests: bool) =
  let epoch = chat.epoch
  if not ide.stillAllowed(chat, epoch) or chat.isBusy() or ide.busy() or
      chat.selectedMode() notin ["Chat", "Edit", "Design"] or ide.verifyTask == nil:
    chat.refuse("Building and testing need a trusted project, Chat, Edit or Design mode and an idle IDE")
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
      ide.settings.folderTrust == trust and chat.selectedMode() in ["Chat", "Edit", "Design"]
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
  if chat.composer.text.len > 0 or chat.references.text.len > 0:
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
  chat.modeControl.itemIndex = if edit: 2 else: 0
  chat.references.text = refs
  chat.inspector.visible = true
  chat.composer.text = instruction & " " & path & place & ". "
  chat.inspectBtn.onClick(chat.inspectBtn)
  chat.composer.setFocus()

proc draftFix(ide: IdeForm, chat: ChatPanel) =
  if not ide.stillAllowed(chat, chat.epoch) or chat.isBusy(): return
  ide.chatItem.click()
  if chat.composer.text.len > 0 or chat.references.text.len > 0:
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
  chat.modeControl.itemIndex = 2
  chat.references.text = "@file " & path & "\n@diagnostics"
  chat.inspector.visible = true
  chat.composer.text = "Fix the diagnostic at " & path & ":" & $msg.line & ":" & $msg.col
  chat.inspectBtn.onClick(chat.inspectBtn)

proc bindTasks*(ide: IdeForm, chat: ChatPanel) =
  ## Install commands only on a live opt-in panel.
  ide.fixItem = ide.messages.list.popupMenu.items.addItem("Fix with AI…",
    proc(item: MenuItem) = ide.draftFix(chat))
  chat.buildBtn.onClick = proc(sender: Control) = ide.verify(chat, false)
  chat.testsBtn.onClick = proc(sender: Control) = ide.verify(chat, true)
  chat.undoBtn.onClick = proc(sender: Control) =
    if not ide.stillAllowed(chat, chat.epoch) or chat.isBusy(): return
    let failure = ide.undoCheckpoint(ide.aiCheckpoint)
    if failure.len > 0:
      chat.appendMessage("Conflict", redactContext(failure))
    else:
      chat.appendMessage("Undo", "Restored task edits. External effects remain.")
      ide.aiCheckpoint = nil
      chat.setCheckpoint(false)
