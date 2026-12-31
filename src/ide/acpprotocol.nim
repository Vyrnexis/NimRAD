## Pure Agent Client Protocol (ACP) v1 JSONL state machine.
## No process handling, I/O, timers or UI; callers pass single JSONL lines in
## and write any returned non-empty JSONL line (without newline) to the agent.

when defined(nimradNoAi):
  {.error: "AI-free builds must not import acpprotocol".}

import std/[json, strutils]
from std/unicode import validateUtf8
from ./apiprotocol import Picture, reportedUsage

const
  AcpProtocolVersion = 1
  DeniedToolCode = -32601
  AuthRequired = -32000
  UnknownSession = -32002
  DeniedToolMessage = "Denied: tool disabled"

type
  AcpChoice* = object
    id*, name*: string

  AcpConfig* = object
    models*, efforts*: seq[AcpChoice]
    model*, effort*: string
    images*: bool           ## The agent says that it accepts pictures.
    variants*: seq[string]  ## Model and effort joined by "-", when the agent lists them.

  AcpStep = enum
    asIdle, asInit, asSignIn, asSignOut, asNewSession, asSetModel, asSetEffort, asPrompt, asDone

  AcpOptions* = object
    ## Everything a signed-in agent needs beyond the offline sandbox.
    cwd*, session*: string  ## An empty `session` starts a new conversation.
    signIn*: bool           ## Offer Google's sign-in when the agent asks for one.
    signOut*: bool          ## Only forget the sign-in.
    pictures*: seq[Picture]
    onlyTool*: string       ## End the run when any other tool is used.

  AcpProtocol* = object
    config*: AcpConfig
    done*: bool
    started*: bool    ## The agent answered at all.
    prompted*: bool   ## The prompt left NimRAD.
    signedOut*: bool
    input*, output*: int
    options: AcpOptions
    error*: string
    step: AcpStep
    nextId: int
    pendingId: int
    sessionId: string
    modelConfigId: string
    effortConfigId: string
    prompt: string
    wantModel: string
    wantEffort: string

func getString(node: JsonNode, key: string): string =
  result = ""
  if node != nil and node.kind == JObject and node.hasKey(key):
    let val = node[key]
    if val.kind == JString:
      result = val.getStr()

func hasChoice(choices: seq[AcpChoice], id: string): bool =
  result = false
  for choice in choices:
    if choice.id == id:
      return true

func fail(p: var AcpProtocol, message: string): string =
  p.error = message
  p.done = true
  p.step = asDone
  result = ""

func nextRequest(p: var AcpProtocol, step: AcpStep, meth: string,
    params: JsonNode): string =
  inc p.nextId
  p.pendingId = p.nextId
  p.step = step
  let msg = %*{
    "jsonrpc": "2.0",
    "id": p.pendingId,
    "method": meth,
    "params": params
  }
  result = $msg

func makeResult(id: JsonNode, payload: JsonNode): string =
  let msg = %*{
    "jsonrpc": "2.0",
    "id": id,
    "result": payload
  }
  result = $msg

func makeError(id: JsonNode, code: int, message: string): string =
  let msg = %*{
    "jsonrpc": "2.0",
    "id": id,
    "error": {
      "code": code,
      "message": message
    }
  }
  result = $msg

func appendChoice(choices: var seq[AcpChoice], item: JsonNode) =
  if item.kind != JObject:
    return
  let id = item.getString("value")
  if id.len == 0:
    return
  let rawName = item.getString("name")
  let name = if rawName.len > 0: rawName else: id
  choices.add(AcpChoice(id: id, name: name))

func parseSelectChoices(optionsNode: JsonNode): seq[AcpChoice] =
  result = @[]
  if optionsNode == nil or optionsNode.kind != JArray:
    return
  for entry in optionsNode.items:
    if entry.kind == JObject:
      if entry.hasKey("options") and entry["options"].kind == JArray:
        for nested in entry["options"].items:
          result.appendChoice(nested)
      else:
        result.appendChoice(entry)

proc parseConfigOptions(arr: JsonNode, cfg: var AcpConfig,
    modelConfigId, effortConfigId: var string, err: var string): bool =
  result = false
  err = ""
  if arr == nil or arr.kind != JArray:
    err = "Invalid ACP configOptions"
    return
  var parsed = AcpConfig(images: cfg.images)
  var nextModelId = ""
  var nextEffortId = ""
  for opt in arr.items:
    if opt.kind != JObject:
      continue
    let optType = opt.getString("type")
    if optType != "select":
      continue
    let optId = opt.getString("id")
    if optId.len == 0:
      continue
    let category = opt.getString("category")
    if category == "model" or category == "thought_level":
      let choices = parseSelectChoices(if opt.hasKey("options"): opt["options"] else: nil)
      let current = opt.getString("currentValue")
      if current.len == 0 or not choices.hasChoice(current):
        err = "ACP agent advertised invalid currentValue for " & category
        return
      if category == "model":
        if nextModelId.len > 0:
          err = "Duplicate ACP model configOption"
          return
        nextModelId = optId
        parsed.models = choices
        parsed.model = current
      else:
        if nextEffortId.len > 0:
          err = "Duplicate ACP thought_level configOption"
          return
        nextEffortId = optId
        parsed.efforts = choices
        parsed.effort = current
  cfg = parsed
  modelConfigId = nextModelId
  effortConfigId = nextEffortId
  result = true

