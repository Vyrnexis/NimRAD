## One short-lived ACP session or direct provider exchange per explicit action.
## The UI owns the job until join, including when cancellation races a full queue.
import std/[atomics, monotimes, os, strutils, times]
import ./[aibackend, acpprotocol, aihttp, aipaths, antigravity, apiprotocol, claudecli]

type
  AcpReply* = object
    event*: AgentEvent
    config*: AcpConfig
    models*: seq[ApiModel]
    turn*: ApiTurn
    unbilled*: bool  ## A direct request that the provider did not process.
    account*, session*, notice*: string  ## After a run of the user's own agent program.
    cost*: float     ## Its own estimate, in dollars.

  DirectTask* = enum dtModels, dtChat, dtStoreKey, dtSignOut

  DirectLaunch* = object
    ## Holds no key except while storing one the user just entered.
    task*: DirectTask
    kind*: ApiKind
    endpoint*: Endpoint
    source*: KeySource
    model*, body*, newKey*: string
    program*, folder*: string  ## The user's own agent program, and its private folder.
    google*: bool              ## Antigravity. Otherwise the program is Claude Code.
    explore*: bool          ## Recognize a single read request from a subscription chat.
    agent*: AgentTask
    pictures*: seq[Picture] ## Put into `body` on the worker.

  Mailbox = object
    stop, done: Atomic[bool]
    replies: Channel[AcpReply]

  ReplyCheck* = proc(text: string) {.nimcall, gcsafe.}
    ## Optional syntax gate on a completed, bounded reply, on the request worker.

  Launch = object
    check: ReplyCheck
    box: ptr Mailbox
    id: RequestId
    path, prompt, model, effort: string
    args: seq[string]
    direct: DirectLaunch

  AcpJob* = ref object
    box: Mailbox
    worker: Thread[Launch]

const
  SandboxSupported* = defined(linux) and defined(amd64)
  MaxProposal = 65536

proc post(a: Launch, reply: AcpReply, deadline: MonoTime) =
  while not a.box.stop.load():
    if a.box.replies.trySend(reply): return
    if getMonoTime() >= deadline: return
    sleep(2)

