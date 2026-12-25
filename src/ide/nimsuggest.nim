## On-demand `nimsuggest`: Go to Definition (`def`), Complete Code (`sug`) and
## Parameter Hints (`con`) when the language server (`lspclient`) is not ready.
## `nimsuggest` ships with Nim, so this works without `nimlangserver`.
##
## * Only for an explicit question (the caller decides: `codecmds` asks only
##   when `lspReady()` is false, and never for the automatic popups), never in
##   the background. The first answer takes a few seconds (nimsuggest compiles
##   the project first), later ones a fraction of a second.
## * Lifecycle. At most one `nimsuggest --stdin <options> <project>` process
##   (`proctree.startChildPiped`: `O_CLOEXEC`, its own process group or Job
##   Object), owned by one thread that alone touches it. A second thread only
##   reads its stdout into a channel, so the owner can wait with a timeout on
##   every OS. Questions reach the owner over a channel (`Request`); the owner
##   thread starts with the first question and ends, after stopping the
##   process, when:
##   - no question came for `idleMs` (5 min);
##   - an answer took longer than `answerMs` (`startMs` before the first
##     answer), reported as `ssTimeout`;
##   - the process's resident memory passed `maxMemory` (500 MB) after an
##     answer (the answer is still delivered);
##   - the process exited (`ssError`), or `stopSuggest` was called.
##   The next question simply starts it again: nimsuggest holds no state that
##   we need. A question for another project (or other options, or another
##   executable) restarts it. Stopping says `quit`, then `killTree`s the
##   process tree.
## * Generations. `stopSuggest` bumps a generation counter: queued questions
##   of an older generation are answered `ssStopped`, and asynchronous answers
##   of an older generation are dropped on the UI thread.
## * Two APIs. `askSuggestSync` blocks until the answer (tests, tools).
##   `suggestDefinition`, `suggestCompletion`, `suggestContext` and
##   `suggestUsages` return at once and call `onDone` on the UI thread with the items: the owner hands
##   the reply to the poster that `setSuggestPoster` installed (`codecmds`
##   posts it with nimvcl's `runOnUi`, as `lspclient` does; this module stays
##   free of the GUI), which runs `deliverSuggestReply` on the UI thread; an error or a timeout gives `@[]` (see
##   `lastSuggestMessage`). A newer question of the same kind replaces an
##   older one: the older one's `onDone` is never called. Call them, and
##   `stopSuggest`, from the UI thread.
## * Positions. Lines are 1-based, columns 0-based byte columns, in both
##   directions: nimsuggest's own wire format.
##
## Wire format (nimsuggest 2.2, `--stdin`). Commands are
## `cmd "file"[;"dirty"]:line:col` (quoted because Windows paths contain `:`).
## The process first prints a few banner lines; every answer is zero or more
## tab-separated lines ended by an empty line:
##
##   def <tab> skProc <tab> mod.name <tab> proc (x: int) <tab> /abs/file.nim
##       <tab> 12 <tab> 5 <tab> "doc as a Nim string literal" <tab> 100 [<tab> Prefix]
##
## Only lines with a known section and enough fields count; banner lines and
## stray compiler output are skipped. On Windows nimsuggest writes a `> `
## prompt before reading each command, which lands in front of the next
## answer's first line (an empty answer arrives as `> ` + newline):
## `stripPrompt` drops it.
##
## Unsaved text. With `dirtyText`, the text goes to a file in
## `suggestDirtyDir()` (`<temp>/nimrad-suggest-<pid>/`) that the command names
## after the real file; the owner deletes it after the answer, `stopSuggest`
## removes the folder.
##
## Blank lines. A `sug` on a line with nothing but whitespace, after a
## statement that ends in a dot expression (`echo o.count`), answers with the
## members of `o` instead of what is in scope. Asking after `discard ` at the
## caret gives the scope (`blankStatementAt`): such a question goes to a copy
## of the text with `discard ` inserted. Not after a line ending in `,` `(`
## `[` `{`: inside brackets nimsuggest answers right anyway.
##
## Approach and the measurements behind it follow Nimium's `suggest.nim`
## (MIT).

