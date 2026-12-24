import std/[unittest, os, strutils, times, atomics]
import nimvcl
import ide/[formatter, formatjob, builder, project]

suite "formatter":
  test "parseFormatterKind and formatterName round-trips":
    for k in FormatterKind:
      check parseFormatterKind(formatterName(k)) == k
    check formatterName(fkNone) == "none"
    check formatterName(fkNimpretty) == "nimpretty"
    check formatterName(fkNph) == "nph"
    check parseFormatterKind("  NIMPRETTY ") == fkNimpretty
    check parseFormatterKind("Nph") == fkNph
    check parseFormatterKind("unknown") == fkNone
    check parseFormatterKind("") == fkNone

  test "formatNimSource with fkNone":
    let src = "echo 1\n"
    let r = formatNimSource(src, fkNone)
    check not r.ok
    check r.text == src
    check r.error == "No formatter configured"

  test "formatNimSource with missing exe":
    let src = "echo 1\n"
    let r = formatNimSource(src, fkNimpretty, exeOverride = "/nonexistent/nimpretty-missing")
    check not r.ok
    check r.text == src
    check "not found" in r.error

  test "formatNimSource with real nimpretty":
    let exe = findFormatterExe(fkNimpretty)
    check exe.len > 0
    let unformatted = "proc foo(x:int)=echo x\n"
    let r = formatNimSource(unformatted, fkNimpretty)
    check r.ok
    check r.error.len == 0
    check r.text != unformatted
    check "proc foo(x: int) =" in r.text

    let invalid = "proc broken( =\n"
    let rBad = formatNimSource(invalid, fkNimpretty)
    check not rBad.ok
    check rBad.text == invalid
    check rBad.error.len > 0

  test "the source is written into a private folder that is removed afterwards":
    when defined(posix):
      let dir = getTempDir() / ("nimrad-fmt-private-" & $getCurrentProcessId())
      createDir dir
      defer: removeDir dir
      let script = dir / "fakefmt.sh"
      let seen = dir / "seen.txt"
      # GNU stat on Linux, BSD stat on macOS
      writeFile(script, "#!/bin/sh\nd=$(dirname \"$1\")\n" &
                        "{ stat -c %a \"$d\" 2>/dev/null || stat -f %Lp \"$d\"; cat \"$1\"; echo \"$d\"; } > " & quoteShell(seen) & "\nexit 0\n")
      setFilePermissions(script, {fpUserRead, fpUserWrite, fpUserExec})
      # a stale file at the old predictable name must be neither used nor removed
      let stale = getTempDir() / ("nimrad-fmt-" & $getCurrentProcessId() & "-0.nim")
      writeFile(stale, "stale")
      defer: removeFile stale
      let r = formatNimSource("echo 1\n", fkNph, exeOverride = script)
      check r.ok
      check readFile(stale) == "stale"
      let lines = readFile(seen).splitLines
      check lines[0] == "700"
      check lines[1] == "echo 1"
      check not dirExists(lines[2])        # the job's own folder is gone
    else:
      skip()

  test "compileArgs styleCheck option":
    let tmpDir = getTempDir() / ("nimrad-fmt-builder-" & $getCurrentProcessId())
    createDir tmpDir
    defer: removeDir tmpDir
    let p = Project(
      filePath: tmpDir / "app.nimproj",
      name: "app",
      mainFile: "app.nim",
      outputDir: "build",
    )
    var opts = defaultBuildOptions()
    check not opts.styleCheck
    check "--styleCheck:hint" notin p.compileArgs(opts)
    check "--styleCheck:hint" notin p.commandArgs(opts)

    opts.styleCheck = true
    check "--styleCheck:hint" in p.compileArgs(opts)
    check "--styleCheck:hint" in p.commandArgs(opts)
    opts.check = true
    check "--styleCheck:hint" in p.commandArgs(opts)


when defined(posix):
  proc fakeFormatter(dir: string, secs: int): string =
    ## A formatter that sleeps `secs` and then turns every "foo" into "bar".
    createDir dir
    result = dir / ("fmt" & $secs)
    writeFile(result, "#!/bin/sh\nsleep " & $secs & "\nsed 's/foo/bar/g' \"$2\" > \"$2.tmp\" && mv \"$2.tmp\" \"$2\"\n")
    setFilePermissions(result, {fpUserRead, fpUserWrite, fpUserExec})

  suite "slow formatter":
    let dir = getTempDir() / ("nimrad-fmt-slow-" & $getCurrentProcessId())
    Application.init()
    defer:
      shutdownFormatJob()
      removeDir dir

    test "a formatter that hangs is cut off at the timeout":
      let exe = fakeFormatter(dir, 60)
      let t0 = epochTime()
      let r = formatNimSource("let foo = 1\n", fkNimpretty, exeOverride = exe, timeoutMs = 300)
      check epochTime() - t0 < 9.0            # the default limit is 10 s
      check not r.ok and "timed out" in r.error
      check r.text == "let foo = 1\n"

    test "the cancel flag kills the formatter within a poll":
      let exe = fakeFormatter(dir, 60)
      var flag: Atomic[bool]
      var th: Thread[ptr Atomic[bool]]
      proc setLater(f: ptr Atomic[bool]) {.thread.} =
        sleep 200
        f[].store true
      createThread(th, setLater, addr flag)
      let t0 = epochTime()
      let r = formatNimSource("let foo = 1\n", fkNimpretty, exeOverride = exe,
                              timeoutMs = 30_000, cancel = addr flag)
      joinThread th
      check epochTime() - t0 < 20
      check r.cancelled and not r.ok

    test "the job runs in a worker: the UI keeps pumping and gets the result":
      let exe = fakeFormatter(dir, 1)
      var got: FormatResult
      var gotSource = ""
      var calls = 0
      check startFormatJob("let foo = 1\n", fkNimpretty, 2,
                           proc(src: string, r: FormatResult) =
                             inc calls
                             gotSource = src
                             got = r, exeOverride = exe)
      check formatJobRunning()
      check not startFormatJob("x\n", fkNimpretty, 2, nil, exeOverride = exe)
      var spins = 0
      let started = epochTime()
      # by time, not by count: where processMessages returns at once (SDL's
      # dummy video driver) a thousand spins end before the formatter does
      while formatJobRunning() and epochTime() - started < 60.0:
        Application.processMessages(10)
        inc spins
      check spins > 10 and calls == 1
      check got.ok and got.text == "let bar = 1\n" and gotSource == "let foo = 1\n"

    test "cancelFormatJob delivers a cancelled result quickly":
      let exe = fakeFormatter(dir, 60)
      var got: FormatResult
      check startFormatJob("let foo = 1\n", fkNimpretty, 2,
                           proc(src: string, r: FormatResult) = got = r, exeOverride = exe)
      let t0 = epochTime()
      Application.processMessages(100)
      cancelFormatJob()
      while formatJobRunning() and epochTime() - t0 < 60.0:
        Application.processMessages(10)
      check not formatJobRunning()
      check got.cancelled and epochTime() - t0 < 20
