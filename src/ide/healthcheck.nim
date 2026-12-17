## Project health check: inspects the active Nim compiler, nimvcl source and
## version, SDL3 runtime libraries, configured formatter, language server, and
## the IDE's own version. Pure module (no UI imports); safe to call from tests
## or worker threads.
##
## `exportHealthReport` / `redactPaths` redact local paths structurally:
## paths under the project folder become `<project>/...`, paths under the home
## folder become `~/...`, standalone tool paths elsewhere become their file
## name, any other absolute path becomes `<path>`, and usernames are redacted.

import std/[os, strutils, atomics]
import sdl3, sdl3_ttf, sdl3_image
import ./[proctree, toolchain, nimvclpath, formatter]

const
  DefaultProbeTimeoutMs* = 3_000
    ## Upper bound (ms) for each external `--version` probe.

type
  HealthStatus* = enum
    hsOk       ## Found and ready
    hsWarning  ## Usable with caveats (disabled, timed out, or broken tool)
    hsMissing  ## Required or configured tool/library was not found

  SettingsTarget* = enum
    hstNone      ## No settings page applies
    hstToolchain ## Tools > Options > Toolchain & Lint
    hstLsp       ## Tools > Options > Code Insight & LSP

  ProbeOutcome* = enum
    poOk
    poLaunchError
    poNonZeroExit
    poTimedOut
    poCancelled
    poEmptyOutput

  ProbeResult* = object
    outcome*: ProbeOutcome
    line*: string
    exitCode*: int
    errorMsg*: string

  HealthCheckRow* = object
    name*: string            ## Component label (e.g. "Nim compiler", "nimvcl")
    status*: HealthStatus
    value*: string           ## Concise version or status summary
    detail*: string          ## Path, source kind, or actionable guidance
    settingsHint*: SettingsTarget
    isToolPath*: bool        ## True when `detail` is a standalone tool executable path

  HealthReport* = object
    rows*: seq[HealthCheckRow]
    projectDir*: string      ## Active project directory ("" when no project is open)
    osName*: string          ## Host OS and CPU architecture
    checking*: bool          ## True while background probes are still running

  HealthInput* = object
    ## Plain-value inputs to `gatherHealth` (safe to pass to a worker thread).
    appVersion*: string
    nimPath*: string = "nim"
    formatter*: string = "nimpretty"
    formatterExeOverride*: string
    lspEnabled*: bool = true
    lspPath*: string
    projectDir*: string
    projectNimvclPath*: string     ## Raw `project.nimvclPath` ("" = auto-detect)
    projectNimvclResolved*: string ## `project.resolve(project.nimvclPath)` resolved on UI thread
    envNimvclSrc*: string          ## `$NIMVCL_SRC` captured on UI thread
    nimvclSrcOverride*: string     ## Non-empty skips auto-detect (for tests)
    timeoutMs*: int = DefaultProbeTimeoutMs

proc statusLabel*(s: HealthStatus): string =
  ## Human-readable status label for tables and exported reports.
  case s
  of hsOk: "OK"
  of hsWarning: "Warning"
  of hsMissing: "Missing"

proc formatSdlVersion*(v: cint): string =
  ## Formats an SDL3 packed integer version (`major*1_000_000 + minor*1_000 + micro`).
  if v <= 0: return ""
  let major = v div 1_000_000
  let minor = (v div 1_000) mod 1_000
  let micro = v mod 1_000
  $major & "." & $minor & "." & $micro

proc parseNimbleVersion*(content: string): string =
  ## Extracts the `version = "..."` value from `.nimble` file text.
  for line in content.splitLines:
    let l = line.strip
    if l.startsWith("version"):
      let eq = l.find('=')
      if eq < 0: continue
      let lhs = l[0 ..< eq].strip
      if lhs != "version": continue
      let q1 = l.find('"', eq)
      let q2 = l.rfind('"')
      if q1 >= 0 and q2 > q1:
        return l[q1 + 1 ..< q2].strip

proc readNimbleVersion*(nimvclSrcDir: string): string =
  ## Reads the version from `nimvcl.nimble` next to or inside `nimvclSrcDir`.
  if nimvclSrcDir.len == 0: return ""
  for candidate in [nimvclSrcDir.parentDir / "nimvcl.nimble",
                    nimvclSrcDir / "nimvcl.nimble"]:
    if fileExists(candidate):
      try:
        let ver = parseNimbleVersion(readFile(candidate))
        if ver.len > 0: return ver
      except CatchableError:
        discard

