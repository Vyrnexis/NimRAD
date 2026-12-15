## Search > Find in Files: the search itself, without any UI.
##
## `projectFiles` lists what is searched (the units of the project, or every
## `.nim` and `.nif` under the project folder), `findInFiles` reads them one
## after the other on the calling thread and returns the lines that match, at
## most `MaxHits` of them. The matching is nimvcl's `Searcher` (plain text,
## case, whole word, regular expression with nimvcl's own engine), run over a
## `CodeModel` that is loaded with each file. A line is listed once however
## often it matches.
##
## Limits: `MaxHits` hits, `MaxFileSize` bytes per file (a bigger one is
## skipped and counted), `MaxFiles` files in the folder scope, no hidden
## folders, no `nimcache`, not the output folder, and nothing ignored by
## `.gitignore` or `.git/info/exclude`. The folder scope follows symbolic links
## (each real folder once) and skips folders it cannot read.

import std/[os, algorithm, strutils, sets]
import nimvcl/controls/[codemodel, search]
import ./[project, gitignore]

const
  MaxHits* = 1000
  MaxFileSize* = 2_000_000
  MaxFiles* = 5000
  MaxHitText = 300

type
  FindScope* = enum fsUnits, fsFolder

  FindOptions* = object
    text*: string
    caseSensitive*, wholeWord*, regex*: bool
    scope*: FindScope

  FindHit* = object
    file*: string
    line*, col*: int         ## 1-based (col counts bytes)
    text*: string            ## the line, stripped and cut

  FindResult* = object
    hits*: seq[FindHit]
    files*: int              ## files that have a hit
    scanned*: int            ## files read
    skipped*: int            ## files left out: too big, binary or unreadable
    truncated*: bool         ## more than `MaxHits` lines match
    error*: string           ## a bad regular expression ("" when fine)

  TextOf* = proc(file: string, text: var string): bool
    ## Gives the text of a file that is not the one on disk (an edited unit);
    ## false = read the file.

func pathKey(p: string): string =
  when defined(windows): p.toLowerAscii else: p

func samePath(a, b: string): bool =
  cmpPaths(a, b) == 0

func containsPath(paths: seq[string], target: string): bool =
  for p in paths:
    if samePath(p, target): return true

func isSourceExt(name: string): bool {.inline.} =
  name.len > 4 and name[^4] == '.' and
    name[^3] in {'n', 'N'} and name[^2] in {'i', 'I'} and
    name[^1] in {'m', 'M', 'f', 'F'}

proc projectFiles*(p: Project, scope: FindScope): seq[string] =
  ## The files `findInFiles` reads, in a stable order.
  case scope
  of fsUnits:
    var l = @[p.mainPath]
    for u in p.units: l.add p.nimPathOf(u)
    for f in l:
      if not containsPath(result, f) and fileExists(f): result.add f
  of fsFolder:
    let skipDir = normalizedPath(p.outputPath)
    var visited: HashSet[string]               # the real folders walked (symlink loops)
    proc canonical(path: string): string =
      try: expandFilename(path) except OSError: normalizedPath(path)
    let top = canonical(if p.dir.len == 0: "." else: p.dir)
    let (rootIgn, lead) = workspaceIgnores(top)
    proc keyOf(rel: string): string =
      if lead.len == 0: rel elif rel.len == 0: lead else: lead & "/" & rel
    proc walk(dir, realDir, rel: string, outer: Ignores, acc: var seq[string]) =
      let real = pathKey(realDir)
      if visited.containsOrIncl(real): return
      var entries: seq[(PathComponent, string, string)]
      try:
        for kind, path in walkDir(dir): entries.add (kind, path, path.extractFilename)
      except OSError:
        return                             # an unreadable folder is skipped
      entries.sort(proc(a, b: (PathComponent, string, string)): int = cmp(a[2], b[2]))
      var hasGitignore, isRepo = false
      for (kind, path, name) in entries:
        if name == ".gitignore" and kind in {pcFile, pcLinkToFile}:
          hasGitignore = true
        elif name == ".git":
          isRepo = true
      var ign = if isRepo and rel.len > 0: repoIgnores(dir, keyOf(rel)) else: outer
      if hasGitignore:
        ign = withIgnoreFile(ign, dir / ".gitignore", keyOf(rel))
      for (kind, path, name) in entries:
        if acc.len >= MaxFiles: return
        let childRel = if rel.len == 0: name else: rel & "/" & name
        case kind
        of pcDir:
          if name.startsWith(".") or name == "nimcache" or samePath(path, skipDir): continue
          if ign.len > 0 and isIgnored(ign, keyOf(childRel), isDir = true): continue
          let nextReal = when defined(posix): realDir / name else: canonical(path)
          walk(path, nextReal, childRel, ign, acc)
        of pcLinkToDir:
          if name.startsWith(".") or name == "nimcache" or samePath(path, skipDir): continue
          if ign.len > 0 and isIgnored(ign, keyOf(childRel), isDir = true): continue
          walk(path, canonical(path), childRel, ign, acc)
        of pcFile, pcLinkToFile:
          if isSourceExt(name):
            if ign.len > 0 and isIgnored(ign, keyOf(childRel), isDir = false): continue
            acc.add path
    walk(p.dir, top, "", rootIgn, result)

proc cut(line: string): string =
  result = line.strip
  if result.len > MaxHitText:
    var n = MaxHitText
    while n > 0 and (result[n].ord and 0xC0) == 0x80: dec n     # not inside a UTF-8 sequence
    result = result[0 ..< n] & "..."

proc findInFiles*(files: seq[string], o: FindOptions, textOf: TextOf = nil): FindResult =
  if o.text.len == 0: return
  var searcher: Searcher
  try:
    searcher = newSearcher(o.text, SearchOptions(ignoreCase: not o.caseSensitive,
                                                 wholeWord: o.wholeWord, regex: o.regex))
  except RegexError as e:
    result.error = e.msg
    return
  let model = newCodeModel()
  for f in files:
    var text = ""
    let edited = textOf != nil and textOf(f, text)
    if not edited:
      try:
        if getFileSize(f) > MaxFileSize:
          inc result.skipped
          continue
        text = readFile(f)
      except CatchableError:
        inc result.skipped
        continue
    let prefixLen = min(text.len, 4096)
    if text.len > MaxFileSize or (prefixLen > 0 and text.find('\0', 0, prefixLen - 1) >= 0):
      inc result.skipped
      continue
    inc result.scanned
    discard model.loadText(text)
    var lastLine = -1
    var any = false
    for mt in searcher.matches(model):     # streamed: no list of every match
      if mt.a.line == lastLine: continue
      lastLine = mt.a.line
      if result.hits.len >= MaxHits:
        result.truncated = true
        break
      any = true
      result.hits.add FindHit(file: f, line: mt.a.line + 1, col: mt.a.col + 1,
                              text: cut(model.line(mt.a.line)))
    if any: inc result.files
    if result.truncated: break
