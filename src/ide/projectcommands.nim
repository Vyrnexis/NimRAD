## What the user does to the project: open, create, close, add and remove
## units and fonts, options, run parameters, rename. The procs work on the
## model and tell the window to refresh; the dialogs come from the hooks.

import nimvcl
when not defined(nimradNoAi): import ./aichat
from nimvcl/dsl/props import removeStandIns
import std/[options, os, sets, strutils, sequtils]
when defined(posix): import std/posix
import ./[testmodel, buildcheck, cmdargs, terminalpanel, project, projecttree, folderproject, formfile, icons, ideconfig, messagespanel, uniteditor, mainfile,
          ideform, ideeditors, lspcmds, codecmds, projlock, nimsuggest, osshell, navhistory, recentfiles,
          recoverycmds, restorecmds, fileio, findinfiles, trustcmds]

proc pathDefinitelyMissing*(path: string): bool =
  ## True only when `path` genuinely does not exist; returns false when it
  ## exists or cannot be inspected due to permissions, so recent history is kept.
  if path.len == 0: return true
  if fileExists(path) or dirExists(path): return false
  try:
    discard getFileInfo(path, followSymlink = true)
    false
  except OSError as e:
    when defined(posix):
      e.errorCode == ENOENT.cint or e.errorCode == ENOTDIR.cint
    elif defined(windows):
      e.errorCode == 2'i32 or e.errorCode == 3'i32
    else:
      true

proc lockDir(ide: IdeForm): string =
  if ide.projectLockDir.len > 0: ide.projectLockDir else: defaultLockDir()

proc acquireLock(ide: IdeForm, path: string, lock: var ProjectLock) =
  try:
    if not tryAcquire(path, lock, ide.lockDir):
      ide.say "Cannot lock project: another instance holds the lock"
  except CatchableError as e:
    ide.say "Cannot lock project: " & e.msg

proc refuseWhileBusy(ide: IdeForm, what: string): bool =
  ## True (after saying so) while the compiler or the program runs: the build
  ## belongs to the current project, so it must end first (Run > Program Reset).
  result = ide.busy
  if result:
    ide.fail "Cannot " & what & " while a build or program is running; use Program Reset first."

proc rememberOpenUnits*(ide: IdeForm) =
  ## Keeps the open units of the project and the active one in the settings
  ## (not in the `.nimproj`), for the next time it is opened.
  if ide.project == nil: return
  var units: seq[string] = @[]
  var views: seq[ViewMode]
  for e in ide.editors:
    if e.isExternal: continue     # read-only files outside the project are not remembered
    units.add e.unitName
    if e.isForm and e.hasDesigner:
      let mode = if e.splitView: "split"
                 elif e.codeShown and not e.designerVisible: "code"
                 else: "design"
      views.add (e.unitName, mode)
  let a = ide.activeEditor
  ide.settings.rememberSession(ide.project.projectKeyPath(), units,
                               if a != nil and not a.isExternal: a.unitName else: "", views)
  ide.saveSettings()

proc restoreOpenUnits*(ide: IdeForm): bool {.discardable.} =
  ## Opens the units that were open when the project was closed (the ones that
  ## are gone are skipped) and activates the remembered one. False when nothing
  ## was remembered or nothing could be opened.
  let s = ide.settings.sessionOf(ide.project.projectKeyPath())
  let isFolder = ide.project.isFolder()
  for name in s.units:
    if isFolder and resolveContainedPath(ide.project.rootDir, name).len == 0: continue
    let i = ide.project.findUnit(name)
    let path = if i >= 0: ide.project.nimPathOf(ide.project.units[i])
               elif isFolder: ide.project.resolve(name)       # a text file: a unit only once opened
               elif ide.project.hasMainFile() and name == ide.project.mainEditorName:
                 ide.project.mainPath
               else: ""
    if path.len > 0 and fileExists(path):
      let ed = if isFolder: ide.openWorkspaceFile(path) else: ide.openUnit(name)
      if ed == nil: continue
      result = true
      for (u, mode) in s.views:            # how the form was shown last time
        if u != name or not ed.isForm: continue
        case mode
        of "split": discard ed.showSplitView()
        of "code": ed.showCode()
        else: discard
  if result and s.active.len > 0 and ide.editorIndex(s.active) >= 0: discard ide.openUnit(s.active)

proc closeProject*(ide: IdeForm): bool =
  ## Closes the project and its editors (false: cancelled at the save prompt,
  ## or refused while a build or program is running).
  if ide.refuseWhileBusy("close the project"): return false
  ide.cancelTestScan()
  if not ide.trySaveProject(closing = true): return false
  ide.rememberOpenUnits()      # before the editors go
  if not ide.closeAllEditors(): return false
  removeStandIns()             # the next project's `Badge` may be another class
  discard ide.messages.requestSearch()  # invalidate Find Usages and cancel Find in Files
  ide.messages.clearSearchRows()
  ide.testTree = TestTree()
  ide.testProject = nil
  ide.messages.tests.clear()
  ide.recoveryReset()
  resetAutoComplete()
  ide.stopFileWatch()
  ide.stopProjectLsp()
  stopSuggest()                # no nimsuggest outlives its project
  ide.clearGitState()
  ide.navHistory.clear()
  ide.recentFiles.clear()
  if ide.project != nil:
    ide.project.unregisterFonts()
  ide.projectLock.release()
  discard ide.persistProfileState(modal = false)   # the fingerprint of the last run must survive the close
  ide.changeHistory.setLen 0
  when not defined(nimradNoAi): ide.stopChat(clear = true)
  ide.project = nil
  if ide.starterStrip != nil: ide.starterStrip.visible = false
  ide.restoreStarterMessages()
  ide.lastRunProfileSnapshot = BuildProfileSnapshot()
  ide.buildProfileConfig = BuildProfile()
  ide.buildProfileId = ""
  ide.buildProfileName = ""
  ide.buildProfileFingerprint = ""
  ide.buildProfileRunArgs.setLen 0
  ide.buildProfileWorkDir = ""
  ide.buildMainFile = ""
  ide.buildMainPath = ""
  ide.buildExePath = ""
  ide.checkOnSavePending = false
  if ide.terminal != nil: ide.terminal.setHistoryProject("")
  ide.messages.clear()
  ide.refreshProject()
  ide.syncDesignerChrome()
  true

proc rememberProject*(ide: IdeForm) =
  ide.settings.addRecent(ide.project.projectKeyPath())
  ide.saveSettings()
proc openProject*(ide: IdeForm, path: string): bool
proc openFolder*(ide: IdeForm, dir: string): bool
proc openWorkspace*(ide: IdeForm, path: string): bool
proc convertFormsToNif*(ide: IdeForm, atOpen = false): bool

proc isManifestEntry(path: string): bool =
  ## True when a recent entry refers to a `.nimproj` manifest rather than a folder.
  not dirExists(path) and path.toLowerAscii.endsWith(ProjectExt)

proc recentEntryLabel(path: string): string =
  let clean = path.strip(chars = {'/', '\\'}, leading = false)
  let base = if clean.len > 0: clean else: path
  if isManifestEntry(path):
    base.extractFilename.changeFileExt("") & "   " & base.parentDir
  else:
    let tail = base.extractFilename
    let name = if tail.len > 0: tail else: path
    name & "/   " & base.parentDir

proc openHandler(ide: IdeForm, path: string): MenuItemEvent =
  result = proc(s: MenuItem) = discard ide.openWorkspace(path)

proc rebuildRecentMenu*(ide: IdeForm) =
  ## File > Reopen: the recent projects and folders (at most `MaxRecent`), newest first.
  ide.recentMenu.clear()
  if ide.settings.recentProjects.len == 0:
    let none = ide.recentMenu.addItem("(none)")
    none.enabled = false
    return
  for i, path in ide.settings.recentProjects:
    let num = if i < 9: "&" & $(i + 1) else: "1&0"
    let label = recentEntryLabel(path)
    ide.recentMenu.addItem(num & "  " & label.replace("&", "&&"),   # `&&` is a literal `&`, not a mnemonic
                           openHandler(ide, path))

proc activateProject(ide: IdeForm) =
  if ide.terminal != nil: ide.terminal.setHistoryProject(ide.project.dir)
  ide.startProjectLsp()          # the units opened below are sent to it
  ide.messages.clear()
  ide.refreshProject()
  ide.rememberProject()
  ide.rebuildRecentMenu()
  if not ide.restoreOpenUnits():
    if ide.project.isFolder():
      if ide.project.hasMainFile(): discard ide.openWorkspaceFile(ide.project.mainPath)
    elif ide.project.units.len > 0:
      discard ide.openUnit(ide.project.units[0].name)
  ide.syncDesignerChrome()
  if ide.project.isFolder() and ide.pnlProject.state == dpHidden and not ide.focusMode:
    ide.pnlProject.show()        # the file tree is the way into a folder
  ide.refreshGitBranch()
  ide.gitChangesDirty = true
  discard ide.startFileWatch()
  ide.startHistoryCleanup()      # retention, off the UI thread
  ide.offerRecovery()            # what an earlier run that stopped unexpectedly left

proc restoreProfileState(ide: IdeForm) =
  ## Applies the user's own build-profile state (active profile, last-run
  ## profile and its fingerprint) from the settings to the project just opened.
  let p = ide.project
  let st = ide.settings.profileStateOf(p.projectKeyPath())
  ide.lastRunProfileSnapshot = BuildProfileSnapshot()
  p.lastRunProfile = st.lastRun
  p.approvedDestinations = st.approvedOutside
  if st.approvedOutside.len > 0: p.refreshBlockedNotice()   # what this user allowed is known now
  if st.lastRun.len > 0 and st.lastRunFingerprint.len > 0:
    ide.lastRunProfileSnapshot = BuildProfileSnapshot(
      id: st.lastRun, name: st.lastRunName, fingerprint: st.lastRunFingerprint)
  if st.active.len == 0 and p.defaultProfile.len > 0 and p.findProfile(p.defaultProfile) >= 0:
    p.activeProfile = p.defaultProfile             # the project's own start (a migrated release build: Release), for every user
  elif st.active.len > 0:
    if p.findProfile(st.active) >= 0:
      p.activeProfile = st.active
    else:
      let warn = "Active build profile '" & st.active & "' was not found; fell back to Debug."
      p.profileWarning = (if p.profileWarning.len > 0: p.profileWarning & "\n" else: "") & warn
      p.activeProfile = DefaultProfileId
      discard ide.persistProfileState(modal = false)