proc classifyNimvclSource*(srcDir, envOverride: string,
                           isProjectOverride = false): string =
  ## Labels whether `srcDir` comes from a project override, `$NIMVCL_SRC`, a
  ## nimble package, or a sibling/local checkout.
  if srcDir.len == 0: return ""
  if isProjectOverride: return "project override"
  if envOverride.len > 0 and isNimvclSrc(envOverride):
    try:
      if normalizedPath(absolutePath(envOverride)) == normalizedPath(absolutePath(srcDir)):
        return "NIMVCL_SRC override"
    except CatchableError:
      discard
  let lower = srcDir.replace('\\', '/').toLowerAscii
  if "/.nimble/" in lower or "/pkgs/" in lower or "/pkgs2/" in lower:
    return "nimble package"
  "sibling checkout"

proc firstNonEmptyLine(s: string): string =
  for line in s.splitLines:
    let t = line.strip
    if t.len > 0: return t

proc probeVersion*(exe: string, args: openArray[string] = ["--version"],
                   timeoutMs = DefaultProbeTimeoutMs,
                   cancel: ptr Atomic[bool] = nil): ProbeResult {.gcsafe.} =
  ## Runs `exe` with `args` under `proctree.runChildCapture` and classifies
  ## success, launch failure, nonzero exit, timeout, cancellation, or empty output.
  if exe.len == 0:
    return ProbeResult(outcome: poLaunchError, errorMsg: "empty executable path")
  if cancel != nil and cancel[].load:
    return ProbeResult(outcome: poCancelled)
  try:
    let r = runChildCapture(exe, args, getTempDir(),
                            timeoutMs = max(timeoutMs, 100), cancel = cancel)
    result.exitCode = r.exitCode
    result.line = firstNonEmptyLine(r.output)
    if r.cancelled:
      result.outcome = poCancelled
    elif r.timedOut:
      result.outcome = poTimedOut
    elif not r.ok:
      result.outcome = poLaunchError
      result.errorMsg = "read failed"
    elif r.exitCode != 0:
      result.outcome = poNonZeroExit
    elif result.line.len == 0:
      result.outcome = poEmptyOutput
    else:
      result.outcome = poOk
  except CatchableError as e:
    result.outcome = poLaunchError
    result.errorMsg = e.msg

proc probeWarningText(toolLabel: string, p: ProbeResult): string =
  let prefix = if toolLabel.len > 0: toolLabel & " (" else: ""
  let suffix = if toolLabel.len > 0: ")" else: ""
  let reason =
    case p.outcome
    of poOk: ""
    of poTimedOut: "version probe timed out"
    of poCancelled: "cancelled"
    of poNonZeroExit: "exited with code " & $p.exitCode
    of poEmptyOutput: "no version output"
    of poLaunchError:
      if p.errorMsg.len > 0: "failed to run: " & p.errorMsg
      else: "failed to run"
  if toolLabel.len > 0: prefix & reason & suffix
  elif reason.len > 0: reason[0].toUpperAscii & reason[1 .. ^1]
  else: "Version check failed"

proc resolveConfiguredNim*(nimPath: string,
                           cancel: ptr Atomic[bool] = nil): string {.gcsafe.} =
  ## The compiler a build would launch for `nimPath` ("" = "nim"), resolved by
  ## the builder's `resolveNimExe` and the launcher's `findLaunchExe`; "" when
  ## the build could not start it.
  let p = nimPath.strip
  let found = findLaunchExe(resolveNimExe(if p.len == 0: "nim" else: p, cancel))
  if found.len > 0: result = absolutePath(found)

