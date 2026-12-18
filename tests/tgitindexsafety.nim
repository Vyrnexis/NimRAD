## Operate only on temporary repositories. Check index contents independently
## of the panel's own status parser.
import std/[os, tempfiles, strutils]
import ide/[gitchanges, proctree]

proc exercise() =
  let root = createTempDir("nimrad-index-", "")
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

if findExe("git").len > 0: exercise()
