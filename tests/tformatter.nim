import std/[unittest, os, strutils]
import ide/[formatter, builder, project]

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