when SandboxSupported:
  import std/posix
  {.compile: "acpsandbox.c".}
  proc spawn(path: cstring, argv: cstringArray, fd: var cint): cint
    {.importc: "acp_spawn".}
  var dontWait {.importc: "MSG_DONTWAIT", header: "<sys/socket.h>".}: cint

  proc exchange(a: Launch, reply: var AcpReply) =
    let lib = if fileExists("/lib/x86_64-linux-gnu/libc.so.6"):
                "/lib/x86_64-linux-gnu/"
              elif fileExists("/usr/lib64/libc.so.6"): "/usr/lib64/"
              else: "/usr/lib/"
    const loader = "/lib64/ld-linux-x86-64.so.2"
    let args = @["prlimit", "--as=536870912", "--core=0", "--", "/usr/bin/bwrap",
      "--unshare-all", "--unshare-user", "--disable-userns",
      "--die-with-parent", "--as-pid-1", "--ro-bind-fd", "4", "/agent",
      "--ro-bind", loader, loader, "--ro-bind", lib & "libc.so.6", "/lib/libc.so.6",
      "--ro-bind", lib & "libm.so.6", "/lib/libm.so.6", "--setenv", "LD_LIBRARY_PATH",
      "/lib", "--remount-ro", "/", "--chdir", "/", "--seccomp", "3", "/agent"] & a.args
    let argv = allocCStringArray(args)
    defer: deallocCStringArray(argv)
    var fd = -1.cint
    if a.box.stop.load(): return
    let pid = Pid(spawn(a.path.cstring, argv, fd))
    if pid < 0: return
    defer:
      discard posix.close(fd)
      discard kill(-pid, SIGKILL)
      var status = 0.cint
      while waitpid(pid, status, 0) < 0 and errno == EINTR: discard
    var protocol = AcpProtocol()
    var outgoing = protocol.beginAcp(a.prompt, a.model, a.effort) & "\n"
    var incoming = ""
    var proposal = ""
    var received = 0
    var buffer = default(array[8192, char])
    let deadline = getMonoTime() + initDuration(minutes = 3)
    while not a.box.stop.load():
      if getMonoTime() >= deadline:
        reply.event.kind = aeTimedOut
        reply.event.text = "Agent timed out"
        return
      if outgoing.len > 0:
        let n = send(SocketHandle(fd), addr outgoing[0], outgoing.len, dontWait or MSG_NOSIGNAL)
        if n > 0: outgoing.delete(0..n-1)
        elif errno in [EAGAIN, EINTR]: sleep(2)
        else: return
      else:
        let eol = incoming.find('\n')
        if eol >= 0:
          var chunk = ""
          outgoing = protocol.receive(incoming[0..<eol], chunk)
          incoming.delete(0..eol)
          if outgoing.len > 0: outgoing.add('\n')
          if chunk.len > 0:
            if a.check != nil:
              if proposal.len + chunk.len > MaxProposal:
                reply.event.text = "Proposal exceeded 64 KiB"
                return
              proposal.add(chunk)
            else:
              a.post(AcpReply(event: AgentEvent(id: a.id, kind: aeText, text: chunk)), deadline)
          if protocol.done:
            reply.config = protocol.config
            reply.event.text = protocol.error
            if protocol.error.len == 0:
              if a.check != nil:
                try: a.check(proposal)
                except CatchableError:
                  reply.event.text = "Invalid design JSON or native NIF. Revise the proposal."
                  return
                a.post(AcpReply(event: AgentEvent(id: a.id, kind: aeText, text: proposal)), deadline)
              reply.event.kind = aeCompleted
            return
        elif incoming.len >= 65536:
          reply.event.text = "Agent exceeded the 64 KiB line limit"
          return
        else:
          let n = recv(SocketHandle(fd), addr buffer[0], min(buffer.len, 65536-incoming.len), dontWait)
          if n > 0:
            if received == 0: reply.event.text = "Agent disconnected before completing ACP"
            received += n
            if received > 4 * 1024 * 1024:
              reply.event.text = "Agent exceeded the 4 MiB response limit"
              return
            let offset = incoming.len
            incoming.setLen(offset + n)
            copyMem(addr incoming[offset], addr buffer[0], n)
          elif n < 0 and errno in [EAGAIN, EINTR]: sleep(2)
          else: return

func providerText(text, key: string): string =
  ## One bounded line, with the active key and common secrets masked.
  result = redactContext(if key.len > 0: text.replace(key, "[key]") else: text)
  for c in result.mitems:
    if c < ' ': c = ' '
  if result.len > 400:
    var stop = 400
    while (ord(result[stop]) and 0xc0) == 0x80: dec stop
    result.setLen(stop)

const ReadPrefix = "NIMRAD_READ "

type ReadScan = object
  held: string       ## Start of a line that can still become a read request.
  reference: string
  ordinary, found, ended: bool

func feed(s: var ReadScan, chunk: string): string =
  ## Text to show now. Models often add a remark or a code fence around the request,
  ## so any line may hold it. The first one wins and nothing after it is shown.
  result = ""
  for c in chunk:
    if s.found:
      if c == '\n': s.ended = true
      elif not s.ended and s.reference.len <= 1024: s.reference.add(c)
    elif s.ordinary:
      result.add(c)
      s.ordinary = c != '\n'
    else:
      s.held.add(c)
      let start = s.held.strip(trailing = false, chars = Whitespace + {'`'})
      if start == ReadPrefix: s.found = true
      elif s.held.len > 256 or not ReadPrefix.startsWith(start):
        result.add(s.held)
        s.held.setLen(0)
        s.ordinary = c != '\n'

