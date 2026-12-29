## One inspected, open form and its paired unit are one indivisible review.
import std/[json, os, strutils]
from std/unicode import validateUtf8
import nimvcl
import ./[aicontext, aidesignpreview, aidesignproposal, aiedits, aipanel, aipaths,
          changebatch, ideconfig, ideeditors, ideform, messages, messagespanel, occurrences,
          project, reloaddiff, uniteditor]

export aidesignproposal.checkDesignReply

const DesignInstructions* = """

Return ONLY one JSON object. Use {"edits":[{"add":"Edit","parent":"Form1","name":"Email","props":{"left":20,"top":40,"onChange":"emailChanged"}},{"name":"Email","props":{"top":60}}]} or {"nif":"complete native NIF text"}.
Use exact inspected component names. Preserve unrelated properties and existing bindings.
NimRAD generates missing handler stubs locally. No commands, paths or code patches.
"""

type DesignScope* = ref object
  ed: UnitEditor
  edits: EditScope
  refs, context, nif, code: string
  key: tuple[code, design, gen, text, pending: int]
  found: bool     # The AI read it itself, so nothing is attached to compare with.

proc requireDesign(ok: bool, reason: string) =
  if not ok: raise newException(ValueError, reason)

proc designRefs*(ide: IdeForm, ed: UnitEditor): string =
  requireDesign(ed != nil, "Open a native NIF form first")
  let paths = ed.watchedFiles()
  requireDesign(ed.project == ide.project and not ed.isExternal and paths.len == 2 and
    paths[1].endsWith(".nif") and ed.hasDesigner(), "Select an open native NIF form")
  result = "@form " & relativePath(paths[1], ide.project.dir()) & "\n@file " &
    relativePath(paths[0], ide.project.dir())

proc checkSize(text: string) =
  requireDesign(text.len in 1..16384 and '\0' notin text and validateUtf8(text) == -1 and
    redactContext(text) == text, "Design requires unmasked UTF-8 files up to 16 KiB each")

proc captureDesign*(ide: IdeForm, refs: string): DesignScope =
  ## Restrict the grant to the exact active pair, including unsaved changes.
  ide.settings.refreshTrust(ide.settingsFile)
  let ed = ide.activeEditor()
  requireDesign(ide.canRead() and ed != nil, "Choose a trusted form project")
  let pair = ide.designRefs(ed)
  requireDesign(refs.strip() == pair, "Inspect exactly this pair in order\n" & pair)
  let paths = ed.watchedFiles()
  for path in paths:
    let info = getFileInfo(path, followSymlink = false)
    requireDesign(info.kind == pcFile and not info.isSpecial and info.linkCount == 1 and
      ide.fileTrusted(path) and allowedPath(ide.project.dir(), path),
      "Design requires existing, trusted regular files")
  let edits = ide.captureEdits(pair.splitLines()[1])
  let context = ide.inspectContext(refs)
  requireDesign(context.ok and not ed.textPending() and not ed.textViewVisible() and
    not ed.isInherited() and not ed.isDataModule(), "Use a standalone form in the designer")
  let snapshot = parseJson(ide.readTool("get_form", pair.splitLines()[0][6..^1]))
  requireDesign(not snapshot{"truncated"}.getBool(true), "Incomplete form snapshot")
  for item in snapshot["components"]:
    requireDesign(not item.hasKey("frameSource") and not item.hasKey("standIn"),
      "Linked frames and project controls are read-only in Design")
  let nif = ed.designNfmText().replace("\r\n", "\n")
  checkSize(nif)
  result = DesignScope(ed: ed, edits: edits, refs: refs, context: context.text,
    nif: nif, code: ed.code.text, key: ed.changeKey())

