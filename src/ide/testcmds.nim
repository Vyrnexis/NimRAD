## The test explorer's commands: find the project's tests, run a file, a
## suite, a test, all of them, or the ones that failed, and put the results in
## the Tests page of Messages (`testpanel`, from the tree of `testmodel`).
##
## A test file is compiled with the build the active profile describes
## (`builder.compileFile`, output and nimcache below `<profile output>/tests`)
## and its program is started with the tests to run as arguments
## (`Suite::test`, see `testparse`). Both jobs go through `builder`, so they
## are in the background, one at a time, stopped by Program Reset, and exclude
## a build or a run of the project. The files wait in `IdeForm.testQueue`; each
## job's end starts the next. The compile and run output of a file belongs to
## its row (`testmodel.log`): the build messages, the Output page and the
## search results are never touched.

import std/[os, strutils, times]
import nimvcl
import ./[project, builder, messages, messagespanel, testpanel, testmodel,
          testparse, testscan, testworker, fileio, ideform, ideeditors, buildcontroller, trustcmds]

proc syncTests*(ide: IdeForm) =
  ## Brings the Tests page up to date with `testTree`.
  ide.messages.tests.sync(ide.testTree)
  ide.syncTestButtons()

proc useProject(ide: IdeForm) =
  if ide.testProject != ide.project:
    ide.testTree = TestTree()
    ide.testProject = ide.project
    ide.messages.tests.clear()

proc requestDiscovery(ide: IdeForm, applied: proc()): bool =
  ## True means accepted. Only the matching scan can continue a run.
  if ide.project == nil or ide.testDiscovering or ide.testActive or ide.busy: return false
  ide.useProject()
  let project = ide.project
  let dir = project.dir
  let panel = ide.messages.tests
  ide.testDiscovering = true
  ide.showPanel(ide.pnlMessages)
  ide.messages.showTests()
  panel.setDiscoveryStatus("Finding tests...")
  ide.refreshActions()
  discard startDiscovery(dir, proc(d: Discovery, error: string) =
    ide.testDiscovering = false
    panel.setDiscoveryStatus("")
    ide.refreshActions()
    if ide.project != project or ide.testProject != project or project.dir != dir or
        ide.gitChangesClosed or ide.testActive: return
    if error.len > 0:
      panel.setDiscoveryStatus("Scan failed. Try Refresh.")
      ide.say "Tests: cannot discover tests: " & error
      return
    ide.testTree.applyDiscovery(d.files)
    var say = $d.files.len & " test files"
    if d.truncated: say.add " (the first " & $MaxFiles & ")"
    if d.skipped > 0: say.add " (" & $d.skipped & " skipped)"
    ide.syncTests()
    ide.say "Tests: " & say
    if applied != nil: applied())
  result = true

proc refreshTests*(ide: IdeForm) =
  ## Refresh in the background, preserving existing results.
  discard ide.requestDiscovery(nil)

# ------------------------------------------------------------------ running

proc testBuildOptions(ide: IdeForm): BuildOptions =
  result = defaultBuildOptions()
  result.nimExe = ide.settings.nimPath
  result.hints = ide.settings.showHints
  result.styleCheck = ide.settings.styleCheck

proc ownFile(ide: IdeForm): proc(file: string): bool =
  let dir = if ide.project != nil: canonicalPath(ide.project.dir) else: ""
  result = proc(file: string): bool = dir.len > 0 and isInside(file, dir)

proc nextTestFile(ide: IdeForm)

proc finishTests(ide: IdeForm) =
  let cancelled = ide.testCancelled
  ide.testAllowed = nil
  ide.testActive = false
  ide.testCancelled = false
  ide.testQueue.setLen 0
  ide.testCurrent = RunSelector(fileId: -1)
  ide.buildPhase = bpIdle
  ide.testTree.cancelPending()
  ide.setPart(spState, "Ready")
  let dt = epochTime() - ide.testStart
  let text = if cancelled: "Tests stopped" else: "Tests: " & ide.testTree.counts.summary
  ide.say text & " (" & formatFloat(dt, ffDecimal, 1) & " s)"
  ide.syncTests()
  ide.updateCaption()
  ide.refreshActions()

proc endFile(ide: IdeForm) =
  ide.syncTests()
  if ide.testCancelled or ide.testQueue.len == 0: ide.finishTests()
  else: ide.nextTestFile()

