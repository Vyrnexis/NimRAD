## The IDE's main window object and the small helpers every part shares. The
## parts live in their own modules (`mainform` ties them together):
##
## * `idedialogs`: the real dialogs behind the hooks below;
## * `ideeditors`: editor tabs, Object TreeView, actions state, `sync`;
## * `projectcommands`: opening, creating and changing projects and units;
## * `buildcontroller`: compile, run, stop (one `BuildPhase` state);
## * `quickfixes`: fixes of compiler messages and Find Unit;
## * `ideui`: menus, toolbars, docking, the action wiring.

import nimvcl
when not defined(nimradNoAi): import ./[aibackend, acpjob, aipanel, apiprotocol]
when defined(linux) and not defined(nimradNoAi): import ./aimcp
import nimvcl/controls/inspector
import std/[monotimes, os, sequtils, tables, strutils]
import ./[project, builder, ideconfig, actions, palette, projecttree,
          messagespanel, uniteditor, anchoreditor, findinfiles, todopanel, codeexplorer,
          projlock, osshell, colorschemes, terminalpanel, testmodel]
from ./recovery import DiskState, RecoveryManifest
from ./clippanel import ClipPanel
from ./lspproto import LspDiag
from ./messages import Message, MessageParser
from ./testparse import UnittestParser
from ./quickopen import QuickOpenItem
from ./navhistory import NavHistory
from ./recentfiles import RecentFiles
from ./gitdiff import GitLineKind, gitConfigDirs
from ./fileio import folderAbove, resolveDestination
from ./gitchangespanel import GitChangesPanel
from ./occurrences import TextEditSpan

proc versionOf(nimble: string): string {.compileTime.} =
  ## The `version = "..."` line of nimrad.nimble.
  for line in nimble.splitLines:
    let l = line.strip
    if l.startsWith("version"):
      let q1 = l.find('"')
      let q2 = l.rfind('"')
      if q1 >= 0 and q2 > q1: return l[q1 + 1 ..< q2]

const
  AppName* = "NimRAD"
  AppVersion* = versionOf(staticRead("../../nimrad.nimble"))
    ## From nimrad.nimble at compile time.
  DefaultSafetyPollDelay* = 30.0
    ## Slow safety poll interval (seconds) while OS file watching is active.
  DefaultWatchDebounceMs* = 60
    ## Coalesce window (ms) for bursts of filesystem watcher events.
  DefaultWatchMaxCoalesceMs* = 250
    ## Upper bound (ms) before flushing a continuous burst of watcher events.

static: doAssert AppVersion.len > 0, "no version found in nimrad.nimble"

