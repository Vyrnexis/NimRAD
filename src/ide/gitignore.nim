## Pure-Nim `.gitignore` engine (gitignore(5)), without UI or git subprocesses.
##
## Reads `.gitignore` files in a workspace (each applying to its folder and
## below), `.git/info/exclude`, and `.gitignore` files in parent folders up to
## the enclosing repository root. A nested `.git` folder or file resets the
## outer rules and starts fresh with its own `info/exclude`. If the workspace
## root itself (or an ancestor below the repo root) is ignored by an enclosing
## repository (such as a home dotfiles repo with `*`), the enclosing repo's
## rules are dropped.
##
## Patterns follow gitignore(5): `#` comments, `!` negation, trailing `/` for
## directories only, leading or middle `/` anchoring to the ignore file's
## folder, `*`, `?`, `[...]` (`[!...]`, `[^...]`, ranges), `\` escapes, `**/`,
## `/**/`, and trailing `/**`. The last matching rule wins. Matching is
## case-insensitive on Windows and macOS, case-sensitive on Linux.
##
## Paths passed to `isIgnored` and `IgnoreFile.dir` are `/`-separated keys
## relative to the repository root (or the workspace root when there is none).

import std/[os, strutils]
import ./fileio

const
  MaxIgnoreFileSize* = 1024 * 1024
    ## Larger `.gitignore` or `info/exclude` files are ignored.
  IgnoreCase = defined(windows) or defined(macosx)

type
  Rule = object
    segs: seq[string]        ## Pattern split at `/`
    negated, dirOnly, anchored: bool

  IgnoreFile* = ref object
    dir: string              ## Key of its folder, "" for the root
    rules: seq[Rule]

  Ignores* = seq[IgnoreFile]
    ## Ignore files applying to a folder, outermost first.

proc fold(s: string): string {.inline.} =
  when IgnoreCase: s.toLowerAscii else: s

# --- matching ----------------------------------------------------------------

proc matchClass(p: string; i: int; c: char): tuple[ok: bool, next: int] =
  ## `p[i]` is `[`. Returns `next` past the closing `]`, or -1 if unclosed.
  var j = i + 1
  var neg = false
  if j < p.len and p[j] in {'!', '^'}:
    neg = true
    inc j
  var first = true
  var matched = false
  while j < p.len:
    if p[j] == ']' and not first:
      return (matched xor neg, j + 1)
    first = false
    var lo = p[j]
    if lo == '\\' and j + 1 < p.len:
      inc j
      lo = p[j]
    inc j
    if j + 1 < p.len and p[j] == '-' and p[j + 1] != ']':
      var hi = p[j + 1]
      j += 2
      if hi == '\\' and j < p.len:
        hi = p[j]
        inc j
      if c >= lo and c <= hi: matched = true
    elif c == lo:
      matched = true
  (false, -1)

proc wildMatch(p: string, s: openArray[char]): bool =
  ## Matches one path segment `s` against one pattern segment `p` (no `/`).
  var pi, si = 0
  var starP = -1
  var starS = 0
  while si < s.len:
    if pi < p.len:
      case p[pi]
      of '*':
        while pi < p.len and p[pi] == '*': inc pi
        starP = pi
        starS = si
        continue
      of '?':
        inc pi
        inc si
        continue
      of '[':
        let (ok, next) = matchClass(p, pi, s[si])
        if next > 0:
          if ok:
            pi = next
            inc si
            continue
        elif s[si] == '[':
          inc pi
          inc si
          continue
      of '\\':
        if pi + 1 < p.len and p[pi + 1] == s[si]:
          pi += 2
          inc si
          continue
      else:
        if p[pi] == s[si]:
          inc pi
          inc si
          continue
    if starP < 0: return false
    inc starS
    si = starS
    pi = starP
  while pi < p.len and p[pi] == '*': inc pi
  pi == p.len

proc matchSegs(p, s: openArray[string]): bool =
  ## Matches the path `s` against an anchored pattern segment by segment.
  ## Trailing `**` requires at least one remaining segment ("inside", not the dir itself).
  # As in `wildMatch`: only the last `**` met can need another try, so the time
  # is the product of the lengths, whatever the pattern.
  result = false
  var pi = 0
  var si = 0
  var starP = -1
  var starS = 0
  while true:
    if pi < p.len and p[pi] == "**":
      if pi == p.high: return si < s.len
      inc pi
      starP = pi
      starS = si
    elif pi < p.len and si < s.len and wildMatch(p[pi], s[si]):
      inc pi
      inc si
    elif pi == p.len and si == s.len: return true
    elif starP < 0 or starS >= s.len: return false
    else:
      inc starS
      si = starS
      pi = starP