import std/[os, strutils, locks, atomics, monotimes, times, tables]
import ./[fileio, proctree, toolchain]

when defined(windows):
  import std/winlean
elif not defined(macosx):
  import std/posix

const
  PollMs = 10          ## while waiting for an answer
  IdlePollMs = 50      ## while waiting for a question
  QuitGraceMs = 200    ## how long `quit` may take before the tree is killed
  Placeholder = "discard "

type
  SuggestOptions* = object
    exe*: string                          ## "" = `toolExe("nimsuggest")`
    args*: seq[string]                    ## extra options before the project (`--path:`, `-d:`)
    idleMs*: int = 5 * 60_000             ## stop after this long without a question
    maxMemory*: int64 = 500 * 1024 * 1024 ## stop after an answer past this resident size
    startMs*: int = 30_000                ## longest wait for the first answer
    answerMs*: int = 10_000               ## longest wait for later answers

  SuggestItem* = object
    section*: string     ## "def", "sug", "con", ...
    kind*: string        ## "skProc", "skType", ...
    name*: string        ## qualified: "strutils.split"
    signature*: string   ## nimsuggest's type text: "proc (s: string): seq[string]"
    file*: string        ## absolute, as nimsuggest printed it
    line*: int           ## 1-based
    col*: int            ## 0-based, in bytes
    doc*: string
    quality*: int

  SuggestStatus* = enum ssDone, ssTimeout, ssStopped, ssError

  SuggestResult* = object
    status*: SuggestStatus
    items*: seq[SuggestItem]
    message*: string     ## why, when not `ssDone`

  SuggestProc* = proc(items: seq[SuggestItem])

# --------------------------------------------------------------- parsing (pure)

const Sections = ["def", "sug", "con", "use", "dus", "chk", "highlight", "outline",
                  "known", "mod", "globalUsages", "declaration", "expand", "type"]

const RoutineKinds = ["skProc", "skFunc", "skMethod", "skIterator", "skConverter",
                      "skMacro", "skTemplate"]

proc unquoteDoc*(s: string): string =
  ## nimsuggest writes the doc comment as a Nim string literal ("" when
  ## empty): `\xHH` (what `strutils.escape` writes), `\n`, `\r`, `\t`, `\\`,
  ## `\"` and `\'` are decoded; anything else is kept as it is.
  if s.len < 2 or s[0] != '"' or s[^1] != '"': return s
  var i = 1
  let last = s.len - 1
  while i < last:
    let c = s[i]
    if c != '\\' or i + 1 >= last:
      result.add c
      inc i
      continue
    let e = s[i + 1]
    case e
    of 'n': result.add '\n'
    of 'r': result.add '\r'
    of 't': result.add '\t'
    of '\\', '"', '\'': result.add e
    of 'x':
      if i + 3 < last and s[i + 2] in HexDigits and s[i + 3] in HexDigits:
        result.add chr(fromHex[int](s[i + 2 .. i + 3]))
        i += 4
        continue
      result.add c
      result.add e
    else:
      result.add c
      result.add e
    i += 2

proc stripPrompt*(line: string): string =
  ## One output line without its `\r` and the `> ` prompts in front of it
  ## (Windows): "" means the answer ended.
  result = line.strip(leading = false, chars = {'\r'})
  while result.startsWith(">"):
    result = result[1 .. ^1].strip(trailing = false, chars = {' '})

proc shortName*(name: string): string =
  ## `strutils.split` -> `split`.
  name.rsplit('.', maxsplit = 1)[^1]

