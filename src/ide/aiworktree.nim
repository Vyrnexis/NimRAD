## Trial runs of an AI job's edits in a detached Git worktree, so the user's
## project is never touched. Blocking; meant for a worker thread.
##
## Stored under `<base>/ai/worktrees/<projectKey>/<id>/` as `tree` (the
## worktree) and `manifest` (commit, project, then `state path` per line),
## which tells what NimRAD and its commands wrote from what a person did later.

when defined(nimradNoAi):
  {.error: "AI-free builds must not import aiworktree".}

import std/[algorithm, atomics, monotimes, os, sets, strutils, sysrand, times, unicode]
import ./[aihistory, fileio, gitdiff, proctree, sha1hex]

const
  MaxOutput = 16 * 1024
  MaxCopied = 500
  MaxCopiedBytes = 32 * 1024 * 1024    # also the largest file that is hashed
  MaxList = 4 * 1024 * 1024
  MaxArgShown = 200
  GitMs = 120_000

type
  TrialFile* = tuple[path, text: string]   ## Project-relative POSIX path and exact final bytes.
  Trial* = object
    id*: string          ## Folder name of the trial. Empty if nothing was created.
    folder*: string      ## The project folder inside the worktree.
    commit*: string      ## Full SHA the worktree started from.
    copied*: int         ## Uncommitted files copied (or removed) to match the working copy.
    output*: string      ## Combined output of the commands, at most 16 KiB.
    passed*: bool        ## Every command ran and exited 0.
    error*: string       ## Why the trial could not be created or run.

  Pending = tuple[path, data: string, exists, exec: bool]

proc fail(msg: string) {.noreturn.} = raise newException(ValueError, msg)

proc git(args: openArray[string], dir: string, cancel: ptr Atomic[bool] = nil): string =
  ## Stdout of one Git command. Raises `ValueError` or `OSError`.
  # no optional locks: even a read must not rewrite the user's index
  let r = runGit(@["--no-optional-locks"] & @args, dir, GitMs, MaxList, cancel, stdoutOnly = true)
  if r.cancelled: fail "cancelled"
  if not r.ok or r.exitCode != 0: fail "git " & args.join(" ") & " failed"
  if r.output.len >= MaxList: fail "too many files for a trial run"
  result = r.output

proc zList(text: string): seq[string] =
  result = @[]
  for part in text.split('\0'):
    if part.len > 0: result.add part

proc linkedParent(root, rel: string): bool =
  ## Whether a folder between `root` and `rel` is a symbolic link.
  result = false
  var cur = root
  let parts = rel.split('/')
  for i in 0 ..< parts.high:
    cur = cur / parts[i]
    if symlinkExists(cur): return true

proc checkRel(rel: string) =
  # ".git" too: rewriting it would point Git in the tree somewhere else
  if rel.len == 0 or rel.isAbsolute or '\0' in rel or '\n' in rel:
    fail "unsafe file path: " & rel
  for part in rel.split({'/', '\\'}):
    if part in ["", ".", ".."] or cmpIgnoreCase(part, ".git") == 0:
      fail "unsafe file path: " & rel

proc collect(root, commit: string, cancel: ptr Atomic[bool]): seq[Pending] =
  ## What the working copy holds beyond `commit`, read before anything is made.
  result = @[]
  var paths = zList(git(["diff", "--name-only", "--no-renames", "-z", commit], root, cancel))
  paths.add zList(git(["ls-files", "-o", "--exclude-standard", "-z"], root, cancel))
  var total = 0
  for rel in paths.toOrderedSet:
    var item: Pending = (rel, "", false, false)
    let src = root / rel
    if not linkedParent(root, rel):
      if symlinkExists(src): continue
      if fileExists(src):
        let info = getFileInfo(src, followSymlink = false)
        if info.isSpecial: continue
        total += int(min(info.size, MaxCopiedBytes + 1))
        if total <= MaxCopiedBytes:
          item = (rel, readFile(src), true, fpUserExec in info.permissions)
    result.add item
    if result.len > MaxCopied or total > MaxCopiedBytes:
      fail "too many uncommitted files for a trial run; commit or ignore some first"

proc put(tree, rel, data: string) =
  checkRel(rel)
  if linkedParent(tree, rel): fail "a symbolic link is in the way of " & rel
  let dst = tree / rel
  createDir dst.parentDir
  if symlinkExists(dst): removeFile dst
  writeFile(dst, data)

proc mirror(tree: string, items: seq[Pending]) =
  # removals first: a file or link may have become a folder
  for it in items:
    if not it.exists and not linkedParent(tree, it.path):
      let dst = tree / it.path
      if symlinkExists(dst) or fileExists(dst): removeFile dst
  for it in items:
    if it.exists:
      put(tree, it.path, it.data)
      let dst = tree / it.path
      var perms = getFilePermissions(dst)
      if it.exec: perms.incl fpUserExec
      else: perms.excl fpUserExec
      setFilePermissions(dst, perms)

