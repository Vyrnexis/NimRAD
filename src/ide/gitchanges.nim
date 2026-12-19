## Pure Git status, diff-content, and index staging/unstaging model.
##
## * Zero UI / SDL / nimvcl imports; uses `proctree.runChildCapture` with
##   explicit argument arrays (never a shell command string) and
##   `git status --porcelain=v1 -z` for safe parsing of spaces, quotes,
##   Unicode, renames, deletions, and merge conflicts.
## * Distinguishes three groups: Staged (HEAD vs Index), Unstaged (Index vs
##   Disk), and Unsaved (Disk vs Open Editor). A single file may appear in
##   multiple groups simultaneously.
## * Non-destructive by design: supports only read queries, `git add --`,
##   `git reset -q HEAD --`, and `git rm --cached -q --` (unborn HEAD).
##   Never saves editors, and never runs checkout/restore/reset --hard/discard.

import std/[os, strutils, algorithm, sets, atomics, tables]
import nimvcl/controls/linediff   # pure alignment: no SDL / UI state
import ./[proctree, fileio, gitdiff]

type
  GitChangeGroup* = enum
    gcgStaged      ## Index vs HEAD
    gcgUnstaged    ## Working tree disk vs Index
    gcgUnsaved     ## Open dirty editor buffer vs Disk

  GitChangeKind* = enum
    gckModified
    gckAdded
    gckDeleted
    gckRenamed
    gckCopied
    gckTypeChange
    gckUntracked
    gckConflict
    gckUnsaved

  GitChangeEntry* = object
    group*: GitChangeGroup
    kind*: GitChangeKind
    statusCode*: string    ## "M", "A", "D", "R", "C", "T", "?", "UU", "*", etc.
    repoPath*: string      ## Repo-relative POSIX path when inside a Git repo
    origPath*: string      ## Original repo-relative POSIX path for renames/copies
    absPath*: string       ## Absolute OS path on disk
    displayPath*: string   ## Human-readable path shown in the panel
    hasUnsaved*: bool      ## True when an open dirty editor also exists for this path
    isForm*: bool          ## True for unsaved form buffers (.nif/.nfm)
    editorText*: string    ## Live editor text for `gcgUnsaved` entries

  UnsavedBuffer* = object
    absPath*: string
    text*: string
    isForm*: bool

  GitRepoState* = enum
    grsReady       ## Inside a Git repository and status succeeded
    grsNoGit       ## `git` executable not found
    grsNotARepo    ## Directory is outside a Git working tree
    grsError       ## Git command failed or timed out

  GitStatusSnapshot* = object
    state*: GitRepoState
    error*: string
    repoRoot*: string      ## Normalized absolute path to repository root
    indexPath*: string     ## Index file of `repoRoot` ("" when unknown)
    indexStamp*: string    ## `fileStamp(indexPath)` taken BEFORE `git status` ran
    gitDir*: string        ## Absolute git directory Git reported at snapshot time ("" when unknown);
                           ## mutations are pinned to it with `--git-dir`
    branch*: string        ## Current branch, "@shortsha", or unborn branch name
    hasHead*: bool         ## False when HEAD is unborn (before initial commit)
    staged*: seq[GitChangeEntry]
    unstaged*: seq[GitChangeEntry]
    unsaved*: seq[GitChangeEntry]

  GitDiffSides* = object
    ok*: bool
    error*: string
    noChanges*: bool
    title*: string
    leftCaption*: string
    rightCaption*: string
    leftText*: string
    rightText*: string
    fileName*: string
    aligned*: bool         ## `diff` holds the finished alignment (texts then dropped)
    diff*: LineDiff        ## computed by `alignDiffSides`, normally on the worker

  GitOpResult* = object
    ok*: bool
    message*: string
    warning*: string           ## Non-empty when staging files with unsaved editor edits
    unsavedPaths*: seq[string] ## Display paths of staged files that had unsaved editor edits
    affectedPaths*: seq[string]

# ---------------------------------------------------------------- path helpers

proc gitPathKey*(path: string): string =
  ## Canonical comparison key for filesystem paths (handles symlinks and OS case).
  if path.len == 0: return ""
  let c = canonicalPath(path)
  when FileSystemCaseSensitive: c else: c.toLowerAscii

proc repoPathToAbs*(repoRoot, repoPath: string): string =
  ## Converts a Git repo-relative POSIX path to a normalized absolute OS path.
  if repoRoot.len == 0: return repoPath
  when defined(windows):
    normalizedPath(repoRoot / repoPath.replace('/', DirSep))
  else:
    normalizedPath(repoRoot / repoPath)

proc absToRepoPath*(repoRoot, absPath: string): string =
  ## Converts an absolute OS path inside `repoRoot` to a repo-relative POSIX path.
  ## Returns "" when `absPath` lies outside `repoRoot`.
  if repoRoot.len == 0 or absPath.len == 0: return ""
  let cRoot = canonicalPath(repoRoot)
  let cPath = canonicalPath(absPath)
  if cmpPaths(cRoot, cPath) == 0: return ""
  let rel = relPosix(cPath, cRoot)
  if rel.len == 0 or rel == "." or rel == ".." or rel.startsWith("../") or rel.isAbsolute:
    return ""
  rel

