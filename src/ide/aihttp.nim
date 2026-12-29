## Blocking exchanges for the request worker, never the UI thread. Each one owns
## a single child process. Keys and request bodies cross its stdin only, so they
## never appear in arguments, files or logs.

when defined(nimradNoAi):
  {.error: "AI-free builds must not import aihttp".}

import std/[atomics, monotimes, os, strutils, times]
import ./[apiprotocol, proctree]
when defined(windows): import std/winlean

type
  KeySource* = enum
    ksNone = "No key"
    ksEnvironment = "Environment"
    ksStore = "Credential store"

  Cancel* = object
    ## Both limits are checked every 20 ms while waiting.
    flag*: ptr Atomic[bool]
    deadline*: MonoTime

  Sink* = proc(data: string): bool {.closure, gcsafe.}
    ## Return false to stop reading and end the process.

  HttpResult* = object
    status*: int
    error*: string
    unbilled*: bool  ## The provider rejected the request or never received it.

const
  Service = "NimRAD AI"
  MaxResponse = 4 * 1024 * 1024
  MaxDialog = 16 * 1024 * 1024  # Agents repeat a reply in several forms.

proc expired(c: Cancel): bool =
  result = c.flag[].load() or getMonoTime() >= c.deadline

proc startTied(exe: string, args: seq[string], dir: string): PipedChild =
  ## On Linux the child also ends when NimRAD crashes or is killed. The signal is bound
  ## to the thread that starts it, here the request worker, which outlives the child.
  when defined(linux):
    const Tool = "/usr/bin/setpriv"
    let program = findLaunchExe(exe)
    # BusyBox has a setpriv without this option.
    if program.isAbsolute() and fileExists(Tool) and not symlinkExists(Tool):
      return startChildPiped(Tool, @["--pdeathsig", "TERM", "--", program] & args, dir)
  result = startChildPiped(exe, args, dir)

proc run(exe: string, args: seq[string], input: string, cancel: Cancel, sink: Sink): int =
  ## Exit code, or -1 when stopped by `cancel` or `sink`.
  result = -1
  if cancel.expired(): return
  var child = startTied(exe, args, "")
  var ended = false
  try:
    var sent = 0
    while sent < input.len:
      # A partial request must never look complete, so stdin stays open here.
      let n = if cancel.expired(): -1 else: child.offer(input, sent)
      if n < 0: return
      if n == 0: sleep(1)
      sent += n
    child.closeStdin()
    var buffer = newString(16384)
    while not cancel.expired():
      if not child.readable(20): continue
      let n = child.readSome(buffer)
      if n <= 0:
        ended = n == 0
        break
      if not sink(buffer[0..<n]): break
    # A child can close its output and keep running.
    while ended and not child.hasExited():
      if cancel.expired(): ended = false
      else: sleep(1)
  finally:
    if not ended: killTree(child)
    let code = child.waitChild()
    if ended: result = code

type
  Step* = enum
    stMore, stDone
    stKill  ## Done, but without time to save or finish anything.
    stLast  ## Done, except for an extra that may still come within two seconds.
  Talk* = proc(line: string, step: var Step): string {.closure, gcsafe.}
    ## Handle one output line. Returns text to write next.

proc converse*(exe: string, args: seq[string], dir, opening: string, cancel: Cancel,
               talk: Talk): string =
  ## Exchange lines with a program that stays open between messages. Returns an
  ## empty string once `talk` is done, and a reason otherwise. The process always ends here.
  result = "stopped"
  if cancel.expired(): return
  var child = startTied(exe, args, dir)
  var ended = false
  proc finish() =
    # The program saves its conversation while it shuts down, so give it time.
    child.closeStdin()
    var buffer = newString(16384)
    let last = getMonoTime() + initDuration(seconds = 5)
    while not ended and not cancel.expired() and getMonoTime() < last:
      if child.readable(20) and child.readSome(buffer) <= 0:
        while not ended and not cancel.expired() and getMonoTime() < last:
          ended = child.hasExited()
          if not ended: sleep(1)
        break
  try:
    var outgoing = opening
    var pending = ""
    var received, sent = 0
    var buffer = newString(16384)
    var extra = false
    var last = MonoTime()
    while not cancel.expired():
      if extra and getMonoTime() > last:
        finish()
        return ""
      if sent < outgoing.len:
        let n = child.offer(outgoing, sent)
        if n < 0: return (if extra: "" else: "closed")
        sent += n
        if n > 0: continue
      if not child.readable(if sent < outgoing.len: 1 else: 20): continue
      let n = child.readSome(buffer)
      if n <= 0:
        if extra: finish()
        return (if extra: "" else: "closed")
      received += n
      if received > MaxDialog: return "too large"
      pending.add(buffer[0..<n])
      var start = 0
      while true:
        let stop = pending.find('\n', start)
        if stop < 0: break
        var step = stMore
        let more = talk(pending[start..<stop], step)
        if step == stLast:
          if not extra: last = getMonoTime() + initDuration(seconds = 2)
          extra = true
        elif step != stMore:
          if step == stDone: finish()
          return ""
        if more.len > 0:
          outgoing = outgoing[sent..^1] & more
          sent = 0
        start = stop + 1
      if start > 0: pending = pending[start..^1]
      if pending.len > MaxResponse: return "too large"
  finally:
    if not ended: killTree(child)
    discard child.waitChild()

