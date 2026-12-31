## Menus, toolbars, docking and the wiring of the actions of the window.

import nimvcl
when not defined(nimradNoAi): import ./aichat
import nimvcl/controls/inspector
import std/[options, os, strutils, tables]
import nimvcl/dsl/[props, props_std]
import ./[bookmarks, project, folderproject, messages, ideconfig, icons, actions, palette,
          projecttree, messagespanel, todopanel, terminalpanel, clippanel, codeexplorer, uniteditor, quickfix,
          ideform, idedialogs, ideeditors, designcmds, treereorder, projectcommands, buildcontroller,
          quickfixes, findcmds, codecmds, outlinecmds, lspcmds, navhistory, healthcheck, restorecmds, comparecmds, branchcmds, hintscmds,
          gitchanges, gitchangespanel, gitchangescmds, testcmds, trustcmds]

proc setDark*(ide: IdeForm, dark: bool) =
  ide.settings.theme = if dark: "dark" else: "light"
  Application.theme = if dark: themeDark() else: themeLight()
  if ide.ideIcons != nil:          # the icons' accents follow the background
    ide.ideIcons.images = makeIdeIcons(ide.ideIcons.width.int, dark).images
  if ide.palIcons != nil:
    ide.palIcons.images = makePaletteIcons(ide.palIcons.width.int, dark).images.images
  ide.applyEditorFont()
  ide.refreshActions()

proc applyPrivacy*(ide: IdeForm) =
  ## Apply privacy choices at startup and after accepting Options.
  when not defined(nimradNoAi): ide.syncChat()
  if ide.terminal != nil: ide.terminal.recording = ide.settings.recordTerminalHistory
  if ide.clipboard != nil: ide.clipboard.recording = ide.settings.recordClipboardHistory
  if ide.clipboard != nil: ide.clipboard.maxBytes = ide.settings.clipboardMaxBytes

proc currentEditorOptions*(ide: IdeForm): EditorOptions =
  ## The settings as the Options dialog shows them.
  let s = ide.settings
  result = EditorOptions(fontFamily: s.editorFontFamily, fontSize: s.editorFontSize,
                tabWidth: s.editorTabWidth, insertSpaces: s.editorInsertSpaces,
                lineNumbers: s.editorLineNumbers,
                showIndentGuides: s.editorShowIndentGuides, showWhitespace: s.editorShowWhitespace,
                highlightCurrentLine: s.editorHighlightCurrentLine,
                highlightBrackets: s.editorHighlightBrackets, codeFolding: s.editorCodeFolding,
                showMinimap: s.editorShowMinimap,
                stickyScroll: s.editorStickyScroll,
                ensureTrailingNewline: s.editorEnsureTrailingNewline,
                colorScheme: s.colorScheme, tokenOverrides: s.tokenOverrides,
                autoComplete: s.autoComplete, autoCompleteDelayMs: s.autoCompleteDelayMs,
                autoCompleteMinChars: s.autoCompleteMinChars,
                lspEnabled: s.lspEnabled, lspPath: s.lspPath, lspTimeoutMs: s.lspTimeoutMs,
                nimPath: s.nimPath, styleCheck: s.styleCheck, checkOnSave: s.checkOnSave,
                formatter: s.formatter, formatOnSave: s.formatOnSave, showNotices: s.showNotices,
                recordTerminalHistory: s.recordTerminalHistory,
                recordClipboardHistory: s.recordClipboardHistory,
                clipboardMaxBytes: s.clipboardMaxBytes,
                recoveryEnabled: s.recoveryEnabled, historyEnabled: s.historyEnabled,
                historyMaxVersions: s.historyMaxVersions, historyMaxDays: s.historyMaxDays,
                historyMaxMB: s.historyMaxMB)
  when not defined(nimradNoAi): result.aiEnabled = s.aiEnabled

proc editorOptions*(ide: IdeForm, initialPage = 0): bool {.discardable.} =
  ## Tools > Options: the dialog gives the new values, which are kept in the
  ## settings and applied at once to every editor (font, display, syntax
  ## colors); a changed language server setting restarts (or stops) it.
  ide.optionsInitialPage = initialPage
  defer: ide.optionsInitialPage = 0
  var o = ide.currentEditorOptions()
  if ide.askEditorOptions == nil or not ide.askEditorOptions(o): return false
  let before = ide.settings
  var s = ide.settings
  s.editorFontFamily = o.fontFamily.strip
  s.editorFontSize = clamp(o.fontSize, 6, 40)
  s.editorTabWidth = clamp(o.tabWidth, 1, 16)
  s.editorInsertSpaces = o.insertSpaces
  s.editorLineNumbers = o.lineNumbers
  s.editorShowIndentGuides = o.showIndentGuides
  s.editorShowWhitespace = o.showWhitespace
  s.editorHighlightCurrentLine = o.highlightCurrentLine
  s.editorHighlightBrackets = o.highlightBrackets
  s.editorCodeFolding = o.codeFolding
  s.editorShowMinimap = o.showMinimap
  s.editorStickyScroll = o.stickyScroll
  s.editorEnsureTrailingNewline = o.ensureTrailingNewline
  s.colorScheme = normalizeColorScheme(o.colorScheme)
  s.tokenOverrides = cleanTokenOverrides(o.tokenOverrides)
  s.autoComplete = o.autoComplete
  s.autoCompleteDelayMs = clamp(o.autoCompleteDelayMs, MinAutoCompleteDelayMs, MaxAutoCompleteDelayMs)
  s.autoCompleteMinChars = clamp(o.autoCompleteMinChars, MinAutoCompleteMinChars, MaxAutoCompleteMinChars)
  s.lspEnabled = o.lspEnabled
  s.lspPath = o.lspPath.strip
  s.lspTimeoutMs = clamp(o.lspTimeoutMs, MinLspTimeoutMs, MaxLspTimeoutMs)
  s.nimPath = if o.nimPath.strip.len > 0: o.nimPath.strip else: "nim"
  s.styleCheck = o.styleCheck
  s.checkOnSave = o.checkOnSave
  s.formatter = normalizeFormatter(o.formatter)
  s.formatOnSave = o.formatOnSave
  s.showNotices = o.showNotices
  when not defined(nimradNoAi): s.aiEnabled = o.aiEnabled
  s.recordTerminalHistory = o.recordTerminalHistory
  s.recordClipboardHistory = o.recordClipboardHistory
  s.clipboardMaxBytes = clamp(o.clipboardMaxBytes, MinClipboardMaxBytes, MaxClipboardMaxBytes)
  s.recoveryEnabled = o.recoveryEnabled
  s.historyEnabled = o.historyEnabled
  s.historyMaxVersions = clamp(o.historyMaxVersions, MinHistoryMaxVersions, MaxHistoryMaxVersions)
  s.historyMaxDays = clamp(o.historyMaxDays, MinHistoryMaxDays, MaxHistoryMaxDays)
  s.historyMaxMB = clamp(o.historyMaxMB, MinHistoryMaxMB, MaxHistoryMaxMB)
  ide.settings = s
  ide.applyPrivacy()
  ide.applyEditorFont()
  ide.saveSettings()
  if before.lspEnabled != s.lspEnabled or before.lspPath != s.lspPath or
     before.lspTimeoutMs != s.lspTimeoutMs:
    if not s.lspEnabled: ide.stopProjectLsp()
    elif ide.project != nil: ide.startProjectLsp()
  ide.actionsDirty = true
  true

const
  ProjectOptionsExampleDefines* = ["level=2", "useFoo"]
    ## the defines the hint shows: ordinary ones, never a build-mode define
    ## (`release`, `danger`, `debug` belong to a build profile and are refused here)
  ProjectOptionsHint* = "Flags go to `nim c`, e.g.  --threads:on.  Defines are -d: names, e.g.  " &
    "level=2  useFoo.  Release and debug settings belong to a build profile."

