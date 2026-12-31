## Compile, run and stop, as one state machine: `IdeForm.buildPhase` says
## what is going on, `builder` does the work in the background.
##
##     bpIdle --compile--> bpCompiling --ok--> bpIdle
##     bpIdle --run------> bpCompilingForRun --ok--> bpRunning --exit--> bpIdle
##     bpIdle --syntax check--> bpChecking --done--> bpIdle   (`nim check`: no stamp, no program)
##     Build is a compile with `-f` (`buildForce`, kept by the automatic retry).
##     a failed build with new imports (project option) goes on in bpRetrying /
##     bpRetryingForRun, once; a failure or a stop ends in bpIdle.

import nimvcl
import std/[os, sets, strutils, times]
import ./[nimvclpath, project, folderproject, builder, messages, ideconfig, icons, configscan,
          messagespanel, uniteditor, ideform, ideeditors, quickfixes, trustcmds]
from ./lspclient import lspReady

proc buildOptions(ide: IdeForm): BuildOptions =
  result = defaultBuildOptions()
  result.nimExe = ide.settings.nimPath
  result.hints = ide.settings.showHints
  result.force = ide.buildForce
  result.check = ide.buildPhase == bpChecking
  result.styleCheck = ide.settings.styleCheck

proc currentBuildOptions*(ide: IdeForm): BuildOptions =
  ## What the next compile passes to the compiler (for tests and the UI).
  ide.buildOptions

proc countLines(ide: IdeForm): int =
  if ide.project == nil: return 0
  var files = initHashSet[string]()
  if ide.project.hasMainFile(): files.incl ide.project.mainPath
  for u in ide.project.units:
    if isNimFilePath(u.nimPath): files.incl ide.project.nimPathOf(u)
  for f in files:
    try: result += readFile(f).countLines
    except CatchableError: discard

proc secs(t: float): string = formatFloat(t, ffDecimal, 1) & " s"

proc clearErrorMarkers(ide: IdeForm) =
  for e in ide.editors: e.code.clearMarkers(MarkerKind.mkError)

proc markErrors(ide: IdeForm) =
  for m in ide.messages.msgs:
    if m.kind == MessageKind.mkError and m.hasLocation:
      let ed = ide.editorOf(ide.unitOfFile(m.file))
      if ed != nil: ed.code.addMarker(max(m.line - 1, 0), MarkerKind.mkError)

proc forRun(phase: BuildPhase): bool = phase in {bpCompilingForRun, bpRetryingForRun}

proc compileDone(ide: IdeForm, ok: bool, exe: string, allowImports: bool)

proc recordLastRunProfile(ide: IdeForm, prof: BuildProfile, exe: string) =
  let p = ide.project
  if p == nil: return
  ide.lastRunProfileSnapshot = BuildProfileSnapshot(
    id: prof.id,
    name: prof.name,
    exePath: exe,
    fingerprint: prof.profileFingerprint
  )
  p.lastRunProfile = prof.id
  # personal state: the user settings, never the shared .nimproj; a failure is
  # reported in the messages instead of being swallowed
  if not ide.persistProfileState(modal = false):
    ide.messages.addNote("Cannot remember the last-run profile: the settings file could not be written",
                         icWarning)
  ide.refreshBuildProfiles()