proc suggestHeading*(kind, name, signature: string): string =
  ## A declaration-like line for display: `proc split(s: string)`,
  ## `let x: int`, `type Window = object`.
  let short = shortName(name)
  if kind in RoutineKinds:
    let sp = signature.find(' ')
    if sp > 0 and signature.continuesWith("(", sp + 1):
      return signature[0 ..< sp] & " " & short & signature[sp + 1 .. ^1]
    return signature & " " & short
  let word = case kind
    of "skLet": "let"
    of "skVar", "skForVar", "skResult": "var"
    of "skConst": "const"
    of "skType": "type"
    of "skField": "field"
    of "skParam": "param"
    of "skEnumField": "enum"
    of "skModule": "module"
    of "skPackage": "package"
    of "skLabel": "label"
    of "skGenericParam": "generic"
    else: kind.replace("sk", "").toLowerAscii
  if kind in ["skModule", "skPackage"] or signature.len == 0: return word & " " & short
  if kind == "skType": return word & " " & short & " = " & signature
  word & " " & short & ": " & signature

proc heading*(it: SuggestItem): string = suggestHeading(it.kind, it.name, it.signature)

proc parseSuggestLine*(line: string; item: var SuggestItem): bool =
  ## One answer line (a Windows prompt in front is dropped). False for banner
  ## lines and anything else unknown.
  let f = stripPrompt(line).split('\t')
  if f.len < 8 or f[0] notin Sections: return false
  var ln, col, quality: int
  try:
    ln = parseInt(f[5])
    col = parseInt(f[6])
    if f.len > 8 and f[8].len > 0: quality = parseInt(f[8])
  except ValueError:
    return false
  item = SuggestItem(section: f[0], kind: f[1], name: f[2], signature: f[3], file: f[4],
                     line: ln, col: col, doc: unquoteDoc(f[7]), quality: quality)
  true

proc parseSuggestOutput*(output: string): seq[SuggestItem] =
  ## Every answer line of `output` (banner and unknown lines skipped).
  for l in output.splitLines:
    var it: SuggestItem
    if parseSuggestLine(l, it): result.add it

proc commandLine*(command, file, dirty: string; line, col: int): string =
  ## `def "file";"dirty":line:col`. Raises `ValueError` for paths nimsuggest
  ## cannot quote.
  if '"' in file or '"' in dirty or '\n' in file or '\n' in dirty:
    raise newException(ValueError, "path contains a quote or newline: " & file)
  result = command & " \"" & file & "\""
  if dirty.len > 0: result.add ";\"" & dirty & "\""
  result.add ":" & $line & ":" & $max(0, col)

proc lineStart(text: string; line: int): int =
  ## Byte offset of 1-based `line` in `text`; -1 when there is no such line.
  result = 0
  for i in 1 ..< line:
    result = text.find('\n', result)
    if result < 0: return -1
    inc result

proc blankStatementAt*(text: string; line, col: int): bool =
  ## Whether 1-based `line`, 0-based byte `col` is on a blank line where a
  ## statement starts (see "Blank lines" above).
  if line < 1 or col < 0: return false
  let start = lineStart(text, line)
  if start < 0: return false
  var stop = text.find('\n', start)
  if stop < 0: stop = text.len
  let here = text[start ..< stop]
  if here.strip.len > 0 or col > here.len: return false
  var lineEnd = start - 1        # the '\n' that ends the line above
  while lineEnd > 0:
    let ls = text.rfind('\n', last = lineEnd - 1) + 1
    let above = text[ls ..< lineEnd].strip
    if above.len > 0: return above[^1] notin {',', '(', '[', '{'}
    lineEnd = ls - 1
  true

proc withPlaceholder*(text: string; line, col: int): string =
  ## `text` with `discard ` inserted at `line`/`col` (see `blankStatementAt`).
  result = text
  let at = lineStart(text, line)
  if at >= 0: result.insert(Placeholder, min(at + col, text.len))

# ------------------------------------------------------------------- memory