# --------------------------------------------------------------------- HTTP

func quoted(value: string): string =
  ## curl configuration string. A raw line break could start another option.
  if value.find({'\0', '\n', '\r'}) >= 0: raise newException(ValueError, "Invalid request text")
  result = "\"" & value.multiReplace(("\\", "\\\\"), ("\"", "\\\"")) & "\"\n"

func curlConfig*(url: string, headers: openArray[string], body: string, local: bool): string =
  ## Redirects stay off. A local request also ignores every configured proxy, so
  ## a failure cannot move its content to another host. The time limit only matters
  ## after a crash of NimRAD, because `Cancel` ends a request earlier.
  result = "silent\ninclude\nno-buffer\ngloboff\nsuppress-connect-headers\n" &
    "connect-timeout = 15\nmax-time = 660\nheader = \"Expect:\"\n" &
    "proto = " & quoted(if local: "=http,https" else: "=https") & "url = " & quoted(url)
  if local: result.add("noproxy = \"*\"\n")
  for header in headers: result.add("header = " & quoted(header))
  if body.len > 0: result.add("data-raw = " & quoted(body))

func describeStatus*(status: int, retryAfter, message: string): string =
  result = case status
    of 300..399: "Endpoint redirected the request. Enter its final address"
    of 401, 403: "Sign-in failed"
    of 402: "Provider billing problem"
    of 404: "Endpoint or model not found"
    of 429: "Rate or spending limit reached"
    of 500..599: "Provider unavailable"
    else: "Provider rejected the request"
  result.add(" (HTTP " & $status & ")")
  if retryAfter.len in 1..32: result.add(", retry after " & retryAfter)
  if message.len > 0: result.add(". " & message)

func describeExit(code: int): string =
  result = case code
    of 5, 6: "Cannot resolve the endpoint"
    of 7: "Cannot connect to the endpoint"
    of 28: "Connection timed out"
    of 35, 51, 58, 60, 77, 83, 90, 91: "Cannot verify a secure connection"
    else: "Connection failed (curl " & $code & ")"

proc fetch*(url: string, headers: openArray[string], body: string, local: bool,
            cancel: Cancel, sink: Sink): HttpResult =
  ## Passes only a successful body to `sink`. Never retries.
  result = HttpResult()
  var status = 0
  var head, failure, retryAfter = ""
  var received = 0
  var tooLarge, refused = false
  proc consume(data: string): bool =
    result = true
    received += data.len
    if received > MaxResponse:
      tooLarge = true
      return false
    var rest = data
    if status == 0:
      head.add(data)
      while true:
        let stop = head.find("\r\n\r\n")
        if stop < 0: return head.len <= 65536
        let lines = head[0..<stop].split("\r\n")
        let parts = lines[0].splitWhitespace()
        rest = head[stop + 4..^1]
        head = rest
        let code = if parts.len > 1 and parts[1].len == 3 and
                      parts[1].allCharsInSet(Digits): parseInt(parts[1]) else: 0
        if code == 0: return false
        if code < 200: continue  # Interim responses precede the real one.
        status = code
        for line in lines:
          if line.toLowerAscii().startsWith("retry-after:"): retryAfter = line[12..^1].strip()
        break
    if status == 200:
      if rest.len > 0 and not sink(rest):
        refused = true
        return false
    elif failure.len < 65536: failure.add(rest)
  let code = run(when defined(windows): getEnv("SystemRoot", r"C:\Windows") / "System32" / "curl.exe"
                 else: "curl", @["-q", "--config", "-"],
                 curlConfig(url, headers, body, local), cancel, consume)
  result.status = status
  if tooLarge: result.error = "Provider exceeded the 4 MiB response limit"
  elif refused: discard
  elif status notin [0, 200]:
    result.unbilled = true
    result.error = describeStatus(status, retryAfter, errorText(failure))
  elif cancel.expired(): result.error = "Request timed out"
  elif code != 0:
    result.unbilled = status == 0 and code in [5, 6, 7, 35, 51, 58, 60, 77, 83, 90, 91]
    result.error = describeExit(code)
  elif status == 0: result.error = "Endpoint did not answer with HTTP"

