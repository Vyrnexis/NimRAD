## Direct provider policy on the UI thread. Destination, billing source, spending
## and read tools are fixed by one approval and never fall back to another provider.
import std/[json, os, strutils]
import nimvcl
import ./[acpjob, aibackend, aicontext, aihttp, aipanel, aipaths, apiprotocol, claudecli,
          ideform, proctree]

const
  MaxTurns = 8
  MaxTools = 24
  MaxConversation = 512 * 1024
  FormatNames: array[ApiKind, string] = ["OpenAI-compatible", "Anthropic", "Gemini"]

type DirectRun* = ref object
  plan*: DirectLaunch
  effort: string
  maxOutput: int
  priceIn, priceOut, budget: float
  remote*: bool         ## Leaves this computer, as far as NimRAD can tell.
  messages, tools: JsonNode
  turns, used: int
  connectNext*: bool    ## Read the models once the key is stored.
  worst: int64          # Reservation of the current turn, negative when unpriced.
  turn: ApiTurn         # Tool requests still being answered.
  results: seq[string]

proc need(ok: bool, reason: string) =
  if not ok: raise newException(ValueError, reason)

proc planClaude(ide: IdeForm, chat: ChatPanel, payload, model, effort: string): DirectRun =
  ## The program is only looked up here. It starts after the approval.
  let program = findLaunchExe("claude")
  need(program.len > 0, "Claude Code is not installed. Get it from claude.com/claude-code, " &
    "sign in there, then connect again.")
  result = DirectRun(remote: true, plan: DirectLaunch(task: dtModels, program: program,
    folder: ide.settingsFile.parentDir() / "claude"))
  if payload.len == 0: return
  need(chat.account.len > 0 and chat.apiModel(model).id.len > 0,
    "Connect to Claude Code in Settings, then choose a model")
  result.plan.task = dtChat
  result.plan.model = model
  result.effort = effort
  result.budget = parseAmount(chat.budget.text)
  need(result.budget >= 0, "Budget must be a dollar amount")
  result.plan.claude = ClaudeTask(prompt: payload, model: model, effort: effort,
    session: chat.session, billing: chat.account)
  if not usesPlan(chat.account):
    # Claude Code stops itself at the rest of the limit.
    let left = result.budget - float(ide.aiLedger.spent) / 1e6
    need(left >= 0.01, "This account is billed by use. Set a spending limit in Settings first")
    result.plan.claude.limit = left

proc planDirect*(ide: IdeForm, chat: ChatPanel, payload, model, effort: string,
                 allowTools: bool): DirectRun =
  ## An empty payload only lists models. Raises ValueError with a message to show.
  if chat.claudeMode(): return ide.planClaude(chat, payload, model, effort)
  let parsed = parseEndpoint(chat.apiUrl.text)
  need(parsed.ok, parsed.error)
  let endpoint = parsed.value
  result = DirectRun(plan: DirectLaunch(task: dtModels, kind: chat.apiKind(),
    endpoint: endpoint, source: KeySource(max(chat.auth.itemIndex, 0))))
  need(endpoint.local or result.plan.source != ksNone, "Choose a key source for this endpoint")
  need(result.plan.source != ksEnvironment or endpoint.envKey().len > 0,
    "No environment key is defined for this endpoint")
  if payload.len == 0: return
  let info = chat.apiModel(model)
  need(info.id.len > 0, "Connect to this provider in Settings, then choose a model")
  let limit = chat.maxOutput.text.strip()
  need(limit.len in 1..6 and limit.allCharsInSet(Digits) and parseInt(limit) >= 256,
    "Maximum output must be 256 to 999999 tokens")
  result.plan.task = dtChat
  result.plan.model = model
  result.effort = effort
  result.maxOutput = if info.maxOutput > 0: min(parseInt(limit), info.maxOutput)
                     else: parseInt(limit)
  result.remote = not endpoint.local or info.forwarded
  result.budget = parseAmount(chat.budget.text)
  need(result.budget >= 0, "Budget must be a dollar amount")
  let prices = [chat.priceIn.text.strip(), chat.priceOut.text.strip()]
  result.priceIn = parseAmount(prices[0])
  result.priceOut = parseAmount(prices[1])
  for i, price in prices:
    need(price.len == 0 or [result.priceIn, result.priceOut][i] >= 0,
      "Prices must be dollars per million tokens")
  result.messages = firstMessage(result.plan.kind, payload)
  if allowTools and chat.readTools.checked: result.tools = toolDefinitions()
  result.plan.body = buildBody(result.plan.kind, endpoint, model, effort, result.maxOutput,
    result.messages, result.tools)

func agent*(run: DirectRun): bool =
  ## The user's Claude Code answers, not an address.
  result = run != nil and run.plan.program.len > 0