proc complete(a: Launch, proposal: string, cancel: Cancel, reply: var AcpReply) =
  ## Checked text goes out only as a whole.
  if a.direct.explore and proposal.startsWith(ReadPrefix):
    let reference = proposal[ReadPrefix.len..^1].strip(chars = Whitespace + {'`'})
    if reference.len notin 1..1024 or reference.find({'\r', '\n', '\0'}) >= 0 or
        reply.session.len == 0 or reply.notice.len > 0 or
        (a.direct.agent.session.len > 0 and a.direct.agent.session != reply.session):
      reply.event.text = if reply.notice.len > 0: "Project read stopped · " & reply.notice
                         else: "Cannot continue project read"
      return
    reply.turn.calls = @[ApiCall(name: reference)]
    reply.event.kind = aeToolCalls
    return
  if a.check != nil:
    try: a.check(proposal)
    except CatchableError:
      reply.event.text = "Invalid design JSON or native NIF. Revise the proposal."
      return
    a.post(AcpReply(event: AgentEvent(id: a.id, kind: aeText, text: proposal)), cancel.deadline)
  reply.event.kind = aeCompleted

proc converse(a: Launch, key: string, cancel: Cancel, reply: var AcpReply) =
  let d = a.direct
  var stream = initStream(d.kind)
  var proposal = ""
  var overflow = false
  var pending = ""
  proc take(data: string, final = false) =
    # Hold possible key prefixes across stream boundaries. Never deliver an
    # echoed credential to a transcript, including a proposed edit.
    var chunk = data
    if key.len > 0:
      chunk = (pending & data).replace(key, "[key]")
      pending = ""
      if not final:
        let start = max(0, chunk.len - key.len + 1)
        let cut = chunk.find(key[0], start)
        if cut >= 0:
          pending = chunk[cut..^1]
          chunk.setLen(cut)
    if chunk.len == 0: return
    if a.check == nil:
      a.post(AcpReply(event: AgentEvent(id: a.id, kind: aeText, text: chunk)), cancel.deadline)
    elif proposal.len + chunk.len > MaxProposal: overflow = true
    else: proposal.add(chunk)
  let done = fetch(chatUrl(d.kind, d.endpoint, d.model), headers(d.kind, key),
    withPictures(d.body, d.pictures),
    d.endpoint.local, cancel, proc(data: string): bool =
      var chunk = ""
      stream.feed(data, chunk)
      take(chunk)
      result = not overflow and not stream.ended())
  reply.unbilled = done.unbilled
  if done.error.len == 0:
    var chunk = ""
    stream.finish(chunk)
    take(chunk, true)
    reply.turn = stream.turn  # A failed transfer has only partial usage.
  reply.event.text = if done.error.len > 0: done.error
                     elif overflow: "Proposal exceeded 64 KiB"
                     else: stream.error
  if reply.event.text.len > 0: return
  if stream.turn.calls.len > 0:
    reply.event.kind = aeToolCalls
    return
  a.complete(proposal, cancel, reply)

proc listModels(a: Launch, key: string, cancel: Cancel, reply: var AcpReply) =
  let d = a.direct
  proc get(url: string, body: var string): string =
    var received = ""
    result = fetch(url, headers(d.kind, key), "", d.endpoint.local, cancel,
      proc(data: string): bool =
        received.add(data)
        result = true).error
    body = received
  var body = ""
  reply.event.text = get(modelsUrl(d.kind, d.endpoint), body)
  if reply.event.text.len > 0: return
  reply.models = parseModels(d.kind, body, d.endpoint.local)
  if d.endpoint.local and reply.models.len > 0:
    # Ollama serves several formats. Other servers answer with an error.
    if get(d.endpoint.origin & "/api/tags", body).len == 0: reply.models.markForwarded(body)
  reply.event.kind = aeCompleted

