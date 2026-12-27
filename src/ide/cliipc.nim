## ide/cliipc.nim - `nimrad FILE` uses the window that already has the file.
##
## Every running IDE listens on 127.0.0.1 (ephemeral port, one worker thread)
## and writes `<config>/nimrad/cli/<pid>.json` with the port and a random
## token, readable by its user only. The `nimrad` command (`askRunningWindow`)
## sends each listed window one line of JSON
## `{"token","cmd":"open","path","line","col","activation"}` and gets one line
## back, `{"ok":true}` or `{"ok":false}`.
##
## A request never changes what is open: a window says yes only for a path that
## lies in its project or folder, so no folder is opened, no tool is started and
## no trust is asked on behalf of another process.
##
## The worker hands each request to the UI thread and waits for the decision.
## `waiting` holds the id of the request it still wants: the UI claims it, once
## its checks are done, and the worker withdraws it with a compare and swap, so
## exactly one of them wins and a withdrawn request can never open anything later.

import std/[algorithm, atomics, json, monotimes, net, os, strutils, sysrand, times]
import nimvcl
import ./[fileio, folderproject, ideeditors, ideform, project, recovery]
when defined(windows):
  import std/nativesockets
  proc allowSetForegroundWindow(pid: int32): int32 {.
    stdcall, dynlib: "user32", importc: "AllowSetForegroundWindow".}
else:
  import std/posix

const
  Loopback = "127.0.0.1"
  MaxRequest = 16 * 1024
  MaxActivation = 512
  ReadMs = 2000           ## a client has this long to send its line
  UiMs = 1500             ## the UI has this long to decide; less than `ExchangeMs`
  ConnectMs = 500
  ExchangeMs = 2000       ## the most the command spends on one window
  MaxWindows = 16
  MaxInfoBytes = 4096

type
  Location* = tuple[path: string, line, col: int]
    ## A command line file and where in it (1-based; `line` 0: not given).

  Holds = enum
    hNothing, hWorkspace, hFile

  Request = object
    id: int
    path: string
    line, col: int
    activation: string

  ServerArgs = object
    fd: SocketHandle
    token: string

var
  thread: Thread[ServerArgs]
  stopping: Atomic[bool]
  waiting: Atomic[int]      ## id of the request the worker waits for, 0 none
  answered: Atomic[int]     ## id * 2 + yes, of the last decision
  lastId: int               ## worker only
  window: IdeForm           ## UI thread only; nil when no server runs
  infoFile: string          ## UI thread only
  serverPort: Port          ## UI thread only

proc cliDir*(): string = getConfigDir() / "nimrad" / "cli"

# ---------------------------------------------------------------- arguments

proc number(s: string): int =
  ## The value of a string of digits, -1 for anything else. Huge numbers are
  ## capped (the editor clamps to the file anyway).
  if s.len == 0 or not s.allCharsInSet(Digits): return -1
  if s.len > 9: 999_999_999 else: parseInt(s)

proc splitLocation*(arg: string): Location =
  ## `path:12:5`, `path:12` or `path(12, 5)` (as Nim prints it) as the path and
  ## the position. A file that really has such a name wins.
  result = (arg, 0, 0)
  if fileExists(arg) or dirExists(arg): return
  if arg.endsWith(")"):
    let at = arg.rfind('(')
    if at > 0:
      let parts = arg[at + 1 ..< arg.high].split(',')
      let line = number(parts[0].strip)
      let col = if parts.len == 2: number(parts[1].strip) else: 1
      if parts.len <= 2 and line >= 0 and col >= 0:
        return (arg[0 ..< at], max(line, 1), max(col, 1))
  var path = arg
  var nums: seq[int] = @[]
  while nums.len < 2:
    let at = path.rfind(':')
    if at <= 0: break
    let n = number(path[at + 1 .. ^1])
    if n < 0: break
    nums.insert(n, 0)
    path.setLen(at)
    if fileExists(path): break
  # a single letter before the colon is a Windows drive, not a file
  if nums.len == 0 or (path.len == 1 and path[0] in Letters): return
  result = (path, max(nums[0], 1), if nums.len > 1: max(nums[1], 1) else: 1)

# ------------------------------------------------------------------ sockets

proc readable(fd: SocketHandle, ms: int): bool =
  when defined(posix):
    # not `select`: an IDE can have descriptors beyond FD_SETSIZE
    var p = TPollfd(fd: cint(fd), events: POLLIN)
    poll(addr p, 1, cint(ms)) > 0
  else:
    var fds = @[fd]
    selectRead(fds, ms) > 0

