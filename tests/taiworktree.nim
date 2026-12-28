## Trial runs of AI edits in a detached Git worktree.

when not defined(nimradNoAi) and defined(posix):
  import std/[atomics, monotimes, os, osproc, strutils, tempfiles, times, unicode]
  import ../src/ide/aiworktree

  proc git(dir: string, args: varargs[string]): string =
    let r = execCmdEx("git -c user.name=t -c user.email=t@t " & quoteShellCommand(@args),
                      workingDir = dir)
    doAssert r.exitCode == 0, r.output
    result = r.output

  proc sh(script: string, args: varargs[string]): seq[string] =
    result = @["sh", "-c", script, "sh"] & @args

  proc snapshot(repo: string): string =
    ## Every file (also under .git, except the worktree registrations) and status.
    result = git(repo, "--no-optional-locks", "status", "--porcelain")
    for p in walkDirRec(repo, yieldFilter = {pcFile, pcLinkToFile, pcLinkToDir}, relative = true):
      if p.startsWith(".git/worktrees") or p.startsWith(".git/objects"): continue
      result.add p & "\n"
      if not symlinkExists(repo / p): result.add readFile(repo / p) & "\n"

  var cancelFlag: Atomic[bool]

  proc cancelSoon() {.thread.} =
    sleep 1500
    cancelFlag.store(true)

  proc main() =
    let tmp = createTempDir("nimrad_wt", "")
    defer: removeDir tmp
    let base = tmp / "settings"
    let repo = tmp / "repo"
    let project = repo / "app"
    let outside = tmp / "outside"
    createDir project
    createDir outside
    discard git(repo, "init", "-q")

    proc run(files: openArray[TrialFile], commands: seq[seq[string]]): Trial =
      result = runTrial(base, project, files, commands, 1, addr cancelFlag)

    # not a repository, and no commit
    let plain = tmp / "plain"
    createDir plain
    for dir in [plain, project]:
      let t = runTrial(base, dir, [], @[@["true"]], 1, nil)
      doAssert t.id == "" and t.error.len > 0, t.error
      doAssert trials(base, dir).len == 0
    doAssert not dirExists(base)

    writeFile(repo / ".gitignore", "*.log\n")
    writeFile(project / "keep.txt", "committed\n")
    writeFile(project / "edit.txt", "old\n")
    writeFile(project / "staged.txt", "old\n")
    writeFile(project / "gone.txt", "bye\n")
    writeFile(repo / "top.txt", "old\n")
    createSymlink(outside, project / "link")
    discard git(repo, "add", "-A")
    discard git(repo, "commit", "-qm", "first")
    writeFile(project / "edit.txt", "unstaged\n")
    writeFile(project / "staged.txt", "staged\n")
    discard git(repo, "add", "app/staged.txt")
    removeFile(project / "gone.txt")
    writeFile(project / "new.sh", "untracked\n")
    setFilePermissions(project / "new.sh", {fpUserRead, fpUserWrite, fpUserExec})
    writeFile(repo / "top.txt", "changed\n")
    createSymlink("/etc/hostname", project / "untracked-link")
    let hook = repo / ".git" / "hooks" / "post-checkout"
    createDir hook.parentDir
    writeFile(hook, "#!/bin/sh\ntouch '" & tmp / "hooked" & "'\n")
    setFilePermissions(hook, {fpUserRead, fpUserWrite, fpUserExec})
    let before = snapshot(repo)

    # mirroring, override, retargeting, pass
    let real = expandFilename(project)
    let t = run([("keep.txt", "proposed\n"), ("sub/made.txt", "made\n")],
                @[sh("printf '%s\\n' \"$@\"", real & "/src/main.nim", "--out:" & real & "/build/x",
                     real & "x", real), sh("echo build > built.bin; echo hi > x.log")])
    doAssert t.passed and t.error == "" and t.id.len > 0, t.error & t.output
    doAssert t.commit.len == 40 and t.folder.endsWith("tree/app")
    doAssert t.copied == 5, $t.copied
    doAssert readFile(t.folder / "keep.txt") == "proposed\n"
    doAssert readFile(t.folder / "sub/made.txt") == "made\n"
    doAssert readFile(t.folder / "edit.txt") == "unstaged\n"
    doAssert readFile(t.folder / "staged.txt") == "staged\n"
    doAssert readFile(t.folder / "new.sh") == "untracked\n"
    doAssert fpUserExec in getFilePermissions(t.folder / "new.sh")
    doAssert readFile(t.folder / "../top.txt") == "changed\n"
    doAssert not fileExists(t.folder / "gone.txt")
    doAssert not symlinkExists(t.folder / "untracked-link")
    doAssert "\n" & t.folder & "/src/main.nim\n" in t.output, t.output
    doAssert "\n--out:" & t.folder & "/build/x\n" in t.output
    doAssert "\n" & real & "x\n" in t.output
    doAssert "\n" & t.folder & "\n" in t.output
    doAssert t.output.startsWith("$ sh -c")
    doAssert snapshot(repo) == before
    doAssert not fileExists(tmp / "hooked")

    # a person's edits block removal
    doAssert trials(base, project) == @[t.id]
    doAssert trialChanges(base, project, t.id).len == 0, $trialChanges(base, project, t.id)
    writeFile(t.folder / "edit.txt", "by hand\n")
    writeFile(t.folder / "mine.txt", "mine\n")
    let changes = trialChanges(base, project, t.id)
    doAssert "app/edit.txt" in changes and "app/mine.txt" in changes and changes.len == 2, $changes
    doAssert removeTrial(base, project, t.id, false) != ""
    doAssert fileExists(t.folder / "mine.txt")
    # putting a file back to the committed bytes is an edit too
    removeFile(t.folder / "mine.txt")
    writeFile(t.folder / "edit.txt", "old\n")
    doAssert trialChanges(base, project, t.id) == @["app/edit.txt"]
    # a staged version counts too, even when the file itself is back to what it was
    writeFile(t.folder / "edit.txt", "staged by hand\n")
    discard git(t.folder, "add", "edit.txt")
    writeFile(t.folder / "edit.txt", "unstaged\n")
    doAssert trialChanges(base, project, t.id) == @["app/edit.txt"], $trialChanges(base, project, t.id)
    doAssert removeTrial(base, project, t.id, false) != ""
    discard git(t.folder, "reset", "-q")
    doAssert trialChanges(base, project, t.id).len == 0
    writeFile(t.folder / "edit.txt", "old\n")
    # so is committing
    discard git(t.folder, "-c", "core.hooksPath=/dev/null", "commit", "-qam", "in the tree")
    doAssert removeTrial(base, project, t.id, false) != ""
    doAssert removeTrial(base, project, t.id, true) == ""
    doAssert trials(base, project).len == 0 and not dirExists(t.folder)

    # failure stops the sequence and keeps the tree; output is bounded
    let bad = run([], @[sh("i=0; while [ $i -lt 3000 ]; do printf '\\303\\251\\303\\251\\303\\251\\377'; i=$((i+1)); done"),
                        sh("exit 3"), sh("touch never")])
    doAssert not bad.passed and bad.error == "" and dirExists(bad.folder), bad.error
    doAssert bad.output.len <= 16 * 1024 and validateUtf8(bad.output) < 0
    doAssert not fileExists(bad.folder / "never")
    doAssert removeTrial(base, project, bad.id, false) == ""
    let failed = run([], @[sh("exit 1"), sh("touch never")])
    doAssert not failed.passed and not fileExists(failed.folder / "never")
    doAssert removeTrial(base, project, failed.id, false) == ""

    # nothing escapes the tree
    for path in ["link/evil", "../evil", "/tmp/evil", "a/../../evil", ".git", ""]:
      let e = run([(path, "x")], @[@["true"]])
      doAssert e.id == "" and e.error.len > 0 and e.folder == "", path
    doAssert not fileExists(outside / "evil") and not fileExists(repo / "evil")
    doAssert trials(base, project).len == 0
    doAssert git(repo, "worktree", "list").strip().splitLines().len == 1

    # bad ids
    for id in ["", "..", "a/b", "../x", repeat('a', 65)]:
      doAssert removeTrial(base, project, id, true) != ""
      doAssertRaises(ValueError): discard trialChanges(base, project, id)

    # cancellation during a command
    var thread: Thread[void]
    createThread(thread, cancelSoon)
    let started = getMonoTime()
    let stopped = run([], @[sh("sleep 30")])
    joinThread thread
    doAssert getMonoTime() - started < initDuration(seconds = 15)
    doAssert not stopped.passed and stopped.error == "cancelled" and dirExists(stopped.folder)
    doAssert removeTrial(base, project, stopped.id, false) == ""
    # cancelled before the commands: nothing is left
    let early = run([], @[@["true"]])
    doAssert early.id == "" and early.error.len > 0 and trials(base, project).len == 0
    cancelFlag.store(false)
    doAssert snapshot(repo) == before

    # too much uncommitted work
    for i in 0 .. 500: writeFile(project / ("many" & $i), "x")
    let many = run([], @[@["true"]])
    doAssert many.id == "" and "too many" in many.error, many.error
    echo "taiworktree ok"

  if findExe("git").len == 0: echo "taiworktree skipped: git not found"
  else:
    putEnv("GIT_CONFIG_GLOBAL", "/dev/null")
    putEnv("GIT_CONFIG_NOSYSTEM", "1")
    main()
