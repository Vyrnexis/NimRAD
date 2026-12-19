## Compiling another program of the project (a test file) with a profile's settings.
import std/[unittest, os, strutils, times, sequtils]
import nimvcl
import ide/[fileio, project, builder, buildprofiles, buildcheck]

if not existsEnv("SDL_VIDEO_DRIVER"): putEnv("SDL_VIDEO_DRIVER", "offscreen")
putEnv("SDL_RENDER_DRIVER", "software")

let root = canonicalPath(getTempDir()) / ("nimrad-buildfile-" & $getCurrentProcessId())
removeDir root
createDir root

const probe = """
import std/[os, strutils]
when defined(release):
  echo "mode=release"
else:
  echo "mode=debug"
echo "args=" & commandLineParams().join(",")
echo "cwd=" & getCurrentDir().extractFilename
"""

proc mkProject(name: string): Project =
  let d = root / name
  createDir d / "tests" / "sub"
  writeFile(d / name & ".nim", "echo \"main\"\n")
  writeFile(d / "tests" / "tprobe.nim", probe)
  writeFile(d / "tests" / "sub" / "tprobe.nim", probe)
  writeFile(d / "tests" / "tbad.nim", "echo nothere\n")
  result = Project(filePath: d / name & ".nimproj", name: name, mainFile: name & ".nim",
                   outputDir: "build")
  result.save()

proc pumpUntil(cond: proc(): bool, seconds = 120.0): bool =
  let t0 = epochTime()
  while not cond():
    if epochTime() - t0 > seconds: return false
    Application.processMessages(20)
  true

Application.init()

proc compile(p: Project, prof: BuildProfile, src: string): tuple[ok: bool, exe: string, lines: seq[string]] =
  var done = false
  var ok = false
  var exe = ""
  var lines: seq[string]
  let paths = p.fileBuildPaths(prof, src)
  let onLines = proc(ls: seq[string]) = (lines.add ls)
  let onDone = proc(o: bool, e: string) =
    done = true
    ok = o
    exe = e
  check p.compileFile(prof, src, paths, onLines, onDone)
  check pumpUntil(proc(): bool = done)
  (ok, exe, lines)

suite "paths of a file build":
  test "mirror the path under the profile's tests folder, with their own nimcache":
    let p = mkProject("paths")
    let prof = p.activeBuildProfile
    let a = p.fileBuildPaths(prof, p.dir / "tests" / "tprobe.nim")
    let b = p.fileBuildPaths(prof, p.dir / "tests" / "sub" / "tprobe.nim")
    let out0 = p.profileOutputPath(prof)
    check a.exePath == out0 / "tests" / "bin" / "tests" / "tprobe".addFileExt(ExeExt)
    check b.exePath == out0 / "tests" / "bin" / "tests" / "sub" / "tprobe".addFileExt(ExeExt)
    check a.exePath != b.exePath
    check a.nimcachePath == out0 / "tests" / "nimcache"
    check a.nimcachePath != p.profileNimcachePath(prof)
    check a.exePath != p.profileExePath(prof)

  test "a custom nimcache keeps the tests below it":
    let p = mkProject("paths2")
    var prof = p.activeBuildProfile
    prof.nimcacheDir = "cache"
    let a = p.fileBuildPaths(prof, p.dir / "tests" / "tprobe.nim")
    check a.nimcachePath == p.profileNimcachePath(prof) / "tests"

suite "compile and run a file":
  test "builds the file, not the project, and runs it with filters":
    let p = mkProject("run")
    let prof = p.activeBuildProfile
    let r = p.compile(prof, p.dir / "tests" / "tprobe.nim")
    check r.ok
    if not r.ok: echo r.lines.join("\n")
    check r.exe == p.fileBuildPaths(prof, p.dir / "tests" / "tprobe.nim").exePath
    check fileExists(r.exe)
    check not fileExists(p.profileExePath(prof))        # the project itself was not built
    var out2: seq[string]
    var code = -99
    let onLines = proc(ls: seq[string]) = (out2.add ls)
    let onExit = proc(c: int) = (code = c)
    check p.runProject(r.exe, @["Suite::one", "two"], p.dir, onLines, onExit)
    check pumpUntil(proc(): bool = code != -99)
    check code == 0
    check "mode=debug" in out2
    check "args=Suite::one,two" in out2
    check "cwd=run" in out2

  test "the profile's mode and arguments apply":
    let p = mkProject("rel")
    let r = p.compile(defaultReleaseProfile(), p.dir / "tests" / "tprobe.nim")
    check r.ok
    var out2: seq[string]
    var code = -99
    let onLines = proc(ls: seq[string]) = (out2.add ls)
    let onExit = proc(c: int) = (code = c)
    check p.runProject(r.exe, @[], p.dir, onLines, onExit)
    check pumpUntil(proc(): bool = code != -99)
    check "mode=release" in out2

  test "a compile error is reported as the build's output and no program is made":
    let p = mkProject("bad")
    let r = p.compile(p.activeBuildProfile, p.dir / "tests" / "tbad.nim")
    check not r.ok
    check r.exe == ""
    check r.lines.anyIt("nothere" in it)

  test "a flag that conflicts with the managed output is refused like a project build":
    let p = mkProject("flag")
    var prof = p.activeBuildProfile
    prof.compilerArgs = @["--out:x"]
    let r = p.compile(prof, p.dir / "tests" / "tprobe.nim")
    check not r.ok
    check r.lines.len > 0

  test "the project's build record is left alone":
    let p = mkProject("stamp")
    let prof = p.activeBuildProfile
    check p.compile(prof, p.dir / "tests" / "tprobe.nim").ok
    check not p.isUpToDate(prof)           # nothing recorded for the project itself
    check not dirExists(p.profileOutputPath(prof) / "nimcache")

  test "a link at <output>/tests leading outside the profile's folders is refused":
    when not defined(windows):
      let p = mkProject("linkout")
      let prof = p.activeBuildProfile
      let elsewhere = root / "elsewhere"
      createDir elsewhere
      createDir p.profileOutputPath(prof)
      createSymlink(elsewhere, p.profileOutputPath(prof) / "tests")
      let r = p.compile(prof, p.dir / "tests" / "tprobe.nim")
      check not r.ok
      check r.lines.anyIt("outside" in it)
      check toSeq(walkDirRec(elsewhere)).len == 0     # nothing was created there

  test "a link deeper in the tests folder, to a nimcache outside, is refused":
    when not defined(windows):
      let p = mkProject("linkcache")
      let prof = p.activeBuildProfile
      let elsewhere = root / "elsewhere2"
      createDir elsewhere
      createDir p.profileOutputPath(prof) / "tests"
      createSymlink(elsewhere, p.profileOutputPath(prof) / "tests" / "nimcache")
      let r = p.compile(prof, p.dir / "tests" / "tprobe.nim")
      check not r.ok
      check toSeq(walkDirRec(elsewhere)).len == 0

shutdownBuilder()
removeDir root
