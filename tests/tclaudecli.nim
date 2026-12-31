## Claude Code's stream-json lines, taken from version 2.1.358 running against a
## local stand-in server with a dummy key. No account, plan or network is used.
when not defined(nimradNoAi):
  import std/[assertions, json, strutils]
  import ide/[apiprotocol, claudecli]

  const
    Plan = "your Claude Pro plan"
    Init = """{"type":"system","subtype":"init","session_id":"5bba06c6-db2f-42e4-a04c-c01a66eddd08","tools":[],"mcp_servers":[]}"""

  proc hello(account: string): string =
    result = """{"type":"control_response","response":{"subtype":"success","request_id":"nimrad","response":{"claude_code_version":"2.1.358","account":""" &
      account & ""","models":[{"value":"default","displayName":"Default (recommended)","supportedEffortLevels":["low","high"]},""" &
      """{"value":"--evil","displayName":"x"},{"value":"claude-haiku-4-5-20251001","displayName":"Haiku 4.5"}]}}}"""

  proc delta(text: string): string =
    result = $(%*{"type": "stream_event", "event": {"type": "content_block_delta", "index": 0,
      "delta": {"type": "text_delta", "text": text}}})

  proc finish(extra: string): string =
    result = """{"type":"result","session_id":"5bba06c6-db2f-42e4-a04c-c01a66eddd08",""" & extra & "}"

  proc play(task: AgentTask, lines: openArray[string]):
      tuple[stream: ClaudeStream, text, written: string] =
    result = (initClaude(task), "", "")
    for line in lines: result.written.add(result.stream.receive(line, result.text))

  const
    Account = """{"email":"x","subscriptionType":"Claude Pro","apiProvider":"firstParty"}"""
    Usage = """"usage":{"input_tokens":12,"cache_read_input_tokens":30,"cache_creation_input_tokens":0,"output_tokens":4},"total_cost_usd":0.002,"""
    Good = Usage & """"subtype":"success","is_error":false,"result":"Hello there""" & "\""

  # Arguments: tools stay off, and nothing can smuggle in another option.
  let args = claudeArgs(AgentTask(model: "haiku", effort: "low", session: "ab-1", limit: 0.5))
  for expected in ["--tools=", "--strict-mcp-config", "--restricted", "--safe-mode",
      "--permission-prompts=none", "--disallowedTools=mcp__*", "--model=haiku", "--effort=low",
      "--resume=ab-1", "--max-budget-usd=0.5000"]:
    doAssert expected in args, expected
  doAssert claudeArgs(AgentTask()).join(" ").count("--max-budget") == 0
  for bad in [AgentTask(model: "--bare"), AgentTask(effort: "a b"), AgentTask(session: "a\nb")]:
    doAssertRaises(ValueError): discard claudeArgs(bad)

  let noCache = play(AgentTask(prompt: "hi", billing: Plan),
    [hello(Account), Init, finish(Good.replace("30,", "null,"))])
  doAssert noCache.stream.usage.measured and noCache.stream.usage.input == 12
  for bad in ["-1", "9223372036854775807", "false"]:
    let line = finish(Good.replace("30,", bad & ","))
    let malformed = play(AgentTask(prompt: "hi", billing: Plan), [hello(Account), Init, line])
    doAssert not malformed.stream.usage.measured

  for bad in ["null", "-1", "1e100"]:
    let line = finish(Good.replace("0.002", bad))
    let malformed = play(AgentTask(prompt: "hi", billing: Plan), [hello(Account), Init, line])
    doAssert malformed.stream.usage.measured and malformed.stream.cost < 0

  # Connecting reads the account and models, and sends no prompt.
  var run = play(AgentTask(), [hello(Account)])
  doAssert run.stream.done and run.stream.error.len == 0 and run.written.len == 0
  doAssert run.stream.billing == Plan and usesPlan(run.stream.billing)
  doAssert run.stream.models.len == 2 and run.stream.models[0].efforts == @["low", "high"]
  for (account, billing) in [
      ("""{"tokenSource":"none","apiProvider":"firstParty"}""", ""),
      ("{}", ""),
      ("""{"tokenSource":"none","apiKeySource":"ANTHROPIC_API_KEY"}""", "Claude Code with the API key from ANTHROPIC_API_KEY"),
      # A key wins over a signed-in plan, so it must be named.
      ("""{"tokenSource":"claude.ai","apiKeySource":"ANTHROPIC_API_KEY","subscriptionType":"Claude Pro"}""", "Claude Code with the API key from ANTHROPIC_API_KEY"),
      ("""{"apiProvider":"bedrock"}""", "Claude Code through bedrock")]:
    run = play(AgentTask(), [hello(account)])
    doAssert run.stream.billing == billing and not usesPlan(billing), account
    doAssert (run.stream.error == SignedOut) == (billing.len == 0)

  # The plan's limits are asked for last, and never of an account billed by use.
  const Limits = """{"type":"control_response","response":{"subtype":"success","request_id":"nimrad-usage","response":{"rate_limits":{"five_hour":{"utilization":15,"resets_at":"2026-12-29T04:50:00+00:00"},"seven_day":{"utilization":69.5,"resets_at":"soon"},"seven_day_opus":null,"extra_usage":{"utilization":null}}}}}"""
  run = play(AgentTask(usage: true), [hello(Account)])
  doAssert run.stream.finished and not run.stream.done and "get_usage" in run.written
  run = play(AgentTask(usage: true), [hello(Account), Limits])
  doAssert run.stream.done and run.stream.error.len == 0 and run.stream.models.len == 2
  doAssert run.stream.limits == @[PlanLimit(name: "5 h", used: 15, resets: 1798519800),
    PlanLimit(name: "Week", used: 70)], $run.stream.limits
  for odd in ["""{"subtype":"error","request_id":"nimrad-usage","error":"no"}""",
      """{"subtype":"success","request_id":"nimrad-usage","response":{"rate_limits":[1]}}"""]:
    run = play(AgentTask(usage: true), [hello(Account), """{"type":"control_response","response":""" & odd & "}"])
    doAssert run.stream.done and run.stream.error.len == 0 and run.stream.limits.len == 0
  run = play(AgentTask(usage: true), [hello("""{"apiKeySource":"ANTHROPIC_API_KEY"}""")])
  doAssert run.stream.done and run.written.len == 0
  run = play(AgentTask(prompt: "hi", billing: Plan, usage: true), [hello(Account), Init, delta("Hello"), finish(Good), Limits])
  doAssert run.text == "Hello" and run.stream.done and run.stream.limits.len == 2 and run.written.count('\n') == 2

  # A prompt goes out only for the approved account.
  let task = AgentTask(prompt: "[Ask] hi\n\"quoted\"", billing: Plan)
  run = play(task, [hello(Account), Init, delta("Hello "), delta("there"), finish(Good)])
  doAssert run.text == "Hello there" and run.stream.done and run.stream.error.len == 0
  doAssert parseJson(run.written)["message"]["content"].getStr() == task.prompt
  doAssert run.written.count('\n') == 1 and run.stream.usage.input == 42
  doAssert run.stream.session.startsWith("5bba06c6") and run.stream.cost == 0.002
  run = play(task, [hello("""{"apiKeySource":"ANTHROPIC_API_KEY"}"""), Init])
  doAssert run.written.len == 0 and not run.stream.sent and "another account" in run.stream.error
  run = play(task, [Init, delta("early"), finish(Good)])
  doAssert run.text.len == 0 and not run.stream.done  # Nothing counts before the greeting.

  # Without partial text the final result is used, once.
  run = play(task, [hello(Account), Init, finish(Good)])
  doAssert run.text == "Hello there"

  # Tools that stayed on, permission questions, limits and failures.
  run = play(task, [hello(Account), Init.replace("\"tools\":[]", "\"tools\":[\"Bash\"]"), delta("x")])
  doAssert run.stream.done and "tools" in run.stream.error and run.text.len == 0
  run = play(task, [hello(Account),
    """{"type":"control_request","request_id":"q1","request":{"subtype":"can_use_tool"}}"""])
  doAssert "\"q1\"" in run.written and "\"error\"" in run.written and "allow" notin run.written
  run = play(task, [hello(Account), Init, """{"type":"rate_limit_event","rate_limit_info":{"status":"allowed_warning","utilization":0.85,"resetsAt":1798459200}}""", finish(Good)])
  doAssert "85% used, resets" in run.stream.notice
  run = play(task, [hello(Account), Init, """{"type":"rate_limit_event","rate_limit_info":{"status":"allowed"}}"""])
  doAssert run.stream.notice.len == 0
  run = play(task, [hello(Account), Init, finish(""""subtype":"error_during_execution","is_error":true,"errors":["No conversation found"]""")])
  doAssert run.stream.error == "No conversation found"
  run = play(task, [hello(Account), Init, finish(""""subtype":"success","is_error":true,"api_error":"no_credential","result":"Not logged in"""" )])
  doAssert run.stream.error == SignedOut
  doAssertRaises(ValueError): discard play(task, ["{broken"])
  echo "tclaudecli ok"
