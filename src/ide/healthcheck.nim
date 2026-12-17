## Project health check: inspects the active Nim compiler, nimvcl source and
## version, SDL3 runtime libraries, configured formatter, language server, and
## the IDE's own version. Pure module (no UI imports); safe to call from tests
## or worker threads.
##
## `redactPaths` replaces the active project folder with `<project>`, the home
## folder with `~`, and any remaining path segments matching the username with
## `<user>` so reports can be shared safely in bug reports.

import std/[os, strutils]
import sdl3, sdl3_ttf, sdl3_image
import ./[proctree, toolchain, nimvclpath, formatter]

const
  DefaultProbeTimeoutMs* = 3_000
    ## Upper bound (ms) for each external `--version` probe.

type
  HealthStatus* = enum
    hsOk       ## Found and ready
    hsWarning  ## Usable with caveats (e.g. disabled in settings, or version probe failed)
    hsMissing  ## Required or configured tool/library was not found

  SettingsTarget* = enum
    hstNone           ## No settings page applies
    hstToolchain      ## Tools > Options > Toolchain & Lint
    hstLsp            ## Tools > Options > Code Insight & LSP
    hstProjectOptions ## Project > Options

  HealthCheckRow* = object
    name*: string            ## Component label (e.g. "Nim compiler", "nimvcl")
    status*: HealthStatus
    value*: string           ## Concise version or status summary
    detail*: string          ## Path, source kind, or actionable guidance
    settingsHint*: SettingsTarget

  HealthReport* = object
    rows*: seq[HealthCheckRow]
    projectDir*: string      ## Active project directory ("" when no project is open)
    osName*: string          ## Host OS and CPU architecture

  HealthInput* = object
    ## Inputs to `gatherHealth`. Defaults come from IDE settings and the open
    ## project; tests can supply fake or missing paths directly.
    appVersion*: string
    nimPath*: string = "nim"
    formatter*: string = "nimpretty"
    formatterExeOverride*: string
    lspEnabled*: bool = true
    lspPath*: string
    projectDir*: string
    nimvclSrcOverride*: string ## Non-empty skips `detectNimvclSrc()` (for tests)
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

proc classifyNimvclSource*(srcDir, envOverride: string): string =
  ## Labels whether `srcDir` comes from `$NIMVCL_SRC`, a nimble package, or a
  ## sibling/local checkout.
  if srcDir.len == 0: return ""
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

proc findLangServerExe*(configuredPath = ""): string =
  ## Resolves `nimlangserver`: explicit `configuredPath` (no fallback when
  ## specified), otherwise PATH, `$NIMBLE_DIR/bin`, and `~/.nimble/bin`.
  let cfg = configuredPath.strip
  if cfg.len > 0:
    if fileExists(cfg): return normalizedPath(absolutePath(cfg))
    if '/' notin cfg and '\\' notin cfg:
      return findExe(cfg)
    return ""
  result = findExe("nimlangserver")
  if result.len > 0: return
  var dirs: seq[string]
  let nimbleDir = getEnv("NIMBLE_DIR")
  if nimbleDir.len > 0: dirs.add nimbleDir / "bin"
  dirs.add getHomeDir() / ".nimble" / "bin"
  for d in dirs:
    let p = d / addFileExt("nimlangserver", ExeExt)
    if fileExists(p): return p

proc firstNonEmptyLine(s: string): string =
  for line in s.splitLines:
    let t = line.strip
    if t.len > 0: return t

proc probeVersion*(exe: string, args: openArray[string] = ["--version"],
                   timeoutMs = DefaultProbeTimeoutMs):
                   tuple[ok: bool, line: string, timedOut: bool] =
  ## Runs `exe` with `args` under `proctree.runChildCapture` and returns its
  ## first non-empty output line. Never raises.
  if exe.len == 0: return
  try:
    let r = runChildCapture(exe, args, getTempDir(), timeoutMs = max(timeoutMs, 100))
    result.timedOut = r.timedOut
    result.line = firstNonEmptyLine(r.output)
    result.ok = r.ok and r.exitCode == 0 and result.line.len > 0
  except CatchableError:
    discard

proc resolveConfiguredNim(nimPath: string): string =
  let p = nimPath.strip
  let isBare =
    when defined(windows):
      p.len == 0 or p.cmpIgnoreCase("nim") == 0 or p.cmpIgnoreCase("nim.exe") == 0
    else:
      p.len == 0 or p == "nim" or p == "nim.exe"
  if isBare:
    let resolved = resolveNimExe("nim")
    if fileExists(resolved): return resolved
    return findExe("nim")
  if fileExists(p): return normalizedPath(absolutePath(p))
  if '/' notin p and '\\' notin p:
    return findExe(p)
  ""

