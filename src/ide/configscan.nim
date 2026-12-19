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

import std/[os, strutils]
import ./[buildprofiles, fileio, project]

type ConfigModeHit* = tuple[file: string, line: int, text: string]
  ## A line of a config file that defines `release` or `danger`.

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

proc configFilesOf(p: Project): seq[string] =
  ## The config files the compiler reads for `p`'s main file that can hold options.
  let userDir = getConfigDir() / "nim"
  for name in ["nim.cfg", "config.nims"]:
    result.add userDir / name
  var dirs: seq[string]
  var d = parentDir(p.mainPath)
  while d.len > 0:
    dirs.add d
    let up = parentDir(d)
    if up == d or up.len == 0: break
    d = up
  for i in countdown(dirs.high, 0):          # from the root down, as the compiler does
    for name in ["nim.cfg", "config.nims"]:
      result.add dirs[i] / name
  let main = p.mainPath
  for ext in ["nimcfg", "nim.cfg", "nims"]:
    result.add main.changeFileExt(ext)

proc configModeDefines*(p: Project): seq[ConfigModeHit] =
  ## The lines of the config files of `p` that define `release` or `danger`.
  if p == nil or p.mainFile.len == 0: return
  var seen: seq[string]
  for f in p.configFilesOf:
    let key = toPosixPath(f)
    if key in seen: continue
    seen.add key
    try:
      if not fileExists(f) or getFileSize(f) > MaxConfigSize: continue
      var n = 0
      for line in readFile(f).splitLines:
        inc n
        if line.definesModeInLine: result.add (f, n, line.withoutComment.strip)
    except CatchableError: discard

proc configOverrideNotes*(p: Project, prof: BuildProfile): seq[string] =
  ## Notes for a build of `prof`: what a config file switches on behind the
  ## profile's back (empty when nothing). Only a Debug profile is told, as it
  ## is the one a release define changes; Release builds in release mode anyway
  ## and a Custom profile leaves the mode to the flags and files.
  if prof.buildMode != bmDebug: return
  for h in p.configModeDefines:
    result.add "'" & h.file.extractFilename & "' line " & $h.line & " (" & h.text &
      ") defines release, so profile '" & prof.name & "' builds in release mode as well, " &
      "whatever its build mode says. NimRAD cannot undo it: remove the line from " &
      toPosixPath(h.file) & " (or build with the Release profile). The nimcache and " &
      "output folders of the profile are not affected by these files."
