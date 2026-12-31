## Scripted provider replies, with no wall clock, credentials or transport.
when not defined(nimradNoAi):
  import std/assertions
  import ide/aibackend

  const request = AgentRequest(prompt: "Explain this", context: "echo 42")
  var backend: AgentBackend
  doAssert not backend.enabled() and not backend.active()
  doAssert backend.start(request) == RequestId()
  doAssert not backend.deliver(AgentEvent(kind: aeCompleted))
  backend.setEnabled(true)
  doAssert backend.enabled() and not backend.active()
  doAssert backend.start(AgentRequest()) == RequestId()
  doAssert {acStreaming, acCancellation} <= OfflineCapabilities

  block success:
    let id = backend.start(request)
    doAssert id != RequestId() and backend.active()
    doAssert backend.start(request) == RequestId()
    var reply = ""
    for event in [AgentEvent(id: id, kind: aeText, text: "prints "),
                  AgentEvent(id: id, kind: aeText, text: "42"),
                  AgentEvent(id: id, kind: aeCompleted),
                  AgentEvent(id: id, kind: aeText, text: "late")]:
      if backend.deliver(event): reply.add(event.text)
    doAssert reply == "prints 42"
    doAssert not backend.active()
    doAssert not backend.deliver(AgentEvent(id: id, kind: aeCompleted))

  for terminal in [aeFailed, aeTimedOut, aeCancelled]:
    let id = backend.start(request)
    doAssert backend.deliver(AgentEvent(id: id, kind: aeText, text: "partial"))
    if terminal == aeCancelled:
      doAssert backend.cancel(id)
    else:
      doAssert backend.deliver(AgentEvent(id: id, kind: terminal, text: "offline error"))
    doAssert not backend.cancel(id) and not backend.active()
    let next = backend.start(request)
    doAssert not backend.deliver(AgentEvent(id: id, kind: aeCompleted))
    doAssert not backend.cancel(id)
    doAssert backend.cancel(next)

  block previousSession:
    backend.setEnabled(false)
    backend.setEnabled(true)
    let old = backend.start(request)
    backend.setEnabled(false)
    doAssert not backend.active()
    let late = AgentEvent(id: old, kind: aeCompleted)
    doAssert not backend.deliver(late)
    backend.setEnabled(true)
    let fresh = backend.start(request)
    backend.setEnabled(true)
    doAssert not backend.deliver(late)
    doAssert backend.active() and backend.cancel(fresh)
