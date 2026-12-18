import std/[unittest, os, strutils, times, sequtils]
when defined(posix): import std/posix
import nimvcl
import ide/[project, builder, proctree, messages, buildcheck, mainform, ideform,
            buildcontroller, messagespanel, session, toolchain]

let root = getTempDir() / ("nimrad-build-" & $getCurrentProcessId())
removeDir root
createDir root

proc mkProject(name, src: string, runArgs: seq[string] = @[]): Project =
  let d = root / name
  createDir d
  writeFile(d / name & ".nim", src)
  result = Project(filePath: d / name & ".nimproj", name: name, mainFile: name & ".nim",
                   outputDir: "build", runArgs: runArgs)
  result.save()

var
  lines: seq[string]
  doneCalls, exitCalls: int
  doneOk: bool
  doneExe: string
  exitCode = -99
  uiThread = true

proc reset() =
  lines = @[]
  doneCalls = 0
  exitCalls = 0
  doneOk = false
  doneExe = ""
  exitCode = -99

proc addLine(l: string) = lines.add l
proc onDone(ok: bool, exe: string) =
  inc doneCalls
  doneOk = ok
  doneExe = exe
proc onExit(c: int) =
  inc exitCalls
  exitCode = c

proc pumpUntil(cond: proc(): bool, seconds = 60.0): bool =
  let t0 = epochTime()
  while not cond():
    if epochTime() - t0 > seconds: return false
    Application.processMessages(20)
  true

const okSrc = "echo \"hello from ok\"\n"
const failSrc = "proc f() =\n  echo undefinedThing\nf()\n"
const slowSrc = """
import std/os
echo "started"
stdout.flushFile
var i = 0
while true:
  inc i
  echo "tick ", i
  stdout.flushFile
  sleep(50)
"""
const treeSrc = """
import std/[os, osproc]
# a helper that shares our stdout: it keeps the pipe open after we are gone
discard startProcess("/bin/sleep", args = ["60"], options = {poParentStreams})
echo "ready"
stdout.flushFile
sleep(60000)
"""
const orphanSrc = """
import std/[os, osproc]
# exits at once, leaving a helper that keeps our stdout open for a while
discard startProcess("/bin/sleep", args = ["4"], options = {poParentStreams})
echo "parent done"
stdout.flushFile
"""
const stubbornSrc = """
import std/[os, posix]
signal(SIGTERM, SIG_IGN)
echo "ready"
stdout.flushFile
sleep(60000)
"""
const floodSrc = "var i = 0\nwhile true:\n  inc i\n  echo \"flood line \", i\n"
const stdinSrc = "echo \"stdin: \", readAll(stdin).len\n"
const argsSrc = "import std/os\nfor a in commandLineParams(): echo \"arg:\" & a\nquit 3\n"

Application.init()