proc runAgent(a: Launch, cancel: Cancel, exe: string, args: seq[string], opening: string,
              receive: proc(line: string, chunk: var string, step: var Step): string {.closure, gcsafe.}):
              tuple[ended, proposal: string] =
  ## One process per message, so nothing runs between them. Text for review is held back.
  var proposal = ""
  var overflow = false
  var scan = ReadScan()
  proc show(text: string) =
    if text.len > 0:
      a.post(AcpReply(event: AgentEvent(id: a.id, kind: aeText, text: text)), cancel.deadline)
  let ended = converse(exe, args, a.direct.folder, opening, cancel,
    proc(line: string, step: var Step): string =
      var chunk = ""
      result = receive(line, chunk, step)
      if chunk.len == 0: return
      if a.direct.explore: show(scan.feed(chunk))
      elif a.check == nil: show(chunk)
      elif proposal.len + chunk.len > MaxProposal:
        overflow = true
        step = stDone
      else: proposal.add(chunk))
  if scan.found: proposal = ReadPrefix & scan.reference
  else: show(scan.held)
  result = (ended: (if overflow: "too large" else: ended), proposal: proposal)

proc claude(a: Launch, cancel: Cancel, reply: var AcpReply) =
  let d = a.direct
  var stream = initClaude(d.agent)
  let (ended, proposal) = a.runAgent(cancel, d.program, claudeArgs(d.agent), greeting(),
    proc(line: string, chunk: var string, step: var Step): string =
      result = stream.receive(line, chunk)
      if stream.done: step = stDone)
  reply.account = stream.billing
  reply.session = stream.session
  reply.notice = stream.notice
  reply.cost = stream.cost
  reply.models = stream.models
  reply.turn.usage = stream.usage
  reply.unbilled = not stream.sent
  reply.event.text = if stream.error.len > 0: stream.error
    elif ended == "too large": "Claude Code exceeded the response limit"
    elif ended == "stopped": "Claude Code timed out"
    elif ended.len > 0 and stream.billing.len == 0:
      "Claude Code did not start. Run \"claude update\" in a terminal, then try again."
    elif ended.len > 0: "Claude Code ended before finishing the reply"
    else: ""
  if reply.event.text.len == 0: a.complete(proposal, cancel, reply)

proc antigravity(a: Launch, cancel: Cancel, reply: var AcpReply) =
  ## The sandbox arguments are the protection here, see `antigravity`.
  let d = a.direct
  var protocol = AcpProtocol()
  let opening = protocol.beginAcp(d.agent.prompt, d.agent.model, d.agent.effort,
    antigravityOptions(d.agent, signIn = d.task == dtModels, signOut = d.task == dtSignOut)) & "\n"
  let (ended, proposal) = a.runAgent(cancel, "bwrap", antigravityArgs(d.folder, d.program), opening,
    proc(line: string, chunk: var string, step: var Step): string =
      result = protocol.receive(line, chunk)
      if result.len > 0: result.add('\n')
      # After an error, a forbidden tool may already be running.
      if protocol.done: step = if protocol.error.len > 0: stKill else: stDone)
  reply.account = Account
  reply.session = protocol.session()
  reply.models = agentModels(protocol.config)
  reply.turn.usage = ApiUsage(measured: protocol.input + protocol.output > 0,
    input: protocol.input, output: protocol.output)
  reply.unbilled = not protocol.prompted
  reply.event.text = if protocol.signedOut: NotSignedIn
    elif protocol.error.len > 0: protocol.error
    elif ended == "too large": "Antigravity exceeded the response limit"
    elif ended == "stopped": "Antigravity timed out"
    elif ended.len > 0 and not protocol.started:
      "Antigravity did not start. Check that \"agy\" and \"bwrap\" work in a terminal, then try again."
    elif ended.len > 0: "Antigravity ended before finishing"
    else: ""
  if reply.event.text.len == 0: a.complete(proposal, cancel, reply)

