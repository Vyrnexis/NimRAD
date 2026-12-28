## Full shell wiring, including a real launch without nimradTrustAll.
import std/[assertions, os, tempfiles]
import nimvcl
import ide/[mainform, ideconfig, session]
when not defined(nimradNoAi):
  import std/[json, monotimes, strutils, times]
  import ide/[aibackend, aipanel, trustcmds]

when defined(checkAiTrust):
  static: doAssert not defined(nimradTrustAll)

proc exercise() =
  let root = createTempDir("chat-", "")
  defer: removeDir(root)
  let prefs = root / "settings.json"
  var settings = defaultSettings()
  settings.lspEnabled = false
  doAssert settings.saveSettings(prefs)
  Application.init()
  let ide = newIdeForm(settingsFile = prefs)
  ide.trustUnknown = false
  ide.showWindow(1000, 700)
  let folder = root / "Demo"
  doAssert ide.newApplication(folder, "Demo")
  doAssert ide.site.findPanel("aichat") == nil
  # Simulate an enabled layout in both builds without importing any AI UI.
  let oldPanel = newDockPanel(ide.site, "aichat", "AI Chat", newPanel(nil))
  ide.site.dock(oldPanel, ide.pnlEditors)
  let oldLayout = ide.site.saveLayout()
  ide.site.removePanel(oldPanel)
  discard ide.site.loadLayoutEx(oldLayout)
  doAssert ide.site.findPanel("aichat") == nil
  when defined(nimradNoAi):
    static: doAssert not compiles(ide.chat)
  else:
    ide.settings.aiEnabled = true
    ide.saveSettings()
    ide.applyPrivacy()
    let chat = ide.chat
    doAssert chat != nil and ide.chatJob == nil and ide.chatTimer == nil
    ide.chatItem.click()
    Application.processMessages(0)
    doAssert ide.pnlChat.state == dpDocked
    let saved = ide.site.saveLayout()
    doAssert "aichat" in saved
    let sentinel = root / "workspace"
    writeFile(sentinel, "unchanged")
    chat.command.text = getAppFilename()
    chat.arguments.text = $(%["fixture", sentinel])
    var consents = 0
    var allow = false
    ide.askAgentLaunch = proc(details: string): bool =
      inc consents
      doAssert "fixture" in details
      result = allow
    ide.trustFolder(folder, false)
    chat.composer.text = "keep this draft"
    chat.submitPrompt()
    doAssert consents == 0 and not ide.ai.active()
    ide.trustFolder(folder)
    chat.submitPrompt()
    doAssert consents == 1 and ide.chatJob == nil
    doAssert chat.composer.text == "keep this draft"
    # Revoke trust while the confirmation dialog is still open.
    ide.askAgentLaunch = proc(details: string): bool =
      ide.trustFolder(folder, false)
      result = true
    chat.submitPrompt()
    doAssert ide.chatJob == nil and chat.composer.text == "keep this draft"
    ide.trustFolder(folder)
    ide.askAgentLaunch = proc(details: string): bool = allow
    when defined(linux) and defined(amd64):
      if fileExists("/usr/bin/bwrap"):
        # The IDE test binary loads SDL before main. Build a standalone
        # fixture so the sandbox only needs the minimal glibc runtime.
        let fixture = root / "fakeacp"
        let source = currentSourcePath().parentDir() / "fakeacp.nim"
        doAssert execShellCmd("nim c --hints:off --nimcache:" & quoteShell(root / "cache") &
          " --out:" & quoteShell(fixture) & " " & quoteShell(source)) == 0
        chat.command.text = fixture
        allow = true
        proc pump(untilText = "") =
          let deadline = getMonoTime() + initDuration(seconds = 8)
          var slowest = 0'i64
          var frames = 0
          while ide.chatJob != nil:
            doAssert getMonoTime() < deadline
            let start = getMonoTime()
            Application.processMessages(0)
            slowest = max(slowest, (getMonoTime() - start).inMicroseconds)
            inc frames
            if untilText.len > 0 and untilText in chat.transcriptText(): break
            sleep(1)
          echo "pump_frames ", frames, " max_us ", slowest
          if untilText.len > 0: doAssert ide.chatJob != nil, chat.statusLabel.caption
        chat.requestRefresh()
        pump()
        doAssert chat.selectedModel() == "first", chat.statusLabel.caption
        doAssert chat.selectedEffort() == "low"
        chat.modelCombo.itemIndex = 1
        chat.modelCombo.onSelect(chat.modelCombo)
        pump()
        doAssert chat.selectedModel() == "second" and chat.selectedEffort() == "minimal"
        chat.effortCombo.itemIndex = 1
        writeFile(folder / "attached.txt", "inspected value")
        chat.references.text = "@file attached.txt"
        chat.inspectBtn.onClick(chat.inspectBtn)
        doAssert "inspected value" in chat.preview.text
        chat.composer.text = "check attachment"
        chat.submitPrompt()
        pump()
        chat.references.text = ""
        doAssert "second/max" & repeat('.', 99) in chat.transcriptText()
        doAssert ide.chatTimer == nil and not ide.ai.active()
        for action in ["stop", "revoke", "disable"]:
          chat.clearTranscript()
          chat.composer.text = "hang"
          chat.submitPrompt()
          pump("second/max")
          let id = ide.chatId
          let start = getMonoTime()
          case action
          of "stop": chat.requestStop()
          of "revoke": ide.trustFolder(folder, false)
          else:
            ide.settings.aiEnabled = false
            ide.applyPrivacy()
          let elapsed = (getMonoTime() - start).inMicroseconds
          echo action, "_us ", elapsed
          doAssert elapsed < 500_000
          doAssert ide.chatJob == nil and ide.chatTimer == nil and not ide.ai.active()
          doAssert not ide.ai.deliver(AgentEvent(id: id, kind: aeText, text: "late"))
          if action == "revoke": ide.trustFolder(folder)
        doAssert readFile(sentinel) == "unchanged"
    ide.settings.aiEnabled = false
    ide.applyPrivacy()
    ide.saveSettings()
    doAssert ide.chatItem == nil and ide.chat == nil
    doAssert not loadSettings(prefs).aiEnabled
    discard ide.site.loadLayoutEx(saved)
    doAssert ide.site.findPanel("aichat") == nil
  ide.close()

exercise()
