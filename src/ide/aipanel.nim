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

import std/[json, os, strutils, times]
import nimvcl
from ./claudecli import usesPlan
import ./[aiapp, aicustom, acpprotocol, aihttp, aiimage, aiplanbar, apiprotocol, aisessions]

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
  ChatModes = [("Ask", "Answers only. Changes nothing."),
    ("Plan", "Decides with you what to do. Changes nothing."),
    ("Edit", "Changes code or forms. You review everything.")]
  Providers = ["Local agent (ACP)", "OpenAI-compatible", "Anthropic", "Gemini", "Claude Code",
               "Antigravity"]
  ClaudeProvider = 4
  GoogleProvider = 5
  OpenAiBases = ["http://localhost:11434/v1", "http://localhost:1234/v1",
                 "https://api.openai.com/v1", "https://openrouter.ai/api/v1"]
  KeyServices = ["Anthropic", "Gemini", "OpenAI", "OpenRouter"]
  MaxChips = 5
  SetupNote = "Nothing is sent until you approve it."

type
  ChatMessage = object
    role: string
    text: string
    blocks: seq[RichBlock]

  AiLink* = object
    ## What the last successful Connect to one destination reported. Memory only.
    provider*: int
    url*, account*: string
    source*: KeySource
    models*: seq[ApiModel]

  AiChoice* = object
    ## Everything that decides where one request goes and what it may cost.
    provider*: int
    url*, account*, model*, effort*: string
    maxOutput*, budget*, priceIn*, priceOut*: string
    source*: KeySource
    info*: ApiModel       ## Empty unless this destination listed the model.
    route*, reason*: string  ## The profile and why. Empty for the panel's own selection.
    parts*: int           ## Agents that still share the budget.

  Strategy* = enum
    stAuto = "Auto", stSingle = "Single agent", stTeam = "Orchestrated"

  ChatPanel* = ref object
    custom*: Custom
    pendingProfile: bool
    conversation*: Conversation
    localJob*: LocalJob
    links*: seq[AiLink]
    strategy*: ComboBox
    routes*: seq[Route]
    routesRead*: bool        ## `routes` holds the saved preferences.
    pickedFor*: string       ## The request that the classifier sent to `pickedRoute`.
    pickedRoute*: int
    retryChoice*: AiChoice
    pickScope*: string       ## In-memory consent for the classifier only.
    teamBox: Panel
    teamList*: ListBox
    teamMenu*: PopupMenu     ## For the selected agent, made anew on each click.
    teamBtn*, pauseBtn*, reviewBtn*, checkBtn*: Button
    onLocal*: proc(raw: string) {.closure.}
    mayClear*: proc(): bool {.closure.}  ## Asks before unreviewed work is lost.
    historyBtn*: Button
    root*: Panel
    command*: Edit
    arguments*: Edit
    composer*: Memo
    modeControl*: ComboBox
    buildBtn*, testsBtn*, undoBtn*, retryBtn*: Button
    inspector*: Panel
    retryPrompt*, lastContext*: string
    retries*, epoch*: int
    discoverBtn*, connectBtn*: Button
    discoveredCombo*, modelCombo*, effortCombo*: ComboBox
    transcript*: RichView
    statusLabel*: Label
    planLabel*: Label         ## How much of a subscription is used, as the provider reports it.
    sendBtn*, stopBtn*, clearBtn*: Button
    onRequest*: proc(prompt, model, effort: string): bool {.closure.}
    contextBtn*, inspectBtn*, mcpBtn*: Button
    references*, preview*: Memo
    pictures*: seq[Picture]     ## For the next message only. Never kept in the history.
    acceptsPictures*: CheckBox  ## The user's word for a model whose provider does not say.
    app*: AppPlan               ## What is being planned, or built step by step.
    questions*: seq[Question]   ## Of the last answer in Plan.
    plan*: PlanBar
    outside*: seq[string]       ## External packages that the user allowed in this chat.
    endpoint*: Edit
    inspected*: string
    autoRefs*: string        ## What was attached because it is open, so it follows the editor.
    offerText: string        ## A message in Ask that wants a change, to send again in Edit.
    editBtn*, planBtn*: Button
    noAuto*: bool            ## The user removed it. Off again in a new chat.
    onFollow*: proc() {.closure.}  ## Attach what is open, just before sending.
    onStop*: proc() {.closure.}
    provider*, auth*, apiUrl*: ComboBox
    keyBtn*, apiConnectBtn*: Button
    maxOutput*, budget*, priceIn*, priceOut*: Edit
    readTools*: CheckBox
    remembered*: proc(): bool {.closure.}      ## Whether this project keeps exploration on.
    onExplore*: proc(on: bool) {.closure.}     ## The user switched it, so remember the choice.
    readsFor*: string        ## The project folder that `readTools` was last restored for.
    account*: string   ## How the user's own agent program bills, as read when connecting.
    session*: string   ## That program's name for the conversation it remembers.
    sessionTurns*: int
    offerFollowups*, rememberFollowups*: bool
    followups*: seq[string]  ## In-memory consent for one native conversation only.
    claudeBtn*, googleBtn*, accountBtn*, signOutBtn*: Button
    accountLabel: Label
    accountRow: Panel
    usage*: Label
    localBtn*, addKeyBtn*, settingsBtn*, endMcpBtn*: Button
    keyService*: ComboBox
    onAttach*: proc(what: string) {.closure.}
      ## Add "@selection", "@file", "@form", "@diagnostics", the "design" pair, or a
      ## picture from a "picture file", the "picture clipboard" or the "picture form".
    setupView*: ScrollBox    ## Ways to connect, and all settings while the Options dialog shows it.
    connectLabel, planNote: Label
    limitRow, usageRow: Panel
    onSettings*: proc() {.closure.}
    options, changeBar, offerBar, contextBar, composerPanel, mcpBar: Panel
    heading, note: Label
    chips: seq[Button]
    moreBtn: Button           ## Counts the attachments that have no chip.
    contextMenu: PopupMenu
    exploreItem*: MenuItem
    settingsOpen: bool
    agentRows, directRows, addressRows: seq[Panel]
    apiModels: seq[ApiModel]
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
    result = "[" & mode & "] " & body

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

func modeHint(): string =
  result = ""
  for (mode, hint) in ChatModes: result.add((if result.len > 0: "\n" else: "") & mode & ": " & hint)

func selectedMode*(chat: ChatPanel): string =
  let idx = chat.modeControl.itemIndex
  if idx in 0 ..< ChatModes.len:
    result = ChatModes[idx][0]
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

func googleMode*(chat: ChatPanel): bool =
  ## The user's own Antigravity answers.
  result = chat.provider.itemIndex == GoogleProvider

func agentMode*(chat: ChatPanel): bool =
  ## A program with its own sign-in answers, Claude Code or Antigravity.
  result = chat.provider.itemIndex >= ClaudeProvider

func apiKind*(chat: ChatPanel): ApiKind =
  result = case chat.provider.itemIndex
    of 2: akAnthropic
    of 3: akGemini
    else: akOpenAi

func strategyOf*(chat: ChatPanel): Strategy =
  result = Strategy(max(chat.strategy.itemIndex, 0))

