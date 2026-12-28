## Native nimvcl chat panel for ACP agents, direct providers and context inspection.
##
## No subprocesses, sockets, consent prompts or automatic probes run here.
## `newChatPanel` performs no filesystem or PATH lookups; executable discovery
## happens strictly on demand via `discover` or the Discover button.
##
## Arguments use a JSON array of strings in the single-line `arguments` Edit
## (for example `["--acp", "--verbose"]`; empty means no arguments).

when defined(nimradNoAi):
  {.error: "AI-free builds must not import aipanel".}

import std/[json, os, strutils]
import nimvcl
import ./[acpprotocol, aihttp, apiprotocol]

const
  MaxTranscriptBytes* = 256 * 1024
    ## Upper bound on raw transcript text kept in memory.
  MaxTranscriptBlocks* = 400
    ## Upper bound on rendered RichView blocks kept in memory.
  MaxTranscriptMessages* = 200
    ## Upper bound on transcript message entries kept in memory.
  TruncationNotice = "[... older transcript truncated ...]"
  DefaultAgentExecutables* = [
    "claude-agent-acp", "claude",
    "codex-acp", "codex",
    "gemini", "antigravity",
    "opencode", "goose"
  ]
  ChatModes = ["Ask", "Plan", "Agent", "Debug", "Design"]
  Providers = ["Local agent (ACP)", "OpenAI-compatible", "Anthropic", "Gemini"]
  OpenAiBases = ["http://localhost:11434/v1", "http://localhost:1234/v1",
                 "https://api.openai.com/v1", "https://openrouter.ai/api/v1"]

type
  ChatMessage = object
    role: string
    text: string
    blocks: seq[RichBlock]

  ChatPanel* = ref object
    root*: Panel
    command*: Edit
    arguments*: Edit
    composer*: Memo
    modeControl*, permission*: SegmentedControl
    buildBtn*, testsBtn*, undoBtn*, retryBtn*: Button
    inspector*: Panel
    retryPrompt*, lastContext*: string
    retries*, epoch*: int
    discoverBtn*, connectBtn*, refreshBtn*: Button
    discoveredCombo*, modelCombo*, effortCombo*: ComboBox
    effortLabel*: Label
    transcript*: RichView
    statusLabel*: Label
    sendBtn*, stopBtn*, clearBtn*: Button
    onRequest*: proc(prompt, model, effort: string): bool {.closure.}
    contextBtn*, inspectBtn*, mcpBtn*: Button
    references*, preview*: Memo
    endpoint*: Edit
    inspected*: string
    onStop*: proc() {.closure.}
    provider*, auth*, apiUrl*: ComboBox
    keyBtn*, apiConnectBtn*: Button
    maxOutput*, budget*, priceIn*, priceOut*: Edit
    readTools*: CheckBox
    usage*: Label
    agentRows, directRows: seq[Panel]
    apiModels: seq[ApiModel]
    optionsBar: Panel
    busy: bool
    streaming: bool
    updatingConfig: bool
    messages: seq[ChatMessage]
    transcriptBytes: int
    truncated: bool
    discovered: seq[AcpChoice]

# --------------------------------------------------------- pure helpers

func utf8BoundaryAtOrAfter(s: string, start: int): int =
  result = clamp(start, 0, s.len)
  while result < s.len and (ord(s[result]) and 0xC0) == 0x80:
    inc result

func trimFrontBounded(s: string, maxBytes: int): tuple[text: string, dropped: bool] =
  ## Keep the newest tail of `s` within `maxBytes` without splitting UTF-8.
  if s.len <= maxBytes:
    result = (s, false)
    return
  if maxBytes <= 0:
    result = ("", s.len > 0)
    return
  var cut = s.len - maxBytes
  cut = utf8BoundaryAtOrAfter(s, cut)
  let nl = s.find('\n', cut)
  if nl >= 0 and nl + 1 < s.len:
    cut = nl + 1
  if cut >= s.len:
    cut = utf8BoundaryAtOrAfter(s, s.len - maxBytes)
  result = (s[cut .. ^1], cut > 0)

func formatModePrompt*(mode, prompt: string): string =
  ## Prefix a non-empty prompt with the active interaction mode.
  let body = prompt.strip()
  if body.len == 0:
    result = ""
  else:
    let cleanMode = if mode in ChatModes: mode else: "Ask"
    result = "[" & cleanMode & "] " & body

