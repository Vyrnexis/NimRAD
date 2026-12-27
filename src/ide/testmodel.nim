## The result tree of the test explorer: file > suite > test, with the state,
## failed checks and output of each. Pure Nim, no UI.
##
## Two things feed it and neither rebuilds the tree:
##
## * discovery (`applyDiscovery`, from `testscan`) adds and marks the nodes
##   the sources declare;
## * a run (`queue`, `startRun`, `applyEvent`, `finishRun`) records results.
##
## A node keeps its `id` (its index; never reused) for as long as it lives, and
## a refresh or a rerun only changes the fields of the nodes it concerns, so
## a view can keep expansion and selection by id. `takeChanged` returns the ids
## that changed since the last call (with their ancestors, whose state is
## derived from the children); `takeStructure` says when nodes were added,
## removed or moved. A node that vanished from the source is dropped only when
## it has no result; one with a result stays (`declared = false`) until its
## file runs again and does not report it.
##
## The state of a file or suite is derived: failed when a child or the file
## itself (compile error, aborted program) failed, running or queued while a
## child is, passed when every reported child passed (skipped ones do not
## count), else not run. A file without tests of its own (a script) takes its
## state from the exit code of the program.

import std/[strutils, tables, sets]
import ./[testscan, testparse]
export TestState, TestFailure, TestEvent, TestEventKind

const MaxLogLines* = 5000       ## what a file keeps of its compile and run output

type
  NodeKind* = enum nkFile, nkSuite, nkTest

  FileRecord = object
    ## The result a file had before a run started, for a run that is cancelled.
    kept: bool
    failures: seq[TestFailure]
    log: seq[string]
    aborted: bool
    exitCode, compileMs, durationMs: int

  TestNode* = object
    id*: int
    kind*: NodeKind
    alive*: bool
    name*: string             ## file: relative path with `/`; else the suite or test name
    suite*: string            ## tests: the suite name ("" outside one)
    parent*: int              ## -1 for a file
    children*: seq[int]       ## in display order
    path*: string             ## absolute path of the file the node is in
    line*: int                ## 1-based place of the declaration, 0 = unknown
    declared*: bool           ## the last scan found it
    reported*: bool           ## a run reported it (ever: a vanished test with a result stays)
    seen: bool                ## the current run reported it (see `beginFileRun`)
    usesUnittest*: bool       ## files only
    usesUnittest2*: bool      ## files only: the output has times after the names
    state*: TestState         ## own state (a test; a file without tests)
    prevState: TestState      ## what `queue` replaced
    durationMs*: int          ## -1 = unknown (files: the run, without the compile)
    compileMs*: int           ## files only, -1 = unknown
    stage*: string            ## files only: "compiling", "running" or ""
    failures*: seq[TestFailure]
    output*: seq[string]      ## tests: what it printed
    log*: seq[string]         ## files only: compile and run output, in order
    aborted*: bool            ## files only: the program ended without finishing
    exitCode*: int            ## files only; -1 until a run ended
    prior: FileRecord         ## files only: what `beginFileRun` cleared (see `finishRun`)

  TestTree* = object
    nodes*: seq[TestNode]
    files*: seq[int]          ## ids of the files, sorted by path
    byKey: Table[string, int]
    changed: seq[int]
    changedSet: HashSet[int]
    structure: bool
    notice*: string           ## said next to the summary (a rerun that is broader than asked)

  Counts* = object
    passed*, failed*, skipped*, notRun*, pending*: int
    filesFailed*: int         ## files that did not compile or whose program aborted (their tests, if any, are counted on their own)

  RunSelector* = object
    ## What to start for one file: all of it, or only the tests matching
    ## `filters` (the command line arguments of a `unittest` program).
    fileId*: int
    whole*: bool
    nodes*: seq[int]          ## the tests or suites to show as queued (not whole)
    filters*: seq[string]
    broader*: string          ## not empty: the filters also match tests that were not asked for (said on the Tests page)

# ---------------------------------------------------------------------- keys

func fileKey(rel: string): string = "f\0" & rel
func suiteKey(rel, suite: string): string = "s\0" & rel & "\0" & suite
func testKey(rel, suite, name: string): string = "t\0" & rel & "\0" & suite & "\0" & name

proc touch(t: var TestTree, id: int) =
  var i = id
  while i >= 0:
    if i notin t.changedSet:
      t.changedSet.incl i
      t.changed.add i
    i = t.nodes[i].parent

