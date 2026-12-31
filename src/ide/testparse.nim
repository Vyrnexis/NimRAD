## The console output of a `std/unittest` program as events. Pure Nim, no UI.
##
## ```
## [Suite] Alpha
##   [OK] passes
##     /p/tsample.nim(7, 12): Check failed: x == 4
##     x was 3
##   [FAILED] fails once
##   [SKIPPED] skipped
## [OK] a test outside any suite
## ```
##
## The lines of a test come before its status line: the failed checks
## (`file.nim(line, col): text` and the indented lines that follow it), the
## stack trace and `Unhandled exception: text [Type]` of an exception, and
## whatever the test printed. `feed` returns the events a line completes: a
## suite starts, or a test ended (`ekResult`) with its failures and output.
## A program that stops without a status line (`require`, a crash, a kill)
## leaves its last lines in `leftover`.
##
## `unittest2` prints ` (0.01s)` after the name: with `durations` set it
## becomes `durationMs` (std/unittest prints none, and a test may be called
## `café (1s)`).

import std/[strutils, parseutils]
import ./messages

type
  TestState* = enum
    tsNotRun, tsQueued, tsRunning, tsPassed, tsFailed, tsSkipped

  TestFailure* = object
    file*: string          ## "" when the output names no place
    line*, col*: int       ## 1-based as printed; 0 when unknown
    text*: string          ## may span lines

  TestEventKind* = enum ekSuite, ekResult

  TestEvent* = object
    kind*: TestEventKind
    suite*: string         ## the suite the event is in ("" outside any)
    name*: string          ## `ekResult`: the test
    status*: TestState    ## `ekResult`: passed, failed or skipped
    durationMs*: int       ## -1 when the output has no time
    failures*: seq[TestFailure]
    output*: seq[string]   ## what the test printed

  UnittestParser* = object
    durations*: bool           ## the output has ` (0.01s)` after names (unittest2); std/unittest prints none, so a name may end so
    suite: string
    failures: seq[TestFailure]
    output: seq[string]
    frames: seq[TestFailure]   ## the stack trace being read
    inFailure: bool            ## the last line started a failure that may go on
    failureIndent: int
    pendingBytes: int          ## what failures and output of the pending test hold
    failureFull: bool          ## the failure that may go on reached its limit

const
  MaxPendingLines* = 200       ## what one test may keep of its own output
  MaxPendingFailures* = 50     ## failed checks (and exceptions) one test may keep
  MaxPendingFrames* = 200      ## lines of a stack trace; the innermost ones are kept
  MaxPendingBytes* = 256 * 1024  ## failure text and output of one test together
  MaxFailureChars* = 16 * 1024   ## one failure, its continuation lines included
  MaxLineChars* = 4096
  OutputClipped* = "... (more output was not kept)"
  FailuresClipped* = "... (more failures were not kept)"

func isActive(p: UnittestParser): bool =
  p.failures.len > 0 or p.output.len > 0 or p.frames.len > 0

proc indentOf(s: string): int =
  while result < s.len and s[result] == ' ': inc result

proc clip(s: string): string =
  if s.len <= MaxLineChars: return s
  var stop = MaxLineChars
  while stop > 0 and s[stop] in '\x80'..'\xBF': dec stop
  result = s[0 ..< stop] & "..."

proc locate(line: string, file: var string, ln, col: var int, rest: var string,
            wantColon: bool): bool =
  ## `path.nim(line, col): rest` (`wantColon`) or `path.nim(line) rest`.
  var i = line.find(".nim(")
  while i >= 0:
    let fileEnd = i + 4
    var p = i + 5
    var l = 0
    let n1 = try: parseInt(line, l, p) except ValueError: 0
    if n1 > 0:
      p += n1
      var c = 0
      if p < line.len and line[p] == ',':
        inc p
        while p < line.len and line[p] == ' ': inc p
        let n2 = try: parseInt(line, c, p) except ValueError: 0
        if n2 > 0: p += n2 else: p = -1
      if p > 0 and p < line.len and line[p] == ')':
        inc p
        if wantColon:
          if p + 1 < line.len and line[p] == ':' and line[p + 1] == ' ':
            file = line[0 ..< fileEnd].strip(trailing = false)
            ln = l
            col = c
            rest = line[p + 2 .. ^1]
            return true
        elif p < line.len and line[p] == ' ' and c == 0:
          file = line[0 ..< fileEnd].strip(trailing = false)
          ln = l
          rest = line[p + 1 .. ^1].strip
          return rest.len > 0
    i = line.find(".nim(", i + 1)
  false

proc splitDuration(name: string, ms: var int): string =
  ## `name (0.01s)` -> `name`, 10.
  ms = -1
  result = name
  if name.endsWith("s)"):
    let open = name.rfind(" (")
    if open > 0:
      let body = name[open + 2 ..< name.len - 2]
      var secs = 0.0
      if body.len > 0 and parseFloat(body, secs) == body.len and
          secs >= 0 and secs * 1000 + 0.5 < float(high(int)):
        ms = int(secs * 1000 + 0.5)
        result = name[0 ..< open]