proc displayPathFor(baseDir, repoRoot, absPath, repoPath: string): string =
  if repoPath.len > 0: return repoPath
  if baseDir.len > 0:
    let rel = absToRepoPath(baseDir, absPath)
    if rel.len > 0: return rel
  if repoRoot.len > 0:
    let rel = absToRepoPath(repoRoot, absPath)
    if rel.len > 0: return rel
  absPath

# ------------------------------------------------------------- porcelain parser

func isUnmergedStatus*(x, y: char): bool =
  ## True for any unmerged / merge-conflict XY status pair from porcelain v1.
  x == 'U' or y == 'U' or (x == 'A' and y == 'A') or (x == 'D' and y == 'D')

func kindFromStatusChar*(c: char): GitChangeKind =
  case c
  of 'A': gckAdded
  of 'D': gckDeleted
  of 'R': gckRenamed
  of 'C': gckCopied
  of 'T': gckTypeChange
  of '?': gckUntracked
  else: gckModified

func kindLabel*(kind: GitChangeKind): string =
  case kind
  of gckModified: "Modified"
  of gckAdded: "Added"
  of gckDeleted: "Deleted"
  of gckRenamed: "Renamed"
  of gckCopied: "Copied"
  of gckTypeChange: "Type changed"
  of gckUntracked: "Untracked"
  of gckConflict: "Conflict"
  of gckUnsaved: "Unsaved"

proc cmpEntries(a, b: GitChangeEntry): int =
  result = cmpIgnoreCase(a.displayPath, b.displayPath)
  if result == 0:
    result = cmp(a.displayPath, b.displayPath)
  if result == 0:
    result = cmp(a.repoPath, b.repoPath)

proc parsePorcelainV1Z*(output: string, repoRoot = ""):
    tuple[staged, unstaged: seq[GitChangeEntry]] =
  ## Parses NUL-delimited output of `git status --porcelain=v1 -z`.
  ## Handles spaces, quotes, Unicode, renames (`XY new\0orig\0`), deletions,
  ## untracked files, and merge conflicts without any shell escaping.
  var i = 0
  let n = output.len
  while i < n:
    let nul = output.find('\0', i)
    let tokEnd = if nul < 0: n else: nul
    let tok = output[i ..< tokEnd]
    i = if nul < 0: n else: nul + 1
    if tok.len < 4 or tok[2] != ' ':
      continue
    let x = tok[0]
    let y = tok[1]
    let path = tok[3 .. ^1]
    var origPath = ""
    if x in {'R', 'C'} or y in {'R', 'C'}:
      if i < n:
        let nul2 = output.find('\0', i)
        let origEnd = if nul2 < 0: n else: nul2
        origPath = output[i ..< origEnd]
        i = if nul2 < 0: n else: nul2 + 1

    if x == '!' and y == '!':
      continue

    let absPath = repoPathToAbs(repoRoot, path)

    if x == '?' and y == '?':
      result.unstaged.add GitChangeEntry(
        group: gcgUnstaged,
        kind: gckUntracked,
        statusCode: "?",
        repoPath: path,
        absPath: absPath,
        displayPath: path
      )
      continue

    if isUnmergedStatus(x, y):
      result.unstaged.add GitChangeEntry(
        group: gcgUnstaged,
        kind: gckConflict,
        statusCode: $x & $y,
        repoPath: path,
        origPath: origPath,
        absPath: absPath,
        displayPath: path
      )
      continue

    if x in {'M', 'T', 'A', 'D', 'R', 'C'}:
      let orig = if x in {'R', 'C'}: origPath else: ""
      let disp = if orig.len > 0: orig & " -> " & path else: path
      result.staged.add GitChangeEntry(
        group: gcgStaged,
        kind: kindFromStatusChar(x),
        statusCode: $x,
        repoPath: path,
        origPath: orig,
        absPath: absPath,
        displayPath: disp
      )

    if y in {'M', 'T', 'D', 'A', 'R', 'C'}:
      let orig = if y in {'R', 'C'}: origPath else: ""
      result.unstaged.add GitChangeEntry(
        group: gcgUnstaged,
        kind: kindFromStatusChar(y),
        statusCode: $y,
        repoPath: path,
        origPath: orig,
        absPath: absPath,
        displayPath: path
      )

  result.staged.sort(cmpEntries)
  result.unstaged.sort(cmpEntries)

# ----------------------------------------------------------- status snapshot

proc gitIndexPath*(repoRoot: string): string =
  ## The index file Git actually uses for the working tree at `repoRoot`:
  ## `.git/index`, or `<gitdir>/index` when `.git` is a worktree/submodule file.
  ## "" when it cannot be determined. Pure file-system lookups, no Git process.
  if repoRoot.len == 0: return ""
  let dotGit = repoRoot / ".git"
  if dirExists(dotGit): return dotGit / "index"
  if fileExists(dotGit):
    try:
      let f = open(dotGit)
      defer: f.close()
      var line = ""
      if f.readLine(line) and line.startsWith("gitdir:"):
        var d = line[len("gitdir:") .. ^1].strip()
        if d.len > 0:
          if not d.isAbsolute: d = repoRoot / d
          return normalizedPath(d) / "index"
    except IOError, OSError: discard
  ""