func destination*(run: DirectRun): string =
  result = if run.agent(): "Claude Code" else: run.plan.endpoint.origin

func turnCost(run: DirectRun): int64 =
  result = if run.agent(): int64(run.plan.claude.limit * 1e6)
           elif not run.remote: 0'i64
           elif priced(run.priceIn, run.priceOut):
             worstCost(run.priceIn, run.priceOut, run.plan.body.len, run.maxOutput)
           else: -1'i64

func billing*(run: DirectRun): string =
  if run.agent(): return run.plan.claude.billing
  let endpoint = run.plan.endpoint
  let key = case run.plan.source
    of ksNone: "no key"
    of ksEnvironment: endpoint.envKey()
    of ksStore: "stored key"
  result = endpoint.origin & " · " & key
  if endpoint.local and run.remote: result.add(" · cloud account of the local server")
  elif endpoint.local: result.add(" · local")

func metered(run: DirectRun): bool =
  ## A plan has its own limits, so its requests never count as dollars.
  result = run.remote and not usesPlan(run.billing())

proc checkBudget*(ide: IdeForm, run: DirectRun) =
  # `planClaude` has already fitted the request into the rest of the budget.
  let reason = if run.remote and not run.agent(): ide.aiLedger.refuse(run.budget, run.turnCost()) else: ""
  need(reason.len == 0, reason)

proc describeClaude(ide: IdeForm, run: DirectRun, action, grant: string, earlier: int): string =
  let d = run.plan
  let more = "\nProgram " & d.program & "\nIt runs in an empty folder with its tools, settings, " &
    "hooks and MCP servers off, so it cannot open files or run commands. It also tells the " &
    "model the date, your system and that folder's path. NimRAD never sees your sign-in."
  if d.task == dtModels:
    return "Start Claude Code to read your account type and models?\n" &
      "No prompt or project content is sent. It uses the sign-in you already have.\n" & more
  let grants = grant.split('\n', 1)
  result = action & " to Claude Code?\n" & grants[0] &
    "\nREMOTE. Data already sent cannot be recalled. The provider can retain it.\n" &
    "Billing " & run.billing() & "\n"
  if ide.aiLedger.billing.len > 0 and ide.aiLedger.billing != run.billing():
    result.add("BILLING SOURCE CHANGES from " & ide.aiLedger.billing & "\n")
  result.add(if usesPlan(run.billing()): "Counts toward your plan's limits. Past them, Claude can " &
      "charge usage credits if you turned those on.\n"
    else: "Claude Code stops near " & dollars(int64(d.claude.limit * 1e6)) &
      ", the rest of the session budget.\n")
  if d.claude.session.len > 0:
    result.add("Continues this conversation, so Claude also has the " & $earlier & " earlier message" &
      (if earlier == 1: "" else: "s") & ".\n")
  result.add("Model " & d.model & "\n" & more & "\nClaude Code keeps the conversation in its own " &
    "folder on this computer.\n" & (if grants.len > 1: grants[1].strip() & "\n" else: "") &
    "Effort " & (if run.effort.len > 0: run.effort else: "default") &
    "\nNo automatic retries or provider fallback by NimRAD.")

proc describe*(ide: IdeForm, run: DirectRun, action, grant: string): string =
  ## Everything the approval covers. The caller compares it again after the dialog.
  if run.agent(): return ide.describeClaude(run, action, grant, ide.chat.sessionTurns)
  let d = run.plan
  let origin = d.endpoint.origin
  result = action & (if d.endpoint.local: " to the local server at " else: " to ") & origin & "?\n"
  let grants = grant.split('\n', 1)
  if d.task == dtChat: result.add(grants[0] & "\n")
  if d.endpoint.local and run.remote:
    result.add("REMOTE. The local server forwards this model to a cloud service.\n")
  elif d.endpoint.local:
    result.add("LOCAL. NimRAD contacts only this computer and cannot verify whether the " &
      "server forwards requests.\n")
  else: result.add("REMOTE. Data already sent cannot be recalled. The provider can retain it.\n")
  # A blank line starts the part that the dialog shows on request.
  let more = "\n" & (if d.task == dtChat and grants.len > 1: grants[1].strip() & "\n" else: "") &
    "Endpoint " & d.endpoint.base & " · " & FormatNames[d.kind] & "\n"
  result.add("Billing " & run.billing() & "\n")
  if d.task == dtModels:
    result.add(more)
    return
  if ide.aiLedger.billing.len > 0 and ide.aiLedger.billing != run.billing():
    result.add("BILLING SOURCE CHANGES from " & ide.aiLedger.billing & "\n")
  let worst = run.turnCost()
  let left = dollars(max(int64(run.budget * 1e6) - ide.aiLedger.spent, 0))
  if not run.remote: result.add("No charge known to NimRAD.\n")
  elif worst < 0:
    result.add("COST UNKNOWN. No price is available, so the budget cannot limit this request.\n")
  else:
    result.add("Estimated maximum " & dollars(worst) & " per turn at " & chatPrice(run.priceIn) &
      " in and " & chatPrice(run.priceOut) & " out per million tokens. " & left &
      " of the session budget remains.\n")
  if run.tools != nil:
    result.add("Read tools allowed. The model can request more project files, unsaved code, " &
      "forms and diagnostics without another prompt, up to " & $MaxTools & " reads in " &
      $MaxTurns & " turns.\n")
  result.add("Model " & d.model & "\n" & more & (if run.tools == nil: "No tools.\n" else: "") &
    "Effort " & (if run.effort.len > 0: run.effort
    else: "provider default") & " · Output limit " & $run.maxOutput & " tokens\n" &
    "No automatic retries or provider fallback.")

