## Glue between the native panel, folder trust and the per-request worker.
import std/[json, monotimes, times]
import nimvcl
import ./[acpjob, aibackend, aipanel, ideconfig, ideform, project]

proc stopChat*(ide: IdeForm, clear = false) =
  ## Revoke delivery before joining so that queued replies cannot reach a new project.
  if ide.chatJob != nil:
    discard ide.ai.cancel(ide.chatId)
    ide.chatTimer.free()
    ide.chatTimer = nil
    stopJob(ide.chatJob)
    ide.chat.setBusy(false, "Stopped")
  if clear and ide.chat != nil:
    ide.chat.clearTranscript()
    ide.chat.composer.text = ""

proc syncChat*(ide: IdeForm)

proc pumpChat(ide: IdeForm) =
  var text = ""
  var reply = AcpReply()
  for i in 0..<16:
    if not ide.chatJob.nextReply(reply): break
    if not ide.ai.deliver(reply.event): continue
    if reply.event.kind == aeText:
      text.add(reply.event.text)
      if text.len >= 8192: break
    else:
      if text.len > 0: ide.chat.appendText(text)
      text = ""
      ide.stopChat()
      if reply.event.kind == aeCompleted:
        ide.chat.setConfig(reply.config)
        ide.chat.setBusy(false, "Ready · Offline · No tools")
      else:
        ide.chat.setBusy(false, reply.event.text)
      break
  if text.len > 0: ide.chat.appendText(text)

proc request(ide: IdeForm, chat: ChatPanel, prompt, model, effort: string): bool =
  result = false
  if ide.chat != chat or ide.chatJob != nil: return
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
  if prompt.len > 32768 or command.path.len + chat.arguments.text.len > 1024:
    chat.setBusy(false, "Limit the prompt to 32 KiB and command to 1 KiB")
    return
  let folder = ide.project.dir
  let project = ide.project
  let action = if prompt.len == 0: "Read model options" else: "Send only this prompt"
  let details = action & " using a new offline session?\n" &
    "No workspace, tools, network or sign-in. Never put secrets in arguments.\n" &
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
  ide.chatId = ide.ai.start(AgentRequest(prompt: if prompt.len == 0: action else: prompt))
  if ide.chatId == RequestId(): return
  var checked = getMonoTime()
  ide.chatTimer = newTimer(nil, 16)
  ide.chatTimer.onTimer = proc(timer: Timer) =
    if (getMonoTime() - checked).inMilliseconds >= 250:
      checked = getMonoTime()
      ide.settings.refreshTrust(ide.settingsFile)
      ide.syncChat()
    if ide.chatJob != nil and ide.chatTimer == timer: ide.pumpChat()
  try:
    ide.chatTimer.enabled = true
    ide.chatJob = startJob(ide.chatId, command.path, args.args, prompt, model, effort)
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
  if ide.chatJob != nil and (not ide.ai.enabled() or not ide.programsAllowed()):
    ide.stopChat()
  if not ide.ai.enabled():
    if ide.chat != nil:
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
    chat.onRequest = proc(prompt, model, effort: string): bool =
      result = ide.request(chat, prompt, model, effort)
    chat.onStop = proc() = ide.stopChat()