proc mergeUnsaved*(snap: var GitStatusSnapshot, baseDir: string,
                   unsavedBuffers: openArray[UnsavedBuffer]) =
  ## Populates `snap.unsaved` from open dirty editor buffers and cross-marks
  ## `hasUnsaved` on matching staged/unstaged entries. Never reads or writes disk.
  snap.unsaved.setLen(0)
  var unsavedKeys = initHashSet[string]()
  var seen = initHashSet[string]()
  for ub in unsavedBuffers:
    if ub.absPath.len == 0: continue
    let key = gitPathKey(ub.absPath)
    if key in seen: continue
    seen.incl key
    unsavedKeys.incl key
    let rp = absToRepoPath(snap.repoRoot, ub.absPath)
    let disp = displayPathFor(baseDir, snap.repoRoot, ub.absPath, rp)
    snap.unsaved.add GitChangeEntry(
      group: gcgUnsaved,
      kind: gckUnsaved,
      statusCode: "*",
      repoPath: rp,
      absPath: normalizedPath(absolutePath(ub.absPath)),
      displayPath: disp,
      hasUnsaved: true,
      isForm: ub.isForm,
      editorText: ub.text
    )
  snap.unsaved.sort(cmpEntries)

  for e in snap.staged.mitems:
    e.hasUnsaved = gitPathKey(e.absPath) in unsavedKeys
  for e in snap.unstaged.mitems:
    e.hasUnsaved = gitPathKey(e.absPath) in unsavedKeys

proc stopped(cancel: ptr Atomic[bool]): bool {.inline.} =
  cancel != nil and cancel[].load

proc stripLineEnd(s: string): string =
  # Git terminates its answer with LF. A preceding newline may be part of a
  # POSIX directory name, including when another repo has the shorter name.
  if s.endsWith("\n"): s[0 ..< s.high] else: s

proc buildGitStatusSnapshot*(dir: string, unsavedBuffers: openArray[UnsavedBuffer] = @[],
                             timeoutMs = 5000, gitExe = "git",
                             cancel: ptr Atomic[bool] = nil): GitStatusSnapshot =
  ## Queries Git repository status for `dir` and combines it with `unsavedBuffers`.
  ## Never raises and never modifies the working tree or open editors. When
  ## `cancel` (another thread's flag) turns true the running Git child is
  ## killed and the snapshot is an error.
  defer:
    mergeUnsaved(result, dir, unsavedBuffers)

  if findLaunchExe(gitExe).len == 0:
    result.state = grsNoGit
    result.error = "Git was not found on PATH"
    return

  if dir.len == 0 or not dirExists(dir) or not hasGitDir(dir):
    result.state = grsNotARepo
    result.error = "Project is outside a Git repository"
    return

  try:
    let top = runChildCapture(gitExe, ["rev-parse", "--show-toplevel"],
                              dir, timeoutMs = timeoutMs, maxBytes = 16 * 1024,
                              stdoutOnly = true, cancel = cancel)
    if top.timedOut:
      result.state = grsError
      result.error = "Git repository check timed out"
      return
    if not top.ok or top.exitCode != 0:
      result.state = grsNotARepo
      result.error = "Project is outside a Git repository"
      return

    let root = normalizedPath(stripLineEnd(top.output))
    if root.len == 0 or not dirExists(root) or
       not gitPathKey(dir).isRelativeTo(gitPathKey(root)) or
       not (dirExists(root / ".git") or fileExists(root / ".git")):
      result.state = grsNotARepo
      result.error = "Project is outside a Git repository"
      return
    result.repoRoot = root
    let gd = runChildCapture(gitExe, ["rev-parse", "--absolute-git-dir"],
                             root, timeoutMs = timeoutMs, maxBytes = 16 * 1024,
                             stdoutOnly = true, cancel = cancel)
    if gd.ok and gd.exitCode == 0:
      result.gitDir = normalizedPath(stripLineEnd(gd.output))
    # The stamp must predate the status command: an external `git add` that
    # lands while Git runs (or before the reply reaches the UI) then still
    # makes the stamp differ from the index file later on.
    result.indexPath = gitIndexPath(root)
    if result.indexPath.len > 0: result.indexStamp = fileStamp(result.indexPath)

    if stopped(cancel):
      result.state = grsError
      result.error = "Git status cancelled"
      return
    let headCheck = runChildCapture(gitExe, ["rev-parse", "--verify", "--quiet", "HEAD"],
                                    root, timeoutMs = timeoutMs, maxBytes = 4096,
                                    stdoutOnly = true, cancel = cancel)
    if not headCheck.ok or headCheck.exitCode notin [0, 1]:
      result.state = grsError
      result.error = "Cannot determine Git HEAD"
      return
    result.hasHead = headCheck.exitCode == 0

    if result.hasHead:
      let br = runChildCapture(gitExe, ["rev-parse", "--abbrev-ref", "HEAD"],
                               root, timeoutMs = timeoutMs, maxBytes = 4096,
                               stdoutOnly = true, cancel = cancel)
      if br.ok and br.exitCode == 0:
        let b = stripLineEnd(br.output)
        if b == "HEAD":
          let sha = runChildCapture(gitExe, ["rev-parse", "--short", "HEAD"],
                                    root, timeoutMs = timeoutMs, maxBytes = 4096,
                                    stdoutOnly = true, cancel = cancel)
          if sha.ok and sha.exitCode == 0 and stripLineEnd(sha.output).len > 0:
            result.branch = "@" & stripLineEnd(sha.output)
          else:
            result.branch = "HEAD"
        else:
          result.branch = b
    else:
      let sym = runChildCapture(gitExe, ["symbolic-ref", "--short", "HEAD"],
                                root, timeoutMs = timeoutMs, maxBytes = 4096,
                                stdoutOnly = true, cancel = cancel)
      if sym.ok and sym.exitCode == 0 and stripLineEnd(sym.output).len > 0:
        result.branch = stripLineEnd(sym.output)
      else:
        result.branch = "HEAD"

    if stopped(cancel):
      result.state = grsError
      result.error = "Git status cancelled"
      return
    const statusLimit = 4 * 1024 * 1024
    # `--no-optional-locks`: a background status must not rewrite the index
    # (stat refresh) or hold its lock against the user's own `git add`; it also
    # keeps the index stamp above stable across refreshes.
    let st = runChildCapture(gitExe, ["--no-optional-locks", "status", "--porcelain=v1", "-z",
                                      "--untracked-files=all"],
                             root, timeoutMs = timeoutMs, maxBytes = statusLimit + 1,
                             stdoutOnly = true, cancel = cancel)
    if st.timedOut:
      result.state = grsError
      result.error = "Git status timed out"
      return
    if not st.ok or st.exitCode != 0:
      result.state = grsError
      result.error = "Git status failed"
      return

    # A partial last record could be a different valid path, even a folder.
    if st.output.len > statusLimit or (st.output.len > 0 and st.output[^1] != '\0'):
      result.state = grsError
      result.error = "Git status is incomplete or exceeds 4 MiB"
      return
    let parsed = parsePorcelainV1Z(st.output, root)
    result.staged = parsed.staged
    result.unstaged = parsed.unstaged
    result.state = grsReady
  except CatchableError as e:
    result.state = grsError
    result.error = "Git status error: " & e.msg