proc takeChanged*(t: var TestTree): seq[int] =
  ## The ids changed since the last call, parents after children.
  result = t.changed
  t.changed = @[]
  t.changedSet.clear()

proc takeStructure*(t: var TestTree): bool =
  ## Whether nodes were added, removed or moved since the last call.
  result = t.structure
  t.structure = false

func isAlive(t: TestTree, id: int): bool = id >= 0 and id < t.nodes.len and t.nodes[id].alive

# --------------------------------------------------------------------- nodes

proc newNode(t: var TestTree, kind: NodeKind, name: string, parent: int, path: string,
             key: string): int =
  result = t.nodes.len
  t.nodes.add TestNode(id: result, kind: kind, alive: true, name: name, parent: parent,
                       path: path, durationMs: -1, compileMs: -1, exitCode: -1)
  t.byKey[key] = result
  if parent >= 0: t.nodes[parent].children.add result
  t.structure = true
  t.touch result

proc removeNode(t: var TestTree, id: int) =
  ## Removes the node and everything below it.
  if not t.isAlive(id): return
  let kids = t.nodes[id].children
  for c in kids: t.removeNode c
  let n = t.nodes[id]
  let parent = n.parent
  if parent >= 0:
    let i = t.nodes[parent].children.find(id)
    if i >= 0: t.nodes[parent].children.delete i
    t.touch parent
  else:
    let i = t.files.find(id)
    if i >= 0: t.files.delete i
  let key = case n.kind
    of nkFile: fileKey(n.name)
    of nkSuite: suiteKey(t.nodes[parent].name, n.name)
    of nkTest:
      let owner = if t.nodes[parent].kind == nkSuite: t.nodes[parent].parent else: parent
      testKey(t.nodes[owner].name, n.suite, n.name)
  t.byKey.del key
  t.nodes[id].alive = false
  t.nodes[id].children = @[]
  t.nodes[id].failures = @[]
  t.nodes[id].output = @[]
  t.nodes[id].log = @[]
  t.structure = true

func fileOf*(t: TestTree, id: int): int =
  ## The file node `id` is in (itself for a file), -1 for a dead id.
  if not t.isAlive(id): return -1
  var i = id
  while t.nodes[i].parent >= 0: i = t.nodes[i].parent
  i

proc findFile*(t: TestTree, rel: string): int =
  t.byKey.getOrDefault(fileKey(rel), -1)

proc findFileByPath*(t: TestTree, path: string, same: proc(a, b: string): bool): int =
  ## The file node of the absolute `path` (`same` compares two paths).
  for id in t.files:
    if same(t.nodes[id].path, path): return id
  -1

proc findTest*(t: TestTree, fileId: int, suite, name: string): int =
  if not t.isAlive(fileId): return -1
  t.byKey.getOrDefault(testKey(t.nodes[fileId].name, suite, name), -1)

proc upsertFile(t: var TestTree, rel, path: string): int =
  result = t.findFile(rel)
  if result < 0:
    result = t.newNode(nkFile, rel, -1, path, fileKey(rel))
    t.files.add result
  t.nodes[result].path = path

proc upsertSuite(t: var TestTree, fileId: int, name: string): int =
  let rel = t.nodes[fileId].name
  result = t.byKey.getOrDefault(suiteKey(rel, name), -1)
  if result < 0:
    result = t.newNode(nkSuite, name, fileId, t.nodes[fileId].path, suiteKey(rel, name))

proc upsertTest(t: var TestTree, fileId: int, suite, name: string): int =
  result = t.findTest(fileId, suite, name)
  if result < 0:
    let parent = if suite.len > 0: t.upsertSuite(fileId, suite) else: fileId
    result = t.newNode(nkTest, name, parent, t.nodes[fileId].path,
                       testKey(t.nodes[fileId].name, suite, name))
    t.nodes[result].suite = suite

# ----------------------------------------------------------------- discovery

proc sortFiles(t: var TestTree) =
  var sorted = t.files
  for i in 1 ..< sorted.len:       # insertion sort: the list is nearly sorted
    var j = i
    while j > 0 and cmp(t.nodes[sorted[j - 1]].name, t.nodes[sorted[j]].name) > 0:
      swap(sorted[j - 1], sorted[j])
      dec j
  if sorted != t.files:
    t.files = sorted
    t.structure = true