func apiModel*(chat: ChatPanel, id: string): ApiModel =
  ## Only a model listed by the endpoint now shown. Otherwise an empty record.
  result = ApiModel()
  for model in chat.apiModels:
    if model.id == id: return model

func usesProgram*(choice: AiChoice): bool =
  ## Claude Code or Antigravity answers, not an address.
  result = choice.provider >= ClaudeProvider

func usesGoogle*(choice: AiChoice): bool =
  result = choice.provider == GoogleProvider

func kind*(choice: AiChoice): ApiKind =
  result = case choice.provider
    of 2: akAnthropic
    of 3: akGemini
    else: akOpenAi

func chatPrice*(value: float): string =
  result = "$" & formatFloat(value, ffDecimal, 4)

proc pictureProblem*(chat: ChatPanel, choice: AiChoice): string =
  ## Why the attached pictures cannot go to this model. Empty when they can.
  result = if choice.provider == 0: "The offline local agent cannot receive pictures"
           elif choice.info.vision == viNo: choice.model & " does not accept pictures. Choose another " &
             "model, or remove the pictures and describe them in words."
           elif choice.info.vision == viUnknown and not chat.acceptsPictures.checked:
             "The provider does not say whether " & choice.model & " accepts pictures. If you know " &
             "that it does, turn on \"This model accepts pictures\" in Settings."
           else: ""

func ready*(chat: ChatPanel): bool =
  ## Whether something could answer a prompt.
  result = if chat.directMode(): chat.modelCombo.count > 0
           else: chat.command.text.strip().len > 0

proc setStatus(chat: ChatPanel, text: string) =
  chat.statusLabel.caption = text
  chat.note.caption = text

proc updateView(chat: ChatPanel) =
  ## Setup takes the place of the conversation until there is something to talk to.
  let setup = chat.messages.len == 0 and not chat.ready()
  chat.setupView.visible = setup or chat.settingsOpen
  chat.transcript.visible = not setup
  chat.options.visible = chat.settingsOpen
  chat.connectLabel.visible = chat.settingsOpen
  chat.heading.caption = if chat.settingsOpen: "Current connection" else: "Connect an AI to start"
  # Both at once would leave no room for the conversation in a small window.
  chat.teamBox.visible = chat.teamList.count > 0 and not setup and not chat.inspector.visible
  chat.statusLabel.visible = not setup  # The setup screen has its own copy.
  chat.modelCombo.visible = chat.modelCombo.count > 0
  chat.retryBtn.visible = chat.retryPrompt.len > 0
  chat.contextBtn.caption = if chat.readTools.checked: "Project ✓" else: "+ Context"
  chat.contextBtn.hint = if chat.readTools.checked:
      "The AI can read this project and propose changes. Open to turn off or attach files."
    else: "Attach context, or let the AI explore this project"
  chat.sendBtn.caption = if chat.ready(): "Send" else: "Connect"
  chat.sendBtn.visible = not chat.busy
  chat.stopBtn.visible = chat.busy
  chat.changeBar.visible = chat.undoBtn.enabled or chat.retryPrompt.len > 0
  chat.offerBar.visible = chat.offerText.len > 0 and not chat.busy
  chat.plan.show(chat.app, chat.questions, chat.selectedMode(), not chat.busy, not setup)

proc setMode*(chat: ChatPanel, mode: string) =
  for i, (name, _) in ChatModes:
    if name == mode: chat.modeControl.itemIndex = i
  chat.updateView()

proc lendSettings*(chat: ChatPanel, lend: bool) =
  ## While lent, `setupView` shows every setting and can sit in another window.
  chat.settingsOpen = lend
  if not lend and chat.setupView.parent != Container(chat.root): chat.setupView.parent = chat.root
  chat.updateView()

type SpendingLimits* = object
  ## What Cancel in the Options dialog brings back. Connections stay.
  budget, maxOutput, priceIn, priceOut, model: string
  strategy: int
  pictures: bool

func currentLimits*(chat: ChatPanel): SpendingLimits =
  result = SpendingLimits(budget: chat.budget.text, maxOutput: chat.maxOutput.text,
    priceIn: chat.priceIn.text, priceOut: chat.priceOut.text, model: chat.selectedModel(),
    strategy: chat.strategy.itemIndex, pictures: chat.acceptsPictures.checked)

proc restoreLimits*(chat: ChatPanel, old: SpendingLimits) =
  chat.budget.text = old.budget
  chat.maxOutput.text = old.maxOutput
  chat.strategy.itemIndex = old.strategy
  if chat.selectedModel() == old.model:  # Prices belong to one model.
    chat.priceIn.text = old.priceIn
    chat.priceOut.text = old.priceOut
    chat.acceptsPictures.checked = old.pictures

proc holdsFocus(chat: ChatPanel): bool =
  let host = chat.root.host
  let focus = if host of UiRoot: UiRoot(host).focusedControl() else: nil
  result = focus != nil and chat.root.isAncestorOf(focus)

proc syncEnabled(chat: ChatPanel) =
  let idle = not chat.busy
  let held = chat.holdsFocus()
  chat.clearBtn.enabled = idle
  chat.historyBtn.enabled = idle
  chat.readTools.enabled = idle
  chat.acceptsPictures.enabled = idle
  chat.buildBtn.enabled = idle
  chat.testsBtn.enabled = idle
  chat.retryBtn.enabled = idle and chat.retryPrompt.len > 0 and chat.retries < 2
  chat.sendBtn.enabled = idle
  chat.stopBtn.enabled = chat.busy
  chat.connectBtn.enabled = idle
  chat.localBtn.enabled = idle
  chat.claudeBtn.enabled = idle
  chat.googleBtn.enabled = idle
  chat.accountRow.enabled = idle
  chat.addKeyBtn.enabled = idle
  chat.mcpBtn.enabled = idle or chat.mcpBar.visible  # Ending access is always possible.
  chat.discoverBtn.enabled = idle
  chat.strategy.enabled = idle
  chat.command.enabled = idle
  chat.arguments.enabled = idle
  chat.modeControl.enabled = idle
  chat.discoveredCombo.enabled = idle and chat.discoveredCombo.count > 0
  chat.modelCombo.enabled = idle and chat.modelCombo.count > 0
  chat.effortCombo.enabled = idle and chat.effortCombo.count > 0
  chat.provider.enabled = idle
  for row in chat.directRows: row.enabled = idle
  chat.updateView()
  # Send, Stop and Connect go away or turn grey when used from the keyboard.
  if held and not chat.holdsFocus(): chat.composer.setFocus()

proc setCheckpoint*(chat: ChatPanel, active: bool) =
  ## Offer Undo, Build and Tests while the last accepted change can be restored.
  chat.undoBtn.enabled = active
  chat.updateView()

func changeShown*(chat: ChatPanel): bool =
  result = chat.changeBar.visible

proc showTeam*(chat: ChatPanel, rows: openArray[string], running, paused, review: bool) =
  ## Rebuilt only on a change, so the selection and scroll position hold still.
  let keep = max(chat.teamList.itemIndex, 0)
  while chat.teamList.count > rows.len: chat.teamList.delete(chat.teamList.count - 1)
  for i, row in rows:
    if i >= chat.teamList.count: chat.teamList.add(row)
    elif chat.teamList.itemText(i) != row:
      chat.teamList.delete(i)
      chat.teamList.insert(i, row)
  if rows.len > 0: chat.teamList.itemIndex = min(keep, rows.high)
  chat.pauseBtn.enabled = running
  chat.pauseBtn.caption = if paused: "Resume" else: "Pause"
  chat.reviewBtn.enabled = review
  chat.checkBtn.enabled = review
  chat.updateView()

