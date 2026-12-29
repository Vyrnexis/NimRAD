## AI Chat without a mouse, for a screen reader, and at 100% to 200% scale.
when not defined(nimradNoAi) and defined(posix):
  import std/[assertions, atomics, monotimes, os, strutils, tempfiles, times]
  import nimvcl
  import ide/[aibackend, aipanel, apiprotocol, ideaccessibility, ideconfig, ideform, mainform,
              session, trustcmds]
  import fakeprovider

  when defined(checkAiTrust):
    static: doAssert not defined(nimradTrustAll)

  var problems: seq[string] = @[]

  proc audit(ide: IdeForm, state: string) =
    ## Everything in the panel that takes focus or a click says what it is. Two controls
    ## with one name and description cannot be told apart.
    let builder = ide.ideAccessibilityBuilder()
    let snap = builder.buildA11ySnapshot(ide)
    var names: seq[string] = @[]
    for node in snap.nodes:
      if node.control == nil or not ide.chat.root.isAncestorOf(node.control): continue
      if asShowing notin node.states or asVisible notin node.states: continue
      if asFocusable notin node.states and not node.activatable: continue
      let name = $node.role & " " & node.name & " / " & node.description
      if node.name.strip().len == 0 or name in names:
        problems.add(state & ": " & (if name in names: "twice " else: "unnamed ") & name & node.value)
      names.add(name)
    doAssert names.len > 3, state

  proc reachable(ide: IdeForm, state: string) =
    ## Every enabled button, picker and field that is visible is a Tab stop.
    let stops = ide.chat.root.tabStops()
    if ide.chat.composer.enabled:
      let at = stops.find(ide.chat.composer)
      if at < 0 or stops[at + 1] notin ide.chat.composer.parent.tabStops():
        problems.add(state & ": Tab from the message does not go to the row below it")
    proc visit(c: Control) =
      if not c.visible or not c.enabled: return
      if c of Button or c of ComboBox or c of Edit or c of Memo or c of CheckBox or c of ListBox:
        # An editable picker leaves the stop to the field inside it.
        let inner = c of ComboBox and Container(c).controlCount > 0 and Container(c)[0] in stops
        if c notin stops and not inner: problems.add(state & ": no Tab stop for " & c.caption & " " & c.hint)
      if c of Container:
        for child in Container(c).children: visit(child)
    visit(ide.chat.root)

  proc fits(ide: IdeForm, state: string) =
    ## Nothing that acts is pushed out of the panel or squeezed to nothing.
    proc visit(c: Control, width: float32) =
      if not c.visible: return
      if c of Button or c of ComboBox or c of CheckBox:
        if c.width < 24 or c.height < 16:
          problems.add(state & ": squeezed " & c.caption & c.hint & " " & $c.width)
        elif c.left < -0.5 or c.left + c.width > c.parent.width + 0.5:
          problems.add(state & ": outside " & c.caption & " " & c.hint & " " & $c.left & " " & $c.width &
            " of " & $c.parent.width)
      if c of Container:
        for child in Container(c).children: visit(child, c.width)
    visit(ide.chat.root, ide.chat.root.width)
    if ide.chat.transcript.visible and ide.chat.transcript.height < 60:
      problems.add(state & ": no room for the conversation, " & $ide.chat.transcript.height)

  proc exercise() =
    let root = createTempDir("access-", "")
    defer: removeDir(root)
    let prefs = root / "settings.json"
    var settings = defaultSettings()
    settings.lspEnabled = false
    settings.aiEnabled = true
    doAssert settings.saveSettings(prefs)
    Application.init()
    let ide = newIdeForm(settingsFile = prefs)
    ide.trustUnknown = false
    ide.showWindow(1200, 800)
    let folder = root / "Demo"
    doAssert ide.newApplication(folder, "Demo")
    ide.trustFolder(folder)
    ide.applyPrivacy()
    let chat = ide.chat
    let server = startProvider()
    var asked = 0
    ide.askAgentLaunch = proc(details: string): bool =
      inc asked
      result = true
    proc pump(cond: proc(): bool) =
      let deadline = getMonoTime() + initDuration(seconds = 30)
      while not cond():
        doAssert getMonoTime() < deadline, chat.statusLabel.caption
        Application.processMessages(5)
    proc idle(): bool = ide.chatJob == nil and chat.localJob == nil
    let shots = getEnv("SHOTS")

    proc look(state: string) =
      ide.settle()
      ide.audit(state)
      ide.reachable(state)
      for scale in [1.0'f32, 1.5, 2.0]:
        Application.forceScale = scale
        ide.settle()
        ide.fits(state & " at " & $scale)
        if shots.len > 0: discard ide.screenshot(shots / state.replace(' ', '-') & "-" & $scale & ".png")
      Application.forceScale = 0
      ide.settle()

    ide.chatItem.click()
    look("setup")
    for i in 0..5:
      chat.provider.itemIndex = i
      chat.provider.onSelect(chat.provider)
      chat.lendSettings(true)
      look("settings " & $i)
    chat.lendSettings(false)

    # From here on only keys: choose the server, connect, ask, stop and ask again.
    chat.provider.itemIndex = 1
    chat.provider.onSelect(chat.provider)
    chat.lendSettings(true)   # As on the Options page, which holds the same controls.
    ide.settle()
    chat.apiUrl.text = server.base("hang")
    chat.composer.setFocus()
    while ide.activeControl != chat.apiConnectBtn:
      ide.pressKey(keyTab)
    ide.pressKey(keySpace)
    pump(idle)
    doAssert chat.ready() and asked == 1, chat.statusLabel.caption
    chat.lendSettings(false)
    ide.settle()
    look("ready")
    chat.composer.setFocus()
    ide.typeText("hello")
    ide.pressKey(keyEnter)
    doAssert ide.chatJob != nil and asked == 2, chat.statusLabel.caption
    pump(proc(): bool = "local" in chat.transcriptText())
    doAssert ide.activeControl == chat.composer
    look("busy")
    chat.composer.setFocus()
    ide.pressKey(keyEscape)
    doAssert ide.chatJob == nil and "Stopped" in chat.statusLabel.caption
    # Stop had the focus: it must not get lost when the button gives way to Send.
    chat.composer.text = "again"
    ide.pressKey(keyEnter)
    pump(proc(): bool = chat.transcriptText().count("local") == 2)
    chat.stopBtn.setFocus()
    ide.pressKey(keySpace)
    doAssert ide.chatJob == nil
    ide.settle()
    if not (ide.activeControl != nil and ide.activeControl.visible and
      chat.root.isAncestorOf(ide.activeControl)): problems.add("focus lost after Stop")
    # Context, settings, the change bar and jobs of several agents.
    chat.references.text = "@file unit1.nim\n@diagnostics"
    chat.inspector.visible = true
    chat.setCheckpoint(true)
    chat.showTeam(["plan · done · neon", "a · running · helium"], true, false, true)
    look("inspector")
    chat.inspector.visible = false
    chat.showTeam(["plan · done · neon", "a · running · helium"], true, false, true)
    doAssert chat.teamList.parent.visible
    look("agents")
    chat.showTeam([], false, false, false)
    # F6 leaves the panel and comes back.
    chat.composer.setFocus()
    ide.pressKey(keyF6)
    doAssert not chat.root.isAncestorOf(ide.activeControl)
    ide.pressKey(keyF6, {ssShift})
    doAssert ide.activeControl == chat.composer
    doAssert problems.len == 0, "\n" & problems.join("\n")
    ide.close()
    server.stop()
    echo "taiaccess ok"

  exercise()
