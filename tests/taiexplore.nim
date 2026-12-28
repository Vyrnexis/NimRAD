## Project access through the full IDE: what is remembered, and when it is forgotten.
when not defined(nimradNoAi) and defined(posix):
  import std/[assertions, os]
  import nimvcl
  import ide/[aihistory, aipanel, ideconfig, ideform, mainform, session, trustcmds]
  import ./faketeam

  when defined(checkAiTrust):
    static: doAssert not defined(nimradTrustAll)

  proc remembers() =
    ## Kept per project, beside the settings, and only while the project is trusted.
    let marker = prefs.parentDir() / "ai" / "explore" / projectKey(folder)
    doAssert not chat.readTools.checked and not fileExists(marker)
    chat.exploreItem.click()
    doAssert chat.readTools.checked and fileExists(marker) and getFileSize(marker) == 0
    doAssert getFilePermissions(marker) == {fpUserRead, fpUserWrite}
    chat.clearBtn.onClick(chat.clearBtn)
    doAssert chat.readTools.checked
    chat.exploreItem.click()
    doAssert not chat.readTools.checked and not fileExists(marker)
    chat.readTools.checked = true
    chat.readTools.onClick(chat.readTools)   # The same switch in Settings.
    doAssert fileExists(marker)

    # Another project starts without it, whatever its own folder contains.
    let other = root / "Other"
    doAssert ide.newApplication(other, "Other")
    createDir(other / "ai" / "explore")
    writeFile(other / "ai" / "explore" / projectKey(other), "")
    ide.trustFolder(other)
    ide.applyPrivacy()
    doAssert not chat.readTools.checked and chat.contextBtn.caption == "+ Context"
    doAssert ide.openProject(folder / "Demo.nimproj")
    ide.applyPrivacy()
    doAssert chat.readTools.checked

    # Turning AI off keeps the choice and writes nothing. Losing trust forgets it.
    ide.settings.aiEnabled = false
    ide.applyPrivacy()
    doAssert ide.chat == nil and fileExists(marker)
    ide.settings.aiEnabled = true
    ide.applyPrivacy()
    chat = ide.chat
    ide.chatItem.click()
    connect()
    doAssert chat.readTools.checked
    ide.trustFolder(folder, false)
    doAssert not chat.readTools.checked and not fileExists(marker)
    ide.trustFolder(folder)
    doAssert not chat.readTools.checked
    # The same when the trust ends while AI is off, or in another window.
    chat.exploreItem.click()
    ide.settings.aiEnabled = false
    ide.applyPrivacy()
    ide.trustFolder(folder, false)
    doAssert fileExists(marker)
    ide.settings.aiEnabled = true
    ide.applyPrivacy()
    doAssert not fileExists(marker)
    ide.trustFolder(folder)
    chat = ide.chat
    ide.chatItem.click()
    connect()
    doAssert not chat.readTools.checked
    var window = loadSettings(prefs)
    window.setTrust(folder, false)
    doAssert window.saveSettings(prefs)
    chat.exploreItem.click()
    doAssert not chat.readTools.checked and not fileExists(marker)
    ide.trustFolder(folder)
    # A local agent cannot explore, so it has nothing to remember.
    let provider = chat.provider.itemIndex
    chat.provider.itemIndex = 0
    chat.provider.onSelect(chat.provider)
    chat.readTools.checked = true
    chat.readTools.onClick(chat.readTools)
    doAssert not chat.readTools.checked and not fileExists(marker)
    doAssert not chat.readTools.parent.visible
    chat.provider.itemIndex = provider
    chat.provider.onSelect(chat.provider)
    connect()

  withTeam(proc() =
    ide.showError = proc(text: string) = doAssert false, text
    ide.askSave = proc(unitName: string): SaveChoice = scDiscard
    connect()
    saveProfiles()
    addRoute("tests", "helium")
    addRoute("coordinator", "neon")
    addRoute("explore", "light")
    remembers())
  echo "taiexplore ok, longest pump ", slowest, " us"