proc showMcp*(chat: ChatPanel, text: string) =
  ## Empty when no local connection is open.
  chat.endpoint.text = text
  chat.mcpBar.visible = text.len > 0
  chat.mcpBtn.caption = if text.len > 0: "End access" else: "Copy command"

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
  chat.updateView()

func canExplore*(chat: ChatPanel): bool =
  ## Metered Claude Code accounts and offline agents cannot continue after a read.
  result = chat.directMode() and (not chat.agentMode() or usesPlan(chat.account))

proc restoreReads*(chat: ChatPanel) =
  ## The project's remembered choice. Each conversation still asks before its first message.
  chat.readTools.checked = chat.canExplore() and chat.remembered != nil and chat.remembered()
  chat.updateView()

proc setReads(chat: ChatPanel, on: bool) =
  ## Only for a deliberate switch by the user.
  if chat.busy or not chat.canExplore():
    chat.restoreReads()
    return
  chat.readTools.checked = on
  chat.followups = @[]
  if chat.onExplore != nil: chat.onExplore(on)
  chat.setStatus(if chat.readTools.checked: "The AI can read this project and propose changes · Approve on send"
                 else: "Project access off")
  chat.updateView()

proc referenceLines(chat: ChatPanel): seq[string] =
  result = @[]
  for line in chat.references.text.splitLines():
    if line.strip().len > 0: result.add(line.strip())

func chipCaption(reference: string): string =
  let parts = reference.split(' ', 1)
  result = case parts[0]
    of "@selection": "Selection"
    of "@diagnostics": "Problems"
    of "@form", "@file": (if parts.len > 1: extractFilename(parts[1]) else: reference)
    else: reference
  if result.len > 24: result = result[0..<utf8BoundaryAtOrAfter(result, 22)] & "…"
  result.add(" ×")

func hasOwnDraft*(chat: ChatPanel): bool =
  ## A message, or context the user chose. What followed the editor may be replaced.
  result = chat.composer.text.len > 0 or
    (chat.references.text.len > 0 and chat.references.text != chat.autoRefs)

proc showContext*(chat: ChatPanel) =
  ## A fixed pool of buttons, because a click can change the list it belongs to.
  var names: seq[string] = @[]
  for picture in chat.pictures: names.add(picture.label)
  names.add(chat.referenceLines())
  # Keep View and the overflow count reachable when the dock gets narrower.
  let space = max(0, int(chat.contextBar.width) - 52)
  let overflow = names.len > min(MaxChips, space div 96)
  let available = if overflow: max(0, space - 40) else: space
  let shown = min(names.len, min(MaxChips, available div 96))
  for i, chip in chat.chips:
    chip.visible = i < shown
    if i < shown:
      chip.width = min(118, available div shown).float32
      chip.caption = chipCaption(names[i])
  chat.moreBtn.visible = overflow
  if overflow:
    chat.moreBtn.tag = shown
    chat.moreBtn.caption = "+" & $(names.len - shown)
    chat.moreBtn.hint = "Also attached:\n" & names[shown..^1].join("\n")
  chat.contextBar.visible = names.len > 0
  chat.composerPanel.height = if names.len > 0: 162 else: 130

proc dropPictures*(chat: ChatPanel) =
  chat.pictures = @[]
  chat.showContext()

proc dropPlan*(chat: ChatPanel) =
  if chat.app == nil and chat.questions.len == 0 and not chat.plan.grill.checked: return
  chat.app = nil
  chat.questions = @[]
  chat.plan.grill.checked = false
  chat.updateView()

proc clearTranscript*(chat: ChatPanel, closing = false) =
  ## Clear all transcript messages and reset truncation state.
  chat.conversation = Conversation()
  chat.dropPlan()
  chat.outside = @[]
  # What the panel attached itself goes with the chat. The user's own choice stays.
  if chat.autoRefs.len > 0 and chat.references.text == chat.autoRefs: chat.references.text = ""
  chat.autoRefs = ""
  chat.noAuto = false
  chat.dropPictures()
  if closing:
    # The next project has its own choice.
    chat.readTools.checked = false
    chat.readsFor = ""
  else: chat.restoreReads()
  chat.historyBtn.caption = "History"
  chat.offerText = ""
  chat.retryPrompt = ""
  chat.lastContext = ""
  chat.retryBtn.enabled = false
  chat.messages.setLen(0)
  chat.transcriptBytes = 0
  chat.streaming = false
  chat.truncated = false
  chat.session = ""
  chat.followups = @[]
  chat.pickScope = ""
  chat.pickedFor = ""
  chat.routesRead = false
  chat.sessionTurns = 0
  chat.transcript.clear()
  chat.updateView()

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

proc preferModel(chat: ChatPanel) =
  if not chat.pendingProfile: return
  let wanted = chat.custom.profile[pfModel]
  if wanted.len > 0: chat.modelCombo.selectedValue = wanted

proc restorePrices(chat: ChatPanel) =
  if not chat.pendingProfile or chat.modelCombo.count == 0: return
  chat.pendingProfile = false
  let p = chat.custom.profile
  if chat.selectedModel() != p[pfModel]: return
  if p[pfEffort].len > 0: chat.effortCombo.selectedValue = p[pfEffort]
  let model = chat.apiModel(p[pfModel])
  if not priced(model.priceIn, model.priceOut):
    chat.priceIn.text = p[pfInput]
    chat.priceOut.text = p[pfOutput]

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
    discard chat.effortCombo.addItem(label & " effort", value = e.id)
  if config.effort.len > 0:
    chat.effortCombo.selectedValue = config.effort
  if chat.effortCombo.itemIndex < 0 and config.efforts.len > 0:
    chat.effortCombo.itemIndex = 0

  chat.preferModel()
  chat.restorePrices()
  chat.effortCombo.visible = config.efforts.len > 0
  chat.syncEnabled()

func priceText(value: float): string =
  ## As `parseAmount` reads it. `$` can give 17 digits or an exponent.
  result = formatFloat(value, ffDecimal, 4)
  result.trimZeros()

proc showApiModel(chat: ChatPanel) =
  ## Local lookup. Prices belong to one model and are cleared with it.
  let model = chat.apiModel(chat.selectedModel())
  chat.effortCombo.clear()
  if model.efforts.len > 0:
    discard chat.effortCombo.addItem("Default effort", value = "")
    for effort in model.efforts: discard chat.effortCombo.addItem(effort & " effort", value = effort)
    chat.effortCombo.itemIndex = 0
  chat.effortCombo.visible = model.efforts.len > 0
  chat.acceptsPictures.checked = false
  let known = model.id.len > 0 and priced(model.priceIn, model.priceOut)
  chat.priceIn.text = if known: priceText(model.priceIn) else: ""
  chat.priceOut.text = if known: priceText(model.priceOut) else: ""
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
  chat.preferModel()
  chat.showApiModel()
  chat.restorePrices()

