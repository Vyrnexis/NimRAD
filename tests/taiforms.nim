## Tests for read-only A3 live form snapshots and component schema metadata.
when defined(posix) and not defined(nimradNoAi):
  import std/[assertions, json, os, strutils, tempfiles]
  import nimvcl
  import nimvcl/dsl/[props, props_std]
  import ide/[aiforms, ideconfig, mainform, project, projectcommands, session, trustcmds, uniteditor]

  proc findPropNode(arr: JsonNode, propName: string): JsonNode =
    result = nil
    for item in arr:
      if item["name"].getStr() == propName:
        return item

  proc findCompNode(arr: JsonNode, compName: string): JsonNode =
    result = nil
    for item in arr:
      if item["name"].getStr() == compName:
        return item

  proc exercise() =
    let root = createTempDir("aiforms-", "")
    defer: removeDir(root)
    let prefs = root / "settings.json"
    var settings = defaultSettings()
    settings.lspEnabled = false
    doAssert settings.saveSettings(prefs)

    Application.init()
    let ide = newIdeForm(settingsFile = prefs)
    ide.trustUnknown = false
    ide.showWindow(1000, 700)

    let folder = root / "Demo"
    doAssert ide.newApplication(folder, "Demo")
    let ed = ide.activeEditor()
    doAssert ed != nil and ed.isForm() and ed.hasDesigner()
    let unitIdx = ide.project.findUnit(ed.unitName)
    doAssert unitIdx >= 0
    let formPath = ide.project.nfmPathOf(ide.project.units[unitIdx])
    let nimPath = ide.project.nimPathOf(ide.project.units[unitIdx])

    # Off by default: no snapshots or schemas.
    doAssert formSnapshot(nil, formPath) == ""
    doAssert componentSchema(nil, "Button") == ""
    doAssert formSnapshot(ide, formPath) == ""
    doAssert componentSchema(ide, "Button") == ""

    # New applications are trusted automatically. Restrict this fixture first.
    ide.trustFolder(folder, false)
    ide.settings.aiEnabled = true
    ide.applyPrivacy()
    doAssert formSnapshot(ide, formPath) == ""
    doAssert componentSchema(ide, "Button") == ""

    # Trust the project folder.
    ide.trustFolder(folder, true)

    # --- componentSchema ---
    doAssert componentSchema(ide, "") == ""
    doAssert componentSchema(ide, "DoesNotExistControl999") == ""

    let btnRaw = componentSchema(ide, "Button")
    doAssert btnRaw.len > 0
    let btnSchema = parseJson(btnRaw)
    doAssert btnSchema["schemaVersion"].getInt() == FormSnapshotSchemaVersion
    doAssert btnSchema["name"].getStr() == "Button"
    doAssert btnSchema["parent"].getStr() == "Control"
    doAssert btnSchema["standIn"].getBool() == false
    doAssert btnSchema["abstract"].getBool() == false
    doAssert btnSchema["component"].getBool() == true
    doAssert btnSchema["inPalette"].getBool() == true
    doAssert btnSchema["defaultEvent"].getStr() == "onClick"

    let btnProps = btnSchema["properties"]
    for layoutProp in ["left", "top", "width", "height", "align", "anchors",
                       "margins", "constraints", "tabOrder", "tabStop"]:
      doAssert findPropNode(btnProps, layoutProp) != nil, "missing prop " & layoutProp
    let alignProp = findPropNode(btnProps, "align")
    doAssert alignProp["kind"].getStr() == "enum"
    doAssert alignProp["values"].len > 0
    let anchorsProp = findPropNode(btnProps, "anchors")
    doAssert anchorsProp["kind"].getStr() == "set"
    doAssert anchorsProp["values"].len > 0

    let onClick = findPropNode(btnSchema["events"], "onClick")
    doAssert onClick != nil
    doAssert onClick["params"].len == 1
    doAssert onClick["params"][0]["name"].getStr() == "sender"
    doAssert onClick["params"][0]["type"].getStr() == "Control"

    # Alias resolves to canonical name and records requestedName.
    let imgSchema = parseJson(componentSchema(ide, "Image"))
    doAssert imgSchema["name"].getStr() == "ImageControl"
    doAssert imgSchema["requestedName"].getStr() == "Image"

    # Stand-in class metadata without instantiating project code.
    let standInName = "TestCustomBadge"
    discard registerStandIn(standInName, classByName("Panel"))
    defer: removeStandIns()
    let standInSchema = parseJson(componentSchema(ide, standInName))
    doAssert standInSchema["name"].getStr() == standInName
    doAssert standInSchema["parent"].getStr() == "Panel"
    doAssert standInSchema["standIn"].getBool() == true
    doAssert standInSchema["inPalette"].getBool() == false

    # --- formSnapshot: live unsaved edits and exact path match ---
    let btn = newButton(ed.designedForm())
    btn.name = "btnSave"
    btn.caption = "Save Draft"
    btn.setBounds(24, 32, 120, 34)
    setHandlerName(Obj(btn), "onClick", "btnSaveClick")
    ed.selectComponent(Component(btn))

    let snapRaw = formSnapshot(ide, formPath)
    doAssert snapRaw.len > 0
    let snap = parseJson(snapRaw)
    doAssert snap["schemaVersion"].getInt() == FormSnapshotSchemaVersion
    doAssert snap["path"].getStr() == formPath
    doAssert snap["unit"].getStr() == ed.unitName
    doAssert snap["hasDesigner"].getBool() == true
    doAssert snap["inherited"].getBool() == false
    doAssert snap["textPending"].getBool() == false
    doAssert snap["selected"].len == 1 and snap["selected"][0].getStr() == "btnSave"

    let rootComp = snap["components"][0]
    doAssert rootComp["depth"].getInt() == 0
    doAssert rootComp["parent"].getStr() == ""
    let btnComp = findCompNode(snap["components"], "btnSave")
    doAssert btnComp != nil
    doAssert btnComp["class"].getStr() == "Button"
    doAssert btnComp["parent"].getStr() == rootComp["name"].getStr()
    doAssert btnComp["props"]["caption"].getStr() == "Save Draft"
    doAssert btnComp["props"]["left"].getFloat() == 24.0
    doAssert btnComp["props"]["top"].getFloat() == 32.0
    doAssert btnComp["props"]["width"].getFloat() == 120.0
    doAssert btnComp["props"]["height"].getFloat() == 34.0
    doAssert btnComp["events"]["onClick"].getStr() == "btnSaveClick"

    # Mutate live object without saving to disk; snapshot reflects unsaved value.
    btn.caption = "Save Unsaved"
    let snap2 = parseJson(formSnapshot(ide, formPath))
    let btnComp2 = findCompNode(snap2["components"], "btnSave")
    doAssert btnComp2["props"]["caption"].getStr() == "Save Unsaved"

    btn.caption = "x\nghp_1234567890abcdefghij123456\ntoken=verysecret"
    let safe = formSnapshot(ide, formPath)
    doAssert "verysecret" notin safe and "ghp_" notin safe and "[REDACTED]" in safe
    for i in 0..<50:
      let extra = newButton(ed.designedForm())
      extra.name = "extra" & $i
      extra.caption = repeat('x', 300)
    let large = formSnapshot(ide, formPath)
    doAssert large.len <= 16384 and parseJson(large)["truncated"].getBool()

    # Path rejection: empty, NUL, relative, non-normalized, wrong ext, closed file.
    doAssert formSnapshot(ide, "") == ""
    doAssert formSnapshot(ide, formPath & "\0bad") == ""
    doAssert formSnapshot(ide, formPath.extractFilename()) == ""
    doAssert formSnapshot(ide, formPath.parentDir() & "/./" & formPath.extractFilename()) == ""
    doAssert formSnapshot(ide, formPath.parentDir() & "/sub/../" & formPath.extractFilename()) == ""
    doAssert formSnapshot(ide, nimPath) == ""

    let closedPath = folder / "closed_only.nif"
    writeFile(closedPath, "(.nif27)\n(form :ClosedForm Form\n  (caption \"Closed\"))\n")
    doAssert formSnapshot(ide, closedPath) == ""

    # Symlink to open form must not match (exact path match only).
    when defined(posix):
      let linkPath = folder / "alias.nif"
      createSymlink(formPath, linkPath)
      doAssert formSnapshot(ide, linkPath) == ""

    # Pending NIF text view edits are returned without disk reads.
    doAssert ed.viewFormAsText()
    let pendingNif = "(.nif27)\n(form :PendingForm Form\n  (caption \"Pending Edit\"))\n"
    ed.formText().selectAll()
    ed.formText().pasteText(pendingNif)
    doAssert ed.textPending()
    let snapPending = parseJson(formSnapshot(ide, formPath))
    doAssert snapPending["textPending"].getBool() == true
    doAssert snapPending["pendingText"].getStr().contains("Pending Edit")
    doAssert not snapPending.hasKey("nif")

    # Inherited form snapshot omits raw NIF (avoids reading ancestorPath from disk).
    let childEd = ide.newInheritedForm(ed.unitName)
    doAssert childEd != nil and childEd.isInherited()
    let childIdx = ide.project.findUnit(childEd.unitName)
    doAssert childIdx >= 0
    let childPath = ide.project.nfmPathOf(ide.project.units[childIdx])
    # Delete the ancestor form file on disk to prove snapshot performs no disk read.
    removeFile(formPath)
    let childSnap = parseJson(formSnapshot(ide, childPath))
    doAssert childSnap["inherited"].getBool() == true
    doAssert not childSnap.hasKey("nif")
    doAssert childSnap["components"].len >= 1

    writeFile(folder / ".aiignore", formPath.extractFilename() & "\n")
    doAssert formSnapshot(ide, formPath) == ""
    doAssert formSnapshot(ide, childPath) == ""
    removeFile(folder / ".aiignore")

    # Revoking trust blocks both APIs immediately.
    ide.trustFolder(folder, false)
    doAssert formSnapshot(ide, childPath) == ""
    doAssert componentSchema(ide, "Button") == ""

    # Re-trusting restores access; disabling AI blocks both immediately.
    ide.trustFolder(folder, true)
    doAssert formSnapshot(ide, childPath).len > 0
    ide.settings.aiEnabled = false
    ide.applyPrivacy()
    doAssert formSnapshot(ide, childPath) == ""
    doAssert componentSchema(ide, "Button") == ""

  exercise()
