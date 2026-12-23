## Event-based file watching (`filewatch` + `IdeForm` integration) and
## fallback-to-poll tests.
import std/[unittest, os, strutils, times, monotimes]
import nimvcl
import ide/[mainform, project, uniteditor, session, filewatch, fileio]

if not existsEnv("SDL_VIDEO_DRIVER"): putEnv("SDL_VIDEO_DRIVER", "offscreen")
putEnv("SDL_RENDER_DRIVER", "software")

let root = canonicalPath(getTempDir()) / ("nimrad-filewatch-" & $getCurrentProcessId())
removeDir root
createDir root

proc bump(path: string, secs = 5) =
  setLastModificationTime(path, getLastModificationTime(path) + initDuration(seconds = secs))

proc rewrite(path, text: string, secs = 5) =
  writeFile(path, text)
  bump(path, secs)

proc pumpUntil(cond: proc(): bool, maxSeconds = 4.0): bool =
  let deadline = getMonoTime() + initDuration(milliseconds = int(maxSeconds * 1000))
  while getMonoTime() < deadline:
    if cond(): return true
    Application.processMessages(20)
  cond()

proc pumpFor(seconds: float) =
  let deadline = getMonoTime() + initDuration(milliseconds = int(seconds * 1000))
  while getMonoTime() < deadline:
    Application.processMessages(20)

suite "filewatch path filtering":
  test "ignores build, nimcache, and internal directories but not source files":
    check shouldIgnoreWatchPath("")
    check shouldIgnoreWatchPath("build")
    check shouldIgnoreWatchPath("build/app")
    check shouldIgnoreWatchPath("src/build/tmp.o")
    check shouldIgnoreWatchPath("nimcache/foo.c")
    check shouldIgnoreWatchPath(".nimcache/bar.o")
    check shouldIgnoreWatchPath("node_modules/pkg/index.js")
    check shouldIgnoreWatchPath(".claude/worktrees/x.nim")
    check not shouldIgnoreWatchPath("unit1.nim")
    check not shouldIgnoreWatchPath("unit1.nif")
    check not shouldIgnoreWatchPath("Proj.nimproj")
    check not shouldIgnoreWatchPath("build.nim")
    check not shouldIgnoreWatchPath("src/buildcheck.nim")

  test "keeps relevant .git refs and HEAD while ignoring objects, logs, and locks":
    check shouldIgnoreWatchPath(".git")
    check shouldIgnoreWatchPath(".git/objects/ab/cdef0123")
    check shouldIgnoreWatchPath(".git/logs/HEAD")
    check shouldIgnoreWatchPath(".git/hooks/pre-commit")
    check shouldIgnoreWatchPath(".git/info/exclude")
    check shouldIgnoreWatchPath(".git/index.lock")
    check shouldIgnoreWatchPath(".git/HEAD.lock")
    check shouldIgnoreWatchPath(".git/refs/heads/main.lock")
    check not shouldIgnoreWatchPath(".git/HEAD")
    check not shouldIgnoreWatchPath(".git/index")
    check not shouldIgnoreWatchPath(".git/packed-refs")
    check not shouldIgnoreWatchPath(".git/MERGE_HEAD")
    check not shouldIgnoreWatchPath(".git/refs/heads/main")
    check not shouldIgnoreWatchPath(".git/refs/tags/v0.10.2")
    check isRelevantGitPath(".git/HEAD")
    check isRelevantGitPath(".git/refs/heads/feature")
    check not isRelevantGitPath(".git/objects/12/34")
    check not isRelevantGitPath("unit1.nim")

  test "supports extra project outputDir ignore prefix":
    check shouldIgnoreWatchPath("out/app", extraIgnore = "out")
    check shouldIgnoreWatchPath("dist/bin/app", extraIgnore = "dist/bin/")
    check not shouldIgnoreWatchPath("output.nim", extraIgnore = "out")
    check not shouldIgnoreWatchPath("dist/unit1.nim", extraIgnore = "dist/bin")