when defined(windows):
  type ProcessMemoryCounters = object
    cb, pageFaultCount: int32
    peakWorkingSetSize, workingSetSize, quotaPeakPagedPoolUsage, quotaPagedPoolUsage,
      quotaPeakNonPagedPoolUsage, quotaNonPagedPoolUsage, pagefileUsage,
      peakPagefileUsage: uint
  const ProcessQueryLimitedInformation = 0x1000'i32
  proc openProcessForQuery(access: int32; inherit: WINBOOL; pid: int32): Handle
    {.stdcall, dynlib: "kernel32", importc: "OpenProcess".}
  proc getProcessMemoryInfo(h: Handle; c: ptr ProcessMemoryCounters; cb: int32): WINBOOL
    {.stdcall, dynlib: "kernel32", importc: "K32GetProcessMemoryInfo".}
elif defined(macosx):
  type RusageInfoV0 = object
    uuid: array[16, uint8]
    userTime, systemTime, pkgIdleWkups, interruptWkups, pageins, wiredSize,
      residentSize, physFootprint, procStartAbstime, procExitAbstime: uint64
  proc procPidRusage(pid: cint; flavor: cint; buf: ptr RusageInfoV0): cint
    {.importc: "proc_pid_rusage", header: "<libproc.h>".}

proc residentBytes*(pid: int): int64 =
  ## The resident memory of process `pid` (the working set on Windows);
  ## -1 when unknown.
  if pid <= 0: return -1
  when defined(windows):
    var c: ProcessMemoryCounters
    c.cb = int32(sizeof(c))
    let h = openProcessForQuery(ProcessQueryLimitedInformation, 0, int32(pid))
    if h == 0: return -1
    defer: discard closeHandle(h)
    if getProcessMemoryInfo(h, addr c, c.cb) == 0: return -1
    int64(c.workingSetSize)
  elif defined(macosx):
    var info: RusageInfoV0
    if procPidRusage(cint(pid), 0, addr info) != 0: return -1   # RUSAGE_INFO_V0
    int64(info.residentSize)
  else:
    try:
      let f = readFile("/proc/" & $pid & "/statm").splitWhitespace
      if f.len < 2: return -1
      int64(parseInt(f[1])) * int64(sysconf(SC_PAGESIZE))
    except CatchableError:
      -1

# ---------------------------------------------------------------- the process

type
  Session = object
    child: PipedChild
    output: Channel[string]   ## stdout chunks from the reader; "" = the end
    reader: Thread[ptr Session]
    buf: string               ## output not yet split into lines
    key: string               ## exe, options and project it runs with
    answered: bool            ## it answered once (later answers get `answerMs`)
    eof: bool

  Request = object
    command, project, file, dirty: string
    line, col: int
    opts: SuggestOptions
    gen, ticket: int
    reply: ptr Channel[SuggestResult]   ## nil: deliver on the UI thread

  Owner = object
    requests: Channel[Request]
    thread: Thread[ptr Owner]
    done: Atomic[bool]   ## set under ownerLock once the thread reads no more requests
    pid: Atomic[int]     ## of the running nimsuggest, 0 when none; stored under ownerLock
    job: Atomic[int]     ## its job object (Windows), 0 when none; stored under ownerLock

  SuggestReply* = object
    ## An answer on its way to the UI thread (`deliverSuggestReply`).
    gen, ticket: int
    res: SuggestResult

  SuggestPoster* = proc(r: sink SuggestReply) {.nimcall, gcsafe.}
    ## Hands a reply to the UI thread, from the owner thread.

var
  ownerLock: Lock
  owner: ptr Owner       ## guarded by ownerLock
  stopping: Atomic[bool]
  generation: Atomic[int]
  dirtyCount: Atomic[int]
  poster: SuggestPoster  ## set once at start-up, before the first question

initLock(ownerLock)

proc isStopping(): bool = stopping.load
proc currentGen(): int = generation.load

proc suggestDirtyDir*(): string =
  ## Where unsaved text goes for nimsuggest; removed by `stopSuggest`.
  getTempDir() / ("nimrad-suggest-" & $getCurrentProcessId())

