## Antigravity's ACP dialogue, sandbox arguments and sign-in link. No process starts.
when not defined(nimradNoAi):
  import std/[assertions, json, os, strutils, tempfiles]
  import ide/[acpprotocol, antigravity, apiprotocol]

  proc begin(p: var AcpProtocol, prompt = "", session = "", signIn = false, signOut = false,
             effort = ""): JsonNode =
    result = parseJson(p.beginAcp(prompt, if effort.len > 0: "neon" else: "", effort,
      antigravityOptions(AgentTask(session: session), signIn, signOut)))

  proc feed(p: var AcpProtocol, node: JsonNode): JsonNode =
    var chunk = ""
    let line = p.receive($node, chunk)
    result = if line.len > 0: parseJson(line) else: newJNull()

  func answer(request, body: JsonNode): JsonNode =
    result = %*{"jsonrpc": "2.0", "id": request["id"], "result": body}
  func refuse(request: JsonNode, code: int, text: string): JsonNode =
    result = %*{"jsonrpc": "2.0", "id": request["id"], "error": {"code": code, "message": text}}
  func update(session: string, body: JsonNode): JsonNode =
    result = %*{"jsonrpc": "2.0", "method": "session/update",
      "params": {"sessionId": session, "update": body}}

  let init = %*{"protocolVersion": 1}
  let opened = %*{"sessionId": "s-1",
    "models": {"availableModels": [{"modelId": "neon-low"}, {"modelId": "neon-high"},
                                   {"modelId": "neon-pro-low"}]},
    "configOptions": [
      {"id": "model", "category": "model", "type": "select", "currentValue": "neon",
       "options": [{"value": "neon", "name": "Neon"}, {"value": "neon-pro", "name": "Neon Pro"}]},
      {"id": "thought_level", "category": "thought_level", "type": "select", "currentValue": "high",
       "options": [{"value": "low", "name": "Low"}, {"value": "high", "name": "High"}]}]}

  block connecting:
    var p = AcpProtocol()
    var request = p.feed(answer(p.begin(signIn = true), init))
    doAssert request["method"].getStr() == "session/new" and request["params"]["cwd"].getStr() == "/home/w"
    # Signed out: ask once, then open the conversation again.
    request = p.feed(refuse(request, -32000, "Authentication required"))
    doAssert request["method"].getStr() == "authenticate"
    doAssert request["params"]["methodId"].getStr() == "oauth-personal"
    request = p.feed(answer(request, newJObject()))
    doAssert request["method"].getStr() == "session/new"
    doAssert p.feed(answer(request, opened)).kind == JNull
    doAssert p.done and p.error.len == 0 and not p.prompted
    let models = agentModels(p.config)
    doAssert models.len == 2 and models[0].efforts == @["low", "high"] and models[1].efforts == @["low"]

  block cancelledAndRepeatedSignIn:
    var p = AcpProtocol()
    var request = p.feed(answer(p.begin(signIn = true), init))
    request = p.feed(refuse(request, -32000, "Authentication required"))
    var q = p
    discard p.feed(refuse(request, -32800, "Sign-in was cancelled."))
    doAssert p.done and p.error == "Sign-in was cancelled."
    request = q.feed(answer(request, newJObject()))
    doAssert q.feed(refuse(request, -32000, "Authentication required")).kind == JNull
    doAssert q.done and q.signedOut

  block messageWithoutSignIn:
    # A message never opens a browser and is not sent.
    var p = AcpProtocol()
    let request = p.feed(answer(p.begin("hello"), init))
    doAssert p.feed(refuse(request, -32000, "Authentication required")).kind == JNull
    doAssert p.done and p.signedOut and not p.prompted

  block continuing:
    var p = AcpProtocol()
    var request = p.feed(answer(p.begin("hello", session = "s-1", effort = "low"), init))
    doAssert request["method"].getStr() == "session/resume"
    doAssert request["params"]["sessionId"].getStr() == "s-1"
    var q = p
    discard q.feed(refuse(request, -32002, "Session not found: s-1"))
    doAssert q.done and q.error.startsWith("No conversation found") and not q.prompted
    var body = opened.copy()
    body.delete("sessionId")  # Optional when resuming.
    request = p.feed(answer(request, body))
    doAssert request["method"].getStr() == "session/set_config_option"
    body["configOptions"][1]["currentValue"] = %"low"
    request = p.feed(answer(request, body))
    doAssert request["method"].getStr() == "session/prompt" and p.prompted and p.session() == "s-1"
    var chunk = ""
    discard p.receive($update("s-1", %*{"sessionUpdate": "agent_message_chunk",
      "content": {"type": "text", "text": "Hi"}}), chunk)
    doAssert chunk == "Hi"
    # Listing background tasks is harmless. Permission is refused and the reply goes on.
    discard p.feed(update("s-1", %*{"sessionUpdate": "tool_call", "name": "manage_task", "kind": "other"}))
    doAssert not p.done
    let denied = p.feed(%*{"jsonrpc": "2.0", "id": 9, "method": "session/request_permission",
      "params": {"options": [{"kind": "allow_once", "optionId": "a"}]}})
    doAssert denied["result"]["outcome"]["outcome"].getStr() == "cancelled"
    for call in [%*{"name": "run_command", "kind": "execute"}, %*{"title": "Unnamed"}]:
      var stopped = p
      call["sessionUpdate"] = %"tool_call"
      doAssert stopped.feed(update("s-1", call)).kind == JNull
      doAssert stopped.done and "tool" in stopped.error
    discard p.feed(answer(request, %*{"stopReason": "end_turn",
      "usage": {"inputTokens": 12, "outputTokens": 4}}))
    doAssert p.done and p.error.len == 0 and p.input == 12 and p.output == 4

  block signingOut:
    var p = AcpProtocol()
    let request = p.feed(answer(p.begin(signOut = true), init))
    doAssert request["method"].getStr() == "logout"
    doAssert p.feed(answer(request, newJObject())).kind == JNull and p.done and p.error.len == 0

  when defined(linux):
    proc files() =
      let root = createTempDir("agy-", "")
      defer: removeDir(root)
      let folder = root / "antigravity"
      prepareAntigravity(folder)
      let agentFile = folder / "work" / ".agents" / "agents" / "nimrad.md"
      writeFile(agentFile, "")
      prepareAntigravity(folder)  # Every run does this again.
      doAssert getFilePermissions(folder) == {fpUserRead, fpUserWrite, fpUserExec}
      let agent = readFile(agentFile)
      doAssert "excludeDefaultComponents: true" in agent and AgentPrompt in agent

      block sandbox:
        writeFile(root / "agy", "")
        let args = antigravityArgs(folder, root / "agy").join(" ")
        for part in ["--unshare-all", "--clearenv", "--tmpfs /home/u/.gemini/config",
            "--ro-bind " & folder / "work" & " /home/w", "acp --agent nimrad"]:
          doAssert part in args, part
        for part in [getHomeDir() & " ", "/run/user", "bus", "--ro-bind / "]: doAssert part notin args, part

      block links:
        let path = folder / "home" / "link"
        doAssert takeSignInLink(folder) == ""
        for (text, good) in {"http://127.0.0.1:4000/onboarding?login=true": true,
            "https://accounts.google.com/o/oauth2/auth?a=b": true,
            "http://127.0.0.1:4000@example.com/": false, "https://example.com/": false,
            "https://accounts.google.com.example.com/": false, "file:///etc/passwd": false,
            "http://127.0.0.1:1/\nhttps://example.com": false}:
          writeFile(path, text & "\n")
          doAssert takeSignInLink(folder) == (if good: text else: ""), text
          doAssert not fileExists(path)
        createSymlink("/etc/passwd", path)
        doAssert takeSignInLink(folder) == ""
        prepareAntigravity(folder)
        doAssert not symlinkExists(path)

    files()

  echo "tantigravity ok"
