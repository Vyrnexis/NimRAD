## One read surface for explicit chat attachments, direct providers and local MCP.
import std/[json, os, sets, strutils, unicode]
import nimvcl
import ./[aibackend, aiforms, aipaths, fastsyms, ideconfig, ideform, messages,
          messagespanel, nimsource, occurrences, project, sha1hex, uniteditor]

const
  ReadTools* = [
    ("@files", "list_files", "", "Available project Nim sources and native forms (bounded)"),
    ("@selection", "get_selection", "", "Current editor selection"),
    ("@file", "read_file", "path", "Project-relative text file, preferring open buffers"),
    ("@symbol", "read_symbol", "name", "Nim declarations by identifier"),
    ("@references", "find_references", "name", "Lexical Nim identifier occurrences"),
    ("@search", "search_text", "text", "Literal text in project Nim sources"),
    ("@diagnostics", "get_diagnostics", "", "Located live and build diagnostics"),
    ("@form", "get_form", "path", "Project-relative native .nif form"),
    ("@schema", "component_schema", "name", "Registered component class")]
  MaxResult = 16384

proc canRead*(ide: IdeForm): bool =
  ## Caller refreshes shared preferences before entering the read boundary.
  result = ide.settings.aiEnabled and ide.ai.enabled() and ide.programsAllowed()

proc permitted(ide: IdeForm, path: string): bool =
  result = path.len > 0 and allowedPath(ide.project.dir(), path) and
    ide.fileTrusted(absolutePath(path, ide.project.dir()))

proc snapshot(ide: IdeForm, path: string, empty = ""): string =
  result = ""
  if not ide.permitted(path): return
  let root = ide.project.dir()
  let full = normalizedPath(absolutePath(path, root))
  if full.endsWith(".nif"):
    result = ide.formSnapshot(full)
    if result.len > 0: return
  for ed in ide.editors:
    let files = ed.watchedFiles()
    if files.len > 0 and normalizedPath(files[0]) == full:
      if ed.code.model.charCount() > 65536: return
      let text = ed.code.text
      return if text.len == 0: empty else: text
    # Never fall back to stale form text if a live snapshot failed.
    if files.len > 1 and normalizedPath(files[1]) == full: return
  result = readContextFile(root, full, empty)

proc fingerprint*(ide: IdeForm, path: string): string =
  ## Tells whether a project file is still what it was. Empty when it may not be read.
  result = ""
  if not ide.permitted(path): return
  let full = normalizedPath(absolutePath(path, ide.project.dir()))
  for ed in ide.editors:
    let files = ed.watchedFiles()
    if files.len > 0 and normalizedPath(files[0]) == full: return sha1Hex(ed.code.text)
    if files.len > 1 and normalizedPath(files[1]) == full: return $ed.changeKey()
  result = sha1Hex(readContextFile(ide.project.dir(), full))

iterator sources(ide: IdeForm, forms: bool): string =
  let active = ide.activeEditor()
  if active != nil:
    let files = active.watchedFiles()
    if files.len > 0: yield files[0]
    if forms and files.len > 1: yield files[1]
  for ed in ide.editors:
    let files = ed.watchedFiles()
    if files.len > 0: yield files[0]
    if forms and files.len > 1: yield files[1]
  let p = ide.project
  if p.hasMainFile(): yield p.mainPath()
  for unit in p.units:
    yield p.nimPathOf(unit)
    if forms and unit.nfmPath.len > 0: yield p.nfmPathOf(unit)
  for path in p.folderIndex.nimFiles: yield absolutePath(path, p.dir())

proc sourcePaths(ide: IdeForm, listing: bool): seq[string] =
  # Bound the index scan, including repeated paths. No directory walk.
  result = @[]
  var seen = initHashSet[string]()
  var examined = 0
  for file in ide.sources(listing):
    inc examined
    if examined > 256: break
    if not (file.endsWith(".nim") or (listing and file.endsWith(".nif"))): continue
    if seen.containsOrIncl(file): continue
    result.add(file)
    if result.len >= (if listing: 65 else: 48): break

proc search(ide: IdeForm, tool, arg: string): string =
  result = ""
  let listing = tool == "list_files"
  if not listing and (arg.len == 0 or (tool != "search_text" and not isValidNimIdent(arg))): return
  var budget = 256 * 1024
  for index, path in ide.sourcePaths(listing):
    if listing:
      if index >= 64 or result.len >= MaxResult:
        result.add("[truncated]\n")
        return
      if ide.permitted(path):
        let label = relativePath(path, ide.project.dir())
        if '\n' notin label and '\r' notin label: result.add(label & "\n")
      continue
    if budget <= 0: break
    let src = redactContext(ide.snapshot(path))
    budget -= src.len
    if src.len == 0: continue
    let label = relativePath(path, ide.project.dir())
    let lines = splitSourceLines(src)
    template hit(i: int) =
      result.add(label & ":" & $(i + 1) & " " & lines[i] & "\n")
      if result.len > MaxResult: return
    case tool
    of "read_symbol":
      for sym in extractNimSyms(src).syms:
        if sameIdent(sym.name, arg) and sym.line in 0..<lines.len:
          hit(sym.line)
    of "find_references":
      for span in findIdentSpans(src, arg): hit(span.line)
    else:
      for i, line in lines:
        if arg in line: hit(i)

  if result.len == 0: result = "[no matches]"

