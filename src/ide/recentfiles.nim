## Pure MRU (most-recently-used) file list for the Recent Files Switcher (`Ctrl+E`).

import std/os
import ./fileio

const MaxRecentFiles* = 30

type
  RecentFiles* = object
    paths: seq[string]

proc len*(r: RecentFiles): int =
  ## Number of tracked recent files.
  r.paths.len

proc clear*(r: var RecentFiles) =
  ## Clears all tracked recent files.
  r.paths.setLen(0)

proc touch*(r: var RecentFiles, path: string) =
  ## Records `path` as most recently used, deduplicating normalized paths and
  ## capping the list at `MaxRecentFiles`.
  if path.len == 0:
    return
  let norm = normalizedPath(path)
  if norm.len == 0:
    return
  var i = 0
  while i < r.paths.len:
    if cmpPaths(r.paths[i], norm) == 0:
      r.paths.delete(i)
    else:
      inc i
  r.paths.insert(norm, 0)
  if r.paths.len > MaxRecentFiles:
    r.paths.setLen(MaxRecentFiles)

proc remove*(r: var RecentFiles, path: string) =
  ## Removes any entry matching `path` after normalization, and the entries
  ## inside it when it is a folder.
  if path.len == 0:
    return
  let norm = normalizedPath(path)
  if norm.len == 0:
    return
  var i = 0
  while i < r.paths.len:
    if isAt(r.paths[i], norm):
      r.paths.delete(i)
    else:
      inc i

proc moved*(r: var RecentFiles, oldPath, newPath: string) =
  ## A file or folder was renamed: its entries keep their place under the new name.
  for p in r.paths.mitems: p = movedPath(p, oldPath, newPath)

proc items*(r: RecentFiles, excludeCurrent = ""): seq[string] =
  ## Returns MRU paths newest-first. When `excludeCurrent` matches the head
  ## entry, moves it to the end so the previously visited file is first.
  if r.paths.len == 0:
    return @[]
  if excludeCurrent.len > 0:
    let normCur = normalizedPath(excludeCurrent)
    if normCur.len > 0 and cmpPaths(r.paths[0], normCur) == 0:
      result = newSeqOfCap[string](r.paths.len)
      for i in 1 ..< r.paths.len:
        result.add(r.paths[i])
      result.add(r.paths[0])
      return
  result = r.paths