proc parseArguments*(text: string): tuple[ok: bool, args: seq[string], error: string] =
  ## Parse `arguments` as a JSON array of strings (empty text yields `@[]`).
  result = (false, @[], "")
  let trimmed = text.strip()
  if trimmed.len == 0:
    result = (true, @[], "")
    return
  var node: JsonNode = nil
  try:
    node = parseJson(trimmed)
  except CatchableError:
    result.error = "Arguments must be a JSON array of strings"
    return
  if node == nil or node.kind != JArray:
    result.error = "Arguments must be a JSON array of strings"
    return
  var parsed: seq[string] = @[]
  for item in node.items:
    if item.kind != JString:
      result.error = "Each argument in the JSON array must be a string"
      return
    if '\0' in item.getStr():
      result.error = "Arguments cannot contain NUL"
      return
    parsed.add(item.getStr())
  result = (true, parsed, "")

proc validateCommandPath*(path: string): tuple[ok: bool, path: string, error: string] =
  ## Validate a custom executable path locally without executing it.
  result = (false, "", "")
  let trimmed = path.strip()
  if trimmed.len == 0:
    result.error = "Choose a local agent, or another provider and model, at the top of AI Chat"
    return
  if '\0' in trimmed or not isAbsolute(trimmed):
    result.error = "Agent executable path must be absolute"
    return
  if dirExists(trimmed):
    result.error = "Agent executable path is a directory"
    return
  if not fileExists(trimmed):
    result.error = "Agent executable not found"
    return
  try:
    result = (true, expandFilename(trimmed), "")
  except OSError:
    result.error = "Cannot resolve agent executable"

proc discoverAgents*(names: openArray[string] = DefaultAgentExecutables): seq[AcpChoice] =
  ## Discover local agent executables on PATH without launching any process.
  result = @[]
  var seen: seq[string] = @[]
  for name in names:
    let trimmed = name.strip()
    if trimmed.len > 0:
      let found = findExe(trimmed)
      if found.len > 0:
        let absPath = absolutePath(found)
        if fileExists(absPath) and not dirExists(absPath) and absPath notin seen:
          seen.add(absPath)
          result.add(AcpChoice(id: absPath, name: trimmed & " (" & absPath.extractFilename() & ")"))

# ------------------------------------------------------- state accessors

func isBusy*(chat: ChatPanel): bool =
  result = chat.busy

func selectedMode*(chat: ChatPanel): string =
  let idx = chat.modeControl.itemIndex
  if idx in 0 ..< ChatModes.len:
    result = ChatModes[idx]
  else:
    result = "Ask"

func selectedModel*(chat: ChatPanel): string =
  result = chat.modelCombo.selectedValue

func selectedEffort*(chat: ChatPanel): string =
  if not chat.effortCombo.visible or chat.effortCombo.count == 0:
    result = ""
  else:
    result = chat.effortCombo.selectedValue

func transcriptText*(chat: ChatPanel): string =
  ## Joined raw markdown currently retained in the bounded transcript buffer.
  result = ""
  for i, msg in chat.messages:
    if i > 0:
      result.add("\n\n")
    result.add(msg.text)

func transcriptTruncated*(chat: ChatPanel): bool =
  result = chat.truncated

proc parsedArguments*(chat: ChatPanel): tuple[ok: bool, args: seq[string], error: string] =
  result = parseArguments(chat.arguments.text)

func directMode*(chat: ChatPanel): bool =
  ## False for the sandboxed ACP agent.
  result = chat.provider.itemIndex > 0

func apiKind*(chat: ChatPanel): ApiKind =
  result = case chat.provider.itemIndex
    of 2: akAnthropic
    of 3: akGemini
    else: akOpenAi

func apiModel*(chat: ChatPanel, id: string): ApiModel =
  ## Only a model listed by the endpoint now shown. Otherwise an empty record.
  result = ApiModel()
  for model in chat.apiModels:
    if model.id == id: return model

func chatPrice*(value: float): string =
  result = "$" & formatFloat(value, ffDecimal, 4)

proc setStatus(chat: ChatPanel, text: string) =
  chat.statusLabel.caption = text

proc syncEnabled(chat: ChatPanel) =
  let idle = not chat.busy
  chat.permission.enabled = idle
  chat.buildBtn.enabled = idle
  chat.testsBtn.enabled = idle
  chat.retryBtn.enabled = idle and chat.retryPrompt.len > 0 and chat.retries < 2
  chat.sendBtn.enabled = idle
  chat.stopBtn.enabled = chat.busy
  chat.connectBtn.enabled = idle
  chat.refreshBtn.enabled = idle
  chat.discoverBtn.enabled = idle
  chat.command.enabled = idle
  chat.arguments.enabled = idle
  chat.modeControl.enabled = idle
  chat.discoveredCombo.enabled = idle and chat.discoveredCombo.count > 0
  chat.modelCombo.enabled = idle and chat.modelCombo.count > 0
  chat.effortCombo.enabled = idle and chat.effortCombo.count > 0
  chat.provider.enabled = idle
  for row in chat.directRows: row.enabled = idle

