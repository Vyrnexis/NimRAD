import std/[unittest, os, strutils]
import ide/[project, folderproject, fileio]

let root = expandFilename(getTempDir()) / ("nimrad-foldermain-" & $getCurrentProcessId())
removeDir(root)
createDir(root)

proc makeDir(path: string): string =
  result = path
  createDir(path)

proc writeText(path, content: string) =
  createDir(path.parentDir)
  writeFile(path, content)

suite "static nimble parser":
  test "parses srcDir, single and multiline bin, comments, binDir, and .nim suffix":
    let meta = parseNimbleStatic("""
# Package manifest
version     = "0.1.0"
srcDir      = "src" # source directory
binDir      = "build/bin"
bin         = @[
  "alpha",      # first binary
  "cli/beta.nim",
  r"gamma",
]
""", "demo")
    check meta.packageName == "demo"
    check meta.srcDir == "src"
    check meta.binDir == "build/bin"
    check meta.bin == @["alpha", "cli/beta.nim", "gamma"]

  test "ignores dynamic expressions and conditional blocks safely":
    let triple = "\"\"\""
    let meta = parseNimbleStatic("""
import std/os
srcDir = "src"
bin = @[getEnv("APP_NAME")]
when defined(windows):
  bin = @["winonly"]
if true:
  srcDir = "wrong"
#[
  bin = @["commented"]
  srcDir = "commented"
]#
description = """ & triple & """
bin = @["indesc"]
srcDir = "indesc"
""" & triple & "\n", "dynpkg")
    check meta.srcDir == "src"
    check meta.bin.len == 0

  test "ignores concatenated and mixed dynamic bin arrays safely":
    let meta1 = parseNimbleStatic("""
srcDir = "src" & "/sub"
bin = @["ok", getEnv("EXTRA")]
""", "mix1")
    check meta1.srcDir == ""
    check meta1.bin.len == 0

    let meta2 = parseNimbleStatic("""
bin = @["a"] & @["b"]
""", "mix2")
    check meta2.bin.len == 0