# -------------------------------------------------------------- credentials

when defined(windows):
  type Credential = object
    flags, kind: int32
    target, comment: WideCString
    written: FILETIME
    size: int32
    blob: pointer
    persist, count: int32
    attributes: pointer
    alias, user: WideCString

  proc credRead(target: WideCString, kind, flags: int32, item: ptr ptr Credential): WINBOOL
    {.stdcall, dynlib: "advapi32", importc: "CredReadW".}
  proc credWrite(item: ptr Credential, flags: int32): WINBOOL
    {.stdcall, dynlib: "advapi32", importc: "CredWriteW".}
  proc credDelete(target: WideCString, kind, flags: int32): WINBOOL
    {.stdcall, dynlib: "advapi32", importc: "CredDeleteW".}
  proc credFree(item: pointer) {.stdcall, dynlib: "advapi32", importc: "CredFree".}

  proc target(origin: string): WideCStringObj = newWideCString(Service & " " & origin)

  proc readStored(origin: string, cancel: Cancel): string =
    result = ""
    let name = target(origin)
    var item: ptr Credential = nil
    if credRead(name, 1, 0, addr item) == 0: return
    defer: credFree(item)
    if item.size in 1..2048 and item.blob != nil:
      result = newString(item.size)
      copyMem(addr result[0], item.blob, item.size)

  proc writeStored(origin, key: string, cancel: Cancel) =
    let name = target(origin)
    let user = newWideCString("NimRAD")
    if key.len == 0:
      discard credDelete(name, 1, 0)
      return
    # Generic credential, kept for this user on this computer.
    var item = Credential(kind: 1, target: name, user: user, size: int32(key.len),
      blob: unsafeAddr key[0], persist: 2)
    discard credWrite(addr item, 0)
else:
  const Tool = when defined(macosx): "security" else: "secret-tool"

  proc readStored(origin: string, cancel: Cancel): string =
    let args = when defined(macosx): @["find-generic-password", "-s", Service, "-a", origin, "-w"]
               else: @["lookup", "application", Service, "origin", origin]
    var output = ""
    let code = run(Tool, args, "", cancel, proc(data: string): bool =
      output.add(data)
      result = output.len <= 4096)
    result = if code == 0: output.strip() else: ""

  proc writeStored(origin, key: string, cancel: Cancel) =
    let ignore: Sink = proc(data: string): bool = true
    when defined(macosx):
      # Interactive mode reads the command, and with it the key, from stdin.
      let item = " -s \"" & Service & "\" -a \"" & origin & "\""
      let command = if key.len == 0: "delete-generic-password" & item
                    else: "add-generic-password -U" & item & " -w \"" & key & "\""
      discard run(Tool, @["-i"], command & "\n", cancel, ignore)
    elif true:
      let item = @["application", Service, "origin", origin]
      let args = if key.len == 0: @["clear"] & item
                 else: @["store", "--label=" & Service & " " & origin] & item
      discard run(Tool, args, key, cancel, ignore)

proc loadKey*(endpoint: Endpoint, source: KeySource, cancel: Cancel): string =
  ## Raise unless a usable key belongs to exactly this origin.
  result = ""
  case source
  of ksNone: return
  of ksEnvironment:
    let name = endpoint.envKey()
    if name.len > 0: result = getEnv(name).strip()
    if result.len == 0: raise newException(ValueError, "No environment key for this endpoint")
  of ksStore:
    result = readStored(endpoint.origin, cancel)
    if result.len == 0:
      raise newException(ValueError, "No stored key for " & endpoint.origin)
  if not validKey(result): raise newException(ValueError, "The key contains unsupported characters")

proc storeKey*(endpoint: Endpoint, key: string, cancel: Cancel): bool =
  ## An empty key removes the entry. Reading it back is the only proof of either.
  if key.len > 0 and not validKey(key): return false
  writeStored(endpoint.origin, key, cancel)
  result = not cancel.expired() and readStored(endpoint.origin, cancel) == key