proc installWorkspace(ide: IdeForm, p: Project): bool =
  ## Shared lock, close, install, preference restore, target resolution and
  ## activation sequence for both `.nimproj` and folder-backed workspaces.
  let ldir = ide.lockDir
  let keyPath = p.projectKeyPath()
  let sameHeld = ide.project != nil and ide.projectLock.isHeld and
    lockFilePath(ide.project.projectKeyPath(), ldir) == lockFilePath(keyPath, ldir)
  var newLock: ProjectLock
  if not sameHeld:
    var lockedByOther = false
    try:
      lockedByOther = not tryAcquire(keyPath, newLock, ldir)
    except CatchableError as e:
      ide.say "Cannot lock project: " & e.msg
    if lockedByOther:
      let pid = lockOwnerPid(keyPath, ldir)
      if ide.askLocked == nil or not ide.askLocked(p.name, pid):
        return false
  ide.refreshTrust()
  if ide.settings.trustOf(p.dir) == tsUnknown and not ide.trustUnknown:
    discard ide.askAboutTrust(p.name, p.dir)       # before anything starts in it
  if not ide.closeProject():
    newLock.release()
    return false
  if sameHeld:
    ide.acquireLock(keyPath, newLock)
  ide.projectLock = newLock
  ide.project = p
  ide.findOptions.scope = if p.isFolder(): fsFolder else: fsUnits

  var mainRes = MainFileResolution()
  if p.isFolder():
    let fs = ide.settings.folderStateOf(keyPath)
    if fs.buildProfiles.len > 0:
      p.buildProfiles = fs.buildProfiles
    if fs.runArgs.len > 0:
      p.runArgs = fs.runArgs
    ide.restoreProfileState()
    mainRes = p.resolveFolderMain(overridePath = fs.mainFile)
    p.applyResolvedMain(mainRes)
    if mainRes.staleOverride:
      ide.settings.setFolderMainFile(keyPath, "")
      ide.saveSettings()
  else:
    ide.restoreProfileState()
    try:
      if p.syncNimCfg(): ide.say "Updated nim.cfg nimvcl path"
    except CatchableError as e:
      ide.say "Cannot update nim.cfg: " & e.msg
    p.registerFonts()

  ide.activateProject()
  if not ide.programsAllowed: ide.messages.addNote(NotTrustedNote, icInfo)

  if p.isFolder() and mainRes.warning.len > 0:
    ide.messages.addNote(mainRes.warning, icWarning)
  if p.profileWarning.len > 0:
    for line in p.profileWarning.splitLines:
      if line.len > 0: ide.messages.addNote(line, icWarning)
    ide.say p.profileWarning.replace("\n", " ")
    # folders outside the project are this user's call: ask now (Compile and Run ask too)
    if ide.offerOutsideFolders(p.profiles):
      ide.messages.addNote("Builds into the approved folders outside the project are allowed.", icInfo)
  elif p.isFolder() and mainRes.warning.len > 0:
    ide.say mainRes.warning
  else:
    ide.say (if not p.isFolder(): "Opened project " & p.name
             elif ide.editors.len == 0: "Opened folder " & p.name & ": double-click a file in Files to open it"
             else: "Opened folder " & p.name)
  if not p.isFolder():
    if p.unitNameWarning.len > 0:
      ide.messages.addNote(p.unitNameWarning, icWarning)
      ide.say p.unitNameWarning
    if p.nfmFormUnits.len > 0:
      # the retired .nfm forms cannot load: offer to convert them now. Declined, the
      # project stays open, the forms show the load error and Project > Convert Forms remains
      discard ide.convertFormsToNif(atOpen = true)
  true

proc openFolder*(ide: IdeForm, dir: string): bool =
  ## Opens an existing directory as a folder-backed workspace (always as a
  ## folder, even when it contains a `.nimproj`). Refused while a build or
  ## program is running.
  if ide.refuseWhileBusy("open a folder"): return false
  var p: Project
  try:
    p = openFolderProject(dir)
  except CatchableError as e:
    let gone = pathDefinitelyMissing(dir)
    if gone:
      ide.settings.removeRecent(dir)
      ide.saveSettings()
      ide.rebuildRecentMenu()
    ide.fail(if gone: "The folder " & dir & " no longer exists; it was removed from the Reopen list."
             else: "Cannot open folder " & dir & ": " & e.msg)
    return false
  ide.installWorkspace(p)

proc openProject*(ide: IdeForm, path: string): bool =
  ## Opens a `.nimproj` (the current project is closed first). Refused while a
  ## build or program is running.
  if ide.refuseWhileBusy("open a project"): return false
  var p: Project
  try:
    p = loadProject(path)
  except CatchableError as e:
    let gone = pathDefinitelyMissing(path)
    if gone:                           # a project that is only unreadable or too new stays in the list
      ide.settings.removeRecent(path)
      ide.saveSettings()
      ide.rebuildRecentMenu()
    ide.fail(if gone: "The project " & path & " no longer exists; it was removed from the Reopen list."
             else: "Cannot open " & path & ": " & e.msg)
    return false
  ide.installWorkspace(p)

proc manifestOwning(file: string): string =
  ## The `.nimproj` beside `file` that has it as a unit or program ("" when none).
  result = ""
  for manifest in walkFiles(file.parentDir / "*" & ProjectExt):
    try:
      if loadProject(manifest).unitOfFile(file).len > 0: return manifest
    except CatchableError: discard        # a broken neighbour does not stop the file from opening

proc openSourceFile*(ide: IdeForm, path: string): bool =
  ## Opens one source file for editing, together with the project it belongs to:
  ## the current one when the file is part of it, else the NimRAD project beside
  ## it, else the folder `workspaceRootOf` finds.
  let file = canonicalPath(path)
  let p = ide.project
  let inCurrent = p != nil and
    (if p.isFolder(): resolveContainedPath(p.rootDir, file).len > 0
     else: p.unitOfFile(file).len > 0)
  if not inCurrent:
    let manifest = manifestOwning(file)
    if manifest.len > 0:
      if not ide.openProject(manifest): return false
    else:
      let root = workspaceRootOf(file)
      if isHomeOrAbove(root):
        ide.fail "Cannot open " & file.extractFilename & " from " & root &
          ": its whole folder would be indexed. Move the file into a folder of its own first."
        return false
      if not ide.openFolder(root): return false
  ide.openWorkspaceFile(file) != nil

proc openWorkspace*(ide: IdeForm, path: string): bool =
  ## Dispatches directories to `openFolder()`, source files to
  ## `openSourceFile()` and `.nimproj` files to `openProject()`.
  if path.len == 0: return false
  if fileExists(path) and isNimSourcePath(path): return ide.openSourceFile(path)
  if dirExists(path) or (not fileExists(path) and not path.toLowerAscii.endsWith(ProjectExt)):
    ide.openFolder(path)
  else:
    ide.openProject(path)

proc nextProjectName(dir: string): string =
  var n = 1
  while dirExists(dir / ("Project" & $n)) or fileExists(dir / ("Project" & $n & ProjectExt)): inc n
  "Project" & $n

proc newApplication*(ide: IdeForm, dir = "", name = ""): bool =
  ## File > New Application: a project with one form. Without `dir` it goes to
  ## `~/nimvcl-projects/ProjectN`. Refused while a build or program is running.
  if ide.refuseWhileBusy("create a project"): return false
  let previous = if ide.project != nil: ide.project.projectKeyPath() else: ""
  if not ide.closeProject(): return false
  var d = dir
  var n = name
  if d.len == 0:
    n = nextProjectName(defaultProjectsDir())
    d = defaultProjectsDir() / n
  else:
    d = normalizedPath(d)             # a trailing separator would leave no name
    if n.len == 0: n = d.extractFilename
  ide.refreshTrust()
  let ownFolder = (not dirExists(d) or toSeq(walkDir(d)).len == 0) and
    ide.configAbove(d).len == 0 and ide.settings.trustOf(d) != tsRestricted
  try:
    ide.project = newApplicationProject(d, n)   # removes what it made when it fails
  except CatchableError as e:
    if previous.len > 0: discard ide.openWorkspace(previous)   # the old workspace stays open
    ide.fail "Cannot create the project: " & e.msg
    return false
  ide.acquireLock(ide.project.projectKeyPath(), ide.projectLock)
  if not ide.folderTrusted(ide.project.dir):
    # everything in it was just written here, unless the folder had files already,
    # one above it, which the tools read too, has a configuration, or it was refused
    if ownFolder: ide.trustFolder(ide.project.dir)
    else: discard ide.askAboutTrust(ide.project.name, ide.project.dir)
  ide.activateProject()
  ide.say "Created project " & ide.project.name & " in " & ide.project.dir
  true

proc undoneNote(failed: seq[string]): string =
  if failed.len > 0: "\nCould not put back: " & failed.join("; ") else: ""

proc createUnitAtomically(ide: IdeForm, make: proc(): ProjectUnit, kind = "form"): UnitEditor =
  ## Creates a unit (`make` adds its files, registers it and edits the main
  ## file), saves the project, refreshes the editors and opens the new tab, as one
  ## step: when any of them fails the files, the main file, the `.nimproj`, the
  ## units and the tabs are as they were, and what could not be put back is
  ## reported.
  let (ok, mainEd) = ide.beforeMainEdit()
  if not ok: return nil
  let p = ide.project
  let snap = p.takeSnapshot(@[p.mainPath])
  var u: ProjectUnit
  var made = false
  try:
    u = make()                               # also imports and creates it in the main file
    made = true
    p.save()
    ide.afterMainEdit(mainEd)
    ide.refreshProject()
    result = ide.openUnit(u.name)
    if result == nil: raise newException(ProjectError, "cannot open " & u.name)
  except CatchableError as e:
    result = nil
    if made:
      let ed = ide.editorOf(u.name)
      if ed != nil: discard ide.closeEditor(ed, promptSave = false)
    let failed = snap.restore(p, if made: @[p.nimPathOf(u), p.nfmPathOf(u)] else: @[])
    ide.afterMainEdit(mainEd)
    ide.refreshProject()
    ide.fail "Cannot create the " & kind & ": " & e.msg & undoneNote(failed)

proc newForm*(ide: IdeForm): UnitEditor =
  ## File > New Form: adds a form unit to the project and opens it.
  if ide.project == nil: return nil
  if ide.project.isFolder():
    ide.fail "New Form is not available for folder workspaces."
    return nil
  let p = ide.project
  ide.createUnitAtomically(proc(): ProjectUnit = p.newFormUnit())

proc newFrameUnit*(ide: IdeForm): UnitEditor =
  ## File > New Frame: adds a frame unit to the project and opens it.
  if ide.project == nil: return nil
  if ide.project.isFolder():
    ide.fail "New Frame is not available for folder workspaces."
    return nil
  let p = ide.project
  ide.createUnitAtomically(proc(): ProjectUnit = p.newFrameUnit(), kind = "frame")

proc newDataModuleUnit*(ide: IdeForm): UnitEditor =
  ## File > New DataModule: adds a non-visual data module unit and opens it.
  if ide.project == nil: return nil
  if ide.project.isFolder():
    ide.fail "New DataModule is not available for folder workspaces."
    return nil
  let p = ide.project
  ide.createUnitAtomically(proc(): ProjectUnit = p.newDataModuleUnit(), kind = "data module")

