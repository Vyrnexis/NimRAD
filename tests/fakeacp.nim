## Offline ACP fixture. Run inside the real sandbox with a private sentinel.
import std/[assertions, json, os, posix, strutils]

proc respond(packet: JsonNode) =
  echo $packet
  stdout.flushFile()

proc fakeAgent*() =
  ## Never connect to a provider. Exercise both sandbox and protocol denials.
  doAssert getEnv("NIMRAD_TEST_CREDENTIAL") == ""
  doAssert getCurrentDir() == "/"
  doAssert not fileExists(paramStr(2))
  doAssert not fileExists("/bin/sh")
  doAssert posix.socket(AF_INET, SOCK_STREAM, 0) == INVALID_SOCKET
  doAssert posix.fork() == -1
  var file: File = nil
  doAssert not open(file, paramStr(2), fmWrite)
  doAssert not open(file, "/forbidden", fmWrite)
  var model = "first"
  var effort = "low"
  for line in stdin.lines():
    let message = parseJson(line)
    let id = message["id"]
    var response = newJObject()
    case message["method"].getStr()
    of "initialize":
      doAssert not message["params"]["clientCapabilities"]["terminal"].getBool()
      response["protocolVersion"] = %1
    of "session/new", "session/set_config_option":
      if message["method"].getStr() == "session/new":
        doAssert message["params"]["cwd"].getStr() == "/"
        doAssert message["params"]["mcpServers"].len == 0
        response["sessionId"] = %"sandbox"
      elif message["params"]["configId"].getStr() == "model":
        model = message["params"]["value"].getStr()
        effort = "minimal"
      else:
        effort = message["params"]["value"].getStr()
      let choices = if model == "first": %*[{"value":"low","name":"Low"}]
                    else: %*[{"value":"minimal","name":"Minimal"},{"value":"max","name":"Max"}]
      response["configOptions"] = %*[
        {"type":"select","category":"model","id":"model","currentValue":model,
          "options":[{"value":"first","name":"First"},{"value":"second","name":"Second"}]},
        {"type":"select","category":"thought_level","id":"effort","currentValue":effort,
          "options":choices}]
    of "session/prompt":
      for meth in ["fs/write_text_file", "terminal/create"]:
        respond(%*{"jsonrpc":"2.0","method":meth,"params":{},"id":"blocked"})
        doAssert parseJson(stdin.readLine())["error"]["code"].getInt() == -32601
      let prompt = message["params"]["prompt"][0]["text"].getStr()
      if prompt.startsWith("[Chat] check attachment"):
        doAssert prompt.endsWith("@file attached.txt\ninspected value\n")
      if prompt == "oversize":
        echo newString(65537)
        stdout.flushFile()
        return
      let hang = prompt == "hang" or prompt.startsWith("[Ask] hang") or prompt.startsWith("[Chat] hang")
      let chat = not hang and "NIMRAD_CHANGE" in prompt and
        (prompt.startsWith("[Chat]") or (prompt.startsWith("[Edit]") and "@form " in prompt))
      if prompt.startsWith("[Design]") or (chat and not prompt.startsWith("[Chat] explain") and
          not prompt.startsWith("[Chat] code only") and "@form " in prompt):
        doAssert "@form " in prompt and "Customer draft" in prompt and "# unsaved" in prompt
        let event = if "invalid event" in prompt: "onImaginary" else: "onChange"
        var props = %*{"left":32, "top":(if "move down" in prompt: 116 else: 76),
                       "width":180, "height":28}
        props[event] = %"emailChanged"
        let proposal = (if chat: "NIMRAD_CHANGE\n" else: "") & $(%*{"edits":[{"add":"Edit","parent":"Form1","name":"emailEdit",
                                      "props":props}]})
        respond(%*{"jsonrpc":"2.0","method":"session/update","params":{
          "sessionId":"sandbox","update":{"sessionUpdate":"agent_message_chunk",
          "content":{"type":"text","text":proposal}}}})
        response["stopReason"] = %"end_turn"
        respond(%*{"jsonrpc":"2.0","id":id,"result":response})
        continue
      if prompt.startsWith("[Edit]") or (chat and prompt.startsWith("[Chat] code only")):
        let patch = if chat:
                      "\nNIMRAD_CHANGE\r\n```json\n" &
                        $(%*[{"path":"unit1.nim","old":"# unsaved","new":"# updated"}]) & "\n```"
                    else: $(%*[{"path":"task.nim","old":"before","new":"after"}])
        respond(%*{"jsonrpc":"2.0","method":"session/update","params":{
          "sessionId":"sandbox","update":{"sessionUpdate":"agent_message_chunk",
          "content":{"type":"text","text":patch}}}})
        response["stopReason"] = %(if prompt.startsWith("[Edit] truncate"): "max_tokens" else: "end_turn")
        respond(%*{"jsonrpc":"2.0","id":id,"result":response})
        continue
      for i in 0..<100:
        respond(%*{"jsonrpc":"2.0","method":"session/update","params":{
          "sessionId":"sandbox","update":{"sessionUpdate":"agent_message_chunk",
          "content":{"type":"text","text": if i == 0: model & "/" & effort else: "."}}}})
        if hang:
          while true: sleep(1000)
      response["stopReason"] = %"end_turn"
    else: quit(1)
    respond(%*{"jsonrpc":"2.0","id":id,"result":response})

when isMainModule:
  if paramCount() == 2 and paramStr(1) == "fixture":
    fakeAgent()
