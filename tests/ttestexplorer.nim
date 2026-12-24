## The test explorer in the IDE: discovery, running files, rerunning failures,
## jumping to a failed check, stopping, and keeping the build output apart.
import std/[unittest, os, strutils, sequtils, times]
import nimvcl
import ide/[fileio, project, builder, mainform, ideform, ideeditors, projectcommands,
            buildcontroller, messagespanel, testcmds, testworker, testscan, testmodel, testparse, testpanel,
            idedialogs, uniteditor, ideui, actions, session, ideconfig]

if not existsEnv("SDL_VIDEO_DRIVER"): putEnv("SDL_VIDEO_DRIVER", "offscreen")
putEnv("SDL_RENDER_DRIVER", "software")
Application.reraiseDefects = true

let root = canonicalPath(getTempDir()) / ("nimrad-testexplorer-" & $getCurrentProcessId())
removeDir root
createDir root

const
  unitSrc = """
import std/unittest
suite "Alpha":
  test "passes":
    check 1 + 1 == 2
  test "fails once":
    let x = 3
    check x == 4
  test "raises":
    raise newException(ValueError, "boom")
  test "skipped":
    skip()
suite "Beta":
  test "ok":
    echo "printing"
    check true
"""
  abortSrc = """
import std/unittest
suite "S":
  test "first":
    check true
  test "second":
    require 1 == 2
  test "third":
    check true
"""
  slowSrc = """
import std/[os, unittest]
suite "Slow":
  test "sleeps":
    echo "sleeping"
    stdout.flushFile
    sleep(120000)
"""

proc mkProject(name: string): string =
  let d = root / name
  createDir d / "tests"
  writeFile(d / name & ".nim", "echo \"main program\"\n")
  writeFile(d / "tests" / "ta.nim", unitSrc)
  writeFile(d / "tests" / "tb.nim", "echo \"script ran\"\n")
  writeFile(d / "tests" / "tbad.nim", "echo nothere\n")
  writeFile(d / "tests" / "tabort.nim", abortSrc)
  writeFile(d / "tests" / "helper.nim", "echo 1\n")
  var p = Project(filePath: d / name & ".nimproj", name: name, mainFile: name & ".nim",
                  outputDir: "build")
  p.save()
  p.filePath

proc stateOf(ide: IdeForm, file: string, suite = "", name = ""): TestState =
  let fid = ide.testTree.findFile("tests/" & file)
  if name.len == 0: return ide.testTree.derivedState(fid)
  ide.testTree.derivedState(ide.testTree.findTest(fid, suite, name))

Application.init()