proc showProjectOptions*(ide: IdeForm) =
  ## Project > Options: output folder, compiler flags, conditional defines,
  ## application title and version.
  if ide.project == nil: return
  if ide.project.isFolder():
    ide.fail "Project Options is not available for folder workspaces."
    return
  let o = ide.currentOptions
  let d = newForm(nil, 520, 420)
  d.caption = "Project Options"
  d.borderStyle = bsSingle
  d.position = poScreenCenter
  let outDir = newEdit(d, o.outputDir, 160, 20, 340)
  newLabel(d, "Output folder:", 20, 24, 130).focusControl = outDir
  let flags = newEdit(d, o.flags, 160, 62, 340)
  newLabel(d, "Compiler flags:", 20, 66, 130).focusControl = flags
  let defs = newEdit(d, o.defines, 160, 104, 340)
  newLabel(d, "Conditional defines:", 20, 108, 130).focusControl = defs
  let hint = newLabel(d, ProjectOptionsHint, 20, 142, 480)
  hint.muted = true
  let title = newEdit(d, o.title, 160, 182, 340)
  newLabel(d, "Application title:", 20, 186, 130).focusControl = title
  let version = newEdit(d, o.version, 160, 224, 340)
  newLabel(d, "Version:", 20, 228, 130).focusControl = version
  let autoImp = newCheckBox(d, "Add missing nimvcl imports automatically", o.autoImports, 20, 270, 480)
  let impAll = newCheckBox(d, "Import all of nimvcl (units import `nimvcl`; builds are slower)", o.importAll, 20, 302, 480)
  let ok = newButton(d, "OK", 324, 366, 84, 32)
  ok.modalResult = mrOk
  ok.isDefault = true
  let cancel = newButton(d, "Cancel", 416, 366, 84, 32)
  cancel.modalResult = mrCancel
  cancel.isCancel = true
  withModal(d):
    if dlgResult == mrOk:
      ide.applyOptions ProjectOptions(outputDir: outDir.text, flags: flags.text,
                                      defines: defs.text, title: title.text, version: version.text,
                                      autoImports: autoImp.checked, importAll: impAll.checked)

proc showHealthCheck*(ide: IdeForm) =
  ## Tools > Project Health Check: resolves plain UI-thread inputs, opens the
  ## dialog immediately with `"Checking..."` rows, gathers probes off the UI
  ## thread, and opens the matching Settings tab if requested.
  let projNimvcl = if ide.project != nil: ide.project.nimvclPath.strip else: ""
  let projNimvclResolved =
    if ide.project != nil and projNimvcl.len > 0: ide.project.resolve(projNimvcl)
    else: ""
  let input = HealthInput(
    appVersion: AppVersion,
    nimPath: ide.settings.nimPath,
    formatter: ide.settings.formatter,
    lspEnabled: ide.settings.lspEnabled,
    lspPath: ide.settings.lspPath,
    projectDir: (if ide.project != nil: ide.project.dir else: ""),
    projectNimvclPath: projNimvcl,
    projectNimvclResolved: projNimvclResolved,
    envNimvclSrc: getEnv("NIMVCL_SRC"))
  let target = showHealthCheckAsync(ide, input, ide.ideIcons)
  case target
  of hstNone: discard
  of hstToolchain: discard ide.editorOptions(OptionsPageToolchain)
  of hstLsp: discard ide.editorOptions(OptionsPageLsp)

template withDesigner(ide: IdeForm, d, body: untyped) =
  ## Runs `body` with `d` the designer of the active editor, when that is a form.
  let ed = ide.activeEditor
  if ed != nil and ed.isForm and ed.hasDesigner:
    let d = ed.designer
    body

proc connectBookmark(ide: IdeForm, slot: int) =
  # a proc of its own: a closure made in the loop would see the last slot
  ide.acts[ActId(ord(aToggleBookmark0) + slot)].onExecute = proc(x: Action) =
    ide.toggleBookmark(slot)
  ide.acts[ActId(ord(aGotoBookmark0) + slot)].onExecute = proc(x: Action) =
    ide.gotoBookmark(slot)

proc connectClipPaste(ide: IdeForm, row: int) =
  ide.acts[ActId(ord(aPasteClip1) + row)].onExecute = proc(x: Action) =
    # only while the window is shown: a row nobody can see is not one to pick
    if ide.pnlClipboard.state != dpHidden: ide.clipboard.pasteRow(row)

proc cyclePanel(ide: IdeForm, step: int) =
  ## Visit visible workspace panels without changing docking or tab selection.
  var panels = @[ide.pnlEditors, ide.pnlTree, ide.pnlInspector, ide.pnlProject,
                ide.pnlPalette, ide.pnlMessages, ide.pnlTerminal, ide.pnlTodo,
                ide.pnlGitChanges, ide.pnlExplorer, ide.pnlClipboard]
  when not defined(nimradNoAi):
    if ide.pnlChat != nil: panels.add(ide.pnlChat)
  let current = ide.activeControl
  var start = if step > 0: panels.high else: 0
  for i, panel in panels:
    if current != nil and panel.isAncestorOf(current):
      start = i
      break
  for offset in 1..panels.len:
    let panel = panels[(start + step * offset + panels.len) mod panels.len]
    if panel.state != dpDocked or not panel.isVisible or not panel.isEnabled: continue
    var target: Control = nil
    if panel == ide.pnlEditors:
      let ed = ide.activeEditor
      if ed == nil: continue
      if ed.markdownPreviewVisible: target = ed.markdownFocusTarget()
      elif ed.designerVisible and not ed.splitView: target = ed.designerView
      else: target = ed.activeCode
    elif panel == ide.pnlTree: target = ide.objTree
    elif panel == ide.pnlInspector: target = ide.inspector
    elif panel == ide.pnlProject: target = ide.projectTree.tree
    elif panel == ide.pnlPalette: target = ide.palette.filter
    elif panel == ide.pnlTerminal: target = ide.terminal.inputControl
    elif panel == ide.pnlTodo: target = ide.todo.list
    elif panel == ide.pnlGitChanges: target = ide.gitChanges.tree
    elif panel == ide.pnlExplorer: target = ide.explorer.tree
    elif panel == ide.pnlClipboard: target = ide.clipboard.list
    else:
      let m = ide.messages
      case m.root.activePageIndex
      of 1: target = m.output
      of SearchPage: target = m.searchList
      of TestsPage: target = m.tests.tree
      else: target = m.list
    when not defined(nimradNoAi):
      if panel == ide.pnlChat: target = ide.chat.composer
    if target == nil or not target.focusTarget.canTakeFocus(): continue
    target.setFocus()
    if ide.activeControl == nil or not panel.isAncestorOf(ide.activeControl): continue
    panel.activate()
    ide.say "Focus: " & panel.caption
    return

proc toggleTerminalKeys(ide: IdeForm) =
  let all = ide.settings.terminalKeys != "program"
  ide.settings.terminalKeys = if all: "program" else: "shared"
  ide.terminal.setAllKeys(all)
  ide.saveSettings()
  ide.actionsDirty = true
  if not all: ide.say "IDE shortcuts work in the Terminal again"
  else:
    let out1 = ide.acts[aNextPanel].shortcutLabel
    ide.say "All keys go to the program" & (if out1.len > 0: "; " & out1 & " leaves the terminal" else: "")

proc sendNextKey(ide: IdeForm) =
  when defined(posix):
    if not ide.terminal.isRunning: return
    ide.pnlTerminal.show()
    ide.pnlTerminal.activate()
    ide.terminal.output.setFocus()
    ide.terminal.output.quoteNextKey()
    ide.say "Next key goes to the program"