proc checkNimCompiler(input: HealthInput, cancel: ptr Atomic[bool]): HealthCheckRow {.gcsafe.} =
  let exe = resolveConfiguredNim(input.nimPath, cancel)
  if exe.len == 0:
    return HealthCheckRow(
      name: "Nim compiler",
      status: hsMissing,
      value: "Not found",
      detail: "Configured path: " & (if input.nimPath.strip.len > 0: input.nimPath.strip else: "nim"),
      settingsHint: hstToolchain)
  let p = probeVersion(exe, ["--version"], input.timeoutMs, cancel)
  if p.outcome == poOk:
    HealthCheckRow(
      name: "Nim compiler",
      status: hsOk,
      value: p.line,
      detail: exe,
      settingsHint: hstToolchain,
      isToolPath: true)
  else:
    HealthCheckRow(
      name: "Nim compiler",
      status: hsWarning,
      value: probeWarningText("", p),
      detail: exe,
      settingsHint: hstToolchain,
      isToolPath: true)

proc checkNimvcl(input: HealthInput, cancel: ptr Atomic[bool]): HealthCheckRow {.gcsafe.} =
  # 1. Explicit test override
  if input.nimvclSrcOverride.len > 0:
    if isNimvclSrc(input.nimvclSrcOverride):
      let srcDir = normalizedPath(absolutePath(input.nimvclSrcOverride))
      let kind = classifyNimvclSource(srcDir, "")
      let ver = readNimbleVersion(srcDir)
      return HealthCheckRow(
        name: "nimvcl",
        status: hsOk,
        value: (if ver.len > 0: ver & " (" & kind & ")" else: kind),
        detail: srcDir,
        settingsHint: hstNone)
    return HealthCheckRow(
      name: "nimvcl",
      status: hsMissing,
      value: "Not found",
      detail: "nimvcl.nim not found at: " & input.nimvclSrcOverride,
      settingsHint: hstNone)

  # 2. Project-level `nimvclPath` override (from `.nimproj`, matches `project.nimvclSrc`)
  if input.projectNimvclPath.strip.len > 0:
    let target =
      if input.projectNimvclResolved.len > 0: input.projectNimvclResolved
      else: input.projectNimvclPath.strip
    if isNimvclSrc(target):
      let srcDir = normalizedPath(absolutePath(target))
      let ver = readNimbleVersion(srcDir)
      return HealthCheckRow(
        name: "nimvcl",
        status: hsOk,
        value: (if ver.len > 0: ver & " (project override)" else: "project override"),
        detail: srcDir,
        settingsHint: hstNone)
    return HealthCheckRow(
      name: "nimvcl",
      status: hsMissing,
      value: "Invalid project override",
      detail: "nimvcl.nim not found at project nimvclPath: " & target,
      settingsHint: hstNone)

  # 3. Auto-detect without touching nimvclpath's UI-only cache
  let srcDir = resolveNimvclSrcBounded(input.envNimvclSrc, compiledAgainst,
                                       input.timeoutMs, cancel)
  if srcDir.len == 0:
    return HealthCheckRow(
      name: "nimvcl",
      status: hsMissing,
      value: "Not found",
      detail: "Install nimvcl with nimble, set NIMVCL_SRC, or set nimvclPath in .nimproj",
      settingsHint: hstNone)
  let kind = classifyNimvclSource(srcDir, input.envNimvclSrc)
  let ver = readNimbleVersion(srcDir)
  HealthCheckRow(
    name: "nimvcl",
    status: hsOk,
    value: (if ver.len > 0: ver & " (" & kind & ")" else: kind),
    detail: srcDir,
    settingsHint: hstNone)

proc checkSdlLib(name: string, rawVer: cint): HealthCheckRow {.gcsafe.} =
  let ver = formatSdlVersion(rawVer)
  if ver.len > 0:
    HealthCheckRow(
      name: name,
      status: hsOk,
      value: ver,
      detail: "Runtime library loaded",
      settingsHint: hstNone)
  else:
    HealthCheckRow(
      name: name,
      status: hsMissing,
      value: "Not loaded",
      detail: "Could not query runtime version",
      settingsHint: hstNone)

