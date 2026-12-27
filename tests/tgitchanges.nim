## Unit and headless UI integration tests for the Git Changes panel and staging.
##
## Covers:
## * Pure `parsePorcelainV1Z` parsing (staged, unstaged, simultaneous MM/AM/RM,
##   renames, copies, deletions, merge conflicts, spaces/quotes/Unicode/dashes).
## * Real temporary `git init` repos: unborn HEAD (initial commit), normal
##   commits, staged+unstaged+unsaved same file, renames, deletions, merge
##   conflicts, unusual filenames without shell injection, subdirectory repos,
##   missing `git` binary, and non-git directories.
## * Headless `IdeForm` + `GitChangesPanel` + real `DiffView` modal integration:
##   View menu, Command Palette / Quick Open, group counts, HEAD vs Index /
##   Index vs Disk / Disk vs Editor diffs, multi-select staging & unstaging,
##   never silently saving dirty editors with explicit warning banner, and
##   complete absence of destructive commands.

import std/[unittest, os, strutils, sets, tempfiles, times, atomics]
import nimvcl
import ide/[mainform, uniteditor, session, actions, gitchanges, gitchangespanel,
            gitchangescmds, gitchangesworker, gitdiff, proctree, quickopen, fileio]

proc runGit(dir: string, args: openArray[string]): string {.discardable.} =
  let r = runChildCapture("git", args, dir, timeoutMs = 10_000)
  doAssert r.ok and r.exitCode == 0,
    "git failed (" & $r.exitCode & "): " & args.join(" ") & "\n" & r.output
  r.output

proc initTestRepo(dir: string) =
  createDir(dir)
  runGit(dir, ["init"])
  runGit(dir, ["config", "user.name", "NimRAD Test"])
  runGit(dir, ["config", "user.email", "test@example.com"])
  # Ensure consistent behavior regardless of user's global git config
  runGit(dir, ["config", "commit.gpgsign", "false"])

proc findEntry(entries: seq[GitChangeEntry], path: string): tuple[found: bool, entry: GitChangeEntry] =
  for e in entries:
    if e.repoPath == path or e.displayPath == path:
      return (true, e)
  (false, GitChangeEntry())

proc menuHasCaption(menu: MenuItem, needle: string): bool =
  let lowNeedle = needle.toLowerAscii
  for i in 0 ..< menu.count:
    if lowNeedle in menu[i].caption.replace("&", "").toLowerAscii:
      return true
  false

proc waitGit(ide: IdeForm, seconds = 60.0) =
  ## Pumps the UI loop until every asynchronous Git Changes request of `ide`
  ## has delivered its reply.
  let t0 = epochTime()
  Application.processMessages(1)
  while not ide.gitChangesIdle():
    doAssert epochTime() - t0 < seconds, "Git Changes worker did not become idle"
    Application.processMessages(5)
  Application.processMessages(1)

# ------------------------------------------------------------------ pure tests

suite "gitchanges porcelain-z parser":
  test "parses staged, unstaged, simultaneous, renames, conflicts, and unusual names":
    let raw =
      "MM both.nim\0" &
      "A  added.nim\0" &
      " D deleted_wt.nim\0" &
      "D  deleted_idx.nim\0" &
      "R  new name/café \"q\".nim\0old name/orig.nim\0" &
      "RM renamed_and_edited.nim\0was_old.nim\0" &
      "C  copied.nim\0src.nim\0" &
      "?? untracked dir/with spaces.nim\0" &
      "UU conflict_uu.nim\0" &
      "AA conflict_aa.nim\0" &
      "DD conflict_dd.nim\0" &
      "!! ignored.log\0" &
      " M -leading-dash.nim\0"

    let parsed = parsePorcelainV1Z(raw, "/tmp/fake-repo")

    # Staged: both.nim, added.nim, deleted_idx.nim, new name/café "q".nim, renamed_and_edited.nim, copied.nim
    check parsed.staged.len == 6
    check findEntry(parsed.staged, "both.nim").found
    check findEntry(parsed.staged, "both.nim").entry.kind == gckModified
    check findEntry(parsed.staged, "added.nim").entry.kind == gckAdded
    check findEntry(parsed.staged, "deleted_idx.nim").entry.kind == gckDeleted

    let ren = findEntry(parsed.staged, "new name/café \"q\".nim")
    check ren.found
    check ren.entry.kind == gckRenamed
    check ren.entry.origPath == "old name/orig.nim"
    check ren.entry.displayPath == "old name/orig.nim -> new name/café \"q\".nim"

    let rmStaged = findEntry(parsed.staged, "renamed_and_edited.nim")
    check rmStaged.found
    check rmStaged.entry.kind == gckRenamed
    check rmStaged.entry.origPath == "was_old.nim"

    let cp = findEntry(parsed.staged, "copied.nim")
    check cp.found
    check cp.entry.kind == gckCopied
    check cp.entry.origPath == "src.nim"

    # Unstaged: both.nim, deleted_wt.nim, renamed_and_edited.nim, untracked, 3 conflicts, -leading-dash.nim
    check parsed.unstaged.len == 8
    check findEntry(parsed.unstaged, "both.nim").found
    check findEntry(parsed.unstaged, "deleted_wt.nim").entry.kind == gckDeleted
    check findEntry(parsed.unstaged, "renamed_and_edited.nim").entry.kind == gckModified
    check findEntry(parsed.unstaged, "untracked dir/with spaces.nim").entry.kind == gckUntracked
    check findEntry(parsed.unstaged, "conflict_uu.nim").entry.kind == gckConflict
    check findEntry(parsed.unstaged, "conflict_uu.nim").entry.statusCode == "UU"
    check findEntry(parsed.unstaged, "conflict_aa.nim").entry.statusCode == "AA"
    check findEntry(parsed.unstaged, "conflict_dd.nim").entry.statusCode == "DD"
    check findEntry(parsed.unstaged, "-leading-dash.nim").found
    check not findEntry(parsed.unstaged, "ignored.log").found
    check not findEntry(parsed.staged, "ignored.log").found

# -------------------------------------------------------------- real git tests