proc collect(ide: IdeForm, tool, arg: string): string =
  result = ""
  case tool
  of "get_selection":
    let ed = ide.activeEditor()
    if ed == nil or not ed.code.hasSelection(): return
    let files = ed.watchedFiles()
    if files.len == 0 or not ide.permitted(files[0]): return
    # A selection may omit the key name or the PEM header. Reject ranges
    # touching masked lines instead of applying offsets to rewritten text.
    if ed.code.model.charCount() > MaxContextBytes: return
    let source = ed.code.text
    let masked = redactContext(source)
    if masked != source:
      let before = splitSourceLines(source)
      let after = splitSourceLines(masked)
      let sel = ed.code.selection()
      if before.len != after.len: return
      for i in sel.startPos().line..sel.endPos().line:
        if i notin 0..<before.len or before[i] != after[i]: return
    result = relativePath(files[0], ide.project.dir()) & "\n" & ed.code.selectedText()
  of "read_file", "get_form":
    if tool == "get_form" and not arg.endsWith(".nif"): return
    result = ide.snapshot(arg, "[empty file]")
  of "list_files", "read_symbol", "find_references", "search_text":
    result = ide.search(tool, arg)
  of "component_schema": result = ide.componentSchema(arg)
  of "get_diagnostics":
    template appendMessages(items: untyped) =
      for i, msg in items:
        if i >= 128: break
        if msg.line > 0 and ide.permitted(msg.file):
          let root = ide.project.dir()
          result.add(relativePath(absolutePath(msg.file, root), root) & ":" & $msg.line &
            ":" & $msg.col & " " & $msg.kind & " " & msg.text.split('\n', 1)[0] & "\n")
          if result.len > MaxResult: return
    appendMessages(ide.messages.liveDiags)
    appendMessages(ide.messages.msgs)
    if result.len == 0: result = "[no visible diagnostics]"
  else: discard

proc readTool*(ide: IdeForm, tool: string, arg = ""): string =
  ## Empty means denied or unavailable. Never expose filesystem errors.
  result = ""
  if not ide.canRead() or arg.len > 1024 or '\0' in arg: return
  try:
    let raw = ide.collect(tool, arg)
    if '\0' in raw or validateUtf8(raw) >= 0: return
    if tool == "component_schema":
      return if raw.len <= 65536: raw else: ""
    result = redactContext(raw)
    if result.len > MaxResult:
      var stop = MaxResult
      while (ord(result[stop]) and 0xc0) == 0x80: dec stop
      result.setLen(stop)
      result.add("\n[truncated]")
  except CatchableError:
    result = ""

proc caretContext*(ide: IdeForm, ed: UnitEditor, before, after: int): tuple[path, before, after: string] =
  ## Whole lines around the caret, up to so many bytes on each side, under the rules
  ## of an attachment. An empty path means that nothing here may be sent.
  result = ("", "", "")
  if not ide.canRead() or ed.code.model.charCount() > 65536: return
  let files = ed.watchedFiles()
  if files.len == 0 or not files[0].endsWith(".nim") or not ide.permitted(files[0]): return
  let path = relativePath(files[0], ide.project.dir())
  let source = ed.code.text
  if '\n' in path or '\r' in path or '\0' in source or validateUtf8(source) >= 0: return
  # Mask the whole file, because a cut could separate a secret from its name.
  let lines = splitSourceLines(redactContext(source))
  let caret = ed.code.caretPos()
  if lines.len != ed.code.lineCount or lines[caret.line] != ed.code.lineAt(caret.line): return
  let line = lines[caret.line]
  # Other control characters would grow the request past its approved cost.
  for c in source:
    if c < ' ' and c notin {'\t', '\n', '\r'}: return
  if line.len > before or line.len - caret.col > after or redactContext(path) != path: return
  var first = caret.line
  var size = line.len
  while first > 0 and size + lines[first - 1].len < before:
    dec first
    size += lines[first].len + 1
  result.before = lines[first ..< caret.line].join("\n")
  if first < caret.line: result.before.add("\n")
  result.before.add(line[0 ..< caret.col])
  result.after = line[caret.col .. ^1]
  for i in caret.line + 1 ..< lines.len:
    if result.after.len + lines[i].len >= after: break
    result.after.add("\n" & lines[i])
  result.path = path

proc toolDefinitions*(): JsonNode =
  ## The MCP shape. Direct providers translate it to their own.
  result = newJArray()
  for (_, name, key, description) in ReadTools:
    var schema = %*{"type":"object","properties":{},"additionalProperties":false}
    if key.len > 0:
      schema["properties"][key] = %*{"type":"string","maxLength":1024}
      schema["required"] = %*[key]
    result.add(%*{"name":name,"description":description,"inputSchema":schema,
      "annotations":{"readOnlyHint":true}})

proc callTool*(ide: IdeForm, name: string, args: JsonNode): string =
  ## Empty for unknown tools, extra arguments and denied reads.
  result = ""
  if args != nil and args.kind != JObject: return
  for (_, tool, key, _) in ReadTools:
    if tool != name: continue
    if key.len == 0:
      if args == nil or args.len == 0: return ide.readTool(tool)
    elif args != nil and args.len == 1 and args{key}.getStr().len > 0:
      return ide.readTool(tool, args[key].getStr())

proc inspectContext*(ide: IdeForm, input: string): tuple[ok: bool, text: string] =
  ## Resolve one reference per line. A failed item blocks the entire attachment.
  result = (false, "")
  if input.len > 4096: return
  var count = 0
  for raw in input.splitLines():
    let line = strutils.strip(raw)
    if line.len == 0: continue
    inc count
    if count > 8: return
    let parts = line.split(' ', 1)
    let arg = if parts.len == 2: strutils.strip(parts[1]) else: ""
    var content = ""
    for (tag, tool, key, _) in ReadTools:
      if parts[0] == tag and (key.len == 0) == (arg.len == 0):
        content = ide.readTool(tool, arg)
        break
    if content.len == 0: return
    result.text.add(redactContext(line) & "\n" & content & "\n")
    if result.text.len > 24576: return
  result.ok = true
