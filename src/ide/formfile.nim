## Form files: `.nif` (NIF s-expressions) is the only format. `.nfm` (the retired
## Delphi-style text) is known only to detect old files for Project > Convert
## Forms to NIF; nimvcl refuses to load them. Everything in the IDE that reads or
## writes a form file goes through here.

import std/[os, strutils]
import nimvcl/dsl/[nfmsyntax, nifform]

const
  NifExt* = ".nif"
  NfmExt* = ".nfm"            ## the retired format, kept for the migration
  FormExts* = [NifExt]

proc isFormFile*(path: string): bool =
  ## A form file by its extension (`.nif`).
  path.splitFile.ext.toLowerAscii in FormExts

proc parseFormAuto*(text: string, path = ""): NfmNode =
  ## Parses form text (NIF; text with no file name is NIF too). Raises
  ## `NfmError`, also for a `.nfm` file name.
  parseFormText(text, path)

proc parseFormFileAt*(path: string): NfmNode =
  parseFormFile(path)

proc boundHandlers*(n: NfmNode, acc: var seq[string]) =
  ## The identifiers events of `n` and its children are bound to.
  for p in n.props:
    if p.name.startsWith("on") and p.value.kind == nvIdent: acc.add p.value.text
  for c in n.children: boundHandlers(c, acc)
