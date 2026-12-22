## Terminal history: move-to-newest, trimming, per-project files, removal, clear.
import std/[unittest, os, strutils]
when defined(posix):
  import std/posix
import nimvcl
import ide/terminalpanel

if not existsEnv("SDL_VIDEO_DRIVER"): putEnv("SDL_VIDEO_DRIVER", "offscreen")
putEnv("SDL_RENDER_DRIVER", "software")

Application.init()
let host = newForm(nil, 700, 400)
host.show()
let term = newTerminalPanel(host)
let dir = getTempDir() / "nimrad_thist_" & $getCurrentProcessId()
removeDir dir
term.historyDir = dir
term.setHistoryProject("")
host.syncMetrics()

proc rows(): seq[string] =
  for s in term.historyList.items: result.add s

suite "Terminal history":
  test "running a known command moves it to the newest place":
    for c in ["echo a", "echo b", "echo c", "echo a"]: term.recordHistory c
    check term.history == @["echo b", "echo c", "echo a"]
    check rows() == @["echo a", "echo c", "echo b"]   # newest first

  test "MaxHistory trims the oldest":
    term.clearHistory()
    for i in 1 .. MaxHistory + 5: term.recordHistory "cmd" & $i
    check term.history.len == MaxHistory
    check term.history[0] == "cmd6"
    check term.history[^1] == "cmd" & $(MaxHistory + 5)

  test "save and load round trip per project":
    term.clearHistory()
    let projA = dir / "projA"
    let projB = dir / "projB"
    createDir projA
    createDir projB
    term.setHistoryProject(projA)
    term.recordHistory "one"
    term.recordHistory "two"
    term.setHistoryProject(projB)
    check term.history.len == 0
    term.recordHistory "other"
    term.setHistoryProject(projA)
    check term.history == @["one", "two"]
    check readFile(historyFilePath(dir, projA)) == "one\ntwo\n"
    term.setHistoryProject(projB)
    check term.history == @["other"]
    term.setHistoryProject("")
    check term.history.len == 0

  test "removal and clear are saved":
    let proj = dir / "projA"
    term.setHistoryProject(proj)
    term.removeHistory(0)
    check term.history == @["two"]
    term.removeHistory(5)            # out of range: ignored
    check term.history == @["two"]
    term.setHistoryProject(proj)
    check term.history == @["two"]
    term.clearHistory()
    term.setHistoryProject(proj)
    check term.history.len == 0

  test "commands with line breaks are not saved":
    let proj = dir / "projB"
    term.setHistoryProject(proj)
    term.clearHistory()
    term.recordHistory "ok"
    term.recordHistory "bad\nline"
    term.recordHistory "also\rbad"
    term.setHistoryProject(proj)
    check term.history == @["ok"]

  test "an unwritable history dir is ignored":
    writeFile(dir / "afile", "x")
    term.historyDir = dir / "afile" / "sub"
    term.recordHistory "still works"
    check term.history[^1] == "still works"
    term.historyDir = dir

  test "the History button shows the count":
    term.setHistoryProject("")
    term.clearHistory()
    check term.historyBtn.caption == "History"
    term.recordHistory "a"
    term.recordHistory "b"
    check term.historyBtn.caption == "History (2)"
    term.removeHistory(0)
    check term.historyBtn.caption == "History (1)"
    term.recordHistory "c"
    term.setHistoryProject(dir / "nothing-saved")
    check term.historyBtn.caption == "History"
    term.setHistoryProject("")
    term.clearHistory()
    check term.historyBtn.caption == "History"

  test "list visibility toggle and up/down walking":
    var toggled: seq[bool]
    term.onHistoryToggle = proc(v: bool) = toggled.add v
    check term.historyVisible
    term.historyBtn.onClick(term.historyBtn)
    check not term.historyVisible
    term.toggleHistory()
    check term.historyVisible
    check toggled == @[false, true]
    term.setHistoryProject("")
    term.clearHistory()
    for c in ["x1", "x2", "x3"]: term.recordHistory c
    term.historyPrev(); check term.cmdEdit.text == "x3"
    term.historyPrev(); check term.cmdEdit.text == "x2"
    term.historyNext(); check term.cmdEdit.text == "x3"

  test "historyFilePath preserves legacy std/sha1 filenames":
    # Standard FIPS 180-4 SHA-1 vectors
    check sha1Hex("") == "da39a3ee5e6b4b0d3255bfef95601890afd80709"
    check sha1Hex("abc") == "a9993e364706816aba3e25717850c26c9cd0d89d"
    check sha1Hex("abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq") ==
      "84983e441c3bd26ebaae4aa1f95129e5e54670f1"
    check sha1Hex("/nimrad-known-project-path/demo") ==
      "7f17b2177af00f60e37a3479687b63aa10df29ac"

    check historyFilePath(dir, "") == dir / "_noproject.txt"
    when not defined(windows):
      # Pinned against the pre-replacement std/sha1 output across 1-block,
      # 55/56-byte padding boundary, and multi-block paths.
      check historyFilePath(dir, "/nimrad-known-project-path/demo") ==
        dir / "7f17b2177af00f60e37a3479687b63aa10df29ac.txt"
      check historyFilePath(dir, "/nimrad-known-project-path/exactly-fifty-five-bytes-pad") ==
        dir / "2b00c6ccc5690dcc68214ccaf2cb54001a82fe6c.txt"
      check historyFilePath(dir, "/nimrad-known-project-path/exactly-fifty-six-bytes-paddd") ==
        dir / "8e5e2475270ae27113ebff4f8f5e428495af6b8c.txt"
      check historyFilePath(dir, "/nimrad-known-project-path/with/a/much/longer/nested/directory/name/project") ==
        dir / "9f91020880c7373eccb59226d2a7a4e916496e4d.txt"