proc startProgram(ide: IdeForm, exe: string, profName: string,
                  runArgs: seq[string], workDir: string) =
  let p = ide.project
  if p == nil: return
  if exe.len == 0 or not fileExists(exe):
    let msg = if exe.len > 0: "Cannot start built program: executable not found at " & exe
              else: "Cannot start program: build did not produce an executable"
    ide.messages.addNote(msg, icError)
    ide.fail msg
    ide.refreshActions()
    return
  let dir = if workDir.len > 0: workDir else: p.dir
  if not dirExists(dir):
    let msg = "Cannot start program for profile '" & profName &
              "': working directory does not exist: " & dir
    ide.messages.addNote(msg, icError)
    ide.fail msg
    ide.refreshActions()
    return
  ide.messages.addOutput "--- running " & exe.extractFilename & " [" & profName & "] ---"
  # the program's stdout and stderr arrive line by line while it runs
  ide.messages.isOwnFile = proc(file: string): bool = ide.unitOfFile(file).len > 0
  let onLines = proc(lines: seq[string]) = ide.messages.feedRuntimeLines(lines)
  let onExit = proc(code: int) =
    ide.buildPhase = bpIdle
    ide.lastExitCode = code
    let stopped = wasCancelled()
    let how = if stopped: "stopped" else: "ended"
    ide.messages.addNote("Program " & how & " with exit code " & $code,
                         if code == 0: icSuccess elif stopped: icInfo else: icError)
    if ide.messages.runtimeErrors > 0:
      ide.messages.showMessages()    # the traceback is there to click
    ide.setPart(spState, "Ready")
    ide.say "Program " & how & " (exit code " & $code & ")"
    ide.updateCaption()
    ide.refreshActions()
  let started = runProject(p, exe, runArgs, dir, onLines, onExit)
  if started:
    ide.buildPhase = bpRunning
    ide.messages.showOutput()
    ide.setPart(spState, "Running")
    ide.say "Running " & p.name & " [" & profName & "]"
    ide.updateCaption()
  else:
    ide.fail "Cannot start " & exe
  ide.refreshActions()

proc resolveTargetProfile(ide: IdeForm, profileId: string): tuple[ok: bool, prof: BuildProfile] =
  if ide.project == nil: return (false, BuildProfile())
  if profileId.len > 0:
    let got = ide.project.profileById(profileId)
    if not got.found:
      let msg = "Build profile '" & profileId & "' no longer exists."
      ide.messages.addNote(msg, icWarning)
      ide.fail msg
      return (false, BuildProfile())
    return (true, got.prof)
  (true, ide.project.activeBuildProfile)

proc reportNoMainFile(ide: IdeForm) =
  ide.checkOnSavePending = false
  ide.messages.clear()
  ide.clearErrorMarkers()
  ide.messages.showMessages()
  ide.messages.addNote(NoMainFileMsg, icError)
  ide.say NoMainFileMsg
  ide.refreshActions()

