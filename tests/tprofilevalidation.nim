## Fast model and build validation regressions, without an IDE window.
import std/[assertions, os, sequtils, strutils, tempfiles]
import ide/[project, builder, buildprofiles]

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

block nimOptionSemantics:
  # spellings the compiler reads as the managed cache (checked with `nim dump`)
  for flag in ["--nimcache :shared", "--nimcache: shared", "--nimcache = shared",
               "--NimCache=shared", "--nim_cache:shared", "-- nimcache:x".replace("-- ", "--")]:
    doAssert isNimcacheFlag(flag), flag
  for flag in ["--nimcachefoo:x", "-d:nimcache", "--passL:--nimcache:x", "--path:nimcache"]:
    doAssert not isNimcacheFlag(flag), flag
  # forced and spaced defines of `release` select a release build
  for flag in ["-d:release", "-fd:release", "-Fd:release", "--define: release", "-d : release",
               "--define : release", "-d=release", "-D:release", "--De_Fine:rel_ease",
               "-d:Release", "-d:release=false", "-d:release:off", "-d:danger", "-d:Danger",
               "--define:  danger"]:
    doAssert selectsReleaseBuild(flag), flag
    doAssert modeFlagKind(flag) == mfRelease, flag
  for flag in ["-d:releases", "-d:debug", "-d:foo=release", "-u:release", "--opt:speed", "-f",
               "-d:releasex"]:
    doAssert not selectsReleaseBuild(flag), flag
  doAssert modeFlagKind("-fd:debug") == mfDebug
  # the output options too: clusters and spaced separators
  for flag in ["-fo:x", "--out :x", "-fr", "--run : on"]:
    doAssert isOutputFlag(flag), flag
  doAssert not isOutputFlag("--run: off")

block bypassSpellingsAreRefused:
  let p = example()
  for flag in ["--nimcache :shared", "-fd:release", "--define: release", "-Fd:Release"]:
    p.nimFlags = @[]
    var prof = defaultDebugProfile()
    prof.compilerArgs = @[flag]
    p.buildProfiles = @[prof, defaultReleaseProfile()]
    doAssert p.buildFlagError(prof).len > 0, flag
    doAssert not p.compileProjectSync(prof).ok, flag
    doAssert not dirExists(root / "build")
  # validation of the whole set says so as well
  var prof = defaultDebugProfile()
  prof.compilerArgs = @["--nimcache :shared"]
  doAssert "Nimcache folder" in p.validateProjectProfiles(@[prof, defaultReleaseProfile()])
  prof.compilerArgs = @["-fd:release"]
  doAssert "builds in release mode" in p.validateProjectProfiles(@[prof, defaultReleaseProfile()])

block managedCacheComesLast:
  let p = example()
  let prof = defaultDebugProfile()
  var opts = defaultBuildOptions()
  opts.extraArgs = @["--hints:on"]
  let args = p.compileArgs(prof, opts)
  let ci = args.find("--nimcache:" & p.profileNimcachePath(prof))
  doAssert ci >= 0
  # nothing but the output switches and the program follow it
  doAssert args[ci + 1 .. ^2] == @["--outdir:" & p.profileOutputPath(prof), "--out:" & p.profileExePath(prof)]

block explicitProfileSnapshotIsValidated:
  # a snapshot (an explicit profile, the profile of a build that is being retried)
  # builds where *it* says, whatever the project's entry of that ID says now
  let p = example()
  createDir root / "snapproj"
  var snap = defaultReleaseProfile()
  snap.outputDir = "../snap-escape"
  doAssert "outside the project folder" in p.buildFlagError(snap)
  doAssert not p.compileProjectSync(snap).ok
  doAssert not dirExists(root / "snap-escape")
  snap.outputDir = "build/debug"                       # Debug's own folder
  doAssert "shares" in p.buildFlagError(snap)
  snap.outputDir = ""
  snap.buildMode = bmDebug
  snap.compilerArgs = @["-fd:release"]
  doAssert "builds in release mode" in p.buildFlagError(snap)
  snap.compilerArgs = @["--nimcache :x"]
  doAssert "Nimcache folder" in p.buildFlagError(snap)
  # one of a profile that was deleted meanwhile still builds when it is sound ...
  var gone = BuildProfile(id: "gone", name: "Release", buildMode: bmCustom, outputDir: "out/gone")
  p.retiredProfileIds = @["gone"]
  doAssert p.buildFlagError(gone) == ""                # (a name another profile has now does not block it)
  # ... and is refused with its folders outside the project, or colliding with another profile's
  gone.outputDir = "../gone-out"
  doAssert "outside the project folder" in p.buildFlagError(gone)
  gone.outputDir = "build/release"
  doAssert "shares" in p.buildFlagError(gone)
  # the project's own list is still checked
  let q = example()
  q.buildProfiles = @[defaultDebugProfile(), defaultReleaseProfile(),
                      BuildProfile(id: "bad", name: "Bad", buildMode: bmCustom, outputDir: "../bad-out")]
  doAssert "outside the project folder" in q.buildFlagError(defaultDebugProfile())

removeDir(root)