suite "gitchanges real git repository model":
  let root = canonicalPath(createTempDir("nimrad-tgitchanges-", ""))
  defer: removeDir(root)

  test "missing git binary and non-git directory preserve unsaved buffers":
    let plainDir = root / "plain"
    createDir(plainDir)
    let f = plainDir / "notes.nim"
    writeFile(f, "disk line\n")
    let unsaved = @[UnsavedBuffer(absPath: f, text: "editor line\n")]

    let snapNoGit = buildGitStatusSnapshot(plainDir, unsaved, gitExe = "nimrad-no-such-git-exe")
    check snapNoGit.state == grsNoGit
    check "Git was not found" in snapNoGit.error
    check snapNoGit.staged.len == 0
    check snapNoGit.unstaged.len == 0
    check snapNoGit.unsaved.len == 1
    check snapNoGit.unsaved[0].group == gcgUnsaved
    let diffNoGit = loadChangeDiffSync(snapNoGit, snapNoGit.unsaved[0],
                                       gitExe = "nimrad-no-such-git-exe")
    check diffNoGit.ok
    check diffNoGit.leftText == "disk line\n"
    check diffNoGit.rightText == "editor line\n"
    check not stageEntriesSync(snapNoGit, snapNoGit.unsaved,
                               gitExe = "nimrad-no-such-git-exe").ok
    check not unstageEntriesSync(snapNoGit, snapNoGit.staged,
                                 gitExe = "nimrad-no-such-git-exe").ok

    if gitAvailable():
      let snapNotRepo = buildGitStatusSnapshot(plainDir, unsaved)
      check snapNotRepo.state == grsNotARepo
      check "outside a Git repository" in snapNotRepo.error
      check snapNotRepo.unsaved.len == 1
      let diffNotRepo = loadChangeDiffSync(snapNotRepo, snapNotRepo.unsaved[0])
      check diffNotRepo.ok
      check diffNotRepo.leftText == "disk line\n"
      check diffNotRepo.rightText == "editor line\n"
      check not stageEntriesSync(snapNotRepo, snapNotRepo.unsaved).ok

  if gitAvailable():
    test "unborn HEAD (initial commit): stage, AM dual-group, diff, guarded unstage via rm --cached":
      let repo = root / "unborn"
      initTestRepo(repo)
      let f = repo / "hello.nim"
      writeFile(f, "v1-initial\n")

      # Untracked on unborn HEAD
      var snap = buildGitStatusSnapshot(repo)
      check snap.state == grsReady
      check not snap.hasHead
      check snap.staged.len == 0
      check snap.unstaged.len == 1
      check snap.unstaged[0].kind == gckUntracked
      let dUntracked = loadChangeDiffSync(snap, snap.unstaged[0])
      check dUntracked.ok
      check dUntracked.leftText == ""
      check dUntracked.rightText == "v1-initial\n"

      # Stage on unborn HEAD
      let stRes = stageEntriesSync(snap, snap.unstaged)
      check stRes.ok
      snap = buildGitStatusSnapshot(repo)
      check not snap.hasHead
      check snap.staged.len == 1
      check snap.staged[0].kind == gckAdded
      check snap.unstaged.len == 0
      let dStaged = loadChangeDiffSync(snap, snap.staged[0])
      check dStaged.ok
      check "Initial Commit" in dStaged.leftCaption
      check dStaged.leftText == ""
      check dStaged.rightText == "v1-initial\n"

      # Modify on disk after staging -> AM (in both Staged and Unstaged)
      writeFile(f, "v2-disk\n")
      snap = buildGitStatusSnapshot(repo)
      check snap.staged.len == 1
      check snap.unstaged.len == 1
      let dStagedAM = loadChangeDiffSync(snap, snap.staged[0])
      check dStagedAM.ok and dStagedAM.leftText == "" and dStagedAM.rightText == "v1-initial\n"
      let dUnstagedAM = loadChangeDiffSync(snap, snap.unstaged[0])
      check dUnstagedAM.ok and dUnstagedAM.leftText == "v1-initial\n" and dUnstagedAM.rightText == "v2-disk\n"

      # Unstage on unborn HEAD must refuse while the staged bytes differ from
      # disk (`git rm --cached` would drop the only copy of the staged text).
      let refused = unstageEntriesSync(snap, snap.staged)
      check not refused.ok
      check fileExists(f)
      check readFile(f) == "v2-disk\n"
      check runGit(repo, ["show", ":hello.nim"]) == "v1-initial\n"
      snap = buildGitStatusSnapshot(repo)
      check snap.staged.len == 1

      # Once disk matches the index again the unstage succeeds and keeps disk.
      writeFile(f, "v1-initial\n")
      snap = buildGitStatusSnapshot(repo)
      let unRes = unstageEntriesSync(snap, snap.staged)
      check unRes.ok
      check fileExists(f)
      check readFile(f) == "v1-initial\n"
      snap = buildGitStatusSnapshot(repo)
      check snap.staged.len == 0
      check snap.unstaged.len == 1
      check snap.unstaged[0].kind == gckUntracked

    test "same file simultaneously in Staged, Unstaged, and Unsaved with 3 distinct diffs":
      let repo = root / "three-way"
      initTestRepo(repo)
      let f = repo / "app.nim"
      writeFile(f, "v1-head\n")
      runGit(repo, ["add", "--", "app.nim"])
      runGit(repo, ["commit", "-m", "initial"])

      # Stage v2
      writeFile(f, "v2-index\n")
      runGit(repo, ["add", "--", "app.nim"])
      # Write v3 to disk
      writeFile(f, "v3-disk\n")
      # Open editor holds v4 unsaved
      let unsaved = @[UnsavedBuffer(absPath: f, text: "v4-editor\n")]

      let snap = buildGitStatusSnapshot(repo, unsaved)
      check snap.state == grsReady
      check snap.hasHead
      check snap.staged.len == 1
      check snap.unstaged.len == 1
      check snap.unsaved.len == 1
      check snap.staged[0].hasUnsaved
      check snap.unstaged[0].hasUnsaved
      check snap.unsaved[0].hasUnsaved

      let dStaged = loadChangeDiffSync(snap, snap.staged[0])
      check dStaged.ok
      check dStaged.leftText == "v1-head\n"
      check dStaged.rightText == "v2-index\n"

      let dUnstaged = loadChangeDiffSync(snap, snap.unstaged[0])
      check dUnstaged.ok
      check dUnstaged.leftText == "v2-index\n"
      check dUnstaged.rightText == "v3-disk\n"

      let dUnsaved = loadChangeDiffSync(snap, snap.unsaved[0])
      check dUnsaved.ok
      check dUnsaved.leftText == "v3-disk\n"
      check dUnsaved.rightText == "v4-editor\n"

      # Staging unstaged copy warns explicitly about unsaved editor edits and stages disk v3
      let uKeys = [gitPathKey(f)].toHashSet
      let stRes = stageEntriesSync(snap, snap.unstaged, unsavedKeys = uKeys)
      check stRes.ok
      check stRes.warning.len > 0
      check "on-disk copy" in stRes.warning
      check "NOT saved" in stRes.warning
      check stRes.unsavedPaths == @["app.nim"]
      check readFile(f) == "v3-disk\n"
      let afterSnap = buildGitStatusSnapshot(repo, unsaved)
      check afterSnap.staged.len == 1
      check afterSnap.unstaged.len == 0
      check afterSnap.unsaved.len == 1
      let dStagedAfter = loadChangeDiffSync(afterSnap, afterSnap.staged[0])
      check dStagedAfter.ok
      check dStagedAfter.leftText == "v1-head\n"
      check dStagedAfter.rightText == "v3-disk\n"

    test "renames and deletions: diff, stage, and unstage cleanly":
      let repo = root / "rename-del"
      initTestRepo(repo)
      let oldFile = repo / "old_mod.nim"
      let delFile = repo / "obsolete.nim"
      writeFile(oldFile, "line1\nline2\nline3\nline4\n")
      writeFile(delFile, "goodbye\n")
      runGit(repo, ["add", "--", "old_mod.nim", "obsolete.nim"])
      runGit(repo, ["commit", "-m", "initial"])

      # Rename old_mod.nim -> new_mod.nim with small edit, and stage
      let newFile = repo / "new_mod.nim"
      moveFile(oldFile, newFile)
      writeFile(newFile, "line1\nline2-staged\nline3\nline4\n")
      runGit(repo, ["add", "--", "old_mod.nim", "new_mod.nim"])
      # Also edit new_mod.nim further on disk (RM)
      writeFile(newFile, "line1\nline2-staged\nline3-disk\nline4\n")
      # Delete obsolete.nim on disk (unstaged D)
      removeFile(delFile)

      var snap = buildGitStatusSnapshot(repo)
      let renStaged = findEntry(snap.staged, "new_mod.nim")
      check renStaged.found
      check renStaged.entry.kind == gckRenamed
      check renStaged.entry.origPath == "old_mod.nim"
      let dRen = loadChangeDiffSync(snap, renStaged.entry)
      check dRen.ok
      check dRen.leftText == "line1\nline2\nline3\nline4\n"
      check dRen.rightText == "line1\nline2-staged\nline3\nline4\n"

      let renUnstaged = findEntry(snap.unstaged, "new_mod.nim")
      check renUnstaged.found
      check renUnstaged.entry.kind == gckModified
      let dRenU = loadChangeDiffSync(snap, renUnstaged.entry)
      check dRenU.ok
      check dRenU.leftText == "line1\nline2-staged\nline3\nline4\n"
      check dRenU.rightText == "line1\nline2-staged\nline3-disk\nline4\n"

      let delUnstaged = findEntry(snap.unstaged, "obsolete.nim")
      check delUnstaged.found
      check delUnstaged.entry.kind == gckDeleted
      let dDelU = loadChangeDiffSync(snap, delUnstaged.entry)
      check dDelU.ok
      check dDelU.leftText == "goodbye\n"
      check dDelU.rightText == ""

      # Stage the deletion
      check stageEntriesSync(snap, [delUnstaged.entry]).ok
      snap = buildGitStatusSnapshot(repo)
      let delStaged = findEntry(snap.staged, "obsolete.nim")
      check delStaged.found
      check delStaged.entry.kind == gckDeleted
      let dDelS = loadChangeDiffSync(snap, delStaged.entry)
      check dDelS.ok
      check dDelS.leftText == "goodbye\n"
      check dDelS.rightText == ""

      # Unstage the rename AND the deletion (must not touch disk!)
      check unstageEntriesSync(snap, snap.staged).ok
      check fileExists(newFile)
      check readFile(newFile) == "line1\nline2-staged\nline3-disk\nline4\n"
      check not fileExists(delFile)
      snap = buildGitStatusSnapshot(repo)
      check snap.staged.len == 0
      check findEntry(snap.unstaged, "old_mod.nim").entry.kind == gckDeleted
      check findEntry(snap.unstaged, "new_mod.nim").entry.kind == gckUntracked
      check findEntry(snap.unstaged, "obsolete.nim").entry.kind == gckDeleted

    test "merge conflict (UU): detected, diffed against conflict markers, and resolved on stage":
      let repo = root / "conflict"
      initTestRepo(repo)
      let f = repo / "shared.nim"
      writeFile(f, "base\n")
      runGit(repo, ["add", "--", "shared.nim"])
      runGit(repo, ["commit", "-m", "base"])

      runGit(repo, ["checkout", "-b", "other"])
      writeFile(f, "theirs\n")
      runGit(repo, ["add", "--", "shared.nim"])
      runGit(repo, ["commit", "-m", "theirs"])

      runGit(repo, ["checkout", "-"])
      writeFile(f, "ours\n")
      runGit(repo, ["add", "--", "shared.nim"])
      runGit(repo, ["commit", "-m", "ours"])

      # Trigger merge conflict (expected non-zero exit)
      let m = runChildCapture("git", ["merge", "other"], repo, timeoutMs = 10_000)
      check m.ok and m.exitCode != 0

      var snap = buildGitStatusSnapshot(repo)
      check snap.state == grsReady
      let c = findEntry(snap.unstaged, "shared.nim")
      check c.found
      check c.entry.kind == gckConflict
      check c.entry.statusCode == "UU"

      let dConf = loadChangeDiffSync(snap, c.entry)
      check dConf.ok
      check "Conflict UU" in dConf.leftCaption
      check dConf.leftText == "ours\n"
      check "<<<<<<<" in dConf.rightText
      check "theirs" in dConf.rightText

      # Resolve on disk and stage
      writeFile(f, "resolved\n")
      check stageEntriesSync(snap, [c.entry]).ok
      snap = buildGitStatusSnapshot(repo)
      check snap.unstaged.len == 0
      check findEntry(snap.staged, "shared.nim").found

    test "unusual filenames (spaces, quotes, Unicode, leading dash, shell metachars) & subdir repo":
      let repo = root / "weird-names"
      initTestRepo(repo)
      let sub = repo / "sub dir"
      createDir(sub)
      let sentinel = repo / "shell_injection_sentinel"

      let f1Rel = "sub dir/café 'single' 日本語.nim"
      let f2Rel = "-leading-dash.nim"
      let f3Rel = "sub dir/a; $(touch shell_injection_sentinel).nim"
      let f4Rel = "glob[1].nim"              # brackets are valid on every platform
      let f5Rel = ":glob[1].nim"             # a leading colon is POSIX-only
      let f1 = repoPathToAbs(repo, f1Rel)
      let f2 = repoPathToAbs(repo, f2Rel)
      let f3 = repoPathToAbs(repo, f3Rel)
      let f4 = repoPathToAbs(repo, f4Rel)
      let f5 = repoPathToAbs(repo, f5Rel)

      writeFile(f1, "u1\n")
      writeFile(f2, "d1\n")
      writeFile(f3, "s1\n")
      writeFile(f4, "g1\n")
      when not defined(windows):
        writeFile(f5, "p1\n")

      # Query from nested subdirectory `sub` (repo root is parent!)
      var snap = buildGitStatusSnapshot(sub)
      check snap.state == grsReady
      check cmpPaths(canonicalPath(snap.repoRoot), canonicalPath(repo)) == 0
      check findEntry(snap.unstaged, f1Rel).found
      check findEntry(snap.unstaged, f2Rel).found
      check findEntry(snap.unstaged, f3Rel).found
      check findEntry(snap.unstaged, f4Rel).found
      when not defined(windows):
        check findEntry(snap.unstaged, f5Rel).found

      # Stage all via safe arg array
      check stageEntriesSync(snap, snap.unstaged).ok
      check not fileExists(sentinel)
      runGit(repo, ["commit", "-m", "weird names"])

      # Edit all, stage, then modify again and diff
      writeFile(f1, "u2-idx\n")
      writeFile(f2, "d2-idx\n")
      writeFile(f3, "s2-idx\n")
      writeFile(f4, "g2-idx\n")
      when not defined(windows):
        writeFile(f5, "p2-idx\n")
      snap = buildGitStatusSnapshot(sub)
      check stageEntriesSync(snap, snap.unstaged).ok
      check not fileExists(sentinel)

      writeFile(f1, "u3-disk\n")
      snap = buildGitStatusSnapshot(sub)
      let st1 = findEntry(snap.staged, f1Rel)
      let un1 = findEntry(snap.unstaged, f1Rel)
      check st1.found and un1.found
      let d1s = loadChangeDiffSync(snap, st1.entry)
      let d1u = loadChangeDiffSync(snap, un1.entry)
      check d1s.ok and d1s.leftText == "u1\n" and d1s.rightText == "u2-idx\n"
      check d1u.ok and d1u.leftText == "u2-idx\n" and d1u.rightText == "u3-disk\n"

      # Unstage all cleanly
      let expectedCount = snap.staged.len
      check unstageEntriesSync(snap, snap.staged).ok
      check not fileExists(sentinel)
      snap = buildGitStatusSnapshot(sub)
      check snap.staged.len == 0
      check snap.unstaged.len == expectedCount