proc applyDiscovery*(t: var TestTree, found: seq[TestFile]) =
  ## Adds the files, suites and tests of a scan and marks what the sources
  ## still declare. Results are untouched.
  var seen = initHashSet[int]()
  for f in found:
    let fid = t.upsertFile(f.rel, f.path)
    seen.incl fid
    t.nodes[fid].declared = true
    t.nodes[fid].usesUnittest = f.usesUnittest
    t.nodes[fid].usesUnittest2 = f.usesUnittest2
    # what this scan declares, to tell what vanished
    var declared = initHashSet[int]()
    for s in f.suites:
      let sid = t.upsertSuite(fid, s.name)
      declared.incl sid
      t.nodes[sid].declared = true
      t.nodes[sid].line = s.line
    for d in f.tests:
      let id = t.upsertTest(fid, d.suite, d.name)
      declared.incl id
      t.nodes[id].declared = true
      t.nodes[id].line = d.line
    if f.scanned:
      # what the file declared before and the scan no longer does
      var gone: seq[int]
      proc undeclare(t: var TestTree, id: int, gone: var seq[int]) =
        if t.nodes[id].declared:
          t.nodes[id].declared = false
          t.touch id
          if not t.nodes[id].reported: gone.add id
      for cid in t.nodes[fid].children:
        if t.nodes[cid].kind == nkSuite:
          for tid in t.nodes[cid].children:
            if tid notin declared: t.undeclare(tid, gone)
        if cid notin declared: t.undeclare(cid, gone)
      for id in gone:
        if t.isAlive(id): t.removeNode id
      # a suite with nothing left
      var empty: seq[int]
      for cid in t.nodes[fid].children:
        if t.nodes[cid].kind == nkSuite and t.nodes[cid].children.len == 0 and
           not t.nodes[cid].declared: empty.add cid
      for id in empty: t.removeNode id
    t.touch fid
  var vanished: seq[int]
  for id in t.files:
    if id notin seen: vanished.add id
  for id in vanished: t.removeNode id
  t.sortFiles()

# -------------------------------------------------------------------- states

func ownStateOf(n: TestNode): TestState = n.state

proc derivedState*(t: TestTree, id: int): TestState =
  ## The state shown for node `id`.
  if not t.isAlive(id): return tsNotRun
  let n = t.nodes[id]
  if n.kind == nkTest: return n.state
  if n.kind == nkFile:
    if n.state in {tsRunning, tsQueued}: return n.state
    if n.failures.len > 0 or n.aborted: return tsFailed
  var anyRunning, anyQueued, anyFailed, anyPassed, anySkipped = false
  var any = false
  for c in n.children:
    any = true
    case t.derivedState(c)
    of tsRunning: anyRunning = true
    of tsQueued: anyQueued = true
    of tsFailed: anyFailed = true
    of tsPassed: anyPassed = true
    of tsSkipped: anySkipped = true
    of tsNotRun: discard
  if anyRunning: return tsRunning
  if anyQueued: return tsQueued
  if anyFailed: return tsFailed
  if anyPassed: return tsPassed
  if anySkipped: return tsSkipped
  if n.kind == nkFile and not any: return n.state
  tsNotRun

proc counts*(t: TestTree): Counts =
  ## Tests by state; a file without tests counts as one.
  proc visit(t: TestTree, id: int, c: var Counts) =
    let n = t.nodes[id]
    if n.kind == nkTest or (n.kind == nkFile and n.children.len == 0):
      case t.derivedState(id)
      of tsPassed: inc c.passed
      of tsFailed: inc c.failed
      of tsSkipped: inc c.skipped
      of tsNotRun: inc c.notRun
      of tsQueued, tsRunning: inc c.pending
    else:
      for ch in n.children: t.visit(ch, c)
    if n.kind == nkFile and n.children.len > 0 and n.state notin {tsQueued, tsRunning} and
       (n.failures.len > 0 or n.aborted):
      inc c.filesFailed
  for f in t.files: t.visit(f, result)

func summary*(c: Counts): string =
  var parts: seq[string]
  if c.passed > 0: parts.add $c.passed & " passed"
  if c.failed > 0: parts.add $c.failed & " failed"
  if c.filesFailed > 0: parts.add $c.filesFailed & (if c.filesFailed == 1: " file failed" else: " files failed")
  if c.skipped > 0: parts.add $c.skipped & " skipped"
  if c.pending > 0: parts.add $c.pending & " running"
  if c.notRun > 0: parts.add $c.notRun & " not run"
  if parts.len == 0: "No tests" else: parts.join(", ")

func secs(ms: int): string =
  if ms < 1000: $ms & " ms" else: formatFloat(ms / 1000, ffDecimal, 1) & " s"

