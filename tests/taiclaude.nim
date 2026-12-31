## Claude Code through the full IDE, with a recording stand-in on PATH. The real
## program, its sign-in and the network are never touched.
when not defined(nimradNoAi) and defined(posix):
  import std/[assertions, json, monotimes, os, strutils, tempfiles, times]
  import nimvcl
  import ide/[aibackend, aihistory, aipanel, ideconfig, mainform, session, trustcmds]

  when defined(checkAiTrust):
    static: doAssert not defined(nimradTrustAll)

  const
    Fake = """#!/bin/sh
d=ROOT
echo "$@" > $d/args; pwd > $d/cwd; echo $$ > $d/pid; echo run >> $d/runs
read -r line; printf '%s\n' "$line" > $d/input
echo '{"type":"control_response","response":{"subtype":"success","request_id":"nimrad","response":{"account":'"$(cat $d/account)"',"models":[{"value":"haiku","displayName":"Haiku 5.5","supportedEffortLevels":["low","high"]}]}}}'
usage() {
  [ -f $d/silent ] && return
  echo '{"type":"control_response","response":{"subtype":"success","request_id":"nimrad-usage","response":{"rate_limits":{"five_hour":{"utilization":15,"resets_at":"2026-12-29T04:50:00+00:00"},"seven_day":{"utilization":70,"resets_at":null}}}}}'
}
read -r line || { echo closed >> $d/ends; exit 0; }
case "$line" in *get_usage*) usage; read -r line; echo closed >> $d/ends; exit 0 ;; esac
printf '%s\n' "$line" >> $d/input
echo '{"type":"system","subtype":"init","session_id":"s-1","tools":[]}'
if [ -f $d/read ]; then
  rm $d/read
  echo '{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"NIMRAD_READ @files"}}}'
else
printf '%s\n' '{"type":"stream_event","event":{"type":"content_block_delta","delta":{"type":"text_delta","text":"'"$(cat $d/text)"'"}}}'
fi
[ -f $d/hang ] && sleep 60
cat $d/result
read -r line && case "$line" in *get_usage*) usage; read -r line ;; esac; sleep 0.2; echo saved >> $d/ends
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
    writeFile(root / "text", "Hello from Claude")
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
      chat.rememberFollowups = chat.offerFollowups
      result = allow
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
    doAssert chat.planLabel.caption == "5 h 15% · Week 70%" and "resets" in chat.planLabel.hint
    doAssert readFile(root / "cwd").strip() == expandFilename(root / "prefs" / "claude")

    # A message needs no budget on a plan, runs without tools and is remembered.
    doAssert chat.budget.text == "0"
    chat.effortCombo.selectedValue = "low"
    # What is open goes along and is named in the approval. The rest is about bare messages.
    allow = false
    send("with the open form")
    doAssert "@form unit1.nif" in asked[^1] and "@file unit1.nim" in asked[^1], asked[^1]
    allow = true
    chat.clearBtn.onClick(chat.clearBtn)
    doAssert chat.references.text == ""
    chat.onFollow = nil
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
    doAssert sent["message"]["content"].getStr().startsWith("[Edit] what is this?\n\nMode: Edit.")
    let firstApproval = asked.len
    send("and then?")
    doAssert "--resume=s-1" in readFile(root / "args") and asked.len == firstApproval

    let original = chat.conversation.history.id
    let store = prefs.parentDir() / "ai"
    doAssert loadHistory(store, folder, original).turns.len == 2
    let previous = runs()
    send("/clear")
    send("/history what")
    doAssert original in chat.transcriptText()
    send("/resume " & original)
    doAssert chat.session.len == 0 and "and then?" in chat.transcriptText()
    send("/fork 1")
    doAssert "what is this?" in chat.transcriptText() and "and then?" notin chat.transcriptText()
    allow = false
    send("next")
    doAssert runs() == previous and "what is this?" in asked[^1] and "and then?" notin asked[^1]
    send("/compact just this summary")
    allow = true
    send("next")
    doAssert "just this summary" in asked[^1] and "just this summary" in readFile(root / "input")
    doAssert "--resume" notin readFile(root / "args")
    let branch = chat.conversation.history.id
    doAssert branch != original and loadHistory(store, folder, branch).turns.len == 2
    ide.askVerification = proc(details: string): bool = allow
    send("/remember project password=never-store-this")
    send("/recall project")
    doAssert "never-store-this" notin chat.conversation.notes and "REDACTED" in chat.conversation.notes
    send("/export")
    doAssert ".md" in chat.transcriptText()
    allow = false
    send("/delete")
    doAssert chat.conversation.history.id == branch
    allow = true
    send("/delete")
    doAssert searchHistory(store, folder, "next").len == 0
    send("/private keep this draft")
    doAssert chat.composer.text == "/private keep this draft"
    send("/private")
    send("a unique private message")
    doAssert "Private in NimRAD" in asked[^1] and chat.conversation.history.id.len == 0
    doAssert searchHistory(store, folder, "unique private").len == 0
    send("/remember personal private fact")
    doAssert not fileExists(store / "memory" / "personal.md")
    chat.exploreItem.click()
    writeFile(root / "read", "")
    send("list the project")
    doAssert "Explore project" in asked[^1] and "unit1.nim" in readFile(root / "input")
    doAssert "--resume=s-1" in readFile(root / "args") and "Ready" in chat.statusLabel.caption
    let privateApproval = asked.len
    writeFile(root / "result", """{"type":"rate_limit_event","rate_limit_info":{"status":"allowed_warning","utilization":0.85}}""" & "\n" & Good)
    send("how much is left?")
    doAssert "Open in the editor now: unit1.nif, unit1.nim" in readFile(root / "input")
    doAssert asked.len == privateApproval and "85% used" in chat.statusLabel.caption
    writeFile(root / "read", "")
    send("check a file near the limit")
    doAssert "Project read stopped" in chat.statusLabel.caption and chat.session.len == 0
    writeFile(root / "result", Good)
    send("confirm again")
    doAssert asked.len == privateApproval + 2
    send("/clear")
    doAssert not chat.conversation.private
    doAssert chat.localJob == nil

    send("/resume " & original)
    var other = loadHistory(store, folder, original)
    saveTurn(store, folder, other, "another window", "reply")
    send("recover this")
    doAssert chat.conversation.history.unsaved
    send("/fork")
    send("new branch")
    doAssert chat.conversation.history.id != original and not chat.conversation.history.unsaved
    doAssert "recover this" in chat.conversation.history.turns[^2].prompt
    doAssert loadHistory(store, folder, original).turns.len == 3
    writeFile(folder / "AGENTS.md", "isolated guidance")
    send("/agents")
    send("use once")
    doAssert "isolated guidance" in asked[^1] and "--resume" notin readFile(root / "args")
    doAssert chat.session.len == 0
    send("another turn")
    doAssert "isolated guidance" notin readFile(root / "input")
    doAssert "--resume" notin readFile(root / "args")
    # The account is read again on every run. A different one gets nothing.
    writeFile(root / "account", """{"apiKeySource":"ANTHROPIC_API_KEY"}""")
    send("private text")
    doAssert "another account" in chat.statusLabel.caption, chat.statusLabel.caption
    doAssert "private text" notin readFile(root / "input") and "private" in chat.transcriptText()

    # An account billed by use needs a limit, which Claude Code enforces too.
    chat.accountBtn.onClick(chat.accountBtn)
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
    doAssert asked.len == prompts + 2
    doAssert "--max-budget-usd=0.7500" in readFile(root / "args") and ide.aiLedger.spent == 500_000
    writeFile(root / "account", Plan)
    chat.accountBtn.onClick(chat.accountBtn)
    pump()

    # Edits still go through the proposal format and review.
    doAssert chat.readTools.checked      # Remembered for this project.
    chat.exploreItem.click()
    chat.setMode("Edit")
    chat.references.text = "@file unit1.nim"
    chat.inspectBtn.onClick(chat.inspectBtn)
    let unit = readFile(folder / "unit1.nim")
    writeFile(root / "text", "I change it.\\nNIMRAD_CHANGE\\n[1]")
    send("change it")
    writeFile(root / "text", "Hello from Claude")
    doAssert "Review before applying" in asked[^1]
    doAssert "Ready" notin chat.statusLabel.caption, chat.statusLabel.caption  # Not a valid proposal.
    doAssert readFile(folder / "unit1.nim") == unit and not chat.undoBtn.enabled
    chat.setMode("Ask")
    chat.references.text = ""

    # An answer in Ask can offer to do it. The marker is not shown or saved.
    writeFile(root / "text", "I would add a field.\\n\\nNIMRAD_EDIT\\n")
    send("add a field here")
    doAssert chat.editBtn.parent.visible and "NIMRAD_EDIT" notin chat.transcriptText()
    doAssert chat.conversation.history.turns[^1].answer == "I would add a field."
    writeFile(root / "text", "Hello from Claude")
    chat.editBtn.click()
    pump()
    doAssert "[Edit] add a field here" in readFile(root / "input") and chat.selectedMode() == "Edit"
    doAssert not chat.editBtn.parent.visible
    chat.setMode("Ask")
    # Words that only mention the marker are an ordinary answer.
    writeFile(root / "text", "NIMRAD_EDIT is a marker.")
    send("what is it?")
    doAssert "NIMRAD_EDIT is a marker." in chat.transcriptText() and not chat.editBtn.parent.visible
    writeFile(root / "text", "Hello from Claude")

    # A Claude Code that never reports the plan's usage only costs a short wait.
    writeFile(root / "silent", "")
    let asking = getMonoTime()
    send("no usage")
    doAssert "Ready" in chat.statusLabel.caption and (getMonoTime() - asking).inMilliseconds < 4000
    doAssert chat.planLabel.caption.len > 0  # The last known numbers stay, with their time.
    removeFile(root / "silent")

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