proc addToProject*(ide: IdeForm, path: string): bool =
  ## Adds an existing `.nim` unit (a form unit when a `.nif` of the same name
  ## sits next to it). A relative `path` is taken from the project's folder.
  if ide.project == nil: return false
  if ide.project.isFolder():
    ide.fail "Add to Project is not available for folder workspaces."
    return false
  let file = if path.isAbsolute: path else: ide.project.dir / path
  let name = file.splitFile.name
  let nfm = file.changeFileExt(NifExt)
  let (ok, mainEd) = ide.beforeMainEdit()
  if not ok: return false
  # one step: the unit, the project file and the main file all change, or none
  # does (a file someone else saved meanwhile is kept, see `restore`)
  let p = ide.project
  let snap = p.takeSnapshot(@[p.mainPath])
  try:
    if file.splitFile.ext != ".nim": raise newException(ProjectError, file & " is not a .nim file")
    if not fileExists(file): raise newException(ProjectError, "no such file: " & file)
    if not validName(name): raise newException(ProjectError, "bad unit name " & name)
    var u: ProjectUnit
    if fileExists(nfm):
      let formType = formTypeOfNfm(nfm)
      if formType.len == 0:
        raise newException(ProjectError, nfm & " is not a readable form file")
      u = ide.project.addUnit(name, file, nfm, true, formType, ide.project.ancestorUnitOf(nfm))
    else:
      u = ide.project.addUnit(name, file)
    p.save()
    let edited = p.addToMain(u)
    if not edited and fileExists(p.mainPath) and not readFile(p.mainPath).hasBlock(ImportsBlock):
      ide.say "The main file has no nimrad markers: import " & name & " there yourself"
    ide.afterMainEdit(mainEd)
    ide.refreshProject()
    discard ide.openUnit(name)
    result = true
  except CatchableError as e:
    let failed = snap.restore(p)
    ide.afterMainEdit(mainEd)
    ide.refreshProject()
    ide.fail "Cannot add " & path & ": " & e.msg & undoneNote(failed)

proc addFontFile*(ide: IdeForm, path: string): bool =
  ## Project > Add Font File: copies the font into `<project>/fonts/`, records it
  ## in the project and makes the main file register it at startup.
  if ide.project == nil: return false
  if ide.project.isFolder():
    ide.fail "Add Font File is not available for folder workspaces."
    return false
  let (ok, mainEd) = ide.beforeMainEdit()
  if not ok: return false
  # one step: the copied file, the project file and the main file all change, or
  # none does (a file someone else saved meanwhile is kept, see `restore`)
  let p = ide.project
  let snap = p.takeSnapshot(@[p.mainPath])
  let fontsDir = p.dir / "fonts"
  let dest = fontsDir / path.extractFilename
  let hadDir = dirExists(fontsDir)
  try:
    let f = p.addFontFile(path)
    p.save()
    let edited = p.syncFontsBlock()
    if not edited and fileExists(p.mainPath) and not readFile(p.mainPath).hasBlock(ImportsBlock):
      ide.say "The main file has no nimrad markers: register " & f.file & " there yourself"
    p.registerFonts()
    ide.afterMainEdit(mainEd)
    ide.say "Added font " & f.family & " (" & f.style & ")"
    result = true
  except CatchableError as e:
    # the copy is this command's own file, removed only while it is still the bytes
    # it wrote (a file someone else made at that name stays); the folder goes too
    # when it made it and nothing else is in it
    var failed: seq[string]
    let kept = p.removeOwnWrite(dest)
    if kept.len > 0: failed.add kept
    failed.add snap.restore(p)
    if not hadDir: discard removeEmptyDir(fontsDir)
    ide.afterMainEdit(mainEd)
    ide.fail "Cannot add " & path & ": " & e.msg & undoneNote(failed)

proc removeFont*(ide: IdeForm, file = ""): bool =
  ## Project > Remove Font: takes a font out of the project, out of the main
  ## file's `fonts` block and out of the project's `fonts` folder (the file is
  ## deleted). Without `file` (as in `Project.fonts`) the font is chosen from a
  ## list, which is also the confirmation. The family is unregistered from
  ## this IDE session (faces still in the project are registered again), so it
  ## leaves the Object Inspector's list; it is gone from the next build too.
  if ide.project == nil: return false
  if ide.project.isFolder():
    ide.fail "Remove Font is not available for folder workspaces."
    return false
  if ide.project.fonts.len == 0:
    ide.say "The project has no fonts"
    return false
  var target = file
  if target.len == 0:
    var labels: seq[string]
    for f in ide.project.fonts: labels.add f.family & " (" & f.style & ")  " & f.file
    let i = ide.pickItem("Remove Font: deletes the file from the project", labels, 0)
    if i < 0 or i >= ide.project.fonts.len: return false
    target = ide.project.fonts[i].file
  let (ok, mainEd) = ide.beforeMainEdit()
  if not ok: return false
  let fontsBefore = ide.project.fonts
  try:
    let f = ide.project.removeFont(target, deleteFile = false)
    ide.project.save()
    ide.project.syncFontsBlock()
    ide.project.deleteFontFile f     # last: a failure above leaves the file where it is
    unregisterFontFamily(f.family)
    ide.project.registerFonts()      # other faces of the family stay
    ide.afterMainEdit(mainEd)
    ide.refreshProject()
    ide.say "Removed font " & f.family & " (" & f.style & ")"
    result = true
  except CatchableError as e:
    ide.project.fonts = fontsBefore
    try:                              # the files agree with the project again
      ide.project.save()
      ide.project.syncFontsBlock()
      ide.afterMainEdit(mainEd)
    except CatchableError: discard
    ide.fail "Cannot remove " & target & ": " & e.msg

proc liveFrameLookup(ide: IdeForm): DescendantLookup =
  proc(name: string): LiveForm =
    let ed = ide.editorOf(name)
    if ed == nil: return (false, "", "")
    let nfm = if ed.isForm: ed.pendingFormText() else: ""
    (true, nfm, ed.code.text)

proc validateUnitRemovable(ide: IdeForm, unitName: string, u: var ProjectUnit): bool =
  let i = ide.project.findUnit(unitName)
  if i < 0: return false
  u = ide.project.units[i]
  if ide.project.isMainForm(u):
    ide.fail "The main form (" & u.formType & ") cannot be removed from the project."
    return false
  let kids = ide.project.inheritorsOf(unitName)
  if kids.len > 0:                         # checked first: the editor stays open
    ide.fail "Cannot remove " & unitName & ": it is the ancestor of " & kids.join(", ") &
             "; remove those forms first."
    return false
  let (hosts, unreadableHosts) = ide.project.frameHostDependencies(unitName, ide.liveFrameLookup())
  if hosts.len > 0:
    ide.fail "Cannot remove " & unitName & ": it is used as a linked frame by " &
             hosts.join(", ") & "; remove those instances and save the hosts first."
    return false
  if unreadableHosts.len > 0:
    ide.fail "Cannot remove " & unitName & ": cannot verify linked frame references in " &
             unreadableHosts.join(", ") & " (unreadable form file)."
    return false
  true

proc removeUnitFromProject(ide: IdeForm, u: ProjectUnit, ed: UnitEditor): bool =
  ## Resolve unsaved edits before removing the unit, but leave the tab open
  ## until the caller has completed any file moves.
  if ed != nil and ed.modified:
    if ide.askSave == nil: return false
    case ide.askSave(u.name)
    of scCancel: return false
    of scSave:
      if not ide.trySave(ed): return false
      ide.updateTabs()
    of scDiscard: discard
  let (ok, mainEd) = ide.beforeMainEdit()
  if not ok: return false
  let p = ide.project
  let snap = p.takeSnapshot(@[p.mainPath])
  try:
    p.removeUnit(u.name, live = ide.liveFrameLookup())
    p.save()
    result = true
    ide.historyUnitRemoved(u.name)
  except CatchableError as e:
    let failed = snap.restore(p)
    ide.fail "Cannot remove " & u.name & ": " & e.msg & undoneNote(failed)
  ide.afterMainEdit(mainEd)
  ide.refreshProject()

proc removeFromProject*(ide: IdeForm, unitName: string): bool =
  ## Takes a unit out of the project (its files stay on disk). The unit that
  ## makes the main form cannot be removed.
  if ide.project == nil: return false
  if ide.project.isFolder():
    ide.fail "Remove from Project is not available for folder workspaces."
    return false
  var u: ProjectUnit
  if not ide.validateUnitRemovable(unitName, u): return false
  let ed = ide.editorOf(unitName)
  if not ide.removeUnitFromProject(u, ed): return false
  ed == nil or ide.closeEditor(ed, promptSave = false)

proc collectUnitFiles(p: Project, u: ProjectUnit): seq[string] =
  let nimPath = p.nimPathOf(u)
  if fileExists(nimPath): result.add nimPath
  if u.isForm:
    let nfmPath = p.nfmPathOf(u)
    if nfmPath.len > 0 and fileExists(nfmPath): result.add nfmPath

proc trashBlocker(p: Project, u: ProjectUnit, files: openArray[string],
                  live: DescendantLookup = nil): string =
  ## Why a file of the unit must not go to the Trash ("" when none must): it is
  ## the program file, the project file, a file another unit still uses, or a
  ## form file referenced by another unit's `frameSource`.
  ## Compared by file identity, whatever the unit's own name says.
  for f in files:
    let key = fileKey(f)
    var why = ""
    if fileKey(p.mainPath) == key: why = "the program file"
    elif fileKey(p.filePath) == key: why = "the project file"
    else:
      for o in p.units:
        if o.name == u.name: continue
        if fileKey(p.nimPathOf(o)) == key or
           (o.nfmPath.len > 0 and fileKey(p.nfmPathOf(o)) == key):
          why = "also used by unit " & o.name
          break
      if why.len == 0 and u.isForm and u.nfmPath.len > 0 and
          fileKey(p.nfmPathOf(u)) == key and p.rootClassOf(u) notin ["Form", "DataModule"]:
        let (hosts, unreadable) = p.frameHostDependencies(u.name, f, live)
        if hosts.len > 0:
          why = "used as a linked frame by " & hosts.join(", ")
        elif unreadable.len > 0:
          why = "cannot verify linked frame references in " & unreadable.join(", ")
    if why.len > 0: return f.extractFilename & " is " & why