proc validateInputsIfPresent(chat: ChatPanel): bool =
  ## When custom command/args fields are populated, validate them before calling `onRequest`.
  if chat.directMode(): return true
  if chat.command.text.strip().len > 0:
    let cmd = validateCommandPath(chat.command.text)
    if not cmd.ok:
      chat.setStatus(cmd.error)
      return false
  let args = parseArguments(chat.arguments.text)
  if not args.ok:
    chat.setStatus(args.error)
    return false
  result = true

# ----------------------------------------------------------- transcript

proc parseMessageBlocks(role, text: string): seq[RichBlock] =
  let header = RichBlock(
    kind: rbParagraph,
    runs: @[RichRun(text: role, styles: {rsBold})])
  let body = parseMarkdown(text)
  result = newSeqOfCap[RichBlock](1 + body.blocks.len)
  result.add(header)
  for blk in body.blocks:
    result.add(blk)

proc enforceTranscriptBounds(chat: ChatPanel) =
  while chat.messages.len > MaxTranscriptMessages:
    chat.transcriptBytes -= chat.messages[0].text.len
    chat.messages.delete(0)
    chat.truncated = true
  while chat.messages.len > 1 and chat.transcriptBytes > MaxTranscriptBytes:
    chat.transcriptBytes -= chat.messages[0].text.len
    chat.messages.delete(0)
    chat.truncated = true
  if chat.messages.len > 0 and chat.messages[^1].text.len > MaxTranscriptBytes:
    let trimmed = trimFrontBounded(chat.messages[^1].text, MaxTranscriptBytes)
    if trimmed.dropped:
      chat.transcriptBytes -= chat.messages[^1].text.len - trimmed.text.len
      chat.messages[^1].text = trimmed.text
      chat.truncated = true
  if chat.transcriptBytes < 0:
    chat.transcriptBytes = 0

proc renderTranscript(chat: ChatPanel) =
  var blocks: seq[RichBlock] = @[]
  if chat.truncated:
    blocks.add(RichBlock(
      kind: rbParagraph,
      runs: @[RichRun(text: TruncationNotice, styles: {rsItalic})]))
  for msg in chat.messages:
    for blk in msg.blocks:
      blocks.add(blk)
  if blocks.len > MaxTranscriptBlocks:
    let dropCount = blocks.len - MaxTranscriptBlocks
    blocks = blocks[dropCount .. ^1]
    chat.truncated = true
    if blocks.len > 0:
      blocks[0] = RichBlock(
        kind: rbParagraph,
        runs: @[RichRun(text: TruncationNotice, styles: {rsItalic})])
  let prevY = chat.transcript.scrollPosY
  let wasAtEnd = prevY >= chat.transcript.maxScrollY - 1
  chat.transcript.document = RichDocument(blocks: blocks)
  if not wasAtEnd:
    chat.transcript.scrollTo(0, min(prevY, chat.transcript.maxScrollY))

proc appendMessage*(chat: ChatPanel, role, text: string) =
  ## Append a complete role message to the bounded transcript.
  if text.len == 0:
    return
  chat.streaming = false
  var body = text
  if body.len > MaxTranscriptBytes:
    let trimmed = trimFrontBounded(body, MaxTranscriptBytes)
    body = trimmed.text
    chat.truncated = chat.truncated or trimmed.dropped
  chat.messages.add(ChatMessage(
    role: role,
    text: body,
    blocks: parseMessageBlocks(role, body)))
  chat.transcriptBytes += body.len
  chat.enforceTranscriptBounds()
  chat.renderTranscript()

proc clearTranscript*(chat: ChatPanel) =
  ## Clear all transcript messages and reset truncation state.
  chat.retryPrompt = ""
  chat.lastContext = ""
  chat.retryBtn.enabled = false
  chat.messages.setLen(0)
  chat.transcriptBytes = 0
  chat.streaming = false
  chat.truncated = false
  chat.transcript.clear()