suite "Terminal history recording":
  test "recording off stores nothing, in memory or on disk, even with the list shown":
    let proj = dir / "projRec"
    createDir proj
    term.setHistoryProject(proj)
    term.clearHistory()
    term.recording = true
    term.recordHistory "kept"
    term.recording = false
    term.showHistory(true)
    term.recordHistory "secret"
    check term.history == @["kept"]
    check rows() == @["kept"]
    check readFile(historyFilePath(dir, proj)) == "kept\n"
    term.setHistoryProject(proj)             # a restart: still only what was recorded
    check term.history == @["kept"]

  test "removal and clear still work while recording is off":
    let proj = dir / "projRec"
    term.setHistoryProject(proj)
    term.recording = false
    term.clearHistory()
    check term.history.len == 0
    term.setHistoryProject(proj)
    check term.history.len == 0
    term.recording = true

suite "Terminal history clearing":
  test "clearing deletes the saved file and survives a restart":
    let proj = dir / "projClear"
    createDir proj
    term.recording = true
    term.setHistoryProject(proj)
    term.recordHistory "gone soon"
    check fileExists(historyFilePath(dir, proj))
    term.clearHistory()
    check not fileExists(historyFilePath(dir, proj))
    check term.history.len == 0 and rows().len == 0
    term.setHistoryProject(proj)
    check term.history.len == 0
    term.clearHistory()                       # nothing saved: no error
    check not fileExists(historyFilePath(dir, proj))

  test "removing the last command deletes the file too":
    let proj = dir / "projClear"
    term.setHistoryProject(proj)
    term.recordHistory "only"
    term.removeHistory(0)
    check not fileExists(historyFilePath(dir, proj))

  test "clearing all projects deletes every history file and nothing else":
    let iso = dir / "iso_all"
    createDir iso
    let projA = iso / "allA"
    let projB = iso / "allB"
    let hdir = iso / "hist"
    createDir projA
    createDir projB
    term.recording = true
    term.historyDir = hdir
    term.setHistoryProject(projA)
    term.recordHistory "echo a"
    term.setHistoryProject(projB)
    term.recordHistory "echo b"
    term.setHistoryProject("")
    term.recordHistory "echo none"
    writeFile(hdir / "notes.txt", "keep")             # not a history file
    check fileExists(historyFilePath(hdir, projA)) and fileExists(historyFilePath(hdir, projB))
    term.setHistoryProject(projA)
    let r = term.clearAllHistoryDetailed()
    check r.deletedProjects == 2
    check r.deletedNoProject
    check r.failed == 0
    check r.error.len == 0
    check term.history.len == 0
    check not fileExists(historyFilePath(hdir, projA))
    check not fileExists(historyFilePath(hdir, projB))
    check not fileExists(historyFilePath(hdir, ""))
    check fileExists(hdir / "notes.txt")
    term.historyDir = dir

  test "clearing all in isolated dirs handles zero, one project, and no-project":
    let isoZero = dir / "iso_zero"
    createDir isoZero
    term.recording = true
    term.historyDir = isoZero / "hist"
    term.setHistoryProject("")
    let r0 = term.clearAllHistoryDetailed()
    check r0.deletedProjects == 0 and not r0.deletedNoProject and r0.failed == 0
    check term.clearAllHistory() == 0

    let isoOne = dir / "iso_one"
    let projOne = isoOne / "proj"
    createDir projOne
    term.historyDir = isoOne / "hist"
    term.setHistoryProject(projOne)
    term.recordHistory "only_one"
    check fileExists(historyFilePath(term.historyDir, projOne))
    check term.clearAllHistory() == 1
    check not fileExists(historyFilePath(term.historyDir, projOne))

    let isoNoProj = dir / "iso_noproj"
    createDir isoNoProj
    term.historyDir = isoNoProj / "hist"
    term.setHistoryProject("")
    term.recordHistory "only_noproj"
    let rnp = term.clearAllHistoryDetailed()
    check rnp.deletedProjects == 0 and rnp.deletedNoProject and rnp.failed == 0
    check not fileExists(historyFilePath(term.historyDir, ""))
    term.historyDir = dir

  test "clearing all reports failed deletions and refuses symlinked entries":
    let iso = dir / "iso_fail"
    let hdir = iso / "hist"
    let target = iso / "outside.txt"
    let proj = iso / "proj"
    createDir hdir
    createDir proj
    writeFile(target, "keep")
    let linkPath = historyFilePath(hdir, proj)
    when defined(posix):
      createSymlink(target, linkPath)
      term.historyDir = hdir
      term.setHistoryProject("")
      var errors: seq[string]
      term.onHistoryError = proc(msg: string) = errors.add msg
      let r = term.clearAllHistoryDetailed()
      check r.deletedProjects == 0
      check not r.deletedNoProject
      check r.failed == 1
      check r.error.len > 0
      check fileExists(target) and readFile(target) == "keep"
      check symlinkExists(linkPath)
      check errors.len == 1
      term.onHistoryError = nil
      removeFile linkPath
      # Read-only directory causes deletion failure for non-root users
      if posix.geteuid() != 0:
        term.setHistoryProject(proj)
        term.recordHistory "stuck"
        discard posix.chmod(hdir.cstring, Mode(0o500))
        defer: discard posix.chmod(hdir.cstring, Mode(0o700))
        let rr = term.clearAllHistoryDetailed()
        check rr.deletedProjects == 0
        check rr.failed == 1
        check rr.error.len > 0
        check fileExists(linkPath)
        discard posix.chmod(hdir.cstring, Mode(0o100))
        let unreadable = term.clearAllHistoryDetailed()
        check unreadable.failed == 1
        check unreadable.error.len > 0
    term.historyDir = dir

