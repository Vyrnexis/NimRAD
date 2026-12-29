## The IDE's main window: menu, toolbar and a docking layout (Object TreeView
## and Object Inspector on the left, the unit editors in the middle, the
## Project Manager and the Tool Palette on the right, Messages at the bottom).
##
## Everything the user can do is a proc on `IdeForm` (`openProject`,
## `openUnit`, `compile`, `run`, ...), so the scripted session and the tests
## drive the same code as the menu. The few modal dialogs (save changes,
## errors, text input, file choice) are hooks (`askSave`, `showError`,
## `askText`, `pickFile`, `pickItem`) that tests replace.
##
## Where things live: `ideform` (the object and shared helpers), `ideeditors`
## (editors, tree, actions state, `sync`), `projectcommands`, `buildcontroller`,
## `quickfixes`, `ideui` (menus, toolbars, docking, action wiring) and
## `idedialogs`; this module builds the window and re-exports them all.
##
## `refreshTree`, `refreshActions`, ... are called from an idle hook after
## every batch of events (`flush`), and by hand in headless scripts (`sync`).

import std/[math, os, strutils]
import nimvcl
import nimvcl/controls/inspector
from sdl3 import Rect, getDisplayContentScale, getDisplayForRect,
                 getDisplayUsableBounds, getPrimaryDisplay
import ./[cliipc, fileio, project, folderproject, ideconfig, icons, actions, keybindings, palette, uniteditor, projlock, osshell]
from ./trustcmds import followTrust
from ./builder import shutdownBuilder
from ./formatjob import shutdownFormatJob
from ./findjob import shutdownFindJob
from ./nimsuggest import stopSuggest
when not defined(nimradNoAi):
  import ./[aibackend, aichat, aipanel]
  from ./apiprotocol import parseAmount, validKey
from ./terminalpanel import shutdown
from ./gitdiff import GitHeadReply, deliverGitHead, GitDiffReply, GitBranchReply, setGitPosters, deliverGitDiff,
                      deliverGitBranch, shutdownGitDiff
from ./gitchangesworker import GitChangesReply, setGitChangesPoster, deliverGitChangesReply,
                               shutdownGitChangesWorker
from ./filewatch import setWatchPoster, deliverWatchSignal
import ./[ideform, idedialogs, ideeditors, designcmds, projectcommands, buildcontroller, quickfixes, findcmds, outlinecmds, lspcmds, codecmds, quickopen, ideui,
          recoverycmds, restorecmds, comparecmds, branchcmds, gitchanges, gitchangespanel, gitchangescmds]
from ./localhistory import shutdownRetention
from ./quickpreview import shutdownQuickPreview
export ideform, idedialogs, ideeditors, designcmds, projectcommands, buildcontroller, quickfixes, findcmds, outlinecmds, lspcmds, codecmds, quickopen, ideui,
       recoverycmds, restorecmds, comparecmds, branchcmds, gitchanges, gitchangespanel, gitchangescmds

proc postGitHeadReply(r: sink GitHeadReply) {.nimcall, gcsafe.} =
  runOnUi(r, deliverGitHead)

proc postGitDiffReply(r: sink GitDiffReply) {.nimcall, gcsafe.} =
  runOnUi(r, deliverGitDiff)

proc postGitBranchReply(r: sink GitBranchReply) {.nimcall, gcsafe.} =
  runOnUi(r, deliverGitBranch)

proc postGitChangesReply(r: sink GitChangesReply) {.nimcall, gcsafe.} =
  runOnUi(r, deliverGitChangesReply)

proc postWatchSignal() {.nimcall, gcsafe, raises: [].} =
  try:
    runOnUi(deliverWatchSignal)
  except Exception:
    discard

setGitPosters(postGitDiffReply, postGitBranchReply, postGitHeadReply)
setWatchPoster(postWatchSignal)
setGitChangesPoster(postGitChangesReply)

proc rememberWindow*(ide: IdeForm) =
  ## Puts the window's position and size (and whether it is maximized) into the
  ## settings. A maximized window keeps the size it had before. Also the width
  ## of the inspector's name column.
  if ide.inspector != nil: ide.settings.inspectorNameWidth = int(round(ide.inspector.splitX))
  let w = ide.win
  if w == nil: return
  if ide.windowState == wsMaximized:
    ide.settings.window.maximized = true
  else:
    let size = w.logicalSize
    let pos = w.position
    ide.settings.window = (int(round(w.toLogical(pos.x.float32))),
                           int(round(w.toLogical(pos.y.float32))),
                           int(round(size.w)), int(round(size.h)), false)