proc appendText*(chat: ChatPanel, chunk: string) =
  ## Append streamed assistant markdown text to the bounded transcript.
  if chunk.len == 0:
    return
  if not chat.streaming or chat.messages.len == 0 or chat.messages[^1].role != "Assistant":
    chat.messages.add(ChatMessage(role: "Assistant", text: "", blocks: @[]))
    chat.streaming = true
  if chunk.len >= MaxTranscriptBytes:
    let trimmed = trimFrontBounded(chunk, MaxTranscriptBytes)
    chat.messages.setLen(0)
    chat.messages.add(ChatMessage(role: "Assistant", text: trimmed.text, blocks: @[]))
    chat.transcriptBytes = trimmed.text.len
    chat.truncated = true
  else:
    chat.messages[^1].text.add(chunk)
    chat.transcriptBytes += chunk.len
    chat.enforceTranscriptBounds()
  if chat.messages.len > 0:
    chat.messages[^1].blocks = parseMessageBlocks(
      chat.messages[^1].role, chat.messages[^1].text)
  chat.renderTranscript()

# ------------------------------------------------------------- actions

proc setBusy*(chat: ChatPanel, busy: bool, status: string) =
  ## Update busy state, control enablement, and status text.
  if chat.busy and not busy:
    chat.streaming = false
  chat.busy = busy
  if status.len > 0:
    chat.setStatus(status)
  else:
    chat.setStatus(if busy: "Working..." else: "Idle")
  chat.syncEnabled()

proc setConfig*(chat: ChatPanel, config: AcpConfig) =
  ## Populate advertised models and reasoning efforts without firing `onRequest`.
  chat.updatingConfig = true
  defer:
    chat.updatingConfig = false

  chat.modelCombo.clear()
  for m in config.models:
    let label = if m.name.len > 0: m.name else: m.id
    discard chat.modelCombo.addItem(label, value = m.id)
  if config.model.len > 0:
    chat.modelCombo.selectedValue = config.model
  if chat.modelCombo.itemIndex < 0 and config.models.len > 0:
    chat.modelCombo.itemIndex = 0

  chat.effortCombo.clear()
  for e in config.efforts:
    let label = if e.name.len > 0: e.name else: e.id
    discard chat.effortCombo.addItem(label, value = e.id)
  if config.effort.len > 0:
    chat.effortCombo.selectedValue = config.effort
  if chat.effortCombo.itemIndex < 0 and config.efforts.len > 0:
    chat.effortCombo.itemIndex = 0

  let hasEfforts = config.efforts.len > 0
  chat.effortLabel.visible = hasEfforts
  chat.effortCombo.visible = hasEfforts
  chat.optionsBar.requestLayout()
  chat.syncEnabled()

proc showApiModel(chat: ChatPanel) =
  ## Local lookup. Prices belong to one model and are cleared with it.
  let model = chat.apiModel(chat.selectedModel())
  chat.effortCombo.clear()
  if model.efforts.len > 0:
    discard chat.effortCombo.addItem("Default", value = "")
    for effort in model.efforts: discard chat.effortCombo.addItem(effort, value = effort)
    chat.effortCombo.itemIndex = 0
  chat.effortLabel.visible = model.efforts.len > 0
  chat.effortCombo.visible = model.efforts.len > 0
  let known = model.id.len > 0 and priced(model.priceIn, model.priceOut)
  func field(value: float): string =
    result = ""
    if known:
      result = formatFloat(value, ffDecimal, 4)
      result.trimZeros()
  chat.priceIn.text = field(model.priceIn)
  chat.priceOut.text = field(model.priceOut)
  chat.optionsBar.requestLayout()
  chat.syncEnabled()

proc setApiModels*(chat: ChatPanel, models: seq[ApiModel]) =
  ## Keep the current choice when the endpoint still offers it.
  let previous = chat.selectedModel()
  chat.updatingConfig = true
  defer: chat.updatingConfig = false
  chat.apiModels = models
  chat.modelCombo.clear()
  for model in models:
    discard chat.modelCombo.addItem(model.name & (if model.forwarded: " (cloud)" else: ""),
      value = model.id)
  chat.modelCombo.selectedValue = previous
  if chat.modelCombo.itemIndex < 0 and models.len > 0: chat.modelCombo.itemIndex = 0
  chat.showApiModel()

proc endpointChanged(chat: ChatPanel) =
  ## Models, prices and the key source never carry over to another endpoint.
  chat.setApiModels(@[])
  let parsed = parseEndpoint(chat.apiUrl.text)
  let env = if parsed.ok: parsed.value.envKey() else: ""
  let source = if parsed.ok and parsed.value.local: ksNone
               elif env.len > 0 and existsEnv(env): ksEnvironment
               else: ksStore
  chat.auth.itemIndex = ord(source)

