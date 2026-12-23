## Automatic designer panel adaptation and capability-based action availability
## for folder-backed workspaces vs manifest `.nimproj` projects.

import std/[os, sequtils, strutils, unittest]
import nimvcl
import ide/[actions, fileio, ideconfig, ideeditors, ideform, mainform,
            project, projectcommands, session, uniteditor]

if not existsEnv("SDL_VIDEO_DRIVER"): putEnv("SDL_VIDEO_DRIVER", "offscreen")
putEnv("SDL_RENDER_DRIVER", "software")

let root = canonicalPath(getTempDir()) / ("nimrad-folderlayout-" & $getCurrentProcessId())
removeDir(root)
createDir(root)

let lockDir = root / "locks"
createDir(lockDir)

Application.init()

var errors: seq[string]

proc stubDialogs(ide: IdeForm) =
  errors.setLen 0
  ide.projectLockDir = lockDir
  ide.lsp.autoStart = false
  ide.showError = proc(text: string) = errors.add text
  ide.askSave = proc(unitName: string): SaveChoice = scDiscard
  ide.askOverwrite = proc(text: string): bool = false
  ide.askMissing = proc(unitName: string, files: seq[string]): MissingChoice = mcCancel
  ide.askLocked = proc(projectName: string, pid: int): bool = false
  ide.askTrash = proc(unitName: string, files: seq[string]): bool = false
  ide.askConvertForms = proc(forms: seq[string], target: string, atOpen: bool): bool = false
  ide.askText = proc(caption, prompt: string, value: var string): bool = false
  ide.pickFile = proc(title: string, filters: seq[(string, string)]): string = ""
  ide.pickFolder = proc(title: string): string = ""
  ide.pickItem = proc(title: string, items: seq[string], selected: int): int = -1
  ide.askOutsideFolders = proc(projectName: string, folders: seq[string]): bool = false

proc makeFolder(name: string, files: openArray[(string, string)]): string =
  let dir = root / name
  createDir(dir)
  for (rel, content) in files:
    let full = dir / rel
    createDir(full.parentDir)
    writeFile(full, content)
  canonicalPath(dir)

proc makePairedFormSources(): tuple[nimText, nifText: string] =
  let seedDir = root / "seed_app"
  removeDir(seedDir)
  let p = newApplicationProject(seedDir, "SeedApp")
  result = (readFile(seedDir / "unit1.nim"), readFile(seedDir / "unit1.nif"))
  discard p
  removeDir(seedDir)

let (sampleFormNim, sampleFormNif) = makePairedFormSources()

proc visibleLayout(site: DockSite): string =
  ## The docked part of the layout; a reload rounds the hidden panels' hints.
  let text = site.saveLayout()
  text[0 ..< text.find(",\"floats\"")]

proc designerPanelsHidden(ide: IdeForm): bool =
  ide.pnlPalette.state == dpHidden and
    ide.pnlInspector.state == dpHidden and
    ide.pnlTree.state == dpHidden

proc designerPanelsVisible(ide: IdeForm): bool =
  ide.pnlPalette.state != dpHidden and
    ide.pnlInspector.state != dpHidden and
    ide.pnlTree.state != dpHidden