proc state(tree, rel: string): string =
  ## The manifest's word for what is at `rel` now.
  let path = tree / rel
  if linkedParent(tree, rel): result = "-"
  elif symlinkExists(path): result = "l" & sha1Hex(expandSymlink(path))
  elif dirExists(path): result = "d"
  elif not fileExists(path): result = "-"
  else:
    let info = getFileInfo(path)
    if info.isSpecial or info.size > MaxCopiedBytes:
      result = "s" & $info.size & ":" & $info.lastWriteTime.toUnix()
    else: result = sha1Hex(readFile(path))

proc statusPaths(tree: string): seq[string] =
  ## Ignored files as well: a person's notes or keys can be among them.
  result = @[]
  for entry in zList(git(["status", "--porcelain=v1", "-z", "--untracked-files=all",
                          "--ignored=traditional", "--no-renames"], tree)):
    if entry.len > 3: result.add entry[3 .. ^1].strip(leading = false, chars = {'/'})

proc writeManifest(dir, commit, project: string, written: openArray[string]) =
  ## `written` as well as Git's list: an ignored or unchanged file NimRAD
  ## wrote must still be watched.
  let tree = dir / "tree"
  var body = commit & "\n" & project & "\n"
  var paths = statusPaths(tree).toOrderedSet
  for p in written: paths.incl p
  for p in paths:
    if '\n' in p: fail "a file name contains a line break"
    body.add state(tree, p) & " " & p & "\n"
  # the globals it reads are test hooks, set only by single-threaded tests
  {.cast(gcsafe).}: writePrivateFile(dir / "manifest", body)

proc keyDir(base, project: string): string =
  result = absolutePath(base) / "ai" / "worktrees" / projectKey(project)
  if not linkFree(result, 3): raise newException(OSError, "refusing a linked trial store")

proc trialDir(base, project, id: string): string =
  if id.len notin 1 .. 64 or not id.allCharsInSet(Letters + Digits + {'-'}):
    fail "invalid trial id"
  result = keyDir(base, project) / id
  if symlinkExists(result): raise newException(OSError, "refusing the link " & result)

proc newTrialDir(store: string): tuple[id, dir: string] =
  result = ("", "")
  for attempt in 0 ..< 16:
    var raw = default(array[4, byte])
    if not urandom(raw): break
    var id = now().format("yyyyMMdd-HHmmss") & "-"
    for b in raw: id.add toHex(int(b), 2)
    if not existsOrCreateDir(store / id):
      privateDir(store / id)
      return (id, store / id)
  fail "cannot create a trial folder"

proc discardTrial(root, dir: string) =
  ## Only for a tree that holds nothing to review.
  # twice forced: a killed `worktree add` leaves its registration locked
  try: discard git(["worktree", "remove", "-f", "-f", dir / "tree"], root)
  except CatchableError: discard
  try: removeDir dir
  except OSError: discard

proc retarget(arg, src, dst: string): string =
  result = ""
  var i = 0
  while i < arg.len:
    let stop = i + src.len
    if (i == 0 or arg[i - 1] in {':', '='}) and arg.continuesWith(src, i) and
        (stop == arg.len or arg[stop] in {'/', '\\'}):
      result.add dst
      i = stop
    else:
      result.add arg[i]
      inc i

proc clip(text: var string) =
  if text.len > MaxOutput: text.setLen MaxOutput
  var bad = validateUtf8(text)
  while bad >= 0:
    text[bad] = '?'
    bad = validateUtf8(text)

proc runCommands(trial: var Trial, project: string, commands: seq[seq[string]],
                 minutes: int, cancel: ptr Atomic[bool]) =
  let deadline = getMonoTime() + initDuration(minutes = minutes)
  for command in commands:
    if command.len == 0: fail "empty command"
    var argv: seq[string] = @[]
    var line = "$"
    for arg in command:
      argv.add retarget(arg, project, trial.folder)
      line.add " " & (if argv[^1].len > MaxArgShown: argv[^1][0 ..< MaxArgShown] & "..." else: argv[^1])
    trial.output.add line & "\n"
    let left = int(inMilliseconds(deadline - getMonoTime()))
    if left <= 0: fail "timed out"
    let r = runChildCapture(argv[0], argv[1 .. ^1], trial.folder, left,
                            max(0, MaxOutput - trial.output.len), cancel)
    trial.output.add r.output
    if r.cancelled: fail "cancelled"
    if r.timedOut: fail "timed out"
    if not r.ok or r.exitCode != 0: return
    if trial.output.len > 0 and trial.output[^1] != '\n': trial.output.add '\n'
  trial.passed = true