proc msLeft(deadline: MonoTime): int = int((deadline - getMonoTime()).inMilliseconds)

proc readLine(s: Socket, deadline: MonoTime, line: var string): bool =
  ## One line of at most `MaxRequest` bytes before `deadline` (the socket is
  ## unbuffered). The deadline is for the whole line, so a sender that trickles
  ## bytes gets no more time than a silent one.
  line = ""
  var buf = default(array[1024, char])
  while not stopping.load:
    let left = msLeft(deadline)
    if left <= 0: break
    if not readable(s.getFd, min(left, 100)): continue
    let n = s.recv(addr buf[0], buf.len)
    if n <= 0: break
    for i in 0 ..< n:
      if buf[i] == '\n': return true
      line.add buf[i]
    if line.len > MaxRequest: break
  false

# ------------------------------------------------------------------- the UI

proc holds(ide: IdeForm, path: string): Holds =
  ## Whether `path` is the open project or folder, or a file of it.
  result = hNothing
  let p = ide.project
  if p == nil: return
  if dirExists(path):
    if p.isFolder() and fileKey(p.rootDir) == fileKey(path): result = hWorkspace
  elif path.toLowerAscii.endsWith(ProjectExt) and not p.isFolder() and
      fileKey(p.filePath) == fileKey(path):
    result = hWorkspace
  elif fileExists(path):
    let inside =
      if p.isFolder(): resolveContainedPath(p.rootDir, path).len > 0
      else: p.unitOfFile(path).len > 0 or p.unitOfFormFile(path).len > 0
    if inside: result = hFile

proc deliver(r: Request) =
  if waiting.load != r.id: return                       # withdrawn
  var what = hNothing
  try:
    if window != nil: what = window.holds(r.path)
  except CatchableError: discard
  # behind a dialog the window can come to the front, but not change its tabs
  if what == hFile and modalActive(): what = hNothing
  # claimed only now: the checks can take long on a slow disk, and the command
  # may have given up and started a window of its own meanwhile
  var expected = r.id
  if not waiting.compareExchange(expected, 0): return
  # answered before opening: the command need not wait for a large file
  answered.store(r.id * 2 + ord(what != hNothing))
  if what == hNothing: return
  if what == hFile:
    if r.line > 0:
      discard window.jumpTo(r.path, r.line, r.col)
    else:
      window.recordNav()
      if window.openWorkspaceFile(r.path) != nil: window.recordNav()
  if window.windowState == wsMinimized: window.restore()
  window.bringToFront(r.activation)

# --------------------------------------------------------------- the server

proc askUi(client: Socket, r: sink Request): bool =
  # the command sends one line, so anything more to read means it has hung up
  # (it gave up waiting for its turn): then nothing may be opened
  if readable(client.getFd, 0): return false
  inc lastId
  let id = lastId
  r.id = id
  waiting.store(id)
  runOnUi(move r, deliver)
  let deadline = getMonoTime() + initDuration(milliseconds = UiMs)
  while answered.load div 2 != id:
    let gone = readable(client.getFd, 10)
    if gone or stopping.load or msLeft(deadline) <= 0:
      var expected = id
      if waiting.compareExchange(expected, 0) or stopping.load: return false
      sleep 1                # claimed: the answer follows at once
  answered.load mod 2 == 1

proc sameToken(a, b: string): bool =
  ## Takes the same time wherever the first difference is.
  if a.len != b.len: return false
  var diff = 0
  for i in 0 ..< a.len: diff = diff or (ord(a[i]) xor ord(b[i]))
  diff == 0

proc serve(client: Socket, token: string) =
  var line = ""
  if not client.readLine(getMonoTime() + initDuration(milliseconds = ReadMs), line): return
  var ok = false
  try:
    let j = parseJson(line)
    if j.kind == JObject:
      # no token, no reply: a stranger learns nothing
      if not sameToken(j{"token"}.getStr, token): return
      let path = j{"path"}.getStr
      if j{"cmd"}.getStr == "open" and path.isAbsolute and '\0' notin path:
        var activation = j{"activation"}.getStr
        if activation.len > MaxActivation: activation = ""
        ok = askUi(client, Request(path: path, line: j{"line"}.getInt, col: j{"col"}.getInt,
                                   activation: activation))
  except ValueError: discard            # not JSON
  client.send($(%*{"ok": ok}) & "\n")