proc deleteUnitToTrash*(ide: IdeForm, unitName = ""): bool =
  ## Removes a unit from the project (`.nimproj` and main file) and moves its
  ## existing `.nim` (and the form file of a form unit) files to the OS Trash / Recycle
  ## Bin after user confirmation via `askTrash`. Dirty units prompt `askSave`
  ## (Save and Move via `trySave`, Discard and Move, or Cancel) and keep the
  ## open editor recoverable until the project update and all file moves succeed.
  ## Refused while a build/program is running, and never deletes the main program
  ## file, an external `[RO]` tab, the main form, or an ancestor form that still
  ## has descendants.
  if ide.refuseWhileBusy("delete a unit"): return false
  if ide.project == nil: return false
  if ide.project.isFolder():
    ide.fail "Move Unit to Trash is not available for folder workspaces; use Delete in Project Manager."
    return false
  let target = ide.trashTargetUnit(unitName)
  if target.len == 0: return false
  var u: ProjectUnit
  if not ide.validateUnitRemovable(target, u): return false
  let live = ide.liveFrameLookup()
  let blocked = ide.project.trashBlocker(u, ide.project.collectUnitFiles(u), live)
  if blocked.len > 0:
    ide.fail "Cannot delete " & target & ": " & blocked & "."
    return false
  if ide.askTrash == nil or not ide.askTrash(target, ide.project.collectUnitFiles(u)):
    return false
  let ed = ide.editorOf(target)
  if not ide.removeUnitFromProject(u, ed): return false
  let files = ide.project.collectUnitFiles(u)  # saving may have created a file
  let blockedNow = ide.project.trashBlocker(u, files, live)   # the unit is out of the project now
  if blockedNow.len > 0:
    ide.fail target & " was removed from the project, but its files stay: " & blockedNow & "."
    return false
  var trashErrors, failedFiles: seq[string]
  for f in files:
    try:
      if ide.trashPath != nil: ide.trashPath(f)
      else: moveToTrash(f)
    except CatchableError as e:
      trashErrors.add f.extractFilename & ": " & e.msg
      failedFiles.add f
  if trashErrors.len > 0:
    var remaining: seq[string]
    for f in files:
      if fileExists(f) or f in failedFiles:
        let name = f.extractFilename
        if name notin remaining: remaining.add name
    let targetTrash = when defined(windows): "Recycle Bin" else: "Trash"
    var msg = target & " was removed from the project, but moving files to " & targetTrash &
              " failed: " & trashErrors.join("; ")
    if remaining.len > 0:
      msg.add " (remaining files: " & remaining.join(", ") & ")"
    ide.fail msg
    return false
  if ed != nil:
    discard ide.closeEditor(ed, promptSave = false)
  discard ide.messages.requestSearch()
  ide.messages.clearSearchRows()
  ide.say "Moved " & target & " to Trash"
  true

proc convertFormsToNif*(ide: IdeForm, atOpen = false): bool =
  ## Project > Convert Forms to NIF: every `.nfm` form of the project becomes a
  ## `.nif` (after the user confirms and everything is saved), the `loadForm`
  ## lines and the units' form paths follow, the `.nfm` files go to the Trash and
  ## the project is opened again. All or nothing: when a form does not convert,
  ## nothing changes and the problems are listed in Messages. A form whose
  ## ancestor is a `.nfm` outside the project is reported as a warning (it cannot
  ## load until that ancestor is converted too). `atOpen`: the
  ## question is the one asked when a project with `.nfm` forms is opened.
  if ide.refuseWhileBusy("convert the forms"): return false
  if ide.project == nil: return false
  if ide.project.isFolder():
    ide.fail "Convert Forms to NIF is not available for folder workspaces."
    return false
  let forms = ide.project.nfmFormUnits
  if forms.len == 0:
    ide.say "The project has no .nfm forms"
    return false
  var names: seq[string]
  for u in forms: names.add ide.project.nfmPathOf(u).extractFilename
  let target = when defined(windows): "Recycle Bin" else: "Trash"
  if ide.askConvertForms == nil or not ide.askConvertForms(names, target, atOpen): return false
  let dirty = ide.editors.filterIt(it.modified)          # unchanged units stay as they are
  if not ide.saveEditors(dirty) or not ide.trySaveProject(): return false
  let projectPath = ide.project.filePath
  var res: ConvertResult
  try:
    res = ide.project.convertFormsToNif()
  except CatchableError as e:
    # a failed undo is named by `failedAndRolledBack`: then files may differ from before
    let notUndone = "Could not put back:" in e.msg
    ide.messages.addNote(if notUndone:
        "Convert Forms to NIF failed and could not be fully undone; check these files:"
      else: "Convert Forms to NIF failed; nothing was changed:", icError)
    for line in e.msg.splitLines: ide.messages.addNote("  " & line, icError)
    ide.fail (if notUndone: "Cannot convert the forms, and the change could not be undone completely: "
              else: "Cannot convert the forms: ") & e.msg.splitLines[0] &
             (if notUndone: " (see Messages for the files to check)" else: "")
    return false
  # editors and the project tree hold the old form files: reopen the project
  # (the open units come back)
  if not ide.closeProject() or not ide.openProject(projectPath):
    ide.fail "The forms were converted; reopen the project to see them."
    return false
  var trashErrors: seq[string]
  for f in res.oldFiles:
    try:
      if ide.trashPath != nil: ide.trashPath(f)
      else: moveToTrash(f)
    except CatchableError as e:
      trashErrors.add f.extractFilename & ": " & e.msg
  var msg = "Converted " & $res.converted.len & " form(s) to NIF"
  ide.messages.addNote(msg)
  # nimvcl cannot load a descendant whose ancestor is still a .nfm
  for st in res.stale:
    ide.messages.addNote(st.form & " still names the ancestor " & st.ancestor &
      ", which must be converted too (tools/nfm2nif.nim of nimvcl)", icError)
  if res.stale.len > 0:
    msg.add "; " & res.stale.mapIt(it.form).join(", ") &
            " cannot load until its ancestor outside the project is converted"
  if trashErrors.len > 0:
    for t in trashErrors: ide.messages.addNote("Cannot move to " & target & ": " & t, icError)
    ide.fail msg & "; some .nfm files could not be moved to the " & target & ": " & trashErrors.join("; ")
  else:
    ide.say msg
  true

# options ---------------------------------------------------------------

proc cleanDefine(d: string): string =
  ## `-d:foo`, `--define:foo` and `foo` all name the define `foo`.
  result = d.strip
  for pre in ["--define:", "-d:", "--define=", "-d="]:
    if result.startsWith(pre):
      result = result[pre.len .. ^1]
      break

proc splitDefines*(text: string): seq[string] =
  ## "a b,c=1 -d:d" -> `@["a", "b", "c=1", "d"]`.
  for w in text.replace(',', ' ').splitWhitespace:
    let d = w.cleanDefine
    if d.len > 0 and d notin result: result.add d

proc currentOptions*(ide: IdeForm): ProjectOptions =
  let p = ide.project
  ProjectOptions(outputDir: p.outputDir, flags: p.nimFlags.map(quoteArg).join(" "),
                 defines: p.defines.join(" "), title: p.title, version: p.version,
                 autoImports: p.autoImports, importAll: p.importAll)

proc applyOptions*(ide: IdeForm, o: ProjectOptions) =
  ## Project > Options, after OK: stores the options and saves the project.
  if ide.project == nil: return
  if ide.project.isFolder():
    ide.fail "Project Options is not available for folder workspaces."
    return
  let p = ide.project
  let flags = splitArgs(o.flags)
  var conflict = compilerFlagError(flags)
  if conflict.len == 0: conflict = modeFlagError(flags & splitDefines(o.defines).mapIt("-d:" & it))
  if conflict.len > 0:
    ide.fail conflict
    return
  let modeChanged = p.importAll != o.importAll
  if modeChanged:
    if not ide.saveAll(): return       # unsaved edits go to disk before the files are rewritten
  let snap = if modeChanged: p.takeSnapshot(p.sourceFiles) else: ProjectSnapshot()
  let prevOutputDir = p.outputDir
  let prevNimFlags = p.nimFlags
  let prevDefines = p.defines
  let prevTitle = p.title
  let prevVersion = p.version
  let prevAutoImports = p.autoImports
  let prevImportAll = p.importAll
  proc restoreOptions() =
    p.outputDir = prevOutputDir
    p.nimFlags = prevNimFlags
    p.defines = prevDefines
    p.title = prevTitle
    p.version = prevVersion
    p.autoImports = prevAutoImports
    p.importAll = prevImportAll
  p.outputDir = if o.outputDir.strip.len > 0: o.outputDir.strip else: "build"
  p.nimFlags = flags
  p.defines = splitDefines(o.defines)
  p.title = o.title.strip
  p.version = o.version.strip
  p.autoImports = o.autoImports
  if p.outputDir != prevOutputDir:
    # the base folder decides where every profile without its own output folder builds
    var err = p.validateProjectProfiles(p.profiles)
    if err.len > 0 and ide.offerOutsideFolders(p.profiles):
      err = p.validateProjectProfiles(p.profiles)
    if err.len > 0:
      restoreOptions()
      ide.fail err
      return
  var changed: seq[string]
  if modeChanged:
    p.importAll = o.importAll
    try:
      changed = p.rewriteImports()      # all or nothing
    except CatchableError as e:
      restoreOptions()
      ide.fail "Cannot change the import mode: " & e.msg
      return
    for e in ide.editors: e.reloadFromDisk()
  if not ide.trySaveProject():
    restoreOptions()
    if modeChanged:
      # the sources were rewritten for a mode the project file does not name
      let failed = snap.restore(p)
      for e in ide.editors: e.reloadFromDisk()
      if failed.len > 0:
        ide.fail "Cannot change the import mode; could not put back" & ": " & failed.join("; ")
    return
  if p.outputDir != prevOutputDir:
    discard ide.startFileWatch()
  ide.refreshBuildProfiles()
  if modeChanged:
    ide.say(if p.importAll: "All units import nimvcl (" & $changed.len & " files changed)"
            else: "Units import the prelude and their controls (" & $changed.len & " files changed)")
  else:
    ide.say "Project options saved"

proc runParameters*(ide: IdeForm): string =
  ## The program arguments as one line (as shown by Run > Parameters).
  if ide.project != nil: ide.project.runArgs.map(quoteArg).join(" ") else: ""

proc setRunParameters*(ide: IdeForm, text: string) =
  if ide.project == nil: return
  let args = splitArgs(text)
  if ide.project.isFolder():
    var staged = ide.settings
    staged.setFolderRunArgs(ide.project.projectKeyPath(), args)
    if ideconfig.saveSettings(staged, ide.settingsFile):
      ide.settings = staged
      ide.project.runArgs = args
      ide.say "Run parameters saved"
    else:
      ide.fail "Cannot save run parameters to " & ide.settingsFile
    return
  let prev = ide.project.runArgs
  ide.project.runArgs = args
  if ide.trySaveProject(): ide.say "Run parameters saved"
  else: ide.project.runArgs = prev

proc showRunParameters*(ide: IdeForm) =
  ## Run > Parameters: the command line arguments of the program.
  if ide.project == nil: return
  var v = ide.runParameters
  let ok = ide.askText("Run Parameters", "Parameters:", v)
  if ok: ide.setRunParameters v

# build profiles --------------------------------------------------------

