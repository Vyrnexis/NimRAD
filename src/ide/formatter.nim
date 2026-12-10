## Pure Nim source formatter backend (`nimpretty` / `nph`).
##
## Formats Nim source text by writing to a temporary `.nim` file, running the
## configured formatter via `proctree.startChild`, and reading back the result.
## Zero UI imports; safe to call from any thread.

import std/[os, strutils, atomics, monotimes, times]
import ./[proctree, toolchain]

const
  DefaultFormatTimeoutMs* = 10_000

type
  FormatterKind* = enum
    fkNone, fkNimpretty, fkNph

  FormatResult* = object
    ok*: bool
    text*: string
    error*: string

var tmpSeq: Atomic[int]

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

proc findFormatterExe*(kind: FormatterKind): string {.gcsafe.} =
  case kind
  of fkNone: ""
  of fkNimpretty: toolExe("nimpretty")
  of fkNph: findNimbleTool("nph")

proc resolveFormatterExe(kind: FormatterKind, exeOverride: string): string =
  if exeOverride.len > 0:
    if fileExists(exeOverride): return exeOverride
    return findExe(exeOverride)
  findFormatterExe(kind)

proc runFormatter(exe: string, args: seq[string], workDir: string,
                  timeoutMs = DefaultFormatTimeoutMs): tuple[code: int, output: string, timedOut: bool] =
  var child = startChild(exe, args, workDir)
  var output = ""
  var code = -1
  var timedOut = false
  let deadline = getMonoTime() + initDuration(milliseconds = max(timeoutMs, 100))
  try:
    var buf = newString(4096)
    while true:
      if not child.readable(50):
        if getMonoTime() >= deadline:
          timedOut = true
          killTree(child.pid, child.job)
          break
        continue
      let n = child.readSome(buf)
      if n <= 0: break
      output.add buf[0 ..< n]
  except CatchableError:
    killTree(child.pid, child.job)
    raise
  finally:
    child.closePipe()
    child.waitExited()
    code = child.waitChild()
  (code, output, timedOut)

proc formatNimSource*(source: string, kind: FormatterKind, indent = 2,
                      exeOverride = "", timeoutMs = DefaultFormatTimeoutMs): FormatResult =
  ## Formats `source` using `kind`. On failure, returns `ok: false`,
  ## `text: source`, and a descriptive `error`.
  if kind == fkNone:
    return FormatResult(ok: false, text: source, error: "No formatter configured")

  let exe = resolveFormatterExe(kind, exeOverride)
  if exe.len == 0:
    let msg =
      if exeOverride.len > 0:
        formatterName(kind) & " executable not found: " & exeOverride
      else:
        formatterName(kind) & " executable not found"
    return FormatResult(ok: false, text: source, error: msg)

  let seqId = tmpSeq.fetchAdd(1)
  let tmpDir = getTempDir()
  let tmpFile = tmpDir / ("nimrad-fmt-" & $getCurrentProcessId() & "-" & $seqId & ".nim")

  try:
    writeFile(tmpFile, source)
    let args =
      case kind
      of fkNone: @[]
      of fkNimpretty: @["--indent:" & $indent, tmpFile]
      of fkNph: @[tmpFile]

    let (code, output, timedOut) = runFormatter(exe, args, tmpDir, timeoutMs)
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
    try:
      if fileExists(tmpFile): removeFile(tmpFile)
    except CatchableError:
      discard