proc startBuild(ide: IdeForm, phase: BuildPhase, notes: seq[string] = @[],
                force = false, saveFirst = true, profileId = "",
                valid: proc(): bool = nil): bool =
  ## Saves everything (unless `saveFirst` is false) and starts the compiler;
  ## `phase` is where the controller goes when it started.
  if ide.project == nil or ide.busy or ide.testDiscovering: return false
  if saveFirst and not ide.saveAll(): return false
  ide.restoreStarterMessages()
  let retrying = phase in {bpRetrying, bpRetryingForRun}
  var mainWarn = ""
  if not retrying and ide.project.isFolder():
    mainWarn = ide.refreshMainTarget().warning
  let effectiveMain = if retrying and ide.buildMainPath.len > 0: ide.buildMainPath
                      else: ide.project.mainPath
  if effectiveMain.len == 0:
    if not retrying:
      ide.reportNoMainFile()
    else:
      ide.messages.addNote(NoMainFileMsg, icError)
      ide.say NoMainFileMsg
      ide.refreshActions()
    return false
  if not ide.offerTrust(if phase == bpChecking: "check the project" else: "compile"): return false
  # the automatic import retry belongs to the build that failed: it keeps that
  # build's profile snapshot and launch configuration, whatever was edited since
  let resolved =
    if retrying and profileId.len > 0 and ide.buildProfileConfig.id == profileId:
      (ok: true, prof: ide.buildProfileConfig)
    else: ide.resolveTargetProfile(profileId)
  if not resolved.ok: return false
  let prof = resolved.prof
  let beforePhase = ide.buildPhase
  let beforeForce = ide.buildForce
  ide.buildPhase = phase
  ide.buildForce = force
  let opts = ide.buildOptions
  var flagErr = ide.project.buildFlagError(prof, opts)
  if flagErr.len > 0 and ide.offerOutsideFolders(ide.project.effectiveProfiles(prof)):
    flagErr = ide.project.buildFlagError(prof, opts)   # allowed now: the build goes on
  if flagErr.len > 0:
    ide.buildPhase = beforePhase
    ide.buildForce = beforeForce
    if not retrying:
      ide.checkOnSavePending = false
      ide.messages.clear()
      ide.clearErrorMarkers()
      ide.messages.showMessages()
    if phase != bpChecking: ide.lastBuildOk = false
    ide.messages.addNote(flagErr, icError)
    ide.say flagErr
    ide.refreshActions()
    return false
  if ide.project.usesNimvcl() and ide.project.nimvclSrc.len == 0:
    ide.buildPhase = beforePhase
    ide.buildForce = beforeForce
    if not retrying:
      ide.checkOnSavePending = false
      ide.messages.clear()
      ide.clearErrorMarkers()
      ide.messages.showMessages()
    ide.messages.addNote(NimvclNotFound, icError)
    ide.say "nimvcl was not found"
    ide.refreshActions()
    return false
  if not retrying:
    ide.buildProfileConfig = prof
    ide.buildProfileId = prof.id
    ide.buildProfileName = prof.name
    ide.buildProfileFingerprint = prof.profileFingerprint
    ide.buildProfileRunArgs = ide.project.profileRunArgs(prof)
    ide.buildProfileWorkDir = ide.project.profileWorkingDir(prof)
    ide.buildMainFile = ide.project.mainFile
    ide.buildMainPath = effectiveMain
    ide.buildExePath = ide.project.profileExePath(prof)
  var cleared = not retrying
  # config files that switch release on behind a Debug profile's back (a retry
  # of a build keeps the ones shown with that build)
  let configNotes = if retrying: @[] else: ide.project.configOverrideNotes(prof)
  let clearForRetry = proc() =
    if not cleared:
      cleared = true
      ide.messages.clear()
      ide.clearErrorMarkers()
      ide.messages.showMessages()
      for n in notes: ide.messages.addNote(n)
  let built = ide.project
  let onLines = proc(lines: seq[string]) =
    if ide.project != built: return        # not for the messages of the project open now
    clearForRetry()
    ide.messages.feedLines(lines)
  let onDone = proc(ok: bool, exe: string) =
    when not defined(nimradNoAi):
      if valid != nil: ide.verifyingBuild = false
    if ide.project != built:               # another project is open now: this result is not its
      ide.buildPhase = bpIdle
      ide.buildForce = false
      ide.setPart(spState, "Ready")
      ide.refreshActions()
    else:
      if startError().len == 0: clearForRetry()
      elif retrying:
        for n in notes: ide.messages.addNote(n)
      ide.compileDone(ok, exe, allowImports = valid == nil)
  var started = false
  try:
    if valid != nil and not valid():
      ide.buildPhase = beforePhase
      ide.buildForce = beforeForce
      return false
    started = compileProject(ide.project, prof, onLines, onDone, opts, mainPath = effectiveMain)
  except CatchableError as e:
    ide.buildPhase = bpIdle
    ide.buildForce = beforeForce
    ide.setPart(spState, "Ready")
    if not retrying:
      ide.checkOnSavePending = false
      ide.messages.clear()
      ide.clearErrorMarkers()
      ide.messages.showMessages()
    else:
      for n in notes: ide.messages.addNote(n)
    ide.messages.addNote("Cannot start build: " & e.msg, icError)
    ide.fail "Cannot start build: " & e.msg
    ide.refreshActions()
    return false
  if not started:
    ide.buildPhase = bpIdle
    ide.buildForce = beforeForce
    ide.setPart(spState, "Ready")
    ide.refreshActions()
    return false
  ide.checkOnSavePending = false       # this build reports on the saved files already
  if not retrying:
    ide.messages.clear()
    ide.clearErrorMarkers()
    ide.messages.showMessages()
    if mainWarn.len > 0: ide.messages.addNote(mainWarn, icWarning)
    for n in notes: ide.messages.addNote(n)
    for n in configNotes: ide.messages.addNote(n, icWarning)
  # after the messages were cleared: a warning about the settings file has to stay
  if phase.forRun and not retrying:      # a retry is the same run: its snapshot stays the first one
    ide.recordLastRunProfile(prof, ide.buildExePath)
  let checking = phase == bpChecking
  ide.setPart(spState, if checking: "Checking..." else: "Compiling...")
  ide.say (if checking: "Checking " else: "Compiling ") & ide.project.name & " [" & prof.name & "]"
  ide.buildStart = epochTime()
  ide.refreshActions()
  true

