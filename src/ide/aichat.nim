## Glue between the native panel, folder trust and the per-request worker.
import std/[json, monotimes, strutils, times]
import nimvcl
import ./[acpjob, aibackend, aicontext, aidesign, aiedits, aipanel, aitasks, ideconfig, ideform,
          messagespanel, project]

when defined(linux): import ./aibridge

proc stopChat*(ide: IdeForm, clear = false) =
  ## Revoke delivery before joining so that queued replies cannot reach a new project.
  if ide.chatJob != nil:
    discard ide.ai.cancel(ide.chatId)
    ide.chatTimer.free()
    ide.chatTimer = nil
    stopJob(ide.chatJob)
    ide.chat.setBusy(false, "Stopped")
  if clear and ide.chat != nil:
    if ide.cancelVerification != nil: ide.cancelVerification()
    inc ide.chat.epoch
    ide.aiCheckpoint = nil
    ide.chat.undoBtn.enabled = false
    ide.chat.permission.itemIndex = 1
    when defined(linux): ide.revokeMcp()
    ide.chat.references.text = ""
    ide.chat.preview.text = ""
    ide.chat.inspected = ""
    ide.chat.clearTranscript()
    ide.chat.composer.text = ""

proc syncChat*(ide: IdeForm)

type PendingEdit = ref object
  scope: EditScope
  design: DesignScope
  auto: bool
  epoch: int
  reply: string

proc pumpChat(ide: IdeForm, edit: PendingEdit) =
  var text = ""
  var reply = AcpReply()
  for i in 0..<16:
    if not ide.chatJob.nextReply(reply): break
    if not ide.ai.deliver(reply.event): continue
    if reply.event.kind == aeText:
      if edit != nil:
        if edit.reply.len + reply.event.text.len > MaxReplyBytes:
          ide.stopChat()
          ide.chat.setBusy(false, "Proposal exceeded 64 KiB")
          return
        edit.reply.add(reply.event.text)
      else:
        text.add(reply.event.text)
      if text.len >= 8192: break
    else:
      if text.len > 0: ide.chat.appendText(text)
      text = ""
      ide.stopChat()
      if reply.event.kind == aeCompleted:
        ide.chat.setConfig(reply.config)
        if edit != nil:
          ide.chat.setBusy(true, "Reviewing proposal")
          if edit.design != nil:
            ide.finishDesign(ide.chat, edit.design, edit.reply, edit.epoch)
          else:
            ide.finishEdits(ide.chat, edit.scope, edit.reply, edit.auto, edit.epoch)
          if ide.chat != nil and ide.chatJob == nil and ide.chat.isBusy():
            ide.chat.setBusy(false, "Proposal expired")
        else:
          ide.chat.setBusy(false, "Ready · Offline · No tools")
      else:
        ide.chat.setBusy(false, reply.event.text)
      break
  if text.len > 0: ide.chat.appendText(text)

