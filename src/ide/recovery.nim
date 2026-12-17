## Recovery copies of unsaved work: the store, without any UI.
##
## An editor with unsaved changes writes its text now and then (see
## `recoverycmds`) to `<base>/recovery/<project key>/`:
##
## * `<unit>.nim`: the code, when it is modified;
## * `<unit>.nif`: the form text, when the form is modified;
## * `<unit>.json`: the manifest (`RecoveryManifest`), written last.
##
## `<base>` is the folder of the settings file and the project key is the
## SHA-1 of the canonical project folder (as the Terminal history has it).
## Nothing is written into the project. A save, a discard, a clean close and a
## normal quit delete the copies, so whatever is left means the IDE stopped
## unexpectedly; `listRecovery` finds it when the project is opened again.

import std/[json, os, strutils, times]
import ./[fileio, sha1hex]

const
  MaxHashBytes* = 1024 * 1024
    ## Larger files get no SHA-1 in the manifest (the size and time still
    ## tell). Hashing 1 MB takes about 5 ms, once per editing session.

type
  DiskState* = object
    ## A file on disk as it was when editing began.
    stamp*: string        ## `fileio.fileStamp` ("" = the file was not there)
    size*: int64
    mtime*: float         ## seconds since the epoch
    sha1*: string         ## of the content ("" = not computed)

  RecoveryManifest* = object
    unit*: string         ## the unit's name (the project's name for the program file)
    nimFile*: string      ## the unit's `.nim`
    formFile*: string     ## its form file ("" for a plain unit)
    time*: float          ## when the copy was written (seconds since the epoch, UTC)
    hasCode*, hasForm*: bool  ## which texts were copied
    nimDisk*, formDisk*: DiskState

  DiskStatus* = enum
    dsUnchanged    ## the file is as it was when editing began
    dsChanged      ## someone changed (or made) the file since
    dsMissing      ## the file is gone

proc projectKey*(projectDir: string): string =
  ## The SHA-1 of the canonical project folder (lower case where file names
  ## ignore case), as `terminalpanel.historyFilePath` keys the Terminal history.
  let key = when defined(windows) or defined(macosx): canonicalPath(projectDir).toLowerAscii()
            else: canonicalPath(projectDir)
  sha1Hex(key)

proc recoveryDir*(base, projectDir: string): string =
  ## Where the recovery copies of the project in `projectDir` go.
  base / "recovery" / projectKey(projectDir)

proc safeName*(unit: string): string =
  ## `unit` usable as a file name (unit names are identifiers; anything else
  ## becomes `_`).
  result = newStringOfCap(unit.len)
  for c in unit:
    result.add(if c in {'a'..'z', 'A'..'Z', '0'..'9', '_', '-', '.'}: c else: '_')
  if result.len == 0 or result[0] == '.': result = "_" & result

proc codePath*(dir, unit: string): string = dir / safeName(unit) & ".nim"
proc formPath*(dir, unit: string): string = dir / safeName(unit) & ".nif"
proc manifestPath*(dir, unit: string): string = dir / safeName(unit) & ".json"

proc diskState*(path: string, stamp = "", hash = true): DiskState =
  ## `path` as it is now. `stamp` (when given) is the stamp an editor read the
  ## file with: the content is hashed only while the file still has it, so the
  ## SHA-1 belongs to the text the editing started from.
  let now = fileStamp(path)
  result.stamp = if stamp.len > 0: stamp else: now
  if result.stamp.len == 0: return
  let bar = result.stamp.find('|')
  if bar > 0:
    try:
      result.size = parseBiggestInt(result.stamp[0 ..< bar])
      result.mtime = parseFloat(result.stamp[bar + 1 .. ^1])
    except ValueError: discard
  if hash and now == result.stamp and result.size <= MaxHashBytes:
    try: result.sha1 = sha1Hex(readFile(path))
    except CatchableError: discard

proc diskStatus*(saved: DiskState, path: string): DiskStatus =
  ## Whether the file at `path` is still what the editing started from. A
  ## changed stamp with the same SHA-1 (a touch, a checkout of the same text)
  ## counts as unchanged.
  let now = fileStamp(path)
  if now.len == 0: return (if saved.stamp.len == 0: dsUnchanged else: dsMissing)
  if now == saved.stamp: return dsUnchanged
  if saved.sha1.len > 0:
    try:
      if sha1Hex(readFile(path)) == saved.sha1: return dsUnchanged
    except CatchableError: discard
  dsChanged