proc checkFormatter(input: HealthInput, cancel: ptr Atomic[bool]): HealthCheckRow {.gcsafe.} =
  let kind = parseFormatterKind(input.formatter)
  if kind == fkNone:
    return HealthCheckRow(
      name: "Formatter",
      status: hsWarning,
      value: "Disabled",
      detail: "Select nimpretty or nph in Tools > Options > Toolchain & Lint",
      settingsHint: hstToolchain)
  let toolName = formatterName(kind)
  let exe = resolveFormatterExe(kind, input.formatterExeOverride, cached = false,
                                cancel = cancel)
  if exe.len == 0:
    return HealthCheckRow(
      name: "Formatter",
      status: hsMissing,
      value: toolName & " (not found)",
      detail: "Not found on PATH or in the Nim toolchain",
      settingsHint: hstToolchain)
  let p = probeVersion(exe, ["--version"], input.timeoutMs, cancel)
  if p.outcome == poOk:
    let val = if toolName.toLowerAscii in p.line.toLowerAscii: p.line
              else: toolName & " " & p.line
    HealthCheckRow(
      name: "Formatter",
      status: hsOk,
      value: val,
      detail: exe,
      settingsHint: hstToolchain,
      isToolPath: true)
  else:
    HealthCheckRow(
      name: "Formatter",
      status: hsWarning,
      value: probeWarningText(toolName, p),
      detail: exe,
      settingsHint: hstToolchain,
      isToolPath: true)

proc checkLangServer(input: HealthInput, cancel: ptr Atomic[bool]): HealthCheckRow {.gcsafe.} =
  let cfgPath = input.lspPath.strip
  let exe = findNimLangServer(cfgPath, fallback = false)
  if not input.lspEnabled:
    let det = if exe.len > 0: "Found at " & exe else: "nimlangserver not installed"
    return HealthCheckRow(
      name: "Language server",
      status: hsWarning,
      value: "Disabled in settings",
      detail: det,
      settingsHint: hstLsp)
  if exe.len == 0:
    let det =
      if cfgPath.len > 0:
        "Configured path not found: " & cfgPath
      else:
        "Install nimlangserver or disable LSP in Tools > Options"
    return HealthCheckRow(
      name: "Language server",
      status: hsMissing,
      value: "Not found",
      detail: det,
      settingsHint: hstLsp)
  let p = probeVersion(exe, ["--version"], input.timeoutMs, cancel)
  if p.outcome == poOk:
    HealthCheckRow(
      name: "Language server",
      status: hsOk,
      value: p.line,
      detail: exe,
      settingsHint: hstLsp,
      isToolPath: true)
  else:
    HealthCheckRow(
      name: "Language server",
      status: hsWarning,
      value: probeWarningText("nimlangserver", p),
      detail: exe,
      settingsHint: hstLsp,
      isToolPath: true)

proc pendingHealthReport*(input: HealthInput): HealthReport =
  ## Fast in-process placeholder report shown immediately while external tool
  ## probes run on a worker thread.
  result.projectDir = input.projectDir
  result.osName = hostOS & " / " & hostCPU
  result.checking = true
  result.rows = @[
    HealthCheckRow(
      name: "NimRAD", status: hsOk,
      value: (if input.appVersion.len > 0: input.appVersion else: "unknown"),
      detail: result.osName, settingsHint: hstNone),
    HealthCheckRow(name: "Nim compiler", status: hsWarning, value: "Checking...",
                   detail: "", settingsHint: hstToolchain),
    HealthCheckRow(name: "nimvcl", status: hsWarning, value: "Checking...",
                   detail: "", settingsHint: hstNone),
    checkSdlLib("SDL3", sdl3.getVersion()),
    checkSdlLib("SDL3_ttf", sdl3_ttf.version()),
    checkSdlLib("SDL3_image", sdl3_image.version()),
    HealthCheckRow(name: "Formatter", status: hsWarning, value: "Checking...",
                   detail: "", settingsHint: hstToolchain),
    HealthCheckRow(name: "Language server", status: hsWarning, value: "Checking...",
                   detail: "", settingsHint: hstLsp)
  ]

proc failPendingRows*(report: var HealthReport, reason: string) =
  ## Turns the rows still `"Checking..."` into explicit failures.
  for r in report.rows.mitems:
    if r.value == "Checking...":
      r.status = hsWarning
      r.value = "Check failed"
      r.detail = reason
  report.checking = false