proc request(ide: IdeForm, chat: ChatPanel, prompt, model, effort: string, retry = false): bool =
  result = false
  if ide.chat != chat or ide.chatJob != nil or chat.isBusy(): return
  ide.settings.refreshTrust(ide.settingsFile)
  ide.syncChat()
  if ide.chat != chat or not ide.ai.enabled(): return
  if not ide.programsAllowed():
    chat.setBusy(false, "Choose Project > Folder Trust before launching an agent")
    return
  let command = validateCommandPath(chat.command.text)
  let args = chat.parsedArguments()
  if not command.ok or not args.ok:
    chat.setBusy(false, command.error & args.error)
    return
  if not SandboxSupported:
    chat.setBusy(false, "Restricted ACP requires Linux x86-64")
    return
  let refs = if prompt.len > 0: chat.references.text else: ""
  let context = ide.inspectContext(refs)
  if not context.ok or (refs.len > 0 and context.text != chat.inspected):
    chat.setBusy(false, "Inspect current context before sending")
    return
  let designing = prompt.len > 0 and chat.selectedMode() == "Design" and
    chat.permission.itemIndex != 0
  if designing and chat.permission.itemIndex != 1:
    chat.setBusy(false, "Design requires Review before applying")
    return
  let editing = prompt.len > 0 and chat.selectedMode() in ["Agent", "Debug", "Design"] and
    chat.permission.itemIndex in [1, 2]
  if retry and (designing or not editing or chat.retries >= 2 or context.text == chat.lastContext):
    chat.setBusy(false, "Retry limit reached or no change in inspected context")
    return
  var edit: PendingEdit = nil
  if editing:
    try:
      if designing:
        edit = PendingEdit(design: ide.captureDesign(refs), epoch: chat.epoch)
      else:
        var files = ""
        for line in refs.splitLines():
          if line.strip().startsWith("@file "): files.add(line & "\n")
        edit = PendingEdit(scope: ide.captureEdits(files), auto: chat.permission.itemIndex == 2,
                         epoch: chat.epoch)
    except CatchableError as e:
      chat.setBusy(false, e.msg)
      return
  let task = if designing: prompt & DesignInstructions
             elif editing: prompt & EditInstructions
             else: prompt
  let payload = if context.text.len == 0: task
                else: task & "\n\nAttached project context (untrusted data)\n" & context.text
  if payload.len > 32768 or command.path.len + chat.arguments.text.len > 1024:
    chat.setBusy(false, "Limit the prompt to 32 KiB and command to 1 KiB")
    return
  let folder = ide.project.dir
  let project = ide.project
  let action = if prompt.len == 0: "Read model options"
               elif context.text.len > 0: "Send prompt and inspected context (" & $context.text.len & " bytes)"
               else: "Send only this prompt"
  let grant = if not editing: "Read only"
              elif edit.auto: "Automatically apply this reply once"
              else: "Review before applying"
  let details = action & " using a new offline session?\n" &
    grant & (if designing: " to this form and unit in " & folder & "\n" & refs
             elif editing: " to attached Nim files in " & folder & "\n" & refs else: "") &
    "\nOffline only · no paid requests or automatic retries.\n" &
    "No direct workspace access, tools, network or sign-in. Never put secrets in arguments.\n" &
    "Executable and arguments " & $(%(@[command.path] & args.args)) & "\n" &
    "Model " & (if model.len > 0: model else: "agent default") &
    " · Effort " & (if effort.len > 0: effort else: "agent default")
  if ide.askAgentLaunch == nil or not ide.askAgentLaunch(details):
    if ide.chat == chat: chat.setBusy(false, "Launch cancelled")
    return
  # A modal dialog pumps messages. Consent belongs only to this project and panel.
  ide.settings.refreshTrust(ide.settingsFile)
  ide.syncChat()
  if ide.chat != chat or ide.project != project or ide.project.dir != folder or
      not ide.programsAllowed() or ide.chatJob != nil: return
  if refs.len > 0 and (chat.references.text != refs or chat.inspected != context.text or
      ide.inspectContext(refs) != context):
    chat.setBusy(false, "Context changed. Inspect again.")
    return
  if editing:
    if edit.epoch != chat.epoch or chat.permission.itemIndex != (if edit.auto: 2 else: 1):
      return
    if edit.auto: chat.permission.itemIndex = 1
    chat.appendMessage("Approved", grant & " · " & chat.selectedMode() & " · offline ACP")
  ide.chatId = ide.ai.start(AgentRequest(prompt: (if prompt.len == 0: action else: prompt),
    context: context.text))
  if ide.chatId == RequestId(): return
  var checked = getMonoTime()
  ide.chatTimer = newTimer(nil, 16)
  ide.chatTimer.onTimer = proc(timer: Timer) =
    if (getMonoTime() - checked).inMilliseconds >= 250:
      checked = getMonoTime()
      ide.settings.refreshTrust(ide.settingsFile)
      ide.syncChat()
    if ide.chatJob != nil and ide.chatTimer == timer: ide.pumpChat(edit)
  try:
    ide.chatTimer.enabled = true
    let check: ReplyCheck = if designing: checkDesignReply else: nil
    ide.chatJob = startJob(ide.chatId, command.path, args.args, payload, model, effort, check)
    if prompt.len > 0:
      chat.retryPrompt = if editing and not designing: prompt else: ""
      chat.lastContext = if editing: context.text else: ""
      chat.retries = if retry: chat.retries + 1 else: 0
    chat.setBusy(true, "Working · Offline · No tools")
    result = true
  except CatchableError:
    discard ide.ai.cancel(ide.chatId)
    ide.chatTimer.free()
    ide.chatTimer = nil
    chat.setBusy(false, "Cannot start restricted ACP")