suite "folder automatic designer chrome":
  test "opening plain folder hides designer panels without clobbering saved layout":
    let sf = root / "plain_settings.json"
    let ide = newIdeForm(settingsFile = sf)
    stubDialogs(ide)
    ide.showWindow(1280, 760)
    check ide.designerPanelsVisible()
    check ide.settings.designLayout == ""

    let plainDir = makeFolder("plain_ws", @[
      ("main.nim", "echo \"hello\"\n")
    ])
    check ide.openFolder(plainDir)
    ide.sync()
    check ide.autoCodeLayoutActive
    check ide.designerPanelsHidden()
    check ide.pnlExplorer.state != dpHidden
    check ide.pnlProject.state != dpHidden
    check ide.pnlMessages.state != dpHidden
    check ide.settings.designLayout == ""
    check not ide.acts[aCodeLayout].checked

    # Saving layout / closing the IDE must NOT persist temporary automatic hiding
    ide.saveLayout()
    let savedDuringFolder = loadSettings(sf)
    check savedDuringFolder.designLayout == ""
    ide.close()

    # Restarting with no project or a .nimproj restores the user's base layout
    let next = newIdeForm(settingsFile = sf)
    stubDialogs(next)
    next.showWindow(1280, 760)
    check next.designerPanelsVisible()
    check next.settings.designLayout == ""
    next.close()

  test "Files sits on the left with its neighbours, and the folder arrangement is remembered":
    let sf = root / "files_settings.json"
    let ide = newIdeForm(settingsFile = sf)
    stubDialogs(ide)
    ide.showWindow(1280, 760)
    ide.site.dock(ide.pnlGitChanges, ide.pnlTree)      # shares the designer's column
    let base = ide.site.visibleLayout()
    let ws = makeFolder("files_ws", @[("src/main.nim", "echo 1\n")])
    check ide.openFolder(ws)
    ide.sync()
    ide.settle
    check ide.pnlProject.caption == "Files"
    check ide.pnlProject.group.panels == @[ide.pnlProject, ide.pnlGitChanges]
    check ide.site.groupRect(ide.pnlProject.group).x < ide.site.groupRect(ide.pnlEditors.group).x
    check ide.site.groupRect(ide.pnlExplorer.group).y > ide.site.groupRect(ide.pnlProject.group).y

    ide.pnlExplorer.hide()                             # the user's own choice
    check ide.closeProject()
    check ide.site.visibleLayout() == base
    check ide.pnlProject.caption == "Project Manager"
    check ide.openFolder(ws)
    ide.sync()
    check ide.pnlExplorer.state == dpHidden
    ide.pnlProject.hide()
    ide.close()

    let next = newIdeForm(settingsFile = sf)
    stubDialogs(next)
    next.showWindow(1280, 760)
    check next.site.visibleLayout() == base
    check next.openFolder(ws)
    next.sync()
    check next.pnlExplorer.state == dpHidden
    check next.pnlProject.state == dpDocked            # opening a folder always shows its files
    next.resetLayout()
    check next.pnlExplorer.state == dpDocked
    next.close()

  test "Code Layout on and off keeps the folder's own arrangement":
    let ide = newIdeForm(settingsFile = root / "toggle_settings.json")
    stubDialogs(ide)
    ide.showWindow(1280, 760)
    check ide.openFolder(makeFolder("toggle_ws", @[("main.nim", "echo 1\n")]))
    ide.sync()
    ide.pnlExplorer.hide()
    let mine = ide.site.visibleLayout()
    ide.toggleCodeLayout()
    check ide.pnlExplorer.state == dpDocked
    ide.toggleCodeLayout()
    ide.sync()
    check ide.site.visibleLayout() == mine
    ide.close()

  test "empty folder hides designer panels and closing restores them":
    let sf = root / "empty_settings.json"
    let ide = newIdeForm(settingsFile = sf)
    stubDialogs(ide)
    ide.showWindow(1280, 760)
    let emptyDir = makeFolder("empty_ws", @[])
    check ide.openFolder(emptyDir)
    ide.sync()
    check ide.editors.len == 0
    check ide.autoCodeLayoutActive
    check ide.designerPanelsHidden()
    check ide.pnlProject.state != dpHidden
    check ide.closeProject()
    check not ide.autoCodeLayoutActive
    check ide.designerPanelsVisible()
    ide.close()

  test "paired form restores designer panels; plain tab, code view, and text view hide them":
    let sf = root / "paired_settings.json"
    let ide = newIdeForm(settingsFile = sf)
    stubDialogs(ide)
    ide.showWindow(1280, 760)

    let wsDir = makeFolder("paired_ws", @[
      ("main.nim", "echo \"plain\"\n"),
      ("unit1.nim", sampleFormNim),
      ("unit1.nif", sampleFormNif),
      ("coinc.nim", "echo \"no loadForm\"\n"),
      ("coinc.nif", sampleFormNif)
    ])
    check ide.openFolder(wsDir)
    ide.sync()
    # Active tab is plain main.nim -> hidden
    check ide.activeEditor.unitName == "main.nim"
    check ide.autoCodeLayoutActive
    check ide.designerPanelsHidden()

    # Coincidental filename match stays plain text -> hidden
    let coincEd = ide.openWorkspaceFile(wsDir / "coinc.nim")
    check coincEd != nil
    check not coincEd.isForm
    ide.sync()
    check ide.autoCodeLayoutActive
    check ide.designerPanelsHidden()

    # Opening recognized paired form in Design view -> restored
    let formEd = ide.openWorkspaceFile(wsDir / "unit1.nim")
    check formEd != nil
    check formEd.isForm
    check formEd.hasDesigner
    formEd.showDesigner()
    ide.sync()
    check not ide.autoCodeLayoutActive
    check ide.designerPanelsVisible()
    check ide.pnlExplorer.state == dpHidden

    # Switching to Code view -> hidden
    ide.toggleView()
    ide.sync()
    check ide.autoCodeLayoutActive
    check ide.designerPanelsHidden()

    # Switching back to Design view -> restored
    ide.toggleView()
    ide.sync()
    check not ide.autoCodeLayoutActive
    check ide.designerPanelsVisible()

    # Switching to Form Text view -> hidden
    ide.toggleFormText()
    ide.sync()
    check ide.autoCodeLayoutActive
    check ide.designerPanelsHidden()

    # Back from Form Text view -> restored
    ide.toggleFormText()
    ide.sync()
    check not ide.autoCodeLayoutActive
    check ide.designerPanelsVisible()

    # Split view keeps designer panels visible even when code pane takes focus
    check ide.toggleSplitView()
    formEd.code.setFocus()
    ide.sync()
    check not ide.autoCodeLayoutActive
    check ide.designerPanelsVisible()

    # Switching to plain tab hides them again
    discard ide.openWorkspaceFile(wsDir / "main.nim")
    ide.sync()
    check ide.autoCodeLayoutActive
    check ide.designerPanelsHidden()

    # Closing plain main.nim moves to coinc.nim (still plain -> hidden);
    # closing coinc.nim returns to split form unit1.nim -> restored
    check ide.closeEditor(ide.activeEditor, promptSave = false)
    ide.sync()
    check ide.activeEditor.unitName == "coinc.nim"
    check ide.autoCodeLayoutActive
    check ide.designerPanelsHidden()
    check ide.closeEditor(ide.activeEditor, promptSave = false)
    ide.sync()
    check ide.activeEditor.unitName == "unit1.nim"
    check not ide.autoCodeLayoutActive
    check ide.designerPanelsVisible()

    # Reset layout while on plain tab resets cleanly and re-applies auto-hide
    discard ide.openWorkspaceFile(wsDir / "main.nim")
    ide.sync()
    check ide.autoCodeLayoutActive
    ide.resetLayout()
    ide.sync()
    check ide.settings.designLayout == ""
    check ide.autoCodeLayoutActive
    check ide.designerPanelsHidden()

    # Repeated sync calls with unchanged state are safe no-ops
    let savedBefore = ide.autoSavedDesignLayout
    ide.syncDesignerChrome()
    ide.syncDesignerChrome()
    check ide.autoSavedDesignLayout == savedBefore

    check ide.closeProject()
    ide.close()

  test "manual Code Layout toggle and Focus Split View are respected":
    let sf = root / "manual_settings.json"
    let ide = newIdeForm(settingsFile = sf)
    stubDialogs(ide)
    ide.showWindow(1280, 760)

    let wsDir = makeFolder("manual_ws", @[
      ("main.nim", "echo \"plain\"\n"),
      ("unit1.nim", sampleFormNim),
      ("unit1.nif", sampleFormNif)
    ])
    check ide.openFolder(wsDir)
    ide.sync()
    check ide.autoCodeLayoutActive
    check ide.designerPanelsHidden()

    # User explicitly turns on manual Code Layout while auto-hidden
    ide.toggleCodeLayout()
    ide.refreshActions()
    check ide.settings.designLayout.len > 0
    check not ide.autoCodeLayoutActive
    check ide.acts[aCodeLayout].checked
    check ide.designerPanelsHidden()

    # Switching to a form in Design view must RESPECT manual Code Layout
    let formEd = ide.openWorkspaceFile(wsDir / "unit1.nim")
    check formEd != nil
    formEd.showDesigner()
    ide.sync()
    check ide.designerPanelsHidden()
    check ide.acts[aCodeLayout].checked

    # Turning manual Code Layout off restores the true base designer layout
    ide.toggleCodeLayout()
    ide.refreshActions()
    check ide.settings.designLayout == ""
    check not ide.acts[aCodeLayout].checked
    check ide.designerPanelsVisible()

    # Focus Split View hides all panels and restores cleanly without clobbering state
    ide.toggleFocusSplit()
    check ide.focusMode
    check ide.focusedSplit == formEd
    ide.sync()
    check ide.designerPanelsHidden()
    ide.toggleFocusSplit()
    check not ide.focusMode
    check ide.designerPanelsVisible()

    check ide.closeProject()
    ide.close()

  test "manifest .nimproj retains established default designer layout":
    let sf = root / "nimproj_settings.json"
    let ide = newIdeForm(settingsFile = sf)
    stubDialogs(ide)
    ide.showWindow(1280, 760)

    let plainDir = makeFolder("switch_plain_ws", @[
      ("main.nim", "echo 1\n")
    ])
    check ide.openFolder(plainDir)
    ide.sync()
    check ide.autoCodeLayoutActive
    check ide.designerPanelsHidden()

    # Opening a .nimproj restores designer panels and keeps them visible even in code view
    let projDir = root / "ManifestApp"
    check ide.newApplication(projDir, "ManifestApp")
    let ed = ide.openUnit("unit1")
    check ed != nil
    ed.showCode()
    ide.sync()
    check not ide.autoCodeLayoutActive
    check ide.designerPanelsVisible()
    check ide.closeProject()
    ide.close()

