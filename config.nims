# Development convenience: a nimvcl checkout next to this one wins over the
# nimble package. Without it, the package installed by nimble is used.
import std/[os, strutils]

switch("path", "src")
let nimnavSrc = thisDir() / "packages" / "nimnav" / "src"
if fileExists(nimnavSrc / "nimnav.nim"):
  switch("path", nimnavSrc)
switch("styleCheck", "usages")
switch("experimental", "strictDefs")
switch("experimental", "strictEffects")
let sibling = thisDir() / ".." / "nimvcl" / "src"
if fileExists(sibling / "nimvcl.nim"):
  switch("path", sibling)

# AI modules parse, validate and draw dialogs on demand, never per frame, so
# optimised builds compile them for size. Nim reads "<module>.speed" in place of
# the compiler's own speed flags. Debug builds and other modules are unaffected.
if defined(gcc) or defined(clang):
  for path in listFiles(thisDir() / "src" / "ide"):
    let module = path.splitFile.name
    if path.endsWith(".nim") and (module.startsWith("ai") or
        module in ["acpjob", "acpprotocol", "antigravity", "apiprotocol", "claudecli", "strictjson"]):
      put(module & ".speed", "-Os -fno-ident -fno-math-errno")

# macOS: link SDL at build time (see src/ide/sdllink.nim).
when defined(macosx):
  import "src/ide/sdllink"
  for l in SdlLibs: switch("dynlibOverride", l)
  switch("passL", sdlPassL())
