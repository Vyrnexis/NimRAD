## Project health check: inspects the active Nim compiler, nimvcl source and
## version, SDL3 runtime libraries, configured formatter, language server, and
## the IDE's own version. Pure module (no UI imports); safe to call from tests
## or worker threads.
##
## A row holds local detail for the dialog (`value`, `detail`) and structured
## fields for sharing. `exportHealthReport` builds its text from the latter
## only, never from free text: fixed sentences filled with a version number and
## a categorised path (`<project>/rel`, `<home>/…/name`, `<path>/name`).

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

  HealthComponent* = enum
    hcIde, hcNim, hcNimvcl, hcSdl, hcSdlTtf, hcSdlImage, hcFormatter, hcLangServer

  HealthNote* = enum
    ## What a row says in the exported report.
    hnReady, hnChecking, hnNotFound, hnNotLoaded, hnInvalidOverride, hnDisabled,
    hnTimedOut, hnCancelled, hnExitCode, hnNoOutput, hnLaunchFailed, hnCheckFailed

  NimvclSource* = enum
    nsNone, nsProjectOverride, nsEnvOverride, nsNimblePackage, nsSiblingCheckout

  HealthCheckRow* = object
    name*: string            ## Component label (e.g. "Nim compiler", "nimvcl")
    status*: HealthStatus
    value*: string           ## Concise version or status summary (local display)
    detail*: string          ## Path or actionable guidance (local display)
    settingsHint*: SettingsTarget
    # the structured fields the exported report is built from
    component*: HealthComponent
    note*: HealthNote
    version*: string         ## Version output; only its version number is exported
    path*: string            ## Local file; exported as a category and file name
    exitCode*: int           ## For `hnExitCode`
    source*: NimvclSource    ## Where nimvcl came from
    formatter*: FormatterKind

  HealthReport* = object
    rows*: seq[HealthCheckRow]
    projectDir*: string      ## Active project directory ("" when no project is open)
    osName*: string          ## Host OS and CPU architecture
    checking*: bool          ## True while background probes are still running
    incomplete*: bool        ## True when the check stopped before finishing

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

const ComponentNames: array[HealthComponent, string] = [
  "NimRAD", "Nim compiler", "nimvcl", "SDL3", "SDL3_ttf", "SDL3_image",
  "Formatter", "Language server"]

proc newRow(component: HealthComponent, status: HealthStatus, note: HealthNote,
            value: string, detail = "", hint = hstNone): HealthCheckRow =
  HealthCheckRow(name: ComponentNames[component], component: component,
                 status: status, note: note, value: value, detail: detail,
                 settingsHint: hint)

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
      let q2 = l.find('"', q1 + 1)         # a comment after it may have quotes too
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

proc nimvclSourceKind*(srcDir, envOverride: string,
                       isProjectOverride = false): NimvclSource =
  ## Whether `srcDir` comes from a project override, `$NIMVCL_SRC`, a nimble
  ## package, or a sibling/local checkout.
  if srcDir.len == 0: return nsNone
  if isProjectOverride: return nsProjectOverride
  if envOverride.len > 0 and isNimvclSrc(envOverride):
    try:
      if normalizedPath(absolutePath(envOverride)) == normalizedPath(absolutePath(srcDir)):
        return nsEnvOverride
    except CatchableError:
      discard
  let lower = srcDir.replace('\\', '/').toLowerAscii
  if "/.nimble/" in lower or "/pkgs/" in lower or "/pkgs2/" in lower:
    return nsNimblePackage
  nsSiblingCheckout

proc sourceLabel(s: NimvclSource): string =
  case s
  of nsNone: ""
  of nsProjectOverride: "project override"
  of nsEnvOverride: "NIMVCL_SRC override"
  of nsNimblePackage: "nimble package"
  of nsSiblingCheckout: "sibling checkout"

proc classifyNimvclSource*(srcDir, envOverride: string,
                           isProjectOverride = false): string =
  ## The label of `nimvclSourceKind`.
  sourceLabel(nimvclSourceKind(srcDir, envOverride, isProjectOverride))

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

