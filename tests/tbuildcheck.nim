## The up-to-date check of Run: a build nothing changed for is skipped; an edit
## of a unit, of a module outside the project, of a form or font file, a flag,
## a new file or a replaced program builds again.
import std/[unittest, os, strutils, times]
import ide/[project, builder, buildcheck]

let root = getTempDir() / ("nimrad-bcheck-" & $getCurrentProcessId())
removeDir root
createDir root
createDir root / "lib"
writeFile root / "lib" / "helper.nim", "proc helperValue*(): int = 1\n"

let dir = root / "app"
createDir dir
writeFile dir / "app.nim", "import unit1, helper\necho helperValue() + unit1Value()\n"
writeFile dir / "unit1.nim", "proc unit1Value*(): int = 2\n"
writeFile dir / "data.txt", "one\n"
let p = Project(filePath: dir / "app.nimproj", name: "app", mainFile: "app.nim",
                outputDir: "build", nimFlags: @["--path:" & (root / "lib")])
p.save()

proc build(): bool =
  let r = p.compileProjectSync()
  if not r.ok: echo r.lines.join("\n")
  r.ok

proc current(): bool = p.isUpToDate()

suite "up to date":
  test "nothing was built yet":
    check not current()

  test "after a build, with nothing changed":
    check build()
    check current()
    check current()

  test "touching a file or saving it unchanged keeps it up to date":
    let f = dir / "unit1.nim"
    let text = readFile f
    sleep 20
    writeFile f, text
    setLastModificationTime(f, getLastModificationTime(f) + initDuration(seconds = 5))
    check current()

  test "a changed unit builds again":
    writeFile dir / "unit1.nim", "proc unit1Value*(): int = 3\n"
    check not current()
    check build()
    check current()

  test "a changed module outside the project builds again":
    writeFile root / "lib" / "helper.nim", "proc helperValue*(): int = 10\n"
    check not current()
    check build()
    check current()

  test "the project file changing (Run > Parameters) is not a reason to build":
    p.runArgs = @["--other"]
    p.save()
    check current()
    p.runArgs = @[]
    p.save()
    check current()

  test "a file the compiler does not list (read by a macro) builds again":
    writeFile dir / "data.txt", "two\n"
    check not current()
    check build()
    check current()

  test "a new file in the project builds again":
    writeFile dir / "extra.nim", "discard\n"
    check not current()
    check build()
    check current()
    removeFile dir / "extra.nim"
    check not current()
    check build()

  test "a flag builds again":
    p.defines = @["foo"]
    check not current()
    check build()
    check current()
    p.defines = @[]
    check not current()
    check build()
    check current()

  test "a replaced or missing program builds again":
    let exe = p.exePath
    let keep = readFile exe
    removeFile exe
    check not current()
    check build()
    check current()
    # a program that was built some other way
    sleep 20
    writeFile exe, keep & " "
    check not current()
    check build()
    check current()

  test "a failed build is not up to date afterwards":
    writeFile dir / "unit1.nim", "proc unit1Value*(): int = nope\n"
    check not build()
    check not current()
    writeFile dir / "unit1.nim", "proc unit1Value*(): int = 2\n"
    check build()
    check current()

  test "no stamp, no skip":
    removeFile p.stampPath(p.compileArgs())
    check not current()
    check build()
    check current()

  test "a stamp or compiler record of the wrong shape is a cache miss, not a crash":
    check build()
    let args = p.compileArgs()
    let sp = p.stampPath(args)
    let good = readFile sp
    for bad in ["[1, 2]", "42", "{}", "{\"version\": 2}",
                good.replace("\"files\":", "\"files\": 7, \"x\":"),
                good.replace("\"deps\":", "\"deps\": \"scalar\", \"x\":"),
                good.replace("\"deps\":[", "\"deps\":[[], "),
                good.replace("\"args\":[", "\"args\":[5, ")]:
      writeFile sp, bad
      check not current()
      check build()                       # the snapshot reads the bad stamp too
      check current()
    # the compiler's list of read files: a one-element entry is refused, no stamp is written
    let cj = sp.parentDir / "app.json"
    check fileExists cj
    let record = readFile cj
    for bad in ["{\"depfiles\": [[\"only-a-path\"]]}", "{\"depfiles\": [7]}",
                "{\"depfiles\": [[1, 2]]}"]:
      writeFile cj, bad
      let snap = p.takeSnapshot(args, "nim")
      check not recordBuild(p, snap)
      check not fileExists(sp)
    writeFile cj, record
    check build()
    check current()

  test "hidden folders, nimcache and the output folder are not tracked":
    createDir dir / ".git"
    writeFile dir / ".git" / "HEAD", "ref\n"
    check build()
    writeFile dir / ".git" / "HEAD", "ref2\n"
    writeFile dir / "build" / "junk.txt", "x"
    check current()
    removeFile dir / "build" / "junk.txt"
    removeDir dir / ".git"

  test "an unchanged file keeps its hash, a touched one is still told apart":
    check build()                       # snapshot reuses the hashes of the last stamp
    check current()
    let f = dir / "unit1.nim"
    let text = readFile f
    writeFile f, text.replace("2", "7")      # same size, new time
    check not current()
    check build()
    check current()
    writeFile f, text
    check not current()
    check build()

  test "an output folder that holds the project always builds":
    let d2 = root / "flat"
    createDir d2
    writeFile d2 / "flat.nim", "echo 1\n"
    let q = Project(filePath: d2 / "flat.nimproj", name: "flat", mainFile: "flat.nim",
                    outputDir: ".")
    q.save()
    check q.compileProjectSync().ok
    check not q.isUpToDate()

  test "conflicting output flags (-o, --out, --outdir, --usenimcache) are never up to date and are rejected":
    let keep = p.nimFlags
    check build()
    check current()
    for f in ["-o:app", "-o:renamed", "-o", "--out=app", "--out:renamed", "--OUT:renamed",
              "--outdir:build", "--outDir:other", "--usenimcache", "--useNimCache:on"]:
      p.nimFlags = keep & @[f]
      check not current()
      let r = p.compileProjectSync()
      check not r.ok and r.exe == ""
      check r.lines.len == 1 and f in r.lines[0] and "Output folder" in r.lines[0]
      check not current()
    p.nimFlags = keep
    for f in ["-o:renamed", "--out:renamed", "--outdir:other", "--usenimcache"]:
      var o = defaultBuildOptions()
      o.extraArgs = @[f]
      check not p.isUpToDate(o)
      let r = p.compileProjectSync(opts = o)
      check not r.ok and r.exe == ""
      check r.lines.len == 1 and f in r.lines[0]
    check build()
    check current()

  test "R5: isOutputFlag distinguishes output-redirecting flags from ordinary flags":
    for bad in ["-o:x", "-o=x", "-o", "--o:x", "--out:x", "--out=x", "--out", "-out:x",
                "--OUT:x", "--o_u_t:x", "--outdir:x", "--outDir=x", "--out_dir:x",
                "-outdir:x", "--usenimcache", "--useNimCache:on", "--use_nim_cache=true",
                " --out:x "]:
      check isOutputFlag(bad)
    for ok in ["--opt:speed", "-d:out=1", "-d:outdir=build", "--passL:-o:foo",
               "--passC:-O2", "--stdout:on", "--nimcache:build/cache", "-f", "--", "-", "",
               "--compileOnly:off", "--noLinking:off", "--genScript:off"]:
      check not isOutputFlag(ok)

  test "R5: mid-build outputDir change stamps original output and keeps new outputDir stale":
    let d3 = root / "r5switch"
    createDir d3
    writeFile d3 / "sw.nim", "echo \"OLD\"\n"
    let q = Project(filePath: d3 / "sw.nimproj", name: "sw", mainFile: "sw.nim",
                    outputDir: "alt")
    q.save()
    let staleRes = q.compileProjectSync()
    check staleRes.ok and q.isUpToDate()
    check runCapture(staleRes.exe).lines == @["OLD"]

    writeFile d3 / "sw.nim", "echo \"NEW\"\n"
    q.outputDir = "build"
    let expectedExe = q.exePath
    var opts = defaultBuildOptions()
    opts.hints = true
    var switched = false
    let r = q.compileProjectSync(proc(line: string) =
      if not switched:
        switched = true
        q.outputDir = "alt", opts)
    check switched
    check r.ok and r.exe == expectedExe
    check runCapture(r.exe).lines == @["NEW"]
    # Current outputDir is now "alt", whose binary is still stale OLD:
    check not q.isUpToDate()
    # Original outputDir "build" was stamped cleanly:
    q.outputDir = "build"
    check q.isUpToDate(opts)
    # Switching back to "alt" requires rebuilding to replace the stale binary:
    q.outputDir = "alt"
    check not q.isUpToDate()
    let r2 = q.compileProjectSync()
    check r2.ok and r2.exe == q.exePath
    check runCapture(r2.exe).lines == @["NEW"]
    check q.isUpToDate()

  test "the program that is skipped is the one that runs":
    let r = runCapture(p.exePath)
    check r.exitCode == 0 and r.lines == @["12"]

  test "nimcacheDir normalizes relative, dot, and trailing-slash paths":
    let expected = (p.dir / "build" / "nimcache").normalizedPath
    check nimcacheDir(p, @["--nimcache:build/./nimcache/"]) == expected
    check nimcacheDir(p, @["--nimcache:sub/../build/nimcache"]) == expected
    check nimcacheDir(p, @["--nimcache=" & (p.dir / "a" / ".." / "cache") & "/"]) ==
          (p.dir / "cache").normalizedPath
    let keepOut = p.outputDir
    p.outputDir = "build/"
    defer: p.outputDir = keepOut
    check build()
    writeFile dir / "build" / "junk2.txt", "y"
    check current()
    removeFile dir / "build" / "junk2.txt"