proc openDesign*(ide: IdeForm, path: string): DesignScope =
  ## Show the form that a proposal names, then capture it like an attached one.
  let full = absolutePath(path, ide.project.dir())
  var unit = ""
  for item in ide.project.units:
    if item.nfmPath.len > 0 and ide.project.nfmPathOf(item) == full: unit = item.name
  requireDesign(unit.len > 0, path & " is not a form of this project")
  let ed = ide.openUnit(unit)
  requireDesign(ed != nil, "Cannot open " & path)
  result = ide.captureDesign(ide.designRefs(ed))
  result.found = true

func formText*(scope: DesignScope): string = scope.nif

func codeScope*(scope: DesignScope): EditScope =
  ## Chat can propose a code-only change against the same captured unit.
  result = scope.edits

proc codeChanges(before, after: string): string =
  result = ""
  let a = before.splitLines()
  let b = after.splitLines()
  let diff = diffLines(a, b)
  requireDesign(diff.reason == frNone, "Code diff exceeded review limits")
  for h in diff.hunks:
    result.add("@@ -" & $(h.oldStart + 1) & " +" & $(h.newStart + 1) & " @@\n")
    for i in h.oldStart..<h.oldStart+h.oldCount: result.add("- " & a[i] & "\n")
    for i in h.newStart..<h.newStart+h.newCount: result.add("+ " & b[i] & "\n")
  if result.len == 0: result = "No Nim changes"

proc applyDesign(ide: IdeForm, scope: DesignScope, nif, code: string): bool =
  let ed = scope.ed
  let paths = ed.watchedFiles()
  let batch = ChangeBatch(project: ide.project)
  # Publish the form last. A failed rebuild rolls the code back through native history.
  for i in 0..1:
    let before = if i == 0: scope.code else: scope.nif
    let after = if i == 0: code else: nif
    if before == after: continue
    let buffer = if i == 0: ed.code else: ed.designBuffer()
    let stop = buffer.model.docEnd()
    batch.targets.add ChangeTarget(path: paths[i], editor: ed, model: buffer.model,
      version: buffer.model.version, before: before, after: after, formText: i == 1,
      liveDesign: i == 1, designCode: i == 0)
    if i == 1:
      batch.targets[^1].edits = @[TextEditSpan(endLine: stop.line, endCol: stop.col,
                                               newText: after)]
  batch.count = batch.targets.len
  result = batch.count > 0 and ide.applyBatch(batch)
  if result: ide.aiCheckpoint = batch

proc finishDesign*(ide: IdeForm, chat: ChatPanel, scope: DesignScope, reply: string,
                   epoch: int) =
  ## A modal preview can process unrelated edits, trust changes and project switches.
  proc validate() =
    requireDesign(ide.chat == chat and chat.epoch == epoch and not ide.steppingHistory and
      ide.historyDialogs == 0 and modalForm() == nil and
      (chat.selectedMode() == "Chat" or not chat.autoOnce.checked) and
      (scope.found or (chat.selectedMode() in ["Chat", "Edit", "Design"] and
        chat.inspected == scope.context and chat.references.text == scope.refs)),
      "Design approval expired")
    ide.validateEdits(scope.edits)
    let now = ide.captureDesign(scope.refs)
    requireDesign(now.ed == scope.ed and now.key == scope.key and now.nif == scope.nif and
      now.context == scope.context, "Design changed. Inspect again.")
  try:
    validate()
    let proposal = prepareDesign(scope.nif, scope.code, reply)
    var nif = ""
    checkSize(proposal.nif)
    checkSize(proposal.code)
    var summary = proposal.summary & "\nAccept rebuilds the designer. Earlier designer undo " &
      "steps are lost. Undo restores the current unsaved form and code."
    for finding in reviewDesign(proposal.nif, proposal.code, nif, scope.nif):
      requireDesign(not finding.message.startsWith("[validation]"), finding.message)
      summary.add("\n" & finding.component & " " & finding.message)
    checkSize(nif)
    summary.add("\n\nNIF changes\n" & codeChanges(scope.nif, nif))
    let diff = codeChanges(scope.code, proposal.code)
    let decision = if ide.reviewDesignProposal == nil: "reject"
                   else: ide.reviewDesignProposal(scope.nif, nif, summary, diff)
    validate()
    case decision
    of "accept":
      requireDesign(ide.applyDesign(scope, nif, proposal.code), "No changes applied")
      chat.setCheckpoint(true)
      chat.inspected = ""
      chat.preview.text = ""
      chat.appendMessage("Checkpoint", "Applied reviewed design, not saved yet. Undo restores the group.")
      chat.setBusy(false, "Applied")
    of "refine":
      if chat.composer.text.len == 0:
        chat.composer.text = "Revise this proposal against the original snapshot:\n" & reply & "\n"
      chat.setBusy(false, "Add refinement instructions and send for a new review")
    else: chat.setBusy(false, "Design rejected")
  except CatchableError as e:
    if ide.chat == chat and chat.epoch == epoch:
      chat.appendMessage("Design conflict", redactContext(e.msg))
      chat.setBusy(false, "Design rejected")

