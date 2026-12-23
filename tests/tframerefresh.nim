## R9: Nested linked-frame refresh traverses closed intermediate frame units
## and rebuilds open hosts in dependency order.
import std/[unittest, os]
import nimvcl
import nimvcl/dsl/props
import ide/[mainform, project, uniteditor, ideeditors, ideform, session]

if not existsEnv("SDL_VIDEO_DRIVER"): putEnv("SDL_VIDEO_DRIVER", "offscreen")
putEnv("SDL_RENDER_DRIVER", "software")

let root = expandFilename(getTempDir()) / ("nimrad-framerefresh-" & $getCurrentProcessId())
removeDir root
createDir root

proc findLabelCaption(parent: Container, name: string): string =
  for ch in parent.children:
    if ch of Label and ch.name == name:
      return Label(ch).caption
    if ch of Container:
      let sub = findLabelCaption(Container(ch), name)
      if sub.len > 0: return sub
  ""

Application.init()

suite "R9 nested frame refresh":
  test "saving leaf frame A refreshes open host H when intermediate frame B is closed":
    let ide = newIdeForm(settingsFile = root / "settings.json", diskCheckDelay = 3600)
    ide.showWindow(1000, 700)
    ide.askSave = proc(name: string): SaveChoice = scDiscard
    defer: ide.close()
    var lastErr = ""
    ide.showError = proc(msg: string) = lastErr = msg

    require ide.newApplication(root / "NestedApp", "NestedApp")
    let hostEd = ide.activeEditor # unit1: H

    # Create leaf frame A (unit2) with a label.
    let frameAEd = ide.newFrameUnit()
    require frameAEd != nil and frameAEd.unitName == "unit2"
    let lbl = newLabel()
    lbl.name = "LeafLabel"
    lbl.caption = "Original Leaf"
    require frameAEd.designer.insertNew(frameAEd.designedForm, lbl, "Label")
    ide.saveEditor(frameAEd)

    # Create intermediate frame B (unit3) embedding A.
    let frameBEd = ide.newFrameUnit()
    require frameBEd != nil and frameBEd.unitName == "unit3"
    require ide.insertFrame("unit2")
    ide.saveEditor(frameBEd)

    # Open host H (unit1) and embed B.
    require ide.openUnit("unit1") == hostEd
    require ide.insertFrame("unit3")
    ide.saveEditor(hostEd)

    # Confirm initial caption inside H -> B -> A.
    check findLabelCaption(hostEd.designedForm, "LeafLabel") == "Original Leaf"

    # Close intermediate frame B so only A and H are open.
    require ide.closeEditor(frameBEd, promptSave = false)
    require ide.editorOf("unit3") == nil

    # Edit leaf frame A and save it.
    require ide.openUnit("unit2") == frameAEd
    let aLbl = block:
      var found: Control = nil
      for (c, _) in frameAEd.componentTree:
        if c of Control and c.name == "LeafLabel":
          found = Control(c)
          break
      found
    require aLbl != nil
    frameAEd.designer.select(aLbl)
    frameAEd.designer.setProp(Obj(aLbl), "caption", pvString("Updated Leaf"))
    ide.saveEditor(frameAEd)

    # Host H must have refreshed through closed intermediate B.
    check findLabelCaption(hostEd.designedForm, "LeafLabel") == "Updated Leaf"
    check lastErr.len == 0

removeDir root