# --------------------------------------------------------------- diff content

proc readGitBlobSync*(repoRoot, objectSpec: string, timeoutMs = 5000,
                      maxBytes = MaxCompareBytes, gitExe = "git",
                      cancel: ptr Atomic[bool] = nil):
    tuple[ok, found: bool, content, error: string] =
  ## Reads a raw Git blob via `git cat-file blob <objectSpec>` without textconv
  ## or shell expansion. Never strips whitespace or returns a truncated blob.
  if findLaunchExe(gitExe).len == 0:
    return (false, false, "", "Git was not found on PATH")
  if repoRoot.len == 0 or not dirExists(repoRoot):
    return (false, false, "", "Repository folder is unavailable")
  try:
    let r = runChildCapture(gitExe, ["cat-file", "blob", objectSpec],
                            repoRoot, timeoutMs = timeoutMs,
                            maxBytes = maxBytes + 1, stdoutOnly = true, cancel = cancel)
    if r.timedOut:
      return (false, false, "", "Reading Git object timed out")
    if not r.ok:
      return (false, false, "", "Cannot read Git object " & objectSpec)
    if r.exitCode != 0:
      return (true, false, "", "")
    if r.output.len > maxBytes:
      return (false, true, "", "File is too large to compare (16 MiB limit)")
    (true, true, r.output, "")
  except CatchableError as e:
    (false, false, "", "Cannot read Git object: " & e.msg)

proc readDiskForDiff(absPath: string, maxBytes = MaxCompareBytes, gitEntry = false):
    tuple[ok, exists: bool, content, error: string] =
  if absPath.len == 0: return (true, false, "", "")
  try:
    # Git stores a symbolic link's destination string, never its target bytes.
    if gitEntry and symlinkExists(absPath):
      return (true, true, expandSymlink(absPath), "")
    if not fileExists(absPath):
      return (true, false, "", "")
    let info = getFileInfo(absPath)
    if info.isSpecial: return (false, true, "", "Cannot compare a special file")
    if info.size < 0 or info.size > maxBytes:
      return (false, true, "", "File is too large to compare (16 MiB limit)")
    let f = open(absPath)
    defer: f.close()
    var bytes = newString(info.size.int + 1)
    if f.readBuffer(addr bytes[0], bytes.len) != info.size:
      return (false, true, "", "File changed while reading. Refresh Git Changes.")
    bytes.setLen(info.size.int)
    (true, true, move(bytes), "")
  except CatchableError as e:
    (false, true, "", "Cannot read file on disk: " & e.msg)