proc direct(a: Launch, reply: var AcpReply) =
  let d = a.direct
  let cancel = Cancel(flag: addr a.box.stop,
    deadline: getMonoTime() + initDuration(minutes = (if d.task == dtChat: 10
      elif d.google and d.task == dtModels: 5  # The user may be signing in.
      else: 1)))
  reply.unbilled = true
  if d.program.len > 0:
    let name = if d.google: "Antigravity" else: "Claude Code"
    try:
      if d.google: a.antigravity(cancel, reply) else: a.claude(cancel, reply)
    except OSError: reply.event.text = "Cannot start " & name
    except ValueError: reply.event.text = name & " sent an unexpected reply. Update it and try again."
    reply.event.text = providerText(reply.event.text, "")
    return
  if d.task == dtStoreKey:
    try:
      if storeKey(d.endpoint, d.newKey, cancel): reply.event.kind = aeCompleted
      else: reply.event.text = "The credential store did not accept the change"
    except OSError: reply.event.text = "Credential store unavailable"
    return
  var key = ""
  try:
    key = loadKey(d.endpoint, d.source, cancel)
    if d.task == dtModels: a.listModels(key, cancel, reply)
    else: a.converse(key, cancel, reply)
  except OSError:
    reply.event.text = if d.source == ksStore and key.len == 0: "Credential store unavailable"
                       else: "Direct providers require curl"
  except CatchableError as e:
    reply.event.text = if d.task == dtModels and key.len > 0 or d.source == ksNone:
                         "Endpoint returned an unexpected reply" else: e.msg
  reply.event.text = providerText(reply.event.text, key)

proc run(a: Launch) {.thread.} =
  var reply = AcpReply(event: AgentEvent(id: a.id, kind: aeFailed,
    text: "Restricted ACP unavailable. Check Bubblewrap and agent compatibility."))
  if a.path.len == 0:
    reply.event.text = "Direct request failed"
    try: a.direct(reply)
    except CatchableError: reply.event.kind = aeFailed
  else:
    when SandboxSupported:
      try:
        if a.path.isAbsolute(): a.exchange(reply)
      except CatchableError:
        reply.event.text = "Invalid agent response"
  a.post(reply, high(MonoTime))
  a.box.done.store(true)

proc launch(plan: Launch): AcpJob =
  result = AcpJob()
  result.box.replies.open(16)
  var item = plan
  item.box = addr result.box
  try:
    createThread(result.worker, run, item)
  except ResourceExhaustedError:
    result.box.replies.close()
    raise

proc startJob*(id: RequestId, path: string, args: seq[string],
               prompt, model, effort: string, check: ReplyCheck = nil): AcpJob =
  ## Caller must check folder trust and obtain consent for this exact command.
  doAssert path.len > 0
  result = launch(Launch(id: id, check: check, path: path, args: args,
    prompt: prompt, model: model, effort: effort))

proc startDirect*(id: RequestId, plan: DirectLaunch, check: ReplyCheck = nil): AcpJob =
  ## Caller must obtain consent for this exact destination and billing source.
  result = launch(Launch(id: id, check: check, direct: plan))

proc requestStop*(job: AcpJob) =
  ## Signal without waiting, so several jobs can end at the same time.
  if job != nil: job.box.stop.store(true)

proc ended*(job: AcpJob): bool =
  ## The worker has posted its last reply, so `stopJob` does not wait.
  result = job.box.done.load()

proc stopJob*(job: var AcpJob) =
  ## Nonblocking socket operations and cancellable sends bound the join.
  if job == nil: return
  job.box.stop.store(true)
  joinThread(job.worker)
  while job.box.replies.tryRecv().dataAvailable: discard
  job.box.replies.close()
  job = nil

proc nextReply*(job: AcpJob, reply: var AcpReply): bool =
  ## Poll from the UI thread only while a request is active.
  let item = job.box.replies.tryRecv()
  result = item.dataAvailable
  if result: reply = item.msg