proc readerLoop(s: ptr Session) {.thread.} =
  var buf = newString(16384)
  while true:
    let n = s.child.readSome(buf)
    if n <= 0: break
    s.output.send(buf[0 ..< n])
  s.output.send("")

proc sessionKey(exe: string; opts: SuggestOptions; project: string): string =
  exe & "\0" & opts.args.join("\0") & "\0" & project

proc startSession(exe, key, project: string; args: seq[string]): ptr Session =
  ## Raises `OSError` / `ResourceExhaustedError` when it cannot start.
  let s = createShared(Session)
  s.output.open()
  try:
    s.child = startChildPiped(exe, @["--stdin"] & args & @[project], project.parentDir)
  except CatchableError as e:
    s.output.close()
    freeShared(s)
    raise e
  try:
    createThread(s.reader, readerLoop, s)
  except CatchableError as e:
    killTree(s.child)
    discard waitChild(s.child)
    s.output.close()
    freeShared(s)
    raise e
  s.key = key
  s

proc takeChunk(s: ptr Session): bool =
  ## Moves one waiting chunk of output into `s.buf`; false when none waits.
  let (ok, chunk) = s.output.tryRecv()
  if not ok: return false
  if chunk.len == 0: s.eof = true
  else: s.buf.add chunk
  true

proc publishChild(o: ptr Owner; pid, job: int) =
  ## The process `stopSuggest` may kill. Cleared (under `ownerLock`) before
  ## the process is reaped, so `stopSuggest` never kills a reused pid.
  withLock ownerLock:
    o.pid.store(pid)
    o.job.store(job)

proc stopSession(o: ptr Owner; s: var ptr Session) =
  ## Asks it to quit, kills the tree after `QuitGraceMs`, joins the reader.
  if s == nil: return
  discard s.child.writeAll("quit\n")
  s.child.closeStdin()
  let deadline = getMonoTime() + initDuration(milliseconds = QuitGraceMs)
  while not s.eof and getMonoTime() < deadline:
    if not takeChunk(s): sleep PollMs
  killTree(s.child)
  joinThread(s.reader)
  publishChild(o, 0, 0)
  discard waitChild(s.child)
  while takeChunk(s): discard      # free what is left in the channel
  s.output.close()
  s.buf = ""
  s.key = ""
  freeShared(s)
  s = nil

proc drain(s: ptr Session) =
  ## Drops output left from an earlier answer (a stray empty line would
  ## otherwise end the next answer early).
  while takeChunk(s): discard
  s.buf.setLen 0

type Outcome = enum oAnswered, oTimeout, oStopped, oExited

proc readAnswer(s: ptr Session; timeoutMs: int; lines: var seq[string]): Outcome =
  let deadline = getMonoTime() + initDuration(milliseconds = timeoutMs)
  while true:
    var pos = 0
    while true:
      let nl = s.buf.find('\n', pos)
      if nl < 0: break
      let line = stripPrompt(s.buf[pos ..< nl])
      pos = nl + 1
      if line.len == 0:
        s.buf = s.buf[pos .. ^1]
        return oAnswered
      lines.add line
    if pos > 0: s.buf = s.buf[pos .. ^1]
    if s.eof: return oExited
    # before taking more output: a process that never stops writing must not
    # outlast the deadline or a stop
    if isStopping(): return oStopped
    if getMonoTime() > deadline: return oTimeout
    if takeChunk(s): continue
    sleep PollMs

# ---------------------------------------------------------------- the owner

proc finish(req: Request; res: sink SuggestResult) =
  ## The one reply of a request; its dirty file goes first.
  if req.dirty.len > 0: discard tryRemoveFile(req.dirty)
  if req.reply != nil: req.reply[].send(res)
  elif poster != nil: poster(SuggestReply(gen: req.gen, ticket: req.ticket, res: res))