type
  ReviewMatch* = object
    label*: string
    checked*: bool
  ReviewFile* = ref object
    path*, current*, proposed*: string
    changes*: int
    onDisk*: bool
    matches*: seq[ReviewMatch]
    rebuild*: proc(file: ReviewFile)  ## nil for all-or-nothing review
    dirty*: bool                      ## `proposed` and the edit payload lag behind `matches`
  ChangeReview* = object
    title*, warning*: string       ## any warning prevents Apply
    notice*: string                ## omissions shown alongside a partial selection
    files*: seq[ReviewFile]

  ChangeTarget* = ref object
    path*: string
    editor*: UnitEditor
    model*: CodeModel
    version*: int
    stepId*: int                   # CodeModel undo/redo step id of this batch edit
    before*, after*: string        # raw bytes on disk, LF text in editors
    edits*: seq[TextEditSpan]
    formText*: bool
    when not defined(nimradNoAi):
      liveDesign*, designCode*: bool
      settled*: string       ## The form text once the designer has laid this change out.
      fresh*: bool                 ## The change creates this file, and its undo deletes it.
      madeDirs*: seq[string]       ## Folders made for it, outermost first.
    folderTarget*: bool            ## allow non-unit sources inside the project folder
  ChangeBatch* = ref object of RootObj
    project*: Project
    targets*: seq[ChangeTarget]
    count*: int
    undone*, detached*: bool
    replacement*, diskOnly*: bool
    anchor*: CodeModel             ## native undo boundary for a disk-only selection
    anchorId*: int
    when not defined(nimradNoAi):
      moved*: proc(applied: bool)  ## After a whole apply or redo (true) or undo (false).

  SaveChoice* = enum scSave, scDiscard, scCancel
  TrustAnswer* = enum taLater, taBrowseOnly, taTrust, taTrustParent
    ## `taLater`: not trusted now, and nothing is remembered.
  MissingChoice* = enum mcRecreate, mcLocate, mcClose, mcCancel
    ## What to do with a loaded unit whose files were removed outside the IDE.

  HorzAlign* = enum
    haNoChange, haLeftSides, haCenters, haRightSides, haSpaceEqually, haCenterInWindow
  VertAlign* = enum
    vaNoChange, vaTops, vaCenters, vaBottoms, vaSpaceEqually, vaCenterInWindow
  AlignOptions* = object
    ## The Edit > Align dialog (Delphi's Alignment dialog).
    horizontal*: HorzAlign
    vertical*: VertAlign

  SizeMode* = enum smNoChange, smShrinkToSmallest, smGrowToLargest, smExact
  SizeOptions* = object
    ## The Edit > Size dialog; `width` and `height` count with `smExact`.
    widthMode*, heightMode*: SizeMode
    width*, height*: int

  EditorOptions* = object
    ## The Tools > Options dialog (what `Settings` keeps for the editors, the
    ## syntax colors, code insight and the toolchain). The fields after
    ## `lineNumbers` default to the defaults of `Settings`, so an object made
    ## with only the first five fields leaves the rest as a fresh install has them.
    fontFamily*: string        ## "" = the theme's monospace font
    fontSize*, tabWidth*: int
    insertSpaces*, lineNumbers*: bool
    # editor
    showIndentGuides*: bool = true
    showWhitespace*: bool = false
    highlightCurrentLine*: bool = true
    highlightBrackets*: bool = true
    codeFolding*: bool = true
    showMinimap*: bool = false
    stickyScroll*: bool = true
    ensureTrailingNewline*: bool = true
    # syntax colors
    colorScheme*: string = DefaultColorScheme
    tokenOverrides*: Table[string, TokenOverride]
    # code insight and the language server
    autoComplete*: bool = true
    autoCompleteDelayMs*: int = DefaultAutoCompleteDelayMs
    autoCompleteMinChars*: int = DefaultAutoCompleteMinChars
    lspEnabled*: bool = true
    lspPath*: string = ""
    lspTimeoutMs*: int = DefaultLspTimeoutMs
    # toolchain and lint
    nimPath*: string = "nim"
    styleCheck*: bool = false
    checkOnSave*: bool = false
    formatter*: string = DefaultFormatter
    formatOnSave*: bool = false
    showNotices*: bool = true
    # privacy
    when not defined(nimradNoAi): aiEnabled*: bool
    recordTerminalHistory*: bool = true
    recordClipboardHistory*: bool = true
    clipboardMaxBytes*: int = DefaultClipboardMaxBytes
    # recovery and local history
    recoveryEnabled*: bool = true
    historyEnabled*: bool = true
    historyMaxVersions*: int = DefaultHistoryMaxVersions
    historyMaxDays*: int = DefaultHistoryMaxDays
    historyMaxMB*: int = DefaultHistoryMaxMB

  RecoverAction* = enum
    ## What the Recover unsaved changes dialog does with one row.
    raRestore      ## open the unit and put the recovered text in it, unsaved
    raSaveCopy     ## write the recovered text beside the original
    raDiscard      ## delete the recovery copy

  RecoverRow* = object
    ## One row of the Recover unsaved changes dialog (display texts).
    unit*, file*, time*, status*: string
    changed*: bool              ## the file changed on disk (or vanished) since

  HistoryAction* = enum
    ## What the Local History window does with one version.
    haOpen         ## a read-only tab of the version
    haCompare      ## compare the version with the current buffer
    haRestore      ## the version replaces the editor's text (one undo step, unsaved)
    haSaveCopy     ## write the version beside the original

  UndoBranchAction* = enum
    ## What the Undo Branches window does with one branch.
    ubPreview      ## compare the branch with the current text
    ubRestore      ## the branch replaces the editor's text (one undo step, unsaved)

  BranchRow* = object
    ## One undo branch in the Undo Branches window (display texts).
    time*, lines*, change*, note*: string

  HistoryRow* = object
    ## One version in the Local History window (display texts).
    time*, file*, size*: string

  ActResult* = tuple[ok: bool, msg: string]
    ## The answer of a dialog action: `ok` false when nothing was done; `msg`
    ## for the dialog's status line.

  EditKey* = tuple[code, design, gen, text, pending: int]
    ## `UnitEditor.changeKey`.

  RecoveryDoc* = object
    ## The recovery state of one open editor (`recoverycmds`).
    known*: bool                ## `seen` holds a key
    seen*: EditKey              ## the last key noticed (a change restarts the pause)
    written*: EditKey           ## the key of the copy on disk
    hasCopy*: bool              ## a copy of this editor is on disk
    unit*: string               ## the unit name its copy was written under
    isFolder*: bool             ## true when the copy belongs to a folder-backed workspace
    retired*: seq[string]       ## earlier names of the unit whose copies go once the copy under
                                ## the current name is durable (a rename keeps the old one till then)
    adopted*: seq[RecoveryManifest]  ## copies of ended sessions restored into it
    failures*: int              ## writes that failed in a row
    retryAt*: float             ## no write before this (monotonic seconds) after a failure
    reported*: bool             ## the failure was said (once, until a write works)
    changedAt*: float           ## when `seen` was noticed (monotonic seconds)
    dirtySince*: float          ## when the first change after the last copy was noticed (0 = none)
    baseStamps*: tuple[nim, nfm: string]  ## the editor's disk stamps `nimBase`/`formBase` belong to
    nimBase*, formBase*: DiskState        ## the files on disk when editing began

  RecoveryIdeState* = object
    docs*: Table[UnitEditor, RecoveryDoc]
    lastTick*: float            ## when the idle hook last looked (monotonic seconds)
    timer*: Timer               ## wakes the idle loop while a copy is due (off otherwise)
    quitting*: bool             ## the IDE is closing normally: no more copies
    clock*: proc(): float       ## monotonic seconds (tests replace it)
    pauseDelay*: float          ## seconds without typing before a copy (2.0)
    maxDelay*: float            ## at least this often while typing goes on (30.0)
    lastError*: string          ## the last write error said (said once)
    session*: string            ## this window's session id ("" before its first copy)
    sessionDir*: string         ## the folder the session marker is in
    nextGen*: int               ## the generation of the session's next copy
    cursor*: int                ## the editor the next tick looks at first (round robin)
    storeWarned*: bool          ## a link in the store was said (once)
    adopter*: string            ## this window's id in adopted marks ("" before the first)

  WatchedState* = tuple[msgs, units: int, state: BuildState, prop: string,
                        hasSel, designer: bool]

  LspDoc* = object
    ## An open editor as the language server knows it (see `lspcmds`).
    ed*: UnitEditor
    file*: string               ## its `.nim`, normalized
    sent*: int                  ## the model version the server has
    seen*: int                  ## the last version noticed (a change restarts the delay)
    changedAt*: float           ## when `seen` was noticed (`epochTime`)

  LspIdeState* = object
    ## The IDE side of the language server (`lspcmds`); the process is `lspclient`'s.
    autoStart*: bool            ## start it with a project (false in headless tests)
    docs*: seq[LspDoc]
    raw*: Table[string, seq[LspDiag]]    ## what the server sent, unfiltered, by normalized file
    suppressed*: Table[string, string]   ## the designer names hidden from each file's `raw` (a signature)
    diags*: Table[string, seq[LspDiag]]  ## the same after the filters (what is drawn)
    live*: Table[string, seq[Message]]   ## the same as shown (filtered, 1-based UTF-8 columns)
    caretSaid*: string          ## the line diagnostic last said in the status bar

  BuildPhase* = enum
    ## One state instead of a handful of flags. The `...ForRun` phases start the
    ## program when the build succeeds; the `Retry` ones are the second build
    ## after the automatic import fix (it never runs a third time).
    bpIdle, bpCompiling, bpCompilingForRun, bpRetrying, bpRetryingForRun, bpChecking, bpRunning, bpTesting

  BuildProfileSnapshot* = object
    ## Snapshot of the profile that was last run, used by Rerun Last to detect
    ## whether that profile was edited or renamed since its last run.
    id*, name*, exePath*, fingerprint*: string

  GitChangesPendingOp* = object
    ## Active or queued stage/unstage mutation tracked on the UI thread for
    ## per-path deduplication and toolbar/menu state.
    opId*: int
    isStage*: bool
    repoRoot*: string
    paths*: seq[string]

  IdeForm* = ref object of Form
    when not defined(nimradNoAi):
      ai*: AgentBackend
      chat*: ChatPanel
      pnlChat*: DockPanel
      viewMenu*, chatItem*: MenuItem
      chatJob*: AcpJob
      googleJob*: AcpJob           ## The last one in Antigravity's folder, owned by its starter.
      chatTimer*: Timer
      chatId*: RequestId
      aiTeam*: RootRef             ## The orchestrated job, owned by `aiteam`.
      when defined(linux):
        mcpClient*: LocalClient
        mcpTimer*: Timer
        mcpProject*: Project
        mcpRoot*: string
        mcpTrust*: seq[FolderTrust]
        askMcp*: proc(details: string): bool
      askAgentLaunch*, askVerification*: proc(details: string): bool
      openLink*: proc(url: string): bool  ## Default: the system's browser.
      askKey*: proc(origin: string, key: var string): bool
      askSetup*: proc(service, key, budget: string): tuple[ok: bool, key, budget: string]
        ## `key` explains the key field and is empty when none is needed.
      aiLedger*: AiLedger          ## survives disabling, so a budget cannot be reset by it
      verifyingBuild*: bool
      cancelVerification*: proc()
      openAiOptions*: proc()      ## Tools > Options at the AI page
      verifyTask*: proc(tests: bool, valid: proc(): bool): bool
      fixItem*, designItem*, codeItem*: MenuItem
      # Set only while AI is enabled, so editing costs one nil check otherwise.
      aiInline*: RootRef           ## Suggestions in the editor, owned by `aiinline`.
      inlineKey*: proc(ed: UnitEditor, key: var Key, shift: ShiftState)
      inlineEdit*, inlineCaret*: proc(ed: UnitEditor)
      inlineLeave*: proc()        ## The code view is left or about to be freed.
      askPlan*: proc(details: string): bool
      reviewPicture*: proc(encoded, about: string): bool
        ## Base64 of the picture that would be sent.
      reviewDesignProposal*: proc(before, after, summary, codeDiff: string): string
      aiCheckpoint*: ChangeBatch
    settings*: Settings
    trustUnknown*: bool        ## folders without an answer count as trusted (only in test builds)
    settingsFile*: string
    project*: Project
    projectLock*: ProjectLock
    projectLockDir*: string    ## where project lock files live (defaultLockDir(); tests override)
    acts*: IdeActions
    ideIcons*: ImageList
    palIcons*: ImageList
    palIndex*: Table[string, int]
    menu*: MainMenu
    designerMenu*: PopupMenu
    codeMenu*: PopupMenu
    hintLayer*: Control        ## the keyboard hints (`hintscmds`), made on first use
    recentMenu*: MenuItem
    profileMenu*: MenuItem
    profileCombo*: ComboBox
    profileComboIds*: seq[string]
    profileComboSyncing*: bool
    profileTargetLabel*: Label
    settingsFailed: bool       ## the last write of the settings file failed (said once)
    palette*: ComponentPalette
    viewSwitch*: SegmentedControl
      ## the toolbar's `Design | Code` switch of the active form unit
    viewSwitchSyncing*: bool    ## `viewSwitch` is being set by code (no `onChange` action)
    onCodeEdit*: proc(ed: UnitEditor)    ## hook for auto-popup code completion
    onCancelAutoComplete*: proc()        ## cancels pending auto-completion on tab switch
    site*: DockSite
    pnlTree*, pnlInspector*, pnlProject*, pnlMessages*, pnlEditors*, pnlTodo*, pnlGitChanges*, pnlTerminal*, pnlClipboard*, pnlExplorer*, pnlPalette*: DockPanel
    objTree*: TreeView
    inspector*: ObjectInspector
    projectTree*: ProjectTree
    messages*: MessagesPanel
    todo*: TodoPanel
    gitChanges*: GitChangesPanel
    terminal*: TerminalPanel
    clipboard*: ClipPanel
    explorer*: CodeExplorer
    outlineEd*: UnitEditor      ## whose declarations the Code Explorer shows
    outlineVersion*: int        ## the text version it was made from
    outlineSeen*: int           ## the last version noticed (a change restarts the delay)
    outlineChanged*: float      ## when `outlineSeen` was noticed (`epochTime`)
    outlineDelay*: float        ## seconds without edits before editor scans and Code Explorer (0.3)
    pendingScans*: Table[UnitEditor, MonoTime]  ## time of the last edit, by open tab
    diskCheckDelay*: float      ## seconds between fallback polls of open files (2.0; 0 = every idle)
    safetyPollDelay*: float     ## slow safety poll interval (seconds) while OS file watching is active (30.0)
    lastDiskCheck*: float       ## when they were last looked at (`epochTime`)
    fileWatchActive*: bool      ## true when dmon is actively watching the open project directory
    watchDebounceMs*: int       ## burst coalesce delay (ms) before running `checkDiskChanges`
    watchDebounceTimer*: Timer  ## single-shot debounce timer for watcher bursts
    diskPollTimer*: Timer       ## periodic fallback / slow safety poll timer
    watchPendingPaths*: seq[string]  ## normalized absolute paths awaiting debounce flush
    watchPendingAll*: bool      ## burst overflowed or git state changed: check all open editors
    watchPendingGit*: bool      ## `.git/` ref/HEAD changed: also refresh git branch indicator
    watchFirstEventAt*: float   ## `epochTime` of first event in current debounce window (0 = none)
    watchDeferred*: bool        ## watcher batch arrived while compiling or inside a modal disk check
    checkingDiskChanges*: bool  ## re-entrancy guard around `checkDiskChanges`
    diskCheckRuns*: int         ## total disk-check passes executed (for tests/diagnostics)
    todoDirty*: bool            ## the To-Do List is out of date (shown again at the next idle)
    gitChangesDirty*: bool      ## the Git Changes panel is out of date (refreshed at next idle when visible)
    gitIndexPath*: string       ## the index file of the repository the panel last showed
    gitIndexStamp*: string      ## its size/time when that status was requested
    gitIndexPolledAt*: float    ## monotonic seconds of the last index look (0 = never)
    gitChangesGen*: int         ## monotonic generation invalidating stale Git Changes worker replies
    gitChangesClosed*: bool     ## true once the IDE window is closing/closed; suppresses late updates
    gitChangesStatusInFlight*: bool   ## true while an async Git Changes status refresh is in flight
    gitChangesStatusReqId*: int       ## worker reqId of the latest status refresh for this IDE
    gitChangesDiffInFlight*: bool     ## true while an async Git Changes diff load is in flight
    gitChangesDiffReqId*: int         ## worker reqId of the latest diff load for this IDE
    gitChangesOpsInFlight*: int       ## count of active/queued stage or unstage mutations
    gitChangesPendingOps*: seq[GitChangesPendingOp] ## active/queued mutations for per-path dedup
    gitChangesBatchUnsaved*: seq[string] ## unsaved paths warned during current uninterrupted stage burst
    gitChangesExe*: string      ## optional Git executable override ("" = "git"; used by tests)
    gitChangesTimeoutMs*: int   ## optional Git timeout override in ms (<= 0 = default; used by tests)
    pages*: PageControl
    status*: StatusBar
    notice*: Toast               ## the pop-up of `notify` (nil until the first one)
    lastCaretEd: UnitEditor
    lastCaretLine, lastCaretCol: int
    editors*: seq[UnitEditor]
    steppingHistory*: bool
    changeHistory*: seq[ChangeBatch]  ## coordinated undo, in application order
    historyDialogs*: int        ## open "forget step" dialogs; see `whenHistoryIdle`
    afterHistoryDialog*: seq[proc()]  ## work deferred until those dialogs close
    sheets*: seq[TabSheet]
    bound*: UnitEditor
    defaultLayout*: string
    treeSig*: string
    treeOwner*: UnitEditor      ## whose components the Object TreeView shows
    treeDirty*: bool            ## the components of the bound form changed
    actionsDirty*: bool         ## something the action states depend on changed
    watched*: WatchedState
      ## what changes without an event of ours (messages, project)
    treeComps*: seq[Component]
    treeNodes*: seq[TreeNode]
    syncingTree*: bool
    buildPhase*: BuildPhase     ## what the build controller is doing (see `buildcontroller`)
    failedPhase*: BuildPhase    ## the phase of the last build that failed (what a fix repeats)
    buildForce*: bool           ## the build in progress ignores the up-to-date state (`-f`)
    buildStart*: float
    buildProfileConfig*: BuildProfile ## profile as it was when the build started (the automatic import retry builds this, not a later edit)
    buildProfileId*: string     ## profile ID captured when the active build started
    buildProfileName*: string   ## profile display name captured at build start
    buildProfileFingerprint*: string  ## profile config fingerprint captured at build start
    buildProfileRunArgs*: seq[string] ## structured run arguments captured at build start
    buildProfileWorkDir*: string      ## working directory captured at build start
    buildMainFile*: string            ## effective main file relative path captured at build start
    buildMainPath*: string            ## effective main file absolute path captured at build start
    buildExePath*: string             ## effective executable path captured at build start
    lastRunProfileSnapshot*: BuildProfileSnapshot  ## last profile run in this session
    lastExitCode*: int          ## exit code of the program that ran last
    lastBuildOk*: bool
    lastBuildInfo*: string
    buildCount*: int
    lsp*: LspIdeState           ## the language server's documents and diagnostics (`lspcmds`)
    recovery*: RecoveryIdeState ## recovery copies of unsaved work (`recoverycmds`)
    checkOnSavePending*: bool   ## a save asked for Syntax Check (`checkOnSave`; run at the next idle)
    testTree*: TestTree         ## the results of the test explorer (`testcmds`)
    testProject*: Project       ## the project `testTree` was discovered for
    testQueue*: seq[RunSelector] ## files still to run, the next one first
    testCurrent*: RunSelector   ## the file being compiled or run
    testDiscovering*: bool      ## waiting for a scan, possibly with a queued Run
    testAllowed*: proc(): bool  ## Optional grant checked before each queued launch.
    testActive*: bool           ## a test run is going (it ends with the last file)
    testCancelled*: bool
    testParser*: UnittestParser ## the output of the program being run
    testMessages*: MessageParser ## the output of the compile in progress
    testProfile*: BuildProfile  ## the profile of the whole test run
    testStart*: float
    testStageStart*: float
    navHistory*: NavHistory     ## Navigate Back / Forward (`Alt+Left` / `Alt+Right`)
    navSuppress*: bool          ## true while jumping via Back / Forward (do not re-record)
    recentFiles*: RecentFiles   ## MRU list of visited files (`Ctrl+E`)
    breadcrumbsBar*: Panel      ## thin bar above `pages` showing `file › symbol`
    breadcrumbsLabel*: Label    ## clickable trail inside `breadcrumbsBar`
    bcEd*: UnitEditor           ## editor whose breadcrumbs were last computed
    bcLine*, bcVersion*: int
    starterStrip*: Panel
    starterMessagesHidden*: bool  ## only until the first build or project close
    focusedSplit*: UnitEditor     ## tab owning temporary Split focus, nil for ordinary Focus Mode
    focusMode*: bool            ## Maximize Editor / Focus Mode (`Shift+Ctrl+F12`)
    focusSavedPanels*: seq[DockPanel]  ## panels hidden by Focus Mode, fallback if layout restore fails
    focusSavedLayout*: string   ## exact DockSite layout snapshot before entering Focus Mode
    autoCodeLayoutActive*: bool ## true while designer chrome is automatically hidden in a folder workspace
    autoSavedDesignLayout*: string ## base DockSite layout before automatic hiding (not persisted as designLayout)
    gitBranch*: string          ## current git branch of the open project ("" outside git)
    gitDiffs*: Table[UnitEditor, Table[int, GitLineKind]]
    colorSwatches*: Table[UnitEditor, Table[int, Color]]
    occEd*: UnitEditor          ## editor whose occurrences layer was last computed
    occLine*, occCol*, occVersion*: int
    # modal dialogs (replaced by tests)
    askSave*: proc(unitName: string): SaveChoice
    askOverwrite*: proc(text: string): bool
      ## "X changed on disk. Overwrite?"; false = leave the file alone (the save fails)
    askMissing*: proc(unitName: string, files: seq[string]): MissingChoice
      ## "X was removed from disk": Recreate it from the editor, Locate a copy,
      ## Close the tab, or Cancel. Without a hook the answer is Cancel.
    askLocked*: proc(projectName: string, pid: int): bool
      ## "<projectName> is already open in another window (PID <pid>). Open anyway?"
    revealPath*: proc(path: string): RevealResult
      ## Opens the OS file manager on `path` (default: `osshell.revealInFileManager`).
    askTrash*: proc(unitName: string, files: seq[string]): bool
      ## Confirmation dialog before moving a unit's files to the Trash / Recycle Bin.
    askClearAllHistory*: proc(): bool
    askForgetStep*: proc(text, choice: string): bool
      ## A change to several files cannot be undone (redone) together: true
      ## forgets the shared step and steps only this file (`choice` names that
      ## button). Without a hook the step is kept and `text` is shown as an error.
      ## Confirmation before deleting the terminal history of every project.
    askConvertForms*: proc(forms: seq[string], target: string, atOpen: bool): bool
      ## Confirmation before Project > Convert Forms to NIF (the form files, where the old ones go).
    trashPath*: proc(path: string)
      ## Moves `path` to the OS Trash / Recycle Bin (default: `osshell.moveToTrash`).
    showError*: proc(text: string)
    askText*: proc(caption, prompt: string, value: var string): bool
    pickFile*: proc(title: string, filters: seq[(string, string)]): string
    pickFolder*: proc(title: string): string
    pickItem*: proc(title: string, items: seq[string], selected: int): int
      ## A list to choose from; the index, or -1 when cancelled.
    askAlign*: proc(o: var AlignOptions): bool
      ## The Align dialog; false when cancelled.
    askSize*: proc(o: var SizeOptions): bool
      ## The Size dialog; false when cancelled.
    askEditorOptions*: proc(o: var EditorOptions): bool
      ## The Editor Options dialog; false when cancelled.
    askBuildProfiles*: proc(project: Project, profiles: var seq[BuildProfile],
                            activeProfileId: var string,
                            approveOutside: proc(profiles: seq[BuildProfile]): bool): bool
      ## The Manage Build Profiles dialog; false when cancelled. `approveOutside`
      ## lets OK offer the folders outside the project for approval.
    askTrust*: proc(name, dir, parent, above, action: string): TrustAnswer
      ## "Do you trust <dir>?" `parent` is the folder around it that can be trusted
      ## instead ("": none); `above` one that is not trusted and whose
      ## configuration counts in `dir` too ("": none); `action` is what the user wanted to do ("": open it).
      ## Without a hook nothing is trusted.
    askOutsideFolders*: proc(projectName: string, folders: seq[string]): bool
      ## "<project> builds into folders outside its project folder: allow them?"
      ## One line per folder. Without a hook the answer is no.
    optionsInitialPage*: int
      ## Tab index to select when `askEditorOptions` opens (reset after use).
    askFindInFiles*: proc(o: var FindOptions): bool
      ## The Find in Files dialog (starts with the options in `o`); false when cancelled.
    askReplaceInFiles*: proc(o: var FindOptions, replacement: var string): bool
    lastReplacement*: string
    findOptions*: FindOptions    ## what Find in Files was asked last
    askQuickOpen*: proc(initialQuery: string,
                        search: proc(q: string): seq[QuickOpenItem]): tuple[ok: bool, item: QuickOpenItem]
      ## Quick Open (`Ctrl+P`) / Command Palette (`Shift+Ctrl+P`) / File Symbols (`Shift+Ctrl+O`).
    renameGeneration*: int
    reviewChanges*: proc(review: ChangeReview): bool
      ## Only the display data crosses the modal boundary.
    askRename*: proc(oldName: string, newName: var string): bool
      ## Rename Symbol (`F2`) modal dialog; false when cancelled.
    askColor*: proc(initial: Color, chosen: var Color): bool
      ## Color picker dialog for clickable `hex"#rrggbb"` gutter swatches; false when cancelled.
    askOrder*: proc(title: string, items: seq[string]): seq[int]
      ## A list the user puts in order (Move Up, Move Down): the indexes of
      ## `items` in the new order, or empty when cancelled.
    askAnchors*: proc(c: Control, spec: var AnchorEditSpec): bool
      ## Visual Anchor Editor hook (nil uses `showAnchorEditorDialog`).
    askRecover*: proc(rows: seq[RecoverRow], act: proc(i: int, a: RecoverAction): ActResult)
      ## The Recover unsaved changes dialog: the leftover copies, and `act` for
      ## the buttons (row `i` of `rows`). Closing it without choosing keeps the
      ## rest for next time. Without a hook nothing is asked.
    compareGeneration*: int  ## Invalidates late Git comparisons.
    showDiff*: proc(file, caption: string, data: sink LineDiff)
      ## Read-only comparison of a version with the current editor.
    showDiffPair*: proc(title, leftCaption, rightCaption, fileName: string, data: sink LineDiff)
      ## Read-only side-by-side comparison with explicit left/right captions.
    showHistory*: proc(title: string, rows: seq[HistoryRow], act: proc(i: int, a: HistoryAction): ActResult)
      ## The Local History window of one unit: its versions, newest first.
    showBranches*: proc(title: string, rows: seq[BranchRow], act: proc(i: int, a: UndoBranchAction): ActResult)
      ## The Undo Branches window of one editor: its branches, newest first.
    pickSavePath*: proc(title, suggested: string): string
      ## Asks where to write a copy, starting at `suggested`; "" when cancelled. Without
      ## a hook `suggested` is used as it is.

  ProjectOptions* = object
    ## The fields of the Project Options dialog (text as typed).
    outputDir*, flags*, defines*, title*, version*: string
    autoImports*, importAll*: bool

  StatusPart* = enum spState, spBuild, spCaret, spModified, spMessage, spGit