proc checkNimCompiler(input: HealthInput): HealthCheckRow =
  let exe = resolveConfiguredNim(input.nimPath)
  if exe.len == 0:
    return HealthCheckRow(
      name: "Nim compiler",
      status: hsMissing,
      value: "Not found",
      detail: "Configured path: " & (if input.nimPath.len > 0: input.nimPath else: "nim"),
      settingsHint: hstToolchain)
  let p = probeVersion(exe, ["--version"], input.timeoutMs)
  if p.ok:
    HealthCheckRow(
      name: "Nim compiler",
      status: hsOk,
      value: p.line,
      detail: exe,
      settingsHint: hstToolchain)
  elif p.timedOut:
    HealthCheckRow(
      name: "Nim compiler",
      status: hsWarning,
      value: "Version probe timed out",
      detail: exe,
      settingsHint: hstToolchain)
  else:
    HealthCheckRow(
      name: "Nim compiler",
      status: hsWarning,
      value: "Found (version unknown)",
      detail: exe,
      settingsHint: hstToolchain)

proc checkNimvcl(input: HealthInput): HealthCheckRow =
  let srcDir =
    if input.nimvclSrcOverride.len > 0:
      if isNimvclSrc(input.nimvclSrcOverride):
        normalizedPath(absolutePath(input.nimvclSrcOverride))
      else: ""
    else:
      detectNimvclSrc()
  if srcDir.len == 0:
    return HealthCheckRow(
      name: "nimvcl",
      status: hsMissing,
      value: "Not found",
      detail: NimvclNotFound,
      settingsHint: hstProjectOptions)
  let envVal = if input.nimvclSrcOverride.len > 0: "" else: getEnv("NIMVCL_SRC")
  let kind = classifyNimvclSource(srcDir, envVal)
  let ver = readNimbleVersion(srcDir)
  let val = if ver.len > 0: ver & " (" & kind & ")" else: kind
  HealthCheckRow(
    name: "nimvcl",
    status: hsOk,
    value: val,
    detail: srcDir,
    settingsHint: hstProjectOptions)

proc checkSdlLib(name: string, rawVer: cint): HealthCheckRow =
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

proc checkFormatter(input: HealthInput): HealthCheckRow =
  let kind = parseFormatterKind(input.formatter)
  if kind == fkNone:
    return HealthCheckRow(
      name: "Formatter",
      status: hsWarning,
      value: "Disabled",
      detail: "Select nimpretty or nph in Tools > Options > Toolchain & Lint",
      settingsHint: hstToolchain)
  let toolName = formatterName(kind)
  let exe =
    if input.formatterExeOverride.len > 0:
      if fileExists(input.formatterExeOverride):
        normalizedPath(absolutePath(input.formatterExeOverride))
      elif '/' notin input.formatterExeOverride and '\\' notin input.formatterExeOverride:
        findExe(input.formatterExeOverride)
      else: ""
    else:
      findFormatterExe(kind, cached = false)
  if exe.len == 0:
    return HealthCheckRow(
      name: "Formatter",
      status: hsMissing,
      value: toolName & " (not found)",
      detail: "Not found on PATH or in the Nim toolchain",
      settingsHint: hstToolchain)
  let p = probeVersion(exe, ["--version"], input.timeoutMs)
  if p.ok:
    let val = if toolName.toLowerAscii in p.line.toLowerAscii: p.line
              else: toolName & " " & p.line
    HealthCheckRow(
      name: "Formatter",
      status: hsOk,
      value: val,
      detail: exe,
      settingsHint: hstToolchain)
  elif p.timedOut:
    HealthCheckRow(
      name: "Formatter",
      status: hsWarning,
      value: toolName & " (version probe timed out)",
      detail: exe,
      settingsHint: hstToolchain)
  else:
    HealthCheckRow(
      name: "Formatter",
      status: hsOk,
      value: toolName,
      detail: exe,
      settingsHint: hstToolchain)

proc checkLangServer(input: HealthInput): HealthCheckRow =
  let exe = findLangServerExe(input.lspPath)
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
      if input.lspPath.strip.len > 0:
        "Configured path not found: " & input.lspPath.strip
      else:
        "Install nimlangserver or disable LSP in Tools > Options"
    return HealthCheckRow(
      name: "Language server",
      status: hsMissing,
      value: "Not found",
      detail: det,
      settingsHint: hstLsp)
  let p = probeVersion(exe, ["--version"], input.timeoutMs)
  if p.ok:
    HealthCheckRow(
      name: "Language server",
      status: hsOk,
      value: p.line,
      detail: exe,
      settingsHint: hstLsp)
  elif p.timedOut:
    HealthCheckRow(
      name: "Language server",
      status: hsWarning,
      value: "Version probe timed out",
      detail: exe,
      settingsHint: hstLsp)
  else:
    HealthCheckRow(
      name: "Language server",
      status: hsOk,
      value: "nimlangserver",
      detail: exe,
      settingsHint: hstLsp)

