## Fast model and build validation regressions, without an IDE window.
import std/[assertions, os, strutils, tempfiles]
import ide/[project, builder]

let root = createTempDir("nimrad-profile-validation-", "")

proc example(): Project =
  Project(filePath: root / "app.nimproj", name: "app", mainFile: "app.nim", outputDir: "build")

block isolatedCache:
  let p = example()
  for flag in ["--nimcache:shared", "--nim_Cache=shared", "--nimcache"]:
    p.nimFlags = @[flag]
    for prof in p.profiles:
      doAssert flag in p.buildFlagError(prof)
      doAssert "Nimcache folder" in p.compileProjectSync(prof).lines[0]
    p.nimFlags = @[]
    var opts = defaultBuildOptions()
    opts.extraArgs = @[flag]
    doAssert flag in p.buildFlagError(opts)
    doAssert not p.compileProjectSync(opts = opts).ok
    doAssert not dirExists(root / "build")

removeDir(root)