func applyConfigOptions(p: var AcpProtocol, arr: JsonNode): bool =
  var err = ""
  result = parseConfigOptions(arr, p.config, p.modelConfigId, p.effortConfigId, err)
  if not result:
    discard p.fail(err)

func sendSetConfig(p: var AcpProtocol, step: AcpStep, configId, value: string): string =
  let params = %*{
    "sessionId": p.sessionId,
    "configId": configId,
    "value": value
  }
  result = p.nextRequest(step, "session/set_config_option", params)

func openSession(p: var AcpProtocol): string =
  let params = %*{"cwd": p.options.cwd, "mcpServers": newJArray()}
  if p.options.session.len == 0: return p.nextRequest(asNewSession, "session/new", params)
  params["sessionId"] = %p.options.session
  result = p.nextRequest(asNewSession, "session/resume", params)

func sendPromptOrFinish(p: var AcpProtocol): string =
  if p.prompt.len == 0:
    p.done = true
    p.step = asDone
    return ""
  if p.options.pictures.len > 0 and not p.config.images:
    return p.fail("This agent does not accept pictures. Nothing was sent.")
  let params = %*{
    "sessionId": p.sessionId,
    "prompt": [
      {"type": "text", "text": p.prompt}
    ]
  }
  for item in p.options.pictures:
    params["prompt"].add(%*{"type": "image", "mimeType": item.media, "data": item.data})
  p.prompted = true
  result = p.nextRequest(asPrompt, "session/prompt", params)

func advanceAfterModel(p: var AcpProtocol): string =
  if p.wantEffort.len > 0:
    if p.effortConfigId.len == 0 or not p.config.efforts.hasChoice(p.wantEffort):
      return p.fail("Invalid effort selection: " & p.wantEffort)
    if p.wantEffort != p.config.effort:
      return p.sendSetConfig(asSetEffort, p.effortConfigId, p.wantEffort)
  result = p.sendPromptOrFinish()

func denyPermission(id: JsonNode, params: JsonNode): string =
  var rejectId = ""
  if params != nil and params.kind == JObject and params.hasKey("options"):
    let opts = params["options"]
    if opts.kind == JArray:
      block findReject:
        for opt in opts.items:
          if opt.kind == JObject and opt.getString("kind") == "reject_once":
            let optId = opt.getString("optionId")
            if optId.len > 0:
              rejectId = optId
              break findReject
  let outcome =
    if rejectId.len > 0:
      %*{"outcome": "selected", "optionId": rejectId}
    else:
      %*{"outcome": "cancelled"}
  result = makeResult(id, %*{"outcome": outcome})

proc beginAcp*(p: var AcpProtocol, prompt, model, effort: string,
    options = AcpOptions(cwd: "/")): string =
  ## Reset `p` and return the `initialize` JSON-RPC line without a trailing
  ## newline. An empty `prompt` runs discovery (and any requested model/effort
  ## selection) without sending `session/prompt`.
  p = AcpProtocol(prompt: prompt, wantModel: model, wantEffort: effort, options: options)
  let params = %*{
    "protocolVersion": AcpProtocolVersion,
    "clientCapabilities": {
      "fs": {
        "readTextFile": false,
        "writeTextFile": false
      },
      "terminal": false
    }
  }
  result = p.nextRequest(asInit, "initialize", params)

proc handleNotification(p: var AcpProtocol, meth: string, params: JsonNode,
    chunk: var string) =
  if meth != "session/update" or params == nil or params.kind != JObject:
    return
  let sid = params.getString("sessionId")
  if p.sessionId.len == 0 or sid != p.sessionId:
    return
  if not params.hasKey("update"):
    return
  let update = params["update"]
  if update.kind != JObject:
    return
  let kind = update.getString("sessionUpdate")
  if kind == "agent_message_chunk":
    if p.step != asPrompt:
      return
    if update.hasKey("content"):
      let content = update["content"]
      if content.kind == JObject and content.getString("type") == "text":
        chunk = content.getString("text")
  elif kind == "tool_call":
    if p.options.onlyTool.len > 0 and update.getString("name") != p.options.onlyTool:
      discard p.fail("The agent tried to use a tool, so NimRAD ended the reply")
  elif kind == "config_option_update":
    if update.hasKey("configOptions"):
      discard p.applyConfigOptions(update["configOptions"])

