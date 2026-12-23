import std/[assertions, atomics, os, strutils, tempfiles]
import ide/[findinfiles, folderproject, project]
import nimvcl/controls/[codemodel, search]

proc exercise() =
  let dir = expandFilename(createTempDir("nimrad-project-search-", ""))
  defer: removeDir(dir)
  let path = dir / "main.nim"
  let project = Project(filePath: dir / "app.nimproj", mainFile: "main.nim", outputDir: "build")
  let opts = FindOptions(text: "cat", wholeWord: true)
  let raw = "\xEF\xBB\xBFé cat CAT\r\ncatdog\ncat\rCat\r\n"
  writeFile(path, raw)

  block rawByteRanges:
    let input = searchInput(project, opts, keepMatches = true)
    project.mainFile = "elsewhere.nim"
    let r = searchProject(input)
    project.mainFile = "main.nim"
    doAssert r.hits.len == 3 and r.sources.len == 1
    doAssert r.hits[0].col == 4
    let s = r.sources[0]
    doAssert s.kind == skDisk and s.file == path and s.sourcePath == path
    doAssert s.original == raw and s.spans.len == 4
    doAssert s.spans[0].match == ((0, 3), (0, 6))
    doAssert s.spans[1].match == ((0, 7), (0, 10))
    var edited = s.original
    for i in countdown(s.spans.high, 0):
      let span = s.spans[i]
      doAssert s.original[span.first ..< span.past].toLowerAscii == "cat"
      edited[span.first ..< span.past] = "x"
    doAssert edited == "\xEF\xBB\xBFé x x\r\ncatdog\nx\rx\r\n"
    doAssert searchProject(searchInput(project, opts)).sources.len == 0

  block regexCaptures:
    let o = FindOptions(text: "(c)(at)", wholeWord: true, regex: true)
    let r = searchProject(searchInput(project, o, true))
    doAssert not r.incomplete and r.sources.len == 1
    let s = r.sources[0]
    let model = newCodeModel(s.original)
    let matcher = newSearcher(o.text, SearchOptions(regex: true, ignoreCase: true, wholeWord: true))
    doAssert matcher.replacementFor(model, s.spans[0].match, "$2$1") == "atc"
    doAssert matcher.replacementFor(model, s.spans[1].match, "$2$1") == "ATC"

  block zeroWidth:
    let input = searchInput(project, FindOptions(text: "$", regex: true), keepMatches = true)
    let s = searchProject(input).sources[0]
    doAssert s.spans.len == 5
    doAssert s.spans[0].first == raw.find('\r')
    for span in s.spans: doAssert span.first == span.past
    doAssert s.spans[^1].first == raw.len

  block bufferSnapshot:
    var input = searchInput(project, opts, keepMatches = true)
    var text = "cat cat"
    input.addBuffer(path, text, skCode)
    text[0] = 'b'
    let s = searchProject(input).sources[0]
    doAssert s.original == "cat cat" and s.kind == skCode and s.spans.len == 2
    doAssert s.sourcePath == path and readFile(path) == raw
    when defined(posix):
      let alias = dir / "alias.nim"
      createSymlink(path, alias)
      var folder = searchInput(project, FindOptions(text: "cat", scope: fsFolder), true)
      folder.addBuffer(path, text, skCode)
      let viaAlias = searchProject(folder).sources[0]
      doAssert viaAlias.file == alias and viaAlias.sourcePath == path
      doAssert viaAlias.original == text and viaAlias.kind == skCode
      let disk = searchProject(searchInput(project, FindOptions(text: "cat", scope: fsFolder), true))
      doAssert disk.sources.len == 2 and disk.sources[0].sourcePath == disk.sources[1].sourcePath
      removeFile(alias)

  block safeLimits:
    var input = searchInput(project, opts, keepMatches = true)
    input.addBuffer(path, "x".repeat(MaxFileSize + 1), skCode)
    let huge = searchProject(input)
    doAssert huge.skipped == 1 and huge.scanned == 0
    removeFile(path)
    let missing = searchProject(searchInput(project, opts))
    doAssert missing.incomplete and missing.skipped == 1
    writeFile(path, "cat\x00cat")
    doAssert searchProject(searchInput(project, opts)).skipped == 1
    writeFile(path, "cat" & "x".repeat(4096) & "\0tail")
    let binary = searchProject(searchInput(project, opts, true))
    doAssert binary.skipped == 1 and binary.sources.len == 0
    writeFile(path, "cat \xff")
    let invalid = searchProject(searchInput(project, opts, true))
    doAssert invalid.hits.len == 1 and invalid.sources.len == 0 and invalid.invalidSources == 1
    writeFile(path, "cat ".repeat(MaxSearchSpans + 1) & "\ncat")
    let dense = searchProject(searchInput(project, opts, true))
    doAssert dense.matchLimit and dense.sources.len == 0 and dense.hits.len == 2
    writeFile(path, "cat\n".repeat(MaxHits + 1))
    let many = searchProject(searchInput(project, opts, true))
    doAssert many.truncated and many.hits.len == MaxHits and many.sources.len == 0
    var cancel: Atomic[bool]
    cancel.store(true)
    let stopped = searchProject(input, addr cancel)
    doAssert stopped.cancelled and stopped.scanned == 0

  block fileCap:
    writeFile(path, "")
    for i in 1 ..< MaxFiles: writeFile(dir / ($i & ".nim"), "")
    writeFile(dir / ".gitignore", "ignored.nim\n")
    writeFile(dir / "ignored.nim", "cat")
    let folder = searchInput(project, FindOptions(text: "cat", scope: fsFolder))
    let exact = searchProject(folder)
    doAssert exact.scanned == MaxFiles and not exact.fileLimit
    writeFile(dir / "z.nim", "cat")
    let limited = searchProject(folder)
    doAssert limited.incomplete and limited.fileLimit and limited.scanned == MaxFiles and limited.hits.len == 0

  block folderProjectScope:
    let fdir = expandFilename(createTempDir("nimrad-folder-search-", ""))
    defer: removeDir(fdir)
    createDir(fdir / "src")
    createDir(fdir / "bin")
    createDir(fdir / "node_modules")
    writeFile(fdir / "src" / "app.nim", "let needle = 1\n")
    writeFile(fdir / "bin" / "gen.nim", "let needle = 2\n")
    writeFile(fdir / "node_modules" / "dep.nim", "let needle = 3\n")
    writeFile(fdir / "notes.md", "# needle\n")
    let fp = openFolderProject(fdir)
    discard fp.registerFolderFile(fdir / "notes.md")
    # Folder fsUnits excludes empty mainPath and non-Nim lazily-registered units
    let unitFiles = fp.projectFiles(fsUnits)
    doAssert unitFiles.len == 1 and unitFiles[0].endsWith("app.nim")
    # Folder fsFolder skips bin/ and node_modules/
    let fr = searchProject(searchInput(fp, FindOptions(text: "needle", scope: fsFolder)))
    doAssert not fr.incomplete and fr.hits.len == 1
    doAssert fr.hits[0].file.endsWith("app.nim")

exercise()
