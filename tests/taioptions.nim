## The AI page of Tools > Options: the chat's own settings, shown there and given back.
when not defined(nimradNoAi) and defined(posix):
  import std/[assertions, json, monotimes, os, strutils, tempfiles, times]
  import nimvcl
  import ide/[aibackend, aipanel, ideconfig, mainform, session, trustcmds]
  import fakeprovider

  when defined(checkAiTrust):
    static: doAssert not defined(nimradTrustAll)

  proc showing(c: Control): bool =
    ## With everything around it.
    result = true
    var at = c
    while at != nil and result:
      result = at.visible
      at = at.parent

  proc exercise() =
    let root = createTempDir("options-", "")
    defer: removeDir(root)
    let prefs = root / "settings.json"
    var settings = defaultSettings()
    settings.lspEnabled = false
    doAssert settings.saveSettings(prefs)
    Application.init()
    let ide = newIdeForm(settingsFile = prefs)
    ide.trustUnknown = false
    ide.showWindow(1200, 800)
    let folder = root / "Demo"
    doAssert ide.newApplication(folder, "Demo")
    ide.trustFolder(folder)
    let server = startProvider()
    var asked = 0
    ide.askAgentLaunch = proc(details: string): bool =
      inc asked
      result = true

    let loop = modalLoopProc
    defer: modalLoopProc = loop
    var opened = 0
    proc options(body: proc(f: Form, pages: PageControl)) =
      ## Run `body` while the dialog is open.
      modalLoopProc = proc(f: Form) =
        inc opened
        f.syncMetrics()
        discard f.paintIfDirty()
        for c in f.children:
          if c of PageControl: body(f, PageControl(c))
      if ide.chat == nil: ide.editorOptions(OptionsPageAi)
      else: ide.chat.settingsBtn.click()
    proc optIn(pages: PageControl): CheckBox =
      result = CheckBox(Container(Container(pages.activePage)[0])[0])

    # Off: only the switch. Turning it on needs OK, and starts nothing.
    options(proc(f: Form, pages: PageControl) =
      doAssert pages.activePageIndex == OptionsPageAi and f.activeControl == Control(optIn(pages))
      doAssert "Enable AI" in optIn(pages).caption and not optIn(pages).checked
      optIn(pages).checked = true
      f.modalResult = mrOk)
    let chat = ide.chat
    doAssert opened == 1 and chat != nil and asked == 0 and chat.budget.text == "0"

    # The settings of the chat move to the page. Connecting from there works at once.
    let shots = getEnv("SHOTS")
    options(proc(f: Form, pages: PageControl) =
      doAssert pages.activePage.isAncestorOf(chat.setupView) and chat.provider.showing()
      chat.provider.itemIndex = 1
      chat.provider.onSelect(chat.provider)
      chat.apiUrl.text = server.base("plain")
      chat.apiConnectBtn.click()
      let deadline = getMonoTime() + initDuration(seconds = 15)
      while ide.chatJob != nil:
        doAssert getMonoTime() < deadline
        Application.processMessages(5)
      doAssert asked == 1 and chat.ready() and "Connected" in chat.statusLabel.caption, chat.statusLabel.caption
      chat.budget.text = "2.5"
      if shots.len > 0:
        for i in 0..4:
          chat.provider.itemIndex = [0, 1, 4, 5, 1][i]
          chat.provider.onSelect(chat.provider)
          Application.processMessages(5)
          discard f.paintIfDirty()
          discard f.screenshot(shots / "options-" & $i & ".png")
        chat.apiUrl.text = server.base("plain")
      f.modalResult = mrOk)
    doAssert opened == 2 and chat.setupView.parent == chat.root and not chat.provider.showing()
    doAssert parseFile(prefs)["aiLimit"].getStr() == "2.5" and loadSettings(prefs).aiLimit == "2.5"

    # Cancel brings the limit back, but not a connection.
    options(proc(f: Form, pages: PageControl) =
      chat.budget.text = "100"
      f.modalResult = mrCancel)
    doAssert opened == 3 and chat.budget.text == "2.5" and loadSettings(prefs).aiLimit == "2.5"
    doAssert chat.setupView.parent == chat.root

    # The number is kept for the next start, what was spent is not. Nonsense is no limit.
    let next = newIdeForm(settingsFile = prefs)
    next.applyPrivacy()
    doAssert next.chat.budget.text == "2.5" and next.aiLedger.spent == 0
    for bad in ["-1", "1e9", "9999999999", ""]:
      var j = parseFile(prefs)
      j["aiLimit"] = %bad
      writeFile(prefs, $j)
      doAssert loadSettings(prefs).aiLimit == "", bad

    # Turning it off takes the panel away, and the page is only the switch again.
    options(proc(f: Form, pages: PageControl) =
      optIn(pages).checked = false
      doAssert not chat.provider.showing()
      f.modalResult = mrOk)
    doAssert ide.chat == nil and not loadSettings(prefs).aiEnabled

  exercise()
  echo "taioptions ok"
