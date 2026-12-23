import std/[unittest, os, strutils, sets]
import ide/[project, folderproject, fileio]

let root = expandFilename(getTempDir()) / ("nimrad-folderproj-" & $getCurrentProcessId())
removeDir(root)
createDir(root)

proc snapshotTree(dir: string): HashSet[string] =
  result = initHashSet[string]()
  for path in walkDirRec(dir, yieldFilter = {pcFile, pcDir, pcLinkToFile, pcLinkToDir}):
    let rel = relPosix(path, dir)
    if fileExists(path) and not symlinkExists(path):
      result.incl("F:" & rel & ":" & $readFile(path).len)
    elif dirExists(path):
      result.incl("D:" & rel)

suite "folder project model":
  test "openFolderProject sets canonical identity and leaves filePath empty":
    let d = root / "sample.app"
    createDir(d / "src")
    writeFile(d / "src" / "main.nim", "echo \"hello\"\n")
    when defined(posix):
      let link = root / "sample-link"
      createSymlink(d, link)
      let p = openFolderProject(link)
      check p.rootDir == canonicalPath(d)
      check p.projectKeyPath() == canonicalPath(d)
    else:
      let p = openFolderProject(d)
      check p.rootDir == canonicalPath(d)
      check p.projectKeyPath() == canonicalPath(d)

    check p.kind == pkFolder
    check p.isFolder()
    check p.filePath == ""
    check p.dir() == canonicalPath(d)
    check p.name == "sample.app"
    check not p.hasMainFile()
    check p.mainPath() == ""
    check p.mainEditorName() == ""
    check not p.autoImports
    check not p.importAll
    check p.profileExePath(p.activeBuildProfile()) == ""
    check p.profileDisplayExe(p.activeBuildProfile()) == ""
    check p.validateProjectProfiles(p.profiles()) == ""

  test "openFolderProject rejects missing path and regular files":
    expect ProjectError:
      discard openFolderProject(root / "does-not-exist")
    let f = root / "plainfile.txt"
    writeFile(f, "hi")
    expect ProjectError:
      discard openFolderProject(f)

  test "empty folder opens cleanly":
    let d = root / "empty"
    createDir(d)
    let p = openFolderProject(d)
    check p.isFolder()
    check p.folderIndex.entries.len == 0
    check p.folderIndex.nimFiles.len == 0
    check p.units.len == 0
    check p.sourceFiles().len == 0
    check not p.hasMainFile()
    check not p.usesNimvcl()
    check p.nimvclSrc() == ""

  test "deterministic order and ignored directories":
    let d = root / "ordered"
    createDir(d / "zeta")
    createDir(d / "Alpha")
    createDir(d / ".git" / "objects")
    createDir(d / ".hg")
    createDir(d / ".svn")
    createDir(d / "nimcache")
    createDir(d / ".nimcache")
    createDir(d / "build")
    createDir(d / "bin")
    createDir(d / "node_modules" / "pkg")
    writeFile(d / "z.nim", "")
    writeFile(d / "a.nim", "")
    writeFile(d / "A.nim", "")
    writeFile(d / "zeta" / "zmod.nim", "")
    writeFile(d / "Alpha" / "amod.nim", "")
    writeFile(d / ".git" / "objects" / "ignored.nim", "")
    writeFile(d / ".hg" / "ignored.nim", "")
    writeFile(d / ".svn" / "ignored.nim", "")
    writeFile(d / "nimcache" / "ignored.nim", "")
    writeFile(d / ".nimcache" / "ignored.nim", "")
    writeFile(d / "build" / "ignored.nim", "")
    writeFile(d / "bin" / "ignored.nim", "")
    writeFile(d / "node_modules" / "pkg" / "ignored.nim", "")

    let p = openFolderProject(d)
    var rels: seq[string] = @[]
    for e in p.folderIndex.entries:
      rels.add e.relativePath
    # on a case-insensitive disk `A.nim` and `a.nim` are one file
    let upper = if sameFile(d / "A.nim", d / "a.nim"): @[] else: @["A.nim"]
    check rels == @["Alpha", "Alpha/amod.nim", "zeta", "zeta/zmod.nim"] & upper & @["a.nim", "z.nim"]
    check p.folderIndex.nimFiles == @["Alpha/amod.nim", "zeta/zmod.nim"] & upper & @["a.nim", "z.nim"]

  test "configured profile output and cache dirs are skipped":
    let d = root / "profile-skip"
    createDir(d / "src")
    createDir(d / "custom_out")
    createDir(d / "custom_cache")
    writeFile(d / "src" / "app.nim", "echo 1\n")
    writeFile(d / "custom_out" / "gen.nim", "")
    writeFile(d / "custom_cache" / "cached.nim", "")

    let idx = scanFolder(d, [d / "custom_out", d / "custom_cache"])
    check idx.nimFiles == @["src/app.nim"]

  test "nested duplicate basenames stay distinct":
    let d = root / "dups"
    createDir(d / "src")
    createDir(d / "tests")
    writeFile(d / "src" / "utils.nim", "proc srcUtil*() = discard\n")
    writeFile(d / "tests" / "utils.nim", "proc testUtil*() = discard\n")

    let p = openFolderProject(d)
    check p.units.len == 2
    check p.findUnit("src/utils.nim") >= 0
    check p.findUnit("tests/utils.nim") >= 0
    check p.unitOfFile(d / "src" / "utils.nim") == "src/utils.nim"
    check p.unitOfFile(d / "tests" / "utils.nim") == "tests/utils.nim"

  test "lazy registration of non-nim files preserves them across refresh and excludes from sourceFiles":
    let d = root / "lazy"
    createDir(d / "src")
    writeFile(d / "src" / "main.nim", "echo 1\n")
    writeFile(d / "README.md", "# Hello\n")
    writeFile(d / "outside.txt", "no\n")
    let outside = root / "outside_root.txt"
    writeFile(outside, "nope\n")

    let p = openFolderProject(d)
    check p.units.len == 1
    let readmeUnit = p.registerFolderFile(d / "README.md")
    check readmeUnit.name == "README.md"
    check readmeUnit.nimPath == "README.md"
    check p.units.len == 2
    # Idempotent registration.
    discard p.registerFolderFile("README.md")
    check p.units.len == 2
    # Outside file refused.
    expect ProjectError:
      discard p.registerFolderFile(outside)
    # Non-nim unit survives refresh, absent from sourceFiles.
    p.refreshFolderFiles()
    check p.findUnit("README.md") >= 0
    check p.sourceFiles() == @[canonicalPath(d / "src" / "main.nim")]

  test "write guards never modify workspace files":
    let d = root / "readonly-check"
    createDir(d)
    let cfgText = "--path:\"../old/nimvcl/src\"\n"
    writeFile(d / "nim.cfg", cfgText)
    writeFile(d / "main.nim", "import nimvcl/prelude\n")
    let before = snapshotTree(d)

    let p = openFolderProject(d)
    check not p.projectModified()
    check not p.projectChangedOnDisk()
    check not p.syncNimCfg()
    expect ProjectError:
      p.save()

    check readFile(d / "nim.cfg") == cfgText
    check snapshotTree(d) == before
    var hasNimproj = false
    for kind, path in walkDir(d):
      if kind == pcFile and path.endsWith(ProjectExt):
        hasNimproj = true
    check not hasNimproj

