## Unit and integration tests for `ide/gitdiff`: pure unified-0 diff
## parsing, synchronous `git` queries, and async worker + UI delivery.

import std/[unittest, os, tables, strutils, times]
import ide/[gitchanges, gitdiff, proctree]

var
  headChan: Channel[GitHeadReply]
  diffChan: Channel[GitDiffReply]
  branchChan: Channel[GitBranchReply]

headChan.open()
diffChan.open()
branchChan.open()

proc testHeadPoster(r: sink GitHeadReply) {.nimcall, gcsafe.} =
  {.cast(gcsafe).}:
    headChan.send(r)

proc testDiffPoster(r: sink GitDiffReply) {.nimcall, gcsafe.} =
  {.cast(gcsafe).}:
    diffChan.send(r)

proc testBranchPoster(r: sink GitBranchReply) {.nimcall, gcsafe.} =
  {.cast(gcsafe).}:
    branchChan.send(r)

proc drainAsync(timeoutSec = 5.0) =
  let deadline = epochTime() + timeoutSec
  while epochTime() < deadline:
    var got = false
    while true:
      let (ok, r) = headChan.tryRecv()
      if not ok: break
      deliverGitHead(r)
      got = true
    while true:
      let (ok, r) = diffChan.tryRecv()
      if not ok: break
      deliverGitDiff(r)
      got = true
    while true:
      let (ok, r) = branchChan.tryRecv()
      if not ok: break
      deliverGitBranch(r)
      got = true
    if got:
      # Give a brief moment in case a follow-up coalesced message is in flight.
      sleep(10)
    else:
      break

proc waitFor(cond: proc(): bool, timeoutSec = 60.0): bool =
  let deadline = epochTime() + timeoutSec
  while epochTime() < deadline:
    drainAsync(0.05)
    if cond(): return true
    sleep(15)
  drainAsync(0.05)
  cond()

proc clearTestChannels() =
  while diffChan.tryRecv().dataAvailable: discard
  while branchChan.tryRecv().dataAvailable: discard

suite "parseUnifiedZeroDiff":
  test "empty diff and non-hunk lines":
    check parseUnifiedZeroDiff("").len == 0
    let headersOnly =
      "diff --git a/foo.nim b/foo.nim\n" &
      "index 1111111..2222222 100644\n" &
      "--- a/foo.nim\n" &
      "+++ b/foo.nim\n" &
      "+@@ -1,1 +1,1 @@ not a real hunk\n"
    check parseUnifiedZeroDiff(headersOnly).len == 0

  test "an oversized or absurd hunk is skipped whole, not expanded":
    check parseUnifiedZeroDiff("@@ -0,0 +1,50000000 @@\n+a\n").len == 0
    check parseUnifiedZeroDiff("@@ -0,0 +1,9223372036854775807 @@\n+a\n").len == 0
    check parseUnifiedZeroDiff("@@ -0,0 +9223372036854775807,2 @@\n+a\n").len == 0
    # many small hunks that add up past the bound
    var many = ""
    for i in 0 ..< 2000:
      many.add "@@ -" & $(i * 200) & ",0 +" & $(i * 200 + 1) & ",150 @@\n"
    check parseUnifiedZeroDiff(many).len == 0
    # and just inside it everything is marked
    check parseUnifiedZeroDiff("@@ -0,0 +1," & $MaxDiffEntries & " @@\n").len == MaxDiffEntries

  test "pure addition":
    let d1 = parseUnifiedZeroDiff("@@ -0,0 +1,3 @@\n+a\n+b\n+c\n")
    check d1.len == 3
    check d1[0] == glAdded
    check d1[1] == glAdded
    check d1[2] == glAdded

    let d2 = parseUnifiedZeroDiff("@@ -0,0 +1 @@\n+single\n")
    check d2.len == 1
    check d2[0] == glAdded

  test "pure deletion including top of file":
    let topDel = parseUnifiedZeroDiff("@@ -1,2 +0,0 @@\n-old1\n-old2\n")
    check topDel.len == 1
    check topDel[0] == glDeleted

    let midDel = parseUnifiedZeroDiff("@@ -4,2 +3,0 @@\n-a\n-b\n")
    check midDel.len == 1
    check midDel[2] == glDeleted

    let singleTop = parseUnifiedZeroDiff("@@ -1 +0,0 @@\n-x\n")
    check singleTop.len == 1
    check singleTop[0] == glDeleted

  test "pure modification":
    let d1 = parseUnifiedZeroDiff("@@ -5,2 +5,2 @@\n-a\n-b\n+c\n+d\n")
    check d1.len == 2
    check d1[4] == glModified
    check d1[5] == glModified

    let d2 = parseUnifiedZeroDiff("@@ -3 +3 @@\n-old\n+new\n")
    check d2.len == 1
    check d2[2] == glModified

  test "modify plus add":
    let d = parseUnifiedZeroDiff("@@ -5,1 +5,3 @@\n-old\n+new1\n+new2\n+new3\n")
    check d.len == 3
    check d[4] == glModified
    check d[5] == glAdded
    check d[6] == glAdded

  test "modify plus delete":
    let d = parseUnifiedZeroDiff("@@ -5,3 +5,1 @@\n-old1\n-old2\n-old3\n+new1\n")
    check d.len == 1
    check d[4] == glModified

  test "multiple hunks and deletion does not overwrite existing mark":
    let diff =
      "@@ -2,0 +3,2 @@ proc a() =\n+x\n+y\n" &
      "@@ -5,1 +7,1 @@ proc b() =\n-old\n+new\n" &
      "@@ -8,2 +7,0 @@ proc b() =\n-del1\n-del2\n"
    let d = parseUnifiedZeroDiff(diff)
    check d[2] == glAdded
    check d[3] == glAdded
    check d[6] == glModified  # line 6 (0-based) must stay glModified, not glDeleted
    check d.len == 3