proc handleResponse(p: var AcpProtocol, msg: JsonNode): string =
  if not msg.hasKey("id"):
    return p.fail("ACP response missing id")
  let idNode = msg["id"]
  if idNode.kind != JInt or idNode.getBiggestInt() != int64(p.pendingId):
    return ""
  if msg.hasKey("error"):
    let errNode = msg["error"]
    let errMsg =
      if errNode.kind == JObject and errNode.getString("message").len > 0:
        errNode.getString("message")
      else:
        "ACP request failed"
    let code = if errNode.kind == JObject: errNode{"code"}.getInt() else: 0
    if code == AuthRequired and p.step == asNewSession:
      if p.options.signIn:
        p.options.signIn = false  # Ask once.
        return p.nextRequest(asSignIn, "authenticate", %*{"methodId": "oauth-personal"})
      p.signedOut = true
    elif code == UnknownSession and p.options.session.len > 0:
      return p.fail("No conversation found. Send again to start a new one")
    return p.fail(errMsg)
  if not msg.hasKey("result") or msg["result"].kind != JObject:
    return p.fail("ACP response missing result object")
  let res = msg["result"]
  case p.step
  of asInit:
    if not res.hasKey("protocolVersion") or res["protocolVersion"].kind != JInt or
        res["protocolVersion"].getBiggestInt() != int64(AcpProtocolVersion):
      return p.fail("Unsupported ACP protocol version")
    p.started = true
    p.config.images = res{"agentCapabilities", "promptCapabilities", "image"}.getBool()
    result = if p.options.signOut: p.nextRequest(asSignOut, "logout", newJObject())
             else: p.openSession()
  of asSignIn: result = p.openSession()
  of asSignOut:
    p.done = true
    p.step = asDone
    result = ""
  of asNewSession:
    var sid = res.getString("sessionId")
    if sid.len == 0: sid = p.options.session
    if sid.len == 0:
      return p.fail("ACP session/new missing sessionId")
    p.sessionId = sid
    if res.hasKey("configOptions"):
      if not p.applyConfigOptions(res["configOptions"]):
        return ""
    else:
      p.config = AcpConfig(images: p.config.images)
      p.modelConfigId = ""
      p.effortConfigId = ""
    let listed = res{"models"}{"availableModels"}
    if listed != nil and listed.kind == JArray:
      for item in listed: p.config.variants.add(item.getString("modelId"))
    if p.wantModel.len > 0:
      if p.modelConfigId.len == 0 or not p.config.models.hasChoice(p.wantModel):
        return p.fail("Invalid model selection: " & p.wantModel)
      if p.wantModel != p.config.model:
        return p.sendSetConfig(asSetModel, p.modelConfigId, p.wantModel)
    result = p.advanceAfterModel()
  of asSetModel:
    if not res.hasKey("configOptions"):
      return p.fail("ACP set_config_option missing configOptions")
    if not p.applyConfigOptions(res["configOptions"]):
      return ""
    if p.config.model != p.wantModel:
      return p.fail("ACP agent did not apply model: " & p.wantModel)
    result = p.advanceAfterModel()
  of asSetEffort:
    if not res.hasKey("configOptions"):
      return p.fail("ACP set_config_option missing configOptions")
    if not p.applyConfigOptions(res["configOptions"]):
      return ""
    if p.wantModel.len > 0 and p.config.model != p.wantModel:
      return p.fail("ACP model changed while applying effort")
    if p.config.effort != p.wantEffort:
      return p.fail("ACP agent did not apply effort: " & p.wantEffort)
    result = p.sendPromptOrFinish()
  of asPrompt:
    let stopReason = res.getString("stopReason")
    if stopReason.len == 0:
      return p.fail("ACP session/prompt missing stopReason")
    let usage = reportedUsage(res{"usage", "inputTokens"}, res{"usage", "outputTokens"})
    p.input = usage.input
    p.output = usage.output
    p.done = true
    p.step = asDone
    if stopReason != "end_turn":
      p.error = "ACP prompt stopped: " & stopReason
    result = ""
  of asIdle, asDone:
    result = ""

func session*(p: AcpProtocol): string =
  ## The agent's name for this conversation.
  result = p.sessionId

proc receive*(p: var AcpProtocol, line: string, chunk: var string): string =
  ## Process one JSONL line from the agent. Sets `chunk` when streamed text
  ## arrives and returns an optional outgoing JSONL line without a newline.
  chunk = ""
  result = ""
  if p.done:
    return
  if line.validateUtf8() >= 0:
    return p.fail("Invalid ACP text encoding")
  if line.strip().len == 0:
    return
  var msg: JsonNode = nil
  try:
    msg = parseJson(line)
  except CatchableError:
    return p.fail("Invalid ACP JSON line")
  if msg.kind != JObject or msg.getString("jsonrpc") != "2.0":
    return p.fail("Invalid ACP JSON-RPC envelope")
  if msg.hasKey("method"):
    let meth = msg.getString("method")
    if meth.len == 0:
      return p.fail("Invalid ACP method")
    let params = if msg.hasKey("params"): msg["params"] else: nil
    if msg.hasKey("id") and msg["id"].kind != JNull:
      if meth == "session/request_permission":
        return denyPermission(msg["id"], params)
      return makeError(msg["id"], DeniedToolCode, DeniedToolMessage)
    p.handleNotification(meth, params, chunk)
    return ""
  result = p.handleResponse(msg)
