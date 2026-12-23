## Form files: `.nif` (NIF s-expressions) is the only format. `.nfm` (the retired
## Delphi-style text) is known only to detect old files for Project > Convert
## Forms to NIF; nimvcl refuses to load them. Form text is read with nimvcl's
## `parseFormText` / `parseFormFile`; this module has the extensions and
## `boundHandlers`.

import std/[os, strutils]
import nimvcl/dsl/nfmsyntax

const
  NifExt* = ".nif"
  NfmExt* = ".nfm"            ## the retired format, kept for the migration

proc isFormFile*(path: string): bool =
  ## A form file by its extension (`.nif`).
  path.splitFile.ext.toLowerAscii == NifExt

proc boundHandlers*(n: NfmNode, acc: var seq[string]) =
  ## The identifiers events of `n`, its children, and its frame overrides are bound to.
  if n == nil: return
  for p in n.props:
    if p.name.startsWith("on") and p.value.kind == nvIdent: acc.add p.value.text
  for c in n.children: boundHandlers(c, acc)
  for o in n.overrides: boundHandlers(o, acc)