when defined(posix):
  suite "Terminal history private permissions":
    test "creates 0700 dir and 0600 file under permissive umask and tightens existing storage":
      let oldMask = posix.umask(Mode(0))
      defer: discard posix.umask(oldMask)
      let iso = dir / "iso_perm"
      let hdir = iso / "hist"
      let proj = iso / "proj"
      createDir proj
      term.recording = true
      term.historyDir = hdir
      term.setHistoryProject(proj)
      term.recordHistory "echo secret_cmd"
      var stDir, stFile: Stat
      check posix.lstat(hdir.cstring, stDir) == 0
      check (stDir.st_mode.int and 0o777) == 0o700
      let hf = historyFilePath(hdir, proj)
      check posix.lstat(hf.cstring, stFile) == 0
      check (stFile.st_mode.int and 0o777) == 0o600

      # Existing permissive dir/file are tightened when loaded
      discard posix.chmod(hdir.cstring, Mode(0o755))
      discard posix.chmod(hf.cstring, Mode(0o644))
      term.setHistoryProject(proj)
      check posix.lstat(hdir.cstring, stDir) == 0
      check (stDir.st_mode.int and 0o777) == 0o700
      check posix.lstat(hf.cstring, stFile) == 0
      check (stFile.st_mode.int and 0o777) == 0o600
      term.historyDir = dir

    test "recording off and leading-space commands do not create history files":
      let iso = dir / "iso_priv"
      let hdir = iso / "hist"
      let proj = iso / "proj"
      createDir proj
      term.historyDir = hdir
      term.setHistoryProject(proj)
      term.recording = false
      term.recordHistory "echo disabled_cmd"
      check not dirExists(hdir)
      check not fileExists(historyFilePath(hdir, proj))
      term.recording = true
      check term.runCommand(" echo leading_space_cmd")
      check not fileExists(historyFilePath(hdir, proj))
      term.stop()
      term.historyDir = dir

    test "symlinked history directory and file are refused and warn once":
      let iso = dir / "iso_sym"
      let realDir = iso / "real"
      let linkDir = iso / "link"
      let outside = iso / "outside.txt"
      let proj = iso / "proj"
      createDir realDir
      createDir proj
      writeFile(outside, "untouched")
      createSymlink(realDir, linkDir)
      var errors: seq[string]
      term.onHistoryError = proc(msg: string) = errors.add msg
      term.historyDir = linkDir
      term.setHistoryProject(proj)
      term.recordHistory "nope1"
      term.recordHistory "nope2"
      check errors.len == 1
      check not fileExists(historyFilePath(realDir, proj))

      # Regular dir with symlinked history file
      let goodDir = iso / "good"
      createDir goodDir
      let badFile = historyFilePath(goodDir, proj)
      createSymlink(outside, badFile)
      term.historyDir = goodDir
      errors.setLen 0
      term.setHistoryProject(proj)
      term.recordHistory "nope3"
      term.recordHistory "nope4"
      check readFile(outside) == "untouched"
      check errors.len == 1
      term.onHistoryError = nil
      term.historyDir = dir

term.shutdown()
removeDir dir