proc probeNote(p: ProbeResult): HealthNote =
  case p.outcome
  of poOk: hnReady
  of poLaunchError: hnLaunchFailed
  of poNonZeroExit: hnExitCode
  of poTimedOut: hnTimedOut
  of poCancelled: hnCancelled
  of poEmptyOutput: hnNoOutput

proc probedRow(component: HealthComponent, exe: string, p: ProbeResult,
               value: string, hint: SettingsTarget): HealthCheckRow =
  ## The row of a tool at `exe` that was asked for its version.
  result = newRow(component, (if p.outcome == poOk: hsOk else: hsWarning),
                  probeNote(p), value, exe, hint)
  result.path = exe
  result.exitCode = p.exitCode
  if p.outcome == poOk: result.version = p.line

proc checkNimCompiler(input: HealthInput, cancel: ptr Atomic[bool]): HealthCheckRow {.gcsafe.} =
  let exe = resolveConfiguredNim(input.nimPath, cancel)
  if exe.len == 0:
    let cfg = input.nimPath.strip
    result = newRow(hcNim, hsMissing, hnNotFound, "Not found",
                    "Configured path: " & (if cfg.len > 0: cfg else: "nim"), hstToolchain)
    result.path = cfg
    return
  let p = probeVersion(exe, ["--version"], input.timeoutMs, cancel)
  probedRow(hcNim, exe, p,
            (if p.outcome == poOk: p.line else: probeWarningText("", p)), hstToolchain)

proc foundNimvcl(srcDir: string, kind: NimvclSource): HealthCheckRow {.gcsafe.} =
  let ver = readNimbleVersion(srcDir)
  let label = sourceLabel(kind)
  result = newRow(hcNimvcl, hsOk, hnReady,
                  (if ver.len > 0: ver & " (" & label & ")" else: label), srcDir)
  result.source = kind
  result.version = ver
  result.path = srcDir / "nimvcl.nim"

proc missingNimvcl(note: HealthNote, value, detail, srcDir: string): HealthCheckRow =
  result = newRow(hcNimvcl, hsMissing, note, value, detail)
  if srcDir.len > 0: result.path = srcDir / "nimvcl.nim"

proc checkNimvcl(input: HealthInput, cancel: ptr Atomic[bool]): HealthCheckRow {.gcsafe.} =
  # 1. Explicit test override
  if input.nimvclSrcOverride.len > 0:
    if isNimvclSrc(input.nimvclSrcOverride):
      let srcDir = normalizedPath(absolutePath(input.nimvclSrcOverride))
      return foundNimvcl(srcDir, nimvclSourceKind(srcDir, ""))
    return missingNimvcl(hnNotFound, "Not found",
      "nimvcl.nim not found at: " & input.nimvclSrcOverride, input.nimvclSrcOverride)

  # 2. Project-level `nimvclPath` override (from `.nimproj`, matches `project.nimvclSrc`)
  if input.projectNimvclPath.strip.len > 0:
    let target =
      if input.projectNimvclResolved.len > 0: input.projectNimvclResolved
      else: input.projectNimvclPath.strip
    if isNimvclSrc(target):
      return foundNimvcl(normalizedPath(absolutePath(target)), nsProjectOverride)
    result = missingNimvcl(hnInvalidOverride, "Invalid project override",
      "nimvcl.nim not found at project nimvclPath: " & target, target)
    result.source = nsProjectOverride
    return

  # 3. Auto-detect without touching nimvclpath's UI-only cache
  let srcDir = resolveNimvclSrcBounded(input.envNimvclSrc, compiledAgainst,
                                       input.timeoutMs, cancel)
  if srcDir.len == 0:
    return missingNimvcl(hnNotFound, "Not found",
      "Install nimvcl with nimble, set NIMVCL_SRC, or set nimvclPath in .nimproj", "")
  foundNimvcl(srcDir, nimvclSourceKind(srcDir, input.envNimvclSrc))

proc checkSdlLib(component: HealthComponent, rawVer: cint): HealthCheckRow {.gcsafe.} =
  let ver = formatSdlVersion(rawVer)
  if ver.len > 0:
    result = newRow(component, hsOk, hnReady, ver, "Runtime library loaded")
    result.version = ver
  else:
    result = newRow(component, hsMissing, hnNotLoaded, "Not loaded",
                    "Could not query runtime version")