proc gatherHealth*(input: HealthInput): HealthReport =
  ## Collects all health check rows for the current IDE configuration.
  result.projectDir = input.projectDir
  result.osName = hostOS & " / " & hostCPU
  result.rows.add HealthCheckRow(
    name: "NimRAD",
    status: hsOk,
    value: (if input.appVersion.len > 0: input.appVersion else: "unknown"),
    detail: result.osName,
    settingsHint: hstNone)
  result.rows.add checkNimCompiler(input)
  result.rows.add checkNimvcl(input)
  result.rows.add checkSdlLib("SDL3", sdl3.getVersion())
  result.rows.add checkSdlLib("SDL3_ttf", sdl3_ttf.version())
  result.rows.add checkSdlLib("SDL3_image", sdl3_image.version())
  result.rows.add checkFormatter(input)
  result.rows.add checkLangServer(input)

proc healthSummary*(report: HealthReport): tuple[okCount, warnCount, missingCount: int, text: string] =
  ## Counts rows by status and produces a one-line summary.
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
    # Keep root drive prefix like "C:\" as "C:"? Actually keep "C:" if length becomes 2.
    result.setLen(result.len - 1)

proc isPathBoundaryAfter(s: string, idx: int): bool =
  idx >= s.len or s[idx] in {'/', '\\', ' ', '\t', '\r', '\n', ':', ';', ',', ')', ']', '}', '"', '\'', '`'}

proc isPathBoundaryBefore(s: string, idx: int): bool =
  idx <= 0 or s[idx - 1] in {' ', '\t', '\r', '\n', '(', '[', '{', '"', '\'', '`', '='}

proc isWindowsDrivePath(p: string): bool =
  p.len >= 2 and p[0] in {'a'..'z', 'A'..'Z'} and p[1] == ':'

proc charsMatchPath(a, b: char, ignoreCase: bool): bool =
  if a in {'/', '\\'} and b in {'/', '\\'}: return true
  if ignoreCase: a.toLowerAscii == b.toLowerAscii
  else: a == b

proc replacePathPrefix(s, target, replacement: string): string =
  ## Replaces occurrences of path `target` in `s` with `replacement`, matching
  ## `/` and `\` interchangeably and respecting path boundaries.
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

proc inferUsername(home: string): string =
  ## Extracts the username from `home` (last path segment) or OS environment.
  let clean = stripTrailingSeps(home)
  if clean.len > 0:
    let norm = clean.replace('\\', '/')
    let slash = norm.rfind('/')
    if slash >= 0 and slash + 1 < norm.len:
      let last = norm[slash + 1 .. ^1]
      if last.len >= 2 and last.toLowerAscii notin ["home", "users", "root"]:
        return last
  for envKey in ["USER", "USERNAME"]:
    let v = getEnv(envKey).strip
    if v.len >= 2: return v

proc redactUsernameInPaths(s, username: string): string =
  ## Replaces path segments matching `/<username>` or `\<username>` (bounded by
  ## separator or end-of-path) with `/<user>` or `\<user>`.
  if username.len < 2 or s.len < username.len + 1: return s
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

proc redactString*(s, home, projectDir: string, username = ""): string =
  ## Redacts `projectDir` -> `<project>`, `home` -> `~`, and any remaining
  ## path segments matching `username` (or inferred from `home`) -> `<user>`.
  result = s
  if result.len == 0: return
  let cleanProj = stripTrailingSeps(projectDir)
  let cleanHome = stripTrailingSeps(home)
  # Replace the longer path first (typically projectDir is inside home).
  if cleanProj.len >= cleanHome.len:
    if cleanProj.len > 0: result = replacePathPrefix(result, cleanProj, "<project>")
    if cleanHome.len > 0: result = replacePathPrefix(result, cleanHome, "~")
  else:
    if cleanHome.len > 0: result = replacePathPrefix(result, cleanHome, "~")
    if cleanProj.len > 0: result = replacePathPrefix(result, cleanProj, "<project>")
  let user = if username.len > 0: username else: inferUsername(cleanHome)
  if user.len >= 2:
    result = redactUsernameInPaths(result, user)

proc redactPaths*(report: HealthReport, home = getHomeDir(), projectDir = "",
                  username = ""): HealthReport =
  ## Returns a copy of `report` with local paths and usernames redacted.
  let effProj = if projectDir.len > 0: projectDir else: report.projectDir
  result.osName = report.osName
  result.projectDir =
    if effProj.len > 0: redactString(effProj, home, effProj, username)
    else: ""
  result.rows = newSeqOfCap[HealthCheckRow](report.rows.len)
  for r in report.rows:
    result.rows.add HealthCheckRow(
      name: r.name,
      status: r.status,
      value: redactString(r.value, home, effProj, username),
      detail: redactString(r.detail, home, effProj, username),
      settingsHint: r.settingsHint)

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

proc formatRedactedReport*(report: HealthReport, home = getHomeDir(),
                           projectDir = "", username = ""): string =
  ## Redacts local paths from `report` and formats it as Markdown.
  formatReport(redactPaths(report, home, projectDir, username))