proc designEditor(ide: IdeForm, path: string): UnitEditor =
  result = nil
  if path.len == 0: return ide.activeEditor()
  for ed in ide.editors:
    if ed.hasDesigner() and ed.project == ide.project and path in ed.watchedFiles():
      return ed

proc draftDesign*(ide: IdeForm, chat: ChatPanel, instruction: string, path = "") =
  ## A selected-component command only prepares an inspectable draft.
  ide.settings.refreshTrust(ide.settingsFile)
  if ide.chat != chat or not ide.canRead() or chat.isBusy(): return
  let ed = ide.designEditor(path)
  if ed == nil: return
  ide.chatItem.click()
  if chat.composer.text.len > 0 or chat.references.text.len > 0:
    chat.refuse("Clear the message and its context before starting a design")
    return
  try:
    let refs = ide.designRefs(ed)
    ide.pages.activePageIndex = ide.editors.find(ed)
    chat.modeControl.itemIndex = if instruction.startsWith("Explain") or instruction.startsWith("Look"): 0
                                 else: 3
    chat.autoOnce.checked = false
    chat.references.text = refs
    chat.inspector.visible = true
    chat.composer.text = instruction
    chat.inspectBtn.click()
  except CatchableError as e:
    chat.refuse(e.msg)

proc attachContext*(ide: IdeForm, chat: ChatPanel, what: string) =
  ## Attach what is open and show its text at once. The user still sends it.
  ide.settings.refreshTrust(ide.settingsFile)
  if ide.chat != chat or chat.isBusy(): return
  if not ide.canRead():
    chat.refuse("Trust this project first, under Project > Folder Trust")
    return
  let ed = ide.activeEditor()
  let before = chat.references.text
  var refs = before.strip()
  try:
    if what == "design": refs = ide.designRefs(ed)
    else:
      var line = what
      if what in ["@file", "@form"]:
        let files = if ed == nil: @[] else: ed.watchedFiles()
        let index = ord(what == "@form")
        requireDesign(files.len > index and (index == 0 or files[1].endsWith(".nif")),
          if index == 0: "Open a unit first" else: "Open a form first")
        line.add(" " & relativePath(files[index], ide.project.dir()))
      if line in refs.splitLines(): return
      refs = (refs & "\n" & line).strip()
    chat.references.text = refs
    chat.inspectBtn.onClick(chat.inspectBtn)
    if chat.inspected.len == 0:
      chat.references.text = before
      if before.len > 0: chat.inspectBtn.onClick(chat.inspectBtn)
      chat.refuse("Nothing to attach. It may be empty, too large or excluded from AI.")
  except ValueError as e: chat.refuse(e.msg)

proc openRefs(ide: IdeForm, exploring: bool): string =
  ## The open form with its unit, or else the open file. Empty when AI may not read it.
  result = ""
  let ed = ide.activeEditor()
  if ed == nil or ed.project != ide.project or ed.isExternal: return
  try:
    result = ide.designRefs(ed)
    if not exploring: discard ide.captureDesign(result)
    return
  except CatchableError: result = ""
  let files = ed.watchedFiles()
  if files.len > 0: result = "@file " & relativePath(files[0], ide.project.dir())