proc loadChangeDiffSync*(snap: GitStatusSnapshot, entry: GitChangeEntry,
                         timeoutMs = 5000, maxBytes = MaxCompareBytes,
                         gitExe = "git", cancel: ptr Atomic[bool] = nil): GitDiffSides =
  ## Loads the left and right text sides for comparing `entry`:
  ## * `gcgStaged`: HEAD vs Index
  ## * `gcgUnstaged`: Index vs Disk
  ## * `gcgUnsaved`: Disk vs Editor
  let fileName = if entry.repoPath.len > 0: extractFilename(entry.repoPath)
                 elif entry.absPath.len > 0: extractFilename(entry.absPath)
                 else: entry.displayPath
  result.fileName = fileName

  case entry.group
  of gcgStaged:
    if snap.state != grsReady or snap.repoRoot.len == 0:
      result.error = if snap.error.len > 0: snap.error else: "Git repository is unavailable"
      return
    let leftPath = if entry.origPath.len > 0: entry.origPath else: entry.repoPath
    let rightPath = entry.repoPath

    var leftBytes = ""
    var leftLabel = "Git HEAD"
    if not snap.hasHead:
      leftLabel = "Git HEAD (Initial Commit)"
    elif entry.kind == gckAdded:
      leftLabel = "Git HEAD (New File)"
    else:
      let blob = readGitBlobSync(snap.repoRoot, "HEAD:" & leftPath,
                                 timeoutMs = timeoutMs, maxBytes = maxBytes, gitExe = gitExe,
                                 cancel = cancel)
      if not blob.ok:
        result.error = blob.error
        return
      if blob.found:
        leftBytes = blob.content
        if entry.origPath.len > 0:
          leftLabel = "Git HEAD (Renamed from)"
      else:
        leftLabel = "Git HEAD (Missing)"

    var rightBytes = ""
    var rightLabel = "Index (Staged)"
    if entry.kind == gckDeleted:
      rightLabel = "Index (Deleted)"
    else:
      let blob = readGitBlobSync(snap.repoRoot, ":0:" & rightPath,
                                 timeoutMs = timeoutMs, maxBytes = maxBytes, gitExe = gitExe,
                                 cancel = cancel)
      if not blob.ok:
        result.error = blob.error
        return
      if not blob.found:
        result.error = "Cannot read staged index entry for " & rightPath
        return
      rightBytes = blob.content

    result.ok = true
    result.title = "Staged: " & entry.displayPath & " (HEAD vs Index)"
    result.leftCaption = leftLabel & " - " & leftPath
    result.rightCaption = rightLabel & " - " & rightPath
    result.leftText = decodeFileText(leftBytes)
    result.rightText = decodeFileText(rightBytes)
    result.noChanges = result.leftText == result.rightText

  of gcgUnstaged:
    if snap.state != grsReady or snap.repoRoot.len == 0:
      result.error = if snap.error.len > 0: snap.error else: "Git repository is unavailable"
      return

    var leftBytes = ""
    var leftLabel = "Index"
    if entry.kind == gckUntracked:
      leftLabel = "Index (Untracked)"
    elif entry.kind == gckConflict:
      # Unmerged files have no stage 0; prefer Ours (:2:), then Base (:1:), then Theirs (:3:).
      var foundStage = false
      for stage in [(2, "Ours"), (1, "Base"), (3, "Theirs")]:
        let blob = readGitBlobSync(snap.repoRoot, ":" & $stage[0] & ":" & entry.repoPath,
                                   timeoutMs = timeoutMs, maxBytes = maxBytes, gitExe = gitExe,
                                 cancel = cancel)
        if not blob.ok:
          result.error = blob.error
          return
        if blob.found:
          leftBytes = blob.content
          leftLabel = "Index (Conflict " & entry.statusCode & " / " & stage[1] & ")"
          foundStage = true
          break
      if not foundStage:
        leftLabel = "Index (Conflict " & entry.statusCode & ")"
    else:
      let blob = readGitBlobSync(snap.repoRoot, ":0:" & entry.repoPath,
                                 timeoutMs = timeoutMs, maxBytes = maxBytes, gitExe = gitExe,
                                 cancel = cancel)
      if not blob.ok:
        result.error = blob.error
        return
      if blob.found:
        leftBytes = blob.content
      else:
        leftLabel = "Index (Not Staged)"

    let disk = readDiskForDiff(entry.absPath, maxBytes = maxBytes, gitEntry = true)
    if not disk.ok:
      result.error = disk.error
      return
    let rightBytes = if disk.exists: disk.content else: ""
    let rightLabel = if disk.exists: "Working Tree (Disk)" else: "Working Tree (Deleted)"

    result.ok = true
    result.title = "Unstaged: " & entry.displayPath & " (Index vs Disk)"
    result.leftCaption = leftLabel & " - " & entry.repoPath
    result.rightCaption = rightLabel & " - " & entry.repoPath
    result.leftText = decodeFileText(leftBytes)
    result.rightText = decodeFileText(rightBytes)
    result.noChanges = result.leftText == result.rightText

  of gcgUnsaved:
    if entry.editorText.len > maxBytes:
      result.error = "File is too large to compare (16 MiB limit)"
      return
    let disk = readDiskForDiff(entry.absPath, maxBytes = maxBytes)
    if not disk.ok:
      result.error = disk.error
      return
    let leftBytes = if disk.exists: disk.content else: ""
    let leftLabel = if disk.exists: "Saved (Disk)" else: "Saved (Not on Disk)"

    result.ok = true
    result.title = "Unsaved: " & entry.displayPath & " (Disk vs Editor)"
    result.leftCaption = leftLabel & " - " & entry.displayPath
    result.rightCaption = "Editor (Unsaved) - " & entry.displayPath
    result.leftText = decodeFileText(leftBytes)
    result.rightText = decodeFileText(entry.editorText)
    result.noChanges = result.leftText == result.rightText

proc alignDiffSides*(sides: var GitDiffSides) =
  ## Computes the side-by-side alignment of a loaded comparison so the UI thread
  ## only has to show it, and drops the then redundant raw texts. A no-op for
  ## failed or identical comparisons.
  if not sides.ok or sides.noChanges or sides.aligned: return
  sides.diff = lineDiff(sides.leftText, sides.rightText)
  sides.aligned = true
  sides.leftText = ""
  sides.rightText = ""

# ------------------------------------------------------- stage & unstage (safe)

proc dedupPaths(paths: openArray[string]): seq[string] =
  var seen = initHashSet[string]()
  for p in paths:
    if p.len == 0 or p in seen: continue
    seen.incl p
    result.add p

