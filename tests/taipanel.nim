when not defined(nimradNoAi):
  ## Targeted headless tests for the native nimvcl AI chat panel (`aipanel.nim`).

  import std/[assertions, os, strutils]
  import nimvcl
  import ide/[acpprotocol, aihttp, aipanel, apiprotocol]

  if not existsEnv("SDL_VIDEO_DRIVER"):
    putEnv("SDL_VIDEO_DRIVER", "offscreen")
  putEnv("SDL_RENDER_DRIVER", "software")

  Application.init()

  proc countCodeBlocks(doc: RichDocument): int =
    result = 0
    for blk in doc.blocks:
      if blk.kind == rbCodeBlock:
        inc result

  block argument_parsing_and_path_validation:
    let empty = parseArguments("")
    doAssert empty.ok
    doAssert empty.args.len == 0

    let blanks = parseArguments("   \t ")
    doAssert blanks.ok
    doAssert blanks.args.len == 0

    let valid = parseArguments("""["--acp", "--model", "alpha beta", ""]""")
    doAssert valid.ok
    doAssert valid.args == @["--acp", "--model", "alpha beta", ""]

    let notArray = parseArguments("""{"flag": true}""")
    doAssert not notArray.ok
    doAssert notArray.error.len > 0

    let nonString = parseArguments("""["--acp", 42]""")
    doAssert not nonString.ok
    doAssert nonString.error.len > 0

    let badJson = parseArguments("""["--unterminated""" )
    doAssert not badJson.ok

    let relPath = validateCommandPath("claude")
    doAssert not relPath.ok
    doAssert "absolute" in relPath.error

    let missingPath = validateCommandPath(getTempDir() / "nimrad-no-such-agent-bin")
    doAssert not missingPath.ok

    let tmpDir = getTempDir() / ("nimrad-aipanel-test-" & $getCurrentProcessId())
    removeDir(tmpDir)
    createDir(tmpDir)
    defer:
      removeDir(tmpDir)
    let fakeExe = tmpDir / "fake-agent"
    writeFile(fakeExe, "#!/bin/sh\n")
    let okPath = validateCommandPath(fakeExe)
    doAssert okPath.ok
    doAssert okPath.path == fakeExe
    let dirErr = validateCommandPath(tmpDir)
    doAssert not dirErr.ok

  block init_has_no_discovery_and_handles_modes_and_requests:
    let host = newForm(nil, 640, 560)
    host.show()
    let chat = newChatPanel(host)
    host.syncMetrics()

    # Zero probes on construction.
    doAssert chat.command.text == ""
    doAssert chat.discoveredCombo.count == 0
    doAssert not chat.stopBtn.enabled
    doAssert chat.sendBtn.enabled
    doAssert not chat.effortCombo.visible
    doAssert not chat.sendBtn.isDefault

    var requests: seq[tuple[prompt, model, effort: string]] = @[]
    var stops = 0
    chat.onRequest = proc(prompt, model, effort: string): bool =
      requests.add((prompt, model, effort))
      result = true
    chat.onStop = proc() =
      inc stops

    # Connect sends an empty prompt.
    chat.connectBtn.onClick(chat.connectBtn)
    doAssert requests.len == 1
    doAssert requests[0].prompt == ""

    # Invalid custom path or invalid JSON args blocks request and reports status.
    chat.command.text = "relative-agent"
    chat.connectBtn.onClick(chat.connectBtn)
    doAssert requests.len == 1
    doAssert "absolute" in chat.statusLabel.caption

    # Nothing to talk to yet: the draft stays and the setup screen asks for a connection.
    chat.command.text = ""
    chat.composer.text = "Hello"
    chat.sendBtn.click()
    doAssert requests.len == 1 and chat.composer.text == "Hello"
    doAssert chat.sendBtn.caption == "Connect" and "Connect an AI" in chat.statusLabel.caption
    var opened = 0
    chat.onSettings = proc() = inc opened
    chat.sendBtn.click()
    doAssert opened == 1 and requests.len == 1 and chat.composer.text == "Hello"
    chat.composer.text = ""
    chat.sendBtn.click()
    doAssert opened == 2, "Connect works without a draft"
    chat.onSettings = nil
    chat.command.text = getAppFilename()
    doAssert chat.sendBtn.caption == "Send"
    chat.arguments.text = "not-json"
    chat.composer.text = "Hello"
    chat.sendBtn.click()
    doAssert requests.len == 1
    doAssert "JSON array" in chat.statusLabel.caption

    doAssert chat.modeControl.count == 3 and chat.selectedMode() == "Edit"
    chat.arguments.text = """["--stdio"]"""
    chat.composer.text = "Explain MainForm"
    chat.sendBtn.click()
    doAssert requests.len == 2
    doAssert requests[1].prompt == "[Edit] Explain MainForm"
    doAssert chat.composer.text == ""

    chat.setMode("Ask")
    chat.composer.text = "Add email validation"
    chat.sendBtn.click()
    doAssert requests.len == 3
    doAssert requests[2].prompt == "[Ask] Add email validation"

    # setConfig updates models and efforts without firing onRequest.
    chat.setConfig(AcpConfig(
      models: @[AcpChoice(id: "m1", name: "Model One"), AcpChoice(id: "m2", name: "Model Two")],
      efforts: @[AcpChoice(id: "low", name: "Low"), AcpChoice(id: "high", name: "High")],
      model: "m1",
      effort: "low"))
    doAssert requests.len == 3
    doAssert chat.modelCombo.count == 2
    doAssert chat.selectedModel() == "m1"
    doAssert chat.effortCombo.visible
    doAssert chat.selectedEffort() == "low"

    # User switching model triggers empty-prompt refresh with the new model id.
    chat.modelCombo.itemIndex = 1
    chat.modelCombo.onSelect(chat.modelCombo)
    doAssert requests.len == 4
    doAssert requests[3].prompt == ""
    doAssert requests[3].model == "m2"
    doAssert requests[3].effort == ""

    # Config with no efforts hides reasoning controls.
    chat.setConfig(AcpConfig(
      models: @[AcpChoice(id: "m2", name: "Model Two")],
      efforts: @[],
      model: "m2",
      effort: ""))
    doAssert not chat.effortCombo.visible
    doAssert chat.selectedEffort() == ""
    doAssert requests.len == 4

    # Keyboard navigation: Enter sends, Shift+Enter inserts newline, Esc stops when busy.
    chat.composer.setFocus()
    chat.composer.text = "Line one"
    var k = keyEnter
    chat.composer.onKeyDown(chat.composer, k, {ssShift})
    doAssert k == keyEnter
    doAssert requests.len == 4

    k = keyEnter
    chat.composer.onKeyDown(chat.composer, k, {})
    doAssert k == Key(0)
    doAssert requests.len == 5
    doAssert requests[4].prompt == "[Ask] Line one"

    chat.setBusy(true, "Streaming")
    doAssert not chat.sendBtn.enabled
    doAssert chat.stopBtn.enabled
    doAssert chat.statusLabel.caption == "Streaming"
    k = keyEscape
    chat.composer.onKeyDown(chat.composer, k, {})
    doAssert k == Key(0)
    doAssert stops == 1
    doAssert chat.stopBtn.visible and not chat.sendBtn.visible
    chat.stopBtn.click()
    doAssert stops == 2

    chat.setBusy(false, "Idle")
    doAssert chat.sendBtn.enabled
    doAssert not chat.stopBtn.enabled
    host.close()

  block streaming_code_blocks_and_bounds:
    let host = newForm(nil, 640, 480)
    host.show()
    let chat = newChatPanel(host)
    host.syncMetrics()

    chat.appendText("Here is Nim:\n\n```nim\necho 1\n")
    doAssert countCodeBlocks(chat.transcript.document) == 1
    chat.appendText("echo 2\n```\n\nDone.")
    let doc = chat.transcript.document
    doAssert countCodeBlocks(doc) == 1
    var foundEcho2 = false
    for blk in doc.blocks:
      if blk.kind == rbCodeBlock and "echo 2" in blk.code:
        foundEcho2 = true
    doAssert foundEcho2

    # Bound transcript memory under sustained streaming output.
    let bigChunk = "0123456789abcdef".repeat(1024) & "\n"
    for _ in 1 .. 30:
      chat.appendText(bigChunk)
    doAssert chat.transcriptTruncated()
    doAssert chat.transcriptText().len <= MaxTranscriptBytes
    doAssert chat.transcript.blockCount <= MaxTranscriptBlocks

    # Single oversized chunk with multi-byte UTF-8 stays valid and bounded.
    chat.clearTranscript()
    let utf8Chunk = "é".repeat((MaxTranscriptBytes div 2) + 50)
    chat.appendText(utf8Chunk)
    doAssert chat.transcriptTruncated()
    doAssert chat.transcriptText().len <= MaxTranscriptBytes
    doAssert chat.transcriptText().len mod 2 == 0

    # Also bound block count across many short messages.
    chat.clearTranscript()
    doAssert not chat.transcriptTruncated()
    for i in 1 .. (MaxTranscriptBlocks + 20):
      chat.appendMessage("Assistant", "msg " & $i)
    doAssert chat.transcript.blockCount <= MaxTranscriptBlocks
    doAssert chat.transcriptTruncated()
    host.close()

  block on_demand_discovery:
    let host = newForm(nil, 640, 480)
    host.show()
    let chat = newChatPanel(host)
    host.syncMetrics()

    # Fake PATH entry so discovery is deterministic and never probes real agents.
    let tmpDir = getTempDir() / ("nimrad-discover-" & $getCurrentProcessId())
    removeDir(tmpDir)
    createDir(tmpDir)
    defer:
      removeDir(tmpDir)
    let fakeBin = tmpDir / "nimrad-fake-acp-agent".addFileExt(ExeExt)
    writeFile(fakeBin, "#!/bin/sh\n")
    setFilePermissions(fakeBin, {fpUserRead, fpUserWrite, fpUserExec})
    let oldPath = getEnv("PATH")
    putEnv("PATH", tmpDir & PathSep & oldPath)
    defer:
      putEnv("PATH", oldPath)

    let found = chat.discover(["nimrad-fake-acp-agent", "nimrad-missing-acp-agent"])
    doAssert found.len == 1
    doAssert found[0].id == fakeBin
    doAssert chat.discoveredCombo.count == 1
    doAssert chat.command.text == fakeBin
    host.close()

  block direct_providers:
    let host = newForm(nil, 640, 560)
    host.show()
    let chat = newChatPanel(host)
    host.syncMetrics()
    doAssert not chat.directMode() and chat.command.visible and not chat.usage.parent.visible
    var requests = 0
    chat.onRequest = proc(prompt, model, effort: string): bool =
      inc requests
      result = false
    proc choose(index: int) =
      chat.provider.itemIndex = index
      chat.provider.onSelect(chat.provider)
    proc visit(base: string) =
      chat.apiUrl.text = base
      chat.apiUrl.onChange(chat.apiUrl)
    choose(1)
    doAssert chat.directMode() and chat.apiKind() == akOpenAi and chat.usage.parent.visible
    doAssert not chat.command.parent.visible
    # The first suggestion is a local server without a key, and spending starts at zero.
    doAssert parseEndpoint(chat.apiUrl.text).value.local
    doAssert KeySource(chat.auth.itemIndex) == ksNone
    doAssert chat.budget.text == "0" and not chat.readTools.checked
    chat.setApiModels(@[
      ApiModel(id: "a", name: "A", priceIn: 1.5, priceOut: 3, efforts: @["low", "high"]),
      ApiModel(id: "b", name: "B", priceIn: -1, priceOut: -1)])
    doAssert chat.selectedModel() == "a" and chat.priceIn.text == "1.5" and chat.priceOut.text == "3"
    doAssert chat.effortCombo.visible and chat.selectedEffort() == ""
    # Prices, efforts and models never carry over to another model or endpoint.
    chat.modelCombo.itemIndex = 1
    chat.modelCombo.onSelect(chat.modelCombo)
    doAssert chat.priceIn.text == "" and chat.priceOut.text == "" and not chat.effortCombo.visible
    chat.priceIn.text = "9"
    visit("https://proxy.example/v1")
    doAssert chat.selectedModel() == "" and chat.priceIn.text == ""
    doAssert KeySource(chat.auth.itemIndex) == ksStore
    for (index, kind) in [(2, akAnthropic), (3, akGemini)]:
      choose(index)
      doAssert chat.apiKind() == kind and chat.apiUrl.text == DefaultBase[kind]
      doAssert KeySource(chat.auth.itemIndex) != ksNone
    # A refused prompt stays in the composer and says why, once.
    chat.setApiModels(@[ApiModel(id: "a", name: "A", priceIn: -1, priceOut: -1)])
    chat.setBusy(false, "Reason")
    chat.composer.text = "test"
    for i in 0..1: chat.submitPrompt()
    doAssert requests == 2 and chat.composer.text == "test" and chat.transcriptText().count("Reason") == 1
    # The Options dialog borrows the settings and gives them back. Cancel restores the limits.
    let page = newPanel(nil)
    let budget = chat.budget.text
    let limits = chat.currentLimits()
    chat.lendSettings(true)
    chat.setupView.parent = page
    doAssert chat.transcript.visible and chat.provider.parent.parent.visible
    chat.budget.text = "9"
    chat.restoreLimits(limits)
    chat.lendSettings(false)
    doAssert chat.setupView.parent == chat.root and chat.budget.text == budget
    doAssert chat.transcript.visible and not chat.provider.parent.parent.visible
    # Dollars are only for what is billed by use.
    chat.provider.itemIndex = 4
    chat.provider.onSelect(chat.provider)
    chat.setAccount("your Claude Pro plan")
    doAssert not chat.budget.parent.visible
    chat.showLimits([PlanLimit(name: "5 h", used: 80)])
    doAssert chat.planLabel.caption == "5 h 80%" and not chat.planLabel.muted
    chat.setAccount("Claude Code with the API key from X")
    doAssert chat.budget.parent.visible and chat.planLabel.caption == ""
    chat.provider.itemIndex = 3
    chat.provider.onSelect(chat.provider)
    chat.setApiModels(@[ApiModel(id: "a", name: "A", priceIn: -1, priceOut: -1)])
    # An answer in Ask can offer to send the same message in Edit. A draft is kept.
    chat.setBusy(false, "Ready")
    chat.setMode("Ask")
    chat.offerEdit("add a field")
    doAssert chat.editBtn.parent.visible
    let sent = requests
    chat.composer.text = "a draft"
    chat.editBtn.click()
    doAssert requests == sent and chat.composer.text == "a draft" and chat.selectedMode() == "Ask"
    chat.composer.text = ""
    chat.editBtn.click()
    doAssert requests == sent + 1 and chat.selectedMode() == "Edit" and not chat.editBtn.parent.visible
    # Attached items can be removed one by one.
    chat.references.text = "@file src/a.nim\n@selection"
    host.syncMetrics()
    var chip: Button = nil
    for child in chat.contextBtn.parent.parent.controls:
      if child of Panel:
        for inner in Panel(child).controls:
          if inner of Button and Button(inner).caption == "a.nim ×": chip = Button(inner)
    doAssert chip != nil and chip.visible
    chip.click()
    doAssert chat.references.text == "@selection" and not chat.changeShown()
    proc button(caption: string): Button =
      result = nil
      for child in chat.contextBtn.parent.parent.controls:
        if child of Panel:
          for inner in Panel(child).controls:
            if inner of Button and Button(inner).caption == caption: result = Button(inner)
    var files: seq[string] = @[]
    for i in 1..7: files.add("@file src/f" & $i & ".nim")
    chat.references.text = files.join("\n")
    var more: Button = nil
    for child in Panel(chip.parent).controls:
      if child of Button and Button(child).caption.startsWith("+"): more = Button(child)
    doAssert more != nil and more.visible and "f7.nim" in more.hint and not chat.inspector.visible
    let hidden = 7 - int(more.tag)
    doAssert hidden >= 2 and more.caption == "+" & $hidden
    more.click()
    doAssert chat.inspector.visible
    button("f1.nim ×").click()
    doAssert more.caption == "+" & $(hidden - 1)
    chat.references.text = files[^1]
    doAssert not more.visible and button("f7.nim ×") != nil
    chat.inspector.visible = false
    chat.references.text = "@selection"
    chat.setCheckpoint(true)
    doAssert chat.changeShown()
    for (name, kind, base) in [("Anthropic", akAnthropic, "https://api.anthropic.com/v1"),
        ("OpenRouter", akOpenAi, "https://openrouter.ai/api/v1"), ("", akOpenAi, "http://localhost:11434/v1")]:
      chat.chooseService(name)
      doAssert chat.apiKind() == kind and chat.apiUrl.text == base
    choose(0)
    requests = 0
    doAssert not chat.directMode() and chat.command.parent.visible
    doAssert requests == 0
    host.close()

  Application.shutdown()
  echo "taipanel passed"
