## Pure breadcrumb trail computation for the active editor's caret line.

import ./fastsyms

type
  BreadcrumbKind* = enum
    bkFile, bkType, bkRoutine, bkConst, bkVar

  BreadcrumbItem* = object
    kind*: BreadcrumbKind
    label*: string
    line*: int  ## 0-based
    col*: int   ## 0-based

func toBreadcrumbKind(s: FastSym): tuple[ok: bool, kind: BreadcrumbKind] =
  if s.kind.isRoutine:
    (true, bkRoutine)
  elif s.kind.isTypeKind:
    (true, bkType)
  elif s.kind == fskConst and s.container.len == 0:
    (true, bkConst)
  elif s.kind in {fskVar, fskLet} and s.container.len == 0:
    (true, bkVar)
  else:
    (false, bkFile)

func symbolSpanEnd(s: FastSym): int {.inline.} =
  if s.endLine >= s.line:
    s.endLine
  elif s.scopeTo != high(int) and s.scopeTo >= s.line:
    s.scopeTo
  else:
    s.line

func isPreferredKind(k: BreadcrumbKind): bool {.inline.} =
  k in {bkRoutine, bkType}

proc breadcrumbsAt*(fileName: string, syms: FileSyms, line: int): seq[BreadcrumbItem] =
  ## Computes the breadcrumb trail at 0-based `line` from pre-extracted `syms`.
  if fileName.len > 0:
    result.add(BreadcrumbItem(kind: bkFile, label: fileName, line: 0, col: 0))

  var bestIdx = -1
  var bestKind = bkFile
  var bestSpan = high(int)
  var bestLine = -1

  for i, s in syms.syms:
    let (ok, bKind) = toBreadcrumbKind(s)
    if not ok:
      continue
    let spanEnd = symbolSpanEnd(s)
    if line < s.line or line > spanEnd:
      continue
    let span = spanEnd - s.line
    if bestIdx < 0:
      bestIdx = i
      bestKind = bKind
      bestSpan = span
      bestLine = s.line
    else:
      let curPref = isPreferredKind(bestKind)
      let newPref = isPreferredKind(bKind)
      if (newPref and not curPref) or
         (newPref == curPref and (span < bestSpan or (span == bestSpan and s.line >= bestLine))):
        bestIdx = i
        bestKind = bKind
        bestSpan = span
        bestLine = s.line

  if bestIdx >= 0:
    let s = syms.syms[bestIdx]
    result.add(BreadcrumbItem(kind: bestKind, label: s.name, line: s.line, col: s.col))

proc breadcrumbsAt*(fileName, src: string, line: int): seq[BreadcrumbItem] =
  ## Convenience overload that extracts symbols from `src` and computes the
  ## breadcrumb trail at 0-based `line`.
  breadcrumbsAt(fileName, extractNimSyms(src), line)

proc formatBreadcrumbs*(items: openArray[BreadcrumbItem]): string =
  ## Joins breadcrumb item labels with `"  ›  "`.
  for i, item in items:
    if i > 0:
      result.add("  ›  ")
    result.add(item.label)