proc windowPointScale(): float32 =
  ## Expected window points per logical px on the primary display (matches
  ## nimvcl's coordScale for `poDesigned` window placement).
  let primary = getPrimaryDisplay()
  let d = if primary != 0: float32(getDisplayContentScale(primary)) else: 0'f32
  let ds = if d > 0: d else: 1'f32
  let compositor =
    when defined(macosx): true
    else: isWaylandDriver()
  let pd = if compositor: ds else: 1'f32
  computeScales(ds, pd, Application.forceScale, Application.userZoom).coordScale

proc onSomeDisplay(x, y, w, h: int): bool =
  ## Whether a good part of the rectangle (the title bar at least) lies on a
  ## display, so a window put there can be reached; a display that has gone
  ## (a monitor unplugged) must not hide the IDE. Coordinates are logical px.
  let s = windowPointScale()
  let px = int(round(x.float32 * s))
  let py = int(round(y.float32 * s))
  let pw = int(round(w.float32 * s))
  let ph = int(round(h.float32 * s))
  var r = Rect(x: cint(px), y: cint(py), w: cint(pw), h: cint(ph))
  let d = getDisplayForRect(addr r)
  var u: Rect
  if d == 0 or not getDisplayUsableBounds(d, u): return false
  let ix = min(px + pw, int(u.x + u.w)) - max(px, int(u.x))
  let iy = min(py + int(round(40'f32 * s)), int(u.y + u.h)) - max(py, int(u.y))
  ix >= int(round(100'f32 * s)) and iy >= int(round(20'f32 * s))

var reporting = false     ## an error is being reported (see `reportUnhandled`)

proc reportUnhandled*(ide: IdeForm, e: ref Exception) =
  ## What `Application.onException` does in the IDE: an error that escaped an
  ## event handler is written to stderr and shown (`ide.fail`), and the event
  ## loop goes on, so the unsaved work stays. A Defect (a bug) is only logged,
  ## as nimvcl does by default. An error while the report is shown (the dialog
  ## itself fails) goes to stderr only: no endless loop of reports.
  let what = $e.name & ": " & e.msg
  try: stderr.writeLine "nimrad: unhandled " & what & "\n" & e.getStackTrace()
  except CatchableError: discard
  if reporting or not (e of CatchableError) or ide == nil: return
  reporting = true
  try:
    ide.fail "Unexpected error: " & what &
             "\n\nThe IDE keeps running; save your work (Save All) to be safe."
  except CatchableError as e2:
    try: stderr.writeLine "nimrad: cannot report the error: " & e2.msg
    except CatchableError: discard
  finally:
    reporting = false

proc installErrorHandler*(ide: IdeForm) =
  ## Unhandled errors of event handlers are reported instead of ending the program.
  Application.onException = proc(e: ref Exception) = ide.reportUnhandled(e)

proc lookupOpenBuffer*(ide: IdeForm, path: string): tuple[found: bool, text: string, unsaved: bool] =
  ## Returns the live in-memory buffer of an open editor matching `path`
  ## (including unsaved `.nim` code or `.nif`/`.nfm` form edits) with zero disk IO.
  if ide == nil or path.len == 0: return (false, "", false)
  let target = fileKey(path)   # symlinked spellings are one file
  for ed in ide.editors:
    let nimPath = ide.editorFilePath(ed)
    if nimPath.len > 0 and fileKey(nimPath) == target:
      return (true, ed.code.text, ed.code.modified)
    if ed.isForm and not ed.isExternal:
      let watched = ed.watchedFiles
      if watched.len >= 2 and watched[1].len > 0 and
         fileKey(watched[1]) == target:
        let pending = ed.pendingFormText()
        if pending.len > 0:
          return (true, pending, true)
        if ed.formText != nil:
          return (true, ed.formText.text, ed.textPending)
        if ed.designModified:
          let txt = ed.designNfmText()
          if txt.len > 0:
            return (true, txt, true)
  (false, "", false)

proc quickOpenPreviewOptions*(ide: IdeForm): QuickPreviewOptions =
  ## Preview configuration for Quick Open / File Symbols / Recent Files dialogs.
  QuickPreviewOptions(
    projectDir: if ide.project != nil: ide.project.dir else: "",
    hostWidth: ide.width,
    hostHeight: ide.height,
    openBuffer: proc(path: string): tuple[found: bool, text: string, unsaved: bool] =
      ide.lookupOpenBuffer(path),
    hasFont: true,
    monoFont: ide.editorFont,
    tabWidth: ide.settings.editorTabWidth,
    colorScheme: ide.settings.colorScheme,
    tokenOverrides: ide.settings.tokenOverrides
  )

const
  AppIconPng = staticRead("../../assets/nimrad.png")

proc newIdeForm*(settingsFile = settingsPath(), width = 1360, height = 860,
                 diskCheckDelay = 2.0): IdeForm =
  ## Builds the window (no project yet; see `startup`). `Application.init()`
  ## must have run. The settings are read from (and saved to) `settingsFile`.
  ## `diskCheckDelay` is how often the idle hook looks for open files that
  ## changed on disk (`checkDiskChanges`).
  let ide = IdeForm(outlineDelay: 0.3, diskCheckDelay: diskCheckDelay,
                    safetyPollDelay: DefaultSafetyPollDelay,
                    watchDebounceMs: DefaultWatchDebounceMs,
                    projectLockDir: defaultLockDir())
  ide.lsp.autoStart = defaultLspAutoStart()
  ide.trustUnknown = defined(nimradTrustAll)   # scripts/test.sh: tests make their own folders
  ide.initRecovery()
  ide.initForm()
  try:
    ide.icon = imageFromMemory(AppIconPng, "nimrad.png")
  except CatchableError:
    discard
  ide.settingsFile = settingsFile
  ide.settings = loadSettings(settingsFile)
  ide.setBounds(0, 0, width.float32, height.float32)
  ide.position = poScreenCenter
  let ws = ide.settings.window
  if ws.w >= MinWindowW and ws.h >= MinWindowH and onSomeDisplay(ws.x, ws.y, ws.w, ws.h):
    # where the window was last time, when that is still on a display
    ide.setBounds(ws.x.float32, ws.y.float32, ws.w.float32, ws.h.float32)
    ide.position = poDesigned
  if ws.maximized: ide.windowState = wsMaximized      # applied when the window is shown
  ide.askSave = askSaveDefault
  ide.askOverwrite = askOverwriteDefault
  ide.askMissing = askMissingDefault
  ide.askLocked = askLockedDefault
  ide.revealPath = proc(path: string): RevealResult = revealInFileManager(path)
  ide.askTrash = askTrashDefault
  ide.askClearAllHistory = askClearAllHistoryDefault
  ide.askForgetStep = askForgetStepDefault
  ide.askConvertForms = askConvertFormsDefault
  ide.trashPath = proc(path: string) = moveToTrash(path)
  ide.showError = showErrorDefault
  ide.askText = askTextDefault
  ide.pickItem = pickItemDefault
  ide.askAlign = askAlignDefault
  ide.askSize = askSizeDefault
  ide.askOrder = askOrderDefault
  ide.askFindInFiles = askFindInFilesDefault
  ide.askReplaceInFiles = askReplaceInFilesDefault
  ide.askQuickOpen = proc(initialQuery: string,
                          search: proc(q: string): seq[QuickOpenItem]): tuple[ok: bool, item: QuickOpenItem] =
    askQuickOpenWithPreview(initialQuery, search, ide.quickOpenPreviewOptions())
  ide.askRename = askRenameDefault
  ide.reviewChanges = reviewChangesDefault
  ide.askColor = askColorDefault
  ide.askRecover = proc(rows: seq[RecoverRow], act: proc(i: int, a: RecoverAction): ActResult) =
    askRecoverDefault(ide, rows, act)
  ide.showDiff = showDiffDefault
  ide.showDiffPair = showDiffPairDefault
  ide.showHistory = proc(title: string, rows: seq[HistoryRow], act: proc(i: int, a: HistoryAction): ActResult) =
    showHistoryDefault(ide, title, rows, act)
  ide.showBranches = proc(title: string, rows: seq[BranchRow], act: proc(i: int, a: UndoBranchAction): ActResult) =
    showBranchesDefault(ide, title, rows, act)
  ide.pickSavePath = pickSavePathDefault(ide)
  ide.askEditorOptions = proc(o: var EditorOptions): bool =
    var clear: proc(): string = nil
    if ide.project != nil:
      clear = proc(): string = ide.clearProjectHistory().msg
    when defined(nimradNoAi): result = askEditorOptionsDefault(o, ide.optionsInitialPage, clear)
    else:
      # The AI page holds the chat's own settings, so its state exists only once.
      let chat = ide.chat
      if chat == nil: return askEditorOptionsDefault(o, ide.optionsInitialPage, clear)
      let limits = chat.currentLimits()
      chat.lendSettings(true)
      try: result = askEditorOptionsDefault(o, ide.optionsInitialPage, clear, chat.setupView)
      finally: chat.lendSettings(false)
      if result: ide.settings.aiLimit = chat.budget.text.strip()
      else: chat.restoreLimits(limits)
  when not defined(nimradNoAi):
    ide.openAiOptions = proc() = ide.editorOptions(OptionsPageAi)
  ide.askBuildProfiles = askBuildProfilesDefault
  ide.askOutsideFolders = askOutsideFoldersDefault
  ide.askTrust = askTrustDefault
  ide.pickFile = pickFileDefault(ide)
  ide.pickFolder = pickFolderDefault(ide)
  Application.theme = if ide.isDark: themeDark() else: themeLight()

  ide.ideIcons = makeIdeIcons(16, ide.isDark)
  let pal = makePaletteIcons(20, ide.isDark)
  ide.palIcons = pal.images
  ide.palIndex = pal.index
  ide.acts = newIdeActions(ide, ide.ideIcons)

  let bindingError = if settingsFile.len > 0:
    ide.acts.reloadKeybindings(keybindingsPath(settingsFile))
  else: ""
  ide.buildMenu()

  # top: the main toolbar, one clean full-width row (the Tool Palette is a dock panel)
  let top = newPanel(ide)
  top.align = alTop
  top.borderStyle = pbNone
  let bar = ide.buildToolbars(top)
  bar.align = alClient
  let barH = max(bar.preferredSize.h, bar.height)
  top.height = barH + 8
  top.padding = spacing(0, 4, 0, 4)

  ide.status = newStatusBar(ide)
  discard ide.status.addPanel("Ready", 130)
  discard ide.status.addPanel("", 190)
  discard ide.status.addPanel("", 96, taCenter)
  discard ide.status.addPanel("", 80, taCenter)
  discard ide.status.addPanel("", 420)
  discard ide.status.addPanel("", 120, taCenter)
  ide.status.sizeGrip = true
  ide.status.onMouseMove = proc(s: Control, sh: ShiftState, x, y: float32) =
    let idx = ide.status.panelAt(x)
    let ed = ide.activeEditor
    if idx == ord(spCaret) and ed != nil and not (ed.isForm and ed.designerVisible and not ed.splitView):
      ide.status.cursor = crHand
      ide.status.hint = "Click to go to line (Ctrl+G)"
    elif idx == ord(spGit) and ide.status.panels[ord(spGit)].text.len > 0:
      ide.status.cursor = crHand
      ide.status.hint = if ide.gitTrusted: "Click to refresh Git branch" else: "Click to choose whether this folder is trusted"
    else:
      ide.status.cursor = crDefault
      ide.status.hint = ""
  ide.status.onMouseLeave = proc(s: Control) =
    ide.status.cursor = crDefault
    ide.status.hint = ""
  ide.status.onMouseDown = proc(s: Control, b: MouseButton, sh: ShiftState, x, y: float32) =
    if b != mbLeft: return
    let idx = ide.status.panelAt(x)
    if idx == ord(spCaret):
      ide.refreshActions()
      if ide.acts[aGotoLine] != nil and ide.acts[aGotoLine].enabled:
        ide.acts[aGotoLine].execute()
    elif idx == ord(spGit):
      if ide.gitTrusted: ide.refreshGitBranch()
      else: ide.acts[aFolderTrust].execute()

  when not defined(nimradNoAi):
    when defined(linux):
      ide.askMcp = proc(details: string): bool =
        result = messageDlg(details, mtWarning, {mbYes, mbCancel}, mbCancel,
                            "Allow one local MCP client?") == mrYes
    ide.askVerification = proc(details: string): bool =
      result = messageDlg(details, mtWarning, {mbYes, mbCancel}, mbCancel,
                          "Approve external effects?") == mrYes
    ide.askPlan = proc(details: string): bool =
      result = messageDlg(details, mtConfirmation, {mbYes, mbCancel}, mbCancel,
                          "Build this application?") == mrYes
    ide.askAgentLaunch = proc(details: string): bool =
      # Question, then what matters, then after a blank line everything else.
      # Transferred conversation text must be visible before approval.
      let parts = if details.startsWith("Send prompt and reviewed context"): @[details]
                  else: details.split("\n\n", 1)
      let lines = parts[0].split('\n', 1)
      let dialog = newTaskDialog()
      dialog.caption = "Approve this AI request?"
      dialog.title = lines[0]
      dialog.text = if lines.len > 1: lines[1].strip() else: ""
      dialog.expandedText = if parts.len > 1: parts[1].strip() else: ""
      dialog.mainIcon = tdiWarning
      dialog.commonButtons = {}
      dialog.buttons = @["Allow", "Cancel"]
      dialog.defaultButton = 1
      let chat = ide.chat
      if chat.offerFollowups:
        dialog.text = "Allow chat covers follow-ups with the same billing and " &
          "files, also after they change, for any model, effort and mode. New chat ends approval.\n" & dialog.text
        dialog.buttons = @["Allow chat", "Just once", "Cancel"]
        dialog.defaultButton = 2
        result = dialog.execute() and dialog.buttonIndex in [0, 1]
        chat.rememberFollowups = result and dialog.buttonIndex == 0
        return
      result = dialog.execute() and dialog.buttonIndex == 0
    ide.askKey = proc(origin: string, key: var string): bool =
      result = inputPassword("Key for " & origin, "Leave empty to remove the stored key", key)
    ide.askSetup = proc(service, key, budget: string): tuple[ok: bool, key, budget: string] =
      var fields = @[InputField(prompt: "Spending limit for this session, in dollars", value: budget)]
      if key.len > 0: fields.insert(InputField(prompt: key, password: true), 0)
      let ok = inputQuery("Connect to " & service, fields, proc(entered: seq[InputField]): string =
        let typed = if key.len > 0: entered[0].value.strip() else: ""
        result = if parseAmount(entered[^1].value) < 0: "Enter a dollar amount such as 1 or 0.50"
                 elif typed.len > 0 and not validKey(typed): "The key contains unsupported characters"
                 else: "")
      result = (ok, if key.len > 0: fields[0].value.strip() else: "", fields[^1].value.strip())
  ide.buildDocking()
  ide.palette.onPick = proc(cls: string) =
    let ed = ide.activeEditor
    if ed != nil and ed.isForm: ed.beginCreate(cls)
    else:
      ide.palette.reset()
      ide.say "Open a form to place components"
  ide.palette.onDrop = proc(cls: string) =
    if ide.dropComponent(cls): ide.palette.clearFilter()
    ide.activeControl = nil
  ide.palette.onLeave = proc() = ide.activeControl = nil
  ide.palette.onCancel = proc() =
    let ed = ide.activeEditor
    if ed != nil and ed.hasDesigner: ed.designer.cancelCreate()
  ide.connectActions()
  ide.refreshActions()
  ide.updateCaption()

  let loaded = if ide.settings.layout.len > 0: ide.site.loadLayoutEx(ide.settings.layout)
               else: (ok: true, reason: "")
  if not loaded.ok:
    ide.resetLayout()
    ide.say "The saved window layout could not be used (" & loaded.reason &
            "); the default layout is shown (Reset Layout)"
  elif ide.settings.layout.len > 0:
    # a layout saved before the To-Do List, Terminal and the Code Explorer existed
    if "\"todo\"" notin ide.settings.layout: ide.pnlTodo.hide()
    if "\"gitchanges\"" notin ide.settings.layout: ide.pnlGitChanges.hide()
    if "\"terminal\"" notin ide.settings.layout: ide.pnlTerminal.hide()
    if "\"clipboard\"" notin ide.settings.layout: ide.pnlClipboard.hide()
    when not defined(nimradNoAi):
      if ide.pnlChat != nil and "\"aichat\"" notin ide.settings.layout: ide.pnlChat.hide()
    if "\"explorer\"" notin ide.settings.layout: ide.pnlExplorer.hide()
    # ... and before the Tool Palette: the site would make it a tab of the editors
    if "\"palette\"" notin ide.settings.layout:
      if ide.pnlProject.state != dpHidden: ide.site.dock(ide.pnlPalette, ide.pnlProject, dsBottom, 0.58)
      else: ide.site.dock(ide.pnlPalette, nil, dsRight, 0.17)

  ide.onCodeEdit = proc(ed: UnitEditor) = ide.onCodeEdited(ed)
  ide.onCancelAutoComplete = proc() = cancelAutoComplete()
  ide.onCloseQuery = proc(sender: Form, canClose: var bool) =
    ide.cancelTestScan()
    # ask for every modified unit first (Cancel keeps the window open), then
    # save the chosen ones the way Save All does
    var chosen: seq[UnitEditor]
    for e in ide.editors:
      if e.modified:
        case ide.askSave(e.unitName)
        of scCancel:
          canClose = false
          return
        of scSave: chosen.add e
        of scDiscard: discard
    inc ide.compareGeneration            # only once the close is confirmed
    if not (ide.saveEditors(chosen) and ide.trySaveProject(closing = true)):
      canClose = false                   # a failed save counts as Cancel
      return
    when not defined(nimradNoAi):
      ide.stopChat(clear = true)
      ide.ai.setEnabled(false)
    ide.programReset()
    ide.stopFileWatch(shutdown = true)
    if ide.terminal != nil: ide.terminal.shutdown()
    shutdownFindJob()
    shutdownHealthCheck()                # stops health probes before proctree's escalator
    shutdownQuickPreview()               # stop quick-open preview worker cleanly
    shutdownFormatJob()                  # kills a running formatter before proctree's escalator stops
    shutdownGitDiff()                    # stop git worker before proctree's escalator
    ide.gitChangesClosed = true          # late Git Changes replies are dropped
    shutdownGitChangesWorker()           # likewise, before proctree's escalator
    stopSuggest()                        # before the builder stops proctree's escalator
    ide.stopProjectLsp()              # may queue process termination for escalation
    shutdownBuilder()
    resetAutoComplete()
    ide.recoveryQuit()                   # every unit was saved or discarded
    shutdownRetention()
    ide.rememberOpenUnits()
    ide.rememberWindow()
    if ide.focusMode: ide.toggleMaximizeEditor()   # never persist Focus Mode's hidden panels
    ide.restoreStarterMessages()
    ide.saveLayout()
    ide.projectLock.release()
  ide.onClose = proc(sender: Form, action: var CloseAction) =
    when not defined(nimradNoAi): ide.stopChat(clear = true)
    shutdownFindJob()
    ide.stopFileWatch(shutdown = true)
    for name in ["ide-sync", "ide-outline", "ide-lsp", "ide-disk",
                 "ide-autocomplete", "ide-checkonsave", "ide-recovery"]:
      Application.removeIdleHook(name)
    Application.onException = nil
    for ed in ide.editors: ed.dispose()
    ide.editors.setLen(0)
  Application.addIdleHook("ide-sync", proc() = ide.flush())
  Application.addIdleHook("ide-outline", proc() = ide.flushOutline())
  Application.addIdleHook("ide-lsp", proc() = ide.lspFlushChanges())
  ide.onActivate = proc(s: Control) = ide.followTrust()     # answered in another window meanwhile
  Application.addIdleHook("ide-disk", proc() = ide.pollDiskIdle())
  Application.addIdleHook("ide-autocomplete", proc() = ide.flushAutoComplete())
  Application.addIdleHook("ide-checkonsave", proc() = discard ide.runCheckOnSave())
  Application.addIdleHook("ide-recovery", proc() = ide.recoveryIdle())
  if bindingError.len > 0:
    ide.say("Using default shortcuts. " & bindingError)
  ide

proc isProjectOrDirArg(a: string): bool =
  a.len > 0 and not a.startsWith("-") and
    (a.toLowerAscii.endsWith(ProjectExt) or dirExists(a) or (isNimSourcePath(a) and fileExists(a)))

proc cliTarget*(args: openArray[string]): Location =
  ## The project on the command line: the path after `--project` (or of
  ## `--project=path`), else the first plain argument that is a `.nimproj`
  ## file, an existing Nim source file or a directory, with the `:line:col`
  ## written after it. An empty path when there is none.
  result = ("", 0, 0)
  var i = 0
  while i < args.len:
    let a = args[i]
    if a == "--project":
      if i + 1 < args.len: return (args[i + 1], 0, 0)
    elif a.startsWith("--project="):
      return (a["--project=".len .. ^1], 0, 0)
    elif result.path.len == 0 and not a.startsWith("-"):
      let at = splitLocation(a)
      if isProjectOrDirArg(at.path): result = at
    inc i

proc projectArg*(args: openArray[string]): string = cliTarget(args).path
  ## The path of `cliTarget`.

proc commandLineProblems*(args: openArray[string]): seq[string] =
  ## What is wrong with the command line: unknown options, a `--project` without
  ## a path, arguments that are not an existing project, source or directory.
  ## One line each, for stderr.
  result = @[]
  var i = 0
  while i < args.len:
    let a = args[i]
    if a == "--project":
      if i + 1 < args.len: inc i
      else: result.add "--project needs a project file"
    elif a.startsWith("--project="):
      if a.len == "--project=".len: result.add "--project needs a project file"
    elif a in ["-h", "--help", "--version", "--nimvcl-path", "--new-window"]: discard
    elif a.startsWith("-psn_"): discard    # macOS Finder may pass it to an app
    elif a.startsWith("-"): result.add "unknown option " & a
    else:
      let path = splitLocation(a).path
      if not (dirExists(path) or (fileExists(path) and isProjectOrDirArg(path))):
        result.add "cannot open " & a & " (not an existing " & ProjectExt &
                   ", Nim source file or directory)"
    inc i

proc openStarterTutorial(ide: IdeForm): bool {.discardable.} =
  ## Keep relative links working even when only the Nimble binary is installed.
  const helpFiles = [
    ("README.md", staticRead("../../README.md")),
    ("docs/user-guide.md", staticRead("../../docs/user-guide.md")),
    ("docs/tutorial.md", staticRead("../../docs/tutorial.md"))]
  let root = getCacheDir("nimrad") / "help" / AppVersion
  try:
    createDir(root / "docs")
    for (name, content) in helpFiles:
      let path = root / name
      if not fileExists(path) or getFileSize(path) != content.len or readFile(path) != content:
        writeFileAtomic(path, content)
    let ed = ide.openExternalFile(root / "docs" / "tutorial.md", title = "Tutorial [RO]")
    if ed == nil: return false
    ed.showMarkdownPreview(true)
    ide.say "Opened tutorial"
    result = true
  except CatchableError as err:
    ide.fail "Cannot open tutorial: " & err.msg
    result = false

proc messagesIdle(ide: IdeForm): bool =
  let m = ide.messages
  if m == nil: return true
  m.msgs.len == 0 and m.list.items.count == 0 and m.liveDiags.len == 0 and
    m.searchHits.len == 0 and m.output.text.len == 0

proc fitStarter(ide: IdeForm) =
  # Startup precedes SDL window creation. Only now are font metrics available.
  let strip = ide.starterStrip
  if strip == nil or not strip.visible: return
  for child in strip.children:
    if child of Button:
      let size = child.preferredSize
      child.width = max(child.width, size.w)
      strip.height = max(strip.height, size.h + strip.padding.vertical)
  ide.layout()
  let ed = ide.activeEditor
  if ed != nil and ed.hasDesigner and ed.designerView.height < ed.designedForm.height and
      ide.pnlMessages.state != dpHidden and ide.messagesIdle():
    ide.pnlMessages.hide()
    ide.starterMessagesHidden = true

proc showFirstRunStrip(ide: IdeForm) =
  ## Shows the compact dismissible strip for an auto-created starter project on
  ## first launch, reusing existing Open and Focus Mode actions.
  if ide == nil or ide.project == nil: return
  let starterDir = ide.project.dir
  let strip = newPanel(ide)
  ide.starterStrip = strip
  strip.align = alTop
  strip.height = 32
  strip.borderStyle = pbNone
  strip.padding = spacing(8, 3, 8, 3)

  let loc = newLabel(strip, "Starter project: " & starterDir, 0, 0, 200, 24)
  loc.name = "firstRunLocation"
  loc.align = alClient
  loc.layout = vaCenter
  loc.muted = true
  loc.hint = starterDir

  proc addBtn(name, caption, hint: string, minW: float32,
              onClick: proc(s: Control)) =
    let b = newButton(strip, caption, 0, 0, minW, 24)
    b.name = name
    b.align = alRight
    b.margins = spacing(4, 0, 0, 0)
    b.hint = hint
    b.onClick = onClick

  proc actionHint(act: Action, fallback: string): string =
    if act == nil: return fallback
    let label = act.shortcutLabel()
    if label.len > 0: act.hint & " (" & label & ")" else: act.hint

  proc refreshStarterHints() =
    if ide.starterStrip == nil: return
    for child in ide.starterStrip.children:
      if child.name == "firstRunFocus":
        child.hint = actionHint(ide.acts[aMaximizeEditor], "Maximize Editor")
      elif child.name == "firstRunOpen":
        child.hint = actionHint(ide.acts[aOpenProject], "Open")

  addBtn("firstRunDismiss", "Dismiss", "Hide this starter bar", 72'f32,
    proc(s: Control) =
      strip.visible = false
      ide.settings.starterDismissed = true
      ide.saveSettings())
  addBtn("firstRunFocus", "Focus Mode",
    actionHint(ide.acts[aMaximizeEditor], "Maximize Editor"),
    92'f32, proc(s: Control) =
      if ide.acts[aMaximizeEditor] != nil:
        discard ide.acts[aMaximizeEditor].execute())
  addBtn("firstRunTutorial", "Tutorial", "Open docs/tutorial.md", 74'f32,
    proc(s: Control) =
      discard ide.openStarterTutorial())
  addBtn("firstRunOpen", "Open...",
    actionHint(ide.acts[aOpenProject], "Open"),
    72'f32, proc(s: Control) =
      if ide.acts[aOpenProject] != nil:
        discard ide.acts[aOpenProject].execute())
  let prevActsChanged = ide.acts.onChanged
  ide.acts.onChanged = proc() =
    if prevActsChanged != nil: prevActsChanged()
    refreshStarterHints()
  if ide.ctx != nil:
    ide.fitStarter()
  else:
    let previous = ide.onShow
    ide.onShow = proc(sender: Control) =
      ide.onShow = previous
      if previous != nil: previous(sender)
      ide.fitStarter()

proc jumpLater(ide: IdeForm, file: string, line, col: int) =
  ## Once the window is up: the editor cannot scroll to a line before it has a size.
  Application.queue(proc() = discard ide.jumpTo(file, line, col))

proc startup*(ide: IdeForm, defaultDir = "", project = "", line = 0, col = 0) =
  ## Opens `project` when given (`--project path` or positional path), else the
  ## last project or folder, else a fresh `Project1` in `defaultDir`
  ## (`~/nimvcl-projects/Project1`; an existing one is reopened). A `project`
  ## that cannot be opened is reported and the usual choice follows. `line` and
  ## `col` (1-based) place the caret when `project` is a source file.
  if project.len > 0 and ide.openWorkspace(absolutePath(project)):
    if line > 0 and fileExists(project) and isNimSourcePath(project):
      ide.jumpLater(absolutePath(project), line, col)
    return
  let recents = ide.settings.recentProjects
  var pruned = false
  for path in recents:
    if fileExists(path) or dirExists(path):
      if ide.openWorkspace(path): return
    elif pathDefinitelyMissing(path):
      ide.settings.removeRecent(path)
      pruned = true
  if pruned:
    ide.saveSettings()
    ide.rebuildRecentMenu()
  let dir = if defaultDir.len > 0: defaultDir else: defaultProjectsDir() / "Project1"
  let existing = dir / "Project1" & ProjectExt
  if fileExists(existing) and ide.openProject(existing): return
  let isFirstLaunch = not ide.settings.starterDismissed and
                      recents.len == 0 and
                      ide.settings.layout.len == 0
  if ide.newApplication(dir, "Project1") and isFirstLaunch:
    ide.showFirstRunStrip()