suite "folder capability-based action availability and guards":
  test "manifest-only and inactive designer actions disabled; source/build/run/search/git/test/terminal enabled":
    let sf = root / "actions_settings.json"
    let ide = newIdeForm(settingsFile = sf)
    stubDialogs(ide)
    ide.showWindow(1280, 760)

    let wsDir = makeFolder("actions_ws", @[
      ("main.nim", "echo \"hi\"\n"),
      ("unit1.nim", sampleFormNim),
      ("unit1.nif", sampleFormNif)
    ])
    check ide.openFolder(wsDir)
    ide.refreshActions()

    # Manifest-only actions must be disabled in folder workspaces
    for id in [aNewForm, aNewFrame, aNewDataModule, aNewInheritedForm,
               aSaveProjectAs, aAddToProject, aAddFont, aRemoveFont,
               aRemoveFromProject, aDeleteUnit, aConvertForms, aProjectOptions]:
      check not ide.acts[id].enabled

    # Designer actions must be disabled on plain .nim file
    for id in [aToggleView, aViewFormAsText, aAnchorEditor, aInsertFrame,
               aDesignerPreview, aAlignDlg, aSizeDlg, aTabOrder,
               aBringToFront, aSendToBack, aAlignLefts, aAlignTops,
               aCenterH, aCenterV, aPointer]:
      check not ide.acts[id].enabled

    # Source, build, run, search, navigation, git, test, and terminal actions remain enabled
    for id in [aSave, aSaveAll, aBuildProfiles, aSwitchProfile, aToggleProfileFav,
               aRunParameters, aCompile, aBuild, aSyntaxCheck, aRun,
               aFind, aReplace, aFindInFiles, aReplaceInFiles, aQuickOpen,
               aViewGitChanges, aRunTestFile, aRunAllTests, aRerunFailedTests,
               aViewTests, aViewTerminal, aViewTerminalHistory, aOpenFolder, aOpenProject]:
      check ide.acts[id].enabled

    # Command handlers reject direct invocation on folder workspaces without mutating disk
    let entriesBefore = toSeq(walkDir(wsDir)).len
    check ide.newForm() == nil
    check ide.newFrameUnit() == nil
    check ide.newDataModuleUnit() == nil
    check ide.newInheritedForm("unit1") == nil
    check not ide.addToProject(wsDir / "main.nim")
    check not ide.addFontFile(wsDir / "missing.ttf")
    check not ide.removeFont("missing.ttf")
    check not ide.removeFromProject("main.nim")
    check not ide.deleteUnitToTrash("main.nim")
    check not ide.convertFormsToNif()
    check not ide.saveProjectAs("Renamed")
    check not ide.renameProject("Renamed")
    check not ide.renameUnit("main.nim", "renamed.nim")
    ide.applyOptions(ProjectOptions(outputDir: "out"))
    ide.showProjectOptions()
    check not ide.insertFrame("unit1")
    check errors.len > 0
    check toSeq(walkDir(wsDir)).len == entriesBefore
    check ide.project.name == "actions_ws"

    # Recognized paired form enables designer view actions, while manifest-only actions stay disabled
    let formEd = ide.openWorkspaceFile(wsDir / "unit1.nim")
    check formEd != nil
    formEd.showDesigner()
    ide.refreshActions()
    check ide.acts[aToggleView].enabled
    check ide.acts[aViewFormAsText].enabled
    check ide.acts[aDesignerPreview].enabled
    check ide.acts[aPointer].enabled
    check not ide.acts[aInsertFrame].enabled
    for id in [aNewForm, aNewFrame, aNewDataModule, aNewInheritedForm,
               aSaveProjectAs, aAddFont, aRemoveFromProject, aConvertForms, aProjectOptions]:
      check not ide.acts[id].enabled

    check ide.closeProject()
    ide.close()

removeDir(root)