proc switchBuildProfile*(ide: IdeForm): bool {.discardable.} =
  ## Prompts to pick a build profile (favourites listed first with exact
  ## target executable) and switches to it immediately.
  if ide.project == nil or ide.pickItem == nil: return false
  if ide.refuseWhileBusy("switch build profiles"): return false
  let ordered = orderedProfiles(ide.project.profiles)
  if ordered.len == 0: return false
  let activeId = ide.project.activeProfileId
  var labels: seq[string]
  var cur = 0
  for i, prof in ordered:
    let prefix = if prof.favourite: "* " else: ""
    labels.add prefix & prof.name & "   (" & ide.project.profileDisplayExe(prof) & ")"
    if prof.id == activeId: cur = i
  let idx = ide.pickItem("Switch Build Profile", labels, cur)
  if idx < 0 or idx >= ordered.len: return false
  ide.selectBuildProfile(ordered[idx].id)

proc persistProjectBuildProfiles(ide: IdeForm): bool =
  let p = ide.project
  if p == nil: return false
  if p.isFolder():
    var staged = ide.settings
    staged.setFolderBuildProfiles(p.projectKeyPath(), p.buildProfiles)
    if ideconfig.saveSettings(staged, ide.settingsFile):
      ide.settings = staged
      return true
    ide.fail "Cannot save build profiles to " & ide.settingsFile
    return false
  ide.trySaveProject()

proc toggleBuildProfileFavourite*(ide: IdeForm, id: string): bool {.discardable.} =
  ## Pins or unpins profile `id` as a favourite and saves the project (or folder settings).
  if ide.project == nil: return false
  let p = ide.project
  let prevProfiles = p.buildProfiles
  let res = p.toggleProfileFavourite(id)
  if not res.ok:
    ide.fail "Build profile '" & id & "' no longer exists."
    return false
  if not ide.persistProjectBuildProfiles():
    p.buildProfiles = prevProfiles
    ide.refreshBuildProfiles()
    return false
  let prof = p.profileById(id).prof
  ide.refreshBuildProfiles()
  ide.refreshActions()
  ide.say(if res.favourite: "Pinned '" & prof.name & "' as a favourite build profile"
          else: "Unpinned '" & prof.name & "' from favourite build profiles")
  true

proc toggleActiveProfileFavourite*(ide: IdeForm): bool {.discardable.} =
  if ide.project == nil: return false
  ide.toggleBuildProfileFavourite(ide.project.activeProfileId)

proc applyBuildProfiles*(ide: IdeForm, newProfiles: seq[BuildProfile],
                         newActiveId = ""): bool =
  ## Validates and applies updated build profiles and active profile selection,
  ## reporting explicitly when the active profile was deleted and fell back to Debug.
  if ide.project == nil: return false
  if ide.refuseWhileBusy("edit build profiles"): return false
  let p = ide.project
  # the list as given is checked first: normalizing drops an invalid or repeated
  # ID, which would hide the very mistake the user has to be told about
  proc problem(list: seq[BuildProfile]): string =
    result = p.validateProjectProfiles(list)
    if result.len > 0 and ide.offerOutsideFolders(list):
      result = p.validateProjectProfiles(list)
  var err = if newProfiles.len > 0: problem(newProfiles) else: ""
  if err.len > 0:
    ide.fail err
    return false
  let normalized = normalizeBuildProfiles(newProfiles)
  err = problem(normalized)
  if err.len > 0:
    ide.fail err
    return false
  let prevProfiles = p.buildProfiles
  let prevActiveId = p.activeProfileId
  let prevActive = p.activeProfile
  let prevActiveInfo = p.profileById(prevActiveId)
  var targetActive = if newActiveId.len > 0: newActiveId else: prevActiveId
  if not normalized.anyIt(it.id == targetActive):
    targetActive = DefaultProfileId
  # the previous active profile vanished, whether the dialog or this call picked the
  # new one: say so (the dialog already falls back to Debug on its own)
  var fallbackNotice = ""
  if not normalized.anyIt(it.id == prevActiveId):
    let oldLabel = if prevActiveInfo.found: prevActiveInfo.prof.name else: prevActiveId
    let newName = normalized.filterIt(it.id == targetActive)[0].name
    fallbackNotice = "Active profile '" & oldLabel & "' was removed; switched to " & newName & "."
  let prevRetired = p.retiredProfileIds
  p.retireProfileIds(removedProfileIds(prevProfiles, normalized))
  p.buildProfiles = normalized
  p.activeProfile = targetActive
  if not ide.persistProjectBuildProfiles():
    p.buildProfiles = prevProfiles
    p.activeProfile = prevActive
    p.retiredProfileIds = prevRetired
    ide.refreshBuildProfiles()
    return false
  # the shared definitions are saved; the personal active choice goes to the user settings
  let stateSaved = ide.persistProfileState()
  ide.refreshBuildProfiles()
  ide.refreshActions()
  if not stateSaved: return false
  if fallbackNotice.len > 0:
    let active = p.activeBuildProfile
    let msg = fallbackNotice & " (" & p.profileDisplayExe(active) & ")"
    ide.messages.addNote(msg, icInfo)
    ide.say msg
  else:
    let active = p.activeBuildProfile
    ide.say "Build profiles saved (" & active.name & ": " & p.profileDisplayExe(active) & ")"
  true

proc deleteBuildProfileCommand*(ide: IdeForm, id: string): bool {.discardable.} =
  ## Deletes custom profile `id`, handling active-profile fallback explicitly.
  if ide.project == nil: return false
  if ide.refuseWhileBusy("delete a build profile"): return false
  if isBuiltinProfileId(id):
    ide.fail "Built-in profiles (Debug, Release) cannot be deleted."
    return false
  let found = ide.project.profileById(id)
  if not found.found:
    ide.fail "Build profile '" & id & "' no longer exists."
    return false
  var remaining = ide.project.profiles.filterIt(it.id != id)
  ide.applyBuildProfiles(remaining, ide.project.activeProfileId)

proc manageBuildProfiles*(ide: IdeForm): bool {.discardable.} =
  ## Project > Build Profiles... / Run > Build Profile > Manage Build Profiles...
  if ide.project == nil or ide.askBuildProfiles == nil: return false
  if ide.refuseWhileBusy("edit build profiles"): return false
  var draft = ide.project.profiles
  var activeId = ide.project.activeProfileId
  let approve = proc(list: seq[BuildProfile]): bool = ide.offerOutsideFolders(list)
  if not ide.askBuildProfiles(ide.project, draft, activeId, approve): return false
  ide.applyBuildProfiles(draft, activeId)

# units and forms -------------------------------------------------------

proc chooseUnit(ide: IdeForm, title: string, formsOnly: bool, excludeFrames = false): string =
  ## Asks which unit to open from the list; "" when cancelled. The program
  ## file comes first in the Units list and is returned by its editor name.
  var names, labels: seq[string]
  if not formsOnly and not ide.project.isFolder():
    names.add ide.project.mainEditorName
    labels.add ide.project.name & " (program)"
  for u in ide.project.units:
    if formsOnly and not u.isForm: continue
    if excludeFrames and (ide.project.isFrame(u) or ide.project.isDataModule(u)): continue
    names.add u.name
    labels.add(if u.isForm: u.name & " (" & u.formType & ")" else: u.name)
  if names.len == 0: return ""
  var cur = 0
  let ed = ide.activeEditor
  if ed != nil: cur = max(names.find(ed.unitName), 0)
  let i =
    ide.pickItem(title, labels, cur)
  if i >= 0 and i < names.len: names[i] else: ""

proc viewUnits*(ide: IdeForm, formsOnly = false): UnitEditor =
  ## View > Units... (Ctrl+F12) and View > Forms... (Shift+F12): choose, open.
  if ide.project == nil: return nil
  let n = ide.chooseUnit(if formsOnly: "View Form" else: "View Unit", formsOnly)
  if n.len > 0: result = ide.openUnit(n)

proc newInheritedForm*(ide: IdeForm, ancestor = ""): UnitEditor =
  ## File > New Inherited Form...: asks which form of the project to inherit
  ## from (`ancestor`, a unit name, skips the question), adds the descendant
  ## unit and opens it.
  if ide.project == nil: return nil
  if ide.project.isFolder():
    ide.fail "New Inherited Form is not available for folder workspaces."
    return nil
  var anc = ancestor
  if anc.len == 0:
    if ide.project.formUnits.len == 0:
      ide.fail "The project has no form to inherit from."
      return nil
    anc = ide.chooseUnit("New Inherited Form", formsOnly = true, excludeFrames = true)
    if anc.len == 0: return nil
  let p = ide.project
  ide.createUnitAtomically(proc(): ProjectUnit = p.newInheritedFormUnit(anc))

# save as ---------------------------------------------------------------

proc reloadOthers(ide: IdeForm) =
  ## Re-reads every open unit (their files may have been rewritten on disk).
  for e in ide.editors: e.reloadFromDisk()

proc renameUnit*(ide: IdeForm, oldName, newName: string): bool =
  ## File > Save As: saves everything, then renames the unit through
  ## `Project.renameUnit` (its files, the imports and the `loadForm` path);
  ## the unit stays open under its new name. The form type keeps its name.
  if ide.project == nil: return false
  if ide.project.isFolder():
    ide.fail "Rename Unit is not available for folder workspaces; use Rename in Project Manager."
    return false
  let name = newName.strip
  if ide.project.findUnit(oldName) < 0:
    ide.fail oldName & " is not a unit of the project"
    return false
  if name == oldName: return true
  if not ide.saveAll(): return false      # a file that cannot be saved is reported; nothing is renamed
  let ed = ide.editorOf(oldName)
  let wasOpen = ed != nil
  let wasDesigner = ed != nil and ed.designerVisible
  let wasSplit = ed != nil and ed.splitView
  proc reopen(unit: string) =
    let ne = ide.openUnit(unit)
    if ne == nil or not ne.isForm: return
    if wasSplit:
      discard ne.showSplitView()
      if not wasDesigner: ne.code.setFocus()
    elif not wasDesigner: ne.showCode()
  if wasOpen and not ide.closeEditor(ed): return false
  try:
    ide.project.renameUnit(oldName, name)   # saves the `.nimproj`; all or nothing
  except CatchableError as e:
    ide.fail "Cannot rename " & oldName & ": " & e.msg
    if wasOpen: reopen(oldName)
    return false
  ide.historyUnitRenamed(oldName, name)
  discard ide.messages.requestSearch()
  ide.messages.clearSearchRows()
  ide.reloadOthers()
  ide.refreshProject()
  if wasOpen: reopen(name)
  ide.say "Saved as " & name
  true

proc renameProject*(ide: IdeForm, newName: string): bool =
  ## File > Save Project As: renames the project (the `.nimproj` and the main
  ## file), the units stay.
  if ide.project == nil: return false
  if ide.project.isFolder():
    ide.fail "Save Project As is not available for folder workspaces."
    return false
  let name = newName.strip
  if name == ide.project.name: return true
  if not ide.saveAll(): return false      # a file that cannot be saved is reported; nothing is renamed
  let oldPath = ide.project.filePath
  let oldName = ide.project.name
  let mainEd = ide.mainEditor
  if mainEd != nil and not ide.closeEditor(mainEd): return false
  try:
    ide.project.renameProject(name, proc(newProj: string) =
      let why = ide.prepareProjectRename(newProj)
      if why.len > 0:
        raise newException(IOError, "the recovery store cannot record the old name (" & why &
                                    "), so its copies would not be found")
    )
  except CatchableError as e:
    ide.fail "Cannot rename the project: " & e.msg
    if mainEd != nil: discard ide.openMain()
    return false
  ide.storeProjectRenamed(oldPath, oldName)
  ide.projectLock.release()
  ide.acquireLock(ide.project.projectKeyPath(), ide.projectLock)
  if lspState() != lsOff: ide.startProjectLsp()   # the main file has a new name
  ide.settings.removeRecent(oldPath)
  ide.rememberProject()
  ide.rebuildRecentMenu()
  ide.refreshProject()
  discard ide.messages.requestSearch()
  ide.messages.clearSearchRows()
  if mainEd != nil: discard ide.openMain()
  ide.say "Project saved as " & name
  true

