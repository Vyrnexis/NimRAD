## Offline tests for the pure ACP v1 JSONL state machine.
when not defined(nimradNoAi):
  import std/[assertions, json]
  import ide/acpprotocol

  const
    InitOk = """{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":1}}"""

  let
    ModelAOptions = %*[
      {
        "id": "model",
        "name": "Model",
        "category": "model",
        "type": "select",
        "currentValue": "alpha",
        "options": [
          {"value": "alpha", "name": "Alpha"},
          {"group": "pro", "name": "Pro", "options": [
            {"value": "beta", "name": "Beta"},
            {"value": "gamma", "name": "Gamma"}
          ]}
        ]
      },
      {
        "id": "effort",
        "name": "Effort",
        "category": "thought_level",
        "type": "select",
        "currentValue": "low",
        "options": [
          {"value": "low", "name": "Low"},
          {"value": "high", "name": "High"}
        ]
      }
    ]

    ModelBOptions = %*[
      {
        "id": "model",
        "name": "Model",
        "category": "model",
        "type": "select",
        "currentValue": "beta",
        "options": [
          {"value": "alpha", "name": "Alpha"},
          {"value": "beta", "name": "Beta"}
        ]
      },
      {
        "id": "effort",
        "name": "Effort",
        "category": "thought_level",
        "type": "select",
        "currentValue": "minimal",
        "options": [
          {"value": "minimal", "name": "Minimal"},
          {"value": "medium", "name": "Medium"}
        ]
      }
    ]

    ModelBMediumOptions = %*[
      {
        "id": "model",
        "name": "Model",
        "category": "model",
        "type": "select",
        "currentValue": "beta",
        "options": [
          {"value": "alpha", "name": "Alpha"},
          {"value": "beta", "name": "Beta"}
        ]
      },
      {
        "id": "effort",
        "name": "Effort",
        "category": "thought_level",
        "type": "select",
        "currentValue": "medium",
        "options": [
          {"value": "minimal", "name": "Minimal"},
          {"value": "medium", "name": "Medium"}
        ]
      }
    ]

    ModelCNoEffortOptions = %*[
      {
        "id": "model",
        "name": "Model",
        "category": "model",
        "type": "select",
        "currentValue": "gamma",
        "options": [
          {"value": "alpha", "name": "Alpha"},
          {"value": "gamma", "name": "Gamma"}
        ]
      }
    ]

  proc sessionNewReply(id: int, sid: string, opts: JsonNode): string =
    $(%*{"jsonrpc": "2.0", "id": id, "result": {"sessionId": sid, "configOptions": opts}})

  proc setConfigReply(id: int, opts: JsonNode): string =
    $(%*{"jsonrpc": "2.0", "id": id, "result": {"configOptions": opts}})

  proc startToNewSession(p: var AcpProtocol, prompt, model, effort: string,
      opts: JsonNode): string =
    let initLine = p.beginAcp(prompt, model, effort)
    doAssert '\n' notin initLine
    let initMsg = parseJson(initLine)
    doAssert initMsg["method"].getStr() == "initialize"
    doAssert initMsg["params"]["protocolVersion"].getInt() == 1
    doAssert not initMsg["params"]["clientCapabilities"]["fs"]["readTextFile"].getBool()
    doAssert not initMsg["params"]["clientCapabilities"]["fs"]["writeTextFile"].getBool()
    doAssert not initMsg["params"]["clientCapabilities"]["terminal"].getBool()
    var chunk = ""
    let newLine = p.receive(InitOk, chunk)
    doAssert chunk == "" and '\n' notin newLine
    let newMsg = parseJson(newLine)
    doAssert newMsg["method"].getStr() == "session/new"
    doAssert newMsg["params"]["cwd"].getStr() == "/"
    doAssert newMsg["params"]["mcpServers"].len == 0
    result = p.receive(sessionNewReply(newMsg["id"].getInt(), "s1", opts), chunk)
    doAssert chunk == "" and '\n' notin result

  block discoveryOnly:
    var p: AcpProtocol
    let afterNew = startToNewSession(p, "", "", "", ModelAOptions)
    doAssert afterNew == ""
    doAssert p.done and p.error == ""
    doAssert p.config.model == "alpha" and p.config.effort == "low"
    doAssert p.config.models == @[
      AcpChoice(id: "alpha", name: "Alpha"),
      AcpChoice(id: "beta", name: "Beta"),
      AcpChoice(id: "gamma", name: "Gamma")
    ]
    doAssert p.config.efforts == @[
      AcpChoice(id: "low", name: "Low"),
      AcpChoice(id: "high", name: "High")
    ]

  block modelChangeRefreshesEfforts:
    var p: AcpProtocol
    let setModelLine = startToNewSession(p, "Explain", "beta", "medium", ModelAOptions)
    let setModelMsg = parseJson(setModelLine)
    doAssert setModelMsg["method"].getStr() == "session/set_config_option"
    doAssert setModelMsg["params"]["sessionId"].getStr() == "s1"
    doAssert setModelMsg["params"]["configId"].getStr() == "model"
    doAssert setModelMsg["params"]["value"].getStr() == "beta"
    var chunk = ""
    let setEffortLine = p.receive(setConfigReply(setModelMsg["id"].getInt(), ModelBOptions), chunk)
    doAssert p.config.model == "beta" and p.config.effort == "minimal"
    doAssert p.config.efforts == @[
      AcpChoice(id: "minimal", name: "Minimal"),
      AcpChoice(id: "medium", name: "Medium")
    ]
    let setEffortMsg = parseJson(setEffortLine)
    doAssert setEffortMsg["method"].getStr() == "session/set_config_option"
    doAssert setEffortMsg["params"]["configId"].getStr() == "effort"
    doAssert setEffortMsg["params"]["value"].getStr() == "medium"
    let promptLine = p.receive(setConfigReply(setEffortMsg["id"].getInt(), ModelBMediumOptions), chunk)
    let promptMsg = parseJson(promptLine)
    doAssert promptMsg["method"].getStr() == "session/prompt"
    doAssert promptMsg["params"]["sessionId"].getStr() == "s1"
    doAssert promptMsg["params"]["prompt"][0]["text"].getStr() == "Explain"
    let promptId = promptMsg["id"].getInt()

    # Streamed text chunks and ignored non-text/wrong-session updates.
    let out1 = p.receive(
      """{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"hel"}}}}""",
      chunk
    )
    doAssert out1 == "" and chunk == "hel"
    let out2 = p.receive(
      """{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"other","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"bad"}}}}""",
      chunk
    )
    doAssert out2 == "" and chunk == ""
    let out3 = p.receive(
      """{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"agent_thought_chunk","content":{"type":"text","text":"hidden"}}}}""",
      chunk
    )
    doAssert out3 == "" and chunk == ""
    let out4 = p.receive(
      """{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"lo"}}}}""",
      chunk
    )
    doAssert out4 == "" and chunk == "lo"

    # Permission denial prefers reject_once, falls back to cancelled.
    let deny1 = p.receive(
      """{"jsonrpc":"2.0","id":10,"method":"session/request_permission","params":{"sessionId":"s1","options":[{"optionId":"allow1","kind":"allow_once"},{"optionId":"rej1","kind":"reject_once"}]}}""",
      chunk
    )
    doAssert chunk == "" and '\n' notin deny1
    let deny1Msg = parseJson(deny1)
    doAssert deny1Msg["id"].getInt() == 10
    doAssert deny1Msg["result"]["outcome"]["outcome"].getStr() == "selected"
    doAssert deny1Msg["result"]["outcome"]["optionId"].getStr() == "rej1"

    let deny2 = p.receive(
      """{"jsonrpc":"2.0","id":"req-2","method":"session/request_permission","params":{"sessionId":"s1","options":[{"optionId":"allow1","kind":"allow_once"}]}}""",
      chunk
    )
    let deny2Msg = parseJson(deny2)
    doAssert deny2Msg["id"].getStr() == "req-2"
    doAssert deny2Msg["result"]["outcome"]["outcome"].getStr() == "cancelled"

    # Direct filesystem/terminal tool calls are denied with JSON-RPC error.
    let fsDeny = p.receive(
      """{"jsonrpc":"2.0","id":11,"method":"fs/read_text_file","params":{"sessionId":"s1","path":"/etc/passwd"}}""",
      chunk
    )
    let fsDenyMsg = parseJson(fsDeny)
    doAssert fsDenyMsg["id"].getInt() == 11
    doAssert fsDenyMsg.hasKey("error")
    doAssert not p.done

    var malformed = p
    let oversized = $(%*{"jsonrpc": "2.0", "id": promptId, "result": {"stopReason": "end_turn",
      "usage": {"inputTokens": high(int64), "outputTokens": 1}}})
    discard malformed.receive(oversized, chunk)
    doAssert malformed.input == 0 and malformed.output == 0

    # Finish turn and ignore late chunks.
    let doneLine = $(%*{"jsonrpc": "2.0", "id": promptId, "result": {"stopReason": "end_turn"}})
    doAssert p.receive(doneLine, chunk) == ""
    doAssert p.done and p.error == "" and chunk == ""
    doAssert p.receive(
      """{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"late"}}}}""",
      chunk
    ) == "" and chunk == ""

  block discoveryRefreshesOnModelChange:
    var p: AcpProtocol
    let setModelLine = startToNewSession(p, "", "beta", "", ModelAOptions)
    let setModelMsg = parseJson(setModelLine)
    var chunk = ""
    let next = p.receive(setConfigReply(setModelMsg["id"].getInt(), ModelBOptions), chunk)
    doAssert next == "" and p.done and p.error == ""
    doAssert p.config.model == "beta" and p.config.effort == "minimal"
    doAssert p.config.efforts.len == 2

  block clearsStaleEffortsWhenModelOmitsThoughtLevel:
    var p: AcpProtocol
    let setModelLine = startToNewSession(p, "", "gamma", "low", ModelAOptions)
    let setModelMsg = parseJson(setModelLine)
    var chunk = ""
    # Model gamma advertises no thought_level; requesting "low" must fail closed.
    let next = p.receive(setConfigReply(setModelMsg["id"].getInt(), ModelCNoEffortOptions), chunk)
    doAssert next == "" and p.done and p.error.len > 0
    doAssert p.config.model == "gamma" and p.config.efforts.len == 0 and p.config.effort == ""

  block failClosedInvalidSelections:
    var p1: AcpProtocol
    doAssert startToNewSession(p1, "Hi", "missing", "", ModelAOptions) == ""
    doAssert p1.done and p1.error.len > 0

    var p2: AcpProtocol
    doAssert startToNewSession(p2, "Hi", "alpha", "ultra", ModelAOptions) == ""
    doAssert p2.done and p2.error.len > 0

    var p3: AcpProtocol
    let setModelLine = startToNewSession(p3, "Hi", "beta", "high", ModelAOptions)
    let setModelMsg = parseJson(setModelLine)
    var chunk = ""
    # "high" is valid for alpha, NOT for beta -> must fail closed after refresh.
    doAssert p3.receive(setConfigReply(setModelMsg["id"].getInt(), ModelBOptions), chunk) == ""
    doAssert p3.done and p3.error.len > 0

  block failClosedProtocolAndJsonErrors:
    var p1: AcpProtocol
    discard p1.beginAcp("Hi", "", "")
    var chunk = ""
    doAssert p1.receive("""{"jsonrpc":"2.0","id":1,"result":{"protocolVersion":2}}""", chunk) == ""
    doAssert p1.done and p1.error.len > 0

    var p2: AcpProtocol
    discard p2.beginAcp("Hi", "", "")
    doAssert p2.receive("not json", chunk) == ""
    doAssert p2.done and p2.error.len > 0

    var p3: AcpProtocol
    discard p3.beginAcp("Hi", "", "")
    doAssert p3.receive("""{"jsonrpc":"2.0","id":1,"error":{"code":-32000,"message":"boom"}}""", chunk) == ""
    doAssert p3.done and p3.error == "boom"

    var p4: AcpProtocol
    let promptLine = startToNewSession(p4, "Hi", "alpha", "low", ModelAOptions)
    let promptId = parseJson(promptLine)["id"].getInt()
    let stopLine = $(%*{"jsonrpc": "2.0", "id": promptId, "result": {"stopReason": "refusal"}})
    doAssert p4.receive(stopLine, chunk) == ""
    doAssert p4.done and p4.error.len > 0

  block configOptionUpdateNotification:
    var p: AcpProtocol
    let promptLine = startToNewSession(p, "Hi", "alpha", "low", ModelAOptions)
    doAssert parseJson(promptLine)["method"].getStr() == "session/prompt"
    var chunk = ""
    let updateLine = $(%*{
      "jsonrpc": "2.0",
      "method": "session/update",
      "params": {
        "sessionId": "s1",
        "update": {
          "sessionUpdate": "config_option_update",
          "configOptions": ModelBOptions
        }
      }
    })
    doAssert p.receive(updateLine, chunk) == ""
    doAssert not p.done and p.error == ""
    doAssert p.config.model == "beta" and p.config.effort == "minimal"

  block failClosedMalformedCurrentValueAndMissingConfigOptions:
    var p1: AcpProtocol
    let badOpts = %*[{
      "id": "model",
      "category": "model",
      "type": "select",
      "currentValue": "ghost",
      "options": [{"value": "alpha", "name": "Alpha"}]
    }]
    doAssert startToNewSession(p1, "", "", "", badOpts) == ""
    doAssert p1.done and p1.error.len > 0

    var p2: AcpProtocol
    let setModelLine = startToNewSession(p2, "Hi", "beta", "", ModelAOptions)
    let setModelId = parseJson(setModelLine)["id"].getInt()
    var chunk = ""
    doAssert p2.receive($(%*{"jsonrpc": "2.0", "id": setModelId, "result": {}}), chunk) == ""
    doAssert p2.done and p2.error.len > 0

  block noEarlyChunksBeforePrompt:
    var p: AcpProtocol
    discard p.beginAcp("Hi", "", "")
    var chunk = ""
    doAssert p.receive(
      """{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"early"}}}}""",
      chunk
    ) == ""
    doAssert chunk == "" and not p.done

  block modelMustSurviveEffortChange:
    var p = AcpProtocol()
    let change = startToNewSession(p, "private", "alpha", "high", ModelAOptions)
    let next = ModelAOptions.copy()
    next[0]["currentValue"] = %"beta"
    next[1]["currentValue"] = %"high"
    var chunk = ""
    doAssert p.receive(setConfigReply(parseJson(change)["id"].getInt(), next), chunk) == ""
    doAssert p.done and p.error.len > 0