suite "gitdiff live queries":
  let tmpRoot = expandFilename(getTempDir()) / ("nimrad-tgitdiff-" & $getCurrentProcessId())
  removeDir(tmpRoot)
  createDir(tmpRoot)

  defer:
    shutdownGitDiff()
    removeDir(tmpRoot)

  test "non-git directory and missing paths return inRepo == false silently":
    let plainDir = tmpRoot / "plain"
    createDir(plainDir)
    let plainFile = plainDir / "hello.nim"
    writeFile(plainFile, "echo 1\n")

    let br = queryGitBranchSync(plainDir)
    check not br.inRepo
    check br.branch == ""

    let df = queryGitDiffSync(plainFile)
    check not df.inRepo
    check df.diffs.len == 0

    check not queryGitBranchSync("").inRepo
    check not queryGitBranchSync(tmpRoot / "missing").inRepo
    check not queryGitDiffSync("").inRepo
    check not queryGitDiffSync(tmpRoot / "missing.nim").inRepo

  if gitAvailable():
    proc runGit(dir: string, args: openArray[string]) =
      let r = runChildCapture("git", args, dir, timeoutMs = 5000)
      doAssert r.ok and r.exitCode == 0, "git failed: " & args.join(" ") & " -> " & r.output

    let repoDir = tmpRoot / "repo"
    createDir(repoDir)
    let tracked = repoDir / "sample.txt"
    writeFile(tracked, "line1\nline2\nline3\nline4\nline5\n")

    runGit(repoDir, ["init"])
    runGit(repoDir, ["config", "user.name", "NimRAD Test"])
    runGit(repoDir, ["config", "user.email", "test@example.com"])
    runGit(repoDir, ["checkout", "-b", "feature-gutter"])
    let nested = repoDir / "sub dir" / "a b.nim"
    let original = "  line1\r\nline2\n\0tail "
    createDir(nested.parentDir)
    writeFile(nested, original)
    test "HEAD before the first commit":
      check "No commit" in queryGitHeadSync(nested).error
    runGit(repoDir, ["add", "sample.txt", "sub dir/a b.nim"])
    runGit(repoDir, ["commit", "-m", "initial"])

    test "HEAD preserves exact bytes and rejects partial or unavailable content":
      writeFile(nested, "unsaved on disk")
      check queryGitHeadSync(nested) == (original, "")
      check queryGitHeadSync(nested, maxBytes = original.len).content == original
      let large = queryGitHeadSync(nested, maxBytes = original.len - 1)
      check large.error.len > 0 and large.content.len == 0
      check "untracked" in queryGitHeadSync(repoDir / "untracked.nim").error
      check "outside" in queryGitHeadSync(tmpRoot / "outside.nim").error

    test "HEAD requests return via the poster and respect reset":
      setGitPosters(testDiffPoster, testBranchPoster, testHeadPoster)
      var replies: seq[string]
      requestGitHead(nested, proc(content, error: string) = replies.add content & error)
      check replies.len == 0
      check waitFor(proc(): bool = replies.len == 1)
      check replies == @[original]
      requestGitHead(nested, proc(content, error: string) = replies.add "stale")
      resetGitDiff()
      requestGitHead(nested, proc(content, error: string) = replies.add content & error)
      check waitFor(proc(): bool = replies.len == 2)
      check replies == @[original, original]

    test "sync branch and diff in real git repo":
      let br = queryGitBranchSync(repoDir)
      check br.inRepo
      check br.branch == "feature-gutter"

      # Clean file: inRepo true, empty diffs
      let clean = queryGitDiffSync(tracked)
      check clean.inRepo
      check clean.diffs.len == 0

      # Modify line 2, delete line 4, add line after line 5
      writeFile(tracked, "line1\nline2-edited\nline3\nline5\nline6-added\n")
      let dirty = queryGitDiffSync(tracked)
      check dirty.inRepo
      check dirty.diffs.getOrDefault(1) == glModified
      check dirty.diffs.getOrDefault(2) == glDeleted
      check dirty.diffs.getOrDefault(4) == glAdded

    when defined(posix):
      test "a program named in the repository's configuration is not started":
        let ran = tmpRoot / "hook-ran"
        let hook = repoDir / "hook.sh"
        writeFile(hook, "#!/bin/sh\ntouch '" & ran & "'\necho x\n")
        setFilePermissions(hook, {fpUserRead, fpUserWrite, fpUserExec})
        runGit(repoDir, ["config", "core.fsmonitor", hook])
        discard runChildCapture("git", ["status"], repoDir)
        check fileExists(ran)                       # plain Git does start it
        removeFile(ran)
        check queryGitBranchSync(repoDir).inRepo
        check queryGitDiffSync(tracked).inRepo
        check queryGitHeadSync(nested).error == ""
        check buildGitStatusSnapshot(repoDir).state == grsReady
        check not fileExists(ran)
        runGit(repoDir, ["config", "--unset", "core.fsmonitor"])
        removeFile(hook)

    test "a diff too long to read whole gives no marks, not some of them":
      let big = repoDir / "big.txt"
      var a, b = ""
      for i in 0 ..< 7500:
        let line = "line " & $i & " " & repeat('x', 50) & "\n"
        a.add line & line
        b.add line & "changed " & line
      writeFile(big, a)
      runGit(repoDir, ["add", "big.txt"])
      runGit(repoDir, ["commit", "-qm", "big"])
      writeFile(big, b)
      let r = queryGitDiffSync(big, timeoutMs = 20_000)
      check r.inRepo and r.diffs.len == 0
      runGit(repoDir, ["checkout", "--", "big.txt"])

    test "detached HEAD reports @shortsha":
      let headSha = runChildCapture("git", ["rev-parse", "--short", "HEAD"], repoDir).output.strip()
      runGit(repoDir, ["checkout", "--detach", "HEAD"])
      let br = queryGitBranchSync(repoDir)
      check br.inRepo
      check br.branch == "@" & headSha
      runGit(repoDir, ["checkout", "feature-gutter"])

    test "async requests, coalescing, reset, and clean shutdown":
      clearTestChannels()
      setGitPosters(testDiffPoster, testBranchPoster)

      var gotBranch = false
      var gotBranchRepo = false
      var gotBranchName = ""
      requestGitBranch(repoDir, proc(dir: string, inRepo: bool, branch: string) =
        gotBranch = true
        gotBranchRepo = inRepo
        gotBranchName = branch
      )
      check waitFor(proc(): bool = gotBranch)
      check gotBranchRepo
      check gotBranchName == "feature-gutter"

      # Rapid saves on the same file coalesce to latest callback and content
      var firstCount = 0
      var secondCount = 0
      var finalDiffs: Table[int, GitLineKind]
      var finalInRepo = false

      writeFile(tracked, "line1\nline2\nline3\nline4\nline5\n")
      requestGitDiff(tracked, proc(file: string, inRepo: bool, diffs: Table[int, GitLineKind]) =
        inc firstCount
      )
      writeFile(tracked, "line1\nline2\nline3\nline4\nline5\nextra\n")
      requestGitDiff(repoDir / "." / "sample.txt",
        proc(file: string, inRepo: bool, diffs: Table[int, GitLineKind]) =
          inc secondCount
          finalInRepo = inRepo
          finalDiffs = diffs
      )

      check waitFor(proc(): bool = secondCount == 1)
      discard waitFor(proc(): bool = false, 0.15)
      check firstCount == 0
      check secondCount == 1
      check finalInRepo
      check finalDiffs.len == 1
      check finalDiffs[5] == glAdded

      # resetGitDiff drops pending work from older generation
      var afterResetCalled = false
      requestGitDiff(tracked, proc(file: string, inRepo: bool, diffs: Table[int, GitLineKind]) =
        afterResetCalled = true
      )
      resetGitDiff()
      discard waitFor(proc(): bool = false, 0.2)
      check not afterResetCalled

      # Clean shutdown & re-use afterwards
      shutdownGitDiff()
      shutdownGitDiff()  # idempotent

      var postShutdownCalled = false
      requestGitBranch(repoDir, proc(dir: string, inRepo: bool, branch: string) =
        postShutdownCalled = inRepo and branch == "feature-gutter"
      )
      check waitFor(proc(): bool = postShutdownCalled)
      shutdownGitDiff()