# ------------------------------------------------------------------ helpers

proc refresh*(file: ReviewFile) =
  ## Rebuilds `proposed` and the undo payload once after any number of toggles.
  if file.dirty and file.rebuild != nil:
    file.dirty = false
    file.rebuild(file)

proc setChecked*(file: ReviewFile, index: int, checked: bool, lazy = false) =
  ## -1 selects the whole file. Rename exposes no selectable matches. `changes`
  ## is exact at once; `lazy` leaves `proposed` for the next `refresh`.
  if file.rebuild == nil: return
  if index == -1:
    for m in file.matches.mitems: m.checked = checked
    file.changes = if checked: file.matches.len else: 0
  elif file.matches[index].checked != checked:
    file.matches[index].checked = checked
    file.changes += (if checked: 1 else: -1)
  file.dirty = true
  if not lazy: file.refresh()

func totalChanges*(review: ChangeReview): int =
  for f in review.files: result += f.changes

func canApply*(review: ChangeReview): bool =
  review.warning.len == 0 and review.totalChanges > 0

proc defaultProjectsDir*(): string = getHomeDir() / "nimvcl-projects"

proc say*(ide: IdeForm, text: string) =
  ide.status.panels[ord spMessage].text = text

proc notify*(ide: IdeForm, text: string, kind = tkInfo) =
  ## A pop-up above the right end of the status bar that goes away by itself: for
  ## what should not be missed but needs no answer. The status bar keeps the
  ## text too (`say`), as Options can turn the pop-ups off.
  if not ide.settings.showNotices: return
  if ide.notice == nil:
    ide.notice = newToast(ide)
    ide.notice.duration = 5000
    ide.notice.anchors = {akRight, akBottom}
  let n = ide.notice
  let w = if n.canMeasure: n.measure(text, n.font).w + 44 else: 320'f32
  let width = clamp(w, 200'f32, max(200'f32, ide.clientRect.w - 32))
  n.setBounds(ide.clientRect.w - width - 16, ide.status.top - 36 - 10, width, 36)
  n.show(text, kind)
  n.bringToFront()                 # over the docked panels