proc worker(a: ServerArgs) {.thread.} =
  try:
    let server = newSocket(a.fd, buffered = false)
    defer: server.close()
    while not stopping.load:
      # `shutdownCliServer` connects to wake this; the timeout is a safety net
      if not readable(a.fd, 1000): continue
      var client: owned(Socket) = nil
      try:
        server.accept(client)           # not inherited by child processes
      except CatchableError:
        sleep 100                       # out of descriptors: do not spin
        continue
      try:
        if not stopping.load: serve(client, a.token)
      except CatchableError: discard    # this client only
      finally: client.close()
  except CatchableError: discard        # the IDE works without the server

proc newToken(): string =
  var bytes = default(array[32, byte])
  if not urandom(bytes): raise newException(OSError, "no random bytes")
  result = ""
  for b in bytes: result.add b.toHex.toLowerAscii

proc shutdownCliServer*() =
  ## Stops listening and removes this window's file (safe to call twice).
  if window == nil: return
  stopping.store(true)
  try:
    let wake = newSocket(buffered = false)
    defer: wake.close()
    wake.connect(Loopback, serverPort, ConnectMs)
  except CatchableError: discard
  joinThread(thread)
  stopping.store(false)
  waiting.store(0)
  discard tryRemoveFile(infoFile)
  window = nil

proc startCliServer*(ide: IdeForm, dir = cliDir()) =
  ## Lets later `nimrad` commands reach `ide`. Without loopback or a writable
  ## config folder nothing happens: the IDE works, commands start new windows.
  if window != nil: return
  var sock: owned(Socket) = nil
  try:
    let token = newToken()
    sock = newSocket(buffered = false)  # not inherited by child processes
    sock.bindAddr(Port(0), Loopback)
    sock.listen()
    serverPort = sock.getLocalAddr()[1]
    createDir(dir)
    when defined(posix):
      setFilePermissions(dir, {fpUserRead, fpUserWrite, fpUserExec})
    infoFile = dir / ($getCurrentProcessId() & ".json")
    let pid = getCurrentProcessId()
    writePrivateFile(infoFile, $(%*{"port": serverPort.int, "token": token, "pid": pid,
                                    "started": processToken(pid)}))
    createThread(thread, worker, ServerArgs(fd: sock.getFd, token: token))
    window = ide                        # the worker owns and closes the socket now
  except CatchableError:
    if sock != nil: sock.close()
    if infoFile.len > 0: discard tryRemoveFile(infoFile)

addShutdownHook(shutdownCliServer)

# --------------------------------------------------------------- the client

proc askRunningWindow*(path: string, line = 0, col = 0, activation = "",
                       dir = cliDir()): bool =
  ## Asks the running windows, newest first, to open `path` (absolute). True
  ## when one has it in its project or folder and did.
  var files: seq[tuple[time: times.Time, path: string]] = @[]
  try:
    for kind, f in walkDir(dir):
      if kind == pcFile and f.endsWith(".json"):
        try: files.add (getLastModificationTime(f), f)
        except OSError: discard         # that window just closed
  except OSError: return false
  files.sort(order = algorithm.SortOrder.Descending)
  for i in 0 ..< min(files.len, MaxWindows):
    let info = files[i].path
    try:
      if getFileSize(info) > MaxInfoBytes: continue
      let j = parseJson(readFile(info))
      let port = j{"port"}.getInt
      let pid = j{"pid"}.getInt
      let token = j{"token"}.getStr
      if port notin 1 .. 65535 or token.len == 0: continue
      if not processAlive(pid, j{"started"}.getStr):
        # left by a crash; another program may have the port by now
        discard tryRemoveFile(info)
        continue
      let deadline = getMonoTime() + initDuration(milliseconds = ExchangeMs)
      let sock = newSocket(buffered = false)
      defer: sock.close()
      try:
        sock.connect(Loopback, Port(port), ConnectMs)
      except OSError, TimeoutError:
        continue                        # busy: it keeps its file
      when defined(windows):
        # only the program the user just ran may hand the foreground over
        discard allowSetForegroundWindow(int32(pid))
      sock.send($(%*{"token": token, "cmd": "open", "path": path, "line": line, "col": col,
                     "activation": (if activation.len <= MaxActivation: activation else: "")}) & "\n")
      var reply = ""
      if sock.readLine(deadline, reply) and parseJson(reply){"ok"}.getBool:
        return true
    except CatchableError: discard      # try the next window
  false