proc compileFailures(ide: IdeForm, log: seq[string]): seq[TestFailure] =
  ## The errors of the compile as failures of the file.
  for m in ide.testMessages.flush():
    if m.kind == MessageKind.mkError:
      result.add TestFailure(file: m.file, line: m.line, col: m.col, text: m.text)
  if result.len == 0:
    var tail: seq[string]
    for i in countdown(log.high, 0):
      if log[i].strip.len > 0: tail.insert(log[i], 0)
      if tail.len == 5: break
    result.add TestFailure(text: if tail.len > 0: tail.join("\n") else: "The test file did not compile")

proc runBuilt(ide: IdeForm, sel: RunSelector, exe: string) =
  let fid = sel.fileId
  let p = ide.project
  ide.testParser = UnittestParser(durations: ide.testTree.nodes[fid].usesUnittest2)
  ide.testTree.startRun(fid, "running")
  ide.testStageStart = epochTime()
  let own = ide.ownFile()
  # only a file that uses unittest prints what the parser reads; another
  # program's output (a script that echoes `[FAILED] x`) is just output and its
  # exit code is its result
  let parses = ide.testTree.nodes[fid].usesUnittest
  let onLines = proc(lines: seq[string]) =
    if ide.testCurrent.fileId != fid: return
    ide.testTree.addLog(fid, lines)
    if parses:
      for l in lines:
        for ev in ide.testParser.feed(l, own): ide.testTree.applyEvent(fid, ev)
    ide.syncTests()
  let onExit = proc(code: int) =
    if ide.testCurrent.fileId != fid: return
    let cancelled = wasCancelled() or ide.testCancelled
    let ms = int((epochTime() - ide.testStageStart) * 1000)
    ide.testTree.finishRun(fid, code, ms, cancelled, ide.testParser.leftover)
    if not cancelled and sel.whole: ide.testTree.forgetUnreported(fid)
    ide.endFile()
  var started = false
  try:
    started = runProject(p, exe, if sel.whole: @[] else: sel.filters,
                         p.profileWorkingDir(ide.testProfile), onLines, onExit)
  except CatchableError as e:
    ide.testTree.addLog(fid, ["Cannot start " & exe & ": " & e.msg])
  if not started:
    ide.testTree.failCompile(fid, @[TestFailure(text: "Cannot start " & exe)])
    ide.testTree.finishRun(fid, -1, 0, false, (failures: @[], output: @[]), compiled = false)
    ide.endFile()

proc verifiedTestSource(ide: IdeForm, path: string): tuple[path, error: string] =
  ## The test file to compile, checked again now (discovery may be long ago): an
  ## ordinary file that still lies inside the project once links are resolved.
  ## `path` is the canonical file, so a link swapped in since is never followed
  ## to somewhere else by the compiler. `error` says why a file is refused.
  let name = path.extractFilename
  try:
    if not fileExists(path): return ("", name & " is no longer there")
    # the file the system really opens: every link and (on Windows) junction on
    # the way followed (`canonicalPath` does not do that for a junction there)
    let physical = physicalPath(path)
    if not isRegularFile(physical): return ("", name & " is no longer an ordinary file")
    if not insideDestination(physical, physicalPath(ide.project.dir)):
      return ("", name & " now leads outside the project; it was not compiled")
    (physical, "")
  except CatchableError as e:
    ("", "Cannot check " & name & ": " & e.msg)