proc sayWarning*(ide: IdeForm, text: string) =
  ide.say text
  ide.notify(text, tkWarning)

proc setPart*(ide: IdeForm, part: StatusPart, text: string) =
  if ide.status.panels[ord part].text != text: ide.status.panels[ord part].text = text

proc fail*(ide: IdeForm, text: string) =
  ide.say text
  ide.showError text

proc trySaveProject*(ide: IdeForm, closing = false): bool =
  ## Saves the project file; a failure is reported and gives false.
  if ide.project == nil or ide.project.isFolder(): return true
  try:
    let p = ide.project
    let name = p.filePath.extractFilename
    if closing and p.projectChangedOnDisk:
      # Reopen must be possible without forcing an overwrite of the newer file.
      if not p.projectModified:
        return ide.askOverwrite != nil and ide.askOverwrite(name &
          " changed on disk. Close and keep the disk version?")
      case ide.askSave(name & " (changed on disk)")
      of scCancel: return false
      of scDiscard: return true
      of scSave: discard
    p.save(proc(): bool =
      ide.askOverwrite != nil and ide.askOverwrite(name &
        " changed on disk. Cancel and reopen to load it, or overwrite with this project's settings?"))
    result = true
  except ProjectConflict as e:
    ide.say "Not saved: " & e.msg
  except CatchableError as e:
    ide.fail "Cannot save the project " & ide.project.name & ": " & e.msg