proc beginTurn*(ide: IdeForm, id: RequestId, run: DirectRun, check: ReplyCheck): AcpJob =
  ## Reserve the maximum before anything is sent.
  result = nil
  if run.agent():
    # Empty and private, so there is nothing for the program to pick up.
    createDir(run.plan.folder)
  if run.plan.task != dtChat: return startDirect(id, run.plan)
  ide.checkBudget(run)
  run.worst = run.turnCost()
  if run.metered(): ide.aiLedger.reserve(run.worst)
  try:
    result = startDirect(id, run.plan, check)
    inc run.turns
    ide.aiLedger.billing = run.billing()
  except ResourceExhaustedError:
    if run.metered(): ide.aiLedger.settle(run.worst, 0, ApiUsage(), unbilled = true)
    raise

proc settleTurn*(ide: IdeForm, chat: ChatPanel, run: DirectRun, reply: AcpReply): string =
  ## Record reported usage. Missing usage keeps the reservation.
  result = ""
  if run.plan.task != dtChat: return
  let usage = reply.turn.usage
  if run.metered():
    ide.aiLedger.settle(run.worst, if run.agent(): int64(reply.agent.cost * 1e6)
      else: cost(max(run.priceIn, 0), max(run.priceOut, 0), usage.input, usage.output),
      usage, reply.unbilled)
  elif usage.measured:
    ide.aiLedger.input += int64(usage.input)
    ide.aiLedger.output += int64(usage.output)
  chat.usage.caption = ide.aiLedger.summary()
  result = if usage.measured: $usage.input & " in, " & $usage.output & " out"
           elif reply.unbilled: "not billed"
           else: "usage unavailable"
  if run.agent():
    if reply.event.text.startsWith("No conversation found"): chat.keepSession("")
    elif reply.event.kind == aeCompleted: chat.keepSession(reply.agent.session)
    if reply.agent.notice.len > 0: result.add(" · " & reply.agent.notice)

func answering*(run: DirectRun): bool =
  result = run != nil and run.turn.calls.len > 0

proc queueTools*(run: DirectRun, turn: ApiTurn) =
  need(run.tools != nil, "The model requested a tool that was not offered")
  need(run.turns < MaxTurns and run.used + turn.calls.len <= MaxTools, "Read tool limit reached")
  run.turn = turn
  run.results = @[]

proc answerTool*(ide: IdeForm, chat: ChatPanel, run: DirectRun): bool =
  ## Run one read per UI tick. True when the next turn is ready to start.
  let call = run.turn.calls[run.results.len]
  let args = parseJson(call.args)
  let text = ide.callTool(call.name, args)
  inc run.used
  run.results.add(text)
  var label = ""
  for c in redactContext(call.name & " " & $args):
    if c >= ' ' and c != '`' and label.len < 160: label.add(c)
  chat.appendMessage("Tool", "`" & label & "` · " & (if text.len > 0:
    $text.len & " bytes to " & run.plan.endpoint.origin else: "denied or unavailable"))
  result = run.results.len == run.turn.calls.len
  if not result: return
  let d = addr run.plan
  addResults(d.kind, run.messages, run.turn, run.results)
  run.turn = ApiTurn()
  d.body = buildBody(d.kind, d.endpoint, d.model, run.effort, run.maxOutput, run.messages, run.tools)
  need(d.body.len <= MaxConversation, "Tool results exceeded 512 KiB")

proc planKey*(chat: ChatPanel, key: string): DirectRun =
  let parsed = parseEndpoint(chat.apiUrl.text)
  need(parsed.ok, parsed.error)
  need(key.len == 0 or validKey(key), "The key contains unsupported characters")
  result = DirectRun(plan: DirectLaunch(task: dtStoreKey, kind: chat.apiKind(),
    endpoint: parsed.value, source: ksStore, newKey: key))
