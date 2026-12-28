## Local chat operations. Only the worker touches the store. Its owner keeps
## the job alive and never reads the result before joining.
import std/[atomics, os, strutils]
from nimvcl import runOnUi, addShutdownHook
import ./[aicustom, aihistory, aiimage, aipaths, aiworktree, apiprotocol, fileio, ideconfig, sha1hex, testscan]

type
  Conversation* = object
    history*: History
    private*: bool
    summary*, notes*, instructions*, source*: string
  LocalWork* = object
    custom*: Custom
    trust*: seq[FolderTrust]
    base*, project*, command*, arg*, prompt*, answer*, output*, error*: string
    history*: History
    routes*: seq[Route]
    trial*: Trial
    files*: seq[TrialFile]
    build*: seq[string]      ## Compiler and arguments of a trial build. `arg` is its main file.
    picture*: Picture        ## From the file in `arg`, or `pixels`, encoded when it has no `width`.
    pixels*: string
    width*, height*: int
  LocalJob* = ref object
    saving*: bool
    done: proc(w: LocalWork)
    thread: Thread[ptr LocalJobObj]
    data: LocalJobObj
  LocalJobObj = object
    work: LocalWork
    cancelled: Atomic[bool]

func markdown*(h: History): string =
  ## Stable turn numbers double as fork targets.
  result = ""
  for i, turn in h.turns:
    result.add("## " & $(i + 1) & " · You\n\n" & turn.prompt &
      "\n\n### Assistant\n\n" & turn.answer & "\n\n")

func compact*(h: History): string =
  ## Deterministic extract. No model call and no hidden older messages.
  result = ""
  for i in max(0, h.turns.len - 4)..<h.turns.len:
    let turn = h.turns[i]
    for text in [turn.prompt, turn.answer]:
      var n = min(384, text.len)
      while n < text.len and n > 0 and (ord(text[n]) and 192) == 128: dec n
      result.add((if text.len > n: text[0..<n] & "…" else: text) & "\n")