proc connectActions*(ide: IdeForm) =
  let a = ide.acts
  template on(id: ActId, body: untyped) =
    a[id].onExecute = proc(x: Action) =
      body
  on aNewApp: discard ide.newApplication()
  on aNewForm: discard ide.newForm()
  on aNewFrame: discard ide.newFrameUnit()
  on aNewDataModule: discard ide.newDataModuleUnit()
  on aNewInheritedForm: discard ide.newInheritedForm()
  on aOpenProject:
    let f = ide.pickFile("Open", @[("Nim projects and source files", "nimproj;nimble;nim;nims"),
                                   ("NimRAD projects", "nimproj")])
    if f.len > 0: discard ide.openWorkspace(f)
  on aOpenFolder:
    if ide.pickFolder != nil:
      let d = ide.pickFolder("Open Folder (choose the top folder of the project)")
      if d.len > 0: discard ide.openFolder(d)
  on aSave: ide.saveActive()
  on aSaveAs: discard ide.saveAs()
  on aSaveProjectAs: discard ide.saveProjectAs()
  on aSaveAll: ide.saveAll()
  on aRevealFile: discard ide.revealActiveFile()
  on aCompareSaved: ide.compareSaved(ide.activeEditor)
  on aCompareHead: ide.compareHead(ide.activeEditor)
  on aLocalHistory: ide.showLocalHistory()
  on aUndoBranches: ide.showUndoBranches()
  on aClose:
    let ed = ide.activeEditor
    if ed != nil: discard ide.closeEditor(ed)
  on aExit: ide.close()
  on aUndo: ide.editUndo()
  on aRedo: ide.editRedo()
  on aCut: ide.editCut()
  on aCopy: ide.editCopy()
  on aPaste: ide.editPaste()
  on aDelete: ide.editDelete()
  on aSelectAll: ide.editSelectAll()
  on aCodeComplete: ide.completeCode()
  on aCodeTemplate: ide.insertTemplate()
  on aParamHints: ide.parameterHints()
  on aRevertProp: ide.revertProperty()
  on aRevertComponent: ide.revertComponent()
  on aAlignDlg: ide.alignDialog()
  on aSizeDlg: ide.sizeDialog()
  on aTabOrder: ide.tabOrderDialog()
  on aTabOrderBadges: ide.toggleTabOrderBadges()
  on aLockControls:
    ide.setLockControls(not ide.settings.lockControls)
    ide.refreshActions()
  on aAnchorEditor: discard ide.anchorEditorDialog()
  on aFind: ide.findText(false)
  on aReplace: ide.findText(true)
  on aFindUnit: ide.findUnitImport()
  on aQuickFix: ide.quickFix()
  on aKeyboardHints: ide.showKeyboardHints()
  on aFindNext: ide.findNext()
  on aFindInFiles: ide.findInFilesCommand()
  on aReplaceInFiles: ide.replaceInFilesCommand()
  on aQuickOpen: discard ide.openQuickOpen()
  on aFileSymbols: discard ide.openQuickOpen("#")
  on aRecentFiles: discard ide.openRecentFiles()
  on aGotoLine: ide.gotoLineDialog()
  on aGotoDef: ide.gotoDefinition()
  on aFindUsages: ide.findUsages()
  on aRenameSymbol: ide.renameSymbol()
  on aIntroduceVar: ide.introduceVariable()
  on aExtractProc: ide.extractProc()
  on aNavBack: ide.navigateBack()
  on aNavForward: ide.navigateForward()
  on aViewProjectMgr: ide.toggleDockPanel(ide.pnlProject)
  on aViewInspector: ide.toggleDockPanel(ide.pnlInspector)
  on aViewTree: ide.toggleDockPanel(ide.pnlTree)
  on aViewMessages: ide.toggleDockPanel(ide.pnlMessages)
  on aViewTodo: ide.toggleTodo()
  on aViewGitChanges: ide.toggleGitChanges()
  on aViewTerminal:
    if ide.pnlTerminal.state == dpHidden:
      ide.pnlTerminal.show()
      ide.terminal.focusInput()
    else:
      ide.pnlTerminal.hide()
  on aViewTerminalHistory:
    if ide.pnlTerminal.state == dpHidden: ide.pnlTerminal.show()
    ide.terminal.toggleHistory()
  on aTerminalAllKeys: ide.toggleTerminalKeys()
  on aSendNextKey: ide.sendNextKey()
  on aViewClipboard: ide.toggleDockPanel(ide.pnlClipboard)
  on aViewExplorer: ide.toggleExplorer()
  on aViewPalette: ide.toggleDockPanel(ide.pnlPalette)
  on aNextPanel: ide.cyclePanel(1)
  on aPreviousPanel: ide.cyclePanel(-1)
  on aCodeLayout: ide.toggleCodeLayout()
  on aFocusSplit: ide.toggleFocusSplit()
  on aMaximizeEditor: ide.toggleMaximizeEditor()
  on aResetLayout: ide.resetLayout()
  on aToggleView: ide.toggleView()
  on aSplitView: discard ide.toggleSplitView()
  on aSwapSplitPanes: discard ide.swapSplitPanes()
  on aViewFormAsText: ide.toggleFormText()
  on aTheme:
    ide.setDark(not ide.isDark)
    ide.saveSettings()
  on aAddToProject:
    let f = ide.pickFile("Add to Project", @[("Nim units", "nim")])
    if f.len > 0: discard ide.addToProject(f)
  on aAddFont:
    let f = ide.pickFile("Add Font File", @[("Fonts", "ttf;otf")])
    if f.len > 0: discard ide.addFontFile(f)
  on aRemoveFont: discard ide.removeFont()
  on aRemoveFromProject:
    let ed = ide.activeEditor
    if ed != nil: discard ide.removeFromProject(ed.unitName)
  on aDeleteUnit: discard ide.deleteUnitToTrash()
  on aViewUnits: discard ide.viewUnits()
  on aViewForms: discard ide.viewUnits(formsOnly = true)
  on aViewSource: discard ide.openMain()
  on aConvertForms: discard ide.convertFormsToNif()
  on aProjectOptions: ide.showProjectOptions()
  on aFolderTrust: discard ide.changeTrust()
  on aBuildProfiles: discard ide.manageBuildProfiles()
  on aSwitchProfile: discard ide.switchBuildProfile()
  on aToggleProfileFav: discard ide.toggleActiveProfileFavourite()
  on aRunParameters: ide.showRunParameters()
  on aShowHints: ide.setShowHints(not ide.settings.showHints)
  on aNextMessage: discard ide.nextMessage()
  on aCompile: discard ide.compile()
  on aBuild: discard ide.build()
  on aSyntaxCheck: discard ide.syntaxCheck()
  on aFormatUnit: discard ide.formatActiveUnit()
  on aRun: discard ide.run()
  on aRerunLast: discard ide.rerunLast()
  on aReset: ide.programReset()
  on aRunTestFile: discard ide.runTestFile()
  on aRunAllTests: discard ide.runAllTests()
  on aRerunFailedTests: discard ide.rerunFailedTests()
  on aViewTests:
    ide.showPanel(ide.pnlMessages)
    ide.messages.showTests()
    ide.refreshTests()
  on aInsertFrame: discard ide.insertFrame()
  on aOpenSourceFrame: discard ide.openSourceFrame()
  on aDesignerPreview: ide.designerPreviewDialog()
  on aPointer:
    ide.palette.pick("")
  on aFindComponent:
    ide.showPanel(ide.pnlPalette)
    ide.palette.focusFilter()
  on aBringToFront:
    ide.withDesigner(d): d.bringToFront()
  on aSendToBack:
    ide.withDesigner(d): d.sendToBack()
  on aAlignLefts:
    ide.withDesigner(d): d.alignSelection(aeLefts)
  on aAlignTops:
    ide.withDesigner(d): d.alignSelection(aeTops)
  on aCenterH:
    ide.withDesigner(d): d.centerInParent(true, false)
  on aCenterV:
    ide.withDesigner(d): d.centerInParent(false, true)
  for i in 0 ..< BookmarkSlots: ide.connectBookmark i
  for i in 0 ..< 9: ide.connectClipPaste i
  on aCommandPalette: discard ide.openQuickOpen(">")
  on aEditorOptions: ide.editorOptions()
  on aHealthCheck: ide.showHealthCheck()
  on aClearTerminalHistory: ide.terminal.clearHistory()
  on aClearAllTerminalHistory:
    if ide.askClearAllHistory == nil or ide.askClearAllHistory():
      let r = ide.terminal.clearAllHistoryDetailed()
      var msg = "Cleared terminal history for " & $r.deletedProjects &
        (if r.deletedProjects == 1: " project" else: " projects")
      if r.deletedNoProject: msg.add " and the no-project history"
      if r.failed > 0:
        msg.add ". Could not clear all history (" & $r.failed & " failed). " & r.error
      elif r.deletedProjects == 0 and not r.deletedNoProject:
        msg = "No saved terminal history to clear"
      ide.say msg
  on aClearClipboardHistory: ide.clipboard.clearAll()
  on aKeybinds:
    showKeybindsDialog(ide)
    ide.messages.setFixShortcut(ide.acts[aQuickFix].shortcutLabel())
  on aAbout:
    messageDlg(AppName & " " & AppVersion & "\n\nA Delphi-style IDE for building windowed\n" &
               "applications with nimvcl.", mtInformation, {mbOK}, mbOK, "About")

