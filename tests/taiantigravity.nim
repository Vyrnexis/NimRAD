## Antigravity through the full IDE and the real Bubblewrap, with a stand-in `agy`
## on PATH. The real program, Google and the browser are never touched.
when not defined(nimradNoAi) and defined(linux):
  import std/[assertions, monotimes, os, osproc, strutils, tempfiles, times]
  import nimvcl
  import ide/[aibackend, aipanel, ideconfig, mainform, session, trustcmds]

  when defined(checkAiTrust):
    static: doAssert not defined(nimradTrustAll)

  const
    # $HOME inside the sandbox is <prefs>/antigravity/home outside it.
    Fake = """#!/bin/sh
cd "$HOME"; echo "$@" > args; echo run >> runs; : > input
say() { printf '%s\n' "$1"; }
ask() { read -r line || exit 0; printf '%s\n' "$line" >> input
  id=$(printf '%s' "$line" | sed 's/.*"id":\([0-9]*\).*/\1/'); }
Open='{"sessionId":"s-1","models":{"availableModels":[{"modelId":"neon-low"},{"modelId":"neon-high"}]},"configOptions":[{"id":"model","category":"model","type":"select","currentValue":"neon","options":[{"value":"neon","name":"Neon"}]},{"id":"thought_level","category":"thought_level","type":"select","currentValue":"high","options":[{"value":"low","name":"Low"},{"value":"high","name":"High"}]}]}'
ls -d PROJECT /run/user /tmp/* > seen 2>/dev/null; ls -A .gemini/config >> seen; touch /home/w/x 2>/dev/null && echo writable >> seen
while ask; do case "$line" in
  *'"initialize"'*) say '{"jsonrpc":"2.0","id":'$id',"result":{"protocolVersion":1}}' ;;
  *'"authenticate"'*) xdg-open "http://127.0.0.1:4000/onboarding"
    while [ ! -f go ]; do sleep 0.05; done; touch login
    say '{"jsonrpc":"2.0","id":'$id',"result":{}}' ;;
  *'"logout"'*) rm -f login; say '{"jsonrpc":"2.0","id":'$id',"result":{}}' ;;
  *'"session/resume"'*) if [ -f lost ]; then say '{"jsonrpc":"2.0","id":'$id',"error":{"code":-32002,"message":"Session not found: s-1"}}'
    else say '{"jsonrpc":"2.0","id":'$id',"result":'"$Open"'}'; fi ;;
  *'"session/new"'*) if [ -f login ]; then say '{"jsonrpc":"2.0","id":'$id',"result":'"$Open"'}'
    else say '{"jsonrpc":"2.0","id":'$id',"error":{"code":-32000,"message":"Authentication required"}}'; fi ;;
  *'"session/set_config_option"'*) say '{"jsonrpc":"2.0","id":'$id',"result":'"$(printf '%s' "$Open" | sed 's/"currentValue":"high"/"currentValue":"low"/')"'}' ;;
  *'"session/prompt"'*) say '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s-1","update":{"sessionUpdate":"agent_message_chunk","content":{"type":"text","text":"Hello from Gemini"}}}}'
    if [ -f hang ]; then sleep 60; fi
    if [ -f tool ]; then say '{"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"s-1","update":{"sessionUpdate":"tool_call","name":"read_file","kind":"read"}}}'; sleep 60; fi
    say '{"jsonrpc":"2.0","id":'$id',"result":{"stopReason":"end_turn","usage":{"inputTokens":70,"outputTokens":9}}}' ;;
esac; done
"""

  proc exercise() =
    if findExe("bwrap").len == 0 or execCmdEx("bwrap --unshare-all --ro-bind / / true").exitCode != 0:
      echo "taiantigravity skipped: Bubblewrap does not work here"
      return
    if fileExists("/usr/bin/agy") or fileExists("/bin/agy"):
      echo "taiantigravity skipped: a system-wide agy is installed"
      return
    let root = createTempDir("antigravity-", "")
    defer: removeDir(root)
    let bin = root / "bin"
    createDir(bin)
    let path = getEnv("PATH")
    putEnv("PATH", bin & PathSep & "/usr/bin" & PathSep & "/bin")  # Never the real one.
    let prefs = root / "prefs" / "settings.json"
    let home = root / "prefs" / "antigravity" / "home"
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
    var asked, links: seq[string] = @[]
    var allow = true
    var once = false
    ide.askAgentLaunch = proc(details: string): bool =
      asked.add(details)
      chat.rememberFollowups = chat.offerFollowups
      if once: chat.rememberFollowups = false
      result = allow
    ide.openLink = proc(url: string): bool =
      links.add(url)
      result = true
    var slowest = 0'i64
    proc pump(until: proc(): bool = nil) =
      let deadline = getMonoTime() + initDuration(seconds = 15)
      while ide.chatJob != nil:
        doAssert getMonoTime() < deadline, chat.statusLabel.caption
        let start = getMonoTime()
        Application.processMessages(0)
        slowest = max(slowest, (getMonoTime() - start).inMicroseconds)
        if until != nil and until(): return
        sleep(1)
      doAssert until == nil, chat.statusLabel.caption
    proc send(prompt: string) =
      chat.composer.text = prompt
      chat.submitPrompt()
      pump()
    proc connect() = chat.googleBtn.onClick(chat.googleBtn)

    # Not installed, not trusted and not approved: nothing starts or is created.
    ide.trustFolder(folder)
    connect()
    doAssert "not installed" in chat.statusLabel.caption and asked.len == 0
    writeFile(bin / "agy", Fake.replace("PROJECT", quoteShell(folder)))
    setFilePermissions(bin / "agy", {fpUserRead, fpUserWrite, fpUserExec})
    ide.trustFolder(folder, false)
    connect()
    doAssert "trust it first" in chat.statusLabel.caption and asked.len == 0
    ide.trustFolder(folder)
    allow = false
    connect()
    doAssert asked.len == 1 and not dirExists(home) and not chat.ready()
    allow = true

    # The first connection opens Google's page once and waits for it.
    connect()
    pump(proc(): bool = links.len > 0)
    doAssert "browser" in chat.statusLabel.caption and chat.isBusy(), chat.statusLabel.caption
    chat.requestStop()  # Giving up is possible at any time.
    doAssert ide.chatJob == nil and not chat.ready()
    connect()
    pump(proc(): bool = links.len > 1)
    writeFile(home / "go", "")
    pump()
    doAssert links == @["http://127.0.0.1:4000/onboarding", "http://127.0.0.1:4000/onboarding"]
    doAssert chat.ready() and chat.selectedModel() == "neon", chat.statusLabel.caption
    doAssert "your Google account" in chat.statusLabel.caption and "No prompt" in asked[^1]
    doAssert readFile(home / "seen").strip() == "", readFile(home / "seen")  # No project, bus or config.

    # A message needs no budget and is remembered. The first one is also used for a title.
    doAssert chat.budget.text == "0"
    chat.effortCombo.selectedValue = "low"
    send("what is this?")
    doAssert "Hello from Gemini" in chat.transcriptText(), chat.statusLabel.caption
    doAssert "70 in, 9 out" in chat.statusLabel.caption and links.len == 2
    doAssert "Billing your Google account" in asked[^1] and "a second time" in asked[^1]
    doAssert ide.aiLedger.spent == 0 and ide.aiLedger.input == 70 and ide.aiLedger.unpriced == 0
    doAssert "[Ask] what is this?" in readFile(home / "input")
    doAssert "acp --agent nimrad" in readFile(home / "args") and "what is" notin readFile(home / "args")
    let confirmations = asked.len
    send("and then?")
    doAssert asked.len == confirmations
    doAssert "session/resume" in readFile(home / "input"), readFile(home / "input")
    chat.onAttach("@file")
    send("explain this file")
    doAssert asked.len == confirmations + 1 and "2 earlier messages." in asked[^1]
    doAssert "Review before applying" in asked[^1] and "Ready" in chat.statusLabel.caption
    send("which line?")
    doAssert asked.len == confirmations + 1
    chat.references.text = ""
    send("without the attachment")
    doAssert asked.len == confirmations + 2
    chat.clearBtn.onClick(chat.clearBtn)
    once = true
    send("start over")
    doAssert asked.len == confirmations + 3 and "a second time" in asked[^1]

    once = false
    send("just once expired")
    doAssert asked.len == confirmations + 4 and "1 earlier message." in asked[^1]
    chat.effortCombo.selectedValue = "high"
    send("different effort")
    doAssert asked.len == confirmations + 5 and "Effort high" in asked[^1]

    # One tool call ends the reply, and the conversation is not continued from it.
    writeFile(home / "tool", "")
    let began = getMonoTime()
    send("open a file")
    doAssert (getMonoTime() - began).inMilliseconds < 3000  # Killed, not asked to leave.
    doAssert "tried to use a tool" in chat.statusLabel.caption, chat.statusLabel.caption
    removeFile(home / "tool")

    # Edits still go through the proposal format and review.
    chat.modeControl.itemIndex = 2
    chat.references.text = "@file unit1.nim"
    chat.inspectBtn.onClick(chat.inspectBtn)
    let unit = readFile(folder / "unit1.nim")
    send("change it")
    doAssert "Review before applying" in asked[^1] and "Ready" notin chat.statusLabel.caption
    doAssert readFile(folder / "unit1.nim") == unit and not chat.undoBtn.enabled
    chat.modeControl.itemIndex = 0
    chat.references.text = ""

    # A conversation deleted outside NimRAD does not block the next message.
    writeFile(home / "lost", "")
    send("again")
    doAssert "No conversation found" in chat.statusLabel.caption and chat.session.len == 0
    removeFile(home / "lost")

    # Stop ends the program at once.
    writeFile(home / "hang", "")
    chat.clearBtn.onClick(chat.clearBtn)
    chat.composer.text = "wait"
    chat.submitPrompt()
    pump(proc(): bool = "Hello from Gemini" in chat.transcriptText())
    let start = getMonoTime()
    chat.requestStop()
    let stopMs = (getMonoTime() - start).inMilliseconds
    doAssert ide.chatJob == nil and stopMs < 1000, $stopMs
    removeFile(home / "hang")

    # Signed out: a message is not sent and opens no browser.
    chat.signOutBtn.onClick(chat.signOutBtn)
    pump()
    doAssert "Signed out" in chat.statusLabel.caption and not fileExists(home / "login")
    doAssert not chat.ready() and chat.account.len == 0
    connect()
    pump()
    removeFile(home / "login")
    send("private text")
    doAssert "not signed in" in chat.statusLabel.caption and links.len == 3, chat.statusLabel.caption
    doAssert "private text" notin readFile(home / "input")
    # A program that breaks is reported, not hung on.
    writeFile(bin / "agy", "#!/bin/sh\nexit 1\n")
    send("again")
    doAssert "did not start" in chat.statusLabel.caption, chat.statusLabel.caption

    ide.settings.aiEnabled = false
    ide.applyPrivacy()
    doAssert ide.chat == nil and ide.chatJob == nil and ide.chatTimer == nil
    ide.close()
    putEnv("PATH", path)
    echo "taiantigravity ok, longest pump ", slowest, " us, stop ", stopMs, " ms"

  exercise()