suite "sync":
  test "compile ok":
    let p = mkProject("syncok", okSrc)
    var streamed: seq[string]
    let r = p.compileProjectSync(proc(l: string) = streamed.add l)
    check r.ok and r.exitCode == 0
    check r.exe == p.exePath and fileExists(r.exe)
    check streamed == r.lines
    let (code, out0) = runCapture(r.exe)
    check code == 0 and out0 == @["hello from ok"]

  test "compile failure":
    let p = mkProject("syncfail", failSrc)
    let r = p.compileProjectSync()
    check not r.ok and r.exe == ""
    let ms = parseMessages(r.lines.join("\n"))
    check ms.len >= 1 and ms[0].kind == mkError
    check expandFilename(ms[0].file) == expandFilename(p.mainPath) and ms[0].line == 2

  test "arguments":
    let p = mkProject("syncargs", okSrc)
    p.nimFlags = @["-d:release"]
    let a = p.compileArgs()
    check a[0] == "c"
    for x in ["--colors:off", "--listFullPaths:on", "--hints:off", "-d:release", "--errorMax:100",
              "--outdir:" & p.outputPath, "--out:" & p.exePath]:
      check x in a
    check a[^1] == p.mainPath
    check a.anyIt(it.startsWith("--path:")) == (p.nimvclSrc.len > 0)

  test "defines, title and version":
    let p = mkProject("defargs", okSrc)
    p.defines = @["foo", "level=2"]
    p.title = "My App"
    p.version = "1.2"
    let a = p.compileArgs()
    for x in ["-d:foo", "-d:level=2", "-d:appTitle=My App", "-d:appVersion=1.2"]: check x in a
    var o = defaultBuildOptions()
    o.hints = true
    check "--hints:off" notin p.compileArgs(o)
    p.title = ""
    p.version = ""
    check not p.compileArgs().anyIt(it.startsWith("-d:app"))

  test "force and check change the command, not the record's arguments":
    let p = mkProject("forceargs", okSrc)
    var o = defaultBuildOptions()
    check p.commandArgs(o) == p.compileArgs(o)
    o.force = true
    check p.commandArgs(o)[0 .. 1] == @["c", "-f"]
    check p.compileArgs(o) == p.compileArgs()
    o.force = false
    o.check = true
    check p.commandArgs(o)[0] == "check" and "-f" notin p.commandArgs(o)
    check p.compileArgs(o)[0] == "c"
    let r = p.compileProjectSync(opts = o)
    check r.ok and r.exe == ""
    check not fileExists(p.stampPath(p.compileArgs()))

  test "missing compiler":
    let p = mkProject("nocomp", okSrc)
    var o = defaultBuildOptions()
    o.nimExe = "/nonexistent/nim"
    let r = p.compileProjectSync(nil, o)
    check not r.ok
    check "cannot start" in r.lines[0]

  test "R5: conflicting output flags are rejected even when a stale binary exists":
    let p = mkProject("r5syncflags", "echo \"OLD\"\n")
    let r0 = p.compileProjectSync()
    check r0.ok and runCapture(r0.exe).lines == @["OLD"]

    writeFile(p.mainPath, "echo \"NEW\"\n")
    for flag in ["-o:renamed", "-o=renamed", "-o", "--out:renamed", "--out=renamed",
                 "--OUT:renamed", "--outdir:other", "--outDir:other", "--usenimcache"]:
      p.nimFlags = @[flag]
      var streamed: seq[string]
      check not p.isUpToDate()
      let r = p.compileProjectSync(proc(l: string) = streamed.add l)
      check not r.ok and r.exitCode == -1 and r.exe == ""
      check r.lines.len == 1 and streamed == r.lines
      check flag in r.lines[0] and "Output folder" in r.lines[0]
      check not fileExists(p.outputPath / "renamed")
    p.nimFlags = @[]
    var extraOpts = defaultBuildOptions()
    extraOpts.extraArgs = @["--out:renamed"]
    check not p.isUpToDate(extraOpts)
    let rx = p.compileProjectSync(opts = extraOpts)
    check not rx.ok and rx.exe == "" and "--out:renamed" in rx.lines[0]
    let r1 = p.compileProjectSync()
    check r1.ok and r1.exe == p.exePath
    check runCapture(r1.exe).lines == @["NEW"]

  test "early exit and run options are rejected for profiles and builds":
    let p = mkProject("earlyexit", okSrc)
    for flag in ["--version", "-v", "--HELP", "-h", "--fullhelp", "--advanced",
                 "--dump.format:json", "--eval:echo 1", "--hints:list", "--run", "-r", "--r_un:on"]:
      var prof = p.activeBuildProfile
      prof.compilerArgs = @[flag]
      check flag in p.validateProjectProfiles(@[prof])
      check flag in p.buildFlagError(prof)
      check not p.compileProjectSync(prof).ok

  test "R5: nim.cfg output flags cannot hijack the compiled executable":
    let p = mkProject("r5nimcfg", "echo \"OLD\"\n")
    let r0 = p.compileProjectSync()
    check r0.ok and runCapture(r0.exe).lines == @["OLD"]

    writeFile(p.mainPath, "echo \"NEW\"\n")
    writeFile(p.dir / "nim.cfg", "--out:hijacked\n--outdir:elsewhere\n--compileOnly\n--noLinking\n--genScript\n")
    let r1 = p.compileProjectSync()
    check r1.ok and r1.exe == p.exePath
    check runCapture(r1.exe).lines == @["NEW"]
    check not fileExists(p.outputPath / "hijacked")
    check not dirExists(p.dir / "elsewhere")

  test "R5: sync compile preserves captured output path across mid-build outputDir change":
    let p = mkProject("r5syncmid", "echo \"OLD\"\n")
    p.outputDir = "alt"
    let rOld = p.compileProjectSync()
    check rOld.ok and runCapture(rOld.exe).lines == @["OLD"]

    writeFile(p.mainPath, "echo \"NEW\"\n")
    p.outputDir = "build"
    let expectedExe = p.exePath
    var opts = defaultBuildOptions()
    opts.hints = true
    var changed = false
    let rNew = p.compileProjectSync(proc(l: string) =
      if not changed:
        changed = true
        p.outputDir = "alt", opts)
    check changed
    check rNew.ok and rNew.exe == expectedExe
    check runCapture(rNew.exe).lines == @["NEW"]

  when defined(posix):
    test "R5: compile exiting 0 without producing expected executable fails cleanly":
      let p = mkProject("r5noexe", okSrc)
      let fakeNim = root / "fake-nim-noexe.sh"
      writeFile(fakeNim, "#!/bin/sh\necho pretend ok\nexit 0\n")
      setFilePermissions(fakeNim, {fpUserRead, fpUserWrite, fpUserExec})
      var o = defaultBuildOptions()
      o.nimExe = fakeNim
      let r = p.compileProjectSync(opts = o)
      check not r.ok and r.exe == ""
      check r.lines.anyIt("expected executable" in it)
      let old = p.compileProjectSync()
      check old.ok
      writeFile(p.mainPath, "echo 42\n")
      check not p.compileProjectSync(opts = o).ok
      check runCapture(old.exe).lines == @["hello from ok"]
      reset()
      check compileProject(p, addLine, onDone, o)
      check pumpUntil(proc(): bool = doneCalls > 0)
      check not doneOk and doneExe == ""
      check lines.anyIt("expected executable" in it)
      check not p.isUpToDate()
      check runCapture(old.exe).lines == @["hello from ok"]