proc compile*(ide: IdeForm): bool =
  ## Project > Compile: saves everything, then runs the compiler in the
  ## background. Returns false when busy or without a project.
  ide.startBuild(bpCompiling)

proc build*(ide: IdeForm, valid: proc(): bool = nil): bool =
  ## Project > Build: like Compile, but the compiler is told to make everything
  ## again (`-f`).
  result = ide.startBuild(bpCompiling, force = true, valid = valid)
  when not defined(nimradNoAi):
    if result and valid != nil: ide.verifyingBuild = true

proc syntaxCheck*(ide: IdeForm): bool =
  ## Project > Syntax Check: `nim check` on the program file; the messages
  ## come like those of a compile, no program is made and nothing is recorded.
  ide.startBuild(bpChecking)

proc runCheckOnSave*(ide: IdeForm): bool {.discardable.} =
  ## The idle hook of `checkOnSave`: a save asked for a Syntax Check
  ## (`IdeForm.checkOnSavePending`); it runs when nothing else is building and
  ## the language server (which checks as you type) is not running.
  if not ide.checkOnSavePending: return false
  if not ide.settings.checkOnSave or lspReady() or ide.project == nil:
    ide.checkOnSavePending = false
    return false
  if ide.busy or ide.testDiscovering: return false
  ide.checkOnSavePending = false
  if ide.project.isFolder():
    ide.refreshMainTarget()
    if not ide.project.hasMainFile(): return false
  if not ide.programsAllowed: return false       # a save is no moment to ask
  ide.startBuild(bpChecking, saveFirst = false)

proc runProfile*(ide: IdeForm, profileId = "", notes: seq[string] = @[]): bool =
  ## Builds (if needed) and runs `profileId` (or the active build profile when
  ## empty). Records `lastRunProfile` and its snapshot so Rerun Last can repeat
  ## it and detect edits or removal.
  if ide.project == nil or ide.busy or ide.testDiscovering: return false
  let initial = ide.resolveTargetProfile(profileId)
  if not initial.ok: return false
  if not ide.saveAll(): return false
  let resolved = ide.resolveTargetProfile(profileId)
  if not resolved.ok: return false
  var mainWarn = ""
  if ide.project.isFolder():
    mainWarn = ide.refreshMainTarget().warning
  if not ide.project.hasMainFile():
    ide.reportNoMainFile()
    return false
  if not ide.offerTrust("run the program"): return false
  let prof = resolved.prof
  let opts = ide.buildOptions
  let exe = ide.project.profileExePath(prof)
  if ide.project.isUpToDate(prof, opts):
    ide.checkOnSavePending = false
    ide.messages.clear()
    ide.clearErrorMarkers()
    ide.messages.showMessages()
    if mainWarn.len > 0: ide.messages.addNote(mainWarn, icWarning)
    for n in notes: ide.messages.addNote(n, icInfo)
    ide.messages.addNote("Up to date: " & ide.project.name & " [" & prof.name & "] is not built again", icSuccess)
    ide.say "Up to date (" & prof.name & ")"
    ide.lastBuildOk = true
    ide.recordLastRunProfile(prof, exe)
    ide.startProgram(exe, prof.name, ide.project.profileRunArgs(prof),
                     ide.project.profileWorkingDir(prof))
    return true
  ide.startBuild(bpCompilingForRun, notes = notes, saveFirst = false, profileId = prof.id)

proc run*(ide: IdeForm): bool =
  ## Run > Run: builds (if needed), then starts the program for the active profile.
  ide.runProfile()