proc addAct(m: MenuItem, a: Action): MenuItem {.discardable.} =
  result = m.addItem(a.caption)
  result.action = a

proc buildMenu*(ide: IdeForm) =
  let a = ide.acts
  let m = newMainMenu(ide)
  m.images = ide.ideIcons
  ide.menu = m
  let file = m.addItem("&File")
  file.addAct a[aNewApp]
  file.addAct a[aNewForm]
  file.addAct a[aNewFrame]
  file.addAct a[aNewDataModule]
  file.addAct a[aNewInheritedForm]
  file.addAct a[aOpenProject]
  file.addAct a[aOpenFolder]
  ide.recentMenu = file.addItem("&Reopen")
  file.addSeparator()
  file.addAct a[aSave]
  file.addAct a[aSaveAs]
  file.addAct a[aSaveProjectAs]
  file.addAct a[aSaveAll]
  file.addSeparator()
  file.addAct a[aCompareSaved]
  file.addAct a[aCompareHead]
  file.addAct a[aLocalHistory]
  file.addAct a[aRevealFile]
  file.addAct a[aClose]
  file.addSeparator()
  file.addAct a[aExit]
  let edit = m.addItem("&Edit")
  for id in [aUndo, aRedo, aUndoBranches]: edit.addAct a[id]
  edit.addSeparator()
  for id in [aCut, aCopy, aPaste, aDelete]: edit.addAct a[id]
  edit.addSeparator()
  edit.addAct a[aSelectAll]
  edit.addSeparator()
  for id in [aCodeComplete, aCodeTemplate, aParamHints]: edit.addAct a[id]
  edit.addAct a[aFormatUnit]
  edit.addAct a[aRenameSymbol]
  edit.addAct a[aIntroduceVar]
  edit.addAct a[aExtractProc]
  edit.addSeparator()
  edit.addAct a[aRevertProp]
  edit.addAct a[aRevertComponent]
  edit.addSeparator()
  for id in [aAlignDlg, aSizeDlg, aTabOrder, aTabOrderBadges, aLockControls, aAnchorEditor]:
    edit.addAct a[id]
  let search = m.addItem("&Search")
  for id in [aFind, aReplace, aFindNext, aFindInFiles, aReplaceInFiles]: search.addAct a[id]
  search.addSeparator()
  search.addAct a[aQuickOpen]
  search.addAct a[aFileSymbols]
  search.addAct a[aRecentFiles]
  search.addAct a[aGotoLine]
  search.addAct a[aGotoDef]
  search.addAct a[aFindUsages]
  search.addSeparator()
  search.addAct a[aNavBack]
  search.addAct a[aNavForward]
  search.addSeparator()
  search.addAct a[aFindUnit]
  search.addAct a[aQuickFix]
  search.addAct a[aKeyboardHints]
  search.addSeparator()
  let toggles = search.addItem("&Toggle Bookmarks")
  let gotos = search.addItem("Go to &Bookmark")
  for i in 0 ..< BookmarkSlots:
    toggles.addAct a[ActId(ord(aToggleBookmark0) + i)]
    gotos.addAct a[ActId(ord(aGotoBookmark0) + i)]
  let view = m.addItem("&View")
  when not defined(nimradNoAi): ide.viewMenu = view
  for id in [aViewProjectMgr, aViewInspector, aViewTree, aViewMessages, aViewTodo, aViewGitChanges, aViewTerminal, aViewTerminalHistory, aViewClipboard, aViewExplorer, aViewPalette]: view.addAct a[id]
  view.addAct a[aNextPanel]
  view.addAct a[aPreviousPanel]
  view.addAct a[aCodeLayout]
  view.addAct a[aMaximizeEditor]
  view.addSeparator()
  view.addAct a[aToggleView]
  view.addAct a[aSplitView]
  view.addAct a[aFocusSplit]
  view.addAct a[aSwapSplitPanes]
  view.addAct a[aViewFormAsText]
  view.addSeparator()
  view.addAct a[aViewUnits]
  view.addAct a[aViewForms]
  view.addAct a[aFindComponent]
  view.addSeparator()
  view.addAct a[aTheme]
  view.addAct a[aResetLayout]
  let proj = m.addItem("&Project")
  for id in [aAddToProject, aAddFont, aRemoveFont, aRemoveFromProject, aDeleteUnit, aViewSource,
             aConvertForms]: proj.addAct a[id]
  proj.addSeparator()
  proj.addAct a[aProjectOptions]
  proj.addAct a[aBuildProfiles]
  proj.addAct a[aFolderTrust]
  proj.addSeparator()
  proj.addAct a[aBuild]
  proj.addAct a[aSyntaxCheck]
  let run = m.addItem("&Run")
  for id in [aCompile, aRun, aRerunLast, aReset]: run.addAct a[id]
  run.addSeparator()
  for id in [aRunTestFile, aRunAllTests, aRerunFailedTests, aViewTests]: run.addAct a[id]
  run.addSeparator()
  ide.profileMenu = run.addItem("Build &Profile")
  run.addAct a[aRunParameters]
  run.addSeparator()
  for id in [aNextMessage, aShowHints]: run.addAct a[id]
  let comp = m.addItem("&Component")
  comp.addAct a[aPointer]
  comp.addAct a[aInsertFrame]
  comp.addAct a[aDesignerPreview]
  comp.addSeparator()
  for id in [aBringToFront, aSendToBack]: comp.addAct a[id]
  comp.addSeparator()
  for id in [aAlignLefts, aAlignTops, aCenterH, aCenterV]: comp.addAct a[id]
  let tools = m.addItem("&Tools")
  tools.addAct a[aCommandPalette]
  tools.addSeparator()
  tools.addAct a[aEditorOptions]
  tools.addAct a[aHealthCheck]
  tools.addSeparator()
  for id in [aClearTerminalHistory, aClearAllTerminalHistory, aClearClipboardHistory]: tools.addAct a[id]
  let help = m.addItem("&Help")
  help.addAct a[aKeybinds]
  help.addSeparator()
  help.addAct a[aAbout]
  ide.rebuildRecentMenu()
  ide.refreshBuildProfiles()
  # Form Designer right-click context menu (attached to each form's `fBody`)
  let dm = newPopupMenu(ide)
  dm.images = ide.ideIcons
  for id in [aCut, aCopy, aPaste, aDelete]: dm.items.addAct a[id]
  dm.addSeparator()
  for id in [aBringToFront, aSendToBack]: dm.items.addAct a[id]
  dm.addSeparator()
  for id in [aAlignDlg, aSizeDlg, aTabOrder, aTabOrderBadges, aLockControls, aAnchorEditor,
             aDesignerPreview]: dm.items.addAct a[id]
  dm.addSeparator()
  dm.items.addAct a[aRevertComponent]
  dm.items.addAct a[aInsertFrame]
  dm.items.addAct a[aOpenSourceFrame]
  dm.addSeparator()
  dm.items.addAct a[aToggleView]
  dm.items.addAct a[aViewFormAsText]
  dm.addSeparator()
  let frameMenu = dm.addItem("Insert frame copy")
  let actionMenu = dm.addItem("Add button from action")
  proc frameClick(dest, source: UnitEditor, frame: Frame): MenuItemEvent =
    result = proc(s: MenuItem) =
      if dest == ide.activeEditor and not dest.insertFrameCopy(source, frame):
        ide.say "Select a container that can hold a frame."
  proc addButton(ed: UnitEditor, bar: ToolBar, action: Action): MenuItemEvent =
    result = proc(s: MenuItem) =
      if ed != ide.activeEditor: return
      let button = newToolButton()
      if ed.designer.insertNew(bar, button, "ToolButton"):
        button.action = action
        ed.selectComponent(button)
      else: button.free()
  dm.onPopup = proc(pm: PopupMenu) =
    ide.refreshActions()
    frameMenu.clear()
    actionMenu.clear()
    let ed = ide.activeEditor
    if ed != nil and ed.hasDesigner:
      for src in ide.editors:
        if not src.hasDesigner or src.project != ed.project: continue
        for (item, depth) in src.componentTree:
          if item of Frame and not ed.isDataModule:
            if src == ed and depth == 0: continue
            discard frameMenu.addItem(src.unitName & "." & item.name, frameClick(ed, src, Frame(item)))
          elif src == ed and item of Action and ed.designer.primary of ToolBar:
            discard actionMenu.addItem(item.name, addButton(ed, ToolBar(ed.designer.primary), Action(item)))
    frameMenu.visible = frameMenu.count > 0
    actionMenu.visible = actionMenu.count > 0
  ide.designerMenu = dm
  # Code Editor right-click context menu
  let cm = newPopupMenu(ide)
  cm.images = ide.ideIcons
  for id in [aGotoDef, aFindUsages, aRenameSymbol, aQuickFix]: cm.items.addAct a[id]
  cm.addSeparator()
  for id in [aIntroduceVar, aExtractProc]: cm.items.addAct a[id]
  cm.addSeparator()
  for id in [aCut, aCopy, aPaste, aSelectAll]: cm.items.addAct a[id]
  cm.addSeparator()
  cm.items.addAct a[aFormatUnit]  # no comment/breakpoint actions exist yet
  cm.onPopup = proc(pm: PopupMenu) =
    ide.refreshActions()
  ide.codeMenu = cm

