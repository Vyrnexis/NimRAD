## The user's own Antigravity CLI, run as an ACP agent inside Bubblewrap.
##
## Unlike Claude Code, `agy` cannot prove that its tools are off: an agent file
## it does not understand brings all of them back without a word. So it gets a
## private home, no view of the project and no desktop bus. Without a bus it
## keeps its sign-in in that home, and NimRAD never reads it.

when defined(nimradNoAi):
  {.error: "AI-free builds must not import antigravity".}

import std/[os, strutils]
import ./[acpprotocol, apiprotocol]

const
  Account* = "your Google account"
  NotSignedIn* = "Antigravity is not signed in. Choose Connect in Settings to sign in with Google."
  HarmlessTool* = "manage_task"  ## Always offered. It only lists background tasks.
  AgentFile = "---\nname: nimrad\ndescription: Answers inside NimRAD without tools.\n" &
    "excludeDefaultComponents: true\nsubagent: false\n---\n" & AgentPrompt & "\n"
  Opener = """#!/bin/sh
# The sandbox has no browser. NimRAD picks this link up and opens it.
printf '%s\n' "$1" > "$HOME/link.new" && mv "$HOME/link.new" "$HOME/link"
"""

proc put(path, text: string) =
  ## Leaves a good file alone, so another NimRAD never sees it half written.
  if not fileExists(path) or readFile(path) != text: writeFile(path, text)

proc prepareAntigravity*(folder: string) =
  ## Checked before every run, and read-only inside the sandbox. Raises OSError or IOError.
  createDir(folder)
  setFilePermissions(folder, {fpUserRead, fpUserWrite, fpUserExec})
  createDir(folder / "home" / ".gemini" / "config")
  createDir(folder / "work" / ".agents" / "agents")
  createDir(folder / "bin")
  put(folder / "work" / ".agents" / "agents" / "nimrad.md", AgentFile)
  put(folder / "bin" / "xdg-open", Opener)
  setFilePermissions(folder / "bin" / "xdg-open", {fpUserRead, fpUserWrite, fpUserExec})
  removeFile(folder / "home" / "link")

proc antigravityArgs*(folder, program: string): seq[string] =
  ## Arguments for `bwrap`. The network stays, because the model is remote.
  result = @["--unshare-all", "--share-net", "--new-session", "--die-with-parent",
    "--ro-bind", "/usr", "/usr", "--symlink", "usr/bin", "/bin", "--symlink", "usr/lib", "/lib",
    "--symlink", "usr/lib64", "/lib64", "--ro-bind", "/etc", "/etc"]
  let names = try: expandFilename("/etc/resolv.conf") except OSError: ""
  if names.len > 0 and not names.startsWith("/etc/"): result.add(["--ro-bind", names, names])
  result.add(["--dev", "/dev", "--proc", "/proc", "--tmpfs", "/tmp",
    "--ro-bind", expandFilename(program), "/run/agy", "--ro-bind", folder / "bin", "/run/open",
    "--bind", folder / "home", "/home/u",
    # Personal rules, hooks and MCP servers would come from here.
    "--tmpfs", "/home/u/.gemini/config",
    "--ro-bind", folder / "work", "/home/w", "--chdir", "/home/w", "--clearenv",
    "--setenv", "HOME", "/home/u", "--setenv", "PATH", "/run/open:/usr/bin",
    "--setenv", "DISPLAY", ":0",  # It opens no browser without one. No display is reachable.
    "/run/agy", "acp", "--agent", "nimrad", "--disable-telemetry"])

proc antigravityOptions*(task: AgentTask, signIn, signOut: bool): AcpOptions =
  result = AcpOptions(cwd: "/home/w", session: task.session, pictures: task.pictures, signIn: signIn, signOut: signOut,
    onlyTool: HarmlessTool)

proc takeSignInLink*(folder: string): string =
  ## Empty until the program wants a browser. Only its own page or Google's is accepted.
  result = ""
  let path = folder / "home" / "link"
  if not fileExists(path) or symlinkExists(path): return
  try:
    if getFileSize(path) > 4096: return
    let link = readFile(path).strip()
    removeFile(path)
    # "@" could hide another host behind an address that looks local.
    if not link.allCharsInSet({'!'..'~'} - {'@', '\\'}): return
    for start in ["http://127.0.0.1:", "http://localhost:", "https://accounts.google.com/",
                  "https://antigravity.google/"]:
      if link.startsWith(start): result = link
  except CatchableError: discard

func agentModels*(config: AcpConfig): seq[ApiModel] =
  ## Effort levels depend on the model, and only the variants tell which it has.
  result = @[]
  for model in config.models:
    if result.len >= 100: break
    var item = ApiModel(id: model.id, name: model.name, priceIn: -1, priceOut: -1,
                        vision: if config.images: viYes else: viNo)
    for variant in config.variants:
      if not variant.startsWith(model.id & "-"): continue
      let effort = variant[model.id.len + 1 .. ^1]
      if effort.len > 0 and effort.allCharsInSet(Letters): item.efforts.add(effort)
    result.add(item)