proc nextTestFile(ide: IdeForm) =
  ## Starts the compile of the next file of the queue (all done: the end).
  while ide.testQueue.len > 0:
    if ide.testAllowed != nil and not ide.testAllowed():
      ide.testCancelled = true
      break
    let sel = ide.testQueue[0]
    ide.testQueue.delete 0
    let fid = sel.fileId
    if fid < 0 or fid >= ide.testTree.nodes.len or not ide.testTree.nodes[fid].alive: continue
    ide.testCurrent = sel
    let p = ide.project
    let prof = ide.testProfile
    let node = ide.testTree.nodes[fid]
    ide.testTree.beginFileRun fid
    ide.testTree.startRun(fid, "compiling")
    ide.testStageStart = epochTime()
    ide.testMessages = MessageParser()
    ide.syncTests()
    ide.setPart(spState, "Testing...")
    ide.say "Testing " & node.name
    let onLines = proc(lines: seq[string]) =
      if ide.testCurrent.fileId != fid: return
      var clean: seq[string]
      for l in lines:
        clean.add stripAnsi(l)
        ide.testMessages.feed l
      ide.testTree.addLog(fid, clean)
      ide.syncTests()
    let onDone = proc(ok: bool, exe: string) =
      if ide.testCurrent.fileId != fid: return
      if ide.testAllowed != nil and not ide.testAllowed(): ide.testCancelled = true
      let cancelled = wasCancelled() or ide.testCancelled
      let serr = startError()
      let ms = int((epochTime() - ide.testStageStart) * 1000)
      let log = ide.testTree.nodes[fid].log
      if cancelled:
        discard ide.testMessages.flush()
        ide.testTree.finishRun(fid, -1, 0, true, (failures: @[], output: @[]), compiled = false)
        ide.endFile()
      elif not ok:
        var fails = ide.compileFailures(log)
        if serr.len > 0: fails.insert TestFailure(text: "Cannot start build: " & serr), 0
        ide.testTree.failCompile(fid, fails)
        ide.testTree.finishRun(fid, -1, 0, false, (failures: @[], output: @[]), compiled = false)
        ide.endFile()
      else:
        discard ide.testMessages.flush()
        ide.testTree.setCompileResult(fid, ms)
        ide.runBuilt(sel, exe)
    var source = ide.verifiedTestSource(node.path)
    if source.error.len == 0 and not ide.fileTrusted(source.path):
      source.error = "Not run: " & source.path.parentDir & " is not a trusted folder"
    if source.error.len > 0:
      ide.testTree.failCompile(fid, @[TestFailure(text: source.error)])
      ide.testTree.finishRun(fid, -1, 0, false, (failures: @[], output: @[]), compiled = false)
      ide.syncTests()
      continue
    var started = false
    try:
      started = compileFile(p, prof, source.path, p.fileBuildPaths(prof, node.path), onLines, onDone,
                            ide.testBuildOptions)
    except CatchableError as e:
      ide.testTree.failCompile(fid, @[TestFailure(text: "Cannot start build: " & e.msg)])
      ide.testTree.finishRun(fid, -1, 0, false, (failures: @[], output: @[]), compiled = false)
      ide.syncTests()
      continue
    if started: return
    ide.testTree.failCompile(fid, @[TestFailure(text: "Another build or program is running")])
    ide.testTree.finishRun(fid, -1, 0, false, (failures: @[], output: @[]), compiled = false)
  ide.finishTests()

proc startTests*(ide: IdeForm, selectors: seq[RunSelector], valid: proc(): bool = nil): bool =
  ## Runs the files (or the tests of them) in `selectors`, one after the other.
  ## False (and said) when nothing can start: no project, something running,
  ## nothing to run, or a save that failed.
  if ide.project == nil: return false
  if ide.testDiscovering: return false
  if ide.busy or ide.testActive:
    ide.say "Tests: a build or program is running"
    return false
  var sels: seq[RunSelector]
  for s in selectors:
    if s.fileId >= 0 and s.fileId < ide.testTree.nodes.len and ide.testTree.nodes[s.fileId].alive:
      sels.add s
  if sels.len == 0:
    ide.say "Tests: nothing to run"
    return false
  if not ide.offerTrust("run the tests"): return false
  if valid != nil and not valid(): return false
  if not ide.saveAll(): return false
  ide.testAllowed = valid
  ide.testProfile = ide.project.activeBuildProfile
  ide.testQueue = sels
  ide.testActive = true
  ide.testCancelled = false
  ide.testStart = epochTime()
  ide.buildPhase = bpTesting
  ide.testTree.notice = ""
  for s in sels:
    ide.testTree.queue(s.fileId, s.nodes)
    if s.broader.len > 0:
      ide.testTree.notice.add (if ide.testTree.notice.len > 0: "; " else: "") & "Rerun is broader: " & s.broader
  if ide.testTree.notice.len > 0: ide.say "Tests: " & ide.testTree.notice
  ide.messages.showTests()
  ide.syncTests()
  ide.updateCaption()
  ide.nextTestFile()
  ide.refreshActions()
  true

proc runAllTests*(ide: IdeForm, valid: proc(): bool = nil): bool {.discardable.} =
  ## Queue a run of every test file. Returns whether discovery was accepted.
  result = ide.requestDiscovery(proc() =
    if valid != nil and not valid(): return
    var sels: seq[RunSelector]
    for fid in ide.testTree.files: sels.add RunSelector(fileId: fid, whole: true)
    if sels.len == 0:
      ide.say "Tests: no test files in tests/ or test/"
    else:
      discard ide.startTests(sels, valid))