proc label*(t: TestTree, id: int): string =
  ## The text of the row of node `id`.
  if not t.isAlive(id): return ""
  let n = t.nodes[id]
  case n.kind
  of nkTest:
    result = n.name
    if n.durationMs >= 0: result.add "  (" & secs(n.durationMs) & ")"
  of nkSuite:
    result = n.name
  of nkFile:
    result = n.name
    if n.stage.len > 0: result.add "  [" & n.stage & "]"
    elif n.compileMs >= 0 or n.durationMs >= 0:
      var parts: seq[string]
      if n.compileMs >= 0: parts.add "build " & secs(n.compileMs)
      if n.durationMs >= 0: parts.add "run " & secs(n.durationMs)
      result.add "  (" & parts.join(", ") & ")"

# --------------------------------------------------------------------- runs

proc setState(t: var TestTree, id: int, s: TestState) =
  if t.nodes[id].state != s:
    t.nodes[id].state = s
  t.touch id

proc queueTest(t: var TestTree, id: int) =
  case t.nodes[id].kind
  of nkTest:
    if t.nodes[id].state notin {tsQueued, tsRunning}: t.nodes[id].prevState = t.nodes[id].state
    t.setState(id, tsQueued)
  else:
    for c in t.nodes[id].children: t.queueTest c

proc queue*(t: var TestTree, fileId: int, nodes: openArray[int] = []) =
  ## A file (or only the suites and tests `nodes` of it) is waiting to run: its
  ## tests show `tsQueued`, keeping what they had for `cancelPending`.
  if not t.isAlive(fileId): return
  var any = false
  for id in nodes:
    if t.isAlive(id) and t.fileOf(id) == fileId:
      t.queueTest id
      any = true
  if not any: t.queueTest fileId
  if t.nodes[fileId].state notin {tsQueued, tsRunning}: t.nodes[fileId].prevState = t.nodes[fileId].state
  t.setState(fileId, tsQueued)
  t.nodes[fileId].stage = "waiting"

proc startRun*(t: var TestTree, fileId: int, stage: string) =
  ## The file is being compiled or run (`stage`).
  if not t.isAlive(fileId): return
  if t.nodes[fileId].state notin {tsQueued, tsRunning}:
    t.nodes[fileId].prevState = t.nodes[fileId].state
  t.setState(fileId, tsRunning)
  t.nodes[fileId].stage = stage
  t.touch fileId

proc beginFileRun*(t: var TestTree, fileId: int) =
  ## A new run of the file: its own failures and log start again (the tests
  ## keep their results until the run reports them).
  if not t.isAlive(fileId): return
  # a run that is cancelled puts this back (`finishRun`): a compile failure or
  # an abort of the last run must survive a rerun that was stopped
  t.nodes[fileId].prior = FileRecord(
    kept: true, failures: t.nodes[fileId].failures, log: t.nodes[fileId].log,
    aborted: t.nodes[fileId].aborted, exitCode: t.nodes[fileId].exitCode,
    compileMs: t.nodes[fileId].compileMs, durationMs: t.nodes[fileId].durationMs)
  t.nodes[fileId].failures = @[]
  t.nodes[fileId].log = @[]
  t.nodes[fileId].aborted = false
  t.nodes[fileId].exitCode = -1
  t.nodes[fileId].compileMs = -1
  t.nodes[fileId].durationMs = -1
  proc forget(t: var TestTree, id: int) =
    for c in t.nodes[id].children:
      t.nodes[c].seen = false
      t.forget c
  t.forget fileId
  t.touch fileId

proc addLog*(t: var TestTree, fileId: int, lines: openArray[string]) =
  if not t.isAlive(fileId): return
  for l in lines: t.nodes[fileId].log.add l
  let over = t.nodes[fileId].log.len - MaxLogLines
  if over > 0: t.nodes[fileId].log = t.nodes[fileId].log[over .. ^1]
  t.touch fileId

proc setCompileResult*(t: var TestTree, fileId: int, ms: int) =
  if not t.isAlive(fileId): return
  t.nodes[fileId].compileMs = ms
  t.touch fileId

