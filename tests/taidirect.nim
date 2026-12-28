## Direct providers through the full IDE. Local requests reach a loopback server.
## Remote ones reach a recording stand-in for curl, never the network.
when not defined(nimradNoAi) and defined(posix):
  import std/[assertions, atomics, base64, monotimes, os, strutils, tempfiles, times]
  import nimvcl
  import ide/[aibackend, aicontext, aihttp, aipanel, apiprotocol, ideconfig, ideform, mainform,
              session, trustcmds]
  import fakeprovider

  when defined(checkAiTrust):
    static: doAssert not defined(nimradTrustAll)

  const
    Remote = "https://api.openai.com/v1"
    Head = "HTTP/1.1 200 OK\r\n\r\n"
    Text = "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"remote reply\"},\"finish_reason\":\"stop\"}]}\n\n"
    Usage = "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":10}}\n\n"
    Done = "data: [DONE]\n\n"

  proc script(path, body: string) =
    writeFile(path, "#!/bin/sh\n" & body)
    setFilePermissions(path, {fpUserRead, fpUserWrite, fpUserExec})

  proc exercise() =
    let root = createTempDir("direct-", "")
    defer: removeDir(root)
    let bin = root / "bin"
    createDir(bin)
    let path = getEnv("PATH")
    # Never touch the real credential store, whatever this test does.
    script(bin / "secret-tool", "f=" & quoteShell(root / "stored") & "\necho \"$@\" >> " &
      quoteShell(root / "tool") &
      "\ncase $1 in store) cat > $f;; lookup) cat $f 2>/dev/null || exit 1;; clear) rm -f $f;; esac\n")
    putEnv("PATH", bin & PathSep & path)
    delEnv("OPENAI_API_KEY")
    let prefs = root / "settings.json"
    var settings = defaultSettings()
    settings.lspEnabled = false
    settings.aiEnabled = true
    doAssert settings.saveSettings(prefs)
    Application.init()
    let ide = newIdeForm(settingsFile = prefs)
    ide.trustUnknown = false
    ide.showWindow(1000, 700)
    let folder = root / "Demo"
    doAssert ide.newApplication(folder, "Demo")
    ide.applyPrivacy()
    let chat = ide.chat
    ide.chatItem.click()
    let server = startProvider()

    var asked: seq[string] = @[]
    var allow = true
    var during: proc() = nil
    ide.askAgentLaunch = proc(details: string): bool =
      asked.add(details)
      if during != nil: during()
      result = allow
    ide.askKey = proc(origin: string, key: var string): bool =
      doAssert origin == "https://proxy.example"
      key = "typed-key-321"
      result = true

    var slowest = 0'i64
    proc pump(untilText = "") =
      let deadline = getMonoTime() + initDuration(seconds = 15)
      while ide.chatJob != nil or chat.localJob != nil:
        doAssert getMonoTime() < deadline, chat.statusLabel.caption
        let start = getMonoTime()
        Application.processMessages(0)
        slowest = max(slowest, (getMonoTime() - start).inMicroseconds)
        if untilText.len > 0 and untilText in chat.transcriptText(): return
        sleep(1)
      doAssert untilText.len == 0, chat.statusLabel.caption
      doAssert ide.chatTimer == nil and not ide.ai.active()

    proc useEndpoint(base: string) =
      chat.apiUrl.text = base
      if chat.apiUrl.onChange != nil: chat.apiUrl.onChange(chat.apiUrl)

    proc connect(base: string) =
      useEndpoint(base)
      chat.requestRefresh()
      pump()

    proc send(prompt: string) =
      chat.composer.text = prompt
      chat.submitPrompt()
      pump()

    # Choosing a provider probes nothing and needs trust before anything runs.
    chat.provider.itemIndex = 1
    chat.provider.onSelect(chat.provider)
    doAssert chat.directMode() and server.hits.load() == 0 and asked.len == 0
    ide.trustFolder(folder, false)
    connect(server.base("plain"))
    doAssert asked.len == 0 and server.hits.load() == 0
    ide.trustFolder(folder)
    allow = false
    connect(server.base("plain"))
    doAssert asked.len == 1 and server.hits.load() == 0
    allow = true

    # Local requests: labelled, free of charge and with reported usage.
    connect(server.base("plain"))
    doAssert "LOCAL" in asked[^1] and "local server" in asked[^1]
    doAssert chat.selectedModel() == "small" and chat.apiModel("big:cloud").forwarded
    send("hello")
    doAssert "local réply" in chat.transcriptText(), chat.statusLabel.caption
    doAssert "No tools" in asked[^1] and "No charge" in asked[^1]
    doAssert "7 in, 3 out" in chat.statusLabel.caption and ide.aiLedger.spent == 0
    let savedId = chat.conversation.history.id
    connect(server.base("nousage"))
    send("hello")
    doAssert "usage unavailable" in chat.statusLabel.caption

    # A server without models says what to do next, and nothing can be sent.
    connect(server.base("empty"))
    doAssert "ollama pull" in chat.statusLabel.caption and not chat.ready()

    # A model the local server forwards counts as remote, so the $0 budget stops it.
    connect(server.base("plain"))
    var hits = server.hits.load()
    var prompts = asked.len
    chat.modelCombo.selectedValue = "big:cloud"
    chat.modelCombo.onSelect(chat.modelCombo)
    send("hello")
    doAssert asked.len == prompts and server.hits.load() == hits
    doAssert "budget" in chat.statusLabel.caption and chat.composer.text == "hello"
    chat.budget.text = "1"
    send("hello")
    doAssert "REMOTE" in asked[^1] and "COST UNKNOWN" in asked[^1]
    doAssert "BILLING SOURCE CHANGES" in asked[^1] and ide.aiLedger.unpriced == 1
    doAssert "No other provider" notin chat.statusLabel.caption
    chat.budget.text = "0"

    # Attached text that changed is shown again before it can be sent.
    chat.modelCombo.selectedValue = "small"
    chat.modelCombo.onSelect(chat.modelCombo)
    writeFile(folder / "note.txt", "first")
    chat.references.text = "@file note.txt"
    chat.inspected = ide.inspectContext("@file note.txt").text
    writeFile(folder / "note.txt", "second")
    prompts = asked.len
    send("read it")
    doAssert asked.len == prompts and "context changed" in chat.statusLabel.caption
    doAssert "second" in chat.preview.text and chat.composer.text == "read it"
    send("read it")
    doAssert asked.len == prompts + 1 and "inspected context" in asked[^1]
    chat.references.text = ""

    # Tools: offered only on request, one approval, logged and policy checked.
    writeFile(folder / "attached.txt", "inspected value")
    connect(server.base("tools"))
    discard server.requests()
    send("look")
    doAssert "not offered" in chat.statusLabel.caption or "tool" in chat.statusLabel.caption
    doAssert "\"tools\"" notin server.requests()[^1]
    chat.readTools.checked = true
    prompts = asked.len
    send("look")
    doAssert asked.len == prompts + 1 and "Read tools allowed" in asked[^1]
    var sent = server.requests()
    doAssert sent.len == 2 and "\"tools\"" in sent[0] and "inspected value" notin sent[0]
    doAssert "inspected value" in sent[1], chat.statusLabel.caption
    doAssert "read_file" in chat.transcriptText() and "local réply" in chat.transcriptText()
    connect(server.base("deny"))
    send("look")
    doAssert "denied or unavailable" in chat.transcriptText()
    connect(server.base("loop"))
    hits = server.hits.load()
    send("look")
    doAssert "limit" in chat.statusLabel.caption and server.hits.load() == hits + 8
    # Without project access, an edit carries no read tools.
    connect(server.base("plain"))
    discard server.requests()
    chat.modeControl.itemIndex = 2
    chat.readTools.checked = false
    writeFile(folder / "task.nim", "discard")
    chat.references.text = "@file task.nim"
    chat.inspectBtn.onClick(chat.inspectBtn)
    send("edit")
    sent = server.requests()
    doAssert sent.len == 1 and "\"tools\"" notin sent[0], chat.statusLabel.caption
    chat.references.text = ""

    # With it, a file that the model read can change after a review.
    connect(server.base("propose"))
    discard server.requests()
    chat.modeControl.itemIndex = 4
    chat.readTools.checked = true
    writeFile(folder / "task.nim", "let oldName = 1\n")
    var reviewed = 0
    ide.reviewChanges = proc(review: ChangeReview): bool =
      inc reviewed
      doAssert readFile(folder / "task.nim") == "let oldName = 1\n"
      result = true
    send("rename it")
    sent = server.requests()
    doAssert sent.len == 2 and "\"tools\"" in sent[0] and reviewed == 1, chat.statusLabel.caption
    doAssert readFile(folder / "task.nim") == "let newName = 1\n"
    doAssert "I will rename it." in chat.transcriptText() and "NIM" notin chat.transcriptText()
    doAssert "Review before applying" in asked[^1] and "Read tools allowed" in asked[^1]
    chat.modeControl.itemIndex = 0
    chat.readTools.checked = false

    # Pictures reach only a model that takes them, once each, after they were on show.
    let mockup = root / "secret name.png"
    writeFile(mockup, newImage(3000, 40, rgb(200, 30, 30)).encode(ifPng))
    var seen = ""
    ide.pickFile = proc(title: string, filters: seq[(string, string)]): string = mockup
    ide.reviewPicture = proc(encoded, about: string): bool =
      seen = encoded
      result = allow
    proc attachOne() =
      chat.onAttach("picture file")
      pump()
    connect(server.base("blind"))
    discard server.requests()
    prompts = asked.len
    attachOne()
    send("what is it")
    doAssert "does not accept pictures" in chat.statusLabel.caption and server.requests().len == 0
    connect(server.base("plain"))
    discard server.requests()
    prompts = asked.len
    if chat.pictures.len == 0: attachOne()
    send("what is it")
    doAssert "does not say whether" in chat.statusLabel.caption and asked.len == prompts
    doAssert server.requests().len == 0 and chat.pictures.len == 1
    chat.acceptsPictures.checked = true
    allow = false
    send("what is it")
    doAssert asked.len == prompts + 1 and server.requests().len == 0 and chat.pictures.len == 1
    allow = true
    send("what is it")
    sent = server.requests()
    doAssert sent.len == 1 and "data:image/png;base64," & seen in sent[0], chat.statusLabel.caption
    doAssert imageFromMemory(decode(seen)).width == 1568 and "secret name" notin sent[0]
    doAssert "1 picture" in asked[^1] and "1568×" in asked[^1] and "LOCAL" in asked[^1], asked[^1]
    doAssert chat.pictures.len == 0 and not chat.offerFollowups
    send("and now")
    sent = server.requests()
    doAssert sent.len == 1 and "image_url" notin sent[0], chat.statusLabel.caption & $sent.len
    for path in walkDirRec(root):    # Not kept in the chat history either.
      if path != mockup: doAssert seen[0..199] notin readFile(path), path
    allow = false
    attachOne()
    doAssert chat.pictures.len == 0
    allow = true
    # Turning trust off drops what was attached.
    attachOne()
    doAssert chat.pictures.len == 1
    ide.trustFolder(folder, false)
    doAssert chat.pictures.len == 0
    ide.trustFolder(folder)
    chat.acceptsPictures.checked = false

    # Trust revoked between two tool turns: the results are never sent.
    connect(server.base("loop"))
    chat.readTools.checked = true
    chat.composer.text = "look"
    discard server.requests()
    chat.clearTranscript()
    doAssert not chat.readTools.checked  # Only a click is remembered.
    chat.exploreItem.click()
    chat.submitPrompt()
    pump("read_file")
    ide.trustFolder(folder, false)
    doAssert ide.chatJob == nil and ide.chatTimer == nil and not ide.ai.active()
    hits = server.hits.load()
    for i in 0..30:
      Application.processMessages(0)
      sleep(1)
    doAssert server.hits.load() == hits
    ide.trustFolder(folder)
    # The same when another window revokes it, before the next periodic check.
    doAssert not chat.readTools.checked
    chat.clearTranscript()
    chat.exploreItem.click()
    chat.composer.text = "look"
    discard server.requests()
    chat.submitPrompt()
    pump("read_file")
    var other = loadSettings(prefs)
    other.setTrust(folder, false)
    doAssert other.saveSettings(prefs)
    hits = server.hits.load()
    pump()
    doAssert server.hits.load() <= hits + 1 and "limit" notin chat.statusLabel.caption
    ide.trustFolder(folder)
    chat.readTools.checked = false

    # The context menu attaches the open unit and form with their current text.
    chat.references.text = ""
    chat.onAttach("@file")
    doAssert chat.references.text.startsWith("@file ") and chat.inspected.len > 0
    chat.onAttach("design")
    doAssert chat.references.text.startsWith("@form ") and "\n@file " in chat.references.text
    chat.references.text = ""
    # Every fact that needs consent comes before the part the dialog folds away.
    let shown = asked[^1].split("\n\n", 1)
    doAssert shown.len == 2 and "LOCAL" in shown[0] and "Billing" in shown[0] and "Model" in shown[0]
    doAssert "Read tools allowed" in shown[0] and "Endpoint" in shown[1]

    # Offline resume works without any usable provider. A fork carries only
    # the exact approved extract to a different origin and billing source.
    doAssert savedId.len > 0
    chat.provider.itemIndex = 0
    chat.provider.onSelect(chat.provider)
    chat.command.text = ""
    let beforeLocal = server.hits.load()
    send("/clear")
    send("/resume " & savedId)
    doAssert not chat.ready() and chat.conversation.history.id == savedId
    send("/fork 1")
    send("/compact approved excerpt")
    doAssert server.hits.load() == beforeLocal
    chat.provider.itemIndex = 1
    chat.provider.onSelect(chat.provider)

    # Remote requests. The key and the project text travel only on curl's stdin.
    putEnv("OPENAI_API_KEY", "test-key-123")
    script(bin / "curl", "d=" & quoteShell(root) & "\necho run >> $d/runs\ncat > $d/config\n" &
      "echo \"$@\" > $d/args\ncat $d/reply\n")
    proc runs(): int =
      result = if fileExists(root / "runs"): readFile(root / "runs").countLines() - 1 else: 0
    writeFile(root / "reply", Head & """{"data":[{"id":"gpt-test"}]}""")
    connect(Remote)
    doAssert runs() == 1 and "REMOTE" in asked[^1] and "OPENAI_API_KEY" in asked[^1]
    doAssert "test-key-123" notin asked.join("\n") and "test-key-123" notin readFile(root / "args")
    doAssert "Bearer test-key-123" in readFile(root / "config")
    # A $0 budget refuses priced and unpriced requests before asking.
    prompts = asked.len
    send("hello")
    doAssert "budget" in chat.statusLabel.caption and asked.len == prompts and runs() == 1
    chat.priceIn.text = "1"
    chat.priceOut.text = "2"
    send("hello")
    doAssert "Over budget" in chat.statusLabel.caption and asked.len == prompts and runs() == 1
    chat.budget.text = "0.05"
    chat.maxOutput.text = "1000"
    writeFile(root / "reply", Head & Text & Usage & Done)
    let unpriced = ide.aiLedger.unpriced
    allow = false
    send("hello")
    doAssert runs() == 1 and "approved excerpt" notin readFile(root / "config")
    doAssert "approved excerpt" in asked[^1] and "BILLING SOURCE CHANGES" in asked[^1]
    allow = true
    send("hello")
    doAssert "approved excerpt" in readFile(root / "config")
    doAssert "remote reply" in chat.transcriptText(), chat.statusLabel.caption
    doAssert "BILLING SOURCE CHANGES" in asked[^1] and "Estimated maximum" in asked[^1]
    # 100 tokens at $1 and 10 at $2 per million, in millionths of a dollar.
    doAssert ide.aiLedger.spent == 120 and ide.aiLedger.assumed == 0
    send("again")
    doAssert "approved excerpt" notin readFile(root / "config")
    doAssert "BILLING SOURCE CHANGES" notin asked[^1] and ide.aiLedger.spent == 240
    # Missing usage keeps the maximum, and a rejected request costs nothing.
    writeFile(root / "reply", Head & Text & Done)
    send("hello")
    doAssert ide.aiLedger.assumed == 1 and ide.aiLedger.spent > 2000 + 240
    let spent = ide.aiLedger.spent
    writeFile(root / "reply", "HTTP/1.1 429 x\r\n\r\n{\"error\":{\"message\":\"slow test-key-123\"}}")
    send("hello")
    doAssert ide.aiLedger.spent == spent and ide.aiLedger.unpriced == unpriced
    doAssert "test-key-123" notin chat.statusLabel.caption & chat.transcriptText()
    # Settings changed while the dialog is open void the approval.
    let before = runs()
    for change in [proc() = chat.maxOutput.text = "2000", proc() = useEndpoint(server.base("plain")),
                   proc() = ide.trustFolder(folder, false)]:
      connect(Remote)
      chat.priceIn.text = "1"
      chat.priceOut.text = "2"
      let count = runs()
      hits = server.hits.load()
      during = change
      send("hello")
      during = nil
      doAssert runs() == count and server.hits.load() == hits
      ide.trustFolder(folder)
      chat.maxOutput.text = "1000"
    doAssert runs() > before

    # A failing local server never turns into a cloud request.
    let cloudRuns = runs()
    server.stop()
    useEndpoint(server.base("plain"))
    removeFile(bin / "curl")  # The real curl, against the closed loopback port.
    chat.requestRefresh()
    pump()
    doAssert "Nothing answers at" in chat.statusLabel.caption, chat.statusLabel.caption
    chat.setApiModels(@[ApiModel(id: "small", name: "small", priceIn: -1, priceOut: -1)])
    send("private project text")
    doAssert "No other provider was contacted" in chat.statusLabel.caption, chat.statusLabel.caption
    doAssert runs() == cloudRuns and "private project text" notin readFile(root / "config")

    # Storing a key: hidden prompt, stdin only, bound to the origin.
    when defined(linux):
      useEndpoint("https://proxy.example/v1")
      ide.trustFolder(folder, false)
      chat.keyBtn.onClick(chat.keyBtn)
      doAssert ide.chatJob == nil and not fileExists(root / "tool")
      doAssert "Folder Trust" in chat.statusLabel.caption
      ide.trustFolder(folder)
      doAssert KeySource(chat.auth.itemIndex) == ksStore
      chat.keyBtn.onClick(chat.keyBtn)
      pump()
      doAssert "Key stored for https://proxy.example" in chat.statusLabel.caption, chat.statusLabel.caption
      doAssert readFile(root / "stored").strip() == "typed-key-321"
      doAssert "typed-key-321" notin readFile(root / "tool")

      # The setup card stores the key, sets the limit and asks to connect, in that order.
      script(bin / "curl", "d=" & quoteShell(root) & "\necho run >> $d/runs\ncat > $d/config\ncat $d/reply\n")
      writeFile(root / "reply", Head & """{"data":[{"id":"claude-test"}]}""")
      delEnv("ANTHROPIC_API_KEY")
      var offered: seq[string] = @[]
      ide.askSetup = proc(service, key, budget: string): tuple[ok: bool, key, budget: string] =
        offered.add(service & "|" & key)
        result = (true, "typed-key-321", "0.75")
      chat.keyService.text = "Anthropic"
      prompts = asked.len
      let setupRuns = runs()
      ide.trustFolder(folder, false)
      chat.addKeyBtn.onClick(chat.addKeyBtn)
      doAssert offered.len == 0 and ide.chatJob == nil
      ide.trustFolder(folder)
      # Cancelling stores nothing and leaves the limit alone.
      let setup = ide.askSetup
      let limit = chat.budget.text
      ide.askSetup = proc(service, key, budget: string): tuple[ok: bool, key, budget: string] =
        result = (false, "unused-key", "9")
      chat.addKeyBtn.onClick(chat.addKeyBtn)
      doAssert ide.chatJob == nil and chat.budget.text == limit and asked.len == prompts
      ide.askSetup = setup
      chat.addKeyBtn.onClick(chat.addKeyBtn)
      pump()
      doAssert offered.len == 1 and offered[0].startsWith("Anthropic|API key")
      doAssert asked.len == prompts + 1 and "https://api.anthropic.com" in asked[^1]
      doAssert runs() == setupRuns + 1 and chat.selectedModel() == "claude-test", chat.statusLabel.caption
      doAssert chat.budget.text == "0.75" and chat.ready()
      doAssert "x-api-key: typed-key-321" in readFile(root / "config")
      removeFile(bin / "curl")

    # Disabling closes the panel, and the spending record survives.
    ide.settings.aiEnabled = false
    ide.applyPrivacy()
    ide.saveSettings()
    doAssert ide.chat == nil and ide.chatJob == nil and ide.chatTimer == nil
    doAssert ide.aiLedger.spent == spent
    # No key or address reached preferences, layout or project files.
    for file in walkDirRec(root):
      if file in [root / "config", root / "stored", root / "reply"] or bin in file: continue
      let text = readFile(file)
      doAssert "test-key-123" notin text and "typed-key-321" notin text, file
      doAssert "proxy.example" notin text or file == root / "tool", file
    ide.close()
    putEnv("PATH", path)
    echo "taidirect ok, longest pump ", slowest, " us"

  exercise()