Application.init()
when defined(linux) and FileWatchSupported:
  suite "recursive inotify watches":
    test "new subdirectories deliver subsequent edits without a safety poll":
      let folder = root / "nested"
      createDir(folder)
      var seenPaths: seq[string]
      setWatchHandler(proc(batch: WatchBatch) =
        seenPaths.add batch.paths)
      defer:
        setWatchHandler(nil)
        shutdownFileWatch()
      proc waitForWatchPath(relPath: string, timeoutMs = 4000): bool =
        let deadline = getMonoTime() + initDuration(milliseconds = timeoutMs)
        while getMonoTime() < deadline:
          if relPath in seenPaths: return true
          Application.processMessages(10)
        relPath in seenPaths
      require startFileWatch(root)
      let child = folder / "new"
      createDir(child)
      # Phase 1: wait for inotify to register `child` using a separate readiness file.
      let readyPath = child / "ready.tmp"
      var ready = false
      let readyDeadline = getMonoTime() + initDuration(milliseconds = 4000)
      var seqNo = 0
      while not ready and getMonoTime() < readyDeadline:
        inc seqNo
        writeFile(readyPath, $seqNo)
        ready = waitForWatchPath("nested/new/ready.tmp", timeoutMs = 200)
      require ready
      seenPaths.setLen 0
      # Phase 2: single write per file — a lost first event fails the test.
      writeFile(child / "probe.nim", "first\n")
      check waitForWatchPath("nested/new/probe.nim")
      writeFile(child / "another.nim", "first\n")
      check waitForWatchPath("nested/new/another.nim")

when not FileWatchSupported:
  suite "event-based file watching in the IDE":
    test "the watcher is off on this platform: polling only":
      check not startFileWatch(getTempDir())
      check not fileWatchActive()