# ------------------------------------------------------- UI integration tests

suite "Git Changes panel & IDE UI integration":
  test "View menu, Command Palette, 3-group diffs, non-saving stage warning, multi-select, and no destructive commands":
    let root = canonicalPath(createTempDir("nimrad-tgitchanges-ui-", ""))
    defer: removeDir(root)

    Application.init()
    let ide = newIdeForm(settingsFile = root / "settings.json", diskCheckDelay = 3600)
    ide.showWindow(1200, 800)
    ide.askSave = proc(name: string): SaveChoice = scDiscard
    defer: ide.close()

    # Default layout keeps Git Changes hidden until opened
    check ide.pnlGitChanges != nil
    check ide.pnlGitChanges.state == dpHidden
    ide.refreshActions()
    check not ide.acts[aViewGitChanges].checked

    # Accessible via View menu
    let viewMenu = ide.menu.items[3]
    check menuHasCaption(viewMenu, "Git Changes")

    # Accessible via Command Palette (`>git changes`)
    var palettePicked = false
    ide.askQuickOpen = proc(initialQuery: string,
                            search: proc(q: string): seq[QuickOpenItem]): tuple[ok: bool, item: QuickOpenItem] =
      let items = search(">git changes")
      for it in items:
        if it.kind == qkAction and it.actId == ord(aViewGitChanges):
          palettePicked = true
          return (true, it)
      (false, QuickOpenItem())
    check ide.openQuickOpen(">")
    check palettePicked
    check ide.pnlGitChanges.state != dpHidden
    ide.refreshActions()
    check ide.acts[aViewGitChanges].checked

    # Verify NO destructive buttons or popup menu entries exist
    let forbidden = ["discard", "checkout", "restore", "hard", "delete", "revert"]
    for b in [ide.gitChanges.refreshButton, ide.gitChanges.stageButton,
              ide.gitChanges.unstageButton, ide.gitChanges.diffButton]:
      let cap = b.caption.toLowerAscii
      for bad in forbidden:
        check bad notin cap
    for i in 0 ..< ide.gitChanges.menu.items.count:
      let cap = ide.gitChanges.menu.items[i].caption.replace("&", "").toLowerAscii
      for bad in forbidden:
        check bad notin cap

    # Create a new project (initially outside Git)
    let projDir = root / "GitApp"
    check ide.newApplication(projDir, "GitApp")
    let ed = ide.openUnit("unit1")
    ed.showCode()
    let u1Path = projDir / "unit1.nim"
    let origCode = ed.code.text

    # Outside Git: Unsaved edits still appear and are diffable, Stage/Unstage disabled
    ed.code.insertAt((0, 0), "# unsaved-outside-git\n")
    ide.refreshGitChanges()
    ide.waitGit()
    check ide.gitChanges.snapshot.state == grsNotARepo
    check "Outside a Git repository" in ide.gitChanges.summaryLabel.caption
    check ide.gitChanges.snapshot.unsaved.len == 1
    check not ide.gitChanges.stageButton.enabled
    check not ide.gitChanges.unstageButton.enabled

    # Restore clean code and initialize real Git repository
    ed.code.text = origCode
    ed.code.modified = false
    if gitAvailable():
      initTestRepo(projDir)
      runGit(projDir, ["add", "--", "."])
      runGit(projDir, ["commit", "-m", "initial project"])

      # Create simultaneous Staged + Unstaged + Unsaved on unit1.nim
      let stagedCode = "# v2-staged\n" & origCode
      writeFile(u1Path, stagedCode)
      runGit(projDir, ["add", "--", "unit1.nim"])
      let diskCode = "# v3-disk\n" & origCode
      writeFile(u1Path, diskCode)
      ed.code.text = "# v4-editor\n" & origCode
      ed.code.modified = true

      # Also add an extra untracked file for multi-select staging
      let extraPath = projDir / "extra helper.nim"
      writeFile(extraPath, "let x = 1\n")

      ide.refreshGitChanges()
      ide.waitGit()
      check ide.gitChanges.snapshot.state == grsReady
      check ide.gitChanges.stagedNode.text.startsWith("Staged (1)")
      check ide.gitChanges.unstagedNode.text.startsWith("Unstaged (2)")
      check ide.gitChanges.unsavedNode.text.startsWith("Unsaved (1)")
      let u1UnstagedNode = ide.gitChanges.nodeFor(gcgUnstaged, "unit1.nim")
      check u1UnstagedNode != nil
      check "unsaved edits in editor" in u1UnstagedNode.text

      # Intercept real DiffView modal for all 3 groups
      let oldLoop = modalLoopProc
      defer: modalLoopProc = oldLoop
      var opened = 0
      var gotLeftCap, gotRightCap, gotLeft, gotRight: string
      modalLoopProc = proc(f: Form) =
        f.syncMetrics()
        discard f.paintIfDirty()
        doAssert f.activeControl of DiffView
        let view = DiffView(f.activeControl)
        inc opened
        gotLeftCap = view.leftCaption
        gotRightCap = view.rightCaption
        gotLeft = view.comparison.left.join("\n")
        gotRight = view.comparison.right.join("\n")
        doAssert view.changeCount > 0
        Application.dispatch(PlatformEvent(kind: ekKeyDown, windowId: f.win.id, key: keyEscape))
        doAssert f.modalResult == mrCancel

      # 1) Staged diff -> HEAD vs Index
      check ide.gitChanges.selectEntry(gcgStaged, "unit1.nim")
      check ide.gitChanges.diffButton.enabled
      check ide.gitChanges.unstageButton.enabled
      check not ide.gitChanges.stageButton.enabled
      ide.gitChanges.diffButton.click()
      ide.waitGit()
      check opened == 1
      check "Git HEAD" in gotLeftCap and "Index (Staged)" in gotRightCap
      check gotLeft == origCode and gotRight == stagedCode

      # 2) Unstaged diff -> Index vs Disk
      check ide.gitChanges.selectEntry(gcgUnstaged, "unit1.nim")
      check ide.gitChanges.stageButton.enabled
      check not ide.gitChanges.unstageButton.enabled
      ide.gitChanges.diffButton.click()
      ide.waitGit()
      check opened == 2
      check "Index" in gotLeftCap and "Working Tree (Disk)" in gotRightCap
      check gotLeft == stagedCode and gotRight == diskCode

      # 3) Unsaved diff -> Disk vs Editor
      check ide.gitChanges.selectEntry(gcgUnsaved, "unit1.nim")
      check ide.gitChanges.diffButton.enabled
      check not ide.gitChanges.stageButton.enabled
      check not ide.gitChanges.unstageButton.enabled
      ide.gitChanges.diffButton.click()
      ide.waitGit()
      check opened == 3
      check "Saved (Disk)" in gotLeftCap and "Editor (Unsaved)" in gotRightCap
      check gotLeft == diskCode and gotRight == ed.code.text

      # Staging Unsaved-only entry via command refuses and never saves
      let refused = ide.stageGitChanges(ide.gitChanges.selectedEntries())
      ide.waitGit()
      check not refused.ok
      check "on-disk copy" in refused.message
      check ed.modified and readFile(u1Path) == diskCode

      # Multi-select Stage Selected on BOTH unstaged entries (unit1.nim + extra helper.nim)
      check ide.gitChanges.selectEntries([
        (gcgUnstaged, "unit1.nim"),
        (gcgUnstaged, "extra helper.nim")
      ]) == 2
      check ide.gitChanges.stageButton.enabled
      ide.gitChanges.stageButton.click()
      ide.waitGit()

      # CRITICAL: Editor was NEVER silently saved, disk untouched, index got disk copy, warning shown!
      check ed.modified
      check ed.code.text == "# v4-editor\n" & origCode
      check readFile(u1Path) == diskCode
      check ide.gitChanges.noticeBar.visible
      check ide.gitChanges.noticeIsWarning
      check "on-disk copy" in ide.gitChanges.noticeLabel.caption
      check "NOT saved" in ide.gitChanges.noticeLabel.caption
      # The folder watcher may report the earlier disk writes right after the
      # stage reply under load and say "changed on disk" over it; the warning
      # banner above is the stable proof, the status bar shows one of the two.
      let statusText = ide.status.panels[ord spMessage].text
      check "on-disk copy" in statusText or "changed on disk (unsaved edits kept)" in statusText
      check ide.gitChanges.snapshot.staged.len == 2
      check ide.gitChanges.snapshot.unstaged.len == 0
      check ide.gitChanges.snapshot.unsaved.len == 1

      # Confirm staged diff now reflects HEAD (origCode) vs Index (diskCode, NOT editor!)
      check ide.gitChanges.selectEntry(gcgStaged, "unit1.nim")
      ide.gitChanges.diffButton.click()
      ide.waitGit()
      check opened == 4
      check gotLeft == origCode and gotRight == diskCode

      # Multi-select Unstage Selected on both staged entries
      check ide.gitChanges.selectEntries([
        (gcgStaged, "unit1.nim"),
        (gcgStaged, "extra helper.nim")
      ]) == 2
      check ide.gitChanges.unstageButton.enabled
      ide.gitChanges.unstageButton.click()
      ide.waitGit()
      check ide.gitChanges.snapshot.staged.len == 0
      check ide.gitChanges.snapshot.unstaged.len == 2
      check ide.gitChanges.snapshot.unsaved.len == 1
      check ed.modified and readFile(u1Path) == diskCode

      # Dirty form file (.nif) appears in Unsaved and opens Disk vs Editor diff
      check ed.viewFormAsText()
      let formPath = projDir / "unit1.nif"
      let origForm = readFile(formPath)
      ed.formText.insertAt((0, 0), "# unsaved-form\n")
      ide.refreshGitChanges()
      ide.waitGit()
      let fEntry = findEntry(ide.gitChanges.snapshot.unsaved, "unit1.nif")
      check fEntry.found
      check fEntry.entry.isForm
      check ide.gitChanges.selectEntry(gcgUnsaved, "unit1.nif")
      ide.gitChanges.diffButton.click()
      ide.waitGit()
      check opened == 5
      check gotLeft == origForm.replace("\r\n", "\n")
      check gotRight.startsWith("# unsaved-form\n")
      check readFile(formPath) == origForm