proc runTrial*(base, project: string, files: openArray[TrialFile], commands: seq[seq[string]],
               minutes: int, cancel: ptr Atomic[bool],
               more: proc(folder: string): seq[seq[string]] {.gcsafe.} = nil): Trial {.gcsafe.} =
  ## `more` adds commands for what the finished tree holds, such as proposed test files.
  ## Never raises for an expected failure: see `error`. A tree whose commands
  ## started is kept (until `removeTrial`), an unfinished one is removed.
  result = Trial()
  var root, dir = ""
  try:
    let canon = canonicalPath(project)
    if '\n' in canon: fail "the project path contains a line break"
    var info: seq[string] = @[]
    try: info = git(["rev-parse", "--show-toplevel", "--show-prefix", "HEAD"], canon, cancel).split('\n')
    except CatchableError:
      fail "A trial run needs Git and a project in a repository with at least one commit."
    if info.len < 3: fail "cannot read the repository"
    root = info[0]
    let prefix = info[1]
    result.commit = info[2]
    let items = collect(root, result.commit, cancel)
    let store = keyDir(base, project)
    privateStore(store, 3)
    let made = newTrialDir(store)
    dir = made.dir
    let tree = dir / "tree"
    # hooks off: checking out must not start the repository's programs
    discard git(["-c", "core.hooksPath=/dev/null", "worktree", "add", "--detach", tree,
                 result.commit], root, cancel)
    mirror(tree, items)
    result.copied = items.len
    var written: seq[string] = @[]
    for it in items: written.add it.path
    for f in files:
      checkRel(f.path)
      put(tree, prefix & f.path, f.text)
      written.add prefix & f.path
    result.folder = if prefix.len == 0: tree else: tree / prefix[0 ..< ^1]
    if linkedParent(tree, prefix & "x"): fail "the project folder is a symbolic link in the commit"
    createDir result.folder
    writeManifest(dir, result.commit, canon, written)
    if cancel != nil and cancel[].load: fail "cancelled"
    result.id = made.id
    try:
      runCommands(result, canon, (if more == nil: commands else: commands & more(result.folder)),
                  minutes, cancel)
    finally:
      # what the commands wrote is not a person's edit
      writeManifest(dir, result.commit, canon, written)
  except CatchableError as e:
    result.error = e.msg
    if result.id.len == 0 and dir.len > 0:
      discardTrial(root, dir)
      result.folder = ""
  clip(result.output)

proc trials*(base, project: string): seq[string] {.gcsafe.} =
  ## Sorted ids of the remaining trials. Raises `OSError` for a linked store
  ## and `ValueError` for a bad `project`.
  result = @[]
  for kind, path in walkDir(keyDir(base, project)):
    if kind == pcDir: result.add path.extractFilename
  result.sort()

proc trialChanges*(base, project, id: string): seq[string] {.gcsafe.} =
  ## Repo-relative paths that differ from what NimRAD and its commands left.
  ## Raises `ValueError` (bad id, Git failure, bad manifest) or `OSError`
  ## when that cannot be determined.
  result = @[]
  let dir = trialDir(base, project, id)
  let tree = dir / "tree"
  if symlinkExists(tree) or not dirExists(tree) or symlinkExists(dir / "manifest"):
    fail "the trial folder is damaged"
  var lines: seq[string] = @[]
  try: lines = readFile(dir / "manifest").split('\n')
  except IOError: fail "the trial has no manifest"
  if lines.len < 2: fail "the trial manifest is damaged"
  var known = initHashSet[string]()
  var changed = initOrderedSet[string]()
  for i in 2 ..< lines.len:
    if lines[i].len == 0: continue
    let cut = lines[i].find(' ')
    if cut < 1: fail "the trial manifest is damaged"
    let path = lines[i][cut + 1 .. ^1]
    known.incl path
    let actual = state(tree, path)
    # nothing is known about the inside of a folder (a nested repository)
    if actual != lines[i][0 ..< cut] or actual == "d": changed.incl path
  for p in statusPaths(tree):
    if p notin known: changed.incl p
  # commits made in the tree would be lost with it
  for p in zList(git(["diff", "--name-only", "--no-renames", "-z", lines[0], "HEAD", "--"], tree)):
    changed.incl p
  # NimRAD stages nothing. A staged version can differ from the file it was made from.
  for p in zList(git(["diff", "--cached", "--name-only", "--no-renames", "-z", lines[0], "--"], tree)):
    changed.incl p
  if changed.len == 0 and git(["rev-parse", "HEAD"], tree).strip() != lines[0]:
    changed.incl "HEAD"
  for p in changed: result.add p

proc removeTrial*(base, project, id: string, force: bool): string {.gcsafe.} =
  ## "" when removed, else the reason. Without `force`, refuses when anything
  ## changed or that cannot be told.
  result = ""
  try:
    let dir = trialDir(base, project, id)
    if not dirExists(dir): return "there is no such trial"
    if not force:
      let changed = trialChanges(base, project, id)
      if changed.len > 0:
        return "the trial has changes of its own: " & changed[0 ..< min(changed.len, 5)].join(", ")
    try:
      var args = @["worktree", "remove", "--force"]
      if force: args.add "--force"
      args.add dir / "tree"
      discard git(args, canonicalPath(project))
    except CatchableError as e:
      if not force: return "Git cannot remove the worktree: " & e.msg
    removeDir dir
  except CatchableError as e:
    result = e.msg
