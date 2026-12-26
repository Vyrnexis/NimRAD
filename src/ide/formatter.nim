## Pure Nim source formatter backend (`nimpretty` / `nph`).
##
## Formats Nim source text by writing to a temporary `.nim` file, running the
## configured formatter via `proctree.runChildCapture`, and reading back the result.
## Zero UI imports; safe to call from any thread.

import std/[os, strutils, atomics, tempfiles]
import ./[proctree, toolchain]

const
  DefaultFormatTimeoutMs* = 10_000
  SaveFormatTimeoutMs* = 3_000     ## Format on Save waits this long at most (the UI waits)

type
  FormatterKind* = enum
    fkNone, fkNimpretty, fkNph

  FormatResult* = object
    ok*: bool
    text*: string
    error*: string
    cancelled*: bool       ## stopped through its `cancel` flag (`error` says so)

proc formatterName*(k: FormatterKind): string =
  case k
  of fkNone: "none"
  of fkNimpretty: "nimpretty"
  of fkNph: "nph"

proc parseFormatterKind*(s: string): FormatterKind =
  case s.strip().toLowerAscii()
  of "nimpretty": fkNimpretty
  of "nph": fkNph
  else: fkNone

proc findNimbleTool(name: string): string =
  result = findExe(name)
  if result.len > 0: return
  var dirs: seq[string]
  let nimbleDir = getEnv("NIMBLE_DIR")
  if nimbleDir.len > 0: dirs.add nimbleDir / "bin"
  dirs.add getHomeDir() / ".nimble" / "bin"
  for d in dirs:
    let p = d / addFileExt(name, ExeExt)
    if fileExists(p): return p

proc findFormatterExe*(kind: FormatterKind, cached = false,
                       cancel: ptr Atomic[bool] = nil): string {.gcsafe.} =
  ## The formatter's executable. `cached` never waits for toolchain discovery
  ## (see `toolchain.toolExeCached`): for the UI thread.
  case kind
  of fkNone: ""
  of fkNimpretty: (if cached: toolExeCached("nimpretty") else: toolExe("nimpretty", cancel))
  of fkNph: findNimbleTool("nph")

proc resolveFormatterExe*(kind: FormatterKind, exeOverride: string,
                          cached = false,
                          cancel: ptr Atomic[bool] = nil): string {.gcsafe.} =
  ## Resolves the formatter executable matching `formatNimSource`:
  ## `exeOverride` (PATH first for bare names, then existing file path), else
  ## `findFormatterExe(kind, cached)`.
  let ov = exeOverride.strip
  if ov.len > 0:
    if not (ov.isAbsolute or '/' in ov or '\\' in ov):
      let onPath = findExe(ov)
      if onPath.len > 0: return onPath
    if fileExists(ov): return ov
    when defined(windows):
      let withExt = addFileExt(ov, ExeExt)
      if fileExists(withExt): return withExt
    return findExe(ov)
  findFormatterExe(kind, cached, cancel)

proc runFormatter(exe: string, args: seq[string], workDir: string,
                  timeoutMs = DefaultFormatTimeoutMs, cancel: ptr Atomic[bool] = nil):
                  tuple[code: int, output: string, timedOut: bool, cancelled: bool] =
  ## Runs the formatter under `proctree.runChildCapture`: a monotonic deadline
  ## that also stops a formatter that never stops writing, on every OS.
  let r = runChildCapture(exe, args, workDir, timeoutMs = max(timeoutMs, 100), cancel = cancel)
  (r.exitCode, r.output, r.timedOut, r.cancelled)

proc formatNimSource*(source: string, kind: FormatterKind, indent = 2,
                      exeOverride = "", timeoutMs = DefaultFormatTimeoutMs,
                      cancel: ptr Atomic[bool] = nil, cachedLookup = false): FormatResult =
  ## Formats `source` using `kind`. On failure, returns `ok: false`,
  ## `text: source`, and a descriptive `error`. `cancel` (a flag another thread
  ## sets) stops the formatter; `cachedLookup` finds it without waiting for
  ## toolchain discovery.
  if kind == fkNone:
    return FormatResult(ok: false, text: source, error: "No formatter configured")

  let exe = resolveFormatterExe(kind, exeOverride, cachedLookup, cancel)
  if exe.len == 0:
    let msg =
      if exeOverride.len > 0:
        formatterName(kind) & " executable not found: " & exeOverride
      else:
        formatterName(kind) & " executable not found"
    return FormatResult(ok: false, text: source, error: msg)

  # The source goes into a folder only this job can enter (`createTempDir` makes
  # it owner-only and fails rather than reuse a name), so a stale or planted file
  # of a reused process id is never written through, and only what this job made
  # is removed.
  var tmpDir = ""
  try:
    tmpDir = createTempDir("nimrad-fmt-", "")
  except CatchableError as e:
    return FormatResult(ok: false, text: source,
                        error: "Cannot create a private folder for " & formatterName(kind) & ": " & e.msg)
  let tmpFile = tmpDir / "source.nim"

  try:
    writeFile(tmpFile, source)
    let args =
      case kind
      of fkNone: @[]
      of fkNimpretty: @["--indent:" & $indent, tmpFile]
      of fkNph: @[tmpFile]

    let (code, output, timedOut, cancelled) = runFormatter(exe, args, tmpDir, timeoutMs, cancel)
    if cancelled:
      return FormatResult(ok: false, text: source, cancelled: true,
                          error: formatterName(kind) & " was cancelled")
    if timedOut:
      return FormatResult(ok: false, text: source,
                          error: formatterName(kind) & " timed out after " & $timeoutMs & " ms")
    if code == 0:
      let formatted = readFile(tmpFile)
      return FormatResult(ok: true, text: formatted, error: "")
    let errText = output.strip()
    let errMsg =
      if errText.len > 0: errText
      else: formatterName(kind) & " failed with exit code " & $code
    FormatResult(ok: false, text: source, error: errMsg)
  except CatchableError as e:
    FormatResult(ok: false, text: source, error: e.msg)
  finally:
    try: removeDir(tmpDir)
    except CatchableError: discard