proc answerOne(o: ptr Owner; s: var ptr Session; req: Request) =
  ## Asks the running (or a new) process and replies exactly once.
  let exe = if req.opts.exe.len > 0: req.opts.exe else: toolExe("nimsuggest", addr stopping)
  if exe.len == 0:
    finish(req, SuggestResult(status: ssError, message: "nimsuggest not found"))
    return
  let key = sessionKey(exe, req.opts, req.project)
  if s != nil and (s.eof or s.key != key):
    stopSession(o, s)
  var cmd: string
  try:
    cmd = commandLine(req.command, req.file, req.dirty, req.line, req.col) & "\n"
    if s == nil:
      s = startSession(exe, key, req.project, req.opts.args)
      publishChild(o, s.child.pid, s.child.job)
  except CatchableError as e:
    finish(req, SuggestResult(status: ssError, message: "nimsuggest: " & e.msg))
    return
  if s.answered: drain(s)
  var lines: seq[string]
  let waited = if s.answered: req.opts.answerMs else: req.opts.startMs
  let outcome = if s.child.writeAll(cmd): readAnswer(s, waited, lines) else: oExited
  case outcome
  of oAnswered:
    s.answered = true
    var items: seq[SuggestItem]
    for l in lines:
      var it: SuggestItem
      if parseSuggestLine(l, it): items.add it
    let pid = s.child.pid
    finish(req, SuggestResult(status: ssDone, items: items))
    if req.opts.maxMemory > 0 and residentBytes(pid) > req.opts.maxMemory:
      stopSession(o, s)
  of oStopped:
    finish(req, SuggestResult(status: ssStopped))
  of oTimeout:
    stopSession(o, s)
    finish(req, SuggestResult(status: ssTimeout,
      message: "nimsuggest gave no answer within " & $waited & " ms"))
  of oExited:
    let tail = lines[max(0, lines.len - 10) .. ^1].join("\n")
    stopSession(o, s)
    finish(req, SuggestResult(status: ssError,
      message: "nimsuggest exited" & (if tail.len > 0: ":\n" & tail else: "")))

proc ownerLoop(o: ptr Owner) {.thread.} =
  var s: ptr Session = nil
  var lastUsed = getMonoTime()
  var idleMs = SuggestOptions().idleMs
  while true:
    let (ok, req) = o.requests.tryRecv()
    if not ok:
      let idle = s == nil or inMilliseconds(getMonoTime() - lastUsed) > idleMs
      if idle or isStopping():
        stopSession(o, s)
        var last = false
        withLock ownerLock:
          if o.requests.peek == 0:
            o.done.store(true)
            last = true
        if last: return
        continue
      sleep IdlePollMs
      continue
    if isStopping() or req.gen != currentGen():
      finish(req, SuggestResult(status: ssStopped))
      continue
    idleMs = req.opts.idleMs
    try:
      answerOne(o, s, req)
    except CatchableError as e:   # should not happen: answerOne replies itself
      stopSession(o, s)
      finish(req, SuggestResult(status: ssError, message: "nimsuggest failed: " & e.msg))
    lastUsed = getMonoTime()

proc send(req: Request) =
  ## Hands `req` to the owner thread, starting one when none runs.
  var old: ptr Owner = nil
  var started = true
  var failure = ""
  var sent = false
  withLock ownerLock:
    if stopping.load:
      started = false
    else:
      if owner != nil and owner.done.load:
        old = owner
        owner = nil
      if owner == nil:
        let o = createShared(Owner)
        o.requests.open()
        try:
          createThread(o.thread, ownerLoop, o)
          owner = o        # only once its thread runs
        except CatchableError as e:
          o.requests.close()
          freeShared(o)
          failure = e.msg
      if owner != nil:
        owner.requests.send(req)
        sent = true
  if not started: finish(req, SuggestResult(status: ssStopped))
  elif not sent:
    finish(req, SuggestResult(status: ssError,
      message: "nimsuggest: cannot start its thread: " & failure))
  if old != nil:
    joinThread(old.thread)
    old.requests.close()
    freeShared(old)