# ------------------------------------------------------------ panel state tests

proc fileEntry(group: GitChangeGroup, kind: GitChangeKind, repoPath: string,
               origPath = "", displayPath = ""): GitChangeEntry =
  GitChangeEntry(group: group, kind: kind, statusCode: "M", repoPath: repoPath,
                 origPath: origPath, absPath: "/repo" / repoPath,
                 displayPath: if displayPath.len > 0: displayPath else: repoPath)

proc readySnapshot(staged, unstaged: seq[GitChangeEntry] = @[],
                   unsaved: seq[GitChangeEntry] = @[]): GitStatusSnapshot =
  GitStatusSnapshot(state: grsReady, repoRoot: "/repo", hasHead: true, branch: "main",
                    staged: staged, unstaged: unstaged, unsaved: unsaved)

suite "Git Changes panel selection and state":
  Application.init()
  let panel = newGitChangesPanel(nil, nil)
  panel.onRefresh = proc() = discard
  panel.onStage = proc(entries: seq[GitChangeEntry]) = discard
  panel.onUnstage = proc(entries: seq[GitChangeEntry]) = discard

  test "a focused but deselected row is not part of the selection":
    panel.setSnapshot(readySnapshot(
      unstaged = @[fileEntry(gcgUnstaged, gckModified, "a.nim")]))
    check panel.selectEntry(gcgUnstaged, "a.nim")
    check panel.selectedEntries().len == 1
    check panel.stageButton.enabled
    panel.tree.clearSelection()           # Ctrl+click deselect keeps the focus
    check panel.tree.selected != nil
    check panel.selectedEntries().len == 0
    panel.syncButtons()
    check not panel.stageButton.enabled
    check not panel.unstageButton.enabled

  test "selection survives a refresh by exact paths, not display text":
    let rename = fileEntry(gcgStaged, gckRenamed, "b", origPath = "a",
                           displayPath = "a -> b")
    let literal = fileEntry(gcgStaged, gckAdded, "a -> b")
    let snap = readySnapshot(staged = @[rename, literal])
    panel.setSnapshot(snap)
    # Select only the real rename a -> b.
    panel.tree.clearSelection()
    var renameNode, literalNode: TreeNode
    for n in panel.stagedNode.children:
      let e = panel.entries[panel.entryIndexOf(n)]
      if e.kind == gckRenamed: renameNode = n else: literalNode = n
    panel.tree.selected = renameNode
    check panel.selectedEntries().len == 1
    check panel.selectedEntries()[0].origPath == "a"
    # Refresh: the rename disappears, the literal file stays. The literal row
    # must not inherit the selection just because its display text matches.
    panel.setSnapshot(readySnapshot(staged = @[literal]))
    check panel.selectedEntries().len == 0
    # Reverse: select the literal file, refresh with both present again.
    panel.setSnapshot(snap)
    for n in panel.stagedNode.children:
      if panel.entries[panel.entryIndexOf(n)].kind == gckAdded: literalNode = n
    panel.tree.selected = literalNode
    panel.setSnapshot(snap)
    let sel = panel.selectedEntries()
    check sel.len == 1
    check sel[0].kind == gckAdded and sel[0].repoPath == "a -> b" and sel[0].origPath == ""
    # A different repository never inherits the selection.
    var other = snap
    other.repoRoot = "/other"
    panel.setSnapshot(other)
    check panel.selectedEntries().len == 0

