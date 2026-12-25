## Every class on the Tool Palette has an icon and search words, and a new icon
## has a shape of its own. A class without an icon shows nothing at all.
import std/[unittest, os, tables, strutils]

putEnv("SDL_VIDEO_DRIVER", "offscreen")
putEnv("SDL_RENDER_DRIVER", "software")

import nimvcl
import nimvcl/dsl/props
import nimvcl/controls/inspector
import ide/[icons, palette, unitimports]

const sharedShapes = [
  # Drawn before this test, told apart by colour only. Do not add to it: draw a
  # shape for the new class instead.
  @["Label", "FontDialog"], @["Splitter", "DiffView"], @["ToolBar", "FlowPanel"],
  @["PageControl", "TabControl"], @["StringGrid", "GridPanel"],
  @["DrawGrid", "ColorSwatchGrid"], @["ListView", "ObjectInspector"],
  @["ColorPicker", "ColorDialog"], @["OpenDialog", "SelectFolderDialog"],
  @["Frame", "DockSite", "Form"], @["Panel", "DockPanel"], @["Image", "TrayIcon"]]

proc shapeOf(img: Image): string =
  ## The coverage of every pixel, without the colour.
  result = ""
  for y in 0 ..< img.height:
    for x in 0 ..< img.width: result.add char(img.getPixel(x, y).a)

suite "palette icons":
  Application.init()
  let (images, index) = makePaletteIcons(20)

  test "every class on the palette has an icon, search words and an import":
    for tab in paletteTabs:
      for cls in tab.classes:
        checkpoint cls
        check cls.known
        check index.iconOf(cls) >= 0
        check cls.keywordsOf.len > 0
        check cls.moduleOf.len > 0

  test "every visible component of nimvcl is on the palette":
    # made by their parents, or not placed on a form
    const parts = ["Form", "DataModule", "StatusPanel", "ToolButton", "TabSheet",
                   "ListColumn", "TreeColumn", "MenuItem", "Action"]
    for ci in allClasses():
      if ci.abstract or ci.name in parts: continue
      checkpoint ci.name
      var found = false
      for tab in paletteTabs:
        for cls in tab.classes:
          if classByName(cls) == ci: found = true
      check found

  test "a new icon has a shape of its own":
    var byShape: OrderedTable[string, seq[string]]
    for cls, i in index: byShape.mgetOrPut(images[i].shapeOf, @[]).add cls
    for shape, names in byShape:
      check shape.count('\0') < shape.len        # something is drawn
      if names.len == 1: continue
      var known = false
      for group in sharedShapes:
        block compare:
          for n in names:
            if n notin group: break compare
          known = true
      checkpoint "same shape: " & names.join(", ")
      check known