proc prepare(command, file: string; line, col: int; dirtyText: string;
             dirty: var string; atCol: var int): string =
  ## Writes the dirty file when there is unsaved text (or the blank-line
  ## placeholder is needed). Returns an error message, "" when fine.
  atCol = col
  dirty = ""
  var text = dirtyText
  var needed = dirtyText.len > 0
  if command == "sug":
    if not needed:
      try: text = readFile(file)
      except CatchableError: text = ""
    if blankStatementAt(text, line, col):
      text = withPlaceholder(text, line, col)
      atCol = col + Placeholder.len
      needed = true
  if not needed: return ""
  let n = dirtyCount.fetchAdd(1)
  let path = suggestDirtyDir() / ($n & "_" & file.extractFilename)
  try:
    privateDir(suggestDirtyDir())        # other users see /tmp; no link of theirs is followed
    if not isOwn(suggestDirtyDir()):     # ... and no folder of theirs is used
      raise newException(IOError, suggestDirtyDir() & " belongs to another user")
    writeFile(path, text)
  except CatchableError as e:
    return "could not write the unsaved text: " & e.msg
  dirty = path
  ""

proc askSuggestSync*(command, projectFile, file: string; line, col: int;
                     dirtyText = ""; opts = SuggestOptions()): SuggestResult =
  ## Asks nimsuggest `command` ("def", "sug", "con", "use") at 1-based `line`,
  ## 0-based byte `col` of `file` in the project `projectFile`; blocks until
  ## the answer (see `SuggestOptions` for the limits). With `dirtyText`, that
  ## text is used instead of the file on disk. Any thread.
  if projectFile.len == 0 or file.len == 0:
    return SuggestResult(status: ssError, message: "no project or file")
  var dirty: string
  var atCol: int
  let err = prepare(command, file, line, col, dirtyText, dirty, atCol)
  if err.len > 0: return SuggestResult(status: ssError, message: err)
  let reply = createShared(Channel[SuggestResult])
  reply[].open()
  send(Request(command: command, project: projectFile, file: file, dirty: dirty,
               line: line, col: atCol, opts: opts, gen: currentGen(), reply: reply))
  result = reply[].recv()
  reply[].close()
  freeShared(reply)

proc suggestPid*(): int =
  ## The running nimsuggest's process id, 0 when none (for tests).
  withLock ownerLock:
    if owner != nil and not owner.done.load: result = owner.pid.load

# ------------------------------------------------------------- UI-thread API

type AskKind = enum akDef, akSug, akCon, akUse

var
  defaults = SuggestOptions()          ## UI thread
  callbacks: Table[int, SuggestProc]   ## UI thread: the questions waiting for an answer
  latest: array[AskKind, int]          ## UI thread: the newest ticket of each kind
  nextTicket = 0
  lastMessage = ""

proc defaultSuggestAutoStart*(): bool =
  ## Whether nimsuggest may be started by itself: not in the headless test
  ## runs (SDL's `offscreen` or `dummy` driver), unless `NIMRAD_TEST_SUGGEST=1` asks for it.
  not (getEnv("SDL_VIDEO_DRIVER") in ["offscreen", "dummy"] and
       getEnv("NIMRAD_TEST_SUGGEST") != "1")

proc setSuggestDefaults*(opts: SuggestOptions) =
  ## The options `defaultSuggestOptions` gives (tests set `exe` to a fake).
  defaults = opts

proc defaultSuggestOptions*(): SuggestOptions = defaults

proc suggestAvailable*(): bool =
  ## Whether questions can go to nimsuggest: an explicit `exe` of the
  ## defaults exists, or (outside headless tests) the toolchain has one.
  let o = defaults
  if o.exe.len > 0: return fileExists(o.exe) or findExe(o.exe).len > 0
  defaultSuggestAutoStart() and toolExeCached("nimsuggest").len > 0

proc lastSuggestMessage*(): string =
  ## Why the last answer delivered on the UI thread had no items ("" when
  ## it was a real answer).
  lastMessage

