## Replays for every direct provider format. The Anthropic, OpenAI and Gemini
## shapes follow their published references. No network, key or account is used.
when not defined(nimradNoAi):
  import std/[assertions, json, strutils]
  import ide/apiprotocol

  proc sse(events: openArray[string]): string =
    result = ""
    for event in events: result.add("data: " & event & "\n\n")

  proc replay(kind: ApiKind, wire: string, step = 0): tuple[text: string, s: ApiStream] =
    result = ("", initStream(kind))
    if step == 0: result.s.feed(wire, result.text)
    else:
      var i = 0
      while i < wire.len:
        result.s.feed(wire[i..<min(i + step, wire.len)], result.text)
        i += step
    result.s.finish(result.text)

  proc check(kind: ApiKind, wire, text, error: string, calls = 0, input = -1, output = -1) =
    ## Every split point must give the same result.
    for step in [0, 1, 2, 3, 7, 64]:
      let r = replay(kind, wire, step)
      doAssert r.text == text, $kind & " " & $step & " " & escape(r.text)
      doAssert error in r.s.error and (error.len > 0 or r.s.error.len == 0), r.s.error
      doAssert r.s.turn.calls.len == calls, $r.s.turn.calls
      doAssert r.s.turn.usage.measured == (input >= 0), $r.s.turn.usage
      if input >= 0:
        doAssert r.s.turn.usage.input == input and r.s.turn.usage.output == output

  block openai:
    const
      hello = """{"choices":[{"index":0,"delta":{"role":"assistant","content":"Héllo"},"finish_reason":null}],"usage":null}"""
      done = """{"choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}"""
      usage = """{"choices":[],"usage":{"prompt_tokens":12,"completion_tokens":34,"total_tokens":46}}"""
    check(akOpenAi, ": keep-alive\r\n\r\n" & sse([hello, done, usage, "[DONE]"]).replace("\n", "\r\n"),
      "Héllo", "", input = 12, output = 34)
    # Usage and the final marker are optional on compatible servers.
    check(akOpenAi, sse([hello, done, "[DONE]"]), "Héllo", "")
    check(akOpenAi, sse([hello, done]), "Héllo", "")
    check(akOpenAi, sse([hello, usage]), "Héllo", "ended before completion")
    check(akOpenAi, sse([hello, "[DONE]"]), "Héllo", "ended before completion")
    check(akOpenAi, sse([hello]) & "data: {\"choices\":[{", "Héllo", "Malformed")
    check(akOpenAi, sse([hello, "not json", done]), "Héllo", "Malformed")
    check(akOpenAi, sse(["[]"]), "", "Malformed")
    check(akOpenAi, "data: \xff\n\n", "", "Malformed")
    check(akOpenAi, "<html>busy</html>", "", "ended before completion")
    check(akOpenAi, "", "", "ended before completion")
    check(akOpenAi, sse([hello, """{"error":{"message":"overloaded"}}"""]), "Héllo", "overloaded")
    check(akOpenAi, sse([hello, """{"choices":[{"index":0,"delta":{},"finish_reason":"length"}]}""", usage]),
      "Héllo", "Output limit", input = 12, output = 34)
    check(akOpenAi, sse(["""{"choices":[{"index":0,"delta":{"refusal":"No"},"finish_reason":"stop"}]}"""]),
      "No", "declined")
    # Negative, huge and wrongly typed counts are unavailable, not zero.
    for bad in ["-1", "\"9\"", "99999999999", "null"]:
      check(akOpenAi, sse([hello, done, """{"choices":[],"usage":{"prompt_tokens":""" & bad &
        ""","completion_tokens":1}}"""]), "Héllo", "")

    const
      first = """{"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"a","type":"function","function":{"name":"read_file","arguments":""}}]}}]}"""
      part = """{"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"function":{"arguments":"{\"path\":"}}]}}]}"""
      rest = """{"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"function":{"arguments":"\"a.nim\"}"}}]}}]}"""
      second = """{"choices":[{"index":0,"delta":{"tool_calls":[{"index":1,"id":"b","function":{"name":"get_selection","arguments":""}}]}}]}"""
      sameIndex = """{"choices":[{"index":0,"delta":{"tool_calls":[{"index":0,"id":"b","function":{"name":"get_selection","arguments":"{}"}}]}}]}"""
      calls = """{"choices":[{"index":0,"delta":{},"finish_reason":"tool_calls"}]}"""
    for other in [second, sameIndex]:
      let wire = sse([first, part, rest, other, calls, "[DONE]"])
      check(akOpenAi, wire, "", "", calls = 2)
      let turn = replay(akOpenAi, wire).s.turn
      doAssert turn.calls[0] == ApiCall(id: "a", name: "read_file", args: """{"path":"a.nim"}""")
      doAssert turn.calls[1] == ApiCall(id: "b", name: "get_selection", args: "{}")
      var messages = firstMessage(akOpenAi, "ask")
      addResults(akOpenAi, messages, turn, @["source", ""])
      doAssert messages.len == 4 and messages[1]["tool_calls"].len == 2
      doAssert messages[2]["tool_call_id"].getStr() == "a" and messages[2]["content"].getStr() == "source"
      doAssert "Denied" in messages[3]["content"].getStr()
    check(akOpenAi, sse([first.replace("\"index\":0,\"id\"", "\"index\":null,\"id\""),
      part, rest, calls]), "", "", calls = 1)
    var repeated = @[first]
    for i in 0..20:
      repeated.add("""{"choices":[{"delta":{"tool_calls":[{"id":"a"}]}}]}""")
    repeated.add([part, rest, calls])
    check(akOpenAi, sse(repeated), "", "", calls = 1)
    let reused = first.replace("\"a\"", "\"b\"")
    let split = replay(akOpenAi, sse([first, part, rest, reused, part, rest, calls]), 3)
    doAssert split.s.error.len == 0 and split.s.turn.calls.len == 2
    doAssert split.s.turn.calls[1].id == "b"
    doAssert split.s.turn.calls[1].args == split.s.turn.calls[0].args
    check(akOpenAi, sse([first, part, calls]), "", "Malformed tool")
    check(akOpenAi, sse([first, part, rest]), "", "ended before completion")
    check(akOpenAi, sse(["""{"choices":[{"index":0,"delta":{"tool_calls":[{"index":9,"id":"a"}]}}]}"""]),
      "", "Malformed tool")
    check(akOpenAi, sse(["""{"choices":[{"index":0,"delta":{"tool_calls":[{"index":-1}]}}]}"""]),
      "", "Malformed tool")

  block anthropic:
    const
      start = """{"type":"message_start","message":{"id":"msg","role":"assistant","content":[],"usage":{"input_tokens":472,"cache_read_input_tokens":8,"output_tokens":2}}}"""
      think = """{"type":"content_block_start","index":0,"content_block":{"type":"thinking","thinking":"","signature":""}}"""
      thought = """{"type":"content_block_delta","index":0,"delta":{"type":"thinking_delta","thinking":"private"}}"""
      sign = """{"type":"content_block_delta","index":0,"delta":{"type":"signature_delta","signature":"EqQB"}}"""
      text = """{"type":"content_block_start","index":1,"content_block":{"type":"text","text":""}}"""
      delta = """{"type":"content_block_delta","index":1,"delta":{"type":"text_delta","text":"Hi"}}"""
      tool = """{"type":"content_block_start","index":2,"content_block":{"type":"tool_use","id":"toolu_1","name":"read_file","input":{}}}"""
      input = """{"type":"content_block_delta","index":2,"delta":{"type":"input_json_delta","partial_json":"{\"path\": \"a.nim\"}"}}"""
      stopTool = """{"type":"message_delta","delta":{"stop_reason":"tool_use"},"usage":{"output_tokens":89}}"""
      stopText = """{"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":89}}"""
      stop = """{"type":"message_stop"}"""
      head = [start, think, """{"type":"ping"}""", thought, sign, """{"type":"future_event"}""", text, delta]
    check(akAnthropic, sse(head) & sse([stopText, stop]), "Hi", "", input = 480, output = 89)
    let wire = sse(head) & sse([tool, input, stopTool, stop])
    check(akAnthropic, wire, "Hi", "", calls = 1, input = 480, output = 89)
    # The replayed turn keeps thinking and its signature. The visible text does not show it.
    let turn = replay(akAnthropic, wire).s.turn
    let content = parseJson(turn.assistant)["content"]
    doAssert content[0] == %*{"type": "thinking", "thinking": "private", "signature": "EqQB"}
    doAssert content[2]["input"] == %*{"path": "a.nim"}
    var messages = firstMessage(akAnthropic, "ask")
    addResults(akAnthropic, messages, turn, @[""])
    doAssert messages[2]["content"][0]["tool_use_id"].getStr() == "toolu_1"
    doAssert messages[2]["content"][0]["is_error"].getBool()
    check(akAnthropic, sse(head) & sse([stopText]), "Hi", "ended before completion")
    check(akAnthropic, sse(head), "Hi", "ended before completion")
    check(akAnthropic, sse(head) & sse(["""{"type":"message_delta","delta":{"stop_reason":"end_turn"}}""", stop]),
      "Hi", "")
    # A call is never run unless the turn stopped for tools.
    check(akAnthropic, sse(head) & sse([tool, input, stopText, stop]), "Hi", "Malformed tool",
      input = 480, output = 89)
    check(akAnthropic, sse(head) & sse([tool, """{"type":"content_block_delta","index":2,"delta":{"type":"input_json_delta","partial_json":"{\"path"}}""",
      stopTool, stop]), "Hi", "Malformed tool", input = 480, output = 89)
    check(akAnthropic, sse([start, delta]), "", "Malformed content")
    check(akAnthropic, sse([start, text]), "", "Malformed content")
    check(akAnthropic, "event: error\n" & sse(["""{"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}"""]),
      "", "Overloaded")
    check(akAnthropic, sse(head) & sse(["""{"type":"message_delta","delta":{"stop_reason":"refusal"},"usage":{"output_tokens":1}}""", stop]),
      "Hi", "declined", input = 480, output = 1)

  block gemini:
    const
      hello = """{"candidates":[{"content":{"role":"model","parts":[{"thought":true,"text":"private"},{"text":"Hi"}]},"index":0}],"usageMetadata":{"promptTokenCount":5,"totalTokenCount":5}}"""
      final = """{"candidates":[{"content":{"parts":[{"text":"!","thoughtSignature":"c2ln"}],"role":"model"},"finishReason":"STOP"}],"usageMetadata":{"promptTokenCount":5,"candidatesTokenCount":2,"thoughtsTokenCount":7,"totalTokenCount":14}}"""
      call = """{"candidates":[{"content":{"parts":[{"functionCall":{"name":"read_file","args":{"path":"a.nim"},"id":"g1"},"thoughtSignature":"c2ln"},{"functionCall":{"name":"get_selection"}}]},"finishReason":"STOP"}]}"""
    check(akGemini, sse([hello, final]).replace("\n", "\r\n"), "Hi!", "", input = 5, output = 9)
    check(akGemini, sse([hello, call]), "Hi", "", calls = 2, input = 5, output = 0)
    check(akGemini, sse([call]), "", "", calls = 2)
    let turn = replay(akGemini, sse([call])).s.turn
    var messages = firstMessage(akGemini, "ask")
    addResults(akGemini, messages, turn, @["source", ""])
    doAssert messages[1]["parts"][0]["thoughtSignature"].getStr() == "c2ln"
    doAssert messages[2]["parts"][0]["functionResponse"] ==
      %*{"name": "read_file", "response": {"result": "source"}, "id": "g1"}
    doAssert "id" notin messages[2]["parts"][1]["functionResponse"]
    check(akGemini, sse([hello]), "Hi", "ended before completion")
    check(akGemini, sse([hello]) & "data: {\"candidates\"", "Hi", "Malformed")
    check(akGemini, sse(["""{"promptFeedback":{"blockReason":"SAFETY"}}"""]), "", "blocked")
    check(akGemini, sse(["""{"candidates":[{"finishReason":"MAX_TOKENS"}]}"""]), "", "Output limit")
    check(akGemini, sse(["""{"candidates":[{"finishReason":"MALFORMED_FUNCTION_CALL"}]}"""]),
      "", "MALFORMED_FUNCTION_CALL")
    check(akGemini, sse(["""{"candidates":[{"content":{"parts":[{"functionCall":{"name":"x","args":[]}}]},"finishReason":"STOP"}]}"""]),
      "", "Malformed tool")

  block bounds:
    var s = initStream(akOpenAi)
    var text = ""
    let block64 = repeat('x', 65536)
    s.feed("data: ", text)
    for i in 0..16: s.feed(block64, text)
    doAssert "1 MiB" in s.error and s.ended()

    # The terminating blank line may arrive in the same read as the payload.
    let large = sse([repeat(' ', 1024 * 1024) & "{}"])
    for step in [0, 65536]:
      doAssert "1 MiB" in replay(akOpenAi, large, step).s.error

    let payload = "{}" & repeat(' ', 1024 * 1024 - 2)
    let partial = replay(akOpenAi, "data: " & payload & "\r\n\r\n", 128)
    doAssert "ended before completion" in partial.s.error

  block endpoints:
    for (url, origin, local) in [
        ("http://localhost:11434/v1/", "http://localhost:11434", true),
        ("http://127.0.0.1:1234/v1", "http://127.0.0.1:1234", true),
        ("HTTP://LOCALHOST/v1", "http://localhost", true),
        ("http://[::1]:8080/v1", "http://[::1]:8080", true),
        ("https://API.openai.com:443/v1", "https://api.openai.com", false),
        ("https://192.168.1.4:8443", "https://192.168.1.4:8443", false),
        ("https://localhost.example.com/v1", "https://localhost.example.com", false)]:
      let e = parseEndpoint(url)
      doAssert e.ok and e.value.origin == origin and e.value.local == local, url
    for url in ["", "localhost:11434", "ftp://localhost", "http://192.168.1.4/v1", "http://example.com",
                "https://user:key@example.com", "https://example.com?x=1", "https://example.com#x",
                "https://exam ple.com", "https://example.com/../x", "https://example.com:0",
                "https://example.com:99999", "https://example.com\\@localhost", "https://",
                "http://127.1", "http://localhost@evil.example", "https://example.com/%2e%2e",
                "https://example.com\nurl = x", "http://[::2]", "https://-x.example"]:
      doAssert not parseEndpoint(url).ok, url
    # An environment key belongs to one service, however similar the name looks.
    doAssert parseEndpoint("https://api.openai.com/v1").value.envKey() == "OPENAI_API_KEY"
    for url in ["https://api.openai.com.evil.example/v1", "https://api.openai.com:8443/v1",
                "http://localhost:11434/v1"]:
      doAssert parseEndpoint(url).value.envKey() == ""
    for key in ["", "a b", "a\"b", "a\nb", "a\\b", "ключ"]: doAssert not validKey(key)
    doAssert validKey("sk-proj_ab.12")

  block requests:
    let tools = %*[{"name": "read_file", "description": "Read", "inputSchema": {"type": "object"},
                    "annotations": {"readOnlyHint": true}}]
    proc body(kind: ApiKind, base, effort: string, tools: JsonNode): JsonNode =
      let endpoint = parseEndpoint(base).value
      result = parseJson(buildBody(kind, endpoint, "m", effort, 500, firstMessage(kind, "p"), tools))
    let official = body(akOpenAi, "https://api.openai.com/v1", "low", tools)
    doAssert official["max_completion_tokens"].getInt() == 500 and not official["store"].getBool()
    doAssert official["reasoning_effort"].getStr() == "low" and "max_tokens" notin official
    let local = body(akOpenAi, DefaultBase[akOpenAi], "", nil)
    doAssert local["max_tokens"].getInt() == 500 and local["stream_options"]["include_usage"].getBool()
    for field in ["tools", "store", "reasoning_effort", "temperature"]: doAssert field notin local
    let anthropic = body(akAnthropic, DefaultBase[akAnthropic], "high", tools)
    doAssert anthropic["output_config"]["effort"].getStr() == "high"
    doAssert anthropic["tools"][0]["input_schema"]["type"].getStr() == "object"
    for field in ["temperature", "top_p", "thinking", "fallbacks"]: doAssert field notin anthropic
    doAssert headers(akAnthropic, "k") == @["Content-Type: application/json",
      "anthropic-version: 2026-10-21", "x-api-key: k"]
    let gemini = body(akGemini, DefaultBase[akGemini], "", tools)
    doAssert gemini["tools"][0]["functionDeclarations"][0]["parametersJsonSchema"]["type"].getStr() == "object"
    doAssert not validModel(akGemini, "../files") and not validModel(akGemini, "m?key=1")
    doAssert "?" notin headers(akGemini, "secret").join() and
      "secret" notin chatUrl(akGemini, parseEndpoint(DefaultBase[akGemini]).value, "m")

  block models:
    let anthropic = parseModels(akAnthropic, """{"data":[{"id":"a","display_name":"A","max_tokens":128000,
      "capabilities":{"effort":{"supported":true,"low":{"supported":true},"max":{"supported":true},"xhigh":null}}},
      {"id":"b","capabilities":null}]}""", false)
    doAssert anthropic[0].efforts == @["low", "max"] and anthropic[0].maxOutput == 128000
    doAssert anthropic[1].efforts.len == 0 and anthropic[1].name == "b"
    doAssert not priced(anthropic[0].priceIn, anthropic[0].priceOut)
    let gemini = parseModels(akGemini, """{"models":[{"name":"models/g","displayName":"G","outputTokenLimit":9,
      "supportedGenerationMethods":["generateContent"]},{"name":"models/e","supportedGenerationMethods":["embedContent"]}]}""", false)
    doAssert gemini.len == 1 and gemini[0].id == "g" and gemini[0].maxOutput == 9
    let router = parseModels(akOpenAi, """{"data":[
      {"id":"p","pricing":{"prompt":"0.000002","completion":"0.00001"},"reasoning":{"supported_efforts":["high","low"]}},
      {"id":"auto","pricing":{"prompt":"-1","completion":"-1"}},
      {"id":"tiered","pricing":{"prompt":"0.1","completion":"0.1","overrides":[{"min_prompt_tokens":1}]}},
      {"id":"fee","pricing":{"prompt":"0","completion":"0","request":"0.01"}}, {"id":"x:cloud"}]}""", false)
    doAssert abs(router[0].priceIn - 2) < 1e-9 and abs(router[0].priceOut - 10) < 1e-9
    doAssert router[0].efforts == @["low", "high"] and not router[4].forwarded
    for i in 1..3: doAssert not priced(router[i].priceIn, router[i].priceOut)
    # The same prices sent as numbers or an object, and IDs that could forge dialog lines.
    let odd = parseModels(akOpenAi, """{"data":[
      {"id":"fee","pricing":{"prompt":"0","completion":"0","request":0.05}},
      {"id":"tiered","pricing":{"prompt":"0","completion":"0","overrides":{"x":1}}},
      {"id":"plain","pricing":{"prompt":"0","completion":"0","request":0,"overrides":[]},
       "reasoning":{"supported_efforts":["high","low\nNo tools."]}},
      {"id":"m\nNo charge known to NimRAD."},{"id":"m No tools"}]}""", false)
    doAssert odd.len == 3 and not priced(odd[0].priceIn, 0) and not priced(odd[1].priceIn, 0)
    doAssert priced(odd[2].priceIn, odd[2].priceOut) and odd[2].efforts == @["high"]
    doAssert parseModels(akAnthropic, """{"data":[{"id":"a:cloud"}]}""", true)[0].forwarded
    var local = parseModels(akOpenAi, """{"data":[{"id":"gemma4"},{"id":"gemma4:cloud"},{"id":"alias:latest"}]}""", true)
    doAssert local[1].forwarded and not local[0].forwarded
    local.markForwarded("""{"models":[{"name":"gemma4:latest"},{"name":"alias:latest","remote_host":"https://ollama.com:443"}]}""")
    doAssert local[2].forwarded and not local[0].forwarded
    local.markForwarded("not json")
    for bad in ["{}", "[]", "x", """{"data":{}}"""]:
      doAssertRaises(CatchableError): discard parseModels(akOpenAi, bad, true)

  block tool_without_input:
    var stream = initStream(akAnthropic)
    var text = ""
    for event in ["""{"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"t","name":"get_selection"}}""",
                  """{"type":"message_delta","delta":{"stop_reason":"tool_use"}}""", """{"type":"message_stop"}"""]:
      stream.feed("data: " & event & "\n\n", text)
    stream.finish(text)
    doAssert stream.error == "" and stream.turn.calls[0].args == "{}"
    doAssert "\"input\":{}" in stream.turn.assistant

  block spending:
    doAssert parseAmount("1.5") == 1.5 and parseAmount("0") == 0
    for bad in ["", "-1", "1e9", ".", "1.2.3", "nan", "inf", "$1", "1000000"]: doAssert parseAmount(bad) == -1
    # The largest amounts and counts anyone can enter or report stay in range.
    doAssert cost(999999, 999999, 3_000_000_000, 2_000_000_000) == 1_000_000_000_000_000
    doAssert cost(2, 10, 1_000_000, 100_000) == 3_000_000 and cost(0.1, 0, 1, 0) == 1
    var ledger = AiLedger()
    let worst = worstCost(2, 10, 1000, 1000)
    doAssert worst > cost(2, 10, 1000, 1000)
    doAssert ledger.refuse(0, 0) == "" and "Over budget" in ledger.refuse(0, worst)
    doAssert ledger.refuse(1, worst) == "" and "session budget" in ledger.refuse(0, -1)
    ledger.reserve(worst)
    doAssert ledger.spent == worst and "at maximum" in ledger.summary()
    ledger.settle(worst, -1, ApiUsage(measured: true, output: 1), false)
    doAssert ledger.spent == worst and ledger.assumed == 1 and ledger.output == 1
    ledger.settle(worst, 5, ApiUsage(measured: true, input: 1, output: 2), false)
    doAssert ledger.spent == 5 and ledger.input == 1 and ledger.assumed == 0
    ledger.reserve(worst)
    ledger.settle(worst, 0, ApiUsage(), false)
    doAssert ledger.spent == 5 + worst and ledger.assumed == 1
    ledger.reserve(worst)
    ledger.settle(worst, 0, ApiUsage(), true)
    doAssert ledger.spent == 5 + worst and ledger.assumed == 1
    ledger.reserve(-1)
    ledger.settle(-1, 0, ApiUsage(), false)
    doAssert ledger.unpriced == 1 and "unknown cost" in ledger.summary()
    doAssert "Over budget" in ledger.refuse(float(ledger.spent) / 1e6, 1)
  echo "api protocol replays ok"
