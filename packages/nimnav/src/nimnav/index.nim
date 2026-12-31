## ned's Nim index: what Nim code declares and means, read by ned itself — no compiler, no server.
## Completion, hover, definitions, references, types, template expansion and misspelled names.
## Open buffers are read through `nxBufferStamp` / `nxBufferLines`, which the editor sets.

{.push warning[Uninit]: off, warning[ProveInit]: off.}

import std/[strutils, tables, sets, algorithm, json, times, monotimes, hashes]
when defined(windows): import ./winos as os   # (std/os, with '/' in the paths it makes)
else: import std/os
when defined(windows): import ./winposix as posix
else: import std/posix
import ./text

include index/lex
include index/text
include index/parse
include index/nimscript
include index/macrosyms
include index/scope
include index/diskcache
include index/locals
include index/types
include index/complete
include index/resolve
include index/consteval
include index/layout
include index/effects
include index/concepts
include index/hover
include index/expand
include index/typos
include index/incorder
include index/reshape
include index/signature
when defined(nedMemProbe): include index/memprobe_gen   # (tests/memory/memprobe.py: how big each table is)

proc nxShed*(keep: string) =
  ## (the device short of memory: ui.lowMemory) what can be worked out again goes — every scope but `keep`'s, the
  ## layers no scope left uses, what routines raise and the converters scopes see, the headers and local types read,
  ## the lines and layouts kept, and the parsed files beyond half of nim.indexMemory (never one open in a buffer)
  var gone: seq[string]
  for k in nxScopes.keys:
    if k != keep: gone.add k
  for k in gone:
    nxScopes.del k
    nxScopeUsed.del k
  var used: HashSet[pointer]
  for _, sc in nxScopes:
    for l in sc.refs.layers: used.incl cast[pointer](l)
  var idle: seq[string]
  for k, l in nxLayers:
    if cast[pointer](l) notin used: idle.add k
  for k in idle: nxLayers.del k
  nxRaisesCache.clear(); nxRaisesDeps = 0; nxRsConvCache.clear()
  nxHeaderCache.clear(); nxHeaderBytes = 0; nxLocalTypMemo.clear()
  nxLayHoverCache.clear(); nxFxFwdCache.clear(); nxCpImplCache.clear()
  nxLinesCache.setLen(0); nxLayLines.setLen(0)
  if nxIndexBudget > 0:
    let b = nxIndexBudget
    nxIndexBudget = b div 2
    nxTrimIndex(keep)
    nxIndexBudget = b

proc nxCacheStats*(): string =
  ## (measuring: what the index's caches hold besides the parsed files and the scopes)
  var convRefs, convScopes = 0
  for _, (sc, st, rs) in nxRsConvCache:
    if sc != nil:
      inc convScopes
      convRefs += rs.len
  var typoBytes = 0
  for _, (st, t) in nxTypoText: typoBytes += t.len
  var lines = 0
  for l in nxLinesCache: lines += l.ls.len
  var layLines = 0
  for l in nxLayLines: layLines += l.lines.len
  var memoTabs = 0
  for _, sc in nxScopes:
    if sc.memo != nil: memoTabs += sc.memo.anc.len + sc.memo.alias.len + sc.memo.unions.len + sc.memo.compat.len
  "raises " & $nxRaisesCache.len & ", converters " & $convScopes & " scopes/" & $convRefs & " of them, typo texts " &
    $(typoBytes div 1024) & " KB, lines cached " & $lines & "+" & $layLines & ", auto " & $nxAutoCache.len &
    ", headers " & $nxHeaderCache.len & ", local types " & $nxLocalTypMemo.len & ", concept impls " &
    $nxCpImplCache.len & ", fwd " & $nxFxFwdCache.len & ", type memos " & $memoTabs & ", overlays " & $nxOverlays.len &
    ", macro calls " & $nxMacroSyms.len & ", call sites " & $nxCallSites.len & ", injects " & $nxInjects.len