const cancelledMessage = "Cancelled"

proc unsafeSelection(root: string, paths: seq[string], gitExe: string,
                     timeoutMs: int, expectedHead = -1,
                     cancel: ptr Atomic[bool] = nil): string =
  # Even a literal Git pathspec names an entire subtree if a file has
  # become a directory since the last refresh.
  for path in paths:
    if path.isAbsolute or '\0' in path:
      return "Invalid Git path"
    for part in path.split('/'):
      if part in ["", ".", ".."]: return "Invalid Git path"
    let absolute = repoPathToAbs(root, path)
    if dirExists(absolute) and not symlinkExists(absolute):
      if fileExists(absolute / ".git") or dirExists(absolute / ".git"):
        return "Submodules are not supported; use Git directly for a submodule change."
      return "Cannot change a directory as one file. Refresh Git Changes."

  # Git resolves file/directory conflicts by removing entries in the way.
  # Reject those transitions here, including entries absent from the disk.
  var selected, parents: HashSet[string]
  for path in paths:
    selected.incl path
    for i, ch in path:
      if ch == '/': parents.incl path[0 ..< i]
  try:
    let head = runChildCapture(gitExe, ["rev-parse", "--verify", "--quiet", "HEAD"],
                               root, timeoutMs = timeoutMs, maxBytes = 4096,
                               cancel = cancel)
    if not head.ok or head.exitCode notin [0, 1] or
       (expectedHead >= 0 and ord(head.exitCode == 0) != expectedHead):
      return "Git HEAD changed or is unavailable. Refresh Git Changes."
    const limit = 16 * 1024 * 1024
    for fromHead in [false, true]:
      if fromHead and head.exitCode != 0: break
      let args = if fromHead: @["ls-tree", "-rz", "--name-only", "HEAD"]
                 else: @["ls-files", "-z", "--cached"]
      let listing = runChildCapture(gitExe, args, root, timeoutMs = timeoutMs,
                                    maxBytes = limit + 1, stdoutOnly = true, cancel = cancel)
      if not listing.ok or listing.exitCode != 0 or listing.output.len > limit:
        return "Cannot verify the complete Git file list. No changes made."
      for name in listing.output.split('\0'):
        if name in parents:
          return "A parent path is a tracked file. Resolve the path conflict in Git."
        for i, ch in name:
          if ch == '/' and name[0 ..< i] in selected:
            return "This selection includes a tracked folder. Resolve the path conflict in Git."
  except CatchableError as e:
    return "Cannot verify Git paths: " & e.msg

proc verifyRepoRoot(root, gitExe: string, timeoutMs: int,
                    cancel: ptr Atomic[bool] = nil, expectedGitDir = ""): string =
  ## Re-checks, right before an index change, that Git still resolves `root`
  ## itself (and its own git directory) as the repository of that folder. A
  ## nested repository whose `.git` vanished after the last refresh would
  ## otherwise make Git quietly use the parent repository. Returns "" when the
  ## folder is still the expected repository root, else the refusal message.
  ## `expectedGitDir` is the git directory captured with the snapshot; without
  ## one it is derived from `.git` now (callers that hold no snapshot).
  const stale = "The Git repository changed. Refresh Git Changes."
  let expectedGitDir =
    if expectedGitDir.len > 0: expectedGitDir else: gitIndexPath(root).parentDir
  if expectedGitDir.len == 0: return stale
  try:
    let top = runChildCapture(gitExe, ["rev-parse", "--show-toplevel"], root,
                              timeoutMs = timeoutMs, maxBytes = 16 * 1024,
                              stdoutOnly = true, cancel = cancel)
    if not top.ok or top.exitCode != 0: return stale
    if gitPathKey(normalizedPath(stripLineEnd(top.output))) != gitPathKey(root): return stale
    let gitDir = runChildCapture(gitExe, ["rev-parse", "--absolute-git-dir"], root,
                                 timeoutMs = timeoutMs, maxBytes = 16 * 1024,
                                 stdoutOnly = true, cancel = cancel)
    if not gitDir.ok or gitDir.exitCode != 0: return stale
    if gitPathKey(normalizedPath(stripLineEnd(gitDir.output))) != gitPathKey(expectedGitDir):
      return stale
  except CatchableError as e:
    return "Cannot verify the Git repository: " & e.msg

proc pinnedRepoArgs(root, gitDir: string): seq[string] =
  ## Global Git options that bind a mutation to the repository the snapshot
  ## saw, so a `.git` file redirected after the preflight cannot move it.
  let dir = if gitDir.len > 0: gitDir else: gitIndexPath(root).parentDir
  @["--git-dir=" & dir, "--work-tree=" & root]

const MutationTimeoutMs* = 60_000
  ## Index mutations get a generous limit: killing `git` mid-write (notably
  ## `TerminateJobObject` on Windows) can leave a stale `.git/index.lock`.

proc mutationFailure(prefix, detail: string): string =
  if "index.lock" in detail:
    prefix & detail & "\nA stale .git/index.lock may be left by an interrupted Git " &
      "command. If no other Git process is running, delete that file and retry."
  else: prefix & detail