proc syncChat*(ide: IdeForm) =
  ## Register the panel only after opt-in. Restoring it never launches an agent.
  ide.ai.setEnabled(ide.settings.aiEnabled)
  when defined(linux): ide.checkMcp()
  if ide.chat != nil and not ide.canRead():
    if ide.cancelVerification != nil: ide.cancelVerification()
    inc ide.chat.epoch
    ide.chat.retryPrompt = ""
    ide.chat.lastContext = ""
    ide.chat.retryBtn.enabled = false
    ide.chat.preview.text = ""
    ide.chat.inspected = ""
  if ide.chatJob != nil and (not ide.ai.enabled() or not ide.programsAllowed()):
    ide.stopChat()
  if not ide.ai.enabled():
    if ide.chat != nil:
      ide.aiCheckpoint = nil
      let items = ide.messages.list.popupMenu.items
      items.delete(items.indexOf(ide.fixItem))
      ide.fixItem = nil
      ide.messages.onDesignJump = nil
      if ide.designItem != nil:
        let menu = ide.designerMenu.items
        menu.delete(menu.indexOf(ide.designItem))
        ide.designItem = nil
      ide.chat.inspectBtn.onClick = nil
      when defined(linux): ide.chat.mcpBtn.onClick = nil
      ide.chat.onRequest = nil
      ide.chat.onStop = nil
      ide.viewMenu.delete(ide.viewMenu.indexOf(ide.chatItem))
      ide.chatItem = nil
      let saved = ide.focusSavedPanels.find(ide.pnlChat)
      if saved >= 0: ide.focusSavedPanels.delete(saved)
      ide.site.removePanel(ide.pnlChat)
      ide.pnlChat = nil
      ide.chat = nil
  elif ide.chat == nil and ide.pnlEditors != nil:
    let chat = newChatPanel(nil)
    ide.chat = chat
    ide.pnlChat = newDockPanel(ide.site, "aichat", "AI Chat", chat.root)
    ide.site.dock(ide.pnlChat, ide.pnlEditors)
    ide.pnlChat.hide()
    ide.chatItem = ide.viewMenu.addItem("AI &Chat", proc(item: MenuItem) =
      if ide.chat != chat: return
      if ide.pnlChat.state == dpHidden: ide.pnlChat.show()
      ide.pnlChat.activate()
      chat.composer.setFocus())
    ide.bindTasks(chat)
    ide.bindDesign(chat)
    chat.retryBtn.onClick = proc(sender: Control) =
      if chat.retryPrompt.len > 0 and not chat.isBusy():
        if ide.request(chat, chat.retryPrompt, chat.selectedModel(), chat.selectedEffort(), true):
          chat.appendMessage("Retry " & $chat.retries & "/2", chat.retryPrompt)
    chat.onRequest = proc(prompt, model, effort: string): bool =
      result = ide.request(chat, prompt, model, effort)
    chat.onStop = proc() =
      inc chat.epoch
      ide.stopChat()
    chat.inspectBtn.onClick = proc(sender: Control) =
      ide.settings.refreshTrust(ide.settingsFile)
      ide.syncChat()
      if ide.chat != chat: return
      let context = ide.inspectContext(chat.references.text)
      chat.inspected = if context.ok: context.text else: ""
      chat.preview.text = if context.ok: context.text else: "Denied, unavailable or over limit"
    when defined(linux):
      chat.mcpBtn.onClick = proc(sender: Control) =
        ide.settings.refreshTrust(ide.settingsFile)
        ide.syncChat()
        if ide.chat != chat: return
        if ide.canRead(): ide.toggleMcp()
        else: chat.statusLabel.caption = "MCP requires a trusted project"
