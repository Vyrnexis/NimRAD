## One explicit, single-use Linux Unix socket. No worker or public listener.
when defined(linux):
  import std/[nativesockets, os, posix, strutils, tempfiles]

  let PeerCred {.importc: "SO_PEERCRED", header: "<sys/socket.h>".}: cint

  type
    LocalClient* = ref object
      path*: string
      peer*: string
      fd: SocketHandle
      incoming, outgoing: string
    Credentials = object
      pid: Pid
      uid: Uid
      gid: Gid

  proc close*(client: LocalClient) =
    ## Drop any pending bytes. Never remove anything else in the temporary directory.
    if client.fd != osInvalidSocket:
      nativesockets.close(client.fd)
      client.fd = osInvalidSocket
    if client.path.len > 0:
      discard unlink(client.path.cstring)
      discard rmdir(parentDir(client.path).cstring)
      client.path = ""

  proc listenLocal*(): LocalClient =
    ## Private 0700 directory, never a project-controlled temporary path.
    result = LocalClient(fd: createNativeSocket(posix.AF_UNIX, posix.SOCK_STREAM, 0))
    if result.fd == osInvalidSocket: raiseOSError(osLastError())
    try:
      result.fd.setBlocking(false)
      result.path = createTempDir("nimrad-", "", "/tmp") / "mcp"
      var address = makeUnixAddr(result.path)
      if posix.bindSocket(result.fd, cast[ptr SockAddr](addr address),
          SockLen(sizeof(address))) != 0 or posix.listen(result.fd, 1) != 0:
        raiseOSError(osLastError())
    except CatchableError:
      result.close()
      raise

  proc acceptPeer(client: LocalClient) =
    let fd = accept4(client.fd, nil, nil, SOCK_CLOEXEC)
    if fd == osInvalidSocket:
      if errno != EAGAIN: raiseOSError(osLastError())
      return
    client.close()
    client.fd = fd
    fd.setBlocking(false)
    var cred = Credentials()
    var size = SockLen(sizeof(cred))
    if getsockopt(fd, SOL_SOCKET, PeerCred, addr cred, addr size) != 0 or
        size != SockLen(sizeof(cred)) or cred.uid != geteuid() or cred.pid <= 0:
      raise newException(IOError, "Unknown local peer")
    let exe = expandSymlink("/proc/" & $cred.pid & "/exe")
    client.peer = "PID " & $cred.pid & " " & escape(exe)

  proc receive*(client: LocalClient): string =
    ## One bounded line per UI tick, with backpressure on partial writes.
    result = ""
    if client.peer.len == 0:
      client.acceptPeer()
      return
    if client.outgoing.len > 0:
      let n = posix.send(client.fd, addr client.outgoing[0], client.outgoing.len, MSG_NOSIGNAL)
      if n > 0: client.outgoing = client.outgoing[n..^1]
      elif n == 0 or errno != EAGAIN: raise newException(IOError, "Disconnected")
      return
    var data = default(array[4096, char])
    let n = posix.recv(client.fd, addr data[0], data.len, 0)
    if n == 0 or (n < 0 and errno != EAGAIN): raise newException(IOError, "Disconnected")
    if n > 0:
      for i in 0..<n: client.incoming.add(data[i])
    if client.incoming.len > 16384: raise newException(IOError, "Request too large")
    let stop = client.incoming.find('\n')
    if stop >= 0:
      result = client.incoming[0..<stop]
      client.incoming = client.incoming[stop + 1..^1]

  proc respond*(client: LocalClient, line: string) =
    ## Only queue a reply for the still-authorised connection.
    client.outgoing = line & "\n"