else:
  let ide = newIdeForm(settingsFile = root / "settings.json", diskCheckDelay = 2.0)
  ide.showWindow(1000, 700)

  var errors: seq[string]
  ide.showError = proc(text: string) = errors.add text
  ide.askSave = proc(unitName: string): SaveChoice = scCancel
  ide.askMissing = proc(unitName: string, files: seq[string]): MissingChoice = mcCancel

  suite "event-based file watching in the IDE":
    test "opening a project activates the OS watcher and backs off to the slow safety poll":
      check ide.newApplication(root / "ProjA", "ProjA")
      check ide.fileWatchActive
      check fileWatchActive()
      check fileWatchThreadRunning()
      check cmpPaths(fileWatchDir(), root / "ProjA") == 0
      check ide.effectiveDiskCheckDelay == DefaultSafetyPollDelay
      # Disable periodic polling completely for the event-driven tests below
      ide.diskCheckDelay = 3600.0
      ide.safetyPollDelay = 3600.0
      ide.watchDebounceMs = 40
      ide.lastDiskCheck = epochTime()
      ide.syncDiskPollTimer()
      check ide.openUnit("unit1") != nil
      ide.sync()
      pumpFor(0.25)

    test "external edit of a clean .nim unit reloads immediately without polling":
      let ed = ide.openUnit("unit1")
      let path = ide.project.nimPathOf(ide.project.units[ide.project.findUnit("unit1")])
      let old = readFile(path)
      ed.code.caretPos = (1, 2)
      ide.lastDiskCheck = epochTime()
      rewrite(path, old & "\nproc fromWatcher*() = discard\n")
      check pumpUntil(proc(): bool = "fromWatcher" in ed.code.text)
      check not ed.modified
      check ed.code.caretPos == (1, 2)
      check ide.status.panels[ord spMessage].text == "Reloaded unit1 from disk"

    test "external edit of a .nif form file reloads the designer without polling":
      let ed = ide.openUnit("unit1")
      let nfmPath = ide.project.nfmPathOf(ide.project.units[ide.project.findUnit("unit1")])
      let nfm = readFile(nfmPath)
      let at = nfm.rfind(")")
      ide.lastDiskCheck = epochTime()
      rewrite(nfmPath, nfm[0 ..< at] &
              "\n  (object :WatchBtn Button (left 16) (top 16) (caption \"Watch\"))" & nfm[at .. ^1])
      check pumpUntil(proc(): bool =
        for (c, _) in ed.componentTree:
          if c.name == "WatchBtn": return true
        false)
      check not ed.designModified
      check ide.status.panels[ord spMessage].text == "Reloaded unit1 from disk"

    test "external edit of a dirty unit keeps unsaved edits and reports conflict":
      let ed = ide.openUnit("unit1")
      let path = ide.project.nimPathOf(ide.project.units[ide.project.findUnit("unit1")])
      ed.code.insertAt((0, 0), "# local unsaved\n")
      check ed.modified
      let mine = ed.code.text
      ide.say "quiet"
      ide.lastDiskCheck = epochTime()
      rewrite(path, "# external conflicting edit\n", secs = 10)
      check pumpUntil(proc(): bool =
        ide.status.panels[ord spMessage].text == "unit1 changed on disk (unsaved edits kept)")
      check ed.code.text == mine
      check ed.modified
      # Save so unit1 is clean again for the deletion tests
      ide.askOverwrite = proc(text: string): bool = true
      check ide.trySave(ed)
      pumpFor(0.25)

    test "external deletion reaches R12 askMissing immediately (Cancel, Recreate, Close)":
      let ed = ide.openUnit("unit1")
      let u = ide.project.units[ide.project.findUnit("unit1")]
      let nimP = ide.project.nimPathOf(u)
      let keep = readFile(nimP)

      # 1. Cancel leaves the file gone and asks once
      var asked = 0
      var askedFiles: seq[string]
      ide.askMissing = proc(unitName: string, files: seq[string]): MissingChoice =
        inc asked
        askedFiles = files
        mcCancel
      ide.lastDiskCheck = epochTime()
      removeFile(nimP)
      check pumpUntil(proc(): bool = asked == 1)
      check nimP in askedFiles
      check not fileExists(nimP)

      # Restore and allow watcher to settle
      rewrite(nimP, keep, secs = 15)
      pumpFor(0.3)

      # 2. Recreate writes the file back from the editor
      asked = 0
      ide.askMissing = proc(unitName: string, files: seq[string]): MissingChoice =
        inc asked
        mcRecreate
      ide.lastDiskCheck = epochTime()
      removeFile(nimP)
      check pumpUntil(proc(): bool = asked == 1 and fileExists(nimP))
      check ed.vanishedFiles.len == 0
      pumpFor(0.3)

      # 3. Rename-away (moveFile) also triggers R12 askMissing with Close
      let movedTo = ide.project.dir / "unit1_moved.nim.bak"
      asked = 0
      ide.askMissing = proc(unitName: string, files: seq[string]): MissingChoice =
        inc asked
        mcClose
      let beforeTabs = ide.editors.len
      ide.lastDiskCheck = epochTime()
      moveFile(nimP, movedTo)
      check pumpUntil(proc(): bool = asked == 1 and ide.editors.len == beforeTabs - 1)
      check not fileExists(nimP)
      # Put unit1 back and reopen for remaining tests
      moveFile(movedTo, nimP)
      ide.askMissing = proc(unitName: string, files: seq[string]): MissingChoice = mcCancel
      check ide.openUnit("unit1") != nil
      pumpFor(0.3)

    test "burst of rapid file changes coalesces into minimal disk checks":
      let ed = ide.openUnit("unit1")
      let path = ide.project.nimPathOf(ide.project.units[ide.project.findUnit("unit1")])
      let runsBefore = ide.diskCheckRuns
      for i in 0 ..< 20:
        writeFile(ide.project.dir / ("burst_" & $i & ".txt"), "data " & $i)
      rewrite(path, readFile(path) & "\nproc burstDone*() = discard\n", secs = 20)
      check pumpUntil(proc(): bool = "burstDone" in ed.code.text)
      pumpFor(0.25)
      let runsDelta = ide.diskCheckRuns - runsBefore
      check runsDelta >= 1 and runsDelta <= 5

    test "ignored build, nimcache, and .git/objects directories do not trigger disk checks":
      createDir(ide.project.dir / "build")
      createDir(ide.project.dir / "nimcache")
      createDir(ide.project.dir / ".git" / "objects" / "ab")
      # Restart watch so ignored dirs already exist on initial walk too
      check ide.startFileWatch()
      pumpFor(0.25)
      let runsBefore = ide.diskCheckRuns
      writeFile(ide.project.dir / "build" / "out.bin", "1234")
      writeFile(ide.project.dir / "nimcache" / "gen.c", "int x;")
      writeFile(ide.project.dir / ".git" / "objects" / "ab" / "cdef", "obj")
      pumpFor(0.35)
      check ide.diskCheckRuns == runsBefore

    test "switching projects moves the watch to the new project":
      let projADir = ide.project.dir
      let projANim = ide.project.nimPathOf(ide.project.units[ide.project.findUnit("unit1")])
      check ide.newApplication(root / "ProjB", "ProjB")
      check ide.fileWatchActive
      check cmpPaths(fileWatchDir(), root / "ProjB") == 0
      let edB = ide.openUnit("unit1")
      check edB != nil
      ide.diskCheckDelay = 3600.0
      ide.safetyPollDelay = 3600.0
      ide.lastDiskCheck = epochTime()
      ide.syncDiskPollTimer()
      pumpFor(0.25)
      let runsBefore = ide.diskCheckRuns
      # Touching old ProjA must not wake the watcher
      rewrite(projANim, readFile(projANim) & "\n# old project\n", secs = 25)
      pumpFor(0.35)
      check ide.diskCheckRuns == runsBefore
      # Editing ProjB triggers immediately
      let projBNim = ide.project.nimPathOf(ide.project.units[ide.project.findUnit("unit1")])
      rewrite(projBNim, readFile(projBNim) & "\nproc inProjB*() = discard\n", secs = 10)
      check pumpUntil(proc(): bool = "inProjB" in edB.code.text)

    test "watch events arriving while compiling are deferred until idle":
      let ed = ide.openUnit("unit1")
      let path = ide.project.nimPathOf(ide.project.units[ide.project.findUnit("unit1")])
      ide.buildPhase = bpCompiling
      ide.lastDiskCheck = epochTime()
      rewrite(path, readFile(path) & "\nproc afterBuild*() = discard\n", secs = 30)
      check pumpUntil(proc(): bool = ide.watchDeferred)
      check "afterBuild" notin ed.code.text
      ide.buildPhase = bpIdle
      check pumpUntil(proc(): bool = "afterBuild" in ed.code.text)
      check not ide.watchDeferred

  suite "fallback to polling and clean shutdown":
    test "falls back to periodic polling when the watcher cannot start":
      let ed = ide.openUnit("unit1")
      let path = ide.project.nimPathOf(ide.project.units[ide.project.findUnit("unit1")])
      fileWatchForceFail = true
      defer: fileWatchForceFail = false
      ide.diskCheckDelay = 0.1
      ide.safetyPollDelay = 3600.0
      check not ide.startFileWatch()
      check not ide.fileWatchActive
      check not fileWatchActive()
      check ide.effectiveDiskCheckDelay == 0.1
      ide.lastDiskCheck = epochTime()
      rewrite(path, readFile(path) & "\nproc fromFallbackPoll*() = discard\n", secs = 40)
      check pumpUntil(proc(): bool = "fromFallbackPoll" in ed.code.text)
      check ide.status.panels[ord spMessage].text == "Reloaded unit1 from disk"

    test "a file outside the watched project keeps the normal poll":
      check ide.startFileWatch()
      ide.diskCheckDelay = 2.0
      ide.safetyPollDelay = DefaultSafetyPollDelay
      check ide.effectiveDiskCheckDelay == DefaultSafetyPollDelay
      let outside = root / "outside.nim"
      writeFile(outside, "let x = 1\n")
      let ext = ide.openExternalFile(outside)
      check ext != nil
      check ide.effectiveDiskCheckDelay == 2.0         # the watcher cannot see it
      check ide.closeEditor(ext, promptSave = false)
      check ide.effectiveDiskCheckDelay == DefaultSafetyPollDelay

    test "shutdown joins the watcher thread cleanly and supports restart":
      fileWatchForceFail = false
      check ide.startFileWatch()
      check ide.fileWatchActive
      check fileWatchThreadRunning()
      ide.stopFileWatch(shutdown = true)
      check not ide.fileWatchActive
      check not fileWatchActive()
      check not fileWatchThreadRunning()
      # Restartable after shutdown
      check ide.startFileWatch()
      check ide.fileWatchActive
      check fileWatchThreadRunning()
      ide.stopFileWatch(shutdown = true)
      check not fileWatchThreadRunning()
      check errors.len == 0

removeDir root