proc layoutRows(chat: ChatPanel) =
  ## Only what applies to the chosen provider. A plan has its own limits instead of dollars.
  let direct = chat.directMode()
  let agent = chat.agentMode()
  let plan = agent and (chat.account.len == 0 or usesPlan(chat.account))
  for row in chat.agentRows: row.visible = not direct
  for row in chat.directRows: row.visible = direct
  for row in chat.addressRows: row.visible = direct and not agent
  chat.accountRow.visible = agent
  chat.limitRow.visible = direct and not plan
  chat.usageRow.visible = direct and not plan
  chat.planNote.parent.visible = plan and chat.account.len > 0
  chat.planNote.caption = if chat.googleMode(): "Antigravity does not report how much of your plan is used"
    elif chat.planLabel.caption.len > 0: "Plan used: " & chat.planLabel.caption
    else: "Claude Code has not reported how much of your plan is used"
  chat.planNote.hint = chat.planLabel.hint
  chat.acceptsPictures.parent.visible = direct and not agent
  chat.maxOutput.enabled = not agent
  var height = 0'f32
  for row in chat.options.children:
    if row.visible: height += row.height
  chat.options.height = height

proc clearLimits(chat: ChatPanel) =
  chat.planLabel.caption = ""
  chat.planLabel.hint = ""
  chat.planLabel.width = 0

proc showLimits*(chat: ChatPanel, limits: openArray[PlanLimit]) =
  ## A reply without them keeps the last known ones, which name when they were read.
  if limits.len == 0: return
  var parts, lines: seq[string] = @[]
  var high = false
  for limit in limits:
    parts.add(limit.name & " " & $limit.used & "%")
    high = high or limit.used >= 75
    lines.add(limit.name & ": " & $limit.used & "% of your plan used" & (if limit.resets == 0: "" else:
      ", resets " & fromUnix(limit.resets).local().format("ddd d MMM HH:mm")))
  chat.planLabel.caption = parts.join(" · ")
  chat.planLabel.hint = lines.join("\n") & "\nReported at " & now().format("HH:mm")
  chat.planLabel.muted = not high
  chat.planLabel.width = chat.planLabel.measure(chat.planLabel.caption, chat.planLabel.font).w + 8
  chat.layoutRows()

proc setAccount*(chat: ChatPanel, billing: string) =
  ## A remembered conversation belongs to the account that started it.
  let changed = chat.account != billing
  chat.account = billing
  if changed:
    chat.clearLimits()
    chat.restoreReads()
    chat.session = ""
    chat.followups = @[]
    chat.sessionTurns = 0
  chat.accountLabel.caption = if billing.len > 0: "Billing " & billing
                               elif chat.googleMode(): "Sign in with Google to use your plan"
                               else: "Uses the sign-in of your own Claude Code"
  chat.signOutBtn.visible = billing.len > 0 and chat.googleMode()  # Its sign-in is only for NimRAD.
  chat.layoutRows()

func baseOf(url: string): string =
  let parsed = parseEndpoint(url)
  result = if parsed.ok: parsed.value.base else: ""

proc currentChoice*(chat: ChatPanel, model, effort: string): AiChoice =
  ## The panel's own selection.
  result = AiChoice(provider: chat.provider.itemIndex, url: chat.apiUrl.text,
    account: chat.account, model: model, effort: effort, maxOutput: chat.maxOutput.text,
    budget: chat.budget.text, priceIn: chat.priceIn.text, priceOut: chat.priceOut.text,
    source: KeySource(max(chat.auth.itemIndex, 0)), info: chat.apiModel(model), parts: 1)

proc rememberLink*(chat: ChatPanel, models: seq[ApiModel]) =
  ## Routes reach only destinations that the user connected in this session.
  let now = chat.currentChoice("", "")
  let url = if now.usesProgram(): "" else: baseOf(now.url)
  for i in countdown(chat.links.high, 0):
    let link = chat.links[i]
    if link.provider == now.provider and link.url == url and
        (url.len == 0 or link.source == now.source):
      chat.links.delete(i)
  if models.len > 0:
    chat.links.add(AiLink(provider: now.provider, url: url, account: now.account,
      source: now.source, models: models))

proc choiceFor*(chat: ChatPanel, route: Route, reason: string): AiChoice =
  ## Raises ValueError instead of settling for another model or billing source.
  let p = route.profile
  let provider = parseInt(p[pfProvider])
  if provider == 0:
    raise newException(ValueError, "Profile " & route.name & " is a local ACP agent, which cannot be routed to")
  let source = KeySource(parseInt(p[pfSource]))
  let url = if provider >= ClaudeProvider: "" else: baseOf(p[pfUrl])
  for link in chat.links:
    if link.provider != provider or link.url != url: continue
    if url.len > 0 and link.source != source: continue
    for model in link.models:
      if model.id != p[pfModel]: continue
      if p[pfEffort].len > 0 and p[pfEffort] notin model.efforts:
        raise newException(ValueError, model.id & " does not offer the effort " & p[pfEffort] &
          " that profile " & route.name & " asks for")
      let known = priced(model.priceIn, model.priceOut)
      return AiChoice(provider: provider, url: p[pfUrl], account: link.account, model: model.id,
        effort: p[pfEffort], maxOutput: p[pfLimit], budget: chat.budget.text,
        priceIn: (if known: priceText(model.priceIn) else: p[pfInput]),
        priceOut: (if known: priceText(model.priceOut) else: p[pfOutput]), source: link.source, info: model,
        route: route.name, reason: route.task & " → " & route.name & " · " & reason, parts: 1)
    raise newException(ValueError, "Profile " & route.name & " needs the model " & p[pfModel] &
      ", which its provider does not offer now. Nothing else was used instead.")
  raise newException(ValueError, "Profile " & route.name & " is not connected. Use /profile " &
    route.name & ", connect, then send again. Nothing else was used instead.")

func sameAs*(a, b: AiChoice): bool =
  ## Whether a route leads to what the panel already shows.
  result = a.provider == b.provider and a.model == b.model and a.effort == b.effort and
    a.account == b.account and
    (a.usesProgram() or (a.source == b.source and baseOf(a.url) == baseOf(b.url)))

proc keepSession*(chat: ChatPanel, session: string, sending = false) =
  ## Later messages continue `session`. Empty starts a new conversation, unless the one
  ## being sent still brings its name back.
  if session.len == 0 and not sending: chat.followups = @[]
  chat.session = session
  chat.sessionTurns = if session.len > 0: chat.sessionTurns + 1 else: 0

proc endpointChanged(chat: ChatPanel) =
  ## Models, prices and the key source never carry over to another endpoint.
  chat.pendingProfile = false
  chat.setApiModels(@[])
  let parsed = parseEndpoint(chat.apiUrl.text)
  let env = if parsed.ok: parsed.value.envKey() else: ""
  let source = if parsed.ok and parsed.value.local: ksNone
               elif env.len > 0 and existsEnv(env): ksEnvironment
               else: ksStore
  chat.auth.itemIndex = ord(source)