proc activeIndex*(ide: IdeForm): int =
  if ide.editors.len == 0: -1 else: ide.pages.activePageIndex

proc activeEditor*(ide: IdeForm): UnitEditor =
  let i = ide.activeIndex
  if i >= 0 and i < ide.editors.len: ide.editors[i] else: nil

proc editorIndex*(ide: IdeForm, unitName: string): int =
  for i, e in ide.editors:
    if e.unitName == unitName: return i
  -1

proc editorOf*(ide: IdeForm, unitName: string): UnitEditor =
  let i = ide.editorIndex(unitName)
  if i >= 0: ide.editors[i] else: nil

proc busy*(ide: IdeForm): bool = buildState() != bsIdle

proc saveSettings*(ide: IdeForm) =
  ## Writes the settings file. A failure is said once in the status bar (and on
  ## stderr), not in a dialog: settings are written all the time.
  if ideconfig.saveSettings(ide.settings, ide.settingsFile):
    ide.settingsFailed = false
  elif not ide.settingsFailed:
    ide.settingsFailed = true
    let text = "Cannot save the settings file " & ide.settingsFile
    ide.say text
    stderr.writeLine "nimrad: " & text

proc persistProfileState*(ide: IdeForm, modal = true): bool =
  ## Writes the user's own build-profile state (active profile, last-run profile
  ## and its fingerprint) of the open project to the settings file, not the
  ## shared `.nimproj`. A failure is reported (in a dialog when `modal`) and
  ## gives false: the caller must not pretend the state was kept.
  let p = ide.project
  if p == nil: return true
  let snap = ide.lastRunProfileSnapshot
  let mine = snap.id.len > 0 and snap.id == p.lastRunProfile
  # staged: the cached settings change only once the file has them, so a
  # rejected choice cannot leak into a later, unrelated save
  var staged = ide.settings
  staged.rememberProfileState(
    (p.projectKeyPath(), p.activeProfile, p.lastRunProfile,
     if mine: snap.name else: "", if mine: snap.fingerprint else: "", p.approvedDestinations))
  if ideconfig.saveSettings(staged, ide.settingsFile):
    ide.settings = staged
    return true
  let text = "Cannot save the build profile state to " & ide.settingsFile
  ide.say text
  stderr.writeLine "nimrad: " & text
  if modal: ide.showError text
  false

