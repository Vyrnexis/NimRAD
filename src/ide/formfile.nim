## Form file formats: `.nfm` (Delphi-style text) and `.nif` (NIF s-expressions).
## The format of a file follows its extension (nimvcl's rule); text that has no
## file name is told apart by its first character. Everything in the IDE that
## reads or writes a form file goes through here, so `.nif` is treated exactly
## like `.nfm`.

import std/[os, strutils]
import nimvcl/dsl/[nfmsyntax, nifform]

const
  NfmExt* = ".nfm"
  NifExt* = ".nif"
  FormExts* = [NfmExt, NifExt]

proc isFormFile*(path: string): bool =
  ## A form file by its extension (`.nfm` or `.nif`).
  path.splitFile.ext.toLowerAscii in FormExts

proc isNifPath*(path: string): bool = isNifFile(path)

proc formExtOf*(path: string): string =
  ## `.nif` for a NIF file name, else `.nfm`.
  if isNifFile(path): NifExt else: NfmExt

proc formExtFor*(format: string): string =
  ## The extension of the `newFormFormat` setting ("nif" / "nfm").
  if format.toLowerAscii == "nfm": NfmExt else: NifExt

proc looksLikeNif*(text: string): bool =
  var i = 0
  if text.len >= 3 and text[0] == '\xEF' and text[1] == '\xBB' and text[2] == '\xBF': i = 3
  while i < text.len and text[i] in {' ', '\t', '\r', '\n'}: inc i
  i < text.len and text[i] == '('

proc parseFormAuto*(text: string, path = ""): NfmNode =
  ## Parses form text: by the extension of `path` when it is a form file name,
  ## else by what the text looks like. Raises `NfmError`.
  if isFormFile(path): parseFormText(text, path)
  elif looksLikeNif(text): parseNifForm(text, path)
  else: parseNfm(text, path)

proc parseFormFileAt*(path: string): NfmNode =
  parseFormText(readFile(path), path)

proc writeFormFor*(root: NfmNode, path: string): string =
  ## The text of `root` in the format of the file `path`.
  if isNifFile(path): writeNifForm(root) else: writeNfm(root)

proc formTextFor*(nfmText, path: string): string =
  ## Converts `.nfm` text (as the templates have it) to the format of `path`.
  if isNifFile(path): nfmToNif(nfmText, path) else: nfmText

proc boundHandlers*(n: NfmNode, acc: var seq[string]) =
  ## The identifiers events of `n` and its children are bound to.
  for p in n.props:
    if p.name.startsWith("on") and p.value.kind == nvIdent: acc.add p.value.text
  for c in n.children: boundHandlers(c, acc)