suite "async":
  test "compile ok streams lines and reports the exe":
    reset()
    let p = mkProject("asyncok", okSrc)
    check buildState() == bsIdle
    check compileProject(p, addLine,
                         onDone)
    check buildState() == bsCompiling
    check not compileProject(p, nil, nil)          # busy
    check not runProject(p, nil, nil)
    check pumpUntil(proc(): bool = doneCalls > 0)
    check doneOk and doneExe == p.exePath and fileExists(doneExe)
    check buildState() == bsIdle
    check doneCalls == 1

  test "compile failure delivers the error line":
    reset()
    let p = mkProject("asyncfail", failSrc)
    check compileProject(p, addLine,
                         onDone)
    check pumpUntil(proc(): bool = doneCalls > 0)
    check not doneOk and doneExe == ""
    var ms: seq[Message]
    ms = parseMessages(lines.join("\n"))
    check ms.len >= 1 and ms[0].kind == mkError and ms[0].line == 2
    check buildState() == bsIdle

  test "run with arguments and exit code":
    reset()
    let p = mkProject("args", argsSrc, @["one", "two"])
    check p.compileProjectSync().ok
    check runProject(p, addLine,
                     onExit)
    check buildState() == bsRunning
    check pumpUntil(proc(): bool = exitCalls > 0)
    check lines == @["arg:one", "arg:two"]
    check exitCode == 3
    check buildState() == bsIdle

  test "run without a built program":
    let p = mkProject("nobuild", okSrc)
    check not runProject(p, nil, nil)
    check buildState() == bsIdle

  test "run and stop a long-running program":
    reset()
    let p = mkProject("slow", slowSrc)
    check p.compileProjectSync().ok
    check runProject(p, addLine,
                     onExit)
    check pumpUntil(proc(): bool = lines.len >= 3, 20)
    check lines[0] == "started"
    check lines[1].startsWith("tick ")
    check exitCalls == 0 and buildState() == bsRunning
    stopProject()
    check pumpUntil(proc(): bool = exitCalls > 0, 20)
    check exitCalls == 1
    check buildState() == bsIdle
    let n = lines.len
    discard pumpUntil(proc(): bool = false, 0.3)
    check lines.len == n                           # nothing after the stop
    # and the next run works
    reset()
    check runProject(p, addLine, onExit)
    check pumpUntil(proc(): bool = lines.len >= 2, 20)
    stopProject()
    check pumpUntil(proc(): bool = exitCalls > 0, 20)

  test "a failing line callback ends the child instead of leaving it running":
    reset()
    let p = mkProject("slowcb", slowSrc)
    check p.compileProjectSync().ok
    let t0 = epochTime()
    expect ValueError:
      discard runCapture(p.exePath, @[], p.dir, proc(l: string) = raise newException(ValueError, "boom"))
    check epochTime() - t0 < 20            # the program sleeps much longer: it was killed and waited for
    check buildState() == bsIdle

  test "stopping a program also stops the helpers it started":
    when defined(posix):
      reset()
      let p = mkProject("tree", treeSrc)
      check p.compileProjectSync().ok
      check runProject(p, addLine, onExit)
      check pumpUntil(proc(): bool = lines.len >= 1, 20)
      let t0 = epochTime()
      stopProject()
      check pumpUntil(proc(): bool = exitCalls > 0, 20)
      check epochTime() - t0 < 10          # not when the helper ends after 60 s
      check wasCancelled()

  test "a program that ignores SIGTERM is killed after the grace period":
    when defined(posix):
      reset()
      let p = mkProject("stubborn", stubbornSrc)
      check p.compileProjectSync().ok
      check runProject(p, addLine, onExit)
      check pumpUntil(proc(): bool = lines.len >= 1, 20)
      let t0 = epochTime()
      stopProject()
      check pumpUntil(proc(): bool = exitCalls > 0, 20)
      check epochTime() - t0 < 10
      check wasCancelled()

  test "a program that floods the output can be stopped":
    reset()
    let p = mkProject("flood", floodSrc)
    check p.compileProjectSync().ok
    var batches, total: int
    check runProject(p, proc(ls: seq[string]) =
      inc batches
      total += ls.len, onExit)
    check pumpUntil(proc(): bool = total >= 20000, 30)
    check batches < total                  # lines arrive in chunks
    stopProject()
    check pumpUntil(proc(): bool = exitCalls > 0, 30)
    check buildState() == bsIdle

  test "a program reading its input sees the end of the file":
    reset()
    let p = mkProject("readinput", stdinSrc)
    check p.compileProjectSync().ok
    check runProject(p, addLine, onExit)
    check pumpUntil(proc(): bool = exitCalls > 0, 20)
    check lines == @["stdin: 0"]
    check not wasCancelled()

  when defined(posix):
    test "a descendant that keeps stdout open does not hold runCapture":
      let t0 = epochTime()
      let r = runCapture("sh", @["-c", "echo hi; printf tail; sleep 4 &"])
      check epochTime() - t0 < 2.5
      check r.exitCode == 0
      check r.lines == @["hi", "tail"]            # the last partial line is kept

    test "a long-running program still streams until it ends":
      let t0 = epochTime()
      var firstAt = -1.0
      let r = runCapture("sh", @["-c", "echo one; sleep 1.2; echo two; sleep 0.5; echo three"], "",
        proc(l: string) =
          if firstAt < 0: firstAt = epochTime() - t0)
      check r.exitCode == 0
      check r.lines == @["one", "two", "three"]
      check firstAt in 0.0 .. 0.9
      check epochTime() - t0 >= 1.6

    test "a descendant holding the pipe does not keep Run busy or block shutdown":
      reset()
      let p = mkProject("orphan", orphanSrc)
      check p.compileProjectSync().ok
      let t0 = epochTime()
      check runProject(p, addLine, onExit)
      check pumpUntil(proc(): bool = exitCalls > 0, 20)
      check epochTime() - t0 < 3.0
      check "parent done" in lines
      check buildState() == bsIdle
      reset()
      check runProject(p, addLine, onExit)              # the IDE accepts another command
      check pumpUntil(proc(): bool = exitCalls > 0, 20)
      reset()
      check runProject(p, addLine, onExit)
      let t1 = epochTime()
      shutdownBuilder()
      check epochTime() - t1 < 2.5
      check buildState() == bsIdle

    test "a partial line is delivered without waiting for its newline":
      let t0 = epochTime()
      var promptAt = -1.0
      let r = runCapture("sh", @["-c", "printf prompt; sleep 1.5; echo ' done'"], "",
        proc(l: string) =
          if promptAt < 0 and l == "prompt": promptAt = epochTime() - t0)
      check r.exitCode == 0
      check promptAt in 0.0 .. 1.2
      check r.lines.join("") == "prompt done"

    test "startChild handles relative executable and workDir starting with a dash":
      let dashDir = root / "-dashdir"
      createDir dashDir
      let script = root / "relscript.sh"
      writeFile(script, "#!/bin/sh\npwd\n")
      setFilePermissions(script, {fpUserRead, fpUserWrite, fpUserExec})
      let oldCwd = getCurrentDir()
      setCurrentDir(root)
      defer: setCurrentDir(oldCwd)
      let r = runCapture("./relscript.sh", @[], "-dashdir")
      check r.exitCode == 0
      check r.lines.len == 1 and expandFilename(r.lines[0]) == expandFilename(dashDir)

    test "repeated stopProject calls do not block the UI thread":
      reset()
      let p = mkProject("stubborn2", stubbornSrc)
      check p.compileProjectSync().ok
      check runProject(p, addLine, onExit)
      check pumpUntil(proc(): bool = lines.len >= 1, 20)
      let t0 = epochTime()
      stopProject()
      stopProject()
      check epochTime() - t0 < 0.15
      check pumpUntil(proc(): bool = exitCalls > 0, 20)
      check buildState() == bsIdle

  test "compileProject error does not wedge busy state":
    reset()
    let p = mkProject("badout", okSrc)
    writeFile(p.dir / "blocked", "not a dir")
    p.outputDir = "blocked"
    expect CatchableError:
      discard compileProject(p, addLine, onDone)
    check buildState() == bsIdle
    p.outputDir = "build"
    check compileProject(p, addLine, onDone)
    check pumpUntil(proc(): bool = doneCalls > 0)
    check doneOk and buildState() == bsIdle

  test "cancel a compile":
    reset()
    let p = mkProject("cancel", okSrc)
    p.nimFlags = @["-d:release", "--forceBuild"]
    check compileProject(p, nil, onDone)
    cancelCompile()
    check pumpUntil(proc(): bool = doneCalls > 0)
    check buildState() == bsIdle
    if wasCancelled():
      check not doneOk and doneExe == ""

  when defined(posix):
    test "a slow nim dump does not block the UI thread and a cancel is honoured":
      reset()
      let fakeDir = root / "slowtc" / "bin"
      let prefix = root / "slowtc" / "prefix"
      createDir fakeDir
      createDir prefix / "bin"
      let compiler = prefix / "bin" / "nim"
      writeFile(compiler, "#!/bin/sh\necho compiled-by-fake\nexit 1\n")
      setFilePermissions(compiler, {fpUserRead, fpUserWrite, fpUserExec})
      writeFile(fakeDir / "nim", "#!/bin/sh\nsleep 2\necho '{\"prefixdir\": \"" & prefix &
                "\", \"libpath\": \"" & prefix & "/lib\"}'\n")
      setFilePermissions(fakeDir / "nim", {fpUserRead, fpUserWrite, fpUserExec})
      let oldPath = getEnv("PATH")
      putEnv("PATH", fakeDir & ":" & oldPath)
      defer:
        putEnv("PATH", oldPath)
        resetToolchainCache()
      resetToolchainCache()
      let p = mkProject("slowdump", okSrc)
      let t0 = epochTime()
      check compileProject(p, addLine, onDone)
      check epochTime() - t0 < 0.5           # discovery runs in the worker
      check buildState() == bsCompiling
      cancelCompile()
      check pumpUntil(proc(): bool = doneCalls > 0, 20)
      check wasCancelled()
      check not doneOk and doneExe == ""
      check "compiled-by-fake" notin lines.join("\n")   # cancelled before the compiler started
      check buildState() == bsIdle

  when defined(posix):
    test "C1: startChild works when stdio fds 0 and 1 are closed":
      let saved0 = dup(0)
      let saved1 = dup(1)
      check saved0 >= 3 and saved1 >= 3
      var r: tuple[exitCode: int, lines: seq[string]]
      block:
        discard close(0)
        discard close(1)
        defer:
          discard dup2(saved0, 0)
          discard close(saved0)
          discard dup2(saved1, 1)
          discard close(saved1)
        r = runCapture("/bin/sh", @["-c", "echo out-line; echo err-line >&2"])
      check r.exitCode == 0
      check "out-line" in r.lines
      check "err-line" in r.lines

    test "C2: flushEscalator immediately SIGKILLs stubborn pending children":
      let p = mkProject("flushstubborn", stubbornSrc)
      check p.compileProjectSync().ok
      var c = startChild(p.exePath, @[], p.dir)
      var buf = newString(64)
      let n = c.readSome(buf)
      check n > 0
      let t0 = epochTime()
      killTree(c.pid, c.job)
      flushEscalator()
      let code = c.waitChild()
      check epochTime() - t0 < 0.25
      check code == 128 + int(SIGKILL)

    test "C4: closePipe is idempotent and unblocks a writer before waitExited":
      var c = startChild("/bin/sh", @["-c", "while true; do echo xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx; done"], "")
      let t0 = epochTime()
      c.closePipe()
      c.closePipe()
      c.waitExited()
      let code = c.waitChild()
      check epochTime() - t0 < 5.0
      check code != 0

    test "C-H7: cancelled compile exiting 0 is still reported as cancelled without stamp":
      reset()
      let p = mkProject("cancelrace", okSrc)
      let fakeNim = root / "fake-nim-zero.sh"
      writeFile(fakeNim, "#!/bin/sh\ntrap '' TERM\necho ready\nsleep 0.1\nexit 0\n")
      setFilePermissions(fakeNim, {fpUserRead, fpUserWrite, fpUserExec})
      var o = defaultBuildOptions()
      o.nimExe = fakeNim
      check compileProject(p, addLine, onDone, o)
      check pumpUntil(proc(): bool = lines.len >= 1, 10)
      cancelCompile()
      check pumpUntil(proc(): bool = doneCalls > 0, 10)
      check wasCancelled()
      check not doneOk
      check doneExe == ""
      check not fileExists(p.stampPath(p.compileArgs(o)))

    test "C-H2: huge output without newlines is capped and linear-time":
      let t0 = epochTime()
      let r = runCapture("/bin/sh", @["-c", "head -c 200000 /dev/zero | tr '\\0' 'a'; printf '\\ntail\\n'"])
      check r.exitCode == 0
      check epochTime() - t0 < 5.0
      check r.lines.len >= 4
      check r.lines[^1] == "tail"
      var totalA = 0
      for i in 0 ..< r.lines.len - 1:
        check r.lines[i].len <= MaxLineLen
        totalA += r.lines[i].len
      check totalA == 200000

    test "C-H2: stopped stubborn flooder drops output instead of flooding UI":
      const stubbornFloodSrc = """
import std/[os, posix]
signal(SIGTERM, SIG_IGN)
echo "ready"
stdout.flushFile
var i = 0
while true:
  inc i
  echo "flood ", i
"""
      reset()
      let p = mkProject("stubbornflood", stubbornFloodSrc)
      check p.compileProjectSync().ok
      var stopped = false
      var postStopBatches = 0
      var gotFirst = false
      let floodCb = proc(ls: seq[string]) =
        gotFirst = true
        if stopped: inc postStopBatches
      check runProject(p, floodCb, onExit)
      check pumpUntil(proc(): bool = gotFirst, 20)
      stopped = true
      stopProject()
      check pumpUntil(proc(): bool = exitCalls > 0, 20)
      check postStopBatches <= 20
      check buildState() == bsIdle

    test "C3: shutdownBuilder stops active job, joins threads, and allows restart":
      reset()
      let p = mkProject("shutdowntest", stubbornSrc)
      check p.compileProjectSync().ok
      check runProject(p, addLine, onExit)
      check pumpUntil(proc(): bool = lines.len >= 1, 20)
      shutdownBuilder()
      check buildState() == bsIdle
      discard pumpUntil(proc(): bool = false, 0.1)
      check exitCalls == 0
      # builder and escalator remain reusable after shutdownBuilder
      reset()
      check runProject(p, addLine, onExit)
      check pumpUntil(proc(): bool = lines.len >= 1, 20)
      stopProject()
      check pumpUntil(proc(): bool = exitCalls > 0, 20)
      check buildState() == bsIdle

  test "R5: async compile rejects conflicting -o/--out flags without launching stale exe":
    let p = mkProject("r5asyncflags", "echo \"OLD\"\n")
    check p.compileProjectSync().ok
    writeFile(p.mainPath, "echo \"NEW\"\n")
    for flag in ["-o:renamed", "--out:renamed"]:
      reset()
      p.nimFlags = @[flag]
      check compileProject(p, addLine, onDone)
      check pumpUntil(proc(): bool = doneCalls > 0)
      check not doneOk and doneExe == ""
      check lines.len == 1 and flag in lines[0] and "Output folder" in lines[0]
      check buildState() == bsIdle
      # empty explicit exe must never fall back to the stale p.exePath
      check not runProject(p, doneExe, addLine, onExit)

  test "R5: async compile and explicit runProject preserve captured exe across mid-build change":
    let p = mkProject("r5asyncmid", "echo \"OLD\"\n")
    p.outputDir = "alt"
    check p.compileProjectSync().ok
    writeFile(p.mainPath, "echo \"NEW\"\n")
    p.outputDir = "build"
    let expectedExe = p.exePath
    reset()
    check compileProject(p, addLine, onDone)
    # Mutate project settings while the compiler is running:
    p.outputDir = "alt"
    p.nimFlags = @["--out:renamed"]
    check pumpUntil(proc(): bool = doneCalls > 0)
    check doneOk and doneExe == expectedExe and doneExe != p.exePath
    let builtExe = doneExe
    reset()
    check runProject(p, builtExe, addLine, onExit)
    check pumpUntil(proc(): bool = exitCalls > 0)
    check exitCode == 0 and lines == @["NEW"]