proc checkFormatter(input: HealthInput, cancel: ptr Atomic[bool]): HealthCheckRow {.gcsafe.} =
  let kind = parseFormatterKind(input.formatter)
  if kind == fkNone:
    return newRow(hcFormatter, hsWarning, hnDisabled, "Disabled",
      "Select nimpretty or nph in Tools > Options > Toolchain & Lint", hstToolchain)
  let toolName = formatterName(kind)
  let exe = resolveFormatterExe(kind, input.formatterExeOverride, cached = false,
                                cancel = cancel)
  if exe.len == 0:
    result = newRow(hcFormatter, hsMissing, hnNotFound, toolName & " (not found)",
                    "Not found on PATH or in the Nim toolchain", hstToolchain)
    result.path = input.formatterExeOverride.strip
  else:
    let p = probeVersion(exe, ["--version"], input.timeoutMs, cancel)
    let val =
      if p.outcome != poOk: probeWarningText(toolName, p)
      elif toolName.toLowerAscii in p.line.toLowerAscii: p.line
      else: toolName & " " & p.line
    result = probedRow(hcFormatter, exe, p, val, hstToolchain)
  result.formatter = kind

proc checkLangServer(input: HealthInput, cancel: ptr Atomic[bool]): HealthCheckRow {.gcsafe.} =
  let cfgPath = input.lspPath.strip
  let exe = findNimLangServer(cfgPath, fallback = false)
  if not input.lspEnabled:
    let det = if exe.len > 0: "Found at " & exe else: "nimlangserver not installed"
    result = newRow(hcLangServer, hsWarning, hnDisabled, "Disabled in settings",
                    det, hstLsp)
    result.path = exe
    return
  if exe.len == 0:
    let det =
      if cfgPath.len > 0:
        "Configured path not found: " & cfgPath
      else:
        "Install nimlangserver or disable LSP in Tools > Options"
    result = newRow(hcLangServer, hsMissing, hnNotFound, "Not found", det, hstLsp)
    result.path = cfgPath
    return
  let p = probeVersion(exe, ["--version"], input.timeoutMs, cancel)
  probedRow(hcLangServer, exe, p,
            (if p.outcome == poOk: p.line else: probeWarningText("nimlangserver", p)),
            hstLsp)

proc ideRow(input: HealthInput, osName: string): HealthCheckRow =
  result = newRow(hcIde, hsOk, hnReady,
                  (if input.appVersion.len > 0: input.appVersion else: "unknown"), osName)
  result.version = input.appVersion

proc checkingRow(component: HealthComponent, hint = hstNone): HealthCheckRow =
  newRow(component, hsWarning, hnChecking, "Checking...", hint = hint)

proc pendingHealthReport*(input: HealthInput): HealthReport =
  ## Fast in-process placeholder report shown immediately while external tool
  ## probes run on a worker thread.
  result.projectDir = input.projectDir
  result.osName = hostOS & " / " & hostCPU
  result.checking = true
  result.rows = @[
    ideRow(input, result.osName),
    checkingRow(hcNim, hstToolchain),
    checkingRow(hcNimvcl),
    checkSdlLib(hcSdl, sdl3.getVersion()),
    checkSdlLib(hcSdlTtf, sdl3_ttf.version()),
    checkSdlLib(hcSdlImage, sdl3_image.version()),
    checkingRow(hcFormatter, hstToolchain),
    checkingRow(hcLangServer, hstLsp)
  ]

proc failPendingRows*(report: var HealthReport, reason: string) =
  ## Turns the rows still `"Checking..."` into explicit failures.
  for r in report.rows.mitems:
    if r.note == hnChecking:
      r.status = hsWarning
      r.note = hnCheckFailed
      r.value = "Check failed"
      r.detail = reason
  report.checking = false
  report.incomplete = true