proc rerunLast*(ide: IdeForm): bool =
  ## Run > Rerun Last (`Shift+Ctrl+F9`): reruns the last selected build/run
  ## profile. Explicitly reports when that profile was removed or modified
  ## since the previous run instead of silently launching a stale executable.
  if ide.project == nil or ide.busy or ide.testDiscovering: return false
  let lastId = ide.project.lastRunProfile
  if lastId.len == 0:
    ide.say "No build profile has been run yet; use Run first"
    return false
  let found = ide.project.profileById(lastId)
  if not found.found:
    let label =
      if ide.lastRunProfileSnapshot.id == lastId and ide.lastRunProfileSnapshot.name.len > 0:
        "'" & ide.lastRunProfileSnapshot.name & "' (" & lastId & ")"
      else:
        "'" & lastId & "'"
    let msg = "Cannot rerun last profile " & label &
              ": profile was removed. Select another build profile."
    ide.messages.clear()
    ide.messages.showMessages()
    ide.messages.addNote(msg, icWarning)
    ide.fail msg
    ide.refreshBuildProfiles()
    return false
  let prof = found.prof
  var notes: seq[string]
  if ide.lastRunProfileSnapshot.id == prof.id and
     ide.lastRunProfileSnapshot.fingerprint.len > 0 and
     ide.lastRunProfileSnapshot.fingerprint != prof.profileFingerprint:
    let renamed =
      if ide.lastRunProfileSnapshot.name.len > 0 and ide.lastRunProfileSnapshot.name != prof.name:
        " (renamed from '" & ide.lastRunProfileSnapshot.name & "')"
      else: ""
    let msg = "Profile '" & prof.name & "'" & renamed &
              " changed since last run; running updated configuration (" &
              ide.project.profileDisplayExe(prof) & ")."
    notes.add msg
  ide.runProfile(prof.id, notes = notes)

proc checkDone(ide: IdeForm, ok: bool) =
  ide.messages.finish()
  ide.setPart(spState, "Ready")
  let dt = epochTime() - ide.buildStart
  if wasCancelled():
    ide.messages.addNote("Syntax check cancelled", icInfo)
    ide.say "Syntax check cancelled"
  elif ok:
    ide.messages.addNote("Syntax check passed: " & ide.project.name & " (" &
                         $ide.messages.warningCount & " warnings, " & secs(dt) & ")", icSuccess)
    ide.say "Syntax check passed"
  else:
    ide.failedPhase = bpChecking
    ide.messages.addNote("Syntax check found " & $ide.messages.errorCount & " errors, " &
                         $ide.messages.warningCount & " warnings (" & secs(dt) & ")", icError)
    ide.say "Syntax check failed"
    ide.markErrors()
    let first = ide.messages.firstError()
    if first >= 0: ide.messages.jump first
  ide.refreshActions()

