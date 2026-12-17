## Writing the user's files: a crash or a full disk in the middle of a write
## must not leave a truncated file behind.

import std/[os, strutils, times]

proc toPosixPath*(path: string): string =
  ## `path` with `/` separators.
  path.replace('\\', '/')

proc relPosix*(path, base: string): string =
  ## `path` relative to `base`, with `/` separators (how paths are stored and imported).
  relativePath(path, base).toPosixPath

proc canonicalPath*(path: string): string =
  ## Absolute path with symlinks resolved; when `path` itself does not exist yet,
  ## resolves symlinks on its deepest existing parent directory.
  var cur = normalizedPath(absolutePath(path))
  try: return expandFilename(cur)
  except OSError: discard
  var tail: seq[string]
  while cur.len > 0:
    let parent = parentDir(cur)
    let leaf = extractFilename(cur)
    if parent == cur or leaf.len == 0: break
    tail.add leaf
    cur = parent
    try:
      var res = expandFilename(cur)
      for i in countdown(tail.high, 0): res = res / tail[i]
      return normalizedPath(res)
    except OSError: discard
  normalizedPath(absolutePath(path))

proc fileStamp*(path: string): string =
  ## Size and modification time ("" when the file is not there): what the
  ## editors compare to notice a change on disk.
  try:
    let i = getFileInfo(path)
    $i.size & "|" & $i.lastWriteTime.toUnixFloat
  except OSError: ""

var atomicWriteHook*: proc(path: string) {.closure.}
  ## Tests only: called with the path before every `writeFileAtomic`; raising
  ## from it simulates a write that fails.

proc writeFileAtomic*(path, content: string) =
  ## Writes to a temporary file next to `path` and renames it over `path`. The
  ## file keeps its permissions, a symbolic link is written through (the link
  ## stays, its target is replaced), and the temporary name has the process id,
  ## so two instances of the IDE do not use the same one.
  if atomicWriteHook != nil: atomicWriteHook(path)
  var target = path
  if symlinkExists(path):
    try: target = expandFilename(path)
    except OSError: discard                  # a dangling link: replaced as before
  let tmp = target & "." & $getCurrentProcessId() & ".tmp"
  try:
    writeFile(tmp, content)
    if fileExists(target):
      try: setFilePermissions(tmp, getFilePermissions(target))
      except OSError: discard
    moveFile(tmp, target)
  except CatchableError:
    try: removeFile tmp
    except OSError: discard
    raise