suite "Git Changes panel scroll position":
  Application.init()
  let form = newForm(nil, 420, 300)
  let panel = newGitChangesPanel(form, nil)
  form.show()

  proc snapOf(first, last: int): GitStatusSnapshot =
    var files: seq[GitChangeEntry]
    for i in first .. last:
      files.add fileEntry(gcgUnstaged, gckModified, "f" & $(100 + i) & ".nim")
    readySnapshot(unstaged = files)

  proc topPath(): string =
    let tree = panel.tree
    let n = tree.nodeAt(pointF(tree.viewport.x + 1, tree.viewport.y + 1))
    let idx = panel.entryIndexOf(n)
    if idx >= 0: panel.entries[idx].repoPath else: ""

  test "a refresh keeps the first visible file and does not jump to the selection":
    panel.setSnapshot(snapOf(10, 80))
    Application.processMessages()
    check panel.selectEntry(gcgUnstaged, "f110.nim")
    let n = panel.nodeFor(gcgUnstaged, "f140.nim")
    panel.tree.scrollBy(0, float64(panel.tree.nodeRect(n).y - panel.tree.viewport.y))
    check topPath() == "f140.nim"
    panel.setSnapshot(snapOf(1, 80))      # rows added above
    check topPath() == "f140.nim"
    check panel.selectedEntries()[0].repoPath == "f110.nim"
    panel.setSnapshot(snapOf(30, 80))     # rows removed above
    check topPath() == "f140.nim"
    panel.setSnapshot(snapOf(45, 80))     # the row itself is gone
    check topPath() == "f145.nim"