proc buildToolbars*(ide: IdeForm, parent: Container): ToolBar {.discardable.} =
  ## The main toolbar, one full-width row: File | Edit | Search & Check |
  ## Build & Run | the `Design | Code` switch | Theme and Options.
  ## Everything else is in the menus (and their shortcuts); the Tool Palette is
  ## a dock panel of its own.
  let a = ide.acts
  let bar = newToolBar(parent)
  bar.images = ide.ideIcons
  bar.padding = spacing(6, 3, 6, 3)
  proc divider() =
    newToolButton(bar, kind = tbsDivider).margins = spacing(3, 0, 3, 0)
  proc button(id: ActId, caption = false) =
    let b = newToolButton(bar, "", tbsButton)
    b.action = a[id]
    b.showCaption = caption
  for id in [aOpenProject, aSave, aSaveAll, aNewForm]: button(id)
  divider()
  for id in [aUndo, aRedo]: button(id)
  divider()
  for id in [aFind, aFindInFiles, aSyntaxCheck, aFormatUnit]: button(id)
  divider()
  let profCombo = newComboBox(bar, csDropDownList, 0, 0, 132, 26)
  profCombo.align = alCustom
  profCombo.margins = spacing(2, 0, 4, 0)
  profCombo.hint = "Active build and run profile (* = favourite)"
  profCombo.enabled = false
  profCombo.onChange = proc(s: Control) =
    if ide.profileComboSyncing: return
    let idx = profCombo.itemIndex
    if idx in 0 ..< ide.profileComboIds.len:
      discard ide.selectBuildProfile(ide.profileComboIds[idx])
  ide.profileCombo = profCombo
  let targetLbl = newLabel(bar, "", 0, 0, 152, 24)
  targetLbl.align = alCustom
  targetLbl.margins = spacing(2, 0, 6, 0)
  targetLbl.muted = true
  targetLbl.cursor = crHand
  targetLbl.onClick = proc(s: Control) =
    if ide.project != nil and not ide.busy:
      discard ide.manageBuildProfiles()
  ide.profileTargetLabel = targetLbl
  button(aCompile, caption = true)
  button(aRun, caption = true)
  button(aRerunLast)
  button(aReset)
  ide.refreshBuildProfiles()
  divider()
  let sw = newSegmentedControl(bar, @["Design", "Split", "Code"], itemIndex = 2)
  sw.align = alCustom
  sw.margins = spacing(3, 0, 0, 0)
  sw.hint = "Switch between Form Designer, Split View (Ctrl+\\), and Code Editor (F12)"
  let ps = sw.preferredSize
  sw.setBounds(0, 0, ps.w, ps.h)
  sw.enabled = false               # until a form unit is active (`syncViewSwitch`)
  sw.onChange = proc(s: Control) =
    if ide.viewSwitchSyncing: return
    let ed = ide.activeEditor
    case sw.itemIndex
    of 0:
      if ed != nil and ed.isForm:
        dismissPopups()
        ed.showDesigner()
        ide.syncDesignerChrome()
        ide.updateBreadcrumbs()
        ide.sync()
        ide.actionsDirty = true
    of 1:
      if ed != nil and ed.isForm and ed.hasDesigner:
        dismissPopups()
        discard ed.showSplitView()
        ide.syncDesignerChrome()
        ide.updateBreadcrumbs()
        ide.sync()
        ide.actionsDirty = true
    of 2:
      if ed != nil and ed.isForm:
        dismissPopups()
        ed.showCode()
        ide.syncDesignerChrome()
        ide.updateBreadcrumbs()
        ide.sync()
        ide.actionsDirty = true
    else: discard
    ide.syncViewSwitch()           # back to the actual view when nothing changed
  ide.viewSwitch = sw
  divider()
  for id in [aTheme, aEditorOptions]: button(id)
  bar.onResize = proc(sender: Control) = ide.fitProfileTarget()
  ide.fitProfileTarget()
  bar