proc selectProvider(chat: ChatPanel) =
  chat.readTools.checked = false
  chat.setAccount("")
  chat.updatingConfig = true
  chat.apiUrl.clear()
  if chat.apiKind() == akOpenAi:
    for base in OpenAiBases: discard chat.apiUrl.addItem(base)
  else: discard chat.apiUrl.addItem(DefaultBase[chat.apiKind()])
  chat.apiUrl.text = DefaultBase[chat.apiKind()]
  chat.updatingConfig = false
  chat.setConfig(AcpConfig())
  chat.endpointChanged()
  chat.restoreReads()
  chat.setStatus(SetupNote)

proc currentProfile*(chat: ChatPanel): Profile =
  ## Never retain an executable, argument, account, credential or grant.
  result = [$chat.provider.itemIndex, (if chat.directMode() and not chat.agentMode():
    chat.apiUrl.text else: ""), $max(0, chat.auth.itemIndex), chat.selectedModel(),
    chat.selectedEffort(), $max(chat.modeControl.itemIndex, 0), chat.priceIn.text, chat.priceOut.text,
    chat.maxOutput.text, chat.budget.text, chat.custom.profile[pfSkill],
    (if chat.readTools.checked: "read" else: "off")]

  if chat.pendingProfile:
    for field in [pfModel, pfEffort, pfInput, pfOutput]:
      result[field] = chat.custom.profile[field]

proc loadProfile*(chat: ChatPanel) =
  ## Reconnect explicitly. Only advertised choices can restore model-specific prices.
  let p = chat.custom.profile
  chat.provider.itemIndex = parseInt(p[pfProvider])
  chat.selectProvider()
  if not chat.directMode():
    chat.command.text = ""
    chat.arguments.text = ""
  if p[pfUrl].len > 0:
    chat.apiUrl.text = p[pfUrl]
    chat.endpointChanged()
    chat.auth.itemIndex = parseInt(p[pfSource])
  # Saved numbers: 0 Ask, 1 Plan, 2 Edit, and 3 and 4 for Design and Chat, now part of Edit.
  chat.setMode(if p[pfMode] == "0": "Ask" elif p[pfMode] == "1": "Plan" else: "Edit")
  chat.restoreReads()
  chat.maxOutput.text = p[pfLimit]
  chat.budget.text = p[pfBudget]
  chat.pendingProfile = true

proc chooseService*(chat: ChatPanel, name: string) =
  ## One of `KeyServices`, or empty for a model server on this computer.
  let kind = case name
    of "Anthropic": akAnthropic
    of "Gemini": akGemini
    else: akOpenAi
  chat.provider.itemIndex = 1 + ord(kind)
  chat.selectProvider()
  if name in ["OpenAI", "OpenRouter"]:
    chat.apiUrl.text = OpenAiBases[if name == "OpenAI": 2 else: 3]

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

proc refuse*(chat: ChatPanel, reason: string) =
  ## The status line is easy to miss, so say in the chat why nothing was sent.
  chat.setStatus(reason)
  if not chat.ready(): return  # The setup screen shows it.
  if chat.messages.len == 0 or chat.messages[^1].role != "Not done" or
      chat.messages[^1].text != reason:
    chat.appendMessage("Not done", reason)

proc submitPrompt*(chat: ChatPanel) =
  ## Submit the current composer text prefixed with the active mode.
  if chat.busy:
    return
  var raw = chat.composer.text.strip()
  if raw.len == 0:
    return
  if raw.startsWith("//"): raw.delete(0..0)
  elif raw.startsWith("/") and chat.onLocal != nil:
    chat.onLocal(raw)
    return
  if not chat.ready():
    chat.setStatus("Connect an AI first. Your message is kept.")
    chat.updateView()
    return
  if not chat.validateInputsIfPresent():
    chat.refuse(chat.statusLabel.caption)
    return
  if chat.onFollow != nil: chat.onFollow()
  let mode = chat.selectedMode()
  let prompt = formatModePrompt(mode, raw)
  if chat.onRequest == nil: return
  if chat.onRequest(prompt, chat.selectedModel(), chat.selectedEffort()):
    chat.composer.text = ""
    chat.offerText = ""
    if mode == "Plan": chat.questions = @[]
    chat.appendMessage("You (" & mode & ")", raw)
  elif chat.onRequest != nil and not chat.busy:  # Cleared when AI was disabled meanwhile.
    chat.refuse(chat.statusLabel.caption)

# -------------------------------------------------------- attached context

proc removeReference(chat: ChatPanel, index: int) =
  if index < chat.pictures.len:
    chat.pictures.delete(index)
    chat.showContext()
    return
  var refs = chat.referenceLines()
  let i = index - chat.pictures.len
  if i >= refs.len: return
  refs.delete(i)
  if refs.len == 0: chat.noAuto = true
  chat.references.text = refs.join("\n")
  if refs.len > 0 and chat.inspectBtn.onClick != nil: chat.inspectBtn.onClick(chat.inspectBtn)

proc offerEdit*(chat: ChatPanel, raw: string) =
  ## The answer in Ask said that this message wants a change.
  chat.offerText = raw
  chat.updateView()