suite "Git Changes automatic refresh keeps warnings":
  test "an automatic refresh keeps a warning banner; the Refresh command clears it":
    let root = canonicalPath(createTempDir("nimrad-tgitchanges-warn-", ""))
    defer: removeDir(root)
    Application.init()
    let ide = newIdeForm(settingsFile = root / "settings.json", diskCheckDelay = 3600)
    ide.showWindow(1200, 800)
    defer: ide.close()
    ide.gitChanges.setNotice("Staged the on-disk copy of a.nim", isWarning = true)
    ide.refreshGitChanges()                       # idle / panel-show refresh
    ide.waitGit()
    check ide.gitChanges.noticeBar.visible
    check ide.gitChanges.noticeIsWarning
    check "on-disk copy" in ide.gitChanges.noticeLabel.caption
    # A plain informational banner is replaced by an automatic refresh.
    ide.gitChanges.setNotice("Staged 1 path from disk", isWarning = false)
    ide.refreshGitChanges()
    ide.waitGit()
    check not ide.gitChanges.noticeBar.visible
    # The Refresh button (manual) clears a warning.
    ide.gitChanges.setNotice("Cannot load Git diff", isWarning = true)
    ide.gitChanges.refreshButton.click()
    ide.waitGit()
    check not ide.gitChanges.noticeBar.visible

suite "Git Changes branch label":
  test "the branch label is cleared when the snapshot has no branch":
    let root = canonicalPath(createTempDir("nimrad-tgitchanges-branch-", ""))
    defer: removeDir(root)
    Application.init()
    let ide = newIdeForm(settingsFile = root / "settings.json", diskCheckDelay = 3600)
    ide.showWindow(1200, 800)
    defer: ide.close()
    ide.gitBranch = "stale-branch"
    ide.setPart(spGit, "git: stale-branch")
    ide.refreshGitChanges()                       # no project: not a repository
    ide.waitGit()
    check ide.gitChanges.snapshot.state == grsNotARepo
    check ide.gitBranch == ""
    check ide.status.panels[ord spGit].text == ""
    if gitAvailable():
      let projDir = root / "BranchApp"
      check ide.newApplication(projDir, "BranchApp")
      initTestRepo(projDir)
      runGit(projDir, ["add", "--", "."])
      runGit(projDir, ["commit", "-m", "initial"])
      ide.refreshGitChanges()
      ide.waitGit()
      check ide.gitChanges.snapshot.state == grsReady
      check ide.gitBranch.len > 0
      check ide.status.panels[ord spGit].text == "git: " & ide.gitBranch
      # The repository disappears: the label must not keep the old branch.
      removeDir(projDir / ".git")
      ide.refreshGitChanges()
      ide.waitGit()
      check ide.gitChanges.snapshot.state == grsNotARepo
      check ide.gitBranch == ""
      check ide.status.panels[ord spGit].text == ""

