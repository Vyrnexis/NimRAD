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
import std/[os, strutils, times]
import ./[nimvclpath, project, builder, messages, ideconfig, icons,
          messagespanel, uniteditor, ideform, ideeditors, quickfixes]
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
  var files = @[ide.project.mainPath]
  for u in ide.project.units: files.add ide.project.nimPathOf(u)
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

proc compileDone(ide: IdeForm, ok: bool, exe: string)

proc startProgram(ide: IdeForm, exe: string) =
  let p = ide.project
  if p == nil: return
  if exe.len == 0 or not fileExists(exe):
    let msg = if exe.len > 0: "Cannot start built program: executable not found at " & exe
              else: "Cannot start program: build did not produce an executable"
    ide.messages.addNote(msg, icError)
    ide.fail msg
    ide.refreshActions()
    return
  ide.messages.addOutput "--- running " & exe.extractFilename & " ---"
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
  let started = runProject(p, exe, onLines, onExit)
  if started:
    ide.buildPhase = bpRunning
    ide.messages.showOutput()
    ide.setPart(spState, "Running")
    ide.say "Running " & p.name
    ide.updateCaption()
  else:
    ide.fail "Cannot start " & exe
  ide.refreshActions()
proc startBuild(ide: IdeForm, phase: BuildPhase, notes: seq[string] = @[],
                force = false, saveFirst = true): bool =
  ## Saves everything (unless `saveFirst` is false) and starts the compiler;
  ## `phase` is where the controller goes when it started.
  if ide.project == nil or ide.busy: return false
  if saveFirst and not ide.saveAll(): return false
  let retrying = phase in {bpRetrying, bpRetryingForRun}
  let beforePhase = ide.buildPhase
  let beforeForce = ide.buildForce
  ide.buildPhase = phase
  ide.buildForce = force
  let opts = ide.buildOptions
  let flagErr = ide.project.buildFlagError(opts)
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
  if ide.project.nimvclSrc.len == 0:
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
  var cleared = not retrying
  let clearForRetry = proc() =
    if not cleared:
      cleared = true
      ide.messages.clear()
      ide.clearErrorMarkers()
      ide.messages.showMessages()
      for n in notes: ide.messages.addNote(n)
  let onLines = proc(lines: seq[string]) =
    clearForRetry()
    ide.messages.feedLines(lines)
  let built = ide.project
  let onDone = proc(ok: bool, exe: string) =
    if ide.project != built:               # another project is open now: this result is not its
      ide.buildPhase = bpIdle
      ide.setPart(spState, "Ready")
      ide.refreshActions()
    else:
      if startError().len == 0: clearForRetry()
      elif retrying:
        for n in notes: ide.messages.addNote(n)
      ide.compileDone(ok, exe)
  var started = false
  try:
    started = compileProject(ide.project, onLines, onDone, opts)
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
    for n in notes: ide.messages.addNote(n)
  let checking = phase == bpChecking
  ide.setPart(spState, if checking: "Checking..." else: "Compiling...")
  ide.say (if checking: "Checking " else: "Compiling ") & ide.project.name
  ide.buildStart = epochTime()
  ide.refreshActions()
  true

proc compile*(ide: IdeForm): bool =
  ## Project > Compile: saves everything, then runs the compiler in the
  ## background. Returns false when busy or without a project.
  ide.startBuild(bpCompiling)

proc build*(ide: IdeForm): bool =
  ## Project > Build: like Compile, but the compiler is told to make everything
  ## again (`-f`).
  ide.startBuild(bpCompiling, force = true)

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
  if ide.busy: return false
  ide.checkOnSavePending = false
  ide.startBuild(bpChecking, saveFirst = false)

proc run*(ide: IdeForm): bool =
  ## Run > Run: builds, then starts the program. A program the last build made
  ## from exactly these files and arguments is not built again (`isUpToDate`;
  ## at any doubt it is).
  if ide.project == nil or ide.busy: return false
  if not ide.saveAll(): return false
  let opts = ide.buildOptions
  let exe = ide.project.exePath
  if ide.project.isUpToDate(opts):
    ide.checkOnSavePending = false
    ide.messages.clear()
    ide.clearErrorMarkers()
    ide.messages.showMessages()
    ide.messages.addNote("Up to date: " & ide.project.name & " is not built again", icSuccess)
    ide.say "Up to date"
    ide.lastBuildOk = true
    ide.startProgram(exe)
    return true
  ide.startBuild(bpCompilingForRun, saveFirst = false)  # saved before the freshness check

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

proc compileDone(ide: IdeForm, ok: bool, exe: string) =
  let phase = ide.buildPhase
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
    ide.messages.addNote("Build succeeded: " & ide.project.name & " (" & $ide.messages.warningCount &
                         " warnings, " & secs(dt) & ")", icSuccess)
    ide.say "Build succeeded"
    if phase.forRun: ide.startProgram(exe)
  else:
    if serr.len > 0:
      ide.messages.addNote("Cannot start build: " & serr, icError)
      ide.fail "Cannot start build: " & serr
    elif phase in {bpCompiling, bpCompilingForRun}:
      let added = ide.autoAddImports()
      if added.len > 0:
        # building again, with the imports it added (`startBuild` saves first)
        if ide.startBuild(if phase.forRun: bpRetryingForRun else: bpRetrying, added, ide.buildForce): return
    ide.failedPhase = if phase.forRun: bpCompilingForRun else: bpCompiling
    ide.messages.addNote("Build failed: " & $ide.messages.errorCount & " errors, " &
                         $ide.messages.warningCount & " warnings (" & secs(dt) & ")", icError)
    ide.say "Build failed"
    ide.markErrors()
    let first = ide.messages.firstError()
    if first >= 0: ide.messages.jump first
  ide.refreshActions()

proc programReset*(ide: IdeForm) =
  ## Run > Program Reset: stops the running program (or the compiler).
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
    case ide.failedPhase
    of bpCompilingForRun: discard ide.run()
    of bpChecking: discard ide.syntaxCheck()
    else: discard ide.compile()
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