proc reorderTreeSelection*(ide: IdeForm, delta: int): bool {.discardable.} =
  ## Moves the control selected in the Object TreeView earlier (`delta < 0`) or
  ## later (`delta > 0`) among its parent's siblings, marks the active form
  ## dirty, syncs the designer and tree selection, and announces the move in the
  ## status bar.
  let ed = ide.activeEditor
  if ed == nil or not ed.isForm or not ed.hasDesigner or
     ed.textViewVisible or ed.isExternal:
    return false
  let designRoot = ed.designedForm
  if designRoot == nil: return false
  var comp: Component = nil
  let node = ide.objTree.selected
  if node != nil and node.tag >= 0 and node.tag < ide.treeComps.len:
    comp = ide.treeComps[node.tag]
  elif ed.selection.len == 1:
    comp = ed.selection[0]
  if comp == nil or not (comp of Control) or comp of Form:
    return false
  let target = Control(comp)
  if target == Control(designRoot) or not designRoot.isAncestorOf(target):
    return false
  if target.parent != nil and enclosingLinkedFrame(Control(target.parent)) != nil:
    return false
  let planOpt = reorderControlSibling(target, delta)
  if planOpt.isNone:
    return false
  let plan = planOpt.get()
  let d = ed.designer
  d.refresh()
  if d.onModified != nil:
    d.onModified(d)
  if d.primary != target or d.selection.len != 1:
    ed.selectComponent(Component(target))
  ide.refreshTree()
  ide.treeDirty = false
  ide.updateTabs()
  ide.updateStatus()
  ide.actionsDirty = true
  let label = if target.name.len > 0: target.name else: classNameOfComp(Component(target))
  ide.say(describeSiblingMove(label, plan))
  true

proc connectTerminalKeys(ide: IdeForm) =
  ## The key mode of the Terminal and what stays with the IDE while it is on.
  ide.terminal.setAllKeys(ide.settings.terminalKeys == "program")
  ide.terminal.onRunningChanged = proc() = ide.actionsDirty = true
  when defined(posix):
    let view = ide.terminal.output
    view.popupMenu.addSeparator()
    view.popupMenu.items.addAct ide.acts[aTerminalAllKeys]
    view.popupMenu.items.addAct ide.acts[aSendNextKey]
    view.isIdeKey = proc(k: Key, shift: ShiftState): bool =
      result = false
      if ssSuper in shift: return false
      let sc = shortcut(normalizeKey(k), shift * {ssShift, ssCtrl, ssAlt})
      var kept = @[aTerminalAllKeys, aSendNextKey, aKeyboardHints]
      if view.allKeys: kept.add [aNextPanel, aPreviousPanel]   # the way out
      for id in kept:
        if ide.acts[id].hasShortcut(sc): return true
    view.onQuoteEnd = proc() =
      if ide.status.panels[ord spMessage].text == "Next key goes to the program": ide.say ""