proc folderTrusted*(ide: IdeForm, dir: string): bool =
  ## Whether NimRAD may start programs that read the configuration of `dir`: Git
  ## and the Nim tools run what that configuration names.
  case ide.settings.trustOf(dir)
  of tsTrusted: true
  of tsRestricted: false
  of tsUnknown: ide.trustUnknown

proc fileTrusted*(ide: IdeForm, file: string): bool =
  ## `folderTrusted` for the folder of `file` and, when `file` is a link, for that
  ## of the real file: Nim reads the configuration beside that one.
  ide.folderTrusted(file.folderAbove) and ide.folderTrusted(resolveDestination(file).folderAbove)

proc refusedGitDir*(ide: IdeForm, dir: string): string =
  ## The repository outside `dir` that a `.git` file or link there leads to, when
  ## the user refused it; else "".
  result = ""
  for d in gitConfigDirs(dir):         # the shared repository of a worktree comes last
    if ide.settings.trustOf(d) == tsRestricted:
      result = if d.extractFilename == ".git": d.folderAbove else: d

proc gitAllowed*(ide: IdeForm, dir: string): bool =
  ## Whether Git may run in `dir`.
  ide.folderTrusted(dir) and ide.refusedGitDir(dir).len == 0

proc fileRefused*(ide: IdeForm, file: string): bool =
  ## Whether the user refused the folder of `file`. The language server and
  ## nimsuggest leave such a file alone even in a trusted project. A folder
  ## without an answer is fine for them: the packages the project uses have none.
  file.len > 0 and (ide.settings.trustOf(file.folderAbove) == tsRestricted or
    ide.settings.trustOf(resolveDestination(file).folderAbove) == tsRestricted)

