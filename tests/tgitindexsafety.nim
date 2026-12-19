## Operate only on temporary repositories. Check index contents independently
## of the panel's own status parser.
import std/[os, tempfiles, strutils]
import ide/[gitchanges, proctree, fileio]
when defined(windows): import std/winlean

proc exercise() =
  let root = canonicalPath(createTempDir("nimrad-index-", ""))
  defer: removeDir(root)
  proc git(args: varargs[string]): string {.discardable.} =
    let r = runChildCapture("git", args, root)
    doAssert r.ok and r.exitCode == 0, r.output
    r.output

  git("init", "-q")
  git("config", "user.email", "test@example.com")
  git("config", "user.name", "Git panel tests")
  writeFile(root / "source", "initial")
  git("add", "--", "source")
  let initial = buildGitStatusSnapshot(root)
  doAssert initial.state == grsReady and not initial.hasHead
  removeFile(root / "source")
  doAssert not unstageEntriesSync(initial, initial.staged).ok
  doAssert git("show", ":source") == "initial"
  writeFile(root / "source", "newer")
  doAssert not unstageEntriesSync(initial, initial.staged).ok
  doAssert git("show", ":source") == "initial"
  writeFile(root / "source", "initial")
  git("-c", "commit.gpgsign=false", "commit", "-qm", "initial")
  doAssert not unstageEntriesSync(initial, initial.staged).ok
  doAssert git("show", ":source") == "initial"

  writeFile(root / "source", "independent change")
  writeFile(root / "copy", "initial")
  git("add", "--", "source", "copy")
  # Copy detection varies by Git config. Feed the exact NUL-framed copy row.
  let copied = parsePorcelainV1Z("C  copy\0source\0", root)
  let snap = buildGitStatusSnapshot(root)
  let op = unstageEntriesSync(snap, copied.staged)
  doAssert op.ok and op.affectedPaths == @["copy"]
  doAssert git("show", ":source") == "independent change"
  doAssert git("ls-files", "--", "copy").len == 0

  removeFile(root / "copy")
  createDir(root / "copy")
  writeFile(root / "copy" / "unselected", "must remain untracked")
  doAssert not stagePathsSync(root, ["copy"]).ok
  doAssert not stagePathsSync(root, ["."]).ok
  doAssert git("ls-files", "--", "copy").len == 0
  doAssert git("diff", "--cached", "--name-only").strip == "source"

  # Replacing a folder with a file would silently remove staged children.
  git("add", "--", "copy/unselected")
  removeDir(root / "copy")
  writeFile(root / "copy", "replacement")
  doAssert not stagePathsSync(root, ["copy"]).ok
  doAssert not unstagePathsSync(root, true, ["copy"]).ok
  doAssert git("show", ":copy/unselected") == "must remain untracked"
  # The inverse could remove a staged parent.
  removeFile(root / "source")
  createDir(root / "source")
  writeFile(root / "source" / "child", "replacement")
  doAssert not stagePathsSync(root, ["source/child"]).ok
  doAssert git("show", ":source") == "independent change"
  removeDir(root / "source")
  writeFile(root / "source", "independent change")

  when defined(posix):
    for name in ["topic", "topic\n"]:
      createDir(root / name)
      git("-C", name, "init", "-q")
    let nested = buildGitStatusSnapshot(root / "topic\n")
    doAssert nested.state == grsReady and nested.repoRoot.endsWith("topic\n")
    let link = root / "link"
    createSymlink("source", link)
    let entry = GitChangeEntry(group: gcgUnstaged, kind: gckUntracked,
                               absPath: link, repoPath: "link")
    let diff = loadChangeDiffSync(snap, entry)
    doAssert diff.ok and diff.rightText == "source"
    removeFile(link)
    createSymlink("missing", link)
    let missing = loadChangeDiffSync(snap, entry)
    doAssert missing.ok and missing.rightText == "missing"

proc exerciseRedirectedGitDir() =
  ## A worktree whose `.git` file is pointed at another valid Git directory
  ## after the snapshot must neither pass the preflight nor be reachable by the
  ## mutation itself.
  let base = canonicalPath(createTempDir("nimrad-redirect-", ""))
  defer: removeDir(base)
  proc git(dir: string, args: varargs[string]): string {.discardable.} =
    let r = runChildCapture("git", args, dir)
    doAssert r.ok and r.exitCode == 0, r.output
    r.output
  let work = base / "work"
  createDir(work)
  git(work, "init", "-q", "--separate-git-dir=" & (base / "real.git"))
  let other = base / "other"
  createDir(other)
  git(other, "init", "-q", "--separate-git-dir=" & (base / "other.git"))
  removeFile(other / ".git")
  let realGit = base / "real.git"
  let otherGit = base / "other.git"
  let dotGit = work / ".git"
  let toReal = readFile(dotGit)
  proc setDotGit(text: string) =
    when defined(windows):                      # Git for Windows hides the `.git` file,
      discard setFileAttributesW(newWideCString(dotGit), FILE_ATTRIBUTE_NORMAL)  # and a hidden file cannot be rewritten
    writeFile(dotGit, text)
  let toOther = "gitdir: " & otherGit & "\n"
  proc cachedNames(gitDir: string): string =
    git(base, "--git-dir=" & gitDir, "ls-files", "--cached").strip

  writeFile(work / "a.txt", "a")
  var snap = buildGitStatusSnapshot(work)
  doAssert snap.state == grsReady and snap.gitDir == realGit.normalizedPath

  # 1. Redirected before the mutation: the captured Git directory disagrees.
  setDotGit(toOther)
  doAssert not stageEntriesSync(snap, snap.unstaged).ok
  doAssert cachedNames(realGit).len == 0 and cachedNames(otherGit).len == 0
  setDotGit(toReal)

  # 2. Redirected after the preflight, while `git add` is starting: the
  #    mutation is pinned to the captured directory and still lands there.
  when defined(posix):
    let swap = base / "swapgit"
    writeFile(swap, "#!/bin/sh\nfor a in \"$@\"; do\n  if [ \"$a\" = add ]; then\n" &
      "    printf 'gitdir: " & otherGit & "\\n' > '" & dotGit & "'\n  fi\ndone\nexec git \"$@\"\n")
    setFilePermissions(swap, {fpUserRead, fpUserWrite, fpUserExec})
    let op = stageEntriesSync(snap, snap.unstaged, gitExe = swap)
    doAssert op.ok, op.message
    doAssert readFile(dotGit).startsWith("gitdir: " & otherGit)   # the swap did happen
    doAssert cachedNames(realGit) == "a.txt"
    doAssert cachedNames(otherGit).len == 0

