## Offline request lifecycle. The caller owns the transcript and supplies
## events, so idle backends need no worker, timer or queue.

when defined(nimradNoAi):
  {.error: "AI-free builds must not import aibackend".}

type
  AgentCapability* = enum
    acStreaming, acCancellation

  AgentRequest* = object
    ## Snapshot supplied when a request starts.
    prompt*, context*: string

  RequestId* = object
    ## Both numbers are local to the owning backend.
    session, number: uint64

  AgentEventKind* = enum
    aeText, aeToolCalls, aeCompleted, aeCancelled, aeTimedOut, aeFailed

  AgentEvent* = object
    ## Text and tool calls are nonterminal. A failure carries its diagnostic in text.
    id*: RequestId
    kind*: AgentEventKind
    text*: string

  AgentBackend* = object
    ## One request at a time. A zero session means AI has never been enabled.
    optedIn, running: bool
    current: RequestId

const OfflineCapabilities* = {acStreaming, acCancellation}

func enabled*(b: AgentBackend): bool =
  ## Whether the user has opted in.
  result = b.optedIn

func active*(b: AgentBackend): bool =
  ## Whether the backend is accepting events.
  result = b.running

proc deliver*(b: var AgentBackend, event: AgentEvent): bool =
  ## Consume only events for the active request, up to its first terminal event.
  result = b.running and event.id == b.current
  if result and event.kind notin {aeText, aeToolCalls}:
    b.running = false

proc cancel*(b: var AgentBackend, id: RequestId): bool =
  ## A delayed Stop must not cancel a newer request.
  result = b.deliver(AgentEvent(id: id, kind: aeCancelled))

proc setEnabled*(b: var AgentBackend, enabled: bool) =
  ## Invalidate the previous session even if its provider is still replying.
  if enabled == b.optedIn: return
  b.optedIn = enabled
  if enabled:
    inc b.current.session
    b.current.number = 0
  else:
    discard b.cancel(b.current)

proc start*(b: var AgentBackend, request: AgentRequest): RequestId =
  ## Return a zero ID on rejection. No context is retained after dispatch.
  result = RequestId()
  if not b.optedIn or b.running or request.prompt.len == 0: return
  inc b.current.number
  b.running = true
  result = b.current
