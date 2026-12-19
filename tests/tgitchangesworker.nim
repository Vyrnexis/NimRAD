## The Git Changes worker: Git runs off the UI thread, requests are serialized,
## stale replies are discarded, and queued mutations are never coalesced away.
import std/[unittest, os, strutils, sets, tempfiles, times]
import nimvcl
import ide/[mainform, gitchanges, gitchangesworker, proctree]

proc runGit(dir: string, args: openArray[string]) =
  let r = runChildCapture("git", args, dir, timeoutMs = 10_000)
  doAssert r.ok and r.exitCode == 0, args.join(" ") & "\n" & r.output

proc initRepo(dir: string) =
  createDir(dir)
  runGit(dir, ["init", "-q"])
  runGit(dir, ["config", "user.name", "NimRAD Test"])
  runGit(dir, ["config", "user.email", "test@example.com"])
  runGit(dir, ["config", "commit.gpgsign", "false"])

proc entryFor(snap: GitStatusSnapshot, path: string): GitChangeEntry =
  for e in snap.unstaged:
    if e.repoPath == path: return e
  doAssert false, "missing " & path

proc pumpUntil(cond: proc(): bool, seconds = 20.0): bool =
  let t0 = epochTime()
  while not cond():
    if epochTime() - t0 > seconds: return false
    Application.processMessages(5)
  true