suite "symlink containment":
  test "directory symlinks are not followed and escaping file symlinks are excluded":
    when defined(posix):
      let ws = root / "symws"
      let outsideDir = root / "symoutside"
      createDir(ws / "src")
      createDir(outsideDir)
      writeFile(ws / "src" / "real.nim", "echo 1\n")
      writeFile(outsideDir / "secret.nim", "echo 2\n")
      createSymlink(outsideDir, ws / "ext_dir")
      createSymlink(outsideDir / "secret.nim", ws / "escape.nim")
      createSymlink(ws / "src" / "real.nim", ws / "internal_link.nim")
      createSymlink(ws / "src" / "missing.nim", ws / "broken.nim")

      check resolveContainedPath(ws, ws / "escape.nim") == ""
      check not isInsideWorkspace(ws, ws / "escape.nim")
      check resolveContainedPath(ws, ws / "broken.nim") == ""
      check resolveContainedPath(ws, ws / "internal_link.nim") == canonicalPath(ws / "src" / "real.nim")
      check isInsideWorkspace(ws, ws / "internal_link.nim")

      let p = openFolderProject(ws)
      check p.folderIndex.nimFiles == @["src/real.nim", "internal_link.nim"]
      for rel in p.folderIndex.nimFiles:
        check "ext_dir" notin rel
        check "escape" notin rel
        check "broken" notin rel
    else:
      skip()