proc gatherHealth*(input: HealthInput,
                   cancel: ptr Atomic[bool] = nil): HealthReport {.gcsafe.} =
  ## Collects all health check rows for the current IDE configuration. Safe to
  ## call from a worker thread when `input` carries plain values from the UI thread.
  ## Once `cancel` turns true the remaining checks are skipped.
  result.projectDir = input.projectDir
  result.osName = hostOS & " / " & hostCPU
  result.checking = false
  result.rows.add HealthCheckRow(
    name: "NimRAD",
    status: hsOk,
    value: (if input.appVersion.len > 0: input.appVersion else: "unknown"),
    detail: result.osName,
    settingsHint: hstNone)
  template check(label: string, hint: SettingsTarget, row: HealthCheckRow) =
    if cancel != nil and cancel[].load:
      result.rows.add HealthCheckRow(name: label, status: hsWarning,
                                     value: "Cancelled", settingsHint: hint)
    else:
      result.rows.add row
  check("Nim compiler", hstToolchain, checkNimCompiler(input, cancel))
  check("nimvcl", hstNone, checkNimvcl(input, cancel))
  result.rows.add checkSdlLib("SDL3", sdl3.getVersion())
  result.rows.add checkSdlLib("SDL3_ttf", sdl3_ttf.version())
  result.rows.add checkSdlLib("SDL3_image", sdl3_image.version())
  check("Formatter", hstToolchain, checkFormatter(input, cancel))
  check("Language server", hstLsp, checkLangServer(input, cancel))

proc healthSummary*(report: HealthReport): tuple[okCount, warnCount, missingCount: int, text: string] =
  ## Counts rows by status and produces a one-line summary.
  if report.checking:
    return (0, 0, 0, "Checking environment...")
  for r in report.rows:
    case r.status
    of hsOk: inc result.okCount
    of hsWarning: inc result.warnCount
    of hsMissing: inc result.missingCount
  if result.warnCount == 0 and result.missingCount == 0:
    result.text = "All " & $result.okCount & " checks passed."
  else:
    var parts: seq[string]
    parts.add $result.okCount & " OK"
    if result.warnCount > 0:
      parts.add $result.warnCount & (if result.warnCount == 1: " warning" else: " warnings")
    if result.missingCount > 0:
      parts.add $result.missingCount & " missing"
    result.text = parts.join(", ") & "."

# ------------------------------------------------------------- redaction

proc stripTrailingSeps(p: string): string =
  result = p.strip
  while result.len > 1 and result[^1] in {'/', '\\'}:
    result.setLen(result.len - 1)

proc isPathBoundaryAfter(s: string, idx: int): bool =
  idx >= s.len or s[idx] in {'/', '\\', ' ', '\t', '\r', '\n', ':', ';', ',', ')', ']', '}', '"', '\'', '`'}

proc isPathBoundaryBefore(s: string, idx: int): bool =
  idx <= 0 or s[idx - 1] in {' ', '\t', '\r', '\n', '(', '[', '{', '"', '\'', '`', '=', ':', ',', ';'}

proc isIdentChar(c: char): bool =
  c in {'a'..'z', 'A'..'Z', '0'..'9', '_'}

proc isWindowsDriveAt(s: string, idx: int): bool =
  idx + 2 < s.len and s[idx] in {'a'..'z', 'A'..'Z'} and s[idx + 1] == ':' and
    s[idx + 2] in {'/', '\\'}

proc isWindowsDrivePath(p: string): bool =
  p.len >= 2 and p[0] in {'a'..'z', 'A'..'Z'} and p[1] == ':'

proc charsMatchPath(a, b: char, ignoreCase: bool): bool =
  if a in {'/', '\\'} and b in {'/', '\\'}: return true
  if ignoreCase: a.toLowerAscii == b.toLowerAscii
  else: a == b

proc replacePathPrefix(s, target, replacement: string): string =
  ## Replaces occurrences of path `target` in `s` with `replacement`, matching
  ## `/` and `\` interchangeably and respecting embedded path boundaries
  ## (whitespace, `=`, `:`, quotes, brackets).
  let clean = stripTrailingSeps(target)
  if clean.len == 0 or s.len < clean.len: return s
  let ignoreCase = isWindowsDrivePath(clean) or '\\' in clean
  var i = 0
  result = newStringOfCap(s.len)
  while i < s.len:
    if i + clean.len <= s.len and isPathBoundaryBefore(s, i) and
       isPathBoundaryAfter(s, i + clean.len):
      var matched = true
      for j in 0 ..< clean.len:
        if not charsMatchPath(s[i + j], clean[j], ignoreCase):
          matched = false
          break
      if matched:
        result.add replacement
        i += clean.len
        continue
    result.add s[i]
    inc i

