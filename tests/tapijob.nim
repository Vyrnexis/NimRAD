## The real worker and curl against loopback servers, plus recording stand-ins
## for curl and the credential tool. Nothing here reaches the network.
when not defined(nimradNoAi) and defined(posix):
  import std/[assertions, atomics, monotimes, os, strutils, tempfiles, times]
  import ide/[acpjob, aibackend, aihttp, apiprotocol, proctree]
  import fakeprovider

  proc finish(job: var AcpJob, text: var string): AcpReply =
    result = AcpReply()
    let deadline = getMonoTime() + initDuration(seconds = 20)
    while true:
      doAssert getMonoTime() < deadline
      if job.nextReply(result):
        if result.event.kind != aeText: break
        text.add(result.event.text)
      else: sleep(1)
    stopJob(job)

  proc plan(base: string, task = dtChat, source = ksNone, kind = akOpenAi): DirectLaunch =
    let endpoint = parseEndpoint(base)
    doAssert endpoint.ok, base & " " & endpoint.error
    result = DirectLaunch(task: task, kind: kind, endpoint: endpoint.value, source: source, model: "small")
    if task == dtChat:
      result.body = buildBody(kind, endpoint.value, "small", "", 512,
        firstMessage(kind, "secret \"project\"\\\n@context é"), nil)

  proc once(p: DirectLaunch, check: ReplyCheck = nil): tuple[text: string, reply: AcpReply] =
    result = ("", AcpReply())
    var job = startDirect(RequestId(), p, check)
    result.reply = job.finish(result.text)

  proc script(path, body: string) =
    writeFile(path, "#!/bin/sh\n" & body)
    setFilePermissions(path, {fpUserRead, fpUserWrite, fpUserExec})

  proc local(server, cloud: FakeProvider) =
    let plain = once(plan(server.base("plain")))
    doAssert plain.reply.event.kind == aeCompleted, plain.reply.event.text
    doAssert plain.text == "local réply"
    doAssert plain.reply.turn.usage == ApiUsage(measured: true, input: 7, output: 3)
    let sent = server.requests()
    doAssert sent.len == 1 and "Authorization" notin sent[0]
    # The body survives curl's own quoting unchanged.
    doAssert sent[0].endsWith(plan(server.base("plain")).body)
    let bare = once(plan(server.base("nousage")))
    doAssert bare.reply.event.kind == aeCompleted and not bare.reply.turn.usage.measured
    let tools = once(plan(server.base("tools")))
    doAssert tools.reply.event.kind == aeToolCalls and tools.reply.turn.calls[0].name == "read_file"
    let listed = once(plan(server.base("plain"), dtModels))
    doAssert listed.reply.event.kind == aeCompleted and listed.reply.models.len == 3
    doAssert not listed.reply.models[0].forwarded
    doAssert listed.reply.models[1].forwarded and listed.reply.models[2].forwarded
    # Ollama also serves the Anthropic format, with the same cloud models.
    let other = once(plan(server.base("plain"), dtModels, kind = akAnthropic))
    doAssert other.reply.models[1].forwarded and other.reply.models[2].forwarded
    let failing: ReplyCheck = proc(text: string) {.nimcall, gcsafe.} =
      raise newException(ValueError, text)
    let rejected = once(plan(server.base("plain")), failing)
    doAssert rejected.reply.event.kind == aeFailed and rejected.text == ""

    # No failure retries, follows a redirect, uses a proxy or reaches the cloud.
    discard server.requests()
    server.redirect = cloud.base("plain") & "/chat/completions"
    for name in ["http_proxy", "HTTP_PROXY", "https_proxy", "ALL_PROXY"]:
      putEnv(name, "http://127.0.0.1:" & $int(cloud.port))
    for (scenario, message) in [("redirect", "redirected"), ("busy", "retry after 30"),
        ("html", "ended before completion"), ("cut", "Connection failed"), ("drop", "ended before completion"),
        ("flood", "4 MiB")]:
      let before = server.hits.load()
      let r = once(plan(server.base(scenario)))
      doAssert r.reply.event.kind == aeFailed and message in r.reply.event.text, r.reply.event.text
      doAssert server.hits.load() == before + 1, scenario
      doAssert r.reply.unbilled == (scenario in ["redirect", "busy"]), scenario
      doAssert not r.reply.turn.usage.measured
    let closed = once(plan("http://127.0.0.1:1/v1"))
    doAssert closed.reply.unbilled and "Cannot connect" in closed.reply.event.text
    doAssert once(plan("http://127.0.0.1:1/v1", dtModels)).reply.event.kind == aeFailed
    for name in ["http_proxy", "HTTP_PROXY", "https_proxy", "ALL_PROXY"]: delEnv(name)
    doAssert cloud.hits.load() == 0

  proc cancelling(server: FakeProvider) =
    for scenario in ["hang", "silent"]:
      var job = startDirect(RequestId(), plan(server.base(scenario)))
      var reply = AcpReply()
      let deadline = getMonoTime() + initDuration(seconds = 10)
      if scenario == "hang":
        while not job.nextReply(reply):
          doAssert getMonoTime() < deadline
          sleep(1)
      else: sleep(100)
      let start = getMonoTime()
      stopJob(job)
      let elapsed = (getMonoTime() - start).inMicroseconds
      echo scenario, "_stop_us ", elapsed
      doAssert elapsed < 500_000 and job == nil
    # Stop at any point during startup.
    for delay in 0..10:
      var job = startDirect(RequestId(), plan(server.base("plain")))
      sleep(delay)
      stopJob(job)

  proc stubborn(root: string) =
    ## Children that never read their input, or close their output and stay.
    for body in ["exec sleep 30\n", "cat > /dev/null\nexec >&-\nexec sleep 30\n"]:
      script(root / "curl", body)
      var p = plan("http://127.0.0.1:1/v1")
      p.body = repeat('x', 1024 * 1024)
      var job = startDirect(RequestId(), p)
      sleep(300)
      var early = AcpReply()
      doAssert not job.nextReply(early), early.event.text
      let start = getMonoTime()
      stopJob(job)
      let elapsed = (getMonoTime() - start).inMilliseconds
      echo "stubborn_stop_ms ", elapsed
      doAssert elapsed < 1000

  proc remote(root: string) =
    ## A recording curl shows where each key travels for the hosted formats.
    script(root / "curl", "d=" & quoteShell(root) & "\ncat > $d/config\necho \"$@\" > $d/args\n" &
      "env > $d/env\ncat $d/reply\n")
    putEnv("ANTHROPIC_API_KEY", "test-key-123")
    putEnv("GEMINI_API_KEY", "test-key-456")
    let head = "HTTP/1.1 100 Continue\r\n\r\nHTTP/2 200 \r\ncontent-type: text/event-stream\r\n\r\n"
    writeFile(root / "reply", head &
      "data: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":4}}}\n\n" &
      "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"Hi\"}}\n\n" &
      "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":2}}\n\n" &
      "data: {\"type\":\"message_stop\"}\n\n")
    let claude = once(plan(DefaultBase[akAnthropic], source = ksEnvironment, kind = akAnthropic))
    doAssert claude.text == "Hi" and claude.reply.turn.usage == ApiUsage(measured: true, input: 4, output: 2)
    var config = readFile(root / "config")
    doAssert "header = \"x-api-key: test-key-123\"" in config and "proto = \"=https\"" in config
    doAssert "url = \"https://api.anthropic.com/v1/messages\"" in config and "noproxy" notin config
    doAssert readFile(root / "args").strip() == "-q --config -"
    writeFile(root / "reply", head & "data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"Hi\"}]}," &
      "\"finishReason\":\"STOP\"}]}\n\n")
    let gemini = once(plan(DefaultBase[akGemini], source = ksEnvironment, kind = akGemini))
    doAssert gemini.text == "Hi" and gemini.reply.event.kind == aeCompleted
    config = readFile(root / "config")
    doAssert "x-goog-api-key: test-key-456" in config and "test-key-123" notin config
    doAssert "models/small:streamGenerateContent?alt=sse\"" in config
    writeFile(root / "reply", readFile(root / "reply").replace("Hi", "test-key-456"))
    let echoKey = once(plan(DefaultBase[akGemini], source = ksEnvironment, kind = akGemini))
    doAssert echoKey.text == "[key]"
    # A provider that echoes the key cannot put it on screen.
    writeFile(root / "reply", "HTTP/2 401 \r\n\r\n{\"error\":{\"message\":\"bad key test-key-123\\nx\"}}")
    let denied = once(plan(DefaultBase[akAnthropic], source = ksEnvironment, kind = akAnthropic))
    doAssert denied.reply.unbilled and "Sign-in failed" in denied.reply.event.text
    doAssert "test-key-123" notin denied.reply.event.text and '\n' notin denied.reply.event.text
    # An environment key is refused for every other host before anything starts.
    removeFile(root / "config")
    let other = once(plan("https://proxy.example/v1", source = ksEnvironment, kind = akAnthropic))
    doAssert "No environment key" in other.reply.event.text and not fileExists(root / "config")
    putEnv("ANTHROPIC_API_KEY", "bad\nurl = \"https://evil.example\"")
    let injected = once(plan(DefaultBase[akAnthropic], source = ksEnvironment, kind = akAnthropic))
    doAssert "unsupported characters" in injected.reply.event.text and not fileExists(root / "config")
    delEnv("ANTHROPIC_API_KEY")
    delEnv("GEMINI_API_KEY")

  proc credentials(root: string) =
    when defined(linux):
      let base = "https://proxy.example/v1"
      proc store(key: string): AcpReply =
        var p = plan(base, dtStoreKey)
        p.newKey = key
        result = once(p).reply
      doAssert store("k1").event.text == "Credential store unavailable"
      script(root / "secret-tool", "d=" & quoteShell(root) & "\necho \"$@\" >> $d/tool\n" &
        "for last; do :; done\nf=$d/key-$(echo \"$last\" | tr -c 'a-z0-9\\n' _)\n" &
        "case $1 in store) cat > \"$f\";; lookup) cat \"$f\" 2>/dev/null || exit 1;; clear) rm -f \"$f\";; esac\n")
      doAssert store("stored-key-789").event.kind == aeCompleted
      doAssert "stored-key-789" notin readFile(root / "tool")
      writeFile(root / "reply", "HTTP/1.1 200 OK\r\n\r\n{\"data\":[{\"id\":\"m\"}]}")
      let listed = once(plan(base, dtModels, ksStore))
      doAssert listed.reply.event.kind == aeCompleted and listed.reply.models[0].id == "m"
      doAssert "Bearer stored-key-789" in readFile(root / "config")
      # Another origin, including another port, has no access to it.
      let other = once(plan("https://proxy.example:8443/v1", dtModels, ksStore))
      doAssert "No stored key" in other.reply.event.text
      doAssert store("has space").event.kind == aeFailed
      doAssert store("").event.kind == aeCompleted
      doAssert "No stored key" in once(plan(base, dtModels, ksStore)).reply.event.text

  proc exercise() =
    if findLaunchExe("curl").len == 0:
      echo "SKIP direct providers (curl unavailable)"
      return
    let server = startProvider()
    let cloud = startProvider()
    local(server, cloud)
    cancelling(server)
    let root = createTempDir("providers-", "")
    defer: removeDir(root)
    let path = getEnv("PATH")
    # Only the fake tools come first. The real credential tool must stay out of reach.
    for tool in ["cat", "env", "tr", "rm", "sleep"]: createSymlink(findLaunchExe(tool), root / tool)
    putEnv("PATH", root)
    stubborn(root)
    remote(root)
    credentials(root)
    putEnv("PATH", path)
    doAssert cloud.hits.load() == 0
    server.stop()
    cloud.stop()
    shutdownProctree()
    echo "direct jobs ok"

  exercise()