suite "main file resolution priority":
  test "priority 1: valid user override wins over nimble, conventions, and active editor":
    let d = makeDir(root / "prio1")
    writeText(d / "prio1.nimble", "srcDir = \"src\"\nbin = @[\"tool\"]\n")
    writeText(d / "src" / "tool.nim", "echo \"tool\"\n")
    writeText(d / "src" / "prio1.nim", "echo \"folder\"\n")
    writeText(d / "src" / "main.nim", "echo \"main\"\n")
    writeText(d / "custom" / "entry.nim", "echo \"custom\"\n")
    writeText(d / "other.nim", "echo \"other\"\n")

    let p = openFolderProject(d)
    let res = p.resolveFolderMain("custom/entry.nim", d / "other.nim")
    check res.source == msUser
    check res.relativePath == "custom/entry.nim"
    check not res.staleOverride
    check res.warning == ""

    p.applyResolvedMain(res)
    check p.mainFile == "custom/entry.nim"
    check p.mainFileSource == msUser
    check p.hasMainFile()

    # Absolute in-root override also works and normalizes to relative path.
    let absRes = p.resolveFolderMain(d / "custom" / "entry.nim", "")
    check absRes.source == msUser
    check absRes.relativePath == "custom/entry.nim"
    check not absRes.staleOverride

  test "stale, missing, non-nim, directory, and escaping overrides warn and fall back":
    let d = makeDir(root / "stale")
    let outside = root / "outside_main.nim"
    writeText(outside, "echo \"outside\"\n")
    writeText(d / "src" / "main.nim", "echo \"main\"\n")
    writeText(d / "README.md", "# docs\n")
    createDir(d / "dir.nim")

    let p = openFolderProject(d)

    for bad in ["missing.nim", "README.md", "dir.nim", "../outside_main.nim", outside]:
      let res = p.resolveFolderMain(bad, "")
      check res.staleOverride
      check res.warning.len > 0
      check res.source == msConvention
      check res.relativePath == "src/main.nim"

    when defined(posix):
      createSymlink(outside, d / "escape.nim")
      let escRes = p.resolveFolderMain("escape.nim", "")
      check escRes.staleOverride
      check escRes.warning.len > 0
      check escRes.source == msConvention
      check escRes.relativePath == "src/main.nim"

  test "priority 2: nimble bin + srcDir, multiline, comments, .nim suffix, multiple binaries":
    let d1 = makeDir(root / "nimble_single")
    writeText(d1 / "nimble_single.nimble", """
# app manifest
srcDir = "src"
binDir = "bin"
bin = @["myapp.nim"]
""")
    writeText(d1 / "src" / "myapp.nim", "echo \"myapp\"\n")
    writeText(d1 / "src" / "nimble_single.nim", "echo \"conv\"\n")
    writeText(d1 / "main.nim", "echo \"main\"\n")

    let r1 = resolveFolderMain(d1, "", d1 / "main.nim")
    check r1.source == msNimble
    check r1.relativePath == "src/myapp.nim"
    check r1.warning == ""
    check not r1.staleOverride

    # Multiple binaries prefer package/folder name match and report warning.
    let d2 = makeDir(root / "nimble_multi")
    writeText(d2 / "mytool.nimble", """
srcDir = "src"
bin = @[
  "helper", # secondary
  "mytool", # matches package name
]
""")
    writeText(d2 / "src" / "helper.nim", "echo \"helper\"\n")
    writeText(d2 / "src" / "mytool.nim", "echo \"mytool\"\n")

    let r2 = resolveFolderMain(d2, "", "")
    check r2.source == msNimble
    check r2.relativePath == "src/mytool.nim"
    check r2.warning.contains("helper")
    check r2.warning.contains("mytool")

    # Multiple binaries with no name match pick first valid entry and warn.
    let d3 = makeDir(root / "nimble_first")
    writeText(d3 / "suite.nimble", """
bin = @[
  "missing",
  "first",
  "second",
]
""")
    writeText(d3 / "first.nim", "echo 1\n")
    writeText(d3 / "second.nim", "echo 2\n")

    let r3 = resolveFolderMain(d3, "", "")
    check r3.source == msNimble
    check r3.relativePath == "first.nim"
    check r3.warning.contains("first.nim")
    check r3.warning.contains("second.nim")

  test "root nimble selection prefers folder-named manifest and ignores ambiguous multiples":
    let d1 = makeDir(root / "targetapp")
    writeText(d1 / "other.nimble", "bin = @[\"wrong\"]\n")
    writeText(d1 / "targetapp.nimble", "bin = @[\"right\"]\n")
    writeText(d1 / "wrong.nim", "echo 0\n")
    writeText(d1 / "right.nim", "echo 1\n")
    check resolveFolderMain(d1, "", "").relativePath == "right.nim"

    let d2 = makeDir(root / "ambig")
    writeText(d2 / "a.nimble", "bin = @[\"a\"]\n")
    writeText(d2 / "b.nimble", "bin = @[\"b\"]\n")
    writeText(d2 / "a.nim", "echo 1\n")
    writeText(d2 / "b.nim", "echo 2\n")
    writeText(d2 / "main.nim", "echo 3\n")
    let r2 = resolveFolderMain(d2, "", "")
    check r2.source == msConvention
    check r2.relativePath == "main.nim"

  test "dynamic nimble manifest safely falls through to convention and active editor":
    let d = makeDir(root / "dyn_fallback")
    writeText(d / "dyn_fallback.nimble", """
srcDir = "src"
bin = @[getEnv("BIN_TARGET")]
when defined(linux):
  bin = @["linuxbin"]
""")
    writeText(d / "src" / "linuxbin.nim", "echo \"linux\"\n")
    writeText(d / "src" / "main.nim", "echo \"main\"\n")

    let r = resolveFolderMain(d, "", d / "src" / "linuxbin.nim")
    check r.source == msConvention
    check r.relativePath == "src/main.nim"

  test "priorities 3-5: src/<folder>.nim > <folder>.nim > src/main.nim > main.nim":
    let d = makeDir(root / "conv")
    writeText(d / "main.nim", "echo 4\n")
    check resolveFolderMain(d, "", "").relativePath == "main.nim"
    check resolveFolderMain(d, "", "").source == msConvention

    writeText(d / "src" / "main.nim", "echo 3\n")
    check resolveFolderMain(d, "", "").relativePath == "src/main.nim"
    check resolveFolderMain(d, "", "").source == msConvention

    writeText(d / "conv.nim", "echo 2\n")
    check resolveFolderMain(d, "", "").relativePath == "conv.nim"
    check resolveFolderMain(d, "", "").source == msConvention

    writeText(d / "src" / "conv.nim", "echo 1\n")
    check resolveFolderMain(d, "", "").relativePath == "src/conv.nim"
    check resolveFolderMain(d, "", "").source == msConvention

  test "priority 6: active in-root .nim fallback rejects non-nim and out-of-root files":
    let d = makeDir(root / "active_fb")
    let outFile = root / "external_active.nim"
    writeText(outFile, "echo \"ext\"\n")
    writeText(d / "README.md", "# readme\n")
    writeText(d / "src" / "worker.nim", "echo \"worker\"\n")

    let rOk = resolveFolderMain(d, "", d / "src" / "worker.nim")
    check rOk.source == msActiveEditor
    check rOk.relativePath == "src/worker.nim"
    check rOk.warning == ""

    let rNonNim = resolveFolderMain(d, "", d / "README.md")
    check rNonNim.source == msNone
    check rNonNim.relativePath == ""

    let rOut = resolveFolderMain(d, "", outFile)
    check rOut.source == msNone
    check rOut.relativePath == ""

  test "library-only folder with no matching main file and no active .nim returns msNone":
    let d = makeDir(root / "libonly")
    writeText(d / "libonly.nimble", "srcDir = \"src\"\n")
    writeText(d / "src" / "helpers.nim", "proc add*(a, b: int): int = a + b\n")
    writeText(d / "tests" / "thelpers.nim", "echo \"test\"\n")

    let p = openFolderProject(d)
    let res = p.resolveFolderMain("", "")
    check res.source == msNone
    check res.relativePath == ""
    check res.warning == ""
    check not res.staleOverride

  test "a library's own module is found by the package name":
    let d = makeDir(root / "nim-shapes")               # a checkout folder with another name
    writeText(d / "shapes.nimble", "version = \"1.0\"\nsrcDir = \"src\"\n")
    writeText(d / "src" / "shapes.nim", "discard\n")
    writeText(d / "src" / "other.nim", "discard\n")
    let res = resolveFolderMain(d, "", "src/other.nim")
    check res.source == msConvention
    check res.relativePath == "src/shapes.nim"

  test "stale override preserves warning when automatic detection also warns":
    let d = makeDir(root / "both_warn")
    writeText(d / "both_warn.nimble", "bin = @[\"a\", \"b\"]\n")
    writeText(d / "a.nim", "echo 1\n")
    writeText(d / "b.nim", "echo 2\n")

    let res = resolveFolderMain(d, "gone.nim", "")
    check res.staleOverride
    check res.source == msNimble
    check res.warning.contains("gone.nim")
    check res.warning.contains("Multiple Nimble binaries")

  test "manifest project resolveFolderMain returns configured mainFile with msUser":
    let p = Project(filePath: root / "fake.nimproj", name: "fake", mainFile: "fake.nim")
    let res = p.resolveFolderMain("other.nim", "")
    check res.source == msUser
    check res.relativePath == "fake.nim"

removeDir(root)