proc saveProjectAs*(ide: IdeForm, newName = ""): bool =
  if ide.project == nil:
    ide.fail "No project is open"
    return false
  if ide.project.isFolder():
    ide.fail "Save Project As is not available for folder workspaces."
    return false
  var v = newName
  if v.len == 0:
    v = ide.project.name
    if not ide.askText("Save Project As", "Project name:", v): return false
  ide.renameProject(v)

# folder workspace file operations --------------------------------------

proc validateRelativeSegments(raw: string): tuple[ok: bool, rel, err: string] =
  let trimmed = raw.strip()
  if trimmed.len == 0:
    return (false, "", "File name cannot be empty.")
  if '\0' in trimmed:
    return (false, "", "File name contains invalid characters.")
  if trimmed.isAbsolute or trimmed.startsWith('/') or trimmed.startsWith('\\'):
    return (false, "", "Path must be relative to the selected folder.")
  if trimmed.len >= 2 and trimmed[1] == ':' and trimmed[0] in {'A'..'Z', 'a'..'z'}:
    return (false, "", "Path must be relative to the selected folder.")
  let posix = trimmed.replace('\\', '/')
  if posix.endsWith('/'):
    return (false, "", "File name cannot end with a path separator.")
  let parts = posix.split('/')
  for part in parts:
    if part.len == 0 or part == "." or part == "..":
      return (false, "", "Invalid path segment '" & part & "'.")
  (true, posix, "")

proc validateSingleFileName(raw: string): tuple[ok: bool, name, err: string] =
  let trimmed = raw.strip()
  if trimmed.len == 0:
    return (false, "", "File name cannot be empty.")
  if '\0' in trimmed or '/' in trimmed or '\\' in trimmed:
    return (false, "", "File name cannot contain path separators.")
  if trimmed == "." or trimmed == "..":
    return (false, "", "Invalid file name '" & trimmed & "'.")
  if trimmed.len >= 2 and trimmed[1] == ':' and trimmed[0] in {'A'..'Z', 'a'..'z'}:
    return (false, "", "Invalid file name.")
  (true, trimmed, "")

proc linkOnTheWay(p: Project, rel: string): bool =
  ## `rel` is, or goes through, a symbolic link.
  result = false
  var step = p.rootDir
  for part in rel.split('/'):
    step = step / part
    if symlinkExists(step): return true

proc regularFolderFile(p: Project, rel, verb: string): tuple[path, err: string] =
  ## The absolute path of the file `rel` that a rename or delete is about, or why
  ## it is not for them. A link is refused: once resolved, the command would act
  ## on the file it leads to and leave the link dangling.
  if p.linkOnTheWay(rel):
    return ("", "Cannot " & verb & " " & rel & ": it is (or goes through) a symbolic link.")
  let path = resolveContainedPath(p.rootDir, rel)
  if path.len == 0:
    return ("", "Cannot " & verb & ": file is outside the workspace or does not exist.")
  if dirExists(path):
    return ("", "Cannot " & verb & " " & rel & ": it is a folder.")
  var regular = false
  try: regular = getFileInfo(path, followSymlink = false).kind == pcFile and
                 not getFileInfo(path).isSpecial
  except OSError: discard
  if not regular:
    return ("", "Cannot " & verb & ": only regular workspace files can be " & verb & "d.")
  (path, "")

proc workspaceFolder(p: Project, rel, verb: string): tuple[path, err: string] =
  ## `regularFolderFile` for a folder below the root.
  if p.linkOnTheWay(rel):
    return ("", "Cannot " & verb & " " & rel & ": it is (or goes through) a symbolic link.")
  let path = resolveContainedPath(p.rootDir, rel)
  if path.len == 0 or not dirExists(path):
    return ("", "Cannot " & verb & ": folder is outside the workspace or does not exist.")
  if sameDestination(path, canonicalPath(p.rootDir)):
    return ("", "Cannot " & verb & " the folder that is open.")
  (path, "")

proc settleEdits(ide: IdeForm, ed: UnitEditor): tuple[go, discarded: bool] =
  ## Asks about the unsaved edits of `ed` (nil: none) before its file is renamed
  ## or deleted; `go` is false on Cancel or a failed save.
  if ed == nil or not ed.modified: return (true, false)
  if ide.askSave == nil: return (false, false)
  case ide.askSave(ed.unitName)
  of scCancel: (false, false)
  of scSave: (ide.trySave(ed), false)
  of scDiscard: (true, true)

proc editorOnFile(ide: IdeForm, rel: string): tuple[ed: UnitEditor, formOwner: string] =
  ## The editor that holds the file `rel`. A form file belongs to the tab of the
  ## unit that loads it, named in `formOwner` ("" for any other file).
  let owner = if isFormFile(rel): ide.project.unitOfFormFile(ide.project.resolve(rel)) else: ""
  (ide.editorOf(if owner.len > 0: owner else: rel), owner)

proc reopenEditor(ide: IdeForm, ed: UnitEditor, name: string) =
  ## A unit gained or lost its form: the tab is made again with the right views.
  let active = ide.activeEditor
  if not ide.closeEditor(ed, promptSave = false): return
  discard ide.openWorkspaceFile(ide.project.resolve(name))
  if active != ed and active != nil: discard ide.openUnit(active.unitName)

proc refreshPairing(p: Project, name: string) =
  ## Looks up again which form file the unit `name` loads, if any.
  let i = p.findUnit(name)
  if i < 0: return
  let form = if isNimFilePath(name): findPairedForm(p.rootDir, name) else: ""
  p.units[i].isForm = form.len > 0
  p.units[i].nfmPath = form
  p.units[i].formType = if form.len > 0: formTypeOfNfm(p.resolve(form)) else: ""

proc folderNewFileBaseDir(ide: IdeForm, targetDir: string): tuple[ok: bool, absDir, relDir, err: string] =
  let p = ide.project
  var rel = normalizeRelPath(targetDir)
  if rel.len == 0 and targetDir.len == 0:
    let nodeOpt = ide.projectTree.selectedNode()
    if nodeOpt.isSome:
      let node = nodeOpt.get()
      case node.kind
      of pnDirectory:
        rel = normalizeRelPath(node.relativePath)
      of pnFile:
        let par = node.relativePath.parentDir
        rel = if par == "." or par.len == 0: "" else: normalizeRelPath(par)
      of pnRoot:
        rel = ""
  if rel.len == 0:
    return (true, p.rootDir, "", "")
  let absDir = resolveContainedPath(p.rootDir, rel)
  if absDir.len == 0 or not dirExists(absDir):
    return (false, "", "", "Target folder is outside the workspace or does not exist.")
  (true, absDir, normalizeRelPath(relPosix(absDir, p.rootDir)), "")

proc folderFileTarget(ide: IdeForm, relPath: string): string =
  ## The file a folder command is about: `relPath`, else the one selected in the
  ## tree ("" when that is not a file).
  result = normalizeRelPath(relPath)
  if result.len == 0:
    let node = ide.projectTree.selectedNode()
    if node.isSome and node.get().kind == pnFile:
      result = normalizeRelPath(node.get().relativePath)

proc folderDirTarget(ide: IdeForm, relPath: string): string =
  ## The folder a folder command is about: `relPath`, else the one selected in
  ## the tree ("" for the root or a file).
  result = normalizeRelPath(relPath)
  if result.len == 0:
    let node = ide.projectTree.selectedNode()
    if node.isSome and node.get().kind == pnDirectory:
      result = normalizeRelPath(node.get().relativePath)

proc newFolderDir*(ide: IdeForm, targetDir = "", name = ""): bool =
  ## Creates an empty folder in a folder workspace (in `targetDir`, or the
  ## selected directory / selected file's parent / root) and selects it.
  if ide.refuseWhileBusy("create a folder"): return false
  if ide.project == nil or not ide.project.isFolder(): return false
  let p = ide.project
  let baseInfo = ide.folderNewFileBaseDir(targetDir)
  if not baseInfo.ok:
    ide.fail baseInfo.err
    return false
  var rawName = name
  if rawName.len == 0:
    if ide.askText == nil or not ide.askText("New Folder", "Folder name:", rawName):
      return false
  let valid = validateRelativeSegments(rawName)
  if not valid.ok:
    ide.fail "Cannot create folder: " & valid.err
    return false
  for part in valid.rel.split('/'):
    if isIgnoredDirName(part):       # it would never show in the tree
      ide.fail "Cannot create folder: the Files panel hides folders named '" & part & "'."
      return false
  let dest = resolveDestination(baseInfo.absDir / valid.rel)
  let root = canonicalPath(p.rootDir)
  if dest.len == 0 or not insideDestination(dest, root) or sameDestination(dest, root):
    ide.fail "Cannot create folder outside the workspace root."
    return false
  if fileExists(dest) or dirExists(dest) or symlinkExists(dest):
    ide.fail "Cannot create folder: '" & valid.rel & "' already exists."
    return false
  try: createDir(dest)
  except CatchableError as e:
    ide.fail "Cannot create folder: " & e.msg
    return false
  ide.rescanFolder()
  ide.refreshProject()
  let rel = normalizeRelPath(relPosix(dest, p.rootDir))
  ide.projectTree.revealPath(rel)
  ide.say "Created " & rel
  true

proc newFolderFile*(ide: IdeForm, targetDir = "", name = ""): UnitEditor =
  ## Creates an empty file in a folder workspace (in `targetDir`, or the
  ## selected directory / selected file's parent / root), refreshes the tree,
  ## and opens it in the editor. Rejects traversal, escapes, and overwrites.
  if ide.refuseWhileBusy("create a file"): return nil
  if ide.project == nil or not ide.project.isFolder(): return nil
  let p = ide.project
  let baseInfo = ide.folderNewFileBaseDir(targetDir)
  if not baseInfo.ok:
    ide.fail baseInfo.err
    return nil
  var rawName = name
  if rawName.len == 0:
    if ide.askText == nil or not ide.askText("New File", "File name:", rawName):
      return nil
  let valid = validateRelativeSegments(rawName)
  if not valid.ok:
    ide.fail "Cannot create file: " & valid.err
    return nil
  let candidate = baseInfo.absDir / valid.rel
  let dest = resolveDestination(candidate)
  let root = canonicalPath(p.rootDir)
  if dest.len == 0 or not insideDestination(dest, root) or sameDestination(dest, root):
    ide.fail "Cannot create file outside the workspace root."
    return nil
  if fileExists(dest) or dirExists(dest) or symlinkExists(dest):
    ide.fail "Cannot create file: '" & valid.rel & "' already exists."
    return nil
  try:
    let parent = dest.parentDir
    if not dirExists(parent):
      createDir(parent)
    if not writeFileAtomicNew(dest, ""):
      ide.fail "Cannot create file: '" & valid.rel & "' already exists."
      return nil
  except CatchableError as e:
    ide.fail "Cannot create file: " & e.msg
    return nil
  ide.rescanFolder()
  ide.refreshProject()
  result = ide.openWorkspaceFile(dest)
  if result != nil:
    let rel = normalizeRelPath(relPosix(dest, p.rootDir))
    ide.projectTree.selectPath(rel)
    ide.say "Created " & rel