proc exerciseMissingNewFile() =
  ## A staged new file (or the new side of a staged rename) deleted from disk
  ## exists only in the index; unstaging it with HEAD present must refuse.
  let root = canonicalPath(createTempDir("nimrad-missing-", ""))
  defer: removeDir(root)
  proc git(args: varargs[string]): string {.discardable.} =
    let r = runChildCapture("git", args, root)
    doAssert r.ok and r.exitCode == 0, r.output
    r.output
  git("init", "-q")
  git("config", "user.email", "test@example.com")
  git("config", "user.name", "Git panel tests")
  writeFile(root / "base", "base content that is long enough to rename")
  git("add", "--", "base")
  git("-c", "commit.gpgsign=false", "commit", "-qm", "base")

  # AD: staged add, deleted on disk.
  writeFile(root / "added", "only copy")
  git("add", "--", "added")
  removeFile(root / "added")
  doAssert not unstagePathsSync(root, true, ["added"]).ok
  doAssert git("show", ":added") == "only copy"

  # RD: new side of a staged rename, deleted on disk.
  git("mv", "base", "moved")
  removeFile(root / "moved")
  doAssert not unstagePathsSync(root, true, ["base", "moved"]).ok
  doAssert git("show", ":moved") == "base content that is long enough to rename"

  # A tracked file missing on disk is still in HEAD and may be unstaged.
  git("reset", "-q", "--hard", "HEAD")
  git("rm", "-q", "--cached", "base")
  removeFile(root / "base")
  doAssert unstagePathsSync(root, true, ["base"]).ok

  # A staged modification of a tracked file deleted from disk: the index blob
  # is the only copy of the edits, so reset to HEAD would destroy them.
  git("reset", "-q", "--hard", "HEAD")
  writeFile(root / "base", "staged edit that exists only in the index")
  git("add", "--", "base")
  removeFile(root / "base")
  doAssert not unstagePathsSync(root, true, ["base"]).ok
  doAssert git("show", ":base") == "staged edit that exists only in the index"
  git("reset", "-q", "--hard", "HEAD")
  # An ordinary staged deletion (index entry absent) may still be unstaged.
  git("rm", "-q", "--", "base")
  doAssert not fileExists(root / "base")
  doAssert unstagePathsSync(root, true, ["base"]).ok
  doAssert git("ls-files", "--", "base").strip == "base"
  # Staged content identical to HEAD (nothing to lose) may be unstaged too.
  removeFile(root / "base")
  git("add", "-A", "--", "base")
  git("reset", "-q", "--hard", "HEAD")
  removeFile(root / "base")
  doAssert unstagePathsSync(root, true, ["base"]).ok

  # A leftover index.lock explains itself and is never deleted automatically.
  writeFile(root / "locked", "x")
  writeFile(root / ".git" / "index.lock", "")
  let locked = stagePathsSync(root, ["locked"])
  doAssert not locked.ok and "stale .git/index.lock" in locked.message, locked.message
  doAssert fileExists(root / ".git" / "index.lock")

proc exerciseSubmodule() =
  ## A submodule pointer change is a directory on disk: refused, and says why.
  let base = canonicalPath(createTempDir("nimrad-submodule-", ""))
  defer: removeDir(base)
  proc git(dir: string, args: varargs[string]): string {.discardable.} =
    let r = runChildCapture("git", @["-c", "protocol.file.allow=always",
                                     "-c", "commit.gpgsign=false"] & @args, dir)
    doAssert r.ok and r.exitCode == 0, r.output
    r.output
  let inner = base / "inner"
  let outer = base / "outer"
  createDir(inner)
  createDir(outer)
  for d in [inner, outer]:
    git(d, "init", "-q")
    git(d, "config", "user.email", "test@example.com")
    git(d, "config", "user.name", "Git panel tests")
  writeFile(inner / "f", "1")
  git(inner, "add", "--", "f")
  git(inner, "commit", "-qm", "one")
  git(outer, "submodule", "add", "-q", inner, "sub")
  git(outer, "commit", "-qm", "add sub")
  writeFile(inner / "f", "2")
  git(inner, "commit", "-qam", "two")
  git(outer / "sub", "pull", "-q", "origin", "HEAD")
  let snap = buildGitStatusSnapshot(outer)
  doAssert snap.state == grsReady and snap.unstaged.len == 1
  let op = stageEntriesSync(snap, snap.unstaged)
  doAssert not op.ok and "Submodules are not supported" in op.message, op.message

if findExe("git").len > 0:
  exercise()
  exerciseMissingNewFile()
  exerciseSubmodule()
  exerciseRedirectedGitDir()
