## Suggestions in the editor and the Ctrl+K menus through the full IDE. Requests
## reach only a loopback server and a recording stand-in for Claude Code.
when not defined(nimradNoAi) and defined(posix):
  import std/[algorithm, assertions, atomics, monotimes, os, strutils, times]
  import nimvcl
  import ide/[aiinline, aipanel, apiprotocol, codepicker, ideconfig,
              ideform, mainform, session, trustcmds, uniteditor]
  import ./[fakeprovider, faketeam]

  when defined(checkAiTrust):
    static: doAssert not defined(nimradTrustAll)

  const Source = "proc work() =\n  let total = 1\n  ec"

  proc cleaning() =
    doAssert cleanSuggestion("```nim\nho 1\n```", "") == "ho 1"
    doAssert cleanSuggestion("  echo 1\n", "  ec") == "  echo 1".substr(4)
    doAssert cleanSuggestion("echo 1", "  ec") == "ho 1"
    doAssert cleanSuggestion("\r\n\techo 1  \n\n", "let a = 1") == "\n  echo 1"
    doAssert cleanSuggestion("hunter2hunter2\"", "let password = \"") == ""
    doAssert cleanSuggestion(repeat("x\n", 40), "").countLines() == 12
    for bad in ["", " \n ", "a\0b", "a\xffb", "a\x1b[2J", "a \u202E b", "```", "```nim\nopen", "```nim\na\n```\nand\n```nim\nb\n```", "a \u200F b", "a\x7f",
                "x <NIMRAD_CARET>",
                "let key = \"sk-proj-abcdefghijklmnopqrstuvwxyz0123456789ABCDEFGH\""]:
      doAssert cleanSuggestion(bad, "") == "", bad

  proc exercise() =
    ide.askSave = proc(name: string): SaveChoice = scDiscard
    let server = startProvider()
    defer: server.stop()
    ide.settings.autoCompleteDelayMs = 0
    var ed = ide.activeEditor()
    let path = ed.watchedFiles()[0]
    let name = path.extractFilename()
    ed.showCode()
    var c = ed.code

    proc place(text = Source) =
      ide.pnlEditors.activate()  # The chat is a tab beside the code.
      ide.settle()
      c.text = text
      c.caretPos = (c.lineCount - 1, c.lineAt(c.lineCount - 1).len)
      ide.activeControl = c
      closePicker()
      hideTip()

    proc press(k: Key, shift: ShiftState = {}) =
      Application.dispatch(PlatformEvent(kind: ekKeyDown, windowId: ide.win.id, key: k, shift: shift))

    proc typed(text: string) =
      for letter in text:
        press(letter.key)
        Application.dispatch(PlatformEvent(kind: ekTextInput, windowId: ide.win.id, text: $letter))

    proc rest(ms: int) =
      let deadline = getMonoTime() + initDuration(milliseconds = ms)
      while getMonoTime() < deadline:
        Application.processMessages(0)
        sleep(2)

    proc suggested() = pump(proc(): bool = ide.suggestion().len > 0)
    proc idle() = pump(proc(): bool = ide.inlineIdle() and not chat.isBusy())
    proc byHand() =
      press('k'.key, {ssCtrl})
      press('i'.key, {ssCtrl})
    proc said(): string = ide.status.panels[ord spMessage].text

    proc command(menu: MenuItem, caption: string): MenuItem =
      result = nil
      for item in menu:
        if item.caption.startsWith(caption): return item
      doAssert false, caption
    proc choose(caption: string) = ide.codeItem.command(caption).click()

    proc connectTo(scenario: string, model = "small", price = "") =
      ## `light` answers suggestions from this scenario.
      chat.chooseService("")
      chat.apiUrl.text = server.base(scenario)
      if chat.apiUrl.onChange != nil: chat.apiUrl.onChange(chat.apiUrl)
      chat.requestRefresh()
      pump()
      chat.modelCombo.selectedValue = model
      if chat.modelCombo.onSelect != nil: chat.modelCombo.onSelect(chat.modelCombo)
      if price.len > 0:
        chat.priceIn.text = price
        chat.priceOut.text = price
      let file = prefs.parentDir() / "ai" / "profiles" / "light.nif"
      if fileExists(file): removeFile(file)
      chat.custom.name = ""
      chat.custom.revision = ""
      saveProfile("light", model)
      addRoute("inline", "light")
      discard server.requests()
      asked.setLen(0)

    # Enabling AI allows no request. Typing, and asking without a model, sends nothing.
    place()
    typed("ho 1")
    rest(900)
    doAssert ide.inlineIdle() and server.hits.load() == 0 and asked.len == 0
    doAssert "ho 1" in c.text, c.text
    place()
    byHand()
    doAssert "/route inline" in said() and asked.len == 0, said() & " " & $c.inChord() & " " & $c.focused()

    # By hand: one approval that names everything, then the exact context is shown.
    connectTo("plain")
    let direct = server.hits.load()
    place()
    allow = false
    byHand()
    pump(proc(): bool = asked.len == 1)
    doAssert server.hits.load() == direct and ide.inlineIdle()
    for part in ["Route inline → light", "Model small", "LOCAL", "Billing http://127.0.0.1",
                 "Output limit 512", "4 KB before", "<NIMRAD_CARET>", name, "let total"]:
      doAssert part in asked[0], part & "\n" & asked[0]
    allow = true
    byHand()
    suggested()
    doAssert ide.suggestion() == "local réply" and asked.len == 2 and c.text == Source, ide.suggestion()
    let sent = server.requests()
    doAssert sent.len == 1 and "\"tools\"" notin sent[0] and "ec<NIMRAD_CARET>" in sent[0]
    doAssert "Tab inserts" in said()
    discard ide.paintIfDirty()
    # Esc dismisses, and Tab goes back to indenting.
    press(keyEscape)
    doAssert ide.suggestion() == "" and c.onPaint == nil and c.text == Source
    press(keyTab)
    doAssert c.text.len > Source.len and "local" notin c.text
    # Later requests use the same approval. Tab inserts as one undo step.
    place()
    byHand()
    suggested()
    let before = ide.aiLedger.input
    press(keyTab)
    doAssert c.text == Source & "local réply" and ide.suggestion() == "" and asked.len == 2
    doAssert before > 0 and c.undo() and c.text == Source, c.text
    doAssert c.redo() and c.text == Source & "local réply"
    idle()
    # The chat and its approvals are not involved.
    doAssert ide.chatJob == nil and chat.conversation.history.turns.len == 0 and chat.session == ""
    choose("Show last suggestion request")
    doAssert "ec<NIMRAD_CARET>" in chat.transcriptText()

    # That approval does not cover typing.
    place()
    var hits = server.hits.load()
    typed("ho 1")
    rest(900)
    doAssert server.hits.load() == hits and ide.inlineIdle()

    # Another caret makes Tab an ordinary key again.
    place("let a = 1\n" & Source)
    byHand()
    suggested()
    c.addCaret((0, 9))
    press(keyTab)
    doAssert ide.suggestion() == "" and "local" notin c.text, c.text
    c.clearExtraCarets()
    # Too much space after the caret is more than was approved.
    place(Source & repeat(' ', 2000))
    c.caretPos = (2, 4)
    discard server.requests()
    byHand()
    idle()
    doAssert server.requests().len == 0 and "cannot be sent" in said(), said()
    # Typing while the routes load drops the request it interrupts.
    place()
    chat.routesRead = false
    byHand()
    typed("ho")
    pump(proc(): bool = chat.routesRead and not chat.isBusy())
    rest(100)
    doAssert chat.routesRead and server.requests().len == 0 and ide.inlineIdle()

    # Several lines, painted over the text without changing it.
    connectTo("lines")
    place()
    byHand()
    suggested()
    doAssert ide.suggestion() == "\n  echo 1\n  echo 2" and "3 lines" in said(), said()
    discard ide.paintIfDirty()
    press(keyTab)
    doAssert c.text == Source & "\n  echo 1\n  echo 2" and c.undo() and c.text == Source

    # A menu for the caret, and the chords of the editor stay as they were.
    place()
    press('k'.key, {ssCtrl})
    press('k'.key, {ssCtrl})
    doAssert ide.popupMenus.len > 0 and not c.inChord()
    press(keyEscape)
    place("let a = 1")
    press('k'.key, {ssCtrl})
    press('c'.key, {ssCtrl})
    doAssert c.text.startsWith("# let a"), c.text
    press('k'.key, {ssCtrl})
    press('u'.key, {ssCtrl})
    doAssert c.text == "let a = 1"

    # Commands draft a message for the usual review. Nothing is sent.
    hits = server.hits.load()
    chat.composer.text = ""
    chat.references.text = ""
    c.select((0, 0), (0, 5))
    choose("Fix this code")
    doAssert chat.selectedMode() == "Edit" and "@selection" in chat.references.text and
      ("@file " in chat.references.text) and "Fix the code at" in chat.composer.text, chat.transcriptText()
    doAssert chat.inspected.len > 0 and server.hits.load() == hits
    choose("Explain this code")
    doAssert "Fix the code at" in chat.composer.text  # A draft is never replaced.
    chat.composer.text = ""
    chat.references.text = "@schema Button"
    chat.autoRefs = ""
    choose("Explain this code")
    doAssert chat.composer.text == "" and chat.references.text == "@schema Button",
      "chosen context is never replaced"
    chat.autoRefs = chat.references.text
    choose("Explain this code")
    doAssert chat.selectedMode() == "Ask" and chat.autoRefs == "" and
      "@file " in chat.references.text, "what followed the editor is replaced"
    chat.composer.text = ""
    chat.references.text = ""

    # Typing needs its own approval, and declining it changes nothing.
    connectTo("plain")
    place()
    allow = false
    choose("Suggest while typing")
    pump(proc(): bool = asked.len == 1)
    allow = true
    typed("h")
    rest(900)
    doAssert ide.inlineIdle() and server.requests().len == 0
    place()
    choose("Suggest while typing")
    doAssert "AUTOMATIC" in asked[1] and "3 seconds" in asked[1], asked[1]
    doAssert ide.codeItem.command("Suggest while typing").checked
    typed("h")
    suggested()
    doAssert asked.len == 2 and server.requests().len == 1
    # Typing discards what is shown, and moving the caret does too.
    typed("o")
    doAssert ide.suggestion() == "" and c.onPaint == nil
    suggested()
    press(keyLeft)
    doAssert ide.suggestion() == ""
    idle()
    # Requests keep their distance, however short the pauses are.
    place()
    discard server.requests()
    let start = getMonoTime()
    for i in 0 ..< 3:
      typed("a")
      suggested()
    doAssert (getMonoTime() - start).inMilliseconds >= 6000 and server.requests().len == 3
    # Undo, blank lines, a selection and an open list ask for nothing.
    hits = server.hits.load()
    place()
    typed("x")
    discard c.undo()
    rest(3600)
    doAssert server.hits.load() == hits and ide.inlineIdle()
    place("let a = 1\n")
    typed("  ")
    rest(900)
    doAssert server.hits.load() == hits and ide.inlineIdle(), $server.hits.load()

    # Moving away during the pause sends nothing.
    place()
    typed("h")
    press(keyLeft)
    rest(900)
    doAssert server.hits.load() == hits and ide.inlineIdle()
    # Another route or a new chat changes nothing here. Another model does.
    addRoute("docs", "light")
    chat.clearBtn.onClick(chat.clearBtn)
    place()
    typed("h")
    suggested()
    # Closing the tab takes the suggestion with it.
    doAssert ide.closeEditor(ed) and ide.suggestion() == ""
    ed = ide.openUnit("unit1")
    ed.showCode()
    c = ed.code
    idle()
    hits = server.hits.load()
    send("/route inline -")
    place()
    typed("h")
    pump(proc(): bool = "are off" in said())
    doAssert server.hits.load() == hits and not ide.codeItem.command("Suggest while typing").checked

    # What changes while the dialog is open is not covered by it.
    addRoute("inline", "light")
    idle()
    asked.setLen(0)
    let ask = ide.askAgentLaunch
    for change in 0 .. 2:
      let limit = chat.budget.text
      ide.askAgentLaunch = proc(details: string): bool =
        case change
        of 0: chat.budget.text = "0.5"
        of 1: chat.routesRead = false
        else: ide.trustFolder(folder, false)
        result = ask(details)
      place()
      choose("Suggest while typing")
      pump(proc(): bool = asked.len == change + 1 and not chat.isBusy())
      doAssert not ide.codeItem.command("Suggest while typing").checked, $change
      chat.budget.text = limit
    ide.askAgentLaunch = ask
    ide.trustFolder(folder)
    ide.applyPrivacy()

    # An edit cancels a running request, whose late reply is ignored.
    connectTo("hang")
    place()
    choose("Suggest while typing")
    pump(proc(): bool = asked.len == 1)
    # Keys are as fast as without suggestions, also while a request is stopped.
    proc median(): float =
      var times: seq[float] = @[]
      for i in 0 ..< 200:
        let begun = getMonoTime()
        typed("a")
        times.add(float((getMonoTime() - begun).inNanoseconds) / 1000)
        closePicker()
      times.sort()
      echo "  key press median ", times[100], " us, slowest ", times[^1], " us"
      result = times[100]
    typed("h")
    pump(proc(): bool = server.requests().len == 1)
    var slowKey = 0.0
    for i in 0 ..< 5:
      let begun = getMonoTime()
      typed("o")
      slowKey = max(slowKey, float((getMonoTime() - begun).inMicroseconds))
    echo "  key press that cancels, slowest ", slowKey, " us"
    doAssert ide.suggestion() == ""
    let withInline = median()
    choose("Suggest while typing")
    idle()
    place()
    let without = median()
    doAssert withInline < without + 1000, $withInline & " " & $without
    idle()

    # Two failures in a row end the automatic requests.
    connectTo("busy")
    place()
    choose("Suggest while typing")
    pump(proc(): bool = asked.len == 1)
    typed("h")
    pump(proc(): bool = "No suggestion" in said())
    typed("o")
    pump(proc(): bool = "are off" in said())
    idle()
    let failed = server.requests().len
    typed("o")
    rest(900)
    doAssert failed == 2 and server.requests().len == 0, $failed

    # A forwarded model is remote. It needs a price and a budget while typing.
    connectTo("plain", "big:cloud")
    place()
    choose("Suggest while typing")
    pump(proc(): bool = "session budget" in said())
    chat.budget.text = "0.6"
    choose("Suggest while typing")
    pump(proc(): bool = "known prices" in said())
    doAssert asked.len == 0
    chat.priceIn.text = "1"
    chat.priceOut.text = "1000"
    chat.custom = typeof(chat.custom)()
    removeFile(prefs.parentDir() / "ai" / "profiles" / "light.nif")
    saveProfile("light", "big:cloud")
    addRoute("inline", "light")
    let spent = ide.aiLedger.spent
    let billing = ide.aiLedger.billing
    choose("Suggest while typing")
    pump(proc(): bool = asked.len == 1)
    doAssert "REMOTE" in asked[0] and "200 at most" in asked[0] and "Estimated maximum $0.5" in asked[0], asked[0]
    place()
    typed("h")
    suggested()
    doAssert ide.aiLedger.spent > spent and ide.aiLedger.billing == billing
    # The next one could cost more than what is left.
    ide.aiLedger.spent += 500_000
    typed("o")
    pump(proc(): bool = "are off" in said())
    doAssert "budget" in said().toLowerAscii(), said()
    idle()

    # A cancelled request that costs money stays counted at its maximum.
    ide.aiLedger.spent = 0
    chat.budget.text = "0.6"
    connectTo("hang", "big:cloud", price = "10")
    let assumed = ide.aiLedger.assumed
    place()
    byHand()
    pump(proc(): bool = server.requests().len == 1)
    let reserved = ide.aiLedger.spent
    typed("x")
    idle()
    doAssert reserved > 0 and ide.aiLedger.spent == reserved and ide.aiLedger.assumed == assumed + 1

    # Excluded files, and lines that hold a secret, are never sent.
    connectTo("plain")
    discard server.requests()
    writeFile(folder / ".aiignore", name & "\n")
    place()
    byHand()
    idle()
    doAssert server.requests().len == 0 and "cannot be sent" in said(), said()
    removeFile(folder / ".aiignore")
    place("let password = \"hunter2hunter2\"")
    byHand()
    idle()
    doAssert server.requests().len == 0
    place("let password = \"hunter2hunter2\"\n" & Source)
    byHand()
    suggested()
    let masked = server.requests()
    doAssert masked.len == 1 and "hunter2" notin masked[0] and "let total" in masked[0]
    press(keyEscape)

    # Claude Code answers by hand only, and says why.
    chat.claudeBtn.onClick(chat.claudeBtn)
    pump()
    chat.custom = typeof(chat.custom)()
    saveProfile("plan", "light")
    addRoute("inline", "plan")
    asked.setLen(0)
    place()
    choose("Suggest while typing")
    pump(proc(): bool = "plan limits" in chat.transcriptText())
    doAssert asked.len == 0 and runs().len == 0
    chat.keepSession("s-chat")
    place()
    byHand()
    suggested()
    doAssert runs() == @["light"] and chat.session == "s-chat" and "Counts toward your plan" in asked[0]
    chat.keepSession("")
    idle()

    # Lost trust ends the request and both approvals, and trust does not bring them back.
    writeFile(root / "hang.light", "")
    place()
    byHand()
    pump(proc(): bool = fileExists(root / "pids"))
    ide.trustFolder(folder, false)
    ide.applyPrivacy()
    doAssert ide.inlineIdle() and ide.suggestion() == ""
    ide.trustFolder(folder)
    ide.applyPrivacy()
    removeFile(root / "hang.light")
    let approvals = asked.len
    place()
    byHand()
    pump(proc(): bool = asked.len == approvals + 1)
    pump(proc(): bool = ide.inlineIdle())

    # Ctrl+K in the designer shows the design commands.
    ed.revealDesigner()
    ed.focusDesigner()
    let menus = ide.popupMenus.len
    press('k'.key, {ssCtrl})
    doAssert ide.popupMenus.len == menus + 1
    press(keyEscape)
    # A field elsewhere keeps the key for itself.
    ide.chatItem.click()
    doAssert chat.composer.focused()
    press('k'.key, {ssCtrl})
    doAssert ide.popupMenus.len == menus + 1

    # Another project starts without the approvals of the last one.
    connectTo("plain")
    ed.showCode()
    place()
    byHand()
    suggested()
    choose("Suggest while typing")
    doAssert asked.len == 2
    typed("h")
    let other = expandFilename(root) / "Other"
    doAssert ide.newApplication(other, "Other")
    doAssert ide.inlineIdle() and ide.suggestion() == "" and
      not ide.codeItem.command("Suggest while typing").checked
    ide.trustFolder(other)
    ide.applyPrivacy()
    ed = ide.activeEditor()
    ed.showCode()
    c = ed.code
    place()
    discard server.requests()
    typed("h")
    rest(900)
    doAssert server.requests().len == 0
    byHand()
    pump(proc(): bool = asked.len == 3)
    idle()

    # Turning AI off behind the dialog ends the request that it was about.
    let answer = ide.askAgentLaunch
    ide.askAgentLaunch = proc(details: string): bool =
      ide.settings.aiEnabled = false
      ide.applyPrivacy()
      result = answer(details)
    choose("Suggest while typing")
    doAssert asked.len == 4 and ide.chat == nil and ide.aiInline == nil and server.requests().len <= 1
    ide.askAgentLaunch = answer
    ide.settings.aiEnabled = true
    ide.applyPrivacy()
    chat = ide.chat

    # Off means off: no hook, key, menu or worker is left.
    ed.showCode()
    place()
    press('k'.key, {ssCtrl})
    press('k'.key, {ssCtrl})   # The open menu goes too.
    ide.settings.aiEnabled = false
    ide.applyPrivacy()
    doAssert ide.aiInline == nil and ide.inlineKey == nil and ide.inlineEdit == nil and
      ide.inlineCaret == nil and ide.codeItem == nil
    hits = server.hits.load()
    place("proc greet() = discard\ngre")
    typed("e")
    ide.settle()
    doAssert ide.inlineIdle() and server.hits.load() == hits
    ide.close()

  cleaning()
  withTeam(exercise, jobs = false)
  echo "taiinline ok, longest pump ", slowest, " us"