proc selectProvider(chat: ChatPanel) =
  let direct = chat.directMode()
  for row in chat.agentRows: row.visible = not direct
  for row in chat.directRows: row.visible = direct
  chat.updatingConfig = true
  chat.apiUrl.clear()
  if chat.apiKind() == akOpenAi:
    for base in OpenAiBases: discard chat.apiUrl.addItem(base)
  else: discard chat.apiUrl.addItem(DefaultBase[chat.apiKind()])
  chat.apiUrl.text = DefaultBase[chat.apiKind()]
  chat.updatingConfig = false
  chat.setConfig(AcpConfig())
  chat.endpointChanged()
  chat.setStatus(if direct: "Not connected · Each request requires approval"
                 else: "Offline · No tools · Each launch requires approval")

proc discover*(chat: ChatPanel,
    names: openArray[string] = DefaultAgentExecutables): seq[AcpChoice] =
  ## Discover local executables on demand and update the picker without launching.
  chat.discovered = discoverAgents(names)
  chat.updatingConfig = true
  try:
    chat.discoveredCombo.clear()
    for item in chat.discovered:
      discard chat.discoveredCombo.addItem(item.name, value = item.id)
    if chat.discovered.len > 0:
      chat.discoveredCombo.itemIndex = 0
      if chat.command.text.strip().len == 0:
        chat.command.text = chat.discovered[0].id
      chat.setStatus("Found " & $chat.discovered.len & " local agent(s)")
    else:
      chat.setStatus("No local agent executables found on PATH")
  finally:
    chat.updatingConfig = false
  chat.syncEnabled()
  result = chat.discovered

proc requestRefresh*(chat: ChatPanel) =
  ## Request Connect or model/effort capability refresh (`prompt == ""`).
  if chat.busy:
    return
  if not chat.validateInputsIfPresent():
    return
  if chat.onRequest != nil:
    discard chat.onRequest("", chat.selectedModel(), "")

proc requestStop*(chat: ChatPanel) =
  ## Request cancellation of the active operation.
  if chat.onStop != nil:
    chat.onStop()

proc showRefusal(chat: ChatPanel) =
  ## The status line is easy to miss, so say in the chat why nothing was sent.
  let reason = chat.statusLabel.caption
  if chat.messages.len == 0 or chat.messages[^1].role != "Not sent" or
      chat.messages[^1].text != reason:
    chat.appendMessage("Not sent", reason)

proc submitPrompt*(chat: ChatPanel) =
  ## Submit the current composer text prefixed with the active mode.
  if chat.busy:
    return
  let raw = chat.composer.text.strip()
  if raw.len == 0:
    return
  if not chat.validateInputsIfPresent():
    chat.showRefusal()
    return
  let mode = chat.selectedMode()
  let prompt = formatModePrompt(mode, raw)
  if chat.onRequest == nil: return
  if chat.onRequest(prompt, chat.selectedModel(), chat.selectedEffort()):
    chat.composer.text = ""
    chat.appendMessage("You (" & mode & ")", raw)
  elif chat.onRequest != nil and not chat.busy:  # Cleared when AI was disabled meanwhile.
    chat.showRefusal()

# --------------------------------------------------------- construction

proc bindStopEscape(chat: ChatPanel, c: Control) =
  c.onKeyDown = proc(sender: Control, key: var Key, shift: ShiftState) =
    if key == keyEscape and shift * {ssCtrl, ssAlt, ssSuper} == {} and chat.busy:
      key = Key(0)
      chat.requestStop()

proc bindSetupKeys(chat: ChatPanel, c: Control) =
  c.onKeyDown = proc(sender: Control, key: var Key, shift: ShiftState) =
    if shift * {ssCtrl, ssAlt, ssSuper} != {}:
      return
    if key == keyEnter:
      key = Key(0)
      chat.requestRefresh()
    elif key == keyEscape and chat.busy:
      key = Key(0)
      chat.requestStop()

proc newRow(parent: Container, height: float32): Panel =
  result = newPanel(parent)
  result.align = alTop
  result.height = height
  result.borderStyle = pbNone

proc newFieldLabel(parent: Container, caption: string, width: float32,
    focusTarget: Control): Label =
  result = newLabel(parent, caption, width = width, height = 24)
  result.align = alLeft
  result.layout = vaCenter
  result.focusControl = focusTarget

