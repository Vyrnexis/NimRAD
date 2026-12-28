when not defined(nimradNoAi) and defined(linux) and defined(amd64):
  import std/[assertions, monotimes, os, strutils, tempfiles, times]
  import ide/[acpjob, aibackend]
  import fakeacp

  if paramCount() == 2 and paramStr(1) == "fixture":
    fakeAgent()
    quit(0)

  if paramCount() == 1 and paramStr(1) == "startup":
    # Stay alive even when stdin closes, but self-expire on a test failure.
    sleep(3000)
    quit(0)

  proc startupCancellation() =
    let executable = getAppFilename()
    for delay in 0..10:
      var job = startJob(RequestId(), executable, @["startup"], "test", "", "")
      sleep(delay)
      stopJob(job)
    sleep(100)
    # A surviving sandbox has our executable inode and a different PID.
    for kind, dir in walkDir("/proc"):
      if kind == pcDir and dir.extractFilename()[0] in Digits and
          dir != "/proc/" & $getCurrentProcessId():
        try:
          doAssert not sameFile(dir / "exe", executable), "Orphaned ACP process " & dir
        except OSError: discard

  proc exercise() =
    startupCancellation()
    let root = createTempDir("acp-", "")
    defer: removeDir(root)
    let sentinel = root / "workspace"
    writeFile(sentinel, "unchanged")
    putEnv("NIMRAD_TEST_CREDENTIAL", "must not cross")
    defer: delEnv("NIMRAD_TEST_CREDENTIAL")
    var backend = AgentBackend()
    backend.setEnabled(true)
    for prompt in ["", "ask", "oversize", "hang"]:
      let id = backend.start(AgentRequest(prompt: "test"))
      var job = startJob(id, getAppFilename(), @["fixture", sentinel], prompt,
        if prompt == "": "" else: "second", if prompt == "": "" else: "max")
      defer: stopJob(job)
      var text = ""
      let deadline = getMonoTime() + initDuration(seconds = 5)
      while backend.active():
        doAssert getMonoTime() < deadline
        var reply = AcpReply()
        if job.nextReply(reply):
          doAssert backend.deliver(reply.event)
          case reply.event.kind
          of aeText:
            text.add(reply.event.text)
            if prompt == "hang":
              let start = getMonoTime()
              doAssert backend.cancel(id)
              stopJob(job)
              let elapsed = (getMonoTime() - start).inMicroseconds
              echo "stop_us ", elapsed
              doAssert elapsed < 500_000
          of aeCompleted:
            if prompt == "":
              doAssert reply.config.efforts[0].id == "low"
            else:
              doAssert text == "second/max" & repeat('.', 99)
              doAssert reply.config.efforts[0].id == "minimal"
          of aeFailed:
            doAssert prompt == "oversize" and "64 KiB" in reply.event.text, reply.event.text
          else: doAssert false, reply.event.text
        else: sleep(1)
      doAssert readFile(sentinel) == "unchanged"

  if fileExists("/usr/bin/bwrap"): exercise()
  else: echo "SKIP ACP sandbox (Bubblewrap unavailable)"