proc pathMoved(ide: IdeForm, oldRel, newRel: string, files: seq[string],
               discarded = false) =
  ## The file or folder `oldRel` of a folder workspace is `newRel` on disk now:
  ## everything kept by path follows. `files` are the moved files, relative to
  ## it ("" for a single file). `discarded`: the user gave up the unsaved edits.
  ## The editors must be closed for the language server already.
  let p = ide.project
  let oldAbs = p.rootDir / oldRel
  let newAbs = p.rootDir / newRel
  ide.recentFiles.moved(oldAbs, newAbs)
  ide.navHistory.moved(oldAbs, newAbs)
  let root = canonicalPath(p.rootDir)
  if ide.settings.moveTrust(root / oldRel, root / newRel): ide.saveSettings()

  var forms = initHashSet[string]()   # form files: their versions are the unit's
  var tabs: seq[tuple[ed: UnitEditor, reopen: bool]] = @[]
  for i in 0 ..< p.units.len:
    let before = p.units[i]
    if before.isForm: forms.incl before.nfmPath
    let name = movedPath(before.name, oldRel, newRel)
    let nfm = movedPath(before.nfmPath, oldRel, newRel)
    if name == before.name and nfm == before.nfmPath: continue
    let ed = ide.editorOf(before.name)
    p.units[i] = ProjectUnit(name: name, nimPath: name)
    p.refreshPairing(name)
    if ed == nil: continue
    # a form file that moved without its unit is one the source no longer loads
    var reopen = name == before.name or before.isForm != p.units[i].isForm or
                 nfm != p.units[i].nfmPath
    if reopen and ed.modified and not discarded:
      # making the tab again would lose the edits: it keeps the pairing it has
      p.units[i] = before
      p.units[i].name = name
      p.units[i].nimPath = name
      p.units[i].nfmPath = nfm
      reopen = false
    ed.rebindUnit(p.units[i])
    tabs.add (ed, reopen)

  for (ed, reopen) in tabs:
    if reopen:
      ide.reopenEditor(ed, ed.unitName)
    else:
      if discarded: ed.reloadFromDisk(preserveUndo = false)
      else: discard ed.reloadCleanFromDisk()
      ide.lspOpenEditor(ed)
      ide.refreshColorSwatches(ed)
      ide.refreshGitDiff(ed)
      if ed.modified and not discarded: discard ide.recoveryPublish(ed)
  if tabs.len > 0: ide.updateTabs()

  for f in files:
    let was = if f.len == 0: oldRel else: oldRel & "/" & f
    if was notin forms: ide.historyUnitRenamed(was, movedPath(was, oldRel, newRel))

  let prevMain = p.mainPath
  let fs = ide.settings.folderStateOf(p.projectKeyPath())
  let override = normalizeRelPath(fs.mainFile)
  let main = normalizeRelPath(p.mainFile)
  if isAt(override, oldRel):
    let now = movedPath(override, oldRel, newRel)
    if isNimFilePath(now):
      ide.settings.setFolderMainFile(p.projectKeyPath(), now)
      ide.saveSettings()
      p.applyResolvedMain(MainFileResolution(relativePath: now, source: msUser))
    else:
      ide.settings.setFolderMainFile(p.projectKeyPath(), "")
      ide.saveSettings()
      let res = p.resolveFolderMain(overridePath = "")
      p.applyResolvedMain(res)
  elif isAt(main, oldRel):
    # a main file that was only the open tab stays that under its new name
    let tab = if p.mainFileSource == msActiveEditor: movedPath(main, oldRel, newRel) else: ""
    let res = p.resolveFolderMain(overridePath = fs.mainFile, activeFile = tab)
    p.applyResolvedMain(res)
  ide.syncFolderLanguageServices(prevMain)

  ide.projectTree.pathMoved(oldRel, newRel)
  ide.rescanFolder()
  discard ide.messages.requestSearch()
  ide.messages.clearSearchRows()
  ide.rememberOpenUnits()
  ide.refreshProject()
  ide.projectTree.selectPath(newRel)

proc filesBelow(dir: string): seq[string] =
  ## The files and links inside `dir`, also the ones the tree hides, relative
  ## with `/`. Links to folders are not followed.
  result = @[]
  for path in walkDirRec(dir, yieldFilter = {pcFile, pcLinkToFile, pcLinkToDir},
                         relative = true):
    result.add toPosixPath(path)
    if result.len >= MaxFolderEntries: break

proc renameFolderDir*(ide: IdeForm, relPath = "", newName = ""): bool =
  ## Renames a folder inside a folder workspace with one directory rename; what
  ## is kept about the files in it (tabs with their unsaved edits, history, main
  ## file) follows. Does not rewrite imports.
  if ide.refuseWhileBusy("rename a folder"): return false
  if ide.project == nil or not ide.project.isFolder(): return false
  let p = ide.project
  let targetRel = ide.folderDirTarget(relPath)
  if targetRel.len == 0:
    ide.fail "Select a folder to rename."
    return false
  var source = p.workspaceFolder(targetRel, "rename")
  if source.err.len > 0:
    ide.fail source.err
    return false
  let oldAbs = source.path
  let oldRel = normalizeRelPath(relPosix(oldAbs, p.rootDir))
  var requested = newName
  if requested.len == 0:
    requested = oldAbs.extractFilename
    if ide.askText == nil or not ide.askText("Rename Folder", "New name:", requested):
      return false
  let valid = validateSingleFileName(requested)
  if not valid.ok:
    ide.fail "Cannot rename: " & valid.err
    return false
  if isIgnoredDirName(valid.name):
    ide.fail "Cannot rename: the Files panel hides folders named '" & valid.name & "'."
    return false
  let newCandidate = oldAbs.parentDir / valid.name
  # another case of the same name, where file names ignore case: not "taken"
  let caseOnly = valid.name != oldAbs.extractFilename and
    cmpIgnoreCase(valid.name, oldAbs.extractFilename) == 0 and
    dirExists(newCandidate) and sameFile(oldAbs, newCandidate)
  if valid.name == oldAbs.extractFilename: return true
  if not caseOnly and (fileExists(newCandidate) or dirExists(newCandidate) or
                       symlinkExists(newCandidate)):
    ide.fail "Cannot rename: '" & valid.name & "' already exists."
    return false
  let newRel = normalizeRelPath(relPosix(newCandidate, p.rootDir))
  if not caseOnly:
    for ed in ide.editors:      # its file is gone, the tab is not
      if not ed.isExternal and isAt(ed.unitName, newRel):
        ide.fail "Cannot rename: close the open tab of '" & ed.unitName & "' first."
        return false

  source = p.workspaceFolder(oldRel, "rename")   # the prompt may have been open for long
  if source.err.len > 0:
    ide.fail source.err
    return false
  ide.followTrust()        # a refusal given in another window moves along too
  var closed: seq[UnitEditor] = @[]
  for ed in ide.editors:
    if ed.isExternal: continue
    let i = p.findUnit(ed.unitName)
    if isAt(ed.unitName, oldRel) or (i >= 0 and isAt(p.units[i].nfmPath, oldRel)):
      ide.lspCloseEditor(ed)
      closed.add ed
  # The watcher holds handles that can block the rename (Windows), and it does
  # not follow a renamed folder (Linux): it is started again either way.
  let watching = ide.fileWatchActive
  if watching: ide.stopFileWatch()
  var why = ""
  try:
    let done = if caseOnly: renameCase(oldAbs, newCandidate)
               else: renameFileNew(oldAbs, newCandidate)
    if not done: why = "'" & valid.name & "' already exists."
  except CatchableError as e: why = e.msg
  if why.len > 0:
    for ed in closed: ide.lspOpenEditor(ed)
    ide.fail "Cannot rename " & oldRel & ": " & why
  else:
    ide.pathMoved(oldRel, newRel, filesBelow(newCandidate))
    ide.say "Renamed " & oldRel & " to " & newRel & ". Imports are not updated."
  if watching:
    ide.startFileWatch()
    ide.watchPendingAll = true     # whatever changed while it was off
    ide.watchDeferred = true
  why.len == 0

proc renameFolderFile*(ide: IdeForm, relPath = "", newName = ""): bool =
  ## Renames a regular file inside a folder workspace (directories are rejected
  ## in Phase 1). Updates open-editor identity, session state, local history,
  ## and explicit `mainFile` override when affected. Does not rewrite imports.
  if ide.refuseWhileBusy("rename a file"): return false
  if ide.project == nil or not ide.project.isFolder(): return false
  let p = ide.project
  let targetRel = ide.folderFileTarget(relPath)
  if targetRel.len == 0:
    ide.fail "Select a file to rename."
    return false
  let source = p.regularFolderFile(targetRel, "rename")
  if source.err.len > 0:
    ide.fail source.err
    return false
  let oldAbs = source.path
  let normOldRel = normalizeRelPath(relPosix(oldAbs, p.rootDir))
  var requested = newName
  if requested.len == 0:
    requested = normOldRel.extractFilename
    if ide.askText == nil or not ide.askText("Rename File", "New name:", requested):
      return false
  let valid = validateSingleFileName(requested)
  if not valid.ok:
    ide.fail "Cannot rename: " & valid.err
    return false
  let newCandidate = oldAbs.parentDir / valid.name
  # another case of the same name, where file names ignore case: not "taken"
  let caseOnly = valid.name != oldAbs.extractFilename and
    cmpIgnoreCase(valid.name, oldAbs.extractFilename) == 0 and
    fileExists(newCandidate) and sameFile(oldAbs, newCandidate)
  let newDest = if caseOnly: newCandidate else: resolveDestination(newCandidate)
  let root = canonicalPath(p.rootDir)
  if newDest.len == 0 or not insideDestination(newDest, root) or sameDestination(newDest, root):
    ide.fail "Cannot rename outside the workspace root."
    return false
  let normNewRel = normalizeRelPath(relPosix(newDest, root))
  if normNewRel == normOldRel:
    return true
  if not caseOnly and (fileExists(newDest) or dirExists(newDest) or symlinkExists(newDest)):
    ide.fail "Cannot rename: '" & valid.name & "' already exists."
    return false

  if not caseOnly and ide.editorOf(normNewRel) != nil:      # its file is gone, the tab is not
    ide.fail "Cannot rename: close the open tab of '" & valid.name & "' first."
    return false

  let (ed, formOwner) = ide.editorOnFile(normOldRel)
  let edits = ide.settleEdits(ed)
  if not edits.go: return false
  # The prompts may have been open for long: the file is looked at again, and the
  # name is claimed now or not at all.
  let still = p.regularFolderFile(normOldRel, "rename")
  if still.err.len > 0:
    ide.fail still.err
    return false
  if ed != nil: ide.lspCloseEditor(ed)
  var why = ""
  try:
    let done = if caseOnly: renameCase(oldAbs, newDest) else: renameFileNew(oldAbs, newDest)
    if not done: why = "'" & valid.name & "' already exists."
  except CatchableError as e: why = e.msg
  if why.len > 0:
    if ed != nil: ide.lspOpenEditor(ed)
    ide.fail "Cannot rename " & normOldRel & ": " & why
    return false
  ide.pathMoved(normOldRel, normNewRel, @[""], edits.discarded)
  ide.say "Renamed " & normOldRel & " to " & normNewRel &
    (if formOwner.len > 0: ". Update the loadForm of " & formOwner & " to keep its form." else: "")
  true