proc programsAllowed*(ide: IdeForm): bool =
  ## Whether the language server, nimsuggest and builds may start for the open
  ## project: its folder is trusted, and that of its main file (which can have
  ## an answer of its own, or lie behind a link).
  ide.project != nil and ide.folderTrusted(ide.project.dir) and
    (not ide.project.hasMainFile() or ide.fileTrusted(ide.project.mainPath))

proc offerOutsideFolders*(ide: IdeForm, list: openArray[BuildProfile]): bool =
  ## When the only thing wrong with the profiles `list` is that they build into
  ## folders outside the project that this user has not approved: asks (once for
  ## all of them) and, when allowed, records the resolved folders in the user's
  ## settings. True when they are approved and the approval is kept; the
  ## folders are checked again, so a collision or another error still blocks.
  let p = ide.project
  if p == nil or ide.askOutsideFolders == nil: return false
  let outs = p.outsideDestinations(list)
  if outs.len == 0: return false
  let paths = outs.mapIt(it.path)
  if p.validateProjectProfiles(list, paths).len > 0: return false    # something else is wrong too
  let lines = outs.mapIt("  " & it.path.replace('\\', '/') & "  (" & it.what & " of " & it.profile & ")")
  if not ide.askOutsideFolders(p.name, lines): return false
  let before = p.approvedDestinations
  p.approvedDestinations = (before & paths)
  p.pruneApprovedDestinations(list, MaxApprovedFolders)      # never drops a folder `list` uses
  let stillWrong = p.validateProjectProfiles(list)
  if stillWrong.len > 0:
    p.approvedDestinations = before
    ide.say "Cannot allow these folders: " & stillWrong
    ide.showError "Cannot allow these folders: " & stillWrong
    return false
  if not ide.persistProfileState(modal = true):
    p.approvedDestinations = before                # not kept: nothing was approved
    return false
  p.refreshBlockedNotice()
  ide.say "Allowed builds into " & paths.join(", ")
  true

proc isDark*(ide: IdeForm): bool = ide.settings.theme == "dark"

proc editorFont*(ide: IdeForm): FontSpec =
  result = currentTheme().monoFont
  if ide.settings.editorFontFamily.len > 0: result.family = ide.settings.editorFontFamily
  result.size = ide.settings.editorFontSize.float32

proc defaultEditorOptions*(): EditorOptions =
  ## What a fresh install has (the Options dialog's Reset Defaults).
  EditorOptions(fontFamily: "", fontSize: DefaultFontSize, tabWidth: DefaultTabWidth,
                insertSpaces: true, lineNumbers: true)

proc applySyntaxColors*(code: CodeEdit, schemeId: string,
                        overrides: Table[string, TokenOverride]) =
  ## The color scheme `schemeId` (with `overrides`) for one code view; "default"
  ## without overrides follows the theme (no own styles, the theme's background).
  let r = resolveScheme(schemeId, currentTheme(), overrides)
  if r.useThemeBg and overrides.len == 0:
    code.clearSyntaxStyles()
    code.parentColor = true
  else:
    code.setSyntaxStyles(r.styles)
    if r.useThemeBg:
      code.parentColor = true
    else:
      code.color = r.bg
      code.parentColor = false