proc stagePathsSync*(repoRoot: string, repoPaths: openArray[string],
                     unsavedKeys: HashSet[string] = initHashSet[string](),
                     timeoutMs = MutationTimeoutMs, gitExe = "git",
                     cancel: ptr Atomic[bool] = nil, gitDir = ""): GitOpResult =
  ## Stages the on-disk copies of `repoPaths` using `git add -- <paths>`.
  ## Never saves open editors; if any path is in `unsavedKeys`, returns an
  ## explicit warning noting that the on-disk copy was staged.
  let paths = dedupPaths(repoPaths)
  if paths.len == 0:
    result.message = "No files selected to stage"
    return
  if findLaunchExe(gitExe).len == 0:
    result.message = "Git was not found on PATH"
    return
  if repoRoot.len == 0 or not dirExists(repoRoot):
    result.message = "Project is outside a Git repository"
    return

  if stopped(cancel):
    result.message = cancelledMessage
    return
  result.message = unsafeSelection(repoRoot, paths, gitExe, timeoutMs, cancel = cancel)
  if result.message.len > 0: return
  var unsavedPaths: seq[string]
  if unsavedKeys.len > 0:
    for p in paths:
      if gitPathKey(repoPathToAbs(repoRoot, p)) in unsavedKeys:
        unsavedPaths.add p

  result.message = verifyRepoRoot(repoRoot, gitExe, timeoutMs, cancel, gitDir)
  if result.message.len > 0: return
  if stopped(cancel):
    result.message = cancelledMessage
    return
  var args = pinnedRepoArgs(repoRoot, gitDir) & @["--literal-pathspecs", "add", "--"]
  args.add paths
  try:
    let r = runChildCapture(gitExe, args, repoRoot, timeoutMs = timeoutMs,
                            maxBytes = 64 * 1024, stdoutOnly = false)
    if r.timedOut:
      result.message = "Staging timed out"
      return
    if not r.ok or r.exitCode != 0:
      let detail = r.output.strip()
      result.message = if detail.len > 0: mutationFailure("Stage failed: ", detail) else: "Stage failed"
      return
  except CatchableError as e:
    result.message = "Stage failed: " & e.msg
    return

  result.ok = true
  result.affectedPaths = paths
  result.unsavedPaths = unsavedPaths
  let noun = if paths.len == 1: " path" else: " paths"
  if unsavedPaths.len > 0:
    result.warning = "Staged the on-disk copy of " & unsavedPaths.join(", ") &
                     " (unsaved editor changes were NOT saved)"
    result.message = "Staged " & $paths.len & noun & " from disk. " & result.warning
  else:
    result.message = "Staged " & $paths.len & noun & " from disk"

proc unstagePathsSync*(repoRoot: string, hasHead: bool, repoPaths: openArray[string],
                       timeoutMs = MutationTimeoutMs, gitExe = "git",
                       cancel: ptr Atomic[bool] = nil, gitDir = ""): GitOpResult =
  ## Unstages `repoPaths` from the index only (never touches working tree files
  ## or open editors). Uses `git reset -q HEAD -- <paths>` when HEAD exists, and
  ## `git rm --cached -q -- <paths>` on an unborn HEAD (initial commit).
  let paths = dedupPaths(repoPaths)
  if paths.len == 0:
    result.message = "No files selected to unstage"
    return
  if findLaunchExe(gitExe).len == 0:
    result.message = "Git was not found on PATH"
    return
  if repoRoot.len == 0 or not dirExists(repoRoot):
    result.message = "Project is outside a Git repository"
    return

  if stopped(cancel):
    result.message = cancelledMessage
    return
  result.message = unsafeSelection(repoRoot, paths, gitExe, timeoutMs, ord(hasHead), cancel)
  if result.message.len > 0: return
  if not hasHead:
    # Git allows rm --cached even if the working file has disappeared.
    # Without HEAD the index may contain the only remaining copy.
    for path in paths:
      let file = repoPathToAbs(repoRoot, path)
      if not fileExists(file) and not symlinkExists(file):
        result.message = "Cannot unstage a missing file before the first commit. Preserve its staged contents first."
        return
  else:
    # `git reset` also succeeds for a staged new file (or the new side of a
    # staged rename/copy) that vanished from disk, dropping the only copy.
    var missing: seq[string]
    for path in paths:
      let file = repoPathToAbs(repoRoot, path)
      if not fileExists(file) and not symlinkExists(file): missing.add path
    if missing.len > 0:
      try:
        let pinned = pinnedRepoArgs(repoRoot, gitDir)
        let r = runChildCapture(gitExe, pinned &
          @["--literal-pathspecs", "ls-tree", "-rz", "HEAD", "--"] & missing,
          repoRoot, timeoutMs = timeoutMs, maxBytes = 1024 * 1024,
          stdoutOnly = true, cancel = cancel)
        let ri = runChildCapture(gitExe, pinned &
          @["--literal-pathspecs", "ls-files", "-s", "-z", "--"] & missing,
          repoRoot, timeoutMs = timeoutMs, maxBytes = 1024 * 1024,
          stdoutOnly = true, cancel = cancel)
        if not r.ok or r.exitCode != 0 or not ri.ok or ri.exitCode != 0:
          result.message = "Cannot verify the complete Git file list. No changes made."
          return
        # path -> "mode sha" for HEAD (`<mode> blob <sha>\t<path>`) and for the
        # index (`<mode> <sha> <stage>\t<path>`; stage != 0 marks a conflict).
        var inHead, inIndex: Table[string, string]
        for rec in r.output.split('\0'):
          let tab = rec.find('\t')
          if tab < 0: continue
          let f = rec[0 ..< tab].splitWhitespace()
          if f.len == 3: inHead[rec[tab + 1 .. ^1]] = f[0] & " " & f[2]
        for rec in ri.output.split('\0'):
          let tab = rec.find('\t')
          if tab < 0: continue
          let f = rec[0 ..< tab].splitWhitespace()
          if f.len != 3: continue
          let p = rec[tab + 1 .. ^1]
          # Several entries (conflict stages) never match HEAD.
          inIndex[p] = if f[2] == "0" and p notin inIndex: f[0] & " " & f[1] else: "conflict"
        for path in missing:
          if path notin inHead:
            result.message = "Cannot unstage a new file that is missing on disk: the index holds its only copy. Preserve its staged contents first."
            return
          # An absent index entry is an ordinary staged deletion. A different
          # entry is staged content that reset would replace with the HEAD blob.
          if path in inIndex and inIndex[path] != inHead[path]:
            result.message = "Cannot unstage a file that is missing on disk while its staged contents differ from HEAD: the index holds the only copy. Preserve its staged contents first."
            return
      except CatchableError as e:
        result.message = "Cannot verify Git paths: " & e.msg
        return
  result.message = verifyRepoRoot(repoRoot, gitExe, timeoutMs, cancel, gitDir)
  if result.message.len > 0: return
  if stopped(cancel):
    result.message = cancelledMessage
    return
  var args = pinnedRepoArgs(repoRoot, gitDir) &
    (if hasHead: @["--literal-pathspecs", "reset", "-q", "HEAD", "--"]
     else: @["--literal-pathspecs", "rm", "--cached", "-q", "--"])
  args.add paths
  try:
    let r = runChildCapture(gitExe, args, repoRoot, timeoutMs = timeoutMs,
                            maxBytes = 64 * 1024, stdoutOnly = false)
    if r.timedOut:
      result.message = "Unstaging timed out"
      return
    if not r.ok or r.exitCode != 0:
      let detail = r.output.strip()
      result.message = if detail.len > 0: mutationFailure("Unstage failed: ", detail) else: "Unstage failed"
      return
  except CatchableError as e:
    result.message = "Unstage failed: " & e.msg
    return

  result.ok = true
  result.affectedPaths = paths
  let noun = if paths.len == 1: " path" else: " paths"
  result.message = "Unstaged " & $paths.len & noun