suite "R5: buildcontroller F9 single output and rejection":
  let ide = newIdeForm(settingsFile = root / "ide-settings.json")
  ide.projectLockDir = root / "locks"
  ide.showWindow(800, 600)
  var ideErrors: seq[string]
  ide.showError = proc(text: string) = ideErrors.add text
  ide.askSave = proc(unitName: string): SaveChoice = scSave

  proc ideNoteCaptions(): seq[string] =
    for i in 0 ..< ide.messages.list.items.count:
      result.add ide.messages.list.items[i].caption

  test "F9 rejects conflicting -o/--out flags instead of launching a stale OLD binary":
    let p = mkProject("r5ctrlflags", "echo \"OLD\"\n")
    check ide.openProject(p.filePath)
    check ide.run()
    check ide.waitIdle(120)
    check ide.lastBuildOk
    check "OLD" in ide.messages.output.text

    writeFile(ide.project.mainPath, "echo \"NEW\"\n")
    for flag in ["--out:renamed", "-o:renamed", "--outdir:other", "--usenimcache",
                 "-c", "--compileOnly", "--noLinking:on", "--genScript"]:
      ideErrors.setLen 0
      ide.project.nimFlags = @[flag]
      check not ide.run()
      check ide.buildPhase == bpIdle and not ide.lastBuildOk
      check "OLD" notin ide.messages.output.text
      check ideNoteCaptions().anyIt(flag in it and "Output folder" in it)
      check flag in ide.status.panels[ord spMessage].text

    ide.project.nimFlags = @[]
    check ide.run()
    check ide.waitIdle(120)
    check ide.lastBuildOk
    check "NEW" in ide.messages.output.text
    check "OLD" notin ide.messages.output.text
    check ide.closeProject()

  test "F9 launches the newly built binary when outputDir changes mid-build":
    let p = mkProject("r5ctrlmid", "echo \"STALE_IN_NEW_DIR\"\n")
    p.outputDir = "out_new"
    p.save()
    check ide.openProject(p.filePath)
    check ide.run()
    check ide.waitIdle(120)
    check ide.lastBuildOk
    check "STALE_IN_NEW_DIR" in ide.messages.output.text

    writeFile(ide.project.mainPath, "echo \"FRESH_FROM_ORIG\"\n")
    ide.project.outputDir = "out_orig"
    ideErrors.setLen 0
    check ide.run()
    check ide.buildPhase == bpCompilingForRun
    # Change outputDir to the directory holding the stale binary (and add a bad flag) mid-build:
    ide.project.outputDir = "out_new"
    ide.project.nimFlags = @["--out:ignored_midbuild"]
    check ide.waitIdle(120)
    check ide.lastBuildOk
    check "FRESH_FROM_ORIG" in ide.messages.output.text
    check "STALE_IN_NEW_DIR" notin ide.messages.output.text
    check ideErrors.len == 0

    # Next F9 sees the conflicting flag and stops instead of launching the stale out_new binary:
    check not ide.run()
    check not ide.lastBuildOk
    check "STALE_IN_NEW_DIR" notin ide.messages.output.text

    # Clearing the bad flag rebuilds into out_new and launches the fresh binary:
    ide.project.nimFlags = @[]
    check not ide.project.isUpToDate(ide.currentBuildOptions)
    check ide.run()
    check ide.waitIdle(120)
    check ide.lastBuildOk
    check "FRESH_FROM_ORIG" in ide.messages.output.text
    check "STALE_IN_NEW_DIR" notin ide.messages.output.text

    # Also check switching mid-build to a directory with no executable at all:
    writeFile(ide.project.mainPath, "echo \"FRESH_EMPTY_TARGET\"\n")
    ide.project.outputDir = "out_a"
    ideErrors.setLen 0
    check ide.run()
    check ide.buildPhase == bpCompilingForRun
    ide.project.outputDir = "out_never_built"
    check ide.waitIdle(120)
    check ide.lastBuildOk
    check "FRESH_EMPTY_TARGET" in ide.messages.output.text
    check ideErrors.len == 0
    check ide.closeProject()

  ide.close()

shutdownBuilder()
Application.shutdown()
removeDir root
