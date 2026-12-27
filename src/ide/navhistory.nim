## Pure jump-history stack for Navigate Back / Forward (`Alt+Left` / `Alt+Right`).

import std/os
import ./fileio

const MaxNavHistory* = 100

type
  NavLocation* = object
    file*: string
    line*: int  ## 0-based
    col*: int   ## 0-based

  NavHistory* = object
    items: seq[NavLocation]
    index: int = -1

func sameFile(a, b: string): bool {.inline.} =
  cmpPaths(a, b) == 0

func nearSame(a, b: NavLocation): bool {.inline.} =
  sameFile(a.file, b.file) and abs(a.line - b.line) <= 1

func normalizeLoc(loc: NavLocation): NavLocation {.inline.} =
  result = loc
  if result.file.len > 0:
    result.file = normalizedPath(result.file)

proc len*(h: NavHistory): int =
  ## Number of recorded locations in the history stack.
  h.items.len

proc clear*(h: var NavHistory) =
  ## Resets the history stack to empty.
  h.items.setLen(0)
  h.index = -1

proc moved*(h: var NavHistory, oldPath, newPath: string) =
  ## A file or folder was renamed: the places in it stay reachable.
  for loc in h.items.mitems: loc.file = movedPath(loc.file, oldPath, newPath)

proc canBack*(h: NavHistory): bool =
  ## True when there is an earlier location to navigate back to.
  h.items.len > 0 and h.index > 0 and h.index < h.items.len

proc canForward*(h: NavHistory): bool =
  ## True when there is a forward location to navigate forward to.
  h.items.len > 0 and h.index >= 0 and h.index < h.items.high

proc current*(h: NavHistory): tuple[ok: bool, loc: NavLocation] =
  ## Returns the location at the current history cursor, if any.
  if h.items.len > 0 and h.index >= 0 and h.index < h.items.len:
    (true, h.items[h.index])
  else:
    (false, NavLocation())

proc record*(h: var NavHistory, loc: NavLocation) =
  ## Records `loc`, normalizing the path, truncating forward entries,
  ## deduplicating adjacent lines in the same file, and capping at `MaxNavHistory`.
  if loc.file.len == 0:
    return
  let normLoc = normalizeLoc(loc)
  if normLoc.file.len == 0:
    return
  if h.items.len == 0 or h.index < 0:
    h.items.setLen(0)
    h.items.add(normLoc)
    h.index = 0
    return
  if h.index >= h.items.len:
    h.index = h.items.high
  if h.index < h.items.high:
    h.items.setLen(h.index + 1)
  if nearSame(h.items[h.index], normLoc):
    h.items[h.index].line = normLoc.line
    h.items[h.index].col = normLoc.col
    return
  h.items.add(normLoc)
  h.index = h.items.high
  if h.items.len > MaxNavHistory:
    let drop = h.items.len - MaxNavHistory
    h.items = h.items[drop .. ^1]
    h.index = max(0, h.index - drop)

proc back*(h: var NavHistory, currentLoc: NavLocation): tuple[ok: bool, loc: NavLocation] =
  ## Navigates one step back. When at the tail and `currentLoc` differs from
  ## the current entry, pushes `currentLoc` first so `forward` can return to it.
  if h.items.len == 0 or h.index < 0:
    return (false, NavLocation())
  if h.index >= h.items.len:
    h.index = h.items.high
  if h.index == h.items.high and currentLoc.file.len > 0:
    let normCur = normalizeLoc(currentLoc)
    if normCur.file.len > 0 and not nearSame(h.items[h.index], normCur):
      h.record(normCur)
  if not h.canBack:
    return (false, NavLocation())
  dec h.index
  (true, h.items[h.index])

proc forward*(h: var NavHistory): tuple[ok: bool, loc: NavLocation] =
  ## Navigates one step forward if forward history is available.
  if not h.canForward:
    return (false, NavLocation())
  inc h.index
  (true, h.items[h.index])