proc stagePathsForEntries*(entries: openArray[GitChangeEntry]):
    tuple[paths: seq[string], message: string] =
  ## Repo-relative paths a Stage command would touch (both sides of a rename),
  ## or the refusal message when nothing stageable is selected. Pure; no Git.
  var sawUnsavedOnly = false
  for e in entries:
    if e.group == gcgUnstaged and e.repoPath.len > 0:
      if e.kind == gckRenamed and e.origPath.len > 0: result.paths.add e.origPath
      result.paths.add e.repoPath
    elif e.group == gcgUnsaved:
      sawUnsavedOnly = true
  if result.paths.len == 0:
    result.message =
      if sawUnsavedOnly:
        "Save unsaved editor changes before staging; Git staging operates on the on-disk copy"
      else:
        "Select one or more unstaged files to stage"

proc unstagePathsForEntries*(entries: openArray[GitChangeEntry]):
    tuple[paths: seq[string], message: string] =
  ## Repo-relative paths an Unstage command would touch, or the refusal message.
  for e in entries:
    if e.group == gcgStaged:
      if e.kind == gckRenamed and e.origPath.len > 0: result.paths.add e.origPath
      if e.repoPath.len > 0: result.paths.add e.repoPath
  if result.paths.len == 0:
    result.message = "Select one or more staged files to unstage"

proc stageEntriesSync*(snap: GitStatusSnapshot, entries: openArray[GitChangeEntry],
                       unsavedKeys: HashSet[string] = initHashSet[string](),
                       timeoutMs = MutationTimeoutMs, gitExe = "git",
                       cancel: ptr Atomic[bool] = nil): GitOpResult =
  ## Stages selected unstaged entries using their repo-relative paths.
  if snap.state != grsReady:
    result.message = if snap.error.len > 0: snap.error else: "Git repository is unavailable"
    return
  let sel = stagePathsForEntries(entries)
  if sel.paths.len == 0:
    result.message = sel.message
    return
  stagePathsSync(snap.repoRoot, sel.paths, unsavedKeys = unsavedKeys,
                 timeoutMs = timeoutMs, gitExe = gitExe, cancel = cancel,
                 gitDir = snap.gitDir)

proc unstageEntriesSync*(snap: GitStatusSnapshot, entries: openArray[GitChangeEntry],
                         timeoutMs = MutationTimeoutMs, gitExe = "git",
                         cancel: ptr Atomic[bool] = nil): GitOpResult =
  ## Unstages selected staged entries (including both original and destination
  ## paths for staged renames).
  if snap.state != grsReady:
    result.message = if snap.error.len > 0: snap.error else: "Git repository is unavailable"
    return
  let sel = unstagePathsForEntries(entries)
  if sel.paths.len == 0:
    result.message = sel.message
    return
  unstagePathsSync(snap.repoRoot, snap.hasHead, sel.paths,
                   timeoutMs = timeoutMs, gitExe = gitExe, cancel = cancel,
                   gitDir = snap.gitDir)
