## Compiler settings that live outside NimRAD's arguments: `nim.cfg`,
## `config.nims`, `<program>.nim.cfg` and `<program>.nims` (in the project
## folder, in the folders above it, and in the user's Nim config folder).
##
## The compiler reads them before the command line, and the command line wins.
## NimRAD puts `--nimcache`, `--outdir` and `--out` last on every build (and
## turns `--run`, `--compileOnly`, `--noLinking` and `--genScript` off), so a
## nimcache or output folder set in these files cannot move a profile's
## folders (checked with `nim dump`). The build mode is different: nothing
## undefines `release`, so a `-d:release` or `-d:danger` there makes a Debug
## profile build in release mode as well.
##
## NimScript is not run here: a plain scan of the text, comments left out, for
## the lines that define `release` or `danger` (`-d:release`, `define:release`,
## `--define: danger`, `switch("define", "release")`). An `@if` or `when` around
## the line is not evaluated, so a hit says the file *may* switch it on.

import std/[os, strutils, sequtils]
import ./[buildprofiles, fileio, project]

type ConfigModeHit* = tuple[file: string, line: int, text: string, condition: string]
  ## A line of a config file that defines `release` or `danger`. `condition` is
  ## the `@if` / `when` text around it ("" when there is none): not evaluated.

const MaxConfigSize = 1_000_000

func withoutComment(line: string): string =
  ## `line` up to a `#` that is not inside quotes.
  var quote = '\0'
  for i, c in line:
    if quote != '\0':
      if c == quote: quote = '\0'
    elif c in {'"', '\''}: quote = c
    elif c == '#': return line[0 ..< i]
  line

func quotedStrings(s: string): seq[string] =
  var i = 0
  while i < s.len:
    if s[i] == '"':
      let e = s.find('"', i + 1)
      if e < 0: break
      result.add s[i + 1 ..< e]
      i = e + 1
    else: inc i

proc definesRelease(key, val: string): bool =
  key.normalize in ["d", "define"] and
    modeFlagKind("-d:" & val.strip(chars = {' ', '"', '\''})) == mfRelease

func afterCondition(s: string): string =
  ## `s` without a leading `when x:`, `if x:`, `elif x:`, `else:` or `@if x:`
  ## (the part up to the colon that closes the condition).
  let first = s.splitWhitespace
  if first.len == 0 or first[0].normalize notin ["when", "if", "elif", "else", "@if", "@elif", "@else"]:
    return s
  var depth = 0
  for i, c in s:
    case c
    of '(', '[': inc depth
    of ')', ']': dec depth
    of ':':
      if depth <= 0 and (i == s.high or s[i + 1] in {' ', '\t'}): return s[i + 1 .. ^1].strip
    else: discard
  s

proc definesModeInLine*(raw: string): bool =
  ## Whether a line of a config file defines `release` or `danger`.
  let s = raw.withoutComment.strip.afterCondition
  if s.len == 0: return false
  # `switch("define", "release")` and `switch "define", "release"`, also after
  # a `when ...:` or on a line with other statements
  var sw = -1
  var at = s.find("switch")
  while at >= 0:
    let after = at + "switch".len
    if (at == 0 or s[at - 1] notin IdentChars) and after < s.len and s[after] in {' ', '\t', '('}:
      sw = after
      break
    at = s.find("switch", at + 1)
  if sw >= 0:
    let q = s[sw .. ^1].quotedStrings
    if q.len >= 2: return definesRelease(q[0], q[1])
    if q.len == 1:
      for (key, val) in parseNimOptions("--" & q[0]): return definesRelease(key, val)
    return false
  # one option per line in nim.cfg (`-d:release`, `define:release`, `--define = "release"`)
  for (key, val) in parseNimOptions(if s.startsWith("-"): s else: "--" & s):
    return definesRelease(key, val)

type CondFrame = tuple[indent: int, text: string]

proc afterKeyword(s, kw: string): string =
  ## `s` without the leading keyword and without the closing colon of a header.
  result = s[kw.len .. ^1].strip
  let c = result.find(':')
  if c >= 0 and (c == result.high or result[c + 1] in {' ', '\t'}):
    result = result[0 ..< c].strip
  result = result.strip(chars = {':', ' '})