suite "Git Changes code and form dirtiness":
  test "code and form unsaved rows follow their own dirtiness":
    let root = canonicalPath(createTempDir("nimrad-tgitchanges-dirty-", ""))
    defer: removeDir(root)
    Application.init()
    let ide = newIdeForm(settingsFile = root / "settings.json", diskCheckDelay = 3600)
    ide.showWindow(1200, 800)
    ide.askSave = proc(name: string): SaveChoice = scDiscard
    defer: ide.close()
    let projDir = root / "DirtApp"
    check ide.newApplication(projDir, "DirtApp")
    let ed = ide.openUnit("unit1")
    ed.showCode()
    # Code becomes unsaved first ...
    ed.code.insertAt((0, 0), "# unsaved-code\n")
    ide.refreshGitChanges()
    ide.waitGit()
    check ide.gitChanges.snapshot.unsaved.len == 1
    check not ide.gitChanges.snapshot.unsaved[0].isForm
    # ... then the form turns unsaved too: the panel must hear about it even
    # though the editor as a whole was already modified.
    check ed.viewFormAsText()
    ide.gitChangesDirty = false
    ed.formText.insertAt((0, 0), "# unsaved-form\n")
    check ide.gitChangesDirty
    ide.refreshGitChanges()
    ide.waitGit()
    check ide.gitChanges.snapshot.unsaved.len == 2
    check findEntry(ide.gitChanges.snapshot.unsaved, "unit1.nim").found
    check findEntry(ide.gitChanges.snapshot.unsaved, "unit1.nif").entry.isForm
    # The code is reverted while the form stays unsaved: only the form remains.
    ide.gitChangesDirty = false
    check ed.code.undo()
    check not ed.code.modified
    check ide.gitChangesDirty
    ide.refreshGitChanges()
    ide.waitGit()
    check ide.gitChanges.snapshot.unsaved.len == 1
    check ide.gitChanges.snapshot.unsaved[0].isForm

suite "Git Changes index watching in a parent repository":
  test "an index change of the discovered repository root refreshes the panel":
    if gitAvailable():
      let root = canonicalPath(createTempDir("nimrad-tgitchanges-parent-", ""))
      defer: removeDir(root)
      Application.init()
      let ide = newIdeForm(settingsFile = root / "settings.json", diskCheckDelay = 3600)
      ide.showWindow(1200, 800)
      defer: ide.close()
      # The project lives in a sub folder of a larger repository, so the
      # project folder watcher never sees `<repo>/.git/index`.
      let outer = root / "outer"
      initTestRepo(outer)
      writeFile(outer / "README.md", "outer\n")
      runGit(outer, ["add", "--", "README.md"])
      runGit(outer, ["commit", "-m", "initial"])
      check ide.newApplication(outer / "App", "App")
      ide.pnlGitChanges.show()
      ide.refreshGitChanges()
      ide.waitGit()
      check ide.gitChanges.snapshot.state == grsReady
      check ide.gitIndexPath == outer / ".git" / "index"
      # Settle: nothing else is out of date.
      ide.gitChangesDirty = false
      check not ide.pollGitIndex(force = true)
      check ide.gitChanges.snapshot.staged.len == 0
      # Another tool changes the index of the parent repository.
      runGit(outer, ["add", "--", "App"])
      check ide.pollGitIndex(force = true)
      check ide.gitChangesDirty
      check not ide.pollGitIndex(force = true)       # reported once
      ide.flushOutline()                              # the idle hook refreshes
      ide.waitGit()
      check not ide.gitChangesDirty
      check ide.gitChanges.snapshot.staged.len > 0
      # ... and again, driven only by the idle hook.
      runGit(outer, ["reset", "-q"])
      ide.gitIndexPolledAt = 0
      ide.flushOutline()
      ide.waitGit()
      check ide.gitChanges.snapshot.staged.len == 0
      check ide.gitChanges.snapshot.unstaged.len > 0

suite "Git Changes closing a project drops queued index changes":
  test "a Stage queued behind a slow status never reaches the closed project's repository":
    when defined(posix):
      if gitAvailable():
        let root = canonicalPath(createTempDir("nimrad-tgitchanges-close-", ""))
        defer: removeDir(root)
        Application.init()
        let ide = newIdeForm(settingsFile = root / "settings.json", diskCheckDelay = 3600)
        ide.showWindow(1200, 800)
        defer: ide.close()
        let projDir = root / "CloseApp"
        check ide.newApplication(projDir, "CloseApp")
        initTestRepo(projDir)
        writeFile(projDir / "tracked.txt", "one\n")
        runGit(projDir, ["add", "--", "tracked.txt"])
        runGit(projDir, ["commit", "-m", "initial"])
        writeFile(projDir / "tracked.txt", "two\n")
        ide.refreshGitChanges()
        ide.waitGit()
        let entry = findEntry(ide.gitChanges.snapshot.unstaged, "tracked.txt")
        check entry.found
        # Every Git command of the slow wrapper takes 0.3 s.
        let slow = root / "slowgit"
        writeFile(slow, "#!/bin/sh\nsleep 0.3\nexec git \"$@\"\n")
        setFilePermissions(slow, {fpUserRead, fpUserWrite, fpUserExec})
        ide.gitChangesExe = slow
        ide.refreshGitChanges(manual = true)            # keeps the worker busy
        check ide.stageGitChanges([entry.entry]).ok     # queued behind the status
        ide.clearGitState()                             # the project is closed
        check waitGitChangesIdle(30_000)
        Application.processMessages(20)
        check runGit(projDir, ["diff", "--cached", "--name-only"]).strip().len == 0

