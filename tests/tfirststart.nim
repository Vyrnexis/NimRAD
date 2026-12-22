## First-run starter strip, 1024x720 idle Messages collapse, and saved layout preservation.
import std/[os, strutils, unittest]
import nimvcl
import ide/[ideconfig, mainform, project, session, uniteditor]

proc findChild(parent: Container, name: string): Control =
  for ch in parent.children:
    if ch.name == name: return ch
  nil

proc makeOtherProject(dir: string): string =
  let p = newApplicationProject(dir, "OtherApp")
  p.filePath

let root = getTempDir() / ("nimrad-firststart-" & $getCurrentProcessId())
removeDir(root)
createDir(root)

Application.init()

suite "first-run starter strip":
  test "settings round-trip starterDismissed":
    let cfg = root / "cfg.json"
    var s = defaultSettings()
    check not s.starterDismissed
    s.starterDismissed = true
    check saveSettings(s, cfg)
    check loadSettings(cfg).starterDismissed

  test "1024x720 first launch shows strip, hides idle Messages, keeps Focus Mode reachable":
    let cfg = root / "first1024" / "settings.json"
    let ide = newIdeForm(settingsFile = cfg, width = 1024, height = 720)
    ide.showError = proc(msg: string) = discard
    ide.showWindow(1024, 720)
    ide.startup(defaultDir = root / "first1024" / "Project1")
    ide.sync()
    ide.settle()
    let strip = ide.starterStrip
    check strip != nil and strip.visible
    check ide.site.top >= strip.top + strip.height
    check ide.pnlMessages.state == dpHidden

    let loc = Label(findChild(strip, "firstRunLocation"))
    let openBtn = Button(findChild(strip, "firstRunOpen"))
    let tutBtn = Button(findChild(strip, "firstRunTutorial"))
    let focusBtn = Button(findChild(strip, "firstRunFocus"))
    let dismissBtn = Button(findChild(strip, "firstRunDismiss"))
    check loc != nil and openBtn != nil and tutBtn != nil and focusBtn != nil and dismissBtn != nil
    check ide.project.dir in loc.caption
    for b in [openBtn, tutBtn, focusBtn, dismissBtn]:
      check b.visible and b.left >= 0 and b.left + b.width <= strip.width

    # Focus Mode toggles on and off and stays reachable from the strip
    focusBtn.click()
    ide.settle()
    check ide.focusMode
    check strip.visible and focusBtn.visible
    check ide.pnlTree.state == dpHidden
    focusBtn.click()
    ide.settle()
    check not ide.focusMode
    check ide.pnlTree.state != dpHidden
    check ide.pnlMessages.state == dpHidden

    # Tutorial opens docs/tutorial.md read-only inside the IDE
    tutBtn.click()
    ide.settle()
    check ide.activeEditor != nil and ide.activeEditor.isExternal
    check ide.activeEditor.unitName == "Tutorial [RO]"

    # Open cancels cleanly without hiding strip, then opens another project and hides strip
    let otherPath = makeOtherProject(root / "other1024")
    var pick = ""
    ide.pickFile = proc(title: string, filters: seq[(string, string)]): string = pick
    openBtn.click()
    ide.settle()
    check strip.visible
    pick = otherPath
    openBtn.click()
    ide.settle()
    check ide.project != nil and ide.project.filePath == otherPath
    check not strip.visible
    check ide.pnlMessages.state != dpHidden

    ide.close()

  test "dismiss persists starterDismissed across restarts":
    let cfg = root / "dismiss" / "settings.json"
    let ide = newIdeForm(settingsFile = cfg, width = 1024, height = 720)
    ide.showWindow(1024, 720)
    ide.startup(defaultDir = root / "dismiss" / "Project1")
    ide.settle()
    let strip = ide.starterStrip
    check strip != nil and strip.visible
    Button(findChild(strip, "firstRunDismiss")).click()
    ide.settle()
    check not strip.visible
    check ide.settings.starterDismissed
    check loadSettings(cfg).starterDismissed
    ide.close()

  test "1360x860 first launch keeps Messages visible":
    let cfg = root / "first1360" / "settings.json"
    let ide = newIdeForm(settingsFile = cfg, width = 1360, height = 860)
    var enlarged = ide.font
    enlarged.size *= 1.25
    ide.font = enlarged
    ide.startup(defaultDir = root / "first1360" / "Project1")
    ide.showWindow(1360, 860)
    for child in ide.starterStrip.children:
      if child of Button: check child.width >= child.preferredSize.w
    ide.sync()
    ide.settle()
    let strip = ide.starterStrip
    check strip != nil and strip.visible
    check ide.pnlMessages.state != dpHidden
    ide.close()

  test "returning user with saved layout keeps layout and sees no strip":
    let cfg = root / "returning" / "settings.json"
    # First create a saved layout with Messages visible
    let seed = newIdeForm(settingsFile = cfg, width = 1024, height = 720)
    seed.showWindow(1024, 720)
    let savedLayout = seed.site.saveLayout()
    seed.close()
    var s = defaultSettings()
    s.layout = savedLayout
    check saveSettings(s, cfg)

    let ide = newIdeForm(settingsFile = cfg, width = 1024, height = 720)
    ide.showWindow(1024, 720)
    ide.startup(defaultDir = root / "returning" / "Project1")
    ide.settle()
    let strip = ide.starterStrip
    check strip == nil or not strip.visible
    check ide.pnlMessages.state != dpHidden
    ide.close()

  test "returning user with deleted recent project sees no strip and keeps Messages":
    let cfg = root / "stale-recent" / "settings.json"
    var s = defaultSettings()
    s.recentProjects = @[root / "gone" / "gone.nimproj"]
    check saveSettings(s, cfg)

    let ide = newIdeForm(settingsFile = cfg, width = 1024, height = 720)
    ide.showWindow(1024, 720)
    ide.startup(defaultDir = root / "stale-recent" / "Project1")
    ide.settle()
    let strip = ide.starterStrip
    check strip == nil or not strip.visible
    check ide.pnlMessages.state != dpHidden
    ide.close()

  test "explicit existing project and reopened starter project show no strip":
    let projPath = makeOtherProject(root / "explicit")
    let cfg = root / "explicit-cfg" / "settings.json"
    let ide = newIdeForm(settingsFile = cfg, width = 1024, height = 720)
    ide.showWindow(1024, 720)
    ide.startup(defaultDir = root / "explicit-cfg" / "Project1", project = projPath)
    ide.settle()
    let strip = ide.starterStrip
    check strip == nil or not strip.visible
    check ide.pnlMessages.state != dpHidden
    ide.close()

    # Reopen existing Project1 from defaultDir
    let starterDir = root / "reopen" / "Project1"
    discard newApplicationProject(starterDir, "Project1")
    let cfg2 = root / "reopen-cfg" / "settings.json"
    let ide2 = newIdeForm(settingsFile = cfg2, width = 1024, height = 720)
    ide2.showWindow(1024, 720)
    ide2.startup(defaultDir = starterDir)
    ide2.settle()
    let strip2 = ide2.starterStrip
    check strip2 == nil or not strip2.visible
    check ide2.pnlMessages.state != dpHidden
    ide2.close()

  test "second launch after first launch without dismiss does not show strip again":
    let cfg = root / "second" / "settings.json"
    let starterDir = root / "second" / "Project1"
    let ide1 = newIdeForm(settingsFile = cfg, width = 1024, height = 720)
    ide1.showWindow(1024, 720)
    ide1.startup(defaultDir = starterDir)
    ide1.settle()
    check ide1.starterStrip != nil and ide1.starterStrip.visible
    ide1.close()

    let ide2 = newIdeForm(settingsFile = cfg, width = 1024, height = 720)
    ide2.showWindow(1024, 720)
    ide2.startup(defaultDir = starterDir)
    ide2.settle()
    let strip2 = ide2.starterStrip
    check strip2 == nil or not strip2.visible
    ide2.close()

Application.shutdown()
removeDir(root)