proc openPaths*(ide: IdeForm): string =
  ## Names what is open for an AI that reads the project itself.
  result = ""
  for line in ide.openRefs(true).splitLines():
    let path = line.split(' ', 1)[^1]
    if path.len > 0 and ide.fingerprint(path).len > 0:
      result.add((if result.len > 0: ", " else: "") & path)

proc followEditor*(ide: IdeForm, chat: ChatPanel) =
  ## Attach what is open, unless the user chose the context. The approval names it.
  ide.settings.refreshTrust(ide.settingsFile)
  if ide.chat != chat or chat.isBusy() or not ide.canRead() or chat.noAuto: return
  if chat.references.text.len > 0 and chat.references.text != chat.autoRefs: return
  # An AI that explores reads the current files itself. Design never explores.
  var refs = if chat.readTools.checked and chat.selectedMode() != "Design": "" else: ide.openRefs(false)
  let context = ide.inspectContext(refs)
  if not context.ok: refs = ""
  if chat.references.text != refs: chat.references.text = refs
  chat.autoRefs = refs
  chat.inspected = if refs.len > 0: context.text else: ""
  chat.preview.text = chat.inspected

proc reportDesign*(ide: IdeForm) =
  ## Local checks are independent of the provider and never launch a request.
  ide.settings.refreshTrust(ide.settingsFile)
  let ed = ide.activeEditor()
  if not ide.canRead() or ed == nil or ide.busy(): return
  try:
    let scope = ide.captureDesign(ide.designRefs(ed))
    let findings = reviewDesign(scope.nif, scope.code, scope.nif)
    let path = ed.watchedFiles()[1]
    for f in findings:
      let name = if f.component.len == 0: ed.designedForm().name else: f.component
      ide.messages.addRow(Message(kind: mkWarning, file: path, line: 1,
        designComponent: name, text: name & " " & f.message))
    ide.messages.addNote("Design review · " & $findings.len & " findings")
    ide.messages.showMessages()
    if ide.pnlMessages.state == dpHidden: ide.pnlMessages.show()
    ide.pnlMessages.activate()
  except CatchableError as e:
    ide.say(e.msg)

proc addDesignCommands*(ide: IdeForm, chat: ChatPanel, menu: MenuItem) =
  discard menu.addItem("Review form locally", proc(item: MenuItem) = ide.reportDesign())
  proc command(prompt: string): MenuItemEvent =
    result = proc(item: MenuItem) = ide.draftDesign(chat, prompt)
  for label in ["Improve layout", "Add validation", "Improve naming", "Check accessibility",
                "Generate handlers", "Explain", "Custom instruction"]:
    discard menu.addItem(label & "…", command(label & " for the selected controls. "))
  discard menu.addItem("Review its picture…", proc(item: MenuItem) =
    ide.draftDesign(chat, "Look at the picture of this form. If a second picture shows the intended " &
      "design, compare them. List problems with layout, spacing, clipped text, contrast and missing controls. ")
    if ide.chat == chat and chat.inspected.len > 0 and chat.onAttach != nil: chat.onAttach("picture form"))

proc bindDesign*(ide: IdeForm, chat: ChatPanel) =
  ## Register only for the lifetime of the enabled panel.
  ide.reviewDesignProposal = previewDesign
  ide.messages.onDesignJump = proc(path, name: string) =
    let ed = ide.designEditor(path)
    if ed == nil or ed.textPending(): return
    for (component, _) in ed.componentTree():
      if component.name == name:
        ide.pages.activePageIndex = ide.editors.find(ed)
        ed.revealDesigner()
        ed.selectComponent(component)
        ed.focusDesigner()
        return
  if ide.designerMenu == nil: return
  let menu = ide.designerMenu.addItem("AI Design")
  ide.designItem = menu
  ide.addDesignCommands(chat, menu)