proc isPathTokenChar(c: char): bool =
  c notin {' ', '\t', '\r', '\n', '"', '\'', '`', ')', ']', '}', ',', ';'}

proc replaceRemainingAbsolutePaths(s: string): string =
  ## Replaces any remaining absolute Unix (`/foo/...`), Windows drive (`C:\...`),
  ## or UNC (`\\host\...`) path tokens with `<path>`. Preserves URLs (`://`)
  ## and spaced slashes (`linux / amd64`).
  var i = 0
  result = newStringOfCap(s.len)
  while i < s.len:
    let atBoundary = isPathBoundaryBefore(s, i)
    var isAbs = false
    if atBoundary:
      if isWindowsDriveAt(s, i):
        isAbs = true
      elif i + 2 < s.len and s[i] == '\\' and s[i + 1] == '\\' and isPathTokenChar(s[i + 2]):
        isAbs = true
      elif s[i] == '/' and i + 1 < s.len and isPathTokenChar(s[i + 1]) and s[i + 1] != '/':
        # Do not match the `//` of `https://...`
        let isUrlSlash = i >= 1 and s[i - 1] == ':' and i + 1 < s.len and s[i + 1] == '/'
        if not isUrlSlash:
          isAbs = true
    if isAbs:
      var j = i + 1
      while j < s.len and isPathTokenChar(s[j]):
        inc j
      result.add "<path>"
      i = j
    else:
      result.add s[i]
      inc i

proc inferUsername(home: string): string =
  ## Extracts the username from `home` (last path segment) or OS environment.
  let clean = stripTrailingSeps(home)
  if clean.len > 0:
    let norm = clean.replace('\\', '/')
    let slash = norm.rfind('/')
    if slash >= 0 and slash + 1 < norm.len:
      let last = norm[slash + 1 .. ^1]
      if last.len >= 1 and last.toLowerAscii notin ["home", "users", "root"]:
        return last
  for envKey in ["USER", "USERNAME"]:
    let v = getEnv(envKey).strip
    if v.len >= 1: return v

proc redactUsernameInPaths(s, username: string): string =
  ## Replaces path segments `/<username>` or `\<username>` (including 1-char
  ## usernames) with `/<user>` or `\<user>`.
  if username.len == 0 or s.len < username.len + 1: return s
  let lowerUser = username.toLowerAscii
  var i = 0
  result = newStringOfCap(s.len)
  while i < s.len:
    if s[i] in {'/', '\\'} and i + 1 + username.len <= s.len and
       isPathBoundaryAfter(s, i + 1 + username.len):
      var matched = true
      for j in 0 ..< username.len:
        if s[i + 1 + j].toLowerAscii != lowerUser[j]:
          matched = false
          break
      if matched:
        result.add s[i]
        result.add "<user>"
        i += 1 + username.len
        continue
    result.add s[i]
    inc i

proc redactBareUsername(s, username: string): string =
  ## Replaces whole-word occurrences of `username` (when `username.len >= 3`)
  ## anywhere in `s` with `<user>`.
  if username.len < 3 or s.len < username.len: return s
  let lowerUser = username.toLowerAscii
  var i = 0
  result = newStringOfCap(s.len)
  while i < s.len:
    let beforeOk = i == 0 or not isIdentChar(s[i - 1])
    if beforeOk and i + username.len <= s.len and
       (i + username.len == s.len or not isIdentChar(s[i + username.len])):
      var matched = true
      for j in 0 ..< username.len:
        if s[i + j].toLowerAscii != lowerUser[j]:
          matched = false
          break
      if matched:
        result.add "<user>"
        i += username.len
        continue
    result.add s[i]
    inc i

proc isUnderDir(path, dir: string): bool =
  let cleanDir = stripTrailingSeps(dir)
  if cleanDir.len == 0 or path.len < cleanDir.len: return false
  let ignoreCase = isWindowsDrivePath(cleanDir) or '\\' in cleanDir
  for j in 0 ..< cleanDir.len:
    if not charsMatchPath(path[j], cleanDir[j], ignoreCase): return false
  path.len == cleanDir.len or path[cleanDir.len] in {'/', '\\'}

proc isStandaloneAbsPath(s: string): bool =
  if s.len == 0: return false
  if s[0] == '/': return s.len > 1 and s[1] != '/'
  if isWindowsDriveAt(s, 0): return true
  s.len > 2 and s[0] == '\\' and s[1] == '\\'

