## MCP over a single newline-delimited local connection, serviced by the UI thread.
import std/[json, monotimes, strutils, times]
import nimvcl
import ./[aicontext, aimcp, aipanel, ideconfig, ideform, project]

const PairingMinutes = 3

type Phase = enum waiting, approved, ready

proc revokeMcp*(ide: IdeForm) =
  ## Revoke the connection before releasing the UI pump or project.
  if ide.mcpClient == nil: return
  ide.mcpClient.close()
  ide.mcpClient = nil
  if ide.mcpTimer != nil: ide.mcpTimer.free()  # None yet when opening failed halfway.
  ide.mcpTimer = nil
  ide.mcpProject = nil
  ide.mcpTrust = @[]
  ide.mcpRoot = ""
  ide.chat.showMcp("")

proc valid(ide: IdeForm, client: LocalClient): bool =
  result = client != nil and ide.mcpClient == client and ide.canRead() and
    ide.project == ide.mcpProject and ide.project.dir() == ide.mcpRoot and
    ide.settings.folderTrust == ide.mcpTrust

proc checkMcp*(ide: IdeForm) =
  ## Called also on preference and folder-trust changes outside the MCP pump.
  if ide.mcpClient != nil and not ide.valid(ide.mcpClient): ide.revokeMcp()

proc handle(ide: IdeForm, client: LocalClient, phase: var Phase, line: string) =
  let request = parseJson(line)
  let id = request{"id"}
  let meth = request{"method"}.getStr()
  let params = request{"params"}
  if request{"jsonrpc"}.getStr() != "2.0": raise newException(ValueError, "Invalid RPC")
  if id == nil:
    if meth == "notifications/initialized" and phase == approved: phase = ready
    return
  if id.kind notin {JString, JInt}: raise newException(ValueError, "Invalid ID")
  var reply = %*{"jsonrpc":"2.0","id":id}
  if meth == "initialize" and phase == waiting:
    let label = params{"clientInfo","name"}.getStr()
    if label.len notin 1..100: raise newException(ValueError, "Missing client")
    let details = client.peer & "\nSelf-reported client " & escape(label) &
      "\nRead project files, unsaved buffers, selection, forms and diagnostics in " &
      escape(ide.mcpRoot) & " until disconnected?\n" &
      "The client can retain or forward data. Verify the process before allowing access."
    if ide.askMcp == nil or not ide.askMcp(details):
      raise newException(ValueError, "Denied")
    ide.settings.refreshTrust(ide.settingsFile)
    if not ide.valid(client): raise newException(ValueError, "Revoked")
    phase = approved
    ide.chat.showMcp("Read access · " & client.peer & " · " & ide.mcpRoot)
    reply["result"] = %*{"protocolVersion":"2025-06-18","capabilities":{"tools":{}},
      "serverInfo":{"name":"NimRAD","version":AppVersion}}
  elif meth == "ping":
    reply["result"] = newJObject()
  elif phase == ready and meth == "tools/list":
    reply["result"] = %*{"tools":toolDefinitions()}
  elif phase == ready and meth == "tools/call":
    let value = ide.callTool(params{"name"}.getStr(), params{"arguments"})
    reply["result"] = %*{"isError":value.len == 0,"content":[{"type":"text",
      "text": (if value.len > 0: value else: "Denied or unavailable")}]}
  else:
    reply["error"] = %*{"code": -32601,"message":"Method unavailable"}
  if ide.valid(client): client.respond($reply)

proc toggleMcp*(ide: IdeForm) =
  ## The user opens a short pairing window. Approval is per connection.
  if ide.mcpClient != nil:
    ide.revokeMcp()
    return
  # Opening shows its instructions as the status, which would end a running request there.
  if not ide.canRead() or ide.chat == nil or ide.chat.isBusy(): return
  try:
    let client = listenLocal()
    ide.mcpClient = client
    ide.mcpProject = ide.project
    ide.mcpRoot = ide.project.dir()
    ide.mcpTrust = ide.settings.folderTrust
    # Single quotes suit bash, zsh and fish. The random path has no special characters.
    let command = "claude --strict-mcp-config --mcp-config '" & $(%*{"mcpServers": {"nimrad":
      {"command": "socat", "args": ["STDIO", "UNIX-CONNECT:" & client.path]}}}) & "'"
    ide.chat.showMcp(command)
    Application.clipboard = command
    ide.chat.setBusy(false, "Command copied. Run it in a terminal within " & $PairingMinutes &
      " minutes, then approve the request here.")
    var deadline = getMonoTime() + initDuration(minutes = PairingMinutes)
    var phase = waiting
    var pumping = false
    ide.mcpTimer = newTimer(nil, 40)
    ide.mcpTimer.onTimer = proc(timer: Timer) =
      # Approval is modal and can pump nested events, including disable or close.
      if pumping or ide.mcpClient != client: return
      pumping = true
      defer: pumping = false
      try:
        ide.settings.refreshTrust(ide.settingsFile)
        if not ide.valid(client) or (phase != ready and getMonoTime() > deadline):
          ide.revokeMcp()
          return
        let line = client.receive()
        if line.len > 0:
          let previous = phase
          ide.handle(client, phase, line)
          if previous == waiting and phase == approved:
            deadline = getMonoTime() + initDuration(seconds = 60)
      except CatchableError:
        if ide.mcpClient == client: ide.revokeMcp()
    ide.mcpTimer.enabled = true
  except CatchableError:
    ide.revokeMcp()
    ide.chat.refuse("Cannot start local MCP")