proc local(w: var LocalWork, cancelled: var Atomic[bool]) =
  if not w.base.isAbsolute() or not w.project.isAbsolute():
    raise newException(ValueError, "Open a project with local settings first")
  w.base = canonicalPath(w.base)
  let root = w.base / "ai"
  if symlinkExists(root): raise newException(ValueError, "Unsafe AI folder")
  if cancelled.load(): return
  case w.command
  of "save":
    let prompt = redactContext(w.prompt)
    let answer = redactContext(w.answer)
    if not cancelled.load(): saveTurn(root, w.project, w.history, prompt, answer, addr cancelled)
  of "/history":
    var offset = 0
    var query = w.arg
    if query.startsWith("+"):
      let args = query.splitWhitespace(maxsplit = 1)
      offset = max(0, parseInt(args[0]))
      query = if args.len > 1: args[1] else: ""
    w.output = redactContext(searchHistory(root, w.project, query, addr cancelled, offset))
  of "/resume":
    w.history = loadHistory(root, w.project, w.arg, forDeletion = true)
    if w.history.damaged:
      w.output = "Damaged history. Use /delete to remove this copy or /clear to leave it."
      return
    for turn in w.history.turns.mitems():
      turn.prompt = redactContext(turn.prompt)
      turn.answer = redactContext(turn.answer)
    w.output = w.history.markdown()
  of "/delete":
    deleteHistory(root, w.project, w.history, addr cancelled)
    w.output = "Deleted this NimRAD copy only"
  of "/export":
    let body = redactContext(w.history.markdown())
    let path = privateDirs(w.base, "ai", "exports") / (sha1Hex(body) & ".md")
    if cancelled.load(): return
    if not writeNewPrivateFile(path, body):
      raise newException(ValueError, "Export already exists")
    w.output = path
  of "/remember", "/recall":
    let personal = w.arg == "personal"
    let scope = if personal: "personal" else: projectKey(w.project)
    let dir = root / "memory"
    let path = dir / (scope & ".md")
    if symlinkExists(dir): raise newException(ValueError, "Unsafe memory folder")
    if w.command == "/remember":
      discard privateDirs(w.base, "ai", "memory")
      if cancelled.load(): return
      if not writeNewPrivateFile(path, w.prompt & "\n"):
        raise newException(ValueError, "Memory exists. Edit it at " & path)
      w.output = path
    else:
      w.output = redactContext(readNote(path))

  of "picture":
    let label = w.picture.label
    w.picture = if w.width > 0: packPicture(w.width, w.height, w.pixels)
                elif w.pixels.len > 0: decodePicture(w.pixels) else: readPicture(w.arg)
    w.picture.label = label
    w.pixels = ""
  of "routes": w.routes = loadRoutes(root)
  of "trial":
    # Build first, then run each test file as the Test Explorer does.
    let build = w.build
    let main = w.arg
    let stop = addr cancelled
    w.trial = runTrial(w.base, w.project, w.files, @[build], 10, stop,
      proc(folder: string): seq[seq[string]] =
        result = @[]
        for file in discoverTests(folder, stop).files:
          var command = build
          for arg in command.mitems():
            if arg == main: arg = file.path
            elif arg == "--run:off": arg = "--run:on"
          result.add(command))
  of "/worktrees":
    let args = w.arg.splitWhitespace()
    if args.len > 1 and args[0] == "remove":
      for id in args[1..^1]:
        if cancelled.load(): break
        # Forced only after the user agreed to lose what is inside.
        let failure = removeTrial(w.base, w.project, id, force = w.prompt == "confirmed")
        w.output.add(if failure.len == 0: "Removed worktree " & id & "\n"
                     else: "Kept worktree " & id & ". " & failure & "\n")
    else:
      for id in trials(w.base, w.project):
        w.output.add(id & " · " & w.base / "ai" / "worktrees" / projectKey(w.project) / id / "tree\n")
      w.output.add("/worktrees remove ID deletes one after asking")
  else:
    w.output = w.custom.customize(root, w.project, w.command, w.arg, w.trust, cancelled)

# The UI owns these references until delivery, even after a panel is removed.
# Only shutdown waits on unfinished I/O.
var active: seq[LocalJob]

proc deliver(data: ptr LocalJobObj) =
  for i, job in active:
    if addr(job.data) == data:
      joinThread(job.thread)
      let done = move job.done
      let work = move job.data.work
      active.del(i)
      if done != nil: done(work)
      return

proc worker(data: ptr LocalJobObj) {.thread.} =
  try:
    # Only private writes with no editor guard. File test hooks are thread-local.
    {.cast(gcsafe).}: local(data.work, data.cancelled)
  except ValueError as e: data.work.error = e.msg
  except CatchableError: data.work.error = "Local chat file missing, changed or inaccessible"
  if data.work.command == "save" and data.work.error.len > 0:
    # Retain a recoverable copy without reusing a stale on-disk revision.
    let prompt = redactContext(data.work.prompt)
    let answer = redactContext(data.work.answer)
    if answer.len <= MaxFieldBytes:
      data.work.history.turns.add((prompt, answer))
      data.work.history.unsaved = true
  runOnUi(data, deliver)

proc startLocal*(work: sink LocalWork, done: proc(w: LocalWork)): LocalJob =
  ## Start exactly one operation with no access to UI objects.
  result = LocalJob(done: done, saving: work.command == "save")
  result.data.work = move work
  createThread(result.thread, worker, addr result.data)
  active.add(result)

proc cancelLocal*(job: var LocalJob, close = false) =
  ## Revoke callback ownership immediately, even if the disk is slow.
  if not close or not job.saving: job.data.cancelled.store(true)
  job.done = nil
  job = nil

proc shutdown() =
  for job in active:
    if not job.saving: job.data.cancelled.store(true)
    joinThread(job.thread)
  active.setLen(0)

addShutdownHook(shutdown)
