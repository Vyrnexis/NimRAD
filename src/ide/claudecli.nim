## The user's own Claude Code, spoken to over its documented stream-json mode.
##
## NimRAD starts the unmodified program with its tools, settings and MCP servers
## off. Sign-in belongs to Claude Code, and NimRAD never sees a credential.
## Everything here is text in, text out. `acpjob` owns the process.

when defined(nimradNoAi):
  {.error: "AI-free builds must not import claudecli".}

import std/[json, math, strutils, times]
import ./apiprotocol

type
  ClaudeStream* = object
    ## One process and at most one prompt.
    billing*, version*, session*, error*, notice*: string
    models*: seq[ApiModel]
    usage*: ApiUsage
    cost*: float       ## Claude Code's own estimate.
    limits*: seq[PlanLimit]
    sent*, done*: bool
    finished*: bool    ## Only the usage of the plan can still arrive.
    task: AgentTask
    streamed: bool

const
  SignedOut* = "Claude Code is not signed in. Run \"claude auth login\" in a terminal, then connect again."

func safeId(id: string): bool =
  ## Model names and session IDs become arguments of a child process.
  result = id.len in 1..128 and id[0] in Letters + Digits and
    id.allCharsInSet(Letters + Digits + {'-', '_', '.', ':', '/', '@', '[', ']'})

func claudeArgs*(task: AgentTask): seq[string] =
  ## Raises ValueError for a model, effort or session that is not a plain name.
  result = @["-p", "--input-format=stream-json", "--output-format=stream-json", "--verbose",
    "--include-partial-messages", "--tools=", "--disallowedTools=mcp__*", "--strict-mcp-config",
    "--restricted", "--safe-mode", "--disable-slash-commands", "--permission-prompts=none",
    "--name=NimRAD chat",  # Otherwise a second request can go out to invent a title.
    "--system-prompt=" & AgentPrompt]
  for (name, value) in [("--model=", task.model), ("--effort=", task.effort),
                        ("--resume=", task.session)]:
    if value.len == 0: continue
    if not safeId(value): raise newException(ValueError, "Unsupported model or session name")
    result.add(name & value)
  if task.limit > 0: result.add("--max-budget-usd=" & formatFloat(task.limit, ffDecimal, 4))

func initClaude*(task: AgentTask): ClaudeStream =
  result = ClaudeStream(task: task, session: task.session)

func greeting*(): string =
  ## Asks for the account and models. Claude Code answers without a model request.
  result = """{"type":"control_request","request_id":"nimrad","request":{"subtype":"initialize"}}""" & "\n"

func billingOf(account: JsonNode): string =
  ## Empty when nobody is signed in.
  let plan = account{"subscriptionType"}.getStr()
  let key = account{"apiKeySource"}.getStr()
  let provider = account{"apiProvider"}.getStr()
  let token = account{"tokenSource"}.getStr()
  result = if key.len > 0 and key != "none": "Claude Code with the API key from " & key
           elif provider.len > 0 and provider != "firstParty": "Claude Code through " & provider
           elif plan.len > 0: "your " & plan & " plan"
           elif token.len > 0 and token != "none": "Claude Code signed in with " & token
           else: ""

func usesPlan*(billing: string): bool =
  ## Plans have their own limits. Everything else is billed by use.
  result = billing.startsWith("your ")

func parseModels(items: JsonNode): seq[ApiModel] =
  result = @[]
  if items == nil or items.kind != JArray: return
  for item in items:
    let id = item{"value"}.getStr()
    if not safeId(id) or result.len >= 100: continue
    let name = item{"displayName"}.getStr()
    var model = ApiModel(id: id, name: if name.len > 0: name else: id, priceIn: -1, priceOut: -1,
                         vision: viYes)   # Every model that Claude Code offers reads pictures.
    let efforts = item{"supportedEffortLevels"}
    if efforts != nil and efforts.kind == JArray:
      for effort in efforts:
        if safeId(effort.getStr()): model.efforts.add(effort.getStr())
    result.add(model)

proc limitNotice(info: JsonNode): string =
  result = ""
  let status = info{"status"}.getStr()
  if status notin ["allowed_warning", "rejected"]: return
  let used = info{"utilization"}.getFloat(-1)
  result = if status == "rejected": "Plan limit reached"
           elif used in 0.0..1.0: "Plan limit " & $int(round(used * 100)) & "% used"
           else: "Close to the plan limit"
  let reset = info{"resetsAt"}.getBiggestInt()
  if reset in 1'i64..99_999_999_999'i64:
    result.add(", resets " & fromUnix(reset).local().format("d MMM HH:mm"))

const UsageRequest = """{"type":"control_request","request_id":"nimrad-usage","request":{"subtype":"get_usage"}}""" & "\n"