proc newChatPanel*(parent: Control): ChatPanel =
  ## Build the native AI chat panel without probing executables or starting workers.
  let container = if parent != nil and parent of Container: Container(parent) else: nil
  result = ChatPanel(
    root: newPanel(container))
  let chat = result
  chat.root.align = alClient
  chat.root.borderStyle = pbNone

  let headerBar = newRow(chat.root, 26)
  headerBar.padding = spacing(6, 2, 6, 2)
  let titleLabel = newLabel(headerBar, "AI Chat", width = 60, height = 22)
  titleLabel.align = alLeft
  titleLabel.layout = vaCenter
  titleLabel.font = titleLabel.font.bold
  chat.statusLabel = newLabel(headerBar, "Offline · No tools · Each launch requires approval")
  chat.statusLabel.align = alClient
  chat.statusLabel.layout = vaCenter
  chat.statusLabel.muted = true
  chat.statusLabel.ellipsisPosition = epEndEllipsis

  let setupPanel = newPanel(chat.root)
  setupPanel.align = alTop
  setupPanel.height = 120
  setupPanel.borderStyle = pbNone
  setupPanel.padding = spacing(6, 2, 6, 2)

  let providerRow = newRow(setupPanel, 28)
  providerRow.padding = spacing(0, 2, 0, 2)
  let providerLabel = newFieldLabel(providerRow, "Pro&vider", 64, nil)
  chat.provider = newComboBox(providerRow, style = csDropDownList)
  chat.provider.align = alClient
  for name in Providers: discard chat.provider.addItem(name)
  chat.provider.itemIndex = 0
  providerLabel.focusControl = chat.provider

  let cmdRow = newRow(setupPanel, 28)
  cmdRow.padding = spacing(0, 2, 0, 2)
  chat.discoverBtn = newButton(cmdRow, "Discover", width = 76, height = 24)
  chat.discoverBtn.align = alRight
  let cmdLabel = newFieldLabel(cmdRow, "&Agent", 46, nil)
  chat.command = newEdit(cmdRow)
  chat.command.align = alClient
  chat.command.placeholder = "/absolute/path/to/agent"
  cmdLabel.focusControl = chat.command

  let foundRow = newRow(setupPanel, 28)
  foundRow.padding = spacing(0, 2, 0, 2)
  chat.connectBtn = newButton(foundRow, "Co&nnect", width = 76, height = 24)
  chat.connectBtn.align = alRight
  let foundLabel = newFieldLabel(foundRow, "&Found", 46, nil)
  chat.discoveredCombo = newComboBox(foundRow, style = csDropDownList)
  chat.discoveredCombo.align = alClient
  foundLabel.focusControl = chat.discoveredCombo

  let argsRow = newRow(setupPanel, 28)
  argsRow.padding = spacing(0, 2, 0, 2)
  let argsLabel = newFieldLabel(argsRow, "Ar&gs", 46, nil)
  chat.arguments = newEdit(argsRow)
  chat.arguments.align = alClient
  chat.arguments.placeholder = """["--acp"]"""
  argsLabel.focusControl = chat.arguments
  chat.agentRows = @[cmdRow, foundRow, argsRow]

  let urlRow = newRow(setupPanel, 28)
  urlRow.padding = spacing(0, 2, 0, 2)
  chat.apiConnectBtn = newButton(urlRow, "Connect", width = 76, height = 24)
  chat.apiConnectBtn.align = alRight
  chat.keyBtn = newButton(urlRow, "Key…", width = 52, height = 24)
  chat.keyBtn.align = alRight
  chat.auth = newComboBox(urlRow, style = csDropDownList, width = 128, height = 24)
  chat.auth.align = alRight
  for source in KeySource: discard chat.auth.addItem($source)
  let urlLabel = newFieldLabel(urlRow, "En&dpoint", 64, nil)
  chat.apiUrl = newComboBox(urlRow)
  chat.apiUrl.align = alClient
  urlLabel.focusControl = chat.apiUrl

  let limitRow = newRow(setupPanel, 28)
  limitRow.padding = spacing(0, 2, 0, 2)
  proc amount(caption: string, labelWidth, width: float32, value, hint: string): Edit =
    let label = newFieldLabel(limitRow, caption, labelWidth, nil)
    result = newEdit(limitRow, width = width, height = 24)
    result.align = alLeft
    result.text = value
    result.placeholder = hint
    label.focusControl = result
  chat.budget = amount("Budget $", 64, 48, "0", "")
  chat.priceIn = amount(" $/M in", 50, 54, "", "unknown")
  chat.priceOut = amount(" $/M out", 58, 54, "", "unknown")
  chat.maxOutput = amount(" Max out", 60, 54, "16384", "")

  let usageRow = newRow(setupPanel, 28)
  usageRow.padding = spacing(0, 2, 0, 2)
  chat.readTools = newCheckBox(usageRow, "Read tools", width = 100, height = 24)
  chat.readTools.align = alRight
  chat.usage = newLabel(usageRow, "No usage reported in this session")
  chat.usage.align = alClient
  chat.usage.layout = vaCenter
  chat.usage.muted = true
  chat.usage.ellipsisPosition = epEndEllipsis
  chat.directRows = @[urlRow, limitRow, usageRow]

  let optionsBar = newRow(chat.root, 32)
  optionsBar.padding = spacing(6, 4, 6, 4)
  chat.optionsBar = optionsBar

  chat.modeControl = newSegmentedControl(
    optionsBar, @ChatModes, itemIndex = 0, width = 276, height = 24)
  chat.modeControl.align = alLeft

  chat.refreshBtn = newButton(optionsBar, "&Refresh", width = 68, height = 24)
  chat.refreshBtn.align = alRight
  chat.effortCombo = newComboBox(optionsBar, style = csDropDownList, width = 108, height = 24)
  chat.effortCombo.align = alRight
  chat.effortCombo.visible = false
  chat.effortLabel = newLabel(optionsBar, " &Effort ", width = 48, height = 24)
  chat.effortLabel.align = alRight
  chat.effortLabel.layout = vaCenter
  chat.effortLabel.focusControl = chat.effortCombo
  chat.effortLabel.visible = false

  let modelLabel = newLabel(optionsBar, " &Model ", width = 48, height = 24)
  modelLabel.align = alLeft
  modelLabel.layout = vaCenter
  chat.modelCombo = newComboBox(optionsBar, style = csDropDownList)
  chat.modelCombo.align = alClient
  modelLabel.focusControl = chat.modelCombo

  let taskRow = newRow(chat.root, 32)
  taskRow.padding = spacing(6, 4, 6, 4)
  chat.permission = newSegmentedControl(taskRow, @["Read only", "Review", "Auto once"],
    itemIndex = 1, width = 244, height = 24)
  chat.permission.align = alLeft
  chat.undoBtn = newButton(taskRow, "Undo task", width = 86)
  chat.undoBtn.align = alRight
  chat.undoBtn.enabled = false
  chat.testsBtn = newButton(taskRow, "Tests", width = 56)
  chat.testsBtn.align = alRight
  chat.buildBtn = newButton(taskRow, "Build", width = 56)
  chat.buildBtn.align = alRight
  chat.retryBtn = newButton(taskRow, "Retry", width = 56)
  chat.retryBtn.align = alRight

  let composerPanel = newPanel(chat.root)
  composerPanel.align = alBottom
  composerPanel.height = 108
  composerPanel.borderStyle = pbNone
  composerPanel.padding = spacing(6, 4, 6, 6)

  let actionBar = newPanel(composerPanel)
  actionBar.align = alBottom
  actionBar.height = 28
  actionBar.borderStyle = pbNone
  actionBar.padding = spacing(0, 4, 0, 0)

  chat.clearBtn = newButton(actionBar, "Clear", width = 56, height = 24)
  chat.clearBtn.align = alRight
  chat.stopBtn = newButton(actionBar, "Stop", width = 56, height = 24)
  chat.stopBtn.align = alRight
  chat.sendBtn = newButton(actionBar, "Send", width = 64, height = 24)
  chat.sendBtn.align = alRight
  chat.sendBtn.isDefault = false

  chat.contextBtn = newButton(actionBar, "Context", width = 74, height = 24)
  chat.contextBtn.align = alLeft
  when defined(linux):
    chat.mcpBtn = newButton(actionBar, "MCP", width = 86, height = 24)
    chat.mcpBtn.align = alLeft
    chat.endpoint = newEdit(chat.root)
    chat.endpoint.align = alBottom
    chat.endpoint.readOnly = true
    chat.endpoint.visible = false

  let inspector = newPanel(chat.root)
  chat.inspector = inspector
  inspector.align = alBottom
  inspector.height = 155
  inspector.visible = false
  let refs = newRow(inspector, 60)
  chat.inspectBtn = newButton(refs, "Inspect", width = 74)
  chat.inspectBtn.align = alRight
  chat.references = newMemo(refs)
  chat.references.align = alClient
  chat.references.placeholder = "One per line: @selection, @file path, @symbol name, @form path, @diagnostics"
  chat.references.wantReturns = true
  chat.preview = newMemo(inspector)
  chat.preview.align = alClient
  chat.preview.readOnly = true
  chat.preview.scrollBars = msBoth
  chat.preview.placeholder = "Remove a reference to exclude it. Inspect again after changes."
  chat.contextBtn.onClick = proc(sender: Control) =
    inspector.visible = not inspector.visible
    if inspector.visible: chat.references.setFocus()
  chat.references.onChange = proc(sender: Control) =
    chat.preview.text = ""
    chat.inspected = ""
    chat.contextBtn.caption = if chat.references.text.len > 0: "Context +" else: "Context"

  let hintLabel = newLabel(actionBar, "Enter: Send · Shift+Enter: New line · Esc: Stop")
  hintLabel.align = alClient
  hintLabel.layout = vaCenter
  hintLabel.muted = true
  hintLabel.ellipsisPosition = epEndEllipsis

  chat.composer = newMemo(composerPanel)
  chat.composer.align = alClient
  chat.composer.wordWrap = true
  chat.composer.wantReturns = true
  chat.composer.wantTabs = false
  chat.composer.scrollBars = msVertical
  chat.composer.placeholder = "Ask, plan or describe a change..."

  chat.transcript = newRichView(chat.root)
  chat.transcript.align = alClient
  chat.transcript.followEnd = true
  chat.transcript.maxBlocks = MaxTranscriptBlocks

  # Logical keyboard tab order across setup, pickers, transcript and composer.
  chat.provider.tabOrder = 0
  chat.command.tabOrder = 1
  chat.discoverBtn.tabOrder = 2
  chat.discoveredCombo.tabOrder = 3
  chat.connectBtn.tabOrder = 4
  chat.arguments.tabOrder = 5
  chat.apiUrl.tabOrder = 6
  chat.auth.tabOrder = 7
  chat.keyBtn.tabOrder = 8
  chat.apiConnectBtn.tabOrder = 9
  chat.budget.tabOrder = 10
  chat.priceIn.tabOrder = 11
  chat.priceOut.tabOrder = 12
  chat.maxOutput.tabOrder = 13
  chat.readTools.tabOrder = 14
  chat.modeControl.tabOrder = 15
  chat.modelCombo.tabOrder = 16
  chat.effortCombo.tabOrder = 17
  chat.refreshBtn.tabOrder = 18
  chat.transcript.tabOrder = 19
  chat.composer.tabOrder = 20
  chat.sendBtn.tabOrder = 21
  chat.stopBtn.tabOrder = 22
  chat.clearBtn.tabOrder = 23

  # Events.
  chat.discoverBtn.onClick = proc(sender: Control) =
    discard chat.discover()
  chat.discoveredCombo.onSelect = proc(sender: Control) =
    if not chat.updatingConfig and chat.discoveredCombo.selectedValue.len > 0:
      chat.command.text = chat.discoveredCombo.selectedValue
  chat.command.onChange = proc(sender: Control) = chat.setConfig(AcpConfig())
  chat.arguments.onChange = proc(sender: Control) = chat.setConfig(AcpConfig())
  chat.connectBtn.onClick = proc(sender: Control) =
    chat.requestRefresh()
  chat.refreshBtn.onClick = proc(sender: Control) =
    chat.requestRefresh()
  chat.provider.onSelect = proc(sender: Control) = chat.selectProvider()
  chat.apiUrl.onChange = proc(sender: Control) =
    if not chat.updatingConfig: chat.endpointChanged()
  chat.apiConnectBtn.onClick = proc(sender: Control) = chat.requestRefresh()
  chat.modelCombo.onSelect = proc(sender: Control) =
    if chat.directMode():
      if not chat.updatingConfig: chat.showApiModel()
    elif not chat.updatingConfig and not chat.busy:
      chat.effortCombo.clear()
      chat.effortCombo.visible = false
      chat.effortLabel.visible = false
      chat.requestRefresh()
  chat.sendBtn.onClick = proc(sender: Control) =
    chat.submitPrompt()
  chat.stopBtn.onClick = proc(sender: Control) =
    chat.requestStop()
  chat.clearBtn.onClick = proc(sender: Control) =
    chat.clearTranscript()

  chat.bindSetupKeys(chat.command)
  chat.bindSetupKeys(chat.arguments)
  chat.bindStopEscape(chat.transcript)
  chat.composer.onKeyDown = proc(sender: Control, key: var Key, shift: ShiftState) =
    if key == keyEnter and (shift * {ssAlt, ssSuper} == {}):
      if ssShift notin shift:
        key = Key(0)
        chat.submitPrompt()
    elif key == keyEscape and shift * {ssCtrl, ssAlt, ssSuper} == {} and chat.busy:
      key = Key(0)
      chat.requestStop()

  chat.selectProvider()