suite "Git Changes index changes revalidate the repository":
  test "a nested repository that lost its .git is not replaced by the parent repository":
    if gitAvailable():
      let root = canonicalPath(createTempDir("nimrad-tgitchanges-nested-", ""))
      defer: removeDir(root)
      let outer = root / "outer"
      initTestRepo(outer)
      writeFile(outer / "o.txt", "o\n")
      runGit(outer, ["add", "--", "o.txt"])
      runGit(outer, ["commit", "-m", "initial"])
      let inner = outer / "inner"
      initTestRepo(inner)
      writeFile(inner / "c.txt", "c\n")
      runGit(inner, ["add", "--", "c.txt"])
      runGit(inner, ["commit", "-m", "initial"])
      writeFile(inner / "a.txt", "a\n")
      writeFile(inner / "b.txt", "b\n")
      runGit(inner, ["add", "--", "b.txt"])
      let snap = buildGitStatusSnapshot(inner)
      check snap.state == grsReady
      check cmpPaths(canonicalPath(snap.repoRoot), canonicalPath(inner)) == 0
      let ea = findEntry(snap.unstaged, "a.txt")
      let eb = findEntry(snap.staged, "b.txt")
      check ea.found and eb.found
      # The nested repository is gone before the queued change runs.
      removeDir(inner / ".git")
      let r = stageEntriesSync(snap, [ea.entry])
      check not r.ok
      check "repository" in r.message.toLowerAscii
      check runGit(outer, ["diff", "--cached", "--name-only"]).strip().len == 0
      # The same for Unstage, with the file already staged in the parent.
      runGit(outer, ["add", "--", "inner/b.txt"])
      let u = unstageEntriesSync(snap, [eb.entry])
      check not u.ok
      check "repository" in u.message.toLowerAscii
      check "inner/b.txt" in runGit(outer, ["diff", "--cached", "--name-only"])
      # A repository that is still itself keeps working.
      let good = root / "good"
      initTestRepo(good)
      writeFile(good / "g.txt", "g\n")
      let gsnap = buildGitStatusSnapshot(good)
      check stageEntriesSync(gsnap, gsnap.unstaged).ok

suite "Git Changes cancellation":
  test "a cancelled stage or unstage never starts and changes nothing":
    if gitAvailable():
      let root = canonicalPath(createTempDir("nimrad-tgitchanges-cancel-", ""))
      defer: removeDir(root)
      let repo = root / "repo"
      initTestRepo(repo)
      writeFile(repo / "a.txt", "a\n")
      let snap = buildGitStatusSnapshot(repo)
      check snap.state == grsReady
      var flag: Atomic[bool]
      flag.store(true)
      let r = stageEntriesSync(snap, snap.unstaged, cancel = addr flag)
      check not r.ok
      check runGit(repo, ["diff", "--cached", "--name-only"]).strip().len == 0
      # Read-only queries stop too, with an error instead of a half result.
      let cancelled = buildGitStatusSnapshot(repo, cancel = addr flag)
      check cancelled.state != grsReady
      flag.store(false)
      check stageEntriesSync(snap, snap.unstaged, cancel = addr flag).ok

suite "Git Changes index stamp of the first discovery":
  test "an external git add while the first status runs is noticed afterwards":
    when defined(posix):
      if gitAvailable():
        let root = canonicalPath(createTempDir("nimrad-tgitchanges-stamp-", ""))
        defer: removeDir(root)
        Application.init()
        let ide = newIdeForm(settingsFile = root / "settings.json", diskCheckDelay = 3600)
        ide.showWindow(1200, 800)
        defer: ide.close()
        let outer = root / "outer"
        initTestRepo(outer)
        writeFile(outer / "README.md", "outer\n")
        runGit(outer, ["add", "--", "README.md"])
        runGit(outer, ["commit", "-m", "initial"])
        check ide.newApplication(outer / "App", "App")
        # Right after the status command finished, another tool stages the
        # project into the parent repository (before the UI hears the reply).
        let hook = root / "addgit"
        writeFile(hook, "#!/bin/sh\ngit \"$@\"\nrc=$?\n" &
          "case \" $* \" in *\" status \"*) git -C '" & outer & "' add -- App;; esac\nexit $rc\n")
        setFilePermissions(hook, {fpUserRead, fpUserWrite, fpUserExec})
        ide.gitChangesExe = hook
        check ide.gitIndexPath == ""                  # first discovery
        ide.refreshGitChanges()
        ide.waitGit()
        ide.gitChangesExe = ""
        check ide.gitChanges.snapshot.state == grsReady
        check ide.gitChanges.snapshot.staged.len == 0   # status ran before the add
        check ide.gitIndexPath == outer / ".git" / "index"
        check ide.pollGitIndex(force = true)
        check ide.gitChangesDirty

suite "Git Changes dirtiness through real editor transitions":
  test "undo to saved, save and reload update the code and form rows separately":
    let root = canonicalPath(createTempDir("nimrad-tgitchanges-trans-", ""))
    defer: removeDir(root)
    Application.init()
    let ide = newIdeForm(settingsFile = root / "settings.json", diskCheckDelay = 3600)
    ide.showWindow(1200, 800)
    ide.askSave = proc(name: string): SaveChoice = scDiscard
    defer: ide.close()
    check ide.newApplication(root / "TransApp", "TransApp")
    let ed = ide.openUnit("unit1")
    ed.showCode()
    proc unsavedNow(): tuple[code, form: bool, n: int] =
      ide.refreshGitChanges()
      ide.waitGit()
      for e in ide.gitChanges.snapshot.unsaved:
        if e.isForm: result.form = true else: result.code = true
      result.n = ide.gitChanges.snapshot.unsaved.len
    # Both the code and the form text turn unsaved by real edits.
    ed.code.insertAt((0, 0), "# unsaved-code\n")
    check ed.viewFormAsText()
    ed.formText.insertAt((0, 0), "# unsaved-form\n")
    var u = unsavedNow()
    check u.code and u.form and u.n == 2
    # Undo of the form text back to its saved state: only the code stays.
    ide.gitChangesDirty = false
    check ed.formText.undo()
    check ide.gitChangesDirty
    u = unsavedNow()
    check u.code and not u.form and u.n == 1
    # Redo makes the form unsaved again.
    ide.gitChangesDirty = false
    check ed.formText.redo()
    check ide.gitChangesDirty
    u = unsavedNow()
    check u.code and u.form and u.n == 2
    # Undo of the code back to its saved state: only the form stays.
    ide.gitChangesDirty = false
    check ed.code.undo()
    check not ed.code.modified
    check ide.gitChangesDirty
    u = unsavedNow()
    check not u.code and u.form and u.n == 1
    # Saving the editor clears what is left.
    ide.gitChangesDirty = false
    ed.save()
    check ide.gitChangesDirty
    u = unsavedNow()
    check u.n == 0
    # An unsaved code edit followed by a reload from disk drops that row.
    ed.showCode()
    ed.code.insertAt((0, 0), "# reload-me\n")
    u = unsavedNow()
    check u.code and u.n == 1
    ide.gitChangesDirty = false
    check ed.reloadFromDisk(nim = true, nfm = false)
    check ide.gitChangesDirty
    u = unsavedNow()
    check u.n == 0