suite "v0.3.4 regressions (C-H6)":
  test "a file time before 1970 or out of the nanosecond range is handled":
    check build()
    check current()
    let f = dir / "data.txt"
    let keep = getLastModificationTime(f)
    let text = readFile f
    setLastModificationTime(f, fromUnix(-86_400 * 365))     # 1969
    check current()               # only the time changed: the hash still matches
    check build()
    check current()
    setLastModificationTime(f, fromUnix(-11_644_473_600))    # the zero FILETIME (1601)
    check current()               # no OverflowDefect; same content
    check build()
    check current()
    writeFile f, text & "x"
    setLastModificationTime(f, fromUnix(-11_644_473_600))
    check not current()
    writeFile f, text
    setLastModificationTime(f, keep)
    check build()
    check current()

  when not defined(windows):
    test "changes inside a linked folder build again; link loops end":
      let outside = root / "assets"
      createDir outside
      writeFile outside / "pic.txt", "a\n"
      createSymlink(outside, dir / "assets")
      createSymlink(dir, outside / "loop")              # back to the project
      check build()
      check current()
      writeFile outside / "pic.txt", "b\n"
      check not current()
      check build()
      check current()
      removeFile dir / "assets"
      removeFile outside / "loop"
      check build()

    test "an unreadable folder does not stop the build and is never up to date":
      let locked = dir / "locked"
      createDir locked
      writeFile locked / "x.txt", "x"
      setFilePermissions(locked, {})
      defer:
        setFilePermissions(locked, {fpUserRead, fpUserWrite, fpUserExec})
        removeDir locked
      var readable = true
      try: (for _ in walkDir(locked, checkDir = true): discard)
      except OSError: readable = false
      if not readable:                                  # not root
        check build()
        check not current()

removeDir root