proc runTestFile*(ide: IdeForm): bool {.discardable.} =
  ## Capture the target now so switching editors during discovery cannot change it.
  if ide.project == nil: return false
  let ed = ide.activeEditor
  let path = if ed != nil: ide.editorFilePath(ed) else: ""
  let sel = ide.messages.tests.selectedNodeId()
  result = ide.requestDiscovery(proc() =
    let fid = ide.testTree.findFileByPath(path, proc(a, b: string): bool = cmpPaths(a, b) == 0)
    if fid >= 0:
      discard ide.startTests(@[RunSelector(fileId: fid, whole: true)])
    elif sel >= 0 and sel < ide.testTree.nodes.len and ide.testTree.nodes[sel].alive:
      discard ide.startTests(@[ide.testTree.selectorFor(sel)])
    else:
      ide.say "Tests: the file in the editor is not a test file; select one in Tests")

proc runTestNode*(ide: IdeForm, nodeId: int): bool {.discardable.} =
  ## The Run button of the Tests page: the selected file, suite or test, else
  ## what Run Test File runs.
  if ide.project == nil: return false
  if nodeId >= 0 and nodeId < ide.testTree.nodes.len and ide.testTree.nodes[nodeId].alive:
    return ide.startTests(@[ide.testTree.selectorFor(nodeId)])
  ide.runTestFile()

proc rerunFailedTests*(ide: IdeForm): bool {.discardable.} =
  ## Run > Rerun Failed Tests: only the tests that failed (their files whole
  ## when the file itself failed).
  if ide.project == nil or ide.testDiscovering: return false
  ide.useProject()
  let sels = ide.testTree.failedSelectors()
  if sels.len == 0:
    ide.messages.showTests()
    ide.say "Tests: nothing failed"
    return false
  ide.startTests(sels)

proc stopTests*(ide: IdeForm) =
  ## Stops the running file and drops the ones that wait.
  if ide.testDiscovering:
    ide.cancelTestScan()
    return
  if not ide.testActive: return
  ide.testCancelled = true
  ide.testQueue.setLen 0
  ide.testTree.cancelPending()
  ide.syncTests()
  ide.programReset()

proc waitTests*(ide: IdeForm, seconds = 300.0): bool =
  ## Runs the event loop until the tests ended (scripts, tests).
  let t0 = epochTime()
  while discoveryRunning() or ide.testActive or ide.busy:
    if epochTime() - t0 > seconds: return false
    Application.processMessages(20)
  Application.processMessages(0)
  true

# --------------------------------------------------------------------- panel

proc jumpToTest*(ide: IdeForm, nodeId, failure: int): bool {.discardable.} =
  ## What a double click on a row of the Tests page does: opens the file at the
  ## failed check, else at the declaration.
  if nodeId < 0 or nodeId >= ide.testTree.nodes.len or not ide.testTree.nodes[nodeId].alive: return false
  let n = ide.testTree.nodes[nodeId]
  var file = n.path
  var line = max(n.line, 1)
  var col = 1
  var fs: seq[TestFailure]
  if failure >= 0 and failure < n.failures.len: fs.add n.failures[failure]
  else: fs = n.failures
  for f in fs:
    if f.line > 0:
      file = if f.file.len > 0: f.file else: n.path
      line = f.line
      col = max(f.col, 1)
      break
  ide.jumpTo(file, line, col)

const DefaultMessagesShare* = 0.21f32

proc setupTests*(ide: IdeForm) =
  ## Connects the Tests page to the commands (called once, with the IDE).
  let t = ide.messages.tests
  var firstVisit = true
  ide.messages.root.onChange = proc(sender: Control) =
    if not firstVisit or ide.messages.root.activePageIndex != TestsPage: return
    if ide.pnlMessages == nil or ide.pnlEditors == nil: return
    let group = ide.pnlMessages.group
    if group == nil or not (group.parent of DockSplit): return
    firstVisit = false
    # Only grow the default bottom split. Respect custom layouts and later drags.
    let split = DockSplit(group.parent)
    let editors = ide.pnlEditors.group
    # Leave room for the two tab strips, toolbar, splitter and two output lines.
    let desired = 150 + 3 * t.tree.itemHeight()
    if split.orientation == orVertical and split.weights.len == 2 and
        abs(split.weights[1] - DefaultMessagesShare) < 0.0001 and
        editors != nil and editors.parent == split and group.top > editors.top and
        group.height < desired:
      ide.pnlMessages.setSize(desired)
  t.onRun = proc(nodeId: int) = ide.runTestNode(nodeId)
  t.onRunAll = proc() = ide.runAllTests()
  t.onRerunFailed = proc() = ide.rerunFailedTests()
  t.onStop = proc() = ide.stopTests()
  t.onRefresh = proc() = ide.refreshTests()
  t.onActivate = proc(nodeId, failure: int) = ide.jumpToTest(nodeId, failure)
  t.onSelect = proc() = t.showDetails(ide.testTree)
