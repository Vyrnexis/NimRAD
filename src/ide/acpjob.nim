## One short-lived stdio session per explicit action. The UI owns the job
## until join, including when cancellation races a full output queue.
import std/[atomics, monotimes, os, times]
import ./[aibackend, acpprotocol]

type
  AcpReply* = object
    event*: AgentEvent
    config*: AcpConfig

  Mailbox = object
    stop: Atomic[bool]
    replies: Channel[AcpReply]

  ReplyCheck* = proc(text: string) {.nimcall, gcsafe.}
    ## Optional syntax gate on a completed, bounded reply, on the request worker.

  Launch = object
    check: ReplyCheck
    box: ptr Mailbox
    id: RequestId
    path, prompt, model, effort: string
    args: seq[string]

  AcpJob* = ref object
    box: Mailbox
    worker: Thread[Launch]

const SandboxSupported* = defined(linux) and defined(amd64)

proc post(a: Launch, reply: AcpReply, deadline: MonoTime) =
  while not a.box.stop.load():
    if a.box.replies.trySend(reply): return
    if getMonoTime() >= deadline: return
    sleep(2)

when SandboxSupported:
  import std/[posix, strutils]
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
              if proposal.len + chunk.len > 65536:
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

proc run(a: Launch) {.thread.} =
  var reply = AcpReply(event: AgentEvent(id: a.id, kind: aeFailed,
    text: "Restricted ACP unavailable. Check Bubblewrap and agent compatibility."))
  when SandboxSupported:
    try:
      if a.path.isAbsolute(): a.exchange(reply)
    except CatchableError:
      reply.event.text = "Invalid agent response"
  a.post(reply, high(MonoTime))

proc startJob*(id: RequestId, path: string, args: seq[string],
               prompt, model, effort: string, check: ReplyCheck = nil): AcpJob =
  ## Caller must check folder trust and obtain consent for this exact command.
  result = AcpJob()
  result.box.replies.open(16)
  try:
    createThread(result.worker, run, Launch(box: addr result.box, id: id, check: check,
      path: path, args: args, prompt: prompt, model: model, effort: effort))
  except ResourceExhaustedError:
    result.box.replies.close()
    raise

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