suite "usesNimvcl and form pairing":
  test "plain console app, comments, strings, and lookalikes return false":
    let d = root / "plain-nim"
    createDir(d / "examples")
    writeFile(d / "main.nim", """
# import nimvcl
#[
  from nimvcl/prelude import Form
]#
import std/os, nimvcl_extras
let msg = "import nimvcl/prelude"
let raw = r"from nimvcl import Form"
echo msg, raw
""")
    writeFile(d / "examples" / "demo.nim", "import nimvcl/prelude\n")

    let p = openFolderProject(d)
    check not p.usesNimvcl()
    check p.nimvclSrc() == ""

  test "real import nimvcl and from nimvcl return true":
    let d1 = root / "with-import"
    createDir(d1)
    writeFile(d1 / "app.nim", "import std/os, nimvcl/[prelude, controls]\n")
    let p1 = openFolderProject(d1)
    check p1.usesNimvcl()

    let d2 = root / "with-from"
    createDir(d2)
    writeFile(d2 / "app.nim", "from nimvcl/controls/form import Form\n")
    let p2 = openFolderProject(d2)
    check p2.usesNimvcl()

    let d3 = root / "with-multiline"
    createDir(d3)
    writeFile(d3 / "app.nim", "import\n  std/os,\n  nimvcl\n")
    let p3 = openFolderProject(d3)
    check p3.usesNimvcl()

  test "recognized paired nif form requires explicit loadForm and valid nif content":
    let d = root / "form-pair"
    createDir(d)
    writeFile(d / "coincidental.nim", "echo \"not a form\"\n")
    writeFile(d / "coincidental.nif", "(.nif27)\n(form :Form1 Form\n  (width 320))\n")
    writeFile(d / "badnif.nim", "loadForm Form1, \"badnif.nif\"\n")
    writeFile(d / "badnif.nif", "not a nif form\n")
    writeFile(d / "commented.nim", "# loadForm Form1, \"commented.nif\"\n")
    writeFile(d / "commented.nif", "(.nif27)\n(form :Form1 Form\n  (width 320))\n")

    check not isRecognizedFormPair(d, d / "coincidental.nim", d / "coincidental.nif")
    check findPairedForm(d, d / "coincidental.nim") == ""
    check not isRecognizedFormPair(d, d / "badnif.nim", d / "badnif.nif")
    check not isRecognizedFormPair(d, d / "commented.nim", d / "commented.nif")
    check not openFolderProject(d).usesNimvcl()

    writeFile(d / "unit1.nim", "import nimvcl/dsl/formload\nloadForm Form1, \"unit1.nif\"\n")
    writeFile(d / "unit1.nif", "(.nif27)\n(form :Form1 Form\n  (width 640)\n  (height 480))\n")
    check isRecognizedFormPair(d, d / "unit1.nim", d / "unit1.nif")
    check findPairedForm(d, d / "unit1.nim") == "unit1.nif"
    check openFolderProject(d).usesNimvcl()

  test "manifest projects keep usesNimvcl true":
    let p = Project(filePath: root / "fake.nimproj", name: "fake", mainFile: "fake.nim")
    check not p.isFolder()
    check p.projectKeyPath() == root / "fake.nimproj"
    check p.usesNimvcl()

removeDir(root)