proc applyEvent*(t: var TestTree, fileId: int, ev: TestEvent) =
  ## A suite started or a test ended in the output of the file's program.
  if not t.isAlive(fileId): return
  case ev.kind
  of ekSuite:
    if ev.suite.len > 0:
      let sid = t.upsertSuite(fileId, ev.suite)
      t.touch sid
  of ekResult:
    let id = t.upsertTest(fileId, ev.suite, ev.name)
    t.nodes[id].reported = true
    t.nodes[id].seen = true
    t.nodes[id].state = ev.status
    t.nodes[id].durationMs = ev.durationMs
    t.nodes[id].failures = ev.failures
    t.nodes[id].output = ev.output
    if t.nodes[id].parent != fileId: t.nodes[t.nodes[id].parent].reported = true
    t.touch id

func tellsCrash(output: openArray[string]): bool =
  ## Whether the text after the last test is that of a program that crashed.
  for line in output:
    let s = line.strip
    if s.startsWith("Traceback (most recent call last)") or
       s.contains("Error: unhandled exception:") or s.startsWith("SIGSEGV:") or
       s.startsWith("SIGABRT:") or s.startsWith("SIGFPE:") or s.startsWith("SIGILL:") or
       s.startsWith("SIGBUS:"): return true
  false

proc finishRun*(t: var TestTree, fileId: int, exitCode: int, runMs: int, cancelled: bool,
                leftover: tuple[failures: seq[TestFailure], output: seq[string]],
                compiled: bool = true) =
  ## The file's program ended (or the compile failed: `compiled = false`, the
  ## failures are on the file already). Whatever is still queued or running
  ## goes back to what it was; a program that ended with an error and no failed
  ## test, that crashed, or that left the checks of a test that never ended, is a
  ## failed file. With a failed test std/unittest itself ends with 1: what the
  ## program prints after its last test does not make that an abort.
  if not t.isAlive(fileId): return
  let fid = fileId
  t.nodes[fid].stage = ""
  t.nodes[fid].exitCode = exitCode
  var anyReported = false
  var anyFailed = false
  proc revert(t: var TestTree, id: int) =
    for c in t.nodes[id].children: t.revert c
    if t.nodes[id].kind == nkTest and t.nodes[id].state in {tsQueued, tsRunning}:
      t.nodes[id].state = t.nodes[id].prevState
      t.touch id
  proc scan(t: TestTree, id: int, anyReported, anyFailed: var bool) =
    for c in t.nodes[id].children:
      if t.nodes[c].kind == nkTest:
        if t.nodes[c].seen: anyReported = true
        if t.nodes[c].seen and t.nodes[c].state == tsFailed: anyFailed = true
      else: t.scan(c, anyReported, anyFailed)
  t.revert fid
  t.scan(fid, anyReported, anyFailed)
  if compiled and not cancelled:
    t.nodes[fid].durationMs = runMs
    for f in leftover.failures: t.nodes[fid].failures.add f
    let died = leftover.failures.len > 0 or exitCode != 1 or leftover.output.tellsCrash
    if exitCode != 0 and (not anyFailed or died):
      t.nodes[fid].aborted = true
      if leftover.failures.len == 0:
        t.nodes[fid].failures.add TestFailure(text: "The program ended with exit code " & $exitCode)
    if not anyReported and t.nodes[fid].children.len == 0:
      # a script: its exit code is the result
      t.nodes[fid].state = if exitCode == 0: tsPassed else: tsFailed
      t.nodes[fid].reported = true
    else:
      t.nodes[fid].state = tsNotRun
      t.nodes[fid].reported = true
  else:
    t.nodes[fid].state = t.nodes[fid].prevState
    let prior = t.nodes[fid].prior
    if cancelled and prior.kept:
      # stopped before a result replaced it: the file is as the last run left it
      t.nodes[fid].failures = prior.failures
      t.nodes[fid].log = prior.log
      t.nodes[fid].aborted = prior.aborted
      t.nodes[fid].exitCode = prior.exitCode
      t.nodes[fid].compileMs = prior.compileMs
      t.nodes[fid].durationMs = prior.durationMs
  t.nodes[fid].prior = FileRecord()
  if t.nodes[fid].state in {tsQueued, tsRunning}: t.nodes[fid].state = tsNotRun
  t.touch fid

proc failCompile*(t: var TestTree, fileId: int, failures: seq[TestFailure]) =
  ## The file did not compile: its own failures say why, its tests keep their results.
  if not t.isAlive(fileId): return
  t.nodes[fileId].failures = failures
  t.nodes[fileId].aborted = true
  t.touch fileId

proc cancelPending*(t: var TestTree) =
  ## Stop: every queued or running node goes back to what it was.
  for id in 0 ..< t.nodes.len:
    if not t.nodes[id].alive: continue
    if t.nodes[id].state in {tsQueued, tsRunning}:
      t.nodes[id].state = t.nodes[id].prevState
      t.nodes[id].stage = ""
      t.touch id