proc compileDone(ide: IdeForm, ok: bool, exe: string, allowImports: bool) =
  let phase = ide.buildPhase
  let force = ide.buildForce
  ide.buildForce = false
  ide.buildPhase = bpIdle
  let serr = startError()
  if phase == bpChecking:
    if serr.len > 0:
      ide.messages.addNote("Cannot start build: " & serr, icError)
      ide.fail "Cannot start build: " & serr
    ide.checkDone(ok)
    return
  let dt = epochTime() - ide.buildStart
  if serr.len == 0: ide.messages.finish()
  let cancelled = wasCancelled()
  ide.lastBuildOk = ok and not cancelled
  if serr.len == 0 or phase notin {bpRetrying, bpRetryingForRun}:
    inc ide.buildCount
  let lines = ide.countLines
  ide.lastBuildInfo = $lines & " lines, " & secs(dt)
  ide.setPart(spBuild, ide.lastBuildInfo)
  ide.setPart(spState, "Ready")
  if cancelled:
    ide.messages.addNote("Build cancelled", icInfo)
    ide.say "Build cancelled"
  elif ok:
    ide.messages.addNote("Build succeeded: " & ide.project.name & " [" & ide.buildProfileName & "] (" &
                         $ide.messages.warningCount & " warnings, " & secs(dt) & ")", icSuccess)
    ide.say "Build succeeded"
    if not phase.forRun:           # a program that starts tells it by itself
      ide.notify("Build succeeded: " & ide.project.name & " (" & secs(dt) & ")", tkSuccess)
    if phase.forRun:
      let cur = ide.project.profileById(ide.buildProfileId)
      if not cur.found:
        let msg = "Build finished for removed profile '" & ide.buildProfileName &
                  "'; launch skipped."
        ide.messages.addNote(msg, icWarning)
        ide.sayWarning msg
      elif ide.buildProfileFingerprint.len > 0 and
           cur.prof.profileFingerprint != ide.buildProfileFingerprint:
        let msg = "Profile '" & cur.prof.name &
                  "' changed during build; launch skipped to avoid running an outdated configuration."
        ide.messages.addNote(msg, icWarning)
        ide.sayWarning msg
      else:
        ide.startProgram(exe, ide.buildProfileName, ide.buildProfileRunArgs, ide.buildProfileWorkDir)
  else:
    if serr.len > 0:
      ide.messages.addNote("Cannot start build: " & serr, icError)
      ide.fail "Cannot start build: " & serr
    elif allowImports and phase in {bpCompiling, bpCompilingForRun}:
      let added = ide.autoAddImports()
      if added.len > 0:
        # building again, with the imports it added (`startBuild` saves first)
        if ide.startBuild(if phase.forRun: bpRetryingForRun else: bpRetrying,
                          added, force, profileId = ide.buildProfileId): return
    ide.failedPhase = if phase.forRun: bpCompilingForRun else: bpCompiling
    ide.messages.addNote("Build failed: " & $ide.messages.errorCount & " errors, " &
                         $ide.messages.warningCount & " warnings (" & secs(dt) & ")", icError)
    ide.say "Build failed"
    if serr.len == 0:              # else a dialog has just said so
      ide.notify("Build failed: " & $ide.messages.errorCount &
                 (if ide.messages.errorCount == 1: " error" else: " errors"), tkError)
    ide.markErrors()
    let first = ide.messages.firstError()
    if first >= 0: ide.messages.jump first
  ide.refreshActions()

proc programReset*(ide: IdeForm) =
  ## Run > Program Reset: stops the running program (or the compiler). A test
  ## run stops as a whole: the files that wait are dropped, not started.
  ide.cancelTestScan()
  if ide.testActive:
    ide.testCancelled = true
    ide.testQueue.setLen 0
  case buildState()
  of bsRunning: stopProject()
  of bsCompiling: cancelCompile()
  of bsIdle: discard

proc waitIdle*(ide: IdeForm, seconds = 120.0): bool =
  ## Runs the event loop until no build or program is active (scripts, tests).
  let t0 = epochTime()
  while ide.busy:
    if epochTime() - t0 > seconds: return false
    Application.processMessages(20)
  Application.processMessages(0)
  true

proc applyQuickFix*(ide: IdeForm, msgIndex: int, fixIndex = 0): bool =
  ## Applies a fix of message `msgIndex` (see `applyFix`); after an added
  ## import the build that failed runs again.
  let outcome = ide.applyFix(msgIndex, fixIndex)
  if outcome == foAddedImport:
    let pid = ide.buildProfileId
    case ide.failedPhase
    of bpCompilingForRun: discard ide.runProfile(pid)
    of bpChecking: discard ide.syntaxCheck()
    else: discard ide.startBuild(bpCompiling, profileId = pid)
  outcome != foNone

proc quickFix*(ide: IdeForm): bool {.discardable.} =
  ## Ctrl+.: the fix of the selected message, else of the error at the caret,
  ## else of the first message that has one. Nothing while the form file's text
  ## is shown.
  let ed = ide.activeEditor
  if ed != nil and ed.textViewVisible:
    ide.say "Quick fixes are for the code view"
    return false
  let k = ide.fixTarget()
  k >= 0 and ide.applyQuickFix(k)
