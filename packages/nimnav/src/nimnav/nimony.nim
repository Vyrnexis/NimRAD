## Standalone Nimony (Nim 3) toolchain discovery, project detection, and
## `--def` / `--usages` CLI query helpers extracted from `foxoman/ned`.

import std/[os, osproc, strutils, monotimes, times]

type
  NimonyLocation* = object
    path*: string
    line*: int   ## 0-based line
    col*: int    ## 0-based byte column

var
  nimonyMemo = ("\x00", "", "") # (PATH, nimony exe, checkout root)
  nimonyLookedAt: MonoTime
  nimonyVerMemo = ("", "")      # (exe, version)

proc findNimonyToolchain*() =
  ## Locate `nimony` (on `PATH`, or in `~/nimony`, `~/src/nimony`, `~/.local/nimony`)
  ## and its checkout root (directory containing `lib/std/system.nim`).
  let path = getEnv("PATH")
  if nimonyMemo[0] == path and
      (nimonyMemo[1].len > 0 or (getMonoTime() - nimonyLookedAt).inMilliseconds < 10_000):
    return
  nimonyLookedAt = getMonoTime()
  var exe = findExe("nimony")
  if exe.len == 0:
    let home = getHomeDir()
    for c in [
      home / "nimony" / "bin" / "nimony",
      home / "src" / "nimony" / "bin" / "nimony",
      home / ".local" / "nimony" / "bin" / "nimony"
    ]:
      let cand = addFileExt(c, ExeExt)
      if fileExists(cand) and not fileExists(parentDir(parentDir(c)) / ".ned-not-working"):
        exe = cand
        break
  var root = ""
  if exe.len > 0:
    var real = exe
    try:
      real = expandFilename(exe)
    except CatchableError:
      discard
    let top = parentDir(parentDir(real))
    if fileExists(top / "lib" / "std" / "system.nim"):
      root = normalizedPath(top)
  nimonyMemo = (path, exe, root)

proc nimonyExe*(): string =
  ## Path to the `nimony` executable, or `""` when not installed.
  findNimonyToolchain()
  result = nimonyMemo[1]

proc nimonyRoot*(): string =
  ## Path to the Nimony checkout containing `lib/std/system.nim`, or `""`.
  findNimonyToolchain()
  result = nimonyMemo[2]

proc nimonyVersion*(): string =
  ## Version string from `<nimonyRoot>/doc/version.md`, or `""`.
  let e = nimonyExe()
  if e.len == 0:
    return ""
  if nimonyVerMemo[0] == e:
    return nimonyVerMemo[1]
  var v = ""
  let root = nimonyRoot()
  if root.len > 0:
    try:
      let w = readFile(root / "doc" / "version.md").splitWhitespace()
      if w.len > 0:
        v = w[0]
    except CatchableError:
      discard
  nimonyVerMemo = (e, v)
  result = v

proc detectNimonyMarker*(dir: string): string =
  ## Return the path of the Nimony project marker (`nimony.args`, `nimony.paths`,
  ## or `pnak.nif`) in `dir` or up to 3 parent directories, or `""` if none.
  if dir.len == 0:
    return ""
  var d = normalizedPath(dir)
  for _ in 0 .. 3:
    for n in ["nimony.args", "nimony.paths", "pnak.nif"]:
      let p = d / n
      if fileExists(p):
        return p
    let up = parentDir(d)
    if up.len == 0 or up == d:
      break
    d = up
  result = ""

proc isNimonyProject*(dir: string): bool =
  ## True when `dir` (or an ancestor up to 3 levels) contains a Nimony project marker.
  result = detectNimonyMarker(dir).len > 0

proc nimonyDefaultDefines*(): seq[string] =
  ## Compile-time defines active in a Nimony project.
  result = @["nimony", "nim3"]
  when defined(linux): result.add ["linux", "posix", "unix"]
  elif defined(macosx): result.add ["macosx", "posix", "unix", "bsd"]
  elif defined(windows): result.add ["windows", "win32"]
  when sizeof(int) == 8: result.add "cpu64"
  else: result.add "cpu32"

proc parseNimonyAnswerLines*(output, cwd: string): seq[NimonyLocation] =
  ## Parse `file(line, col)` lines returned by `nimony --def` or `nimony --usages`
  ## into 0-based `NimonyLocation` entries.
  result = @[]
  for raw in output.splitLines():
    let s = raw.strip()
    let lp = s.rfind('(')
    if lp <= 0 or not s.endsWith(')'):
      continue
    let inner = s[lp + 1 .. ^2]
    let parts = inner.split(',')
    if parts.len < 2:
      continue
    try:
      let line1 = parseInt(parts[0].strip())
      let col1 = parseInt(parts[1].strip())
      var p = s[0 ..< lp].strip()
      if p.len == 0:
        continue
      if not isAbsolute(p) and cwd.len > 0:
        p = normalizedPath(cwd / p)
      else:
        p = normalizedPath(p)
      result.add NimonyLocation(path: p, line: max(0, line1 - 1), col: max(0, col1 - 1))
    except ValueError:
      discard

proc queryNimonyCli*(what, filePath, projectDir: string, line, col: int): seq[NimonyLocation] =
  ## Run `nimony --<what>:file:line1:col1` (e.g. `what = "def"` or `"usages"`)
  ## synchronously and parse the returned locations. Returns `@[]` if `nimony` is
  ## not installed or the command fails.
  result = @[]
  let exe = nimonyExe()
  if exe.len == 0 or filePath.len == 0:
    return
  let cwd = if projectDir.len > 0: projectDir else: parentDir(filePath)
  let track = "--" & what & ":" & filePath & ":" & $(line + 1) & ":" & $(col + 1)
  try:
    let (outp, code) = execCmdEx(
      quoteShell(exe) & " " & quoteShell(track) & " " & quoteShell(filePath),
      workingDir = cwd
    )
    if code == 0:
      result = parseNimonyAnswerLines(outp, cwd)
  except CatchableError:
    result = @[]