suite "git changes worker":
  when defined(posix):
    let root = createTempDir("nimrad-tgcworker-", "")
    defer: removeDir(root)
    Application.init()
    let repo = root / "repo"
    initRepo(repo)
    writeFile(repo / "a.txt", "a\n")
    writeFile(repo / "b.txt", "b\n")
    # A slow Git: every command takes 0.4 s.
    let slow = root / "slowgit"
    writeFile(slow, "#!/bin/sh\nsleep 0.4\nexec git \"$@\"\n")
    setFilePermissions(slow, {fpUserRead, fpUserWrite, fpUserExec})

    test "a status request returns at once and the reply arrives on the UI loop":
      var got = 0
      var snapOk = false
      let cb = proc(reqId: int, dir: string, snap: GitStatusSnapshot) =
        inc got
        snapOk = snap.state == grsReady and snap.unstaged.len == 2
      let t0 = epochTime()
      let id = requestGitChangesStatus(repo, cb, gitExe = slow)
      check id > 0
      check epochTime() - t0 < 0.3          # the UI thread never waited on Git
      check got == 0
      check pumpUntil(proc(): bool = got > 0)
      check snapOk
      check waitGitChangesIdle()

    test "a newer status request supersedes an older one (stale reply dropped)":
      var first, second = 0
      let cb1 = proc(r: int, d: string, s: GitStatusSnapshot) = inc first
      let cb2 = proc(r: int, d: string, s: GitStatusSnapshot) = inc second
      discard requestGitChangesStatus(repo, cb1, gitExe = slow)
      discard requestGitChangesStatus(repo, cb2, gitExe = slow)
      check pumpUntil(proc(): bool = second > 0)
      check waitGitChangesIdle()
      Application.processMessages(20)
      check first == 0
      check second == 1

    test "reset drops pending replies":
      var got = 0
      let cb = proc(r: int, d: string, s: GitStatusSnapshot) = inc got
      discard requestGitChangesStatus(repo, cb, gitExe = slow)
      resetGitChangesWorker()
      check waitGitChangesIdle()
      discard pumpUntil(proc(): bool = false, 0.3)
      check got == 0

    test "mutations run FIFO and are never coalesced away":
      let snap = buildGitStatusSnapshot(repo)
      check snap.state == grsReady
      var order: seq[string]
      let ea = entryFor(snap, "a.txt")
      let eb = entryFor(snap, "b.txt")
      let cb = proc(reqId: int, kind: GitChangesJobKind, dir: string, res: GitOpResult) =
        order.add (if kind == gcjStage: "stage:" else: "unstage:") & res.affectedPaths.join(",")
      discard requestGitChangesStage(repo, snap, [ea], initHashSet[string](), cb)
      discard requestGitChangesStage(repo, snap, [eb], initHashSet[string](), cb)
      check pumpUntil(proc(): bool = order.len >= 2)
      check order == @["stage:a.txt", "stage:b.txt"]
      check waitGitChangesIdle()
      let staged = buildGitStatusSnapshot(repo)
      check staged.staged.len == 2

    test "a diff reply carries the finished alignment computed on the worker":
      let repo2 = root / "repo2"
      initRepo(repo2)
      writeFile(repo2 / "d.txt", "d\n")
      runGit(repo2, ["add", "--", "d.txt"])
      runGit(repo2, ["commit", "-q", "-m", "initial"])
      writeFile(repo2 / "d.txt", "d\nchanged\n")
      let snap = buildGitStatusSnapshot(repo2)
      let e = entryFor(snap, "d.txt")
      var got = false
      var sides: GitDiffSides
      let cb = proc(r: int, d: string, en: GitChangeEntry, s: GitDiffSides) =
        sides = s
        got = true
      check requestGitChangesDiff(repo2, snap, e, cb) > 0
      check pumpUntil(proc(): bool = got)
      check sides.ok
      check sides.aligned
      check sides.diff.changes.len > 0
      check sides.diff.right.len > sides.diff.left.len
      check waitGitChangesIdle()

    test "shutdown does not wait for a slow read-only Git command":
      let stuck = root / "stuckgit"
      writeFile(stuck, "#!/bin/sh\nsleep 30\nexec git \"$@\"\n")
      setFilePermissions(stuck, {fpUserRead, fpUserWrite, fpUserExec})
      var got = 0
      let cb = proc(r: int, d: string, s: GitStatusSnapshot) = inc got
      check requestGitChangesStatus(repo, cb, gitExe = stuck, timeoutMs = 60_000) > 0
      discard pumpUntil(proc(): bool = false, 0.5)     # the child is running
      check gitChangesWorkerBusy()
      let t0 = epochTime()
      shutdownGitChangesWorker()
      check epochTime() - t0 < 5.0
      check got == 0
      # The worker restarts on demand and works normally afterwards.
      var ok = false
      let cb2 = proc(r: int, d: string, s: GitStatusSnapshot) =
        ok = s.state == grsReady
      check requestGitChangesStatus(repo, cb2) > 0
      check pumpUntil(proc(): bool = ok)
      check waitGitChangesIdle()

    test "closing the project during a Stage preflight never runs git add":
      let repo3 = root / "repo3"
      initRepo(repo3)
      writeFile(repo3 / "c.txt", "c\n")
      let mark = root / "preflight.mark"
      let release = root / "preflight.release"
      # The listing step of the preflight parks until the test lets it go.
      let hold = root / "holdgit"
      writeFile(hold, "#!/bin/sh\ncase \"$*\" in\n*ls-files*)\n  touch '" & mark &
        "'\n  while [ ! -e '" & release & "' ]; do sleep 0.02; done;;\nesac\nexec git \"$@\"\n")
      setFilePermissions(hold, {fpUserRead, fpUserWrite, fpUserExec})
      let snap = buildGitStatusSnapshot(repo3)
      check snap.state == grsReady
      let ec = entryFor(snap, "c.txt")
      var results: seq[GitOpResult]
      let cb = proc(reqId: int, kind: GitChangesJobKind, dir: string, res: GitOpResult) =
        results.add res
      check requestGitChangesStage(repo3, snap, [ec], initHashSet[string](), cb,
                                   gitExe = hold) > 0
      check pumpUntil(proc(): bool = fileExists(mark))   # the worker is mid-preflight
      resetGitChangesWorker()                            # the project is closed
      writeFile(release, "go")
      check waitGitChangesIdle()
      discard pumpUntil(proc(): bool = false, 0.3)
      check results.len == 0                             # the reply was discarded
      check buildGitStatusSnapshot(repo3).staged.len == 0   # and nothing was staged

    test "reset kills a running status Git so the next project is not delayed":
      let mark = root / "status.mark"
      let hang = root / "hanggit"
      writeFile(hang, "#!/bin/sh\ntouch '" & mark & "'\nexec sleep 30\n")
      setFilePermissions(hang, {fpUserRead, fpUserWrite, fpUserExec})
      var got = 0
      let cb = proc(r: int, d: string, s: GitStatusSnapshot) = inc got
      discard requestGitChangesStatus(repo, cb, timeoutMs = 60_000, gitExe = hang)
      check pumpUntil(proc(): bool = fileExists(mark))   # Git is running
      let t0 = epochTime()
      resetGitChangesWorker()
      check waitGitChangesIdle(10_000)
      check epochTime() - t0 < 10.0                      # not the 30 s sleep
      discard pumpUntil(proc(): bool = false, 0.2)
      check got == 0