proc forgetUnreported*(t: var TestTree, fileId: int) =
  ## After a whole run of the file that went to its end: tests that this run
  ## did not report and the sources do not declare are gone (a program that
  ## aborted may not have got to them).
  if not t.isAlive(fileId) or t.nodes[fileId].aborted: return
  var gone: seq[int]
  proc visit(t: TestTree, id: int, gone: var seq[int]) =
    for c in t.nodes[id].children:
      if t.nodes[c].kind == nkTest:
        if not t.nodes[c].declared and not t.nodes[c].seen: gone.add c
      else: t.visit(c, gone)
  t.visit(fileId, gone)
  for id in gone: t.removeNode id
  var empty: seq[int]
  for c in t.nodes[fileId].children:
    if t.nodes[c].kind == nkSuite and t.nodes[c].children.len == 0 and not t.nodes[c].declared:
      empty.add c
  for id in empty: t.removeNode id

# -------------------------------------------------------------------- reruns

func safeFilterName(s: string): bool =
  s.len > 0 and '*' notin s and "::" notin s and '\n' notin s

proc selectorFor*(t: TestTree, id: int): RunSelector =
  ## What to start to run node `id` alone.
  let fid = t.fileOf(id)
  if fid < 0: return RunSelector(fileId: -1)
  result = RunSelector(fileId: fid, whole: true)
  let n = t.nodes[id]
  case n.kind
  of nkFile: discard
  of nkSuite:
    if n.name.safeFilterName and t.nodes[fid].usesUnittest:
      result = RunSelector(fileId: fid, nodes: @[id], filters: @[n.name & "::*"])
  of nkTest:
    if n.name.safeFilterName and (n.suite.len == 0 or n.suite.safeFilterName) and
       t.nodes[fid].usesUnittest:
      result = RunSelector(fileId: fid, nodes: @[id],
                           filters: @[if n.suite.len > 0: n.suite & "::" & n.name else: n.name])
      if n.suite.len == 0:
        # a bare name matches that test in every suite too
        var also: seq[string]
        for c in t.nodes[fid].children:
          if t.nodes[c].kind == nkSuite:
            for tid in t.nodes[c].children:
              if t.nodes[tid].kind == nkTest and t.nodes[tid].name == n.name:
                result.nodes.add tid
                also.add t.nodes[c].name & "::" & n.name
        if also.len > 0:
          result.broader = "'" & n.name & "' also runs " & also.join(", ")

proc failedSelectors*(t: TestTree): seq[RunSelector] =
  ## The files to start again for the failed tests, in file order. A file that
  ## failed as a whole (compile error, aborted program) or has failed tests
  ## whose names cannot be a filter runs entirely.
  for fid in t.files:
    let f = t.nodes[fid]
    if f.state in {tsQueued, tsRunning}: continue
    var sel = RunSelector(fileId: fid)
    var failedTests = false
    var whole = f.aborted or f.failures.len > 0
    if f.children.len == 0:
      if t.derivedState(fid) == tsFailed: whole = true
    else:
      proc visit(t: TestTree, id: int, sel: var RunSelector, failedTests, whole: var bool) =
        for c in t.nodes[id].children:
          let n = t.nodes[c]
          if n.kind == nkTest:
            if n.state == tsFailed:
              failedTests = true
              let s = t.selectorFor(c)
              if s.whole: whole = true
              else:
                sel.filters.add s.filters
                for x in s.nodes:
                  if x notin sel.nodes: sel.nodes.add x
                if s.broader.len > 0:
                  sel.broader.add (if sel.broader.len > 0: "; " else: "") & s.broader
          else: t.visit(c, sel, failedTests, whole)
      t.visit(fid, sel, failedTests, whole)
    if whole:
      result.add RunSelector(fileId: fid, whole: true)
    elif failedTests:
      result.add sel

proc detailText*(t: TestTree, id: int): string =
  ## What the details pane shows for node `id`.
  if not t.isAlive(id): return ""
  let n = t.nodes[id]
  var parts: seq[string]
  case n.kind
  of nkFile:
    parts.add n.log
  of nkSuite:
    discard
  of nkTest:
    for f in n.failures:
      parts.add (if f.file.len > 0: f.file & "(" & $f.line & "): " else: "") & f.text
    parts.add n.output
  parts.join("\n")