proc gatherHealth*(input: HealthInput,
                   cancel: ptr Atomic[bool] = nil): HealthReport {.gcsafe.} =
  ## Collects all health check rows for the current IDE configuration. Safe to
  ## call from a worker thread when `input` carries plain values from the UI thread.
  ## Once `cancel` turns true the remaining checks are skipped.
  result.projectDir = input.projectDir
  result.osName = hostOS & " / " & hostCPU
  result.checking = false
  result.rows.add ideRow(input, result.osName)
  template check(comp: HealthComponent, target: SettingsTarget, row: HealthCheckRow) =
    if cancel != nil and cancel[].load:
      result.rows.add newRow(comp, hsWarning, hnCancelled, "Cancelled", hint = target)
    else:
      result.rows.add row
  check(hcNim, hstToolchain, checkNimCompiler(input, cancel))
  check(hcNimvcl, hstNone, checkNimvcl(input, cancel))
  result.rows.add checkSdlLib(hcSdl, sdl3.getVersion())
  result.rows.add checkSdlLib(hcSdlTtf, sdl3_ttf.version())
  result.rows.add checkSdlLib(hcSdlImage, sdl3_image.version())
  check(hcFormatter, hstToolchain, checkFormatter(input, cancel))
  check(hcLangServer, hstLsp, checkLangServer(input, cancel))
  result.incomplete = cancel != nil and cancel[].load

proc healthSummary*(report: HealthReport): tuple[okCount, warnCount, missingCount: int, text: string] =
  ## Counts rows by status and produces a one-line summary.
  if report.checking:
    return (0, 0, 0, "Checking environment...")
  if report.incomplete:
    return (0, 0, 0, "Health check did not finish.")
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

# ------------------------------------------------------------- export

proc safeSuffix(x: string): bool =
  ## Whether a version suffix (after `-`) may be shared: digits, a known
  ## pre-release word (`alpha`, `beta`, `rc`, `dev`, `pre`, `git`) followed by
  ## digits and dots, or a commit hash. Anything else could be a name.
  if x.len == 0: return false
  if x.allCharsInSet(Digits + {'.'}): return true
  if x.len >= 7 and x.allCharsInSet(HexDigits): return true
  let low = x.toLowerAscii
  for w in ["alpha", "beta", "rc", "dev", "pre", "git"]:
    if low.startsWith(w) and low[w.len .. ^1].allCharsInSet(Digits + {'.'}):
      return true
  false

proc versionToken*(s: string): string =
  ## The first version number (`1.2`, `1.2.3`, with an optional `-suffix`)
  ## standing on its own in `s`, "" when there is none. Numbers inside paths
  ## and names do not count.
  const
    Before = {' ', '\t', '\r', '\n', '(', ':', ','}
    Word = {'a'..'z', 'A'..'Z', '0'..'9', '.', '_', '-', '/', '\\'}
    MaxSuffix = 32
  var i = 0
  proc digits(j: var int): bool =
    let start = j
    while j < s.len and s[j] in Digits: inc j
    j > start
  while i < s.len:
    let alone = i == 0 or s[i - 1] in Before or
                (s[i - 1] == 'v' and (i == 1 or s[i - 2] in Before))
    if s[i] in Digits and alone:
      var j = i
      discard digits(j)
      if j < s.len and s[j] == '.':
        inc j
        if digits(j):
          if j + 1 < s.len and s[j] == '.' and s[j + 1] in Digits:
            inc j
            discard digits(j)
          if j + 1 < s.len and s[j] == '-' and s[j + 1] in Letters + Digits:
            var k = j + 1
            while k < s.len and k - j <= MaxSuffix and s[k] in Letters + Digits + {'.'}:
              inc k
            if safeSuffix(s[j + 1 ..< k]): j = k
          result = s[i ..< j]
          result.removeSuffix('.')
          return
    if s[i] in Word:                 # skip the rest of a word, path or number
      inc i
      while i < s.len and s[i] in Word and not (s[i - 1] == 'v' and s[i] in Digits): inc i
    else:
      inc i

type SplitPath = tuple[root: string, parts: seq[string]]

