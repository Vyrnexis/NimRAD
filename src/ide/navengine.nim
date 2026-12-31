## NimRAD adapter for the standalone `nimnav` Nim & Nimony navigation engine.
##
## Bridges `IdeForm`'s open `UnitEditor` buffers and project toolchain into
## `nimnav` so Go to Definition, Find Usages, Hover, Completion, and Signature
## Help work accurately in-process (for both Nim 2 and Nimony projects) even
## when `nimlangserver` or `nimsuggest` is unavailable.

import std/[os, strutils, sets]
import nimvcl
import nimnav
import ./[ideform, uniteditor, toolchain, codeinsight, nimsource, project, fileio]

type
  NavHit* = object
    file*: string
    line*: int      ## 0-based line
    col*: int       ## 0-based byte column
    detail*: string

var
  gBoundIde: IdeForm = nil
  gLastConfigKey = ""

proc editorFilePath(ed: UnitEditor): string =
  result = ""
  if ed == nil:
    return
  if ed.isExternal:
    if ed.externalPath.len > 0:
      return normalizedPath(absolutePath(ed.externalPath))
    return
  if ed.project == nil:
    return
  let i = ed.project.findUnit(ed.unitName)
  if i >= 0:
    return normalizedPath(absolutePath(ed.project.nimPathOf(ed.project.units[i])))
  if sameIdent(ed.unitName, ed.project.name):
    return normalizedPath(absolutePath(ed.project.mainPath))

proc findOpenEditor(ide: IdeForm, path: string): UnitEditor =
  result = nil
  if ide == nil or path.len == 0:
    return
  let want = fileKey(normalizedPath(absolutePath(path)))
  for e in ide.editors:
    if e == nil or e.code == nil or not e.isNimFile:
      continue
    let ef = editorFilePath(e)
    if ef.len > 0 and fileKey(ef) == want:
      return e

proc editorLines(ed: UnitEditor): seq[string] =
  result = @[]
  if ed == nil or ed.code == nil:
    return
  let n = ed.code.lineCount
  result = newSeqOfCap[string](n)
  for i in 0 ..< n:
    result.add ed.code.lineAt(i)

proc bindBufferHooks(ide: IdeForm) =
  gBoundIde = ide
  setBufferHooks(
    stamp = proc(path: string): string =
      let ed = findOpenEditor(gBoundIde, path)
      if ed != nil and ed.code != nil:
        return $ed.code.model.version
      result = "",
    lines = proc(path: string): seq[string] =
      let ed = findOpenEditor(gBoundIde, path)
      if ed != nil:
        return editorLines(ed)
      result = @[]
  )

proc ensureNavEngine*(ide: IdeForm) =
  ## Ensure `nimnav` is bound to `ide`'s open editors and configured for the
  ## current project's toolchain, search paths, defines, and Nimony mode.
  if ide == nil:
    return
  if gBoundIde != ide:
    bindBufferHooks(ide)
  let p = ide.project
  let dir = if p != nil: p.dir else: ""
  let nimvclPath = if p != nil and p.usesNimvcl(): p.nimvclSrc else: ""
  var extraPaths: seq[string] = @[]
  if nimvclPath.len > 0 and dirExists(nimvclPath):
    extraPaths.add normalizedPath(absolutePath(nimvclPath))
  var defs: seq[string] = @[]
  if p != nil:
    for d in p.defines:
      if d.len > 0:
        defs.add d
  let key = dir & "\0" & extraPaths.join("\0") & "\0" & defs.join(",")
  if key == gLastConfigKey:
    return
  gLastConfigKey = key
  let libDir = nimLibPath()
  discard configureForProject(
    projectDir = dir,
    nim2LibDir = libDir,
    extraSearchPaths = extraPaths,
    defines = defs
  )

proc resetNavEngine*() =
  ## Clear open-editor hooks and cached project configuration (e.g. on project close).
  gBoundIde = nil
  gLastConfigKey = ""
  setBufferHooks(nil, nil)

proc navIsNimony*(ide: IdeForm): bool =
  ## True when the current project is configured in Nimony (Nim 3) mode.
  ensureNavEngine(ide)
  result = isNimonyMode()

proc navDefinition*(ide: IdeForm, ed: UnitEditor, file: string, line, col: int): seq[NavHit] =
  ## Resolve go-to-definition via `nimnav` at 0-based `(line, col)`.
  result = @[]
  if ide == nil or ed == nil or ed.code == nil or file.len == 0:
    return
  ensureNavEngine(ide)
  let lines = editorLines(ed)
  for loc in gotoDefinition(file, lines, line, col):
    result.add NavHit(file: loc.path, line: loc.line, col: loc.col, detail: loc.detail)

proc navReferences*(
    ide: IdeForm,
    ed: UnitEditor,
    file: string,
    line, col: int,
    projectFiles: seq[string]
): seq[NavHit] =
  ## Find semantic references via `nimnav` at 0-based `(line, col)`.
  result = @[]
  if ide == nil or ed == nil or ed.code == nil or file.len == 0:
    return
  ensureNavEngine(ide)
  let lines = editorLines(ed)
  let res = findReferences(file, lines, line, col, projectFiles)
  for loc in res.locations:
    result.add NavHit(file: loc.path, line: loc.line, col: loc.col, detail: loc.detail)

proc navHover*(ide: IdeForm, ed: UnitEditor, file: string, line, col: int): string =
  ## Compute hover documentation/type info via `nimnav` at 0-based `(line, col)`.
  result = ""
  if ide == nil or ed == nil or ed.code == nil or file.len == 0:
    return
  ensureNavEngine(ide)
  let lines = editorLines(ed)
  result = hoverInfo(file, lines, line, col)

proc navCandKind(k: NxKind, member: bool): CandKind =
  if member:
    return ckMember
  case k
  of nxField, nxEnumVal:
    result = ckMember
  of nxParam, nxForVar, nxResult, nxLet, nxVar, nxConst:
    result = ckUnit
  else:
    result = ckSymbol

proc navComplete*(ide: IdeForm, ed: UnitEditor, file: string, line, col: int): seq[Candidate] =
  ## Compute completion candidates via `nimnav` at 0-based `(line, col)`.
  result = @[]
  if ide == nil or ed == nil or ed.code == nil or file.len == 0:
    return
  ensureNavEngine(ide)
  let lines = editorLines(ed)
  let comp = completeAt(file, lines, line, col, maxItems = MaxCandidates)
  var seen = initHashSet[string]()
  for it in comp.items:
    if it.label.len == 0:
      continue
    let key = styleKey(it.label)
    if key in seen:
      continue
    seen.incl key
    result.add Candidate(
      text: it.label,
      kind: navCandKind(it.kind, comp.member),
      detail: it.detail
    )

proc navSignatures*(ide: IdeForm, ed: UnitEditor, file: string, line, col: int): seq[string] =
  ## Compute call signature strings via `nimnav` at 0-based `(line, col)`.
  result = @[]
  if ide == nil or ed == nil or ed.code == nil or file.len == 0:
    return
  ensureNavEngine(ide)
  let lines = editorLines(ed)
  let sigHelp = signatureHelpAt(file, lines, line, col)
  var seen = initHashSet[string]()
  for ov in sigHelp.overloads:
    if ov.signature.len > 0 and ov.signature notin seen:
      seen.incl ov.signature
      result.add ov.signature