proc setSuggestPoster*(p: SuggestPoster) =
  ## How asynchronous answers reach the UI thread (see the module comment).
  ## Without one, `suggestDefinition` and friends ask nothing.
  poster = p

proc deliverSuggestReply*(r: SuggestReply) =
  ## On the UI thread: calls the `onDone` of the question `r` answers, unless
  ## it was replaced, or `stopSuggest` came in between.
  {.cast(gcsafe).}:
    if r.gen != currentGen(): return
    var cb: SuggestProc
    if not callbacks.pop(r.ticket, cb): return    # replaced by a newer question
    for k in AskKind:
      if latest[k] == r.ticket: latest[k] = 0
    case r.res.status
    of ssStopped: return
    of ssDone: lastMessage = ""
    of ssTimeout, ssError: lastMessage = r.res.message
    if cb != nil:
      cb(if r.res.status == ssDone: r.res.items else: @[])

proc askAsync(kind: AskKind; command, projectFile, file: string; line, col: int;
              dirtyText: string; onDone: SuggestProc; opts: SuggestOptions): bool =
  lastMessage = ""
  if onDone == nil or poster == nil or projectFile.len == 0 or file.len == 0: return false
  var dirty: string
  var atCol: int
  let err = prepare(command, file, line, col, dirtyText, dirty, atCol)
  if err.len > 0:
    lastMessage = err
    return false
  if latest[kind] != 0: callbacks.del latest[kind]
  inc nextTicket
  latest[kind] = nextTicket
  callbacks[nextTicket] = onDone
  send(Request(command: command, project: projectFile, file: file, dirty: dirty,
               line: line, col: atCol, opts: opts, gen: currentGen(), ticket: nextTicket))
  true

proc suggestDefinition*(projectFile, file: string; line, col: int; dirtyText: string;
                        onDone: SuggestProc; opts = defaultSuggestOptions()): bool =
  ## Where the symbol at `line`/`col` of `file` is declared (`def`). `onDone`
  ## runs on the UI thread. False when nothing was asked.
  askAsync(akDef, "def", projectFile, file, line, col, dirtyText, onDone, opts)

proc suggestCompletion*(projectFile, file: string; line, col: int; dirtyText: string;
                        onDone: SuggestProc; opts = defaultSuggestOptions()): bool =
  ## The completions at `line`/`col` (`sug`); see `suggestDefinition`.
  askAsync(akSug, "sug", projectFile, file, line, col, dirtyText, onDone, opts)

proc suggestContext*(projectFile, file: string; line, col: int; dirtyText: string;
                     onDone: SuggestProc; opts = defaultSuggestOptions()): bool =
  ## The signatures of the call at `line`/`col` (`con`); see `suggestDefinition`.
  askAsync(akCon, "con", projectFile, file, line, col, dirtyText, onDone, opts)

proc suggestUsages*(projectFile, file: string; line, col: int; dirtyText: string;
                    onDone: SuggestProc; opts = defaultSuggestOptions()): bool =
  ## Every use of the symbol at `line`/`col` of `file` (`use`, declaration
  ## included); see `suggestDefinition`.
  askAsync(akUse, "use", projectFile, file, line, col, dirtyText, onDone, opts)

proc stopSuggest*() =
  ## Stops nimsuggest and waits for it (project closed, IDE quits). Answers
  ## still on their way are dropped; later questions start it again.
  discard generation.fetchAdd(1)
  stopping.store(true)
  var o: ptr Owner = nil
  withLock ownerLock:
    o = owner
    owner = nil
    if o != nil:
      # the owner may be blocked writing to a nimsuggest that reads no more:
      # end the process so that write fails and the thread can finish
      let pid = o.pid.load
      if pid > 0: killTree(pid, o.job.load)
  if o != nil:
    joinThread(o.thread)
    o.requests.close()
    freeShared(o)
  callbacks.clear()
  for k in AskKind: latest[k] = 0
  try: removeDir(suggestDirtyDir())
  except CatchableError: discard
  stopping.store(false)