proc statusLine(t: string, status: var TestState, name: var string): bool =
  for (tag, st) in [("[OK] ", tsPassed), ("[FAILED] ", tsFailed), ("[SKIPPED] ", tsSkipped)]:
    if t.startsWith(tag):
      status = st
      name = t[tag.len .. ^1].strip(leading = false)
      return name.len > 0
  false

proc addOutput(p: var UnittestParser, line: string) =
  ## Keeps a line of what the test printed, up to the limits. The first line
  ## that does not fit is replaced by a note in the last place kept.
  if p.output.len > 0 and p.output[^1] == OutputClipped: return
  if p.output.len >= MaxPendingLines or p.pendingBytes + line.len > MaxPendingBytes:
    if p.output.len == 0: p.output.add OutputClipped
    else: p.output[^1] = OutputClipped
    return
  p.output.add line
  p.pendingBytes += line.len

proc addFailure(p: var UnittestParser, f: TestFailure): bool =
  ## Keeps a failure up to the limits (false when it was dropped). The first
  ## one dropped leaves a note after the failures kept.
  if p.failures.len > 0 and p.failures[^1].text == FailuresClipped: return false
  if p.failures.len >= MaxPendingFailures or p.pendingBytes + f.text.len > MaxPendingBytes:
    p.failures.add TestFailure(text: FailuresClipped)
    return false
  p.failures.add f
  p.pendingBytes += f.text.len
  true

proc takeEvent(p: var UnittestParser, reported: TestState, name: string): TestEvent =
  var ms = -1
  let n = if p.durations: splitDuration(name, ms) else: name
  # a check that fails in a helper proc is printed but does not mark its test
  # (`[OK]` follows it, and the program exits with 1): a test with failed
  # checks in its lines is failed
  let status = if reported == tsPassed and p.failures.len > 0: tsFailed else: reported
  result = TestEvent(kind: ekResult, suite: p.suite, name: n, status: status,
                     durationMs: ms, failures: move p.failures, output: move p.output)
  p.frames = @[]
  p.inFailure = false
  p.pendingBytes = 0

proc feed*(p: var UnittestParser, rawLine: string,
           own: proc(file: string): bool = nil): seq[TestEvent] =
  ## One output line (without its newline). `own` tells the files of the
  ## project: an exception is placed at the innermost frame in such a file
  ## (any frame when `own` is nil).
  let line = stripAnsi(rawLine).strip(leading = false, chars = {'\r', '\n'})
  let t = line.strip(trailing = false)
  if t.len == 0:
    p.inFailure = false
    return
  let indent = indentOf(line)
  if t.startsWith("[Suite] ") and indent == 0:
    p.suite = t[8 .. ^1].strip(leading = false)
    p.failures = @[]
    p.output = @[]
    p.frames = @[]
    p.inFailure = false
    p.pendingBytes = 0
    return @[TestEvent(kind: ekSuite, suite: p.suite)]
  var status: TestState
  var name: string
  if statusLine(t, status, name):
    if indent == 0: p.suite = ""      # outside a suite the lines are not indented
    return @[p.takeEvent(status, name)]
  var file, rest: string
  var ln, col = 0
  if locate(t, file, ln, col, rest, wantColon = true) and
     (rest.startsWith("Check failed") or rest.startsWith("Expect Failed")):
    # only what std/unittest prints for a failed check or `expect`: the program's
    # own `a.nim(2, 3): info` lines are output
    p.failureFull = not p.addFailure(TestFailure(file: file, line: ln, col: col, text: clip(rest)))
    p.inFailure = true                 # a dropped failure still swallows its own lines
    p.failureIndent = indent
    return
  if p.inFailure and indent >= p.failureIndent and p.failures.len > 0:
    # the lines that go on with a failure are bounded, one failure and all of them
    let more = clip(t)
    if not p.failureFull:
      if p.failures[^1].text.len + more.len + 1 > MaxFailureChars or
         p.pendingBytes + more.len + 1 > MaxPendingBytes:
        p.failures[^1].text.add "\n" & FailuresClipped
        p.failureFull = true
      else:
        p.failures[^1].text.add "\n" & more
        p.pendingBytes += more.len + 1
    return
  p.inFailure = false
  if locate(t, file, ln, col, rest, wantColon = false):
    if p.frames.len >= MaxPendingFrames: p.frames.delete 0   # the innermost frames matter
    p.frames.add TestFailure(file: file, line: ln, text: clip(rest))
    return
  if t.startsWith("Unhandled exception: "):
    var f = TestFailure(text: clip(t))
    for i in countdown(p.frames.high, 0):
      if own == nil or own(p.frames[i].file):
        f.file = p.frames[i].file
        f.line = p.frames[i].line
        break
    p.frames = @[]
    discard p.addFailure(f)
    return
  if t.startsWith("[[reraised from:") or t == "]]": return
  p.addOutput clip(line)

proc leftover*(p: UnittestParser): tuple[failures: seq[TestFailure], output: seq[string]] =
  ## What was printed after the last status line: the checks and the output of
  ## the test that did not end (it aborted the program).
  (p.failures, p.output)

proc hasLeftover*(p: UnittestParser): bool = p.isActive

func statusLabel*(s: TestState): string =
  case s
  of tsNotRun: "not run"
  of tsQueued: "queued"
  of tsRunning: "running"
  of tsPassed: "passed"
  of tsFailed: "failed"
  of tsSkipped: "skipped"