proc applyEditorOptions*(ide: IdeForm, ed: UnitEditor) =
  ## The font, tab width, tab key, gutter, display flags and syntax colors of
  ## the settings for one code editor.
  let s = ide.settings
  let code = ed.code
  code.font = ide.editorFont
  code.tabWidth = s.editorTabWidth
  code.insertSpaces = s.editorInsertSpaces
  code.showLineNumbers = s.editorLineNumbers
  code.showIndentGuides = s.editorShowIndentGuides
  code.showWhitespace = s.editorShowWhitespace
  code.highlightCurrentLine = s.editorHighlightCurrentLine
  code.highlightBrackets = s.editorHighlightBrackets
  code.folding = s.editorCodeFolding
  code.showMinimap = s.editorShowMinimap
  code.stickyScroll = s.editorStickyScroll
  code.ensureTrailingNewline = s.editorEnsureTrailingNewline
  applySyntaxColors(code, s.colorScheme, s.tokenOverrides)
  ed.setSplitCodeLeft(s.splitCodeLeft)
  let ft = ed.formText                     # the form file's text: font and tabs only
  if ft != nil:
    ft.font = ide.editorFont
    ft.tabWidth = s.editorTabWidth
    ft.insertSpaces = s.editorInsertSpaces
    ft.showLineNumbers = s.editorLineNumbers
    applySyntaxColors(ft, s.colorScheme, s.tokenOverrides)

proc applyEditorFont*(ide: IdeForm) =
  ## Applies the editor settings to every open editor and to the program Output.
  for e in ide.editors: ide.applyEditorOptions e
  ide.messages.output.font = ide.editorFont
  if ide.terminal != nil: ide.terminal.setFont(ide.editorFont)
  if ide.clipboard != nil:
    ide.clipboard.preview.font = ide.editorFont
    applySyntaxColors(ide.clipboard.preview, ide.settings.colorScheme, ide.settings.tokenOverrides)

proc updateCaption*(ide: IdeForm) =
  ide.caption = AppName & (if ide.project != nil: " - " & ide.project.name else: "") &
                (if ide.buildPhase == bpRunning: " [Running]" else: "")

proc isMainEditor*(ide: IdeForm, ed: UnitEditor): bool =
  ## The editor of the program file (it is not a unit of the project).
  ide.project != nil and not ide.project.isFolder() and ed != nil and ed.project != nil and
    ed.project != ide.project and ed.project.mainPath == ide.project.mainPath

func shortestTail*(path: string, others: openArray[string]): string =
  ## The file name of `path` with as many parent folders as it takes to differ
  ## from `others` (`/w/src/gui.nim` beside `/w/tests/gui.nim` is `src/gui.nim`).
  ## Full paths with `/`; `path` itself may be among `others`.
  var start = path.rfind('/') + 1
  while start > 1:
    let tail = path.substr(start - 1)              # with its "/": "gui.nim" is no tail of "a-gui.nim"
    if not others.anyIt(it != path and it.endsWith(tail)): break
    start = path.rfind('/', last = start - 2) + 1
  path.substr(start)

proc tabPath(ide: IdeForm, ed: UnitEditor): string =
  ## The full path of the file a tab is named after; "" when the tab has a name
  ## of its own (a unit of a project, a kept version, the tutorial).
  result = ""
  if ed.isExternal:
    if ed.unitName.endsWith(ed.externalPath.extractFilename & " [RO]"):
      result = ed.externalPath
  elif ide.project != nil and ide.project.isFolder():
    result = ide.project.rootDir / ed.unitName
  when DirSep != '/': result = result.replace(DirSep, '/')

proc tabCaption(ide: IdeForm, ed: UnitEditor, paths: openArray[string]): string =
  let path = ide.tabPath(ed)
  (if path.len > 0: shortestTail(path, paths)
   elif ide.isMainEditor(ed): ide.project.mainFile.extractFilename
   else: ed.unitName) &
    (if (if ed.isExternal: path.len > 0 else: ed.notUtf8): " [RO]" else: "") &
    (if ed.modified: "*" else: "")

proc tabCaption*(ide: IdeForm, ed: UnitEditor): string =
  ide.tabCaption(ed, ide.editors.mapIt(ide.tabPath(it)))

proc updateTabs*(ide: IdeForm) =
  let paths = ide.editors.mapIt(ide.tabPath(it))
  for i, e in ide.editors:
    let cap = ide.tabCaption(e, paths)
    if ide.sheets[i].caption != cap: ide.sheets[i].caption = cap

proc updateStatus*(ide: IdeForm) =
  let ed = ide.activeEditor
  if ed != nil and not (ed.isForm and ed.designerVisible):
    let p = ed.activeCode.caretPos
    if ide.lastCaretEd != ed or ide.lastCaretLine != p.line or ide.lastCaretCol != p.col:
      ide.lastCaretEd = ed
      ide.lastCaretLine = p.line
      ide.lastCaretCol = p.col
      ide.setPart(spCaret, $(p.line + 1) & ": " & $(p.col + 1))
  else:
    if ide.lastCaretEd != nil:
      ide.lastCaretEd = nil
      ide.lastCaretLine = -1
      ide.lastCaretCol = -1
    ide.setPart(spCaret, "")
  ide.setPart(spModified, if ed != nil and ed.modified: "Modified" else: "")

proc displayedTargetExe*(ide: IdeForm): string =
  ## Exact target executable currently shown beside Run in the toolbar.
  if ide.profileTargetLabel != nil: parseMnemonic(ide.profileTargetLabel.caption).text else: ""

proc displayedProfileLabel*(ide: IdeForm): string =
  ## Active profile label currently shown in the toolbar selector.
  if ide.profileCombo != nil and ide.profileCombo.itemIndex >= 0 and
     ide.profileCombo.itemIndex < ide.profileCombo.items.count:
    ide.profileCombo.items[ide.profileCombo.itemIndex]
  else: ""

proc unitOfFile*(ide: IdeForm, file: string): string =
  ## The unit whose `.nim` is `file` ("" when it is not a unit of the project);
  ## the program file gives the program's editor name.
  if ide.project == nil: "" else: ide.project.unitOfFile(file)