proc saveAs*(ide: IdeForm, newName = ""): bool =
  ## File > Save As: the active unit gets a new name (asked for when `newName`
  ## is empty); for the program file it is the same as Save Project As. In a folder
  ## workspace the file gets the name, as with Rename in the Files panel.
  let ed = ide.activeEditor
  if ed == nil or ed.isExternal or ide.project == nil: return false
  if ide.project.isFolder(): return ide.renameFolderFile(ed.unitName, newName)
  var v = newName
  let isMain = ide.isMainEditor(ed)
  if v.len == 0:
    v = if isMain: ide.project.name else: ed.unitName
    if not ide.askText("Save As", if isMain: "Project name:" else: "Unit name:", v): return false
  if isMain: ide.renameProject(v) else: ide.renameUnit(ed.unitName, v)

proc pathGone(ide: IdeForm, rel: string, files: seq[string]) =
  ## The file or folder `rel` of a folder workspace went to the Trash. `files`
  ## as in `pathMoved`. Unsaved edits of its tabs were asked about already.
  let p = ide.project
  var forms = initHashSet[string]()
  for u in p.units:
    if u.isForm: forms.incl u.nfmPath
  let open = ide.editors
  for ed in open:
    if not ed.isExternal and isAt(ed.unitName, rel): discard ide.closeEditor(ed, promptSave = false)
  ide.recentFiles.remove(p.rootDir / rel)
  var unpaired: seq[string] = @[]                # units outside whose form went: plain code now
  for i in countdown(p.units.high, 0):
    if isAt(p.units[i].name, rel): p.units.delete(i)
    elif p.units[i].isForm and isAt(p.units[i].nfmPath, rel): unpaired.add p.units[i].name
  for name in unpaired:
    p.refreshPairing(name)
    let ed = ide.editorOf(name)
    if ed != nil: ide.reopenEditor(ed, name)
  for f in files:
    let was = if f.len == 0: rel else: rel & "/" & f
    if was notin forms: ide.historyUnitRemoved(was)

  let fs = ide.settings.folderStateOf(p.projectKeyPath())
  let wasOverride = isAt(normalizeRelPath(fs.mainFile), rel)
  if wasOverride:
    ide.settings.setFolderMainFile(p.projectKeyPath(), "")
    ide.saveSettings()

  ide.rescanFolder()

  let prevMain = p.mainPath
  if wasOverride or isAt(normalizeRelPath(p.mainFile), rel):
    let nextOverride = if wasOverride: "" else: fs.mainFile
    let activeFile = if ide.activeEditor != nil and not ide.activeEditor.isExternal and ide.activeEditor.isNimFile:
                       ide.activeEditor.unitName
                     else: ""
    let res = p.resolveFolderMain(overridePath = nextOverride, activeFile = activeFile)
    p.applyResolvedMain(res)
    if res.warning.len > 0:
      ide.messages.addNote(res.warning, icWarning)
  ide.syncFolderLanguageServices(prevMain)

  discard ide.messages.requestSearch()
  ide.messages.clearSearchRows()
  ide.rememberOpenUnits()
  ide.refreshProject()

proc deleteFolderDir*(ide: IdeForm, relPath = ""): bool =
  ## Confirms and moves a folder of a folder workspace, with all in it, to the
  ## OS Trash. Unsaved tabs inside are asked about first.
  if ide.refuseWhileBusy("delete a folder"): return false
  if ide.project == nil or not ide.project.isFolder(): return false
  let p = ide.project
  let targetRel = ide.folderDirTarget(relPath)
  if targetRel.len == 0:
    ide.fail "Select a folder to delete."
    return false
  var source = p.workspaceFolder(targetRel, "delete")
  if source.err.len > 0:
    ide.fail source.err
    return false
  let absPath = source.path
  let rel = normalizeRelPath(relPosix(absPath, p.rootDir))
  const CountCap = 10_000
  let n = filesBelow(absPath).len
  let what = "the folder " & rel & " with " &
             (if n > CountCap: "more than 10,000 files" elif n == 1: "1 file" else: $n & " files")
  if ide.askTrash == nil or not ide.askTrash(what, @[absPath]):
    return false

  let open = ide.editors
  for ed in open:
    if ed.isExternal: continue
    let i = p.findUnit(ed.unitName)
    if isAt(ed.unitName, rel) or (i >= 0 and isAt(p.units[i].nfmPath, rel)):
      if not ide.settleEdits(ed).go: return false
  source = p.workspaceFolder(rel, "delete")      # after the prompts
  if source.err.len > 0:
    ide.fail source.err
    return false
  let files = filesBelow(absPath)

  try:
    if ide.trashPath != nil: ide.trashPath(absPath)
    else: moveToTrash(absPath)
  except CatchableError as e:
    let targetTrash = when defined(windows): "Recycle Bin" else: "Trash"
    ide.fail "Cannot move " & rel & " to " & targetTrash & ": " & e.msg
    return false

  ide.pathGone(rel, files)
  ide.say "Moved " & rel & " to Trash"
  true

proc deleteFolderFile*(ide: IdeForm, relPath = ""): bool =
  ## Confirms and moves a regular file in a folder workspace to the OS Trash.
  ## Closes any open editor cleanly and re-resolves the main target if needed.
  if ide.refuseWhileBusy("delete a file"): return false
  if ide.project == nil or not ide.project.isFolder(): return false
  let p = ide.project
  let targetRel = ide.folderFileTarget(relPath)
  if targetRel.len == 0:
    ide.fail "Select a file to delete."
    return false
  let source = p.regularFolderFile(targetRel, "delete")
  if source.err.len > 0:
    ide.fail source.err
    return false
  let absPath = source.path
  let normRel = normalizeRelPath(relPosix(absPath, p.rootDir))
  if ide.askTrash == nil or not ide.askTrash(normRel, @[absPath]):
    return false

  let (ed, formOwner) = ide.editorOnFile(normRel)
  if not ide.settleEdits(ed).go: return false
  let still = p.regularFolderFile(normRel, "delete")   # after the prompts
  if still.err.len > 0:
    ide.fail still.err
    return false

  try:
    if ide.trashPath != nil: ide.trashPath(absPath)
    else: moveToTrash(absPath)
  except CatchableError as e:
    let targetTrash = when defined(windows): "Recycle Bin" else: "Trash"
    ide.fail "Cannot move " & normRel & " to " & targetTrash & ": " & e.msg
    return false

  ide.pathGone(normRel, @[""])
  ide.say "Moved " & normRel & " to Trash"
  true

proc setFolderMainFileCmd*(ide: IdeForm, relPath = ""): bool =
  ## Persists `relPath` (or the selected `.nim` file) as the folder's explicit
  ## main file in `FolderState` and refreshes the tree and target indicator.
  if ide.refuseWhileBusy("set main file"): return false
  if ide.project == nil or not ide.project.isFolder(): return false
  let p = ide.project
  let targetRel = ide.folderFileTarget(relPath)
  if targetRel.len == 0:
    ide.fail "Select an in-root .nim file to set as the main file."
    return false
  let absPath = resolveContainedPath(p.rootDir, targetRel)
  if absPath.len == 0 or not fileExists(absPath) or not isNimFilePath(absPath):
    ide.fail "Only an existing in-root .nim file can be set as the main file."
    return false
  let normRel = normalizeRelPath(relPosix(absPath, p.rootDir))
  let prevMain = p.mainPath
  ide.settings.setFolderMainFile(p.projectKeyPath(), normRel)
  ide.saveSettings()
  p.applyResolvedMain(MainFileResolution(relativePath: normRel, source: msUser))
  ide.syncFolderLanguageServices(prevMain)
  ide.refreshProject()
  ide.say "Main file set to " & normRel
  true

proc clearFolderMainFile*(ide: IdeForm): bool =
  ## Clears any explicit `mainFile` override for the active folder workspace and
  ## re-runs automatic target resolution.
  if ide.refuseWhileBusy("clear main file"): return false
  if ide.project == nil or not ide.project.isFolder(): return false
  let p = ide.project
  let prevMain = p.mainPath
  ide.settings.setFolderMainFile(p.projectKeyPath(), "")
  ide.saveSettings()
  let activeFile = if ide.activeEditor != nil and not ide.activeEditor.isExternal and ide.activeEditor.isNimFile:
                     ide.activeEditor.unitName
                   else: ""
  let res = p.resolveFolderMain(overridePath = "", activeFile = activeFile)
  p.applyResolvedMain(res)
  if res.warning.len > 0:
    ide.messages.addNote(res.warning, icWarning)
  ide.syncFolderLanguageServices(prevMain)
  ide.refreshProject()
  ide.say(if p.hasMainFile(): "Main file reset to " & p.mainFile
          else: "Main file override cleared")
  true

proc refreshFolderWorkspace*(ide: IdeForm): bool {.discardable.} =
  ## Rescans the open folder workspace and reconciles the Project Manager tree
  ## while preserving expanded directories and selection.
  if ide.project == nil or not ide.project.isFolder(): return false
  let p = ide.project
  ide.rescanFolder()
  if p.hasMainFile() and resolveContainedPath(p.rootDir, p.mainFile).len == 0:
    let prevMain = p.mainPath
    let fs = ide.settings.folderStateOf(p.projectKeyPath())
    let res = p.resolveFolderMain(overridePath = fs.mainFile)
    p.applyResolvedMain(res)
    if res.staleOverride:
      ide.settings.setFolderMainFile(p.projectKeyPath(), "")
      ide.saveSettings()
    if res.warning.len > 0:
      ide.messages.addNote(res.warning, icWarning)
    ide.syncFolderLanguageServices(prevMain)
  ide.refreshProject()
  true
