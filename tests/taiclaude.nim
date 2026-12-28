## Claude Code through the full IDE, with a recording stand-in on PATH. The real
## program, its sign-in and the network are never touched.
when not defined(nimradNoAi) and defined(posix):
  import std/[assertions, json, monotimes, os, strutils, tempfiles, times]
  import nimvcl
  import ide/[aibackend, aipanel, ideconfig, mainform, session, trustcmds]

  when defined(checkAiTrust):
    static: doAssert not defined(nimradTrustAll)

  const
    Fake = """#!/bin/sh
d=ROOT
echo "$@" > $d/args; pwd > $d/cwd; echo $$ > $d/pid; echo run >> $d/runs
read -r line; echo "$line" > $d/input
echo '{"type":"control_response","response":{"subtype":"success","request_id":"nimrad","response":{"account":'"$(cat $d/account)"',"models":[{"value":"haiku","displayName":"Haiku 5.5","supportedEffortLevels":["low","high"]}]}}}'
read -r line || { echo closed >> $d/ends; exit 0; }
echo "$line" >> $d/input
echo '{"type":"system","subtype":"init","session_id":"s-1","tools":[]}'
echo '{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"Hello from Claude"}}}'
[ -f $d/hang ] && sleep 60
cat $d/result
read -r line; sleep 0.2; echo saved >> $d/ends
"""
    Plan = """{"subscriptionType":"Claude Pro","apiProvider":"firstParty"}"""
    Good = """{"type":"result","subtype":"success","is_error":false,"session_id":"s-1","result":"Hello from Claude","total_cost_usd":0.25,"usage":{"input_tokens":70,"output_tokens":9}}""" & "\n"

  proc exercise() =
    let root = createTempDir("claude-", "")
    defer: removeDir(root)
    let bin = root / "bin"
    createDir(bin)
    let path = getEnv("PATH")
    putEnv("PATH", bin & PathSep & "/usr/bin" & PathSep & "/bin")  # Never the real one.
    if fileExists("/usr/bin/claude") or fileExists("/bin/claude"):
      echo "taiclaude skipped: a system-wide claude is installed"
      return
    writeFile(root / "account", Plan)
    writeFile(root / "result", Good)
    let prefs = root / "prefs" / "settings.json"
    createDir(root / "prefs")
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
    var asked: seq[string] = @[]
    var allow = true
    ide.askAgentLaunch = proc(details: string): bool =
      asked.add(details)
      result = allow
    var slowest = 0'i64
    proc pump(untilText = "") =
      let deadline = getMonoTime() + initDuration(seconds = 15)
      while ide.chatJob != nil:
        doAssert getMonoTime() < deadline, chat.statusLabel.caption
        let start = getMonoTime()
        Application.processMessages(0)
        slowest = max(slowest, (getMonoTime() - start).inMicroseconds)
        if untilText.len > 0 and untilText in chat.transcriptText(): return
        sleep(1)
      doAssert untilText.len == 0, chat.statusLabel.caption
    proc send(prompt: string) =
      chat.composer.text = prompt
      chat.submitPrompt()
      pump()
    proc runs(): int = (if fileExists(root / "runs"): readFile(root / "runs").count("run") else: 0)

    # Not installed, not trusted and not approved: nothing starts.
    ide.trustFolder(folder)
    chat.claudeBtn.onClick(chat.claudeBtn)
    doAssert "not installed" in chat.statusLabel.caption and asked.len == 0
    writeFile(bin / "claude", Fake.replace("ROOT", quoteShell(root)))
    setFilePermissions(bin / "claude", {fpUserRead, fpUserWrite, fpUserExec})
    ide.trustFolder(folder, false)
    chat.claudeBtn.onClick(chat.claudeBtn)
    doAssert "trust it first" in chat.statusLabel.caption and asked.len == 0
    ide.trustFolder(folder)
    allow = false
    chat.claudeBtn.onClick(chat.claudeBtn)
    doAssert asked.len == 1 and runs() == 0 and not chat.ready()
    allow = true

    # Signed out: say what to do, and offer nothing.
    writeFile(root / "account", """{"tokenSource":"none"}""")
    chat.claudeBtn.onClick(chat.claudeBtn)
    pump()
    doAssert "claude auth login" in chat.statusLabel.caption and not chat.ready()
    writeFile(root / "account", Plan)

    # Connecting reads the plan and models without a prompt.
    chat.claudeBtn.onClick(chat.claudeBtn)
    pump()
    doAssert chat.ready() and chat.selectedModel() == "haiku", chat.statusLabel.caption
    doAssert "your Claude Pro plan" in chat.statusLabel.caption
    doAssert readFile(root / "input").count('\n') == 1 and "No prompt" in asked[^1]
    doAssert readFile(root / "cwd").strip() == expandFilename(root / "prefs" / "claude")

    # A message needs no budget on a plan, runs without tools and is remembered.
    doAssert chat.budget.text == "0"
    chat.effortCombo.selectedValue = "low"
    send("what is this?")
    doAssert "Hello from Claude" in chat.transcriptText(), chat.statusLabel.caption
    doAssert "70 in, 9 out" in chat.statusLabel.caption
    doAssert "Billing your Claude Pro plan" in asked[^1] and "Continues" notin asked[^1]
    doAssert ide.aiLedger.spent == 0 and ide.aiLedger.input == 70 and ide.aiLedger.unpriced == 0
    doAssert "saved" in readFile(root / "ends")  # It was allowed to finish its files.
    let args = readFile(root / "args")
    for flag in ["--tools= ", "--restricted", "--safe-mode", "--strict-mcp-config",
        "--model=haiku", "--effort=low"]:
      doAssert flag in args, flag
    doAssert "--resume" notin args and "what is this?" notin args and folder notin args
    let sent = parseJson(readFile(root / "input").splitLines()[1])
    doAssert sent["message"]["content"].getStr() == "[Ask] what is this?"
    send("and then?")
    doAssert "--resume=s-1" in readFile(root / "args") and "1 earlier message." in asked[^1]

    # The account is read again on every run. A different one gets nothing.
    writeFile(root / "account", """{"apiKeySource":"ANTHROPIC_API_KEY"}""")
    send("private text")
    doAssert "another account" in chat.statusLabel.caption, chat.statusLabel.caption
    doAssert "private text" notin readFile(root / "input") and "private" in chat.transcriptText()

    # An account billed by use needs a limit, which Claude Code enforces too.
    chat.claudeConnectBtn.onClick(chat.claudeConnectBtn)
    pump()
    doAssert "ANTHROPIC_API_KEY" in chat.statusLabel.caption and chat.session.len == 0
    var prompts = asked.len
    send("hello")
    doAssert asked.len == prompts and "spending limit" in chat.statusLabel.caption
    chat.budget.text = "1"
    send("hello")
    doAssert "BILLING SOURCE CHANGES" in asked[^1] and "--max-budget-usd=1.0000" in readFile(root / "args")
    doAssert ide.aiLedger.spent == 250_000, $ide.aiLedger.spent
    send("hello")
    doAssert "--max-budget-usd=0.7500" in readFile(root / "args") and ide.aiLedger.spent == 500_000
    writeFile(root / "account", Plan)
    chat.claudeConnectBtn.onClick(chat.claudeConnectBtn)
    pump()

    # Edits still go through the proposal format and review.
    chat.modeControl.itemIndex = 2
    chat.references.text = "@file unit1.nim"
    chat.inspectBtn.onClick(chat.inspectBtn)
    let unit = readFile(folder / "unit1.nim")
    send("change it")
    doAssert "Review before applying" in asked[^1]
    doAssert "Ready" notin chat.statusLabel.caption, chat.statusLabel.caption  # Not a valid proposal.
    doAssert readFile(folder / "unit1.nim") == unit and not chat.undoBtn.enabled
    chat.modeControl.itemIndex = 0
    chat.references.text = ""

    # New chat forgets the conversation. Stop ends the program at once.
    send("hello")
    doAssert chat.session == "s-1"
    chat.clearBtn.onClick(chat.clearBtn)
    doAssert chat.session.len == 0 and chat.ready()
    writeFile(root / "hang", "")
    chat.composer.text = "wait"
    chat.submitPrompt()
    pump("Hello from Claude")
    let start = getMonoTime()
    chat.requestStop()
    let stopMs = (getMonoTime() - start).inMilliseconds
    doAssert ide.chatJob == nil and stopMs < 1000 and chat.session.len == 0, $stopMs
    removeFile(root / "hang")

    # A conversation deleted outside NimRAD does not block the next message.
    send("hello")
    writeFile(root / "result", """{"type":"result","subtype":"error_during_execution","is_error":true,"errors":["No conversation found with session ID: s-1"]}""" & "\n")
    send("again")
    doAssert "No conversation found" in chat.statusLabel.caption and chat.session.len == 0
    # A program that breaks is reported, not hung on.
    writeFile(bin / "claude", "#!/bin/sh\nexit 1\n")
    send("again")
    doAssert "claude update" in chat.statusLabel.caption, chat.statusLabel.caption

    ide.settings.aiEnabled = false
    ide.applyPrivacy()
    doAssert ide.chat == nil and ide.chatJob == nil and ide.chatTimer == nil
    ide.close()
    putEnv("PATH", path)
    echo "taiclaude ok, longest pump ", slowest, " us, stop ", stopMs, " ms"

  exercise()