proc isIgnored*(ign: Ignores; key: string; isDir: bool): bool =
  ## Returns whether the file or folder at `key` is ignored.
  when IgnoreCase:
    let k = key.toLowerAscii
  else:
    template k: untyped = key
  let nameStart = k.rfind('/') + 1
  var parts: seq[string]
  for fi in countdown(ign.high, 0):
    let f = ign[fi]
    if f.dir.len > 0 and
       not (k.len > f.dir.len and k.startsWith(f.dir) and k[f.dir.len] == '/'):
      continue
    let skipSegs = if f.dir.len == 0: 0 else: f.dir.count('/') + 1
    for ri in countdown(f.rules.high, 0):
      let r = f.rules[ri]
      if r.dirOnly and not isDir: continue
      let hit =
        if r.anchored:
          if parts.len == 0: parts = k.split('/')
          matchSegs(r.segs, parts.toOpenArray(skipSegs, parts.high))
        else: wildMatch(r.segs[0], k.toOpenArray(nameStart, k.high))
      if hit: return not r.negated
  false

# --- reading ignore files ----------------------------------------------------

proc parseIgnore*(text, dir: string): IgnoreFile =
  ## Parses one ignore file whose folder is at key `dir`; nil when empty.
  var rules: seq[Rule]
  for raw in text.splitLines:
    var line = raw
    if line.len == 0 or line[0] == '#': continue
    var e = line.len
    while e > 0 and line[e - 1] in {' ', '\t'}:
      var bs = 0
      while e - 2 - bs >= 0 and line[e - 2 - bs] == '\\': inc bs
      if (bs and 1) == 1: break
      dec e
    line.setLen e
    var r = Rule()
    if line.startsWith('!'):
      r.negated = true
      line = line[1 .. ^1]
    if line.endsWith('/'):
      r.dirOnly = true
      line.setLen line.len - 1
    if line.startsWith('/'):
      r.anchored = true
      line = line[1 .. ^1]
    elif '/' in line:
      r.anchored = true
    for seg in fold(line).split('/'):
      if seg.len > 0:
        if seg == "**" and r.segs.len > 0 and r.segs[^1] == "**": continue
        r.segs.add seg
    if r.segs.len > 0: rules.add r
  if rules.len > 0: result = IgnoreFile(dir: fold(dir), rules: rules)

proc readIgnore(path: string): string =
  ## Returns the file's text, or "" if missing, too big, or unreadable.
  try:
    # A named pipe here could block the search worker through shutdown.
    let info = getFileInfo(path)
    if not info.isSpecial and info.size <= MaxIgnoreFileSize: result = readFile(path)
  except CatchableError: discard

proc withIgnoreFile*(ign: Ignores; path, dir: string): Ignores =
  ## Appends parsed rules from `path` (key `dir`) to `ign`.
  result = ign
  let f = parseIgnore(readIgnore(path), dir)
  if f != nil: result.add f

proc gitDirOf(folder: string): string =
  ## Returns `.git` directory or resolved `gitdir:`/`commondir` path; "" if none.
  let dotGit = folder / ".git"
  if dirExists(dotGit): return dotGit
  let text = readIgnore(dotGit)
  for line in text.splitLines:
    if line.startsWith("gitdir:"):
      var g = line["gitdir:".len .. ^1].strip
      if not g.isAbsolute: g = folder / g
      let common = readIgnore(g / "commondir").strip
      if common.len > 0:
        return if common.isAbsolute: common else: g / common
      return g

proc isRepoTop*(folder: string): bool =
  ## Whether `folder` contains a `.git` folder or file.
  dirExists(folder / ".git") or fileExists(folder / ".git")

proc repoIgnores*(folder, dir: string): Ignores =
  ## Loads `info/exclude` for the repository working tree at `folder` (key `dir`).
  let g = gitDirOf(folder)
  if g.len > 0: result = withIgnoreFile(@[], g / "info" / "exclude", dir)

proc workspaceIgnores*(top: string): tuple[ign: Ignores, lead: string] =
  ## Loads rules applying at `top` (absolute, resolved) before its own `.gitignore`,
  ## plus `lead` (its key relative to the enclosing repo, or "" if none/dropped).
  var p = normalizedPath(top)
  if isRepoTop(p): return (repoIgnores(p, ""), "")
  var chain: seq[string]          # folder names from repo root down to `top`
  while true:
    let parent = p.folderAbove
    if parent.len == 0 or parent == p: return
    chain.insert(p.extractFilename, 0)
    p = parent
    if isRepoTop(p): break
  var ign = repoIgnores(p, "")
  var key = ""
  for name in chain:
    ign = withIgnoreFile(ign, p / ".gitignore", key)
    p = p / name
    key = if key.len == 0: name else: key & "/" & name
    if isIgnored(ign, key, isDir = true): return
  (ign, key)