proc `%`(d: DiskState): JsonNode =
  %*{"stamp": d.stamp, "size": d.size, "mtime": d.mtime, "sha1": d.sha1}

proc toDiskState(j: JsonNode): DiskState =
  if j == nil or j.kind != JObject: return
  result.stamp = j{"stamp"}.getStr
  result.size = j{"size"}.getBiggestInt
  result.mtime = j{"mtime"}.getFloat
  result.sha1 = j{"sha1"}.getStr

proc toJson*(m: RecoveryManifest): JsonNode =
  %*{"unit": m.unit, "nimFile": m.nimFile, "formFile": m.formFile,
     "time": m.time, "hasCode": m.hasCode, "hasForm": m.hasForm,
     "nimDisk": %m.nimDisk, "formDisk": %m.formDisk}

proc parseManifest*(text: string, m: var RecoveryManifest): bool =
  ## False when `text` is not a manifest.
  try:
    let j = parseJson(text)
    if j.kind != JObject or j{"unit"}.getStr.len == 0: return false
    m.unit = j{"unit"}.getStr
    m.nimFile = j{"nimFile"}.getStr
    m.formFile = j{"formFile"}.getStr
    m.time = j{"time"}.getFloat
    m.hasCode = j{"hasCode"}.getBool
    m.hasForm = j{"hasForm"}.getBool
    m.nimDisk = toDiskState(j{"nimDisk"})
    m.formDisk = toDiskState(j{"formDisk"})
    m.hasCode or m.hasForm
  except CatchableError:
    false

proc writeRecovery*(dir: string, m: RecoveryManifest, code, form: string) =
  ## Writes the copy of one unit (each file atomically; the manifest last, so a
  ## crash in between leaves the previous complete copy or none). A text that
  ## is not part of this copy is removed. Raises on a write error.
  createDir dir
  if m.hasCode: writeFileAtomic(codePath(dir, m.unit), code)
  elif fileExists(codePath(dir, m.unit)): removeFile codePath(dir, m.unit)
  if m.hasForm: writeFileAtomic(formPath(dir, m.unit), form)
  elif fileExists(formPath(dir, m.unit)): removeFile formPath(dir, m.unit)
  writeFileAtomic(manifestPath(dir, m.unit), $m.toJson & "\n")

proc removeRecovery*(dir, unit: string): bool {.discardable.} =
  ## Deletes the copy of `unit` (true when there was one); the project's folder
  ## goes too once it is empty. Errors are ignored.
  for f in [manifestPath(dir, unit), codePath(dir, unit), formPath(dir, unit)]:
    if fileExists(f):
      result = true
      try: removeFile f
      except OSError: discard
  try:
    var empty = true
    for _ in walkDir(dir):
      empty = false
      break
    if empty and dirExists(dir): removeDir dir
  except OSError: discard

proc hasRecovery*(dir, unit: string): bool = fileExists(manifestPath(dir, unit))

proc listRecovery*(dir: string): seq[RecoveryManifest] =
  ## The copies in `dir`, oldest first; unreadable ones are skipped.
  if not dirExists(dir): return
  for kind, path in walkDir(dir):
    if kind != pcFile or not path.endsWith(".json"): continue
    var m: RecoveryManifest
    try:
      if parseManifest(readFile(path), m) and safeName(m.unit) & ".json" == path.extractFilename:
        result.add m
    except CatchableError: discard
  for i in 1 ..< result.len:
    var j = i
    while j > 0 and result[j - 1].time > result[j].time:
      swap(result[j - 1], result[j])
      dec j

proc readRecoveredCode*(dir, unit: string): string =
  try: readFile(codePath(dir, unit)) except CatchableError: ""

proc readRecoveredForm*(dir, unit: string): string =
  try: readFile(formPath(dir, unit)) except CatchableError: ""

proc recoveredCopyPath*(original: string): string =
  ## `<name>.recovered<ext>` beside `original`; `.recovered2`, `.recovered3`...
  ## when that exists already.
  let (d, name, ext) = splitFile(original)
  result = d / name & ".recovered" & ext
  var n = 2
  while fileExists(result) and n < 1000:
    result = d / name & ".recovered" & $n & ext
    inc n

proc formatLocalTime*(t: float): string =
  ## `t` (seconds since the epoch) as local `yyyy-MM-dd HH:mm:ss`.
  fromUnixFloat(t).local.format("yyyy-MM-dd HH:mm:ss")