proc splitParts(path: string): SplitPath =
  ## `path` as its root ("" when relative) and components, `.` and `..`
  ## resolved; `/` and `\` both separate.
  result = ("", newSeq[string]())
  var p = path.strip.replace('\\', '/')
  if p.startsWith("//"): result.root = "//"
  elif p.startsWith("/"): result.root = "/"
  elif p.len >= 2 and p[0] in Letters and p[1] == ':':
    result.root = p[0 .. 1].toLowerAscii
    p = p[2 .. ^1]
  for part in p.split('/'):
    if part.len == 0 or part == ".": continue
    if part != "..": result.parts.add part
    elif result.parts.len > 0 and result.parts[^1] != "..": discard result.parts.pop()
    elif result.root.len == 0: result.parts.add part     # nothing is above a root

proc isWithin(path, dir: SplitPath): bool =
  ## Whether `path` is `dir` or lies under it.
  if dir.root.len == 0 or path.root != dir.root or dir.parts.len > path.parts.len:
    return false
  let ignoreCase = dir.root != "/"          # Windows drive and UNC paths
  for i, part in dir.parts:
    let same = if ignoreCase: cmpIgnoreCase(part, path.parts[i]) == 0
               else: part == path.parts[i]
    if not same: return false
  true

proc printable(s: string): string =
  for c in s:
    if c >= ' ' and c != '`': result.add c

proc exportPath*(path, home, projectDir: string): string =
  ## What may be shared of a local path: `<project>/rel` under the project
  ## folder, else only the file name, as `<home>/…/name` under the home folder
  ## and `<path>/name` elsewhere. A relative path gives just its file name.
  if path.strip.len == 0: return ""
  let p = splitParts(path)
  if p.parts.len == 0: return "<path>"
  let name = printable(p.parts[^1])
  if p.root.len == 0: return name
  let h = splitParts(home)
  let proj = splitParts(projectDir)
  # a project folder that contains the home folder would expose all of it
  if proj.parts.len > 0 and p.isWithin(proj) and not h.isWithin(proj):
    result = "<project>"
    for i in proj.parts.len ..< p.parts.len:
      result.add "/" & printable(p.parts[i])
  elif h.parts.len > 0 and p.isWithin(h):
    result = if p.parts.len == h.parts.len: "<home>" else: "<home>/…/" & name
  else:
    result = "<path>/" & name

proc exportSummary(r: HealthCheckRow): string =
  ## The fixed sentence for `r`.
  let version = versionToken(r.version)
  case r.note
  of hnReady:
    result = if version.len > 0: "version " & version else: "version unknown"
  of hnChecking: result = "checking"
  of hnNotFound: result = "not found"
  of hnNotLoaded: result = "runtime library not loaded"
  of hnInvalidOverride: result = "invalid project override"
  of hnDisabled: result = "disabled in settings"
  of hnTimedOut: result = "version probe timed out"
  of hnCancelled: result = "cancelled"
  of hnExitCode: result = "version probe exited with code " & $r.exitCode
  of hnNoOutput: result = "no version output"
  of hnLaunchFailed: result = "failed to run"
  of hnCheckFailed: result = "check failed"
  if r.formatter != fkNone:
    result = formatterName(r.formatter) & ", " & result
  if r.source != nsNone and r.note == hnReady:
    result.add ", " & sourceLabel(r.source)

proc exportHealthReport*(report: HealthReport, home = getHomeDir(),
                         projectDir = ""): string =
  ## The Markdown that Copy Report and Save Report share, built only from the
  ## structured fields of the rows: no `value`, `detail` or `name` text.
  let proj = if projectDir.len > 0: projectDir else: report.projectDir
  var lines = @["# NimRAD Project Health Check", "",
                "Summary: " & healthSummary(report).text,
                "Platform: " & hostOS & " / " & hostCPU]
  if proj.len > 0:
    lines.add "Project: `<project>`"
  lines.add ""
  for r in report.rows:
    var line = "- **" & ComponentNames[r.component] & "**: " &
               statusLabel(r.status) & " — " & exportSummary(r)
    # a path that was not found may name a folder, not a tool: say nothing of it
    let path = if r.status == hsMissing and r.path.strip.len > 0: "<path>"
               else: exportPath(r.path, home, proj)
    if path.len > 0:
      line.add " (`" & path & "`)"
    lines.add line
  lines.join("\n") & "\n"