proc parseLimits(limits: JsonNode): seq[PlanLimit] =
  ## Claude Code calls this request experimental, so anything unknown is left out.
  result = @[]
  if limits == nil or limits.kind != JObject: return
  for (key, name) in [("five_hour", "5 h"), ("seven_day", "Week"), ("seven_day_opus", "Week Opus"),
                      ("seven_day_sonnet", "Week Sonnet")]:
    let used = limits{key}{"utilization"}.getFloat(-1)
    if used notin 0.0..1000.0: continue
    var limit = PlanLimit(name: name, used: int(round(used)))
    let reset = limits{key}{"resets_at"}.getStr()
    if reset.len > 19 and (reset.endsWith("Z") or reset.endsWith("+00:00")):
      try: limit.resets = parse(reset[0..<19], "yyyy-MM-dd'T'HH:mm:ss", utc()).toTime().toUnix()
      except ValueError: discard
    result.add(limit)

func finish(s: var ClaudeStream): string =
  ## Everything that was asked for is here. Returns the question about the plan, if any.
  result = ""
  if s.task.usage and usesPlan(s.billing):
    s.finished = true
    result = UsageRequest
  else: s.done = true

func failureText(node: JsonNode): string =
  result = node{"result"}.getStr()
  let errors = node{"errors"}
  if result.len == 0 and errors != nil and errors.kind == JArray and errors.len > 0:
    result = errors[0].getStr()
  if result.len == 0: result = "Claude Code could not finish the reply"
  if node{"api_error"}.getStr() == "no_credential": result = SignedOut

proc greeted(s: var ClaudeStream, response: JsonNode): string =
  ## The account is known here and nothing has been sent yet.
  result = ""
  let info = response{"response"}
  if response{"subtype"}.getStr() != "success" or info == nil:
    s.error = "Claude Code refused to start"
    s.done = true
    return
  s.version = info{"claude_code_version"}.getStr()
  s.billing = billingOf(info{"account"})
  if s.billing.len == 0:
    s.error = SignedOut
    s.done = true
  elif s.task.prompt.len == 0:
    s.models = parseModels(info{"models"})
    result = s.finish()
  elif s.billing != s.task.billing:
    s.error = "Claude Code now uses another account. Nothing was sent. Connect again in Settings."
    s.done = true
  else:
    s.sent = true
    result = $(%*{"type": "user", "message": {"role": "user", "content": claudeContent(s.task.prompt, s.task.pictures)},
      "parent_tool_use_id": nil, "session_id": ""}) & "\n"

proc receive*(s: var ClaudeStream, line: string, chunk: var string): string =
  ## Consume one line. Returns what to write next, and adds reply text to `chunk`.
  ## Raises on malformed JSON.
  result = ""
  if s.done or line.strip().len == 0: return
  let node = parseJson(line)
  case node{"type"}.getStr()
  of "control_response":
    let id = node{"response"}{"request_id"}.getStr()
    if s.finished:
      if id == "nimrad-usage":
        s.limits = parseLimits(node{"response"}{"response"}{"rate_limits"})
        s.done = true
    elif not s.sent and id == "nimrad": result = s.greeted(node{"response"})
  of "control_request":
    # Permission or hook questions. Nothing here may be granted.
    result = $(%*{"type": "control_response", "response": {"subtype": "error",
      "request_id": node{"request_id"}.getStr(), "error": "Not available in NimRAD"}}) & "\n"
  of "system":
    if node{"subtype"}.getStr() == "init" and s.sent:
      let tools = node{"tools"}
      if tools == nil or tools.kind != JArray or tools.len > 0:
        s.error = "Claude Code kept tools that NimRAD turned off. Update Claude Code and try again."
        s.done = true
  of "stream_event":
    let event = node{"event"}
    if s.sent and event{"type"}.getStr() == "content_block_delta" and
        event{"delta"}{"type"}.getStr() == "text_delta":
      chunk.add(event{"delta"}{"text"}.getStr())
      s.streamed = true
  of "rate_limit_event": s.notice = limitNotice(node{"rate_limit_info"})
  of "result":
    if not s.sent or s.finished: return
    let session = node{"session_id"}.getStr()
    if safeId(session): s.session = session
    let usage = node{"usage"}
    let input = usage{"input_tokens"}.getInt() + usage{"cache_read_input_tokens"}.getInt() +
      usage{"cache_creation_input_tokens"}.getInt()
    let output = usage{"output_tokens"}.getInt()
    if input >= 0 and output >= 0 and input + output > 0:
      s.usage = ApiUsage(measured: true, input: input, output: output)
    s.cost = max(node{"total_cost_usd"}.getFloat(), 0)
    if node{"is_error"}.getBool() or node{"subtype"}.getStr() != "success":
      s.error = failureText(node)
    elif not s.streamed: chunk.add(node{"result"}.getStr())
    # A question that goes on after a read asks at its end.
    if "NIMRAD_READ" in node{"result"}.getStr(): s.done = true
    else: result = s.finish()
  else: discard