proc buildDocking*(ide: IdeForm) =
  let site = newDockSite(ide)
  site.align = alClient
  ide.site = site
  proc mk(name, caption: string, content: Control, icon: int, closable = true): DockPanel =
    result = newDockPanel(site, name, caption, content, closable)
    result.images = ide.ideIcons
    result.imageIndex = icon

  ide.objTree = newWorkspaceTree()
  ide.objTree.images = ide.palIcons
  ide.objTree.readOnly = true
  ide.objTree.onChange = proc(sender: Control, node: TreeNode) =
    if ide.syncingTree or node == nil: return
    let ed = ide.activeEditor
    if ed != nil and node.tag >= 0 and node.tag < ide.treeComps.len:
      ed.selectComponent(ide.treeComps[node.tag])
  ide.objTree.onKeyDown = proc(sender: Control, key: var Key, shift: ShiftState) =
    if shift * {ssAlt, ssCtrl, ssShift, ssSuper} == {ssAlt} and
       (key == keyUp or key == keyDown):
      let delta = if key == keyUp: -1 else: 1
      discard ide.reorderTreeSelection(delta)
      key = Key(0)
  ide.inspector = newObjectInspector(nil)
  if ide.settings.inspectorNameWidth > 0:
    ide.inspector.splitX = float32(ide.settings.inspectorNameWidth)
  ide.inspector.onGetFontFamilies = proc(s: Control, t: Obj): seq[string] =
    if ide.project != nil: ide.project.fontFamilies else: @[]
  # the inspector's context menu: put an inherited property or component back
  let pm = newPopupMenu(ide)
  # the popup acts on the row that was right-clicked, not just the selected one
  var clickedProp = ""
  ide.inspector.onContextMenu = proc(s: Control, prop: string, p: PointF) =
    clickedProp = prop
  let revProp = pm.addItem(ide.acts[aRevertProp].caption,
                           proc(s: MenuItem) = ide.revertProperty(clickedProp))
  let revComp = pm.addItem(ide.acts[aRevertComponent].caption, proc(s: MenuItem) = ide.revertComponent())
  let follow = pm.addItem("Go to linked component")
  let usedBy = pm.addItem("Used by")
  proc jumpTo(ed: UnitEditor, target: Component): MenuItemEvent =
    result = proc(s: MenuItem) =
      if ed == ide.activeEditor: ed.selectComponent(target)
  pm.onPopup = proc(m: PopupMenu) =
    follow.visible = false
    follow.onClick = nil
    usedBy.clear()
    let ed = ide.activeEditor
    if ed != nil and ed.selection.len == 1:
      let selected = ed.selection[0]
      let ci = classOf(Obj(selected))
      let prop = if ci != nil: ci.findProp(clickedProp) else: nil
      if prop != nil and prop.kind == pkObject:
        let dest = prop.get(Obj(selected)).obj
        if dest != nil and dest of Component:
          follow.caption = "Go to " & Component(dest).name
          follow.onClick = jumpTo(ed, Component(dest))
          follow.visible = true
      for (client, _) in ed.componentTree:
        let info = classOf(Obj(client))
        if info == nil: continue
        for link in info.propsOf:
          if link.kind == pkObject and link.get(Obj(client)).obj == Obj(selected):
            discard usedBy.addItem(client.name & "." & link.name, jumpTo(ed, client))
    usedBy.visible = usedBy.count > 0
    revProp.enabled = ide.canRevertProperty(clickedProp)
    revComp.enabled = ide.canRevertComponent
  ide.inspector.popupMenu = pm
  ide.pages = newPageControl()
  ide.pages.closeButtons = true
  ide.pages.onTabClose = proc(s: Control, i: int, allow: var bool) =
    allow = false                  # the IDE closes the unit (asking to save first)
    if i >= 0 and i < ide.editors.len: discard ide.closeEditor(ide.editors[i])
  # Editor tabs context menu: acts on the tab that was right-clicked
  var clickedTab = -1
  var popupTarget: UnitEditor = nil
  ide.pages.onMouseDown = proc(s: Control, b: MouseButton, sh: ShiftState, x, y: float32) =
    if b == mbRight: clickedTab = ide.pages.tabAt(x, y)
  ide.pages.onMouseMove = proc(s: Control, sh: ShiftState, x, y: float32) =
    let i = ide.pages.tabAt(x, y)            # the caption is short: the tip has the whole path
    ide.pages.hint = if i in 0 ..< ide.editors.len: ide.editorFilePath(ide.editors[i]) else: ""
  ide.pages.onMouseLeave = proc(s: Control) = ide.pages.hint = ""
  let tabPm = newPopupMenu(ide)
  tabPm.images = ide.ideIcons
  let tabClose = tabPm.addItem("Close", proc(s: MenuItem) =
    if popupTarget != nil: discard ide.closeEditor(popupTarget))
  let tabOthers = tabPm.addItem("Close Others", proc(s: MenuItem) =
    if popupTarget != nil: ide.closeOtherEditors(popupTarget))
  let tabSaved = tabPm.addItem("Close Saved", proc(s: MenuItem) = ide.closeSavedEditors())
  let tabAll = tabPm.addItem("Close All", proc(s: MenuItem) = discard ide.closeAllEditors())
  tabPm.addSeparator()
  let tabSave = tabPm.addItem("Save", proc(s: MenuItem) =
    if popupTarget != nil and ide.trySave(popupTarget): ide.updateTabs())
  let tabCopyPath = tabPm.addItem("Copy File Path", proc(s: MenuItem) =
    let f = if popupTarget != nil: ide.editorFilePath(popupTarget) else: ""
    if f.len > 0: Application.clipboard = f)
  tabPm.items.addAct ide.acts[aCompareSaved]
  tabPm.items.addAct ide.acts[aCompareHead]
  let tabHistory = tabPm.addItem("Local History...", proc(s: MenuItem) =
    if popupTarget != nil: ide.showLocalHistory(popupTarget))
  tabPm.addSeparator()
  tabPm.items.addAct ide.acts[aToggleView]
  tabPm.items.addAct ide.acts[aSplitView]
  tabPm.items.addAct ide.acts[aSwapSplitPanes]
  tabPm.items.addAct ide.acts[aViewFormAsText]
  tabPm.onPopup = proc(m: PopupMenu) =
    let idx = clickedTab
    clickedTab = -1
    if idx >= 0 and idx < ide.editors.len:
      if ide.pages.activePageIndex != idx:
        ide.pages.activePageIndex = idx
      popupTarget = ide.editors[idx]
    else:
      popupTarget = ide.activeEditor
    ide.refreshActions()
    let t = popupTarget
    tabClose.enabled = t != nil
    tabOthers.enabled = t != nil and ide.editors.len > 1
    tabSaved.enabled = ide.editors.len > 0
    tabAll.enabled = ide.editors.len > 0
    tabSave.enabled = t != nil and t.modified
    tabCopyPath.enabled = t != nil and ide.editorFilePath(t).len > 0
    tabHistory.enabled = t != nil and not t.isExternal and ide.project != nil
  ide.pages.popupMenu = tabPm
  # Object TreeView context menu
  let treePm = newPopupMenu(ide)
  treePm.images = ide.ideIcons
  proc treeDefaultTarget(): Control =
    let ed = ide.activeEditor
    if ed != nil and ed.isForm and ed.hasDesigner and
       ed.designer.onDoubleClick != nil: ed.designer.primary
    else: nil
  let treeDefEvent = treePm.addItem("View Default Event", proc(s: MenuItem) =
    let c = treeDefaultTarget()
    if c != nil:
      let d = ide.activeEditor.designer
      d.onDoubleClick(d, c))
  treePm.addSeparator()
  for id in [aCut, aCopy, aPaste, aDelete]: treePm.items.addAct ide.acts[id]
  treePm.addSeparator()
  for id in [aBringToFront, aSendToBack]: treePm.items.addAct ide.acts[id]
  treePm.addSeparator()
  treePm.items.addAct ide.acts[aRevertComponent]
  treePm.items.addAct ide.acts[aOpenSourceFrame]
  treePm.onPopup = proc(m: PopupMenu) =
    ide.refreshActions()
    treeDefEvent.enabled = treeDefaultTarget() != nil
  ide.objTree.popupMenu = treePm
  ide.pages.onChange = proc(sender: Control) =
    inc ide.compareGeneration
    if ide.bound != nil and ide.bound != ide.activeEditor:
      # record the editor we just left for Navigate Back (Alt+Left)
      let prev = ide.bound
      if not ide.navSuppress and prev.codeShown:
        let f = ide.editorFilePath(prev)
        if f.len > 0:
          let p = prev.code.caretPos
          ide.navHistory.record(NavLocation(file: f, line: p.line, col: p.col))
    ide.bindActive()
    ide.sync()
  ide.projectTree = newProjectTree(nil, ide.ideIcons)
  ide.projectTree.onOpenUnit = proc(name: string) = discard ide.openUnit(name)
  ide.projectTree.onOpenFile = proc(relPath: string) =
    if ide.project != nil and ide.project.isFolder():
      discard ide.openWorkspaceFile(ide.project.resolve(relPath))
  ide.projectTree.onOpenMain = proc() = discard ide.openMain()
  ide.projectTree.tree.onChange = proc(sender: Control, node: TreeNode) =
    ide.actionsDirty = true
  let projPm = newPopupMenu(ide)
  projPm.images = ide.ideIcons
  proc projSelPath(): string =
    ## The selected file/directory (folder project) or unit `.nim`/main file.
    if ide.project == nil: return ""
    if ide.project.isFolder():
      let rel = ide.projectTree.selectedPath()
      if rel.len > 0:
        let full = resolveContainedPath(ide.project.rootDir, rel)
        if full.len > 0: return full
      return ide.project.rootDir
    let sel = ide.projectTree.selectedUnit
    let i = if sel.len > 0: ide.project.findUnit(sel) else: -1
    if i >= 0: ide.project.nimPathOf(ide.project.units[i]) else: ide.project.mainPath
  let projOpen = projPm.addItem("Open", proc(s: MenuItem) =
    if ide.project != nil and ide.project.isFolder():
      let nodeOpt = ide.projectTree.selectedNode()
      if nodeOpt.isSome and nodeOpt.get().kind == pnFile:
        discard ide.openWorkspaceFile(ide.project.resolve(nodeOpt.get().relativePath))
    else:
      let sel = ide.projectTree.selectedUnit
      if sel.len > 0: discard ide.openUnit(sel) else: discard ide.openMain())
  let projSepManifest1 = projPm.addSeparator()
  let projNewForm = projPm.items.addAct ide.acts[aNewForm]
  let projNewFrame = projPm.items.addAct ide.acts[aNewFrame]
  let projNewDm = projPm.items.addAct ide.acts[aNewDataModule]
  let projAddUnit = projPm.items.addAct ide.acts[aAddToProject]
  let projNewFile = projPm.addItem("New File...", proc(s: MenuItem) = discard ide.newFolderFile())
  let projNewDir = projPm.addItem("New Folder...", proc(s: MenuItem) = discard ide.newFolderDir())
  proc onFolderNode(): bool =
    let node = ide.projectTree.selectedNode()
    node.isSome and node.get().kind == pnDirectory
  let projRename = projPm.addItem("Rename...", proc(s: MenuItem) =
    if onFolderNode(): discard ide.renameFolderDir() else: discard ide.renameFolderFile())
  let projDeleteFile = projPm.addItem("Delete...", proc(s: MenuItem) =
    if onFolderNode(): discard ide.deleteFolderDir() else: discard ide.deleteFolderFile())
  let projSepMain = projPm.addSeparator()
  let projSetMain = projPm.addItem("Set as Main File", proc(s: MenuItem) = discard ide.setFolderMainFileCmd())
  let projClearMain = projPm.addItem("Clear Main File", proc(s: MenuItem) = discard ide.clearFolderMainFile())
  let projSepCommon = projPm.addSeparator()
  let projRefresh = projPm.addItem("Refresh", proc(s: MenuItem) = discard ide.refreshFolderWorkspace())
  let projCopyPath = projPm.addItem("Copy Path", proc(s: MenuItem) =
    let f = projSelPath()
    if f.len > 0: Application.clipboard = f)
  let projReveal = projPm.addItem(ide.acts[aRevealFile].caption,
                                  proc(s: MenuItem) = discard ide.revealProjectSelection())
  let projTrash = projPm.addItem(ide.acts[aDeleteUnit].caption,
                                 proc(s: MenuItem) = discard ide.deleteUnitToTrash(ide.projectTree.selectedUnit))
  projPm.onPopup = proc(m: PopupMenu) =
    ide.refreshActions()
    let isFolder = ide.project != nil and ide.project.isFolder()
    for item in [projSepManifest1, projNewForm, projNewFrame, projNewDm, projAddUnit, projTrash]:
      item.visible = not isFolder
    for item in [projNewFile, projNewDir, projRename, projDeleteFile, projSepMain, projSetMain, projClearMain, projRefresh]:
      item.visible = isFolder
    projSepCommon.visible = true
    if isFolder:
      let nodeOpt = ide.projectTree.selectedNode()
      let isFile = nodeOpt.isSome and nodeOpt.get().kind == pnFile
      let rel = if isFile: nodeOpt.get().relativePath else: ""
      let full = if isFile: resolveContainedPath(ide.project.rootDir, rel) else: ""
      let hasUserMain = ide.settings.folderStateOf(ide.project.projectKeyPath()).mainFile.len > 0
      projOpen.enabled = isFile
      projNewFile.enabled = not ide.busy
      projNewDir.enabled = not ide.busy
      projRename.enabled = (isFile or onFolderNode()) and not ide.busy
      projDeleteFile.enabled = (isFile or onFolderNode()) and not ide.busy
      projSetMain.enabled = isFile and not ide.busy and full.len > 0 and isNimFilePath(full) and fileExists(full)
      projClearMain.enabled = not ide.busy and hasUserMain
      projRefresh.enabled = not ide.busy
      projCopyPath.enabled = projSelPath().len > 0
      projReveal.enabled = true
    else:
      projOpen.enabled = ide.project != nil
      projCopyPath.enabled = projSelPath().len > 0
      projReveal.enabled = ide.project != nil
      let sel = ide.projectTree.selectedUnit
      projTrash.enabled = ide.project != nil and not ide.busy and sel.len > 0 and
                          ide.canRemoveUnit(sel)
  ide.projectTree.tree.popupMenu = projPm
  ide.messages = newMessagesPanel(nil, ide.ideIcons)
  ide.messages.setFixShortcut(ide.acts[aQuickFix].shortcutLabel())
  ide.messages.onJump = proc(file: string, line, col: int) = discard ide.jumpTo(file, line, col)
  ide.setupTests()
  ide.messages.showHints = ide.settings.showHints
  ide.messages.fixProvider = proc(m: Message): seq[QuickFix] = ide.fixesOfMessage(m)
  when not defined(nimradNoAi):
    ide.cancelVerification = proc() =
      if ide.verifyingBuild or (ide.testActive and ide.testAllowed != nil):
        ide.programReset()
    ide.verifyTask = proc(tests: bool, valid: proc(): bool): bool =
      result = if tests: ide.runAllTests(valid) else: ide.build(valid)
  ide.messages.onQuickFix = proc(k: int) = discard ide.applyQuickFix(k)

  ide.todo = newTodoPanel(nil)
  ide.todo.onJump = proc(file: string, line: int) = discard ide.jumpTo(file, line, 1)
  ide.todo.onRefresh = proc() = ide.refreshTodos()

  ide.gitChanges = newGitChangesPanel(nil, ide.ideIcons)
  ide.gitChanges.onRefresh = proc() = ide.refreshGitChanges(manual = true)
  ide.gitChanges.onStage = proc(entries: seq[GitChangeEntry]) = discard ide.stageGitChanges(entries)
  ide.gitChanges.onUnstage = proc(entries: seq[GitChangeEntry]) = discard ide.unstageGitChanges(entries)
  ide.gitChanges.onDiff = proc(entry: GitChangeEntry) = discard ide.compareGitChange(entry)
  ide.gitChanges.onOpenFile = proc(entry: GitChangeEntry) = discard ide.openGitChangeFile(entry)

  ide.terminal = newTerminalPanel(nil)
  ide.terminal.workDir = proc(): string =
    if ide.project != nil: ide.project.dir else: getCurrentDir()
  ide.terminal.setFont(ide.editorFont)
  ide.terminal.showHistory(ide.settings.terminalHistory)
  ide.connectTerminalKeys()
  ide.terminal.onHistoryError = proc(msg: string) =
    if ide.status != nil: ide.say "Terminal history: " & msg
  ide.terminal.setHistoryProject("")
  ide.terminal.onHistoryToggle = proc(shown: bool) =
    ide.settings.terminalHistory = shown
    ide.saveSettings()
    ide.actionsDirty = true

  ide.clipboard = newClipPanel(nil)
  ide.clipboard.onChanged = proc() = ide.actionsDirty = true   # Alt+1..9 follow the rows
  ide.clipboard.onPaste = proc(text: string) = ide.pasteText(text)
  ide.applyPrivacy()
  ide.applyEditorFont()   # the preview follows the editor font and colour scheme
  # the one owner of the clipboard hook; the list fills even while the window is hidden
  Application.onClipboardChange = proc(text: string) = ide.clipboard.add text

  ide.explorer = newCodeExplorer(nil, ide.ideIcons)
  ide.explorer.onJump = proc(line: int) = ide.explorerJump(line)
  ide.explorer.onRefresh = proc() = ide.refreshExplorer()

  let editorsHost = newPanel(nil)
  editorsHost.borderStyle = pbNone
  let bcBar = newPanel(editorsHost)
  bcBar.align = alTop
  bcBar.height = 24
  bcBar.borderStyle = pbNone
  bcBar.padding = spacing(8, 2, 8, 2)
  bcBar.visible = false
  let bcLbl = newLabel(bcBar, "", 0, 0, 400)
  bcLbl.align = alClient
  bcLbl.muted = true
  bcLbl.hint = "Click to jump to a symbol in this file (Shift+Ctrl+O)"
  bcLbl.onClick = proc(s: Control) =
    let ed = ide.activeEditor
    if ed != nil and ed.isForm and ed.designerVisible and not ed.splitView:
      ide.toggleView()
    else:
      discard ide.openQuickOpen("#")
  ide.breadcrumbsBar = bcBar
  ide.breadcrumbsLabel = bcLbl
  ide.pages.parent = editorsHost
  ide.pages.align = alClient

  ide.pnlTree = mk("tree", "Object TreeView", ide.objTree, icTreeIc)
  ide.pnlInspector = mk("inspector", "Object Inspector", ide.inspector, icInspectorIc)
  ide.pnlEditors = mk("editors", "Editor", editorsHost, icUnit, closable = false)
  ide.pnlProject = mk("project", "Project Manager", ide.projectTree.tree, icProjectMgr)
  ide.pnlMessages = mk("messages", "Messages", ide.messages.root, icMessagesIc)
  ide.palette = newComponentPalette(nil, ide.ideIcons, ide.palIcons, ide.palIndex)
  ide.pnlPalette = mk("palette", "Tool Palette", ide.palette.root, icPalette)
  site.dock(ide.pnlEditors)
  site.dock(ide.pnlTree, nil, dsLeft, 0.23)
  site.dock(ide.pnlInspector, ide.pnlTree, dsBottom, 0.62)
  site.dock(ide.pnlProject, nil, dsRight, 0.17)
  site.dock(ide.pnlPalette, ide.pnlProject, dsBottom, 0.58)
  site.dock(ide.pnlMessages, ide.pnlEditors, dsBottom, DefaultMessagesShare)
  # the To-Do List is a tab of Messages, closed until View asks for it
  ide.pnlTodo = mk("todo", "To-Do List", ide.todo.root, icHint)
  site.dock(ide.pnlTodo, ide.pnlMessages)
  ide.pnlTodo.hide()
  ide.pnlGitChanges = mk("gitchanges", "Git Changes", ide.gitChanges.root, icToggle)
  site.dock(ide.pnlGitChanges, ide.pnlMessages)
  ide.pnlGitChanges.hide()
  ide.pnlTerminal = mk("terminal", "Terminal", ide.terminal.root, icMessagesIc)
  site.dock(ide.pnlTerminal, ide.pnlMessages)
  ide.pnlTerminal.hide()
  ide.pnlClipboard = mk("clipboard", "Clipboard History", ide.clipboard.root, icMessagesIc)
  site.dock(ide.pnlClipboard, ide.pnlMessages)
  ide.pnlClipboard.hide()
  ide.pnlExplorer = mk("explorer", "Code Explorer", ide.explorer.tree, icUnit)
  site.dock(ide.pnlExplorer, ide.pnlTree)
  ide.pnlExplorer.hide()
  ide.pnlEditors.activate()
  when not defined(nimradNoAi): ide.syncChat()
  ide.defaultLayout = site.saveLayout()
  site.onPanelStateChanged = proc(s: DockSite, p: DockPanel) =
    ide.actionsDirty = true      # the View menu's checks
