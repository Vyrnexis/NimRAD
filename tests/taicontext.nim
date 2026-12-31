## Drive the actual panel and a local MCP connection with real folder trust.
when defined(checkAiTrust):
  static: doAssert not defined(nimradTrustAll)

when defined(linux) and not defined(nimradNoAi):
  import std/[assertions, json, net, os, strutils, tempfiles]
  import nimvcl
  import ide/[aicontext, aimcp, aipanel, ideconfig, mainform, messages, messagespanel,
              session, trustcmds, uniteditor]

  proc exercise() =
    let root = createTempDir("context-", "")
    defer: removeDir(root)
    let prefs = root / "settings.json"
    var settings = defaultSettings()
    settings.lspEnabled = false
    doAssert settings.saveSettings(prefs)
    Application.init()
    let ide = newIdeForm(settingsFile = prefs)
    ide.trustUnknown = false
    ide.askSave = proc(name: string): SaveChoice = scDiscard
    ide.showWindow(1000, 700)
    let folder = root / "Demo"
    doAssert ide.newApplication(folder, "Demo")
    doAssert ide.mcpClient == nil and ide.mcpTimer == nil
    let ed = ide.activeEditor()
    let files = ed.watchedFiles()
    let path = relativePath(files[0], folder)
    let form = relativePath(files[1], folder)
    let original = readFile(files[0])
    ed.code.selectAll()
    ed.code.pasteText("proc freshName*() = discard\nfreshName()\n# freshName\nlet s = \"freshName\"")
    doAssert ed.code.modified
    ed.code.select((1, 0), (1, 9))
    doAssert ide.readTool("get_selection") == ""
    ide.settings.aiEnabled = true
    ide.saveSettings()
    ide.applyPrivacy()
    var chat = ide.chat
    ide.chatItem.click()
    chat.inspector.visible = true
    ide.trustFolder(folder, false)
    chat.mcpBtn.onClick(chat.mcpBtn)
    doAssert ide.mcpClient == nil and ide.readTool("get_selection") == ""
    ide.trustFolder(folder)
    chat.references.text = "@selection\n@symbol fresh_name"
    chat.inspectBtn.click()
    doAssert "proc freshName" in chat.preview.text
    doAssert original == readFile(files[0])
    chat.references.text = "@selection"
    doAssert chat.inspected.len == 0
    chat.inspectBtn.click()
    doAssert "proc freshName" notin chat.preview.text
    chat.command.text = getAppFilename()
    chat.composer.text = "explain"
    ide.askAgentLaunch = proc(details: string): bool =
      doAssert "inspected context" in details
      ed.code.select((1, 0), (1, 5))
      result = true
    chat.submitPrompt()
    doAssert ide.chatJob == nil and chat.composer.text == "explain"
    ed.code.select((1, 0), (1, 9))
    ed.code.insertAt((3, 19), "\n# -----BEGIN PRIVATE KEY-----\n# MIIhidden\n# -----END PRIVATE KEY-----")
    ed.code.select((5, 2), (5, 11))
    doAssert ide.readTool("get_selection") == ""
    doAssert ide.readTool("search_text", "MII") == "[no matches]"
    ed.code.select((1, 0), (1, 9))
    writeFile(folder / "empty.txt", "")
    doAssert ide.inspectContext("@file empty.txt\n@diagnostics").ok
    doAssert parseJson(ide.readTool("component_schema", "StringGrid")).hasKey("events")
    let hidden = folder / "hidden.nim"
    writeFile(hidden, "proc invisible() = discard")
    writeFile(folder / ".env", "secret")
    writeFile(folder / ".aiignore", "hidden*\n")
    createSymlink(prefs, folder / "escape.nim")
    ide.messages.msgs = @[Message(file: files[0], line: 1, text: "visible diagnostic"),
      Message(file: hidden, line: 2, text: "ignored diagnostic")]
    let listing = ide.readTool("list_files")
    doAssert path in listing and form in listing and folder notin listing
    writeFile(folder / ".aiignore", "hidden*\n" & path & "\n")
    doAssert path notin ide.readTool("list_files")
    writeFile(folder / ".aiignore", "hidden*\n")
    var found = 0
    for (refText, expected) in [("@file " & path, "proc freshName"),
        ("@symbol fresh_name", "proc freshName"), ("@selection", "freshName"),
        ("@references freshName", ":2 freshName()"), ("@diagnostics", "visible diagnostic"),
        ("@schema Button", "onClick"), ("@form " & form, "components"),
        ("@search discard", "proc freshName")]:
      let context = ide.inspectContext(refText)
      doAssert context.ok and expected in context.text, refText & " " & context.text[0..<min(80,context.text.len)]
      inc found
    echo "retrieval ", found, "/8"
    doAssert ide.readTool("find_references", "freshName").count("freshName") == 2
    doAssert "ignored" notin ide.readTool("get_diagnostics")
    doAssert not ide.inspectContext("@selection\n@file hidden.nim").ok
    var allow = false
    ide.askMcp = proc(details: string): bool =
      doAssert "PID " in details and "fixture" in details and folder in details
      result = allow
    proc tick() =
      let timer = ide.mcpTimer
      doAssert timer != nil
      timer.onTimer(timer)
    proc connect(): Socket =
      chat.mcpBtn.onClick(chat.mcpBtn)
      doAssert ide.mcpClient != nil
      result = newSocket(AF_UNIX, SOCK_STREAM, IPPROTO_IP)
      result.connectUnix(ide.mcpClient.path)
      tick()
    proc sendRequest(socket: Socket, meth: string, params: JsonNode) =
      socket.send($(%*{"jsonrpc":"2.0","id":1,"method":meth,"params":params}) & "\n")
      tick()
    proc response(socket: Socket): JsonNode =
      tick()
      result = parseJson(socket.recvLine(timeout = 2000, maxLength = 100000))
    proc call(socket: Socket, tool: string, args = newJObject()): JsonNode =
      socket.sendRequest("tools/call", %*{"name":tool,"arguments":args})
      result = socket.response()
    let init = %*{"protocolVersion":"2025-06-18","clientInfo":{"name":"fixture","version":"1"}}
    let denied = connect()
    doAssert denied.call("get_selection").hasKey("error")
    denied.sendRequest("initialize", init)
    doAssert ide.mcpClient == nil and ide.mcpTimer == nil
    denied.close()
    allow = true
    for action in ["disconnect", "trust", "manual", "disable", "switch"]:
      let socket = connect()
      doAssert socket.call("get_selection").hasKey("error")
      socket.sendRequest("initialize", init)
      doAssert socket.response()["result"].hasKey("capabilities")
      socket.send("""{"jsonrpc":"2.0","method":"notifications/initialized"}""" & "\n")
      tick()
      socket.sendRequest("tools/list", newJObject())
      let tools = socket.response()["result"]["tools"]
      doAssert tools.len == ReadTools.len
      for entry in tools: doAssert entry["annotations"]["readOnlyHint"].getBool()
      doAssert "freshName" in $socket.call("get_selection")
      doAssert "proc freshName" in $socket.call("read_symbol", %*{"name":"freshName"})
      doAssert socket.call("edit_code")["result"]["isError"].getBool()
      for file in ["hidden.nim", "escape.nim", "../settings.json", ".env"]:
        doAssert socket.call("read_file", %*{"path":file})["result"]["isError"].getBool()
      writeFile(folder / ".aiignore", path & "\nhidden*\n")
      doAssert socket.call("get_selection")["result"]["isError"].getBool()
      doAssert "proc freshName" notin $socket.call("read_symbol", %*{"name":"freshName"})
      writeFile(folder / ".aiignore", "hidden*\n")
      case action
      of "disconnect":
        socket.close()
        tick()
      of "trust":
        ide.trustFolder(folder, false)
        ide.trustFolder(folder)
      of "manual": chat.mcpBtn.onClick(chat.mcpBtn)
      of "disable":
        ide.settings.aiEnabled = false
        ide.applyPrivacy()
        ide.settings.aiEnabled = true
        ide.applyPrivacy()
        chat = ide.chat
        ide.chatItem.click()
      else: doAssert ide.newApplication(root / "Other", "Other")
      doAssert ide.mcpClient == nil and ide.mcpTimer == nil
      if action != "disconnect":
        doAssert socket.recv(1, timeout = 2000) == ""
        socket.close()
    ide.close()

  exercise()
