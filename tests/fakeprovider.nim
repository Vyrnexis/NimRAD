## A loopback HTTP server that replays one scripted answer per base path. It
## records whole requests, so a test can prove what was sent and to which server.
import std/[atomics, net, os, strutils]

type
  FakeProvider* = ref object
    port*: Port
    hits*: Atomic[int]
    quit: Atomic[bool]
    log*: Channel[string]
    redirect*: string
    worker: Thread[FakeProvider]

const
  Models = """{"object":"list","data":[{"id":"small","object":"model"},{"id":"alias:latest"},{"id":"big:cloud"}]}"""
  Tags = """{"models":[{"name":"small:latest"},{"name":"alias:latest","remote_host":"https://ollama.com:443"}]}"""
  Hello = "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"local r\xC3"
  World = "\xA9ply\"}}]}\n\n"
  Done = "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n"
  Usage = "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":7,\"completion_tokens\":3}}\n\ndata: [DONE]\n\n"
  Call = "data: {\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"c1\"," &
    "\"function\":{\"name\":\"NAME\",\"arguments\":\"{\\\"path\\\":\\\"PATH\\\"}\"}}]},\"finish_reason\":\"tool_calls\"}]}\n\n"
  Stream = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n"

func reply(status, body: string, extra = ""): string =
  result = "HTTP/1.1 " & status & "\r\nContent-Type: application/json\r\nContent-Length: " &
    $body.len & "\r\nConnection: close\r\n" & extra & "\r\n" & body

proc answer(server: FakeProvider, client: Socket, request: string) =
  let path = request.split(' ')[1].split('?')[0]
  if path == "/api/tags": client.send(reply("200 OK", Tags))
  elif "/redirect/" in path:
    client.send(reply("302 Found", "", "Location: " & server.redirect & "\r\n"))
  elif "/empty/" in path: client.send(reply("200 OK", """{"object":"list","data":[]}"""))
  elif path.endsWith("/blind/v1/models"):
    client.send(reply("200 OK", """{"data":[{"id":"blind","architecture":{"input_modalities":["text"]}}]}"""))
  elif path.endsWith("/models"): client.send(reply("200 OK", Models))
  elif "/busy/" in path:
    client.send(reply("429 Too Many Requests",
      """{"error":{"message":"slow down test-key-123"}}""", "Retry-After: 30\r\n"))
  elif "/html/" in path: client.send(reply("200 OK", "<html>login</html>"))
  elif "/cut/" in path:
    # Usage so far, then the connection ends before the announced length.
    client.send(Stream.replace("Connection", "Content-Length: 9999\r\nConnection") & Usage.split("data: [DONE]")[0])
  elif "/drop/" in path: client.send(Stream & Hello & World)
  elif "/hang/" in path:
    client.send(Stream & Hello & World)
    while not server.quit.load():
      try:
        if client.recv(1, timeout = 20).len == 0: break
      except TimeoutError: discard
  elif "/silent/" in path:
    while not server.quit.load():
      try:
        if client.recv(1, timeout = 20).len == 0: break
      except TimeoutError: discard
  elif "/sustained/" in path:
    # Small pieces of a Markdown answer, as fast as they are read, until the client leaves.
    var part = 0
    client.send(Stream)
    while not server.quit.load():
      var block4k = ""
      while block4k.len < 4096:
        inc part
        block4k.add("data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"" &
          (if part mod 40 == 0: "\\n\\n## Part " & $part & "\\n\\n" elif part mod 8 == 0: "\\n- `item`"
           else: " a **few** words of text") & "\"}}]}\n\n")
      if not client.trySend(block4k): break  # `send` ignores a client that left.
  elif "/flood/" in path:
    client.send(Stream)
    let line = ": " & repeat('x', 65536) & "\n\n"
    for i in 0..80: client.send(line)
  elif "/propose/" in path:
    # Reads task.nim, then changes it. The marker arrives in pieces.
    if "\"role\":\"tool\"" notin request:
      client.send(Stream & Call.multiReplace(("NAME", "read_file"), ("PATH", "task.nim")) & "data: [DONE]\n\n")
      return
    client.send(Stream)
    for part in ["I will rename it.\\nNIM", "RAD_CHANGE\\n[{\\\"path\\\":\\\"task.nim\\\",",
        "\\\"old\\\":\\\"oldName\\\",\\\"new\\\":\\\"newName\\\"}]"]:
      client.send("data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"" & part & "\"}}]}\n\n")
      sleep(30)
    client.send(Done & Usage)
  elif ("/tools/" in path or "/deny/" in path or "/loop/" in path) and
      ("\"role\":\"tool\"" notin request or "/loop/" in path):
    client.send(Stream & (if "/deny/" in path: Call.multiReplace(("NAME", "delete_file"), ("PATH", "a"))
                          else: Call.multiReplace(("NAME", "read_file"), ("PATH", "attached.txt"))) &
      "data: [DONE]\n\n")
  elif "/lines/" in path:
    client.send(Stream & "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"\\n  echo 1\\n  echo 2\"}}]}\n\n" & Done & Usage)
  else:
    # Split inside a UTF-8 character.
    client.send(Stream & Hello)
    sleep(5)
    client.send(World & Done & (if "/nousage/" in path: "data: [DONE]\n\n" else: Usage))

proc serve(server: FakeProvider) {.thread.} =
  let socket = newSocket()
  socket.setSockOpt(OptReuseAddr, true)
  socket.bindAddr(Port(0), "127.0.0.1")
  socket.listen()
  server.port = socket.getLocalAddr()[1]
  server.hits.store(0)
  while true:
    var client: Socket = nil
    socket.accept(client)
    if server.quit.load():
      client.close()
      break
    server.hits.atomicInc()
    try:
      var request = ""
      while "\r\n\r\n" notin request:
        let next = client.recv(1, timeout = 30_000)
        if next.len == 0: raise newException(IOError, "closed")  # Stopped before it had sent everything.
        request.add(next)
      for line in request.splitLines():
        if line.toLowerAscii().startsWith("content-length:"):
          let size = parseInt(line[15..^1].strip())
          if size > 0: request.add(client.recv(size, timeout = 30_000))
      server.log.send(request)
      server.answer(client, request)
    except CatchableError: discard  # Cancellation closes the connection.
    client.close()
  socket.close()

proc startProvider*(): FakeProvider =
  result = FakeProvider()
  result.hits.store(-1)
  result.log.open()
  createThread(result.worker, serve, result)
  while result.hits.load() < 0: sleep(1)

proc base*(server: FakeProvider, scenario: string): string =
  result = "http://127.0.0.1:" & $int(server.port) & "/" & scenario & "/v1"

proc requests*(server: FakeProvider): seq[string] =
  result = @[]
  while true:
    let item = server.log.tryRecv()
    if not item.dataAvailable: break
    result.add(item.msg)

proc stop*(server: FakeProvider) =
  server.quit.store(true)
  let wake = newSocket()
  try: wake.connect("127.0.0.1", server.port)
  except OSError: discard
  wake.close()
  joinThread(server.worker)
  server.log.close()