proc takeOffer(chat: ChatPanel, mode: string) =
  ## Under the same approval and with the same context as if it had been typed there.
  if chat.busy or chat.offerText.len == 0: return
  if chat.composer.text.strip().len > 0:
    chat.refuse("Send or clear the message that you are writing first")
    return
  chat.composer.setFocus()     # The button is about to go away.
  chat.composer.text = (if chat.offerText.startsWith("/"): "/" else: "") & chat.offerText
  chat.offerText = ""
  chat.setMode(mode)
  chat.updateView()
  chat.submitPrompt()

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
  result = newLabel(parent, caption, width = width, height = 28)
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

  let headerBar = newRow(chat.root, 32)
  headerBar.padding = spacing(6, 1, 6, 1)
  let titleLabel = newLabel(headerBar, "AI Chat")
  titleLabel.align = alClient
  titleLabel.layout = vaCenter
  titleLabel.font = titleLabel.font.bold
  # nimvcl buttons lower than 30 cut off the tail of a "g".
  chat.settingsBtn = newButton(headerBar, "Settings", width = 96, height = 30)
  chat.settingsBtn.align = alRight
  chat.settingsBtn.hint = "Connections, limits and other AI options"
  chat.clearBtn = newButton(headerBar, "New chat", width = 76, height = 30)
  chat.clearBtn.align = alRight
  chat.clearBtn.hint = "Start over and end follow-up approval"
  chat.historyBtn = newButton(headerBar, "History", width = 78, height = 30)
  chat.historyBtn.align = alRight
  chat.historyBtn.onClick = proc(sender: Control) =
    if not chat.busy and chat.onLocal != nil: chat.onLocal("/history")

  # The bottom rows come first, so the conversation gets the rest.
  let composerPanel = newPanel(chat.root)
  chat.composerPanel = composerPanel
  composerPanel.align = alBottom
  composerPanel.height = 130
  composerPanel.borderStyle = pbNone
  composerPanel.padding = spacing(6, 2, 6, 6)

  let statusRow = newRow(composerPanel, 20)
  chat.planLabel = newLabel(statusRow, "", width = 0, height = 20)
  chat.planLabel.align = alRight
  chat.planLabel.layout = vaCenter
  chat.planLabel.muted = true
  chat.statusLabel = newLabel(statusRow, "", width = 100, height = 20)
  chat.statusLabel.align = alClient
  chat.statusLabel.layout = vaCenter
  chat.statusLabel.muted = true
  chat.statusLabel.ellipsisPosition = epEndEllipsis

  chat.contextBar = newRow(composerPanel, 32)
  chat.contextBar.padding = spacing(0, 1, 0, 3)
  chat.contextBar.visible = false
  let viewBtn = newButton(chat.contextBar, "View", width = 52, height = 28)
  viewBtn.align = alRight
  viewBtn.hint = "Show exactly what will be sent"
  # On the right, where a narrow panel cannot clip it.
  chat.moreBtn = newButton(chat.contextBar, "", width = 40, height = 28)
  chat.moreBtn.align = alRight
  chat.moreBtn.visible = false
  for i in 0..<MaxChips:
    let chip = newButton(chat.contextBar, "", width = 118, height = 28)
    chip.align = alLeft
    chip.hint = "Remove from the message"
    chip.tag = i
    chip.onClick = proc(sender: Control) = chat.removeReference(int(sender.tag))
    chat.chips.add(chip)

  let actionBar = newRow(composerPanel, 34)
  actionBar.align = alBottom
  actionBar.padding = spacing(0, 6, 0, 0)
  chat.sendBtn = newButton(actionBar, "Send", width = 72, height = 28)
  chat.sendBtn.align = alRight
  chat.sendBtn.isDefault = false
  chat.stopBtn = newButton(actionBar, "Stop", width = 72, height = 28)
  chat.stopBtn.align = alRight
  chat.effortCombo = newComboBox(actionBar, style = csDropDownList, width = 118, height = 28)
  chat.effortCombo.align = alRight
  chat.effortCombo.visible = false
  chat.contextBtn = newButton(actionBar, "+ Context", width = 80, height = 28)
  chat.contextBtn.align = alLeft
  chat.modeControl = newComboBox(actionBar, style = csDropDownList, width = 84, height = 28)
  chat.modeControl.align = alLeft
  for (mode, _) in ChatModes: discard chat.modeControl.addItem(mode)
  chat.modeControl.itemIndex = ChatModes.high
  chat.modeControl.hint = modeHint()
  chat.modelCombo = newComboBox(actionBar, style = csDropDownList)
  chat.modelCombo.align = alClient
  chat.modelCombo.hint = "Model"

  chat.composer = newMemo(composerPanel)
  chat.composer.align = alClient
  chat.composer.wordWrap = true
  chat.composer.wantReturns = true
  chat.composer.wantTabs = false
  chat.composer.scrollBars = msVertical
  chat.composer.placeholder = "Ask about the open form or file, or say what to change. You approve what is sent and review every change."

  chat.mcpBar = newRow(chat.root, 32)
  chat.mcpBar.align = alBottom
  chat.mcpBar.padding = spacing(6, 2, 6, 2)
  chat.mcpBar.visible = false
  chat.endMcpBtn = newButton(chat.mcpBar, "End access", width = 88, height = 28)
  chat.endMcpBtn.align = alRight
  chat.endpoint = newEdit(chat.mcpBar)
  chat.endpoint.align = alClient
  chat.endpoint.readOnly = true

  chat.changeBar = newRow(chat.root, 32)
  chat.changeBar.align = alBottom
  chat.changeBar.padding = spacing(6, 2, 6, 2)
  chat.changeBar.visible = false
  let changeLabel = newLabel(chat.changeBar, "Last change", width = 90, height = 28)
  changeLabel.align = alLeft
  changeLabel.layout = vaCenter
  changeLabel.muted = true
  chat.undoBtn = newButton(chat.changeBar, "Undo", width = 60, height = 28)
  chat.undoBtn.align = alLeft
  chat.undoBtn.enabled = false
  chat.buildBtn = newButton(chat.changeBar, "Build", width = 60, height = 28)
  chat.buildBtn.align = alLeft
  chat.testsBtn = newButton(chat.changeBar, "Run tests", width = 80, height = 28)
  chat.testsBtn.align = alLeft
  chat.retryBtn = newButton(chat.changeBar, "Retry", width = 60, height = 28)
  chat.retryBtn.align = alLeft

  chat.offerBar = newRow(chat.root, 32)
  chat.offerBar.align = alBottom
  chat.offerBar.padding = spacing(6, 2, 6, 2)
  chat.offerBar.visible = false
  chat.editBtn = newButton(chat.offerBar, "Do it in Edit", width = 100, height = 28)
  chat.editBtn.align = alLeft
  chat.editBtn.hint = "Send the same message in Edit. You review the change before it is applied."
  chat.planBtn = newButton(chat.offerBar, "Plan it first", width = 96, height = 28)
  chat.planBtn.align = alLeft
  chat.planBtn.hint = "Send the same message in Plan and decide the steps before anything changes"
  let offerLabel = newLabel(chat.offerBar, "Ask changes nothing.", width = 160, height = 28)
  offerLabel.align = alLeft
  offerLabel.layout = vaCenter
  offerLabel.muted = true

  chat.plan = newPlanBar(chat.root)

  chat.teamBox = newPanel(chat.root)
  chat.teamBox.align = alBottom
  chat.teamBox.height = 150
  chat.teamBox.borderStyle = pbNone
  chat.teamBox.padding = spacing(6, 2, 6, 2)
  chat.teamBox.visible = false
  let teamBar = newRow(chat.teamBox, 32)
  teamBar.align = alBottom
  teamBar.padding = spacing(0, 2, 0, 2)
  proc teamButton(caption: string, width: float32, hint: string): Button =
    result = newButton(teamBar, caption, width = width, height = 28)
    result.align = alLeft
    result.hint = hint
  chat.teamBtn = teamButton("Agent ▾", 78, "Show its output, stop it or give its task to another agent")
  chat.pauseBtn = teamButton("Pause", 66, "Running replies finish, but nothing new starts")
  chat.reviewBtn = teamButton("Review", 66, "Compare and accept the combined changes")
  chat.checkBtn = teamButton("Check…", 72, "Build the combined changes in a separate Git worktree")
  chat.teamList = newListBox(chat.teamBox)
  chat.teamList.align = alClient
  chat.teamList.showClippedHints = true

  let inspector = newPanel(chat.root)
  chat.inspector = inspector
  inspector.align = alBottom
  inspector.height = 155
  inspector.visible = false
  let refs = newRow(inspector, 60)
  chat.inspectBtn = newButton(refs, "Refresh", width = 74)
  chat.inspectBtn.align = alRight
  chat.references = newMemo(refs)
  chat.references.align = alClient
  chat.references.placeholder = "One per line: @selection, @file path, @symbol name, @form path, @diagnostics"
  chat.references.wantReturns = true
  chat.preview = newMemo(inspector)
  chat.preview.align = alClient
  chat.preview.readOnly = true
  chat.preview.scrollBars = msBoth
  chat.preview.placeholder = "The exact text that will be sent appears here after Refresh."

  let setupView = newScrollBox(chat.root)
  chat.setupView = setupView
  setupView.align = alClient
  setupView.padding = spacing(10, 8, 10, 8)
  let heading = newLabel(setupView, "", width = 100, height = 28)
  chat.heading = heading
  heading.align = alTop
  heading.font = heading.font.bold
  chat.note = newLabel(setupView, "", width = 100, height = 40)
  chat.note.align = alTop
  chat.note.wordWrap = true
  let setupPanel = newPanel(setupView)
  chat.options = setupPanel
  setupPanel.align = alTop
  setupPanel.borderStyle = pbNone
  setupPanel.margins = spacing(0, 0, 0, 8)
  chat.connectLabel = newLabel(setupView, "Connect another", width = 100, height = 28)
  chat.connectLabel.align = alTop
  chat.connectLabel.font = chat.connectLabel.font.bold
  proc card(title, about: string): Panel =
    result = newPanel(setupView)
    result.align = alTop
    result.height = 58
    result.margins = spacing(0, 0, 0, 8)
    result.padding = spacing(10, 7, 10, 7)
    result.borderStyle = pbSingle
    let texts = newPanel(result)
    texts.align = alClient
    texts.borderStyle = pbNone
    let name = newLabel(texts, title, width = 100, height = 21)
    name.align = alTop
    name.font = name.font.bold
    name.ellipsisPosition = epEndEllipsis
    let detail = newLabel(texts, about, width = 100, height = 21)
    detail.align = alTop
    detail.muted = true
    detail.ellipsisPosition = epEndEllipsis
  proc place(control: Control) =
    control.align = alRight
    control.margins = spacing(6, 8, 0, 8)
  let claudeCard = card("Claude Code", "Uses your Claude plan and sign-in")
  chat.claudeBtn = newButton(claudeCard, "Connect", width = 88)
  place(chat.claudeBtn)
  let googleCard = card("Antigravity", "Uses your Google account and its plan")
  chat.googleBtn = newButton(googleCard, "Connect", width = 88)
  place(chat.googleBtn)
  when not defined(linux): googleCard.visible = false  # It needs the Linux sandbox.
  let localCard = card("Model on this computer", "Free and private, through Ollama")
  chat.localBtn = newButton(localCard, "Set up", width = 88)
  place(chat.localBtn)
  let keyCard = card("API key", "Paid by use")
  chat.addKeyBtn = newButton(keyCard, "Add key…", width = 88)
  place(chat.addKeyBtn)
  chat.keyService = newComboBox(keyCard, style = csDropDownList, width = 112)
  place(chat.keyService)
  for name in KeyServices: discard chat.keyService.addItem(name)
  chat.keyService.itemIndex = 0
  let mcpCard = card("Claude Code in a terminal", "Reads this project, answers there")
  chat.mcpBtn = newButton(mcpCard, "Copy command", width = 116)
  place(chat.mcpBtn)
  when not defined(linux): mcpCard.visible = false

  let providerRow = newRow(setupPanel, 30)
  providerRow.padding = spacing(0, 1, 0, 1)
  let providerLabel = newFieldLabel(providerRow, "Pro&vider", 64, nil)
  chat.provider = newComboBox(providerRow, style = csDropDownList)
  chat.provider.align = alClient
  for name in Providers: discard chat.provider.addItem(name)
  chat.provider.itemIndex = 0
  providerLabel.focusControl = chat.provider

  let strategyRow = newRow(setupPanel, 30)
  strategyRow.padding = spacing(0, 1, 0, 1)
  let strategyLabel = newFieldLabel(strategyRow, "&Strategy", 64, nil)
  chat.strategy = newComboBox(strategyRow, style = csDropDownList)
  chat.strategy.align = alClient
  for strategy in Strategy: discard chat.strategy.addItem($strategy)
  chat.strategy.itemIndex = 0
  chat.strategy.hint = "Auto follows your /routes and otherwise uses the selected model. " &
    "Orchestrated lets your coordinator route split larger requests."
  strategyLabel.focusControl = chat.strategy

  let cmdRow = newRow(setupPanel, 30)
  cmdRow.padding = spacing(0, 1, 0, 1)
  chat.discoverBtn = newButton(cmdRow, "Discover", width = 76, height = 28)
  chat.discoverBtn.align = alRight
  let cmdLabel = newFieldLabel(cmdRow, "&Agent", 46, nil)
  chat.command = newEdit(cmdRow)
  chat.command.align = alClient
  chat.command.placeholder = "/absolute/path/to/agent"
  cmdLabel.focusControl = chat.command

  let foundRow = newRow(setupPanel, 30)
  foundRow.padding = spacing(0, 1, 0, 1)
  chat.connectBtn = newButton(foundRow, "Co&nnect", width = 76, height = 28)
  chat.connectBtn.align = alRight
  let foundLabel = newFieldLabel(foundRow, "&Found", 46, nil)
  chat.discoveredCombo = newComboBox(foundRow, style = csDropDownList)
  chat.discoveredCombo.align = alClient
  foundLabel.focusControl = chat.discoveredCombo

  let argsRow = newRow(setupPanel, 30)
  argsRow.padding = spacing(0, 1, 0, 1)
  let argsLabel = newFieldLabel(argsRow, "Ar&gs", 46, nil)
  chat.arguments = newEdit(argsRow)
  chat.arguments.align = alClient
  chat.arguments.placeholder = """["--acp"]"""
  argsLabel.focusControl = chat.arguments
  chat.agentRows = @[cmdRow, foundRow, argsRow]

  let urlRow = newRow(setupPanel, 30)
  urlRow.padding = spacing(0, 1, 0, 1)
  chat.apiConnectBtn = newButton(urlRow, "Connect", width = 76, height = 28)
  chat.apiConnectBtn.align = alRight
  chat.keyBtn = newButton(urlRow, "Key…", width = 52, height = 28)
  chat.keyBtn.align = alRight
  chat.auth = newComboBox(urlRow, style = csDropDownList, width = 128, height = 28)
  chat.auth.align = alRight
  for source in KeySource: discard chat.auth.addItem($source)
  let urlLabel = newFieldLabel(urlRow, "En&dpoint", 64, nil)
  chat.apiUrl = newComboBox(urlRow)
  chat.apiUrl.align = alClient
  urlLabel.focusControl = chat.apiUrl

  chat.accountRow = newRow(setupPanel, 30)
  chat.accountRow.padding = spacing(0, 1, 0, 1)
  chat.accountBtn = newButton(chat.accountRow, "Connect", width = 76, height = 28)
  chat.accountBtn.align = alRight
  chat.signOutBtn = newButton(chat.accountRow, "Sign out", width = 76, height = 28)
  chat.signOutBtn.align = alRight
  chat.signOutBtn.visible = false
  chat.accountLabel = newLabel(chat.accountRow, "")
  chat.accountLabel.align = alClient
  chat.accountLabel.layout = vaCenter
  chat.accountLabel.ellipsisPosition = epEndEllipsis

  let limitRow = newRow(setupPanel, 30)
  limitRow.padding = spacing(0, 1, 0, 1)
  let priceRow = newRow(setupPanel, 30)
  priceRow.padding = spacing(0, 1, 0, 1)
  proc amount(row: Panel, caption: string, labelWidth, width: float32, value, hint: string): Edit =
    let label = newFieldLabel(row, caption, labelWidth, nil)
    result = newEdit(row, width = width, height = 28)
    result.align = alLeft
    result.text = value
    result.placeholder = hint
    label.focusControl = result
  chat.budget = amount(limitRow, "Spending limit for this session $", 212, 60, "0", "")
  chat.maxOutput = amount(limitRow, "  Longest reply", 96, 60, "16384", "")
  chat.maxOutput.hint = "In tokens"
  chat.priceIn = amount(priceRow, "Price per million tokens, sent $", 212, 60, "", "?")
  chat.priceOut = amount(priceRow, "  received $", 96, 60, "", "?")

  let usageRow = newRow(setupPanel, 30)
  usageRow.padding = spacing(0, 1, 0, 1)
  chat.limitRow = limitRow
  chat.usageRow = usageRow
  chat.usage = newLabel(usageRow, "No usage reported in this session")
  chat.usage.align = alClient
  chat.usage.layout = vaCenter
  chat.usage.muted = true
  chat.usage.ellipsisPosition = epEndEllipsis
  chat.directRows = @[urlRow, limitRow, priceRow, usageRow]
  chat.addressRows = @[urlRow, priceRow]
  proc option(caption: string): CheckBox =
    result = newCheckBox(newRow(setupPanel, 30), caption, height = 28)
    result.align = alClient
  # The state of + Context > Explore project, which belongs to the project.
  chat.readTools = option("Explore project")
  chat.readTools.parent.visible = false
  chat.acceptsPictures = option("This model accepts pictures")
  chat.acceptsPictures.hint = "Only needed when the provider does not say so itself"

  let planRow = newRow(setupPanel, 30)
  chat.planNote = newLabel(planRow, "")
  chat.planNote.align = alClient
  chat.planNote.layout = vaCenter
  chat.planNote.muted = true

  chat.transcript = newRichView(chat.root)
  chat.transcript.align = alClient
  chat.transcript.followEnd = true
  chat.transcript.maxBlocks = MaxTranscriptBlocks

  # Screen readers use the component name of a control without a label or hint.
  chat.composer.name = "Message"
  chat.references.name = "Attached references"
  chat.preview.name = "Text that will be sent"
  chat.transcript.name = "Conversation"
  chat.endpoint.name = "Local access address"
  chat.teamList.name = "Agents"
  chat.keyService.name = "Service"
  chat.auth.name = "Key source"
  chat.effortCombo.name = "Effort"
  for inner in chat.apiUrl.children: inner.name = "Endpoint"
  chat.claudeBtn.hint = "Connect to Claude Code"
  chat.googleBtn.hint = "Connect to Antigravity"
  chat.connectBtn.hint = "Connect to this agent"
  chat.apiConnectBtn.hint = "Connect to this endpoint"
  chat.accountBtn.hint = "Connect this account"

  # The composer comes before its buttons. The other controls follow their creation
  # order, all with a tab order of 0.
  chat.composer.tabOrder = -1

  # Events.
  chat.discoverBtn.onClick = proc(sender: Control) =
    discard chat.discover()
  chat.discoveredCombo.onSelect = proc(sender: Control) =
    if not chat.updatingConfig and chat.discoveredCombo.selectedValue.len > 0:
      chat.command.text = chat.discoveredCombo.selectedValue
  chat.command.onChange = proc(sender: Control) =
    chat.setConfig(AcpConfig())
  chat.arguments.onChange = proc(sender: Control) = chat.setConfig(AcpConfig())
  chat.connectBtn.onClick = proc(sender: Control) =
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
      chat.requestRefresh()
  chat.sendBtn.onClick = proc(sender: Control) =
    # Disconnected, the button reads Connect. The draft stays in the composer.
    if not chat.ready() and chat.onSettings != nil: chat.onSettings()
    else: chat.submitPrompt()
  chat.stopBtn.onClick = proc(sender: Control) =
    chat.requestStop()
  chat.clearBtn.onClick = proc(sender: Control) =
    if chat.busy or (chat.mayClear != nil and not chat.mayClear()) or chat.busy: return
    chat.composer.text = ""
    chat.references.text = ""
    chat.inspected = ""
    chat.preview.text = ""
    chat.clearTranscript()
  chat.settingsBtn.onClick = proc(sender: Control) =
    if chat.onSettings != nil: chat.onSettings()
  proc connect(provider: int) =
    if chat.provider.itemIndex != provider:
      chat.provider.itemIndex = provider
      chat.selectProvider()
    chat.requestRefresh()
  chat.claudeBtn.onClick = proc(sender: Control) = connect(ClaudeProvider)
  chat.googleBtn.onClick = proc(sender: Control) = connect(GoogleProvider)
  chat.accountBtn.onClick = proc(sender: Control) = chat.requestRefresh()
  chat.localBtn.onClick = proc(sender: Control) =
    chat.chooseService("")
    chat.requestRefresh()
  chat.editBtn.onClick = proc(sender: Control) = chat.takeOffer("Edit")
  chat.planBtn.onClick = proc(sender: Control) = chat.takeOffer("Plan")
  chat.modeControl.onSelect = proc(sender: Control) = chat.updateView()
  chat.plan.grill.onChange = proc(sender: Control) = chat.updateView()
  viewBtn.onClick = proc(sender: Control) =
    # A copy, because the list can change while a picture is on show.
    let pictures = chat.pictures
    for picture in pictures: discard showPicture(picture, attach = false)
    if pictures.len == 0 or chat.references.text.len > 0: inspector.visible = not inspector.visible
    chat.updateView()
  chat.contextBar.onResize = proc(sender: Control) = chat.showContext()
  chat.moreBtn.onClick = proc(sender: Control) =
    let pictures = chat.pictures
    for i in int(sender.tag)..<pictures.len: discard showPicture(pictures[i], attach = false)
    if chat.references.text.len > 0: inspector.visible = true
    chat.updateView()
  chat.references.onChange = proc(sender: Control) =
    chat.preview.text = ""
    chat.inspected = ""
    chat.showContext()
  chat.contextMenu = newPopupMenu()
  proc contextItem(caption, what: string) =
    discard chat.contextMenu.addItem(caption, proc(item: MenuItem) =
      if chat.onAttach != nil: chat.onAttach(what))
  chat.exploreItem = chat.contextMenu.addItem("Explore project", proc(item: MenuItem) =
    chat.setReads(not chat.readTools.checked))
  contextItem("Selected code", "@selection")
  contextItem("Open unit", "@file")
  contextItem("Form and code", "design")
  contextItem("Open form (read only)", "@form")
  contextItem("Problems", "@diagnostics")
  discard chat.contextMenu.addSeparator()
  contextItem("Picture file…", "picture file")
  contextItem("Picture from the clipboard", "picture clipboard")
  contextItem("Picture of this form", "picture form")
  discard chat.contextMenu.addSeparator()
  discard chat.contextMenu.addItem("Type a reference…", proc(item: MenuItem) =
    inspector.visible = true
    chat.updateView()
    chat.references.setFocus())
  chat.contextBtn.onClick = proc(sender: Control) =
    chat.exploreItem.enabled = not chat.busy and chat.canExplore()
    chat.exploreItem.checked = chat.readTools.checked
    chat.contextMenu.popupAt(chat.contextBtn, selectFirst = true)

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
