## Exercise the menu actions and the actual modal viewer with an unsaved buffer.
import std/[assertions, os, tempfiles, strutils, times, monotimes]
import nimvcl
import ide/[mainform, project, uniteditor, session, actions, gitdiff, proctree]

proc item(menu: MenuItem, title: string): MenuItem =
  for i in 0 ..< menu.count:
    if menu[i].caption == title: return menu[i]
  raise newException(ValueError, "Missing command " & title)

proc run() =
  let root = createTempDir("nimrad-compare-", "")
  defer: removeDir(root)
  Application.init()
  let ide = newIdeForm(settingsFile = root / "settings.json", diskCheckDelay = 3600)
  ide.showWindow(1200, 800)
  ide.askSave = proc(name: string): SaveChoice = scDiscard
  defer: ide.close()
  ide.refreshActions()
  doAssert not ide.acts[aCompareSaved].enabled and not ide.acts[aCompareHead].enabled
  doAssert ide.newApplication(root / "Diff", "Diff")
  let ed = ide.openUnit("unit1")
  ed.showCode()
  ide.refreshActions()
  let file = ide.project.dir / "unit1.nim"
  let original = readFile(file)
  let disk = ed.code.text
  let oldLoop = modalLoopProc
  defer: modalLoopProc = oldLoop
  var opened = 0
  var left, right, caption: string
  modalLoopProc = proc(f: Form) =
    f.syncMetrics()
    discard f.paintIfDirty()
    doAssert f.activeControl of DiffView
    let view = DiffView(f.activeControl)
    inc opened
    caption = view.leftCaption
    left = view.comparison.left.join("\n")
    right = view.comparison.right.join("\n")
    doAssert view.changeCount > 0
    Application.dispatch(PlatformEvent(kind: ekKeyDown, windowId: f.win.id, key: keyEscape))
    doAssert f.modalResult == mrCancel

  let menu = ide.menu.items[0]
  let tabs = ide.pages.popupMenu.items
  menu.item("Compare with Saved").click()
  doAssert ide.status.panels[ord spMessage].text == "No changes" and opened == 0
  ed.showDesigner()
  menu.item("Compare with Saved").click()
  doAssert ide.status.panels[ord spMessage].text == "No changes" and opened == 0
  ed.showCode()
  doAssert ide.compareVersion(ed, false, disk.replace("\n", "\r\n"), "CRLF").msg == "No changes"
  ed.code.insertAt((0, 0), "# unsaved\n")
  tabs.item("Compare with Saved").click()
  doAssert opened == 1 and caption == "Saved - unit1.nim"
  doAssert left == disk and right == ed.code.text
  doAssert ed.modified and readFile(file) == original
  writeFile(file, "# on disk\n" & original)
  menu.item("Compare with Saved").click()
  doAssert opened == 2 and left.startsWith("# on disk") and right.startsWith("# unsaved")
  writeFile(file, repeat("x", MaxCompareBytes + 1))
  menu.item("Compare with Saved").click()
  doAssert opened == 2 and "too large" in ide.status.panels[ord spMessage].text
  writeFile(file, original)

  if gitAvailable():
    proc git(args: openArray[string]) =
      let r = runChildCapture("git", args, file.parentDir)
      doAssert r.ok and r.exitCode == 0, r.output
    git(["init"])
    git(["add", "unit1.nim"])
    git(["-c", "user.name=Test", "-c", "user.email=test@example.com", "commit", "-m", "initial"])
    tabs.item("Compare with Git HEAD").click()
    doAssert opened == 2
    let deadline = getMonoTime() + initDuration(seconds = 10)
    while opened == 2 and getMonoTime() < deadline: Application.processMessages(20)
    doAssert opened == 3 and caption == "Git HEAD - unit1.nim"
    doAssert left == disk and right == ed.code.text
    doAssert ed.modified and readFile(file) == original

    # A newer comparison supersedes the Git request. Queue a second
    # file as a barrier so this check does not depend on Git's speed.
    ide.compareHead(ed)
    ide.compareSaved(ed)
    doAssert opened == 4
    var drained = false
    requestGitHead(file.parentDir / "missing.nim", proc(content, error: string) = drained = true)
    let until = getMonoTime() + initDuration(seconds = 10)
    while not drained and getMonoTime() < until: Application.processMessages(20)
    doAssert drained and opened == 4

  doAssert ed.viewFormAsText()
  let formFile = ide.project.dir / "unit1.nif"
  let before = readFile(formFile)
  ed.formText.insertAt((0, 0), "unapplied\n")
  menu.item("Compare with Saved").click()
  doAssert caption == "Saved - unit1.nif" and right == ed.formText.text
  doAssert ed.textPending and ed.textViewVisible and readFile(formFile) == before

run()