proc baseNameAnySlash(p: string): string =
  let norm = p.replace('\\', '/')
  let idx = norm.rfind('/')
  if idx >= 0 and idx + 1 < norm.len: norm[idx + 1 .. ^1] else: norm

proc redactString*(s, home, projectDir: string, username = ""): string =
  ## Structurally redacts local paths and usernames from `s`:
  ## 1. `projectDir` -> `<project>` and `home` -> `~` (including after `=`, `:`, quotes).
  ## 2. Any other absolute path -> `<path>`.
  ## 3. Path segments matching `username` (any length) -> `<user>`.
  ## 4. Whole-word bare `username` (length >= 3) -> `<user>`.
  result = s
  if result.len == 0: return
  let cleanProj = stripTrailingSeps(projectDir)
  let cleanHome = stripTrailingSeps(home)
  if cleanProj.len >= cleanHome.len:
    if cleanProj.len > 0: result = replacePathPrefix(result, cleanProj, "<project>")
    if cleanHome.len > 0: result = replacePathPrefix(result, cleanHome, "~")
  else:
    if cleanHome.len > 0: result = replacePathPrefix(result, cleanHome, "~")
    if cleanProj.len > 0: result = replacePathPrefix(result, cleanProj, "<project>")
  result = replaceRemainingAbsolutePaths(result)
  let user = if username.len > 0: username else: inferUsername(cleanHome)
  if user.len >= 1:
    result = redactUsernameInPaths(result, user)
  if user.len >= 3:
    result = redactBareUsername(result, user)

proc redactDetail(r: HealthCheckRow, home, projectDir, username: string): string =
  ## Structurally redacts `r.detail`: standalone tool paths outside `home` and
  ## `projectDir` are reduced to their file name; all other text uses `redactString`.
  if r.isToolPath and isStandaloneAbsPath(r.detail):
    if isUnderDir(r.detail, projectDir) or isUnderDir(r.detail, home):
      return redactString(r.detail, home, projectDir, username)
    return redactString(baseNameAnySlash(r.detail), home, projectDir, username)
  redactString(r.detail, home, projectDir, username)

proc redactPaths*(report: HealthReport, home = getHomeDir(), projectDir = "",
                  username = ""): HealthReport =
  ## Returns a copy of `report` with local paths and usernames structurally
  ## redacted and version values restricted to their first line.
  let effProj = if projectDir.len > 0: projectDir else: report.projectDir
  result.osName = report.osName
  result.checking = report.checking
  result.projectDir =
    if effProj.len > 0: redactString(effProj, home, effProj, username)
    else: ""
  result.rows = newSeqOfCap[HealthCheckRow](report.rows.len)
  for r in report.rows:
    result.rows.add HealthCheckRow(
      name: r.name,
      status: r.status,
      value: redactString(firstNonEmptyLine(r.value), home, effProj, username),
      detail: redactDetail(r, home, effProj, username),
      settingsHint: r.settingsHint,
      isToolPath: r.isToolPath)

proc formatReport*(report: HealthReport): string =
  ## Formats `report` as Markdown suitable for clipboard sharing or saving.
  var lines: seq[string]
  lines.add "# NimRAD Project Health Check"
  lines.add ""
  let summary = healthSummary(report)
  lines.add "Summary: " & summary.text
  if report.osName.len > 0:
    lines.add "Platform: " & report.osName
  if report.projectDir.len > 0:
    lines.add "Project: `" & report.projectDir & "`"
  lines.add ""
  for r in report.rows:
    var line = "- **" & r.name & "**: " & statusLabel(r.status) & " — " & r.value
    if r.detail.len > 0:
      line.add " (`" & r.detail & "`)"
    lines.add line
  lines.join("\n") & "\n"

proc exportHealthReport*(report: HealthReport, home = getHomeDir(),
                         projectDir = "", username = ""): string =
  ## Single export entry point used by both Copy Report and Save Report.
  formatReport(redactPaths(report, home, projectDir, username))

proc formatRedactedReport*(report: HealthReport, home = getHomeDir(),
                           projectDir = "", username = ""): string =
  ## Alias for `exportHealthReport`.
  exportHealthReport(report, home, projectDir, username)