proc updateConditions(stack: var seq[CondFrame], raw: string, nims: bool): string =
  ## Follows the `@if` / `@elif` / `@else` / `@end` lines of a `.cfg` file, or
  ## the `when` / `if` / `elif` / `else` blocks (by indentation) of a NimScript
  ## file, as text only. Gives what encloses the line `raw`, outermost first,
  ## its own header included when the line has a body after it.
  let s = raw.withoutComment.strip
  if s.len == 0: return stack.mapIt(it.text).join(" > ")
  let first = s.splitWhitespace[0].normalize.strip(chars = {':'})
  if not nims:
    case first
    of "@if": stack.add (0, "@if " & s.afterKeyword(s.splitWhitespace[0]))
    of "@elif":
      if stack.len > 0: stack[^1].text = "@elif " & s.afterKeyword(s.splitWhitespace[0]) &
                                          " (after " & stack[^1].text & ")"
    of "@else":
      if stack.len > 0: stack[^1].text = "@else (after " & stack[^1].text & ")"
    of "@end":
      if stack.len > 0: stack.setLen stack.len - 1
      return stack.mapIt(it.text).join(" > ")
    else: discard
    return stack.mapIt(it.text).join(" > ")
  var indent = 0
  while indent < raw.len and raw[indent] in {' ', '\t'}: inc indent
  while stack.len > 0 and (stack[^1].indent > indent or
        (stack[^1].indent == indent and first notin ["elif", "else"])):
    stack.setLen stack.len - 1
  let kw = s.splitWhitespace[0]
  var header = ""
  case first
  of "when", "if": header = first & " " & s.afterKeyword(kw)
  of "elif":
    if stack.len > 0 and stack[^1].indent == indent:
      header = "elif " & s.afterKeyword(kw) & " (after " & stack[^1].text & ")"
      stack.setLen stack.len - 1
  of "else":
    if stack.len > 0 and stack[^1].indent == indent:
      header = "else (after " & stack[^1].text & ")"
      stack.setLen stack.len - 1
  else: discard
  if header.len > 0:
    stack.add (indent, header)
  result = stack.mapIt(it.text).join(" > ")

proc configFilesOf(p: Project): seq[string] =
  ## The config files the compiler reads for `p`'s main file that can hold options.
  let main = p.mainPath
  if main.len == 0: return
  let userDir = getConfigDir() / "nim"
  for name in ["nim.cfg", "config.nims"]:
    result.add userDir / name
  var dirs: seq[string]
  var d = parentDir(main)
  while d.len > 0:
    dirs.add d
    let up = parentDir(d)
    if up == d or up.len == 0: break
    d = up
  for i in countdown(dirs.high, 0):          # from the root down, as the compiler does
    for name in ["nim.cfg", "config.nims"]:
      result.add dirs[i] / name
  for ext in ["nimcfg", "nim.cfg", "nims"]:
    result.add main.changeFileExt(ext)

proc configModeDefines*(p: Project): seq[ConfigModeHit] =
  ## The lines of the config files of `p` that define `release` or `danger`.
  if p == nil or p.mainPath.len == 0: return
  var seen: seq[string]
  for f in p.configFilesOf:
    let key = toPosixPath(f)
    if key in seen: continue
    seen.add key
    try:
      if not fileExists(f) or getFileSize(f) > MaxConfigSize: continue
      var n = 0
      var stack: seq[CondFrame]
      let nims = f.splitFile.ext.toLowerAscii == ".nims"
      for line in readFile(f).splitLines:
        inc n
        let condition = stack.updateConditions(line, nims)
        if line.definesModeInLine: result.add (f, n, line.withoutComment.strip, condition)
    except CatchableError: discard

proc configOverrideNotes*(p: Project, prof: BuildProfile): seq[string] =
  ## Notes for a build of `prof`: what a config file switches on behind the
  ## profile's back (empty when nothing). Only a Debug profile is told, as it
  ## is the one a release define changes; Release builds in release mode anyway
  ## and a Custom profile leaves the mode to the flags and files.
  if prof.buildMode != bmDebug: return
  for h in p.configModeDefines:
    let cond = if h.condition.len > 0:
                 " if its condition holds (" & h.condition & "; NimRAD does not evaluate it)"
               else: ""
    result.add "'" & h.file.extractFilename & "' line " & $h.line & " (" & h.text &
      ") may enable release mode" & cond & ", so profile '" & prof.name &
      "' can build in release mode as well, whatever its build mode says. NimRAD cannot " &
      "undo it: remove the line from " & toPosixPath(h.file) &
      " if you do not want that (or build with the Release profile). The nimcache and " &
      "output folders of the profile are not affected by these files."