suite "test explorer":
  let ide = newIdeForm(settingsFile = root / "settings.json")
  ide.projectLockDir = root / "locks"
  ide.showWindow(1024, 720)
  ide.showError = proc(text: string) = echo "ERROR: " & text
  ide.askSave = proc(unitName: string): SaveChoice = scSave
  let path = mkProject("proj")
  var buildCaptions: seq[string]
  var buildOutput = ""

  test "only the latest discovery delivers, on the UI thread":
    let uiThread = getThreadId()
    var stale = false
    var deliveredBy = -1
    discard startDiscovery(root, proc(d: Discovery, error: string) = stale = true)
    discard startDiscovery(root / "proj", proc(d: Discovery, error: string) =
      if error.len == 0 and d.files.len == 4: deliveredBy = getThreadId())
    check deliveredBy == -1
    require ide.waitTests(60)
    check deliveredBy == uiThread
    check not stale

  test "closing a project before delivery drops its pending discovery":
    require ide.openProject(mkProject("old"))
    require ide.runAllTests()
    check discoveryRunning()
    check ide.testDiscovering
    check not ide.testActive
    require ide.closeProject()
    check not ide.testDiscovering
    require ide.waitTests(60)
    check not ide.testActive
    check ide.testTree.files.len == 0
    check ide.messages.tests.tree.items.count == 0

  test "discovery lists the test files and their tests, not the helpers":
    check ide.openProject(path)
    ide.refreshTests()
    require ide.waitTests(60)
    check ide.testTree.files.mapIt(ide.testTree.nodes[it].name) ==
      @["tests/ta.nim", "tests/tabort.nim", "tests/tb.nim", "tests/tbad.nim"]
    let ta = ide.testTree.findFile("tests/ta.nim")
    check ide.testTree.findTest(ta, "Alpha", "passes") >= 0
    check ide.testTree.findTest(ta, "Beta", "ok") >= 0
    check ide.stateOf("ta.nim") == tsNotRun
    check ide.messages.tests.rowOf(ta) != nil
    check "10 not run" in ide.messages.tests.summary.caption

  test "compact Tests fits three rows and respects subsequent resizing":
    ide.settle()
    let panel = ide.messages.tests
    check panel.tree.height >= 3 * panel.tree.itemHeight
    check not panel.details.visible
    let fid = ide.testTree.findFile("tests/tb.nim")
    ide.testTree.addLog(fid, ["Example output"])
    panel.select(fid)
    ide.settle()
    check panel.details.visible
    check panel.tree.height >= 3 * panel.tree.itemHeight() + panel.tree.padding.vertical
    ide.pnlMessages.setSize(170)
    ide.settle()
    let resized = ide.pnlMessages.group.height
    ide.messages.showMessages()
    ide.messages.showTests()
    ide.settle()
    check ide.pnlMessages.group.height == resized

  test "Stop cancels a scan before delivery and a new scan can start immediately":
    require ide.runAllTests()
    check "Finding tests" in ide.messages.tests.summary.caption
    ide.stopTests()
    check not ide.testDiscovering
    check ide.messages.tests.runAllButton.enabled
    ide.refreshTests()
    require ide.waitTests(60)
    check not ide.testActive
    check ide.stateOf("ta.nim") == tsNotRun
    require ide.runTestFile()
    ide.programReset()
    require ide.waitTests(60)
    check not ide.testDiscovering
    check not ide.testActive

  test "a missing project directory reports a scan failure and keeps previous results":
    let saved = ide.project.filePath
    try:
      ide.project.filePath = root / "missing" / "lost.nimproj"
      require ide.runAllTests()
      require ide.waitTests(60)
      check "Scan failed" in ide.messages.tests.summary.caption
      check ide.messages.tests.refreshButton.enabled
      check ide.testTree.files.len == 4
      check ide.stateOf("ta.nim") == tsNotRun
    finally:
      ide.project.filePath = saved
    ide.refreshTests()
    require ide.waitTests(60)
    check "Scan failed" notin ide.messages.tests.summary.caption

  test "Run Test File keeps the selected target while discovery is pending":
    let panel = ide.messages.tests
    panel.select(ide.testTree.findFile("tests/tb.nim"))
    require ide.runTestFile()
    panel.select(ide.testTree.findFile("tests/tbad.nim"))
    require ide.waitTests(180)
    check ide.stateOf("tb.nim") == tsPassed
    check ide.stateOf("tbad.nim") == tsNotRun

  test "a build first, to see its output survive":
    check ide.compile()
    check ide.waitIdle(180)
    check ide.lastBuildOk
    buildCaptions = @[]
    for i in 0 ..< ide.messages.list.items.count: buildCaptions.add ide.messages.list.items[i].caption
    buildOutput = ide.messages.output.text
    check buildCaptions.len > 0

  test "run all: results per file, test and failed check":
    check ide.runAllTests()
    check ide.testDiscovering
    check not ide.testActive
    check not ide.runAllTests()
    check not ide.runTestFile()
    check not ide.rerunFailedTests()
    check not ide.messages.tests.runAllButton.enabled
    check not ide.messages.tests.refreshButton.enabled
    check ide.messages.tests.stopButton.enabled
    check not ide.acts[aRunAllTests].enabled
    check ide.acts[aReset].enabled
    ide.refreshTests()  # cannot supersede the pending Run All
    check not ide.run()                              # busy: the project cannot run meanwhile
    check ide.waitTests(600)
    check not ide.testActive
    check ide.buildPhase == bpIdle
    check ide.stateOf("ta.nim", "Alpha", "passes") == tsPassed
    check ide.stateOf("ta.nim", "Alpha", "fails once") == tsFailed
    check ide.stateOf("ta.nim", "Alpha", "raises") == tsFailed
    check ide.stateOf("ta.nim", "Alpha", "skipped") == tsSkipped
    check ide.stateOf("ta.nim", "Beta", "ok") == tsPassed
    check ide.stateOf("ta.nim") == tsFailed
    check ide.stateOf("tb.nim") == tsPassed                     # a script: its exit code
    check ide.stateOf("tbad.nim") == tsFailed
    check ide.stateOf("tabort.nim") == tsFailed
    check ide.stateOf("tabort.nim", "S", "first") == tsPassed
    let ta = ide.testTree.findFile("tests/ta.nim")
    let failed = ide.testTree.findTest(ta, "Alpha", "fails once")
    check ide.testTree.nodes[failed].failures.len == 1
    check ide.testTree.nodes[failed].failures[0].line == 7
    check ide.testTree.nodes[failed].failures[0].file.extractFilename == "ta.nim"
    check "Check failed: x == 4" in ide.testTree.nodes[failed].failures[0].text
    let raised = ide.testTree.findTest(ta, "Alpha", "raises")
    check ide.testTree.nodes[raised].failures[0].line == 9
    check "boom" in ide.testTree.nodes[raised].failures[0].text
    check "printing" in ide.testTree.nodes[ide.testTree.findTest(ta, "Beta", "ok")].output
    # the compile error is the file's own failure, with its place
    let bad = ide.testTree.findFile("tests/tbad.nim")
    check ide.testTree.nodes[bad].failures.len >= 1
    check ide.testTree.nodes[bad].failures[0].line == 1
    check "nothere" in ide.testTree.nodes[bad].failures[0].text
    # the program that stopped in `require` left its check on the file
    let ab = ide.testTree.findFile("tests/tabort.nim")
    check ide.testTree.nodes[ab].aborted
    check ide.testTree.nodes[ab].failures[0].line == 6
    check "script ran" in ide.testTree.nodes[ide.testTree.findFile("tests/tb.nim")].log
    check ide.testTree.nodes[ta].durationMs >= 0 and ide.testTree.nodes[ta].compileMs >= 0
    check "failed" in ide.messages.tests.summary.caption

  test "the build messages and output were never touched":
    var now: seq[string]
    for i in 0 ..< ide.messages.list.items.count: now.add ide.messages.list.items[i].caption
    check now == buildCaptions
    check ide.messages.output.text == buildOutput
    check "nothere" notin ide.messages.output.text
    check ide.messages.root.activePageIndex == TestsPage

  test "rows are stable: reruns keep the nodes, the expansion and the selection":
    let ta = ide.testTree.findFile("tests/ta.nim")
    let alpha = ide.testTree.nodes[ta].children[0]
    let failed = ide.testTree.findTest(ta, "Alpha", "fails once")
    let tp = ide.messages.tests
    let rowAlpha = tp.rowOf(alpha)
    let rowFailed = tp.rowOf(failed)
    check rowAlpha != nil and rowFailed != nil
    rowAlpha.expanded = true
    tp.select(failed)
    check tp.selectedNodeId() == failed
    let idsBefore = ide.testTree.nodes.mapIt(it.id)
    let failRow = tp.rowOf(failed, 0)
    check failRow != nil and "ta.nim:7" in failRow.text
    check ide.rerunFailedTests()
    check ide.waitTests(600)
    check ide.testTree.nodes.mapIt(it.id) == idsBefore
    check tp.rowOf(alpha) == rowAlpha                  # the same rows, updated in place
    check tp.rowOf(failed) == rowFailed
    check rowAlpha.expanded
    check tp.selectedNodeId() == failed
    check tp.rowOf(failed, 0) == failRow
    # only what failed ran again: the passing test kept its result and was not run
    check ide.stateOf("ta.nim", "Alpha", "passes") == tsPassed
    check "passes" notin ide.testTree.nodes[ta].log.join("\n")
    check "fails once" in ide.testTree.nodes[ta].log.join("\n")
    check ide.stateOf("ta.nim", "Alpha", "fails once") == tsFailed
    check ide.stateOf("tb.nim") == tsPassed            # it had not failed: not run again
    check ide.stateOf("tabort.nim") == tsFailed

  test "run one test of a file":
    let ta = ide.testTree.findFile("tests/ta.nim")
    let ok = ide.testTree.findTest(ta, "Beta", "ok")
    check ide.runTestNode(ok)
    check ide.waitTests(600)
    let log = ide.testTree.nodes[ta].log.join("\n")
    check "[OK] ok" in log
    check "passes" notin log
    check ide.stateOf("ta.nim", "Beta", "ok") == tsPassed

  test "a fixed test passes on rerun":
    writeFile(root / "proj" / "tests" / "ta.nim", unitSrc.replace("check x == 4", "check x == 3").replace(
      "raise newException(ValueError, \"boom\")", "discard"))
    check ide.rerunFailedTests()
    check ide.waitTests(600)
    check ide.stateOf("ta.nim", "Alpha", "fails once") == tsPassed
    check ide.stateOf("ta.nim", "Alpha", "raises") == tsPassed
    check ide.stateOf("ta.nim") == tsPassed
    check ide.testTree.nodes[ide.testTree.findTest(ide.testTree.findFile("tests/ta.nim"),
                                                    "Alpha", "fails once")].failures.len == 0

  test "double click on a failed check opens the file at its line":
    let ab = ide.testTree.findFile("tests/tabort.nim")
    check ide.jumpToTest(ab, 0)
    let ed = ide.activeEditor
    check ed != nil
    check ed.code.caretPos.line == 5                  # 0-based
    check ide.editorFilePath(ed).extractFilename == "tabort.nim"

  test "stop ends the running file and puts the waiting ones back":
    writeFile(root / "proj" / "tests" / "tslow.nim", slowSrc)
    ide.refreshTests()
    require ide.waitTests(60)
    let slow = ide.testTree.findFile("tests/tslow.nim")
    let tb = ide.testTree.findFile("tests/tb.nim")
    check slow >= 0
    check ide.startTests(@[RunSelector(fileId: slow, whole: true), RunSelector(fileId: tb, whole: true)])
    check ide.testTree.derivedState(tb) == tsQueued
    let t0 = epochTime()
    while ide.testTree.nodes[slow].stage != "running" and epochTime() - t0 < 300:
      Application.processMessages(20)
    check ide.testTree.nodes[slow].stage == "running"
    # wait for the first line of the program
    while "sleeping" notin ide.testTree.nodes[slow].log.join("\n") and epochTime() - t0 < 300:
      Application.processMessages(20)
    let t1 = epochTime()
    ide.stopTests()
    check ide.waitTests(60)
    check epochTime() - t1 < 30
    check not ide.testActive
    check ide.testTree.derivedState(tb) == tsPassed    # back to what it was
    check ide.testTree.derivedState(slow) != tsRunning
    check ide.testTree.nodes[slow].stage == ""
    check not ide.messages.tests.stopButton.enabled

  test "Program Reset stops the whole run, the waiting files are not started":
    let slow = ide.testTree.findFile("tests/tslow.nim")
    let tb = ide.testTree.findFile("tests/tb.nim")
    ide.testTree.nodes[tb].durationMs = 987654           # a run of tb would start its time again
    check ide.startTests(@[RunSelector(fileId: slow, whole: true), RunSelector(fileId: tb, whole: true)])
    let t0 = epochTime()
    while "sleeping" notin ide.testTree.nodes[slow].log.join("\n") and epochTime() - t0 < 300:
      Application.processMessages(20)
    check ide.acts[aReset].enabled
    ide.acts[aReset].execute()
    check ide.waitTests(60)
    check not ide.testActive
    check ide.testQueue.len == 0
    check ide.testTree.nodes[tb].durationMs == 987654    # never started
    check ide.testTree.derivedState(tb) == tsPassed      # back to what it was
    check ide.testTree.nodes[tb].stage == ""
    check not ide.messages.tests.stopButton.enabled

  test "a script that prints unittest-looking lines is judged by its exit code":
    writeFile(root / "proj" / "tests" / "tfake.nim",
              "echo \"[Suite] Fake\"\necho \"  [FAILED] x\"\necho \"[FAILED] y\"\n")
    ide.refreshTests()
    require ide.waitTests(60)
    let fk = ide.testTree.findFile("tests/tfake.nim")
    check fk >= 0 and not ide.testTree.nodes[fk].usesUnittest
    check ide.startTests(@[RunSelector(fileId: fk, whole: true)])
    check ide.waitTests(180)
    check ide.testTree.nodes[fk].exitCode == 0
    check ide.testTree.derivedState(fk) == tsPassed
    check ide.testTree.nodes[fk].children.len == 0       # nothing taken for a test
    check "[FAILED] y" in ide.testTree.nodes[fk].log.join("\n")
    check ide.testTree.failedSelectors().allIt(it.fileId != fk)
    removeFile root / "proj" / "tests" / "tfake.nim"
    ide.refreshTests()
    require ide.waitTests(60)

  test "a bare test name that a suite shares: the rerun runs both and the page says so":
    writeFile(root / "proj" / "tests" / "tdup.nim", """
import std/unittest
suite "S":
  test "same": check true
test "same": check true
""")
    ide.refreshTests()
    require ide.waitTests(60)
    let fd = ide.testTree.findFile("tests/tdup.nim")
    let bare = ide.testTree.findTest(fd, "", "same")
    let inSuite = ide.testTree.findTest(fd, "S", "same")
    check bare >= 0 and inSuite >= 0
    check ide.runTestNode(bare)
    check "broader" in ide.messages.tests.summary.caption
    check "S::same" in ide.messages.tests.summary.caption
    check ide.waitTests(180)
    check ide.testTree.derivedState(bare) == tsPassed
    check ide.testTree.derivedState(inSuite) == tsPassed      # the filter ran it too
    check ide.runTestNode(inSuite)                            # an exact filter: no notice
    check "broader" notin ide.messages.tests.summary.caption
    check ide.waitTests(180)
    removeFile root / "proj" / "tests" / "tdup.nim"
    ide.refreshTests()
    require ide.waitTests(60)

  test "refresh keeps the results and the rows":
    let ta = ide.testTree.findFile("tests/ta.nim")
    let row = ide.messages.tests.rowOf(ta)
    ide.refreshTests()
    require ide.waitTests(60)
    check ide.messages.tests.rowOf(ta) == row
    check ide.stateOf("ta.nim") == tsPassed

  test "a queued test replaced by a link out of the project is refused, not compiled":
    when defined(posix):
      let outside = root / "outside-tests"
      createDir outside
      let marker = outside / "marker"
      writeFile(outside / "tevil.nim",
                "static: writeFile(\"" & marker & ".compile\", \"x\")\n" &
                "writeFile(\"" & marker & ".run\", \"x\")\n")
      writeFile(root / "proj" / "tests" / "tlinked.nim", "echo \"fine\"\n")
      ide.refreshTests()
      require ide.waitTests(60)
      let tb = ide.testTree.findFile("tests/tb.nim")
      let linked = ide.testTree.findFile("tests/tlinked.nim")
      check linked >= 0
      check ide.startTests(@[RunSelector(fileId: tb, whole: true), RunSelector(fileId: linked, whole: true)])
      # the first file is compiling: swap the second one now
      removeFile root / "proj" / "tests" / "tlinked.nim"
      createSymlink(outside / "tevil.nim", root / "proj" / "tests" / "tlinked.nim")
      check ide.waitTests(600)
      check not ide.testActive
      check ide.stateOf("tb.nim") == tsPassed
      check not fileExists(marker & ".compile") and not fileExists(marker & ".run")
      check ide.stateOf("tlinked.nim") == tsFailed
      check ide.testTree.nodes[linked].failures.len == 1
      check "outside the project" in ide.testTree.nodes[linked].failures[0].text
      removeFile root / "proj" / "tests" / "tlinked.nim"
      ide.refreshTests()
      require ide.waitTests(60)

  test "closing the project clears the tests":
    check ide.closeProject()
    check ide.testTree.files.len == 0
    check ide.messages.tests.tree.items.count == 0
    ide.close()

shutdownBuilder()
var lateReply = false
discard startDiscovery(root / "proj", proc(d: Discovery, error: string) = lateReply = true)
Application.shutdown()
doAssert not discoveryRunning() and not lateReply
removeDir root
