## The real dialogs behind the hooks of `IdeForm` (`askSave`, `showError`,
## `askText`, `pickFile`, `pickItem`); tests replace the hooks.

import std/[os, sequtils, strutils, tables, atomics, monotimes, times, math]
import nimvcl
import ./[actions, keybindings, cmdargs, project, ideform, findinfiles, ideconfig, colorschemes, quickopen,
          quickpreview, quickpreviewview, icons, healthcheck, fileio]

proc addOkCancel(d: Form, x, y: float32, w = 84'f32, gap = 8'f32): Button {.discardable.} =
  ## Returns the OK button.
  let ok = newButton(d, "OK", x, y, w, 32)
  result = ok
  ok.modalResult = mrOk
  ok.isDefault = true
  let cancel = newButton(d, "Cancel", x + w + gap, y, w, 32)
  cancel.modalResult = mrCancel
  cancel.isCancel = true

proc askSaveDefault*(unitName: string): SaveChoice =
  let d = newForm(nil, 440, 150)
  d.caption = "Save changes"
  d.borderStyle = bsSingle
  d.position = poScreenCenter
  newLabel(d, "Save changes to " & unitName & "?", 24, 28, 390)
  let save = newButton(d, "&Save", 96, 90, 96, 32)
  save.modalResult = mrYes
  save.isDefault = true
  let discardBtn = newButton(d, "Do&n't Save", 200, 90, 112, 32)
  discardBtn.modalResult = mrNo
  let cancel = newButton(d, "Cancel", 320, 90, 96, 32)
  cancel.modalResult = mrCancel
  cancel.isCancel = true
  withModal(d):
    result = case dlgResult
             of mrYes: scSave
             of mrNo: scDiscard
             else: scCancel

proc askMissingDefault*(unitName: string, files: seq[string]): MissingChoice =
  var names: seq[string]
  for f in files: names.add extractFilename(f)
  let d = newForm(nil, 480, 190)
  d.caption = "File removed"
  d.borderStyle = bsSingle
  d.position = poScreenCenter
  newLabel(d, unitName & " was removed from disk (" & names.join(", ") &
           "). Recreate it from the editor, locate a copy, or close the tab " &
           "(unsaved edits are lost).", 24, 24, 430)
  let re = newButton(d, "&Recreate", 24, 130, 96, 32)
  re.modalResult = mrYes
  re.isDefault = true
  let loc = newButton(d, "&Locate...", 128, 130, 96, 32)
  loc.modalResult = mrRetry
  let cl = newButton(d, "Close &Tab", 232, 130, 104, 32)
  cl.modalResult = mrNo
  let cancel = newButton(d, "Cancel", 344, 130, 96, 32)
  cancel.modalResult = mrCancel
  cancel.isCancel = true
  withModal(d):
    result = case dlgResult
             of mrYes: mcRecreate
             of mrRetry: mcLocate
             of mrNo: mcClose
             else: mcCancel

proc pickItemDefault*(title: string, items: seq[string], selected: int): int =
  let d = newForm(nil, 380, 380)
  d.caption = title
  d.borderStyle = bsSingle
  d.position = poScreenCenter
  let lb = newListBox(d, 16, 16, 348, 270)
  for it in items: lb.items.add it
  lb.itemIndex = clamp(selected, 0, max(items.len - 1, 0))
  lb.onDblClick = proc(sender: Control) = d.modalResult = mrOk
  addOkCancel(d, 188, 306)
  d.activeControl = lb
  withModal(d):
    result = if dlgResult == mrOk: lb.itemIndex else: -1

proc askTextDefault*(caption, prompt: string, value: var string): bool =
  inputQuery(caption, prompt, value)

proc askOverwriteDefault*(text: string): bool =
  messageDlg(text, mtWarning, {mbYes, mbCancel}, mbCancel, "Save") == mrYes

proc askLockedDefault*(projectName: string, pid: int): bool =
  let msg =
    if pid > 0:
      projectName & " is already open in another NimRAD window (PID " & $pid & "). Open it anyway?"
    else:
      projectName & " is already open in another NimRAD window. Open it anyway?"
  messageDlg(msg, mtWarning, {mbYes, mbCancel}, mbCancel, "Open Project") == mrYes

proc askTrashDefault*(unitName: string, files: seq[string]): bool =
  var names: seq[string]
  for f in files: names.add extractFilename(f)
  let target = when defined(windows): "Recycle Bin" else: "Trash"
  let list = if names.len > 0: "\n\n" & names.join("\n") else: ""
  # a folder of an opened folder: nothing to list, `unitName` says what goes
  let folder = files.len == 1 and dirExists(files[0])
  let msg = if folder: "Move " & unitName & " to the " & target & "?"
            else: "Remove " & unitName & " from the project and move its files to the " &
                  target & "?" & list
  messageDlg(msg, mtWarning, {mbYes, mbCancel}, mbCancel,
             (if folder: "Move Folder to " else: "Move Unit to ") & target) == mrYes

proc askForgetStepDefault*(text, choice: string): bool =
  let d = newForm(nil, 540, 250)
  d.caption = "Multi-File Change"
  d.borderStyle = bsSingle
  d.position = poScreenCenter
  let msg = newLabel(d, text, 24, 24, 492, 20)
  msg.wordWrap = true
  let only = newButton(d, choice, 240, 196, 172, 32)
  only.modalResult = mrYes
  let cancel = newButton(d, "Cancel", 420, 196, 96, 32)
  cancel.modalResult = mrCancel
  cancel.isCancel = true
  cancel.isDefault = true   # keeping the shared step is the safe answer
  d.onShow = proc(s: Control) =
    # The wrapped text can be measured once the form has a window.
    let h = max(20'f32, ceil(msg.measure(text, msg.font, msg.width).h))
    msg.height = h
    let by = msg.top + h + 24
    only.top = by
    cancel.top = by
    d.setBounds(d.left, d.top, d.width, by + 32 + 20)
    d.activeControl = cancel
  withModal(d):
    result = dlgResult == mrYes

proc askTrustDefault*(name, dir, parent, above, action: string): TrustAnswer =
  let text = (if action.len > 0: "To " & action & ", NimRAD has to start programs in this folder.\n\n" else: "") &
    "Do you trust the files in " & dir & "?\n\n" &
    (if above.len > 0: "The Nim or Git configuration in " & above & " counts here too, so a yes includes it.\n\n" else: "") &
    "NimRAD starts the Nim tools and Git there, and files in the folder can make those run any command. " &
    "Trust your own work and sources you know.\n\n" &
    "Browse Only is for reading and editing: no language server, Git or builds. " &
    "Not Now is the same, but NimRAD asks again next time." &
    (if parent.len > 0: "\n\nTrust Parent covers everything in " & parent & "." else: "") &
    "\n\nYou can change the answer with Project > Folder Trust."
  let d = newForm(nil, 580, 320)
  d.caption = "Folder Trust - " & name
  d.borderStyle = bsSingle
  d.position = poScreenCenter
  let msg = newLabel(d, text, 24, 24, 532, 20)
  msg.wordWrap = true
  var buttons: seq[Button] = @[]
  proc add(caption: string, w: float32, answer: ModalResult) =
    let b = newButton(d, caption, 0, 0, w, 32)
    b.modalResult = answer
    buttons.add b
  add("&Trust Folder", 128, mrYes)
  if parent.len > 0: add("Trust &Parent", 128, mrOk)
  add("&Browse Only", 128, mrNo)
  add("Not Now", 100, mrCancel)
  let later = buttons[^1]
  later.isCancel = true
  later.isDefault = true      # Enter by habit must not trust anything
  d.onShow = proc(s: Control) =
    let h = max(20'f32, ceil(msg.measure(text, msg.font, msg.width).h))
    msg.height = h
    let by = msg.top + h + 24
    var x = 556'f32
    for i in countdown(buttons.high, 0):
      x -= buttons[i].width
      buttons[i].left = x
      buttons[i].top = by
      x -= 8
    d.setBounds(d.left, d.top, d.width, by + 32 + 20)
    d.activeControl = later
  result = taLater
  withModal(d):
    result = case dlgResult
             of mrYes: taTrust
             of mrOk: taTrustParent
             of mrNo: taBrowseOnly
             else: taLater

proc askClearAllHistoryDefault*(): bool =
  messageDlg("Forget the Terminal commands of every project and delete their saved files?",
             mtWarning, {mbYes, mbCancel}, mbCancel, "Clear Terminal History") == mrYes

proc askOutsideFoldersDefault*(projectName: string, folders: seq[string]): bool =
  ## Whether this user allows a project to build into folders outside it.
  let msg = projectName & " builds into folders outside its project folder:\n\n" &
    folders.join("\n") & "\n\nNimRAD keeps builds inside the project unless you allow it. " &
    "Allow these folders for you in this project? (This is kept in your own settings, " &
    "not in the project file; NimRAD asks again if a folder resolves somewhere else.)"
  messageDlg(msg, mtWarning, {mbYes, mbCancel}, mbCancel, "Folders Outside the Project") == mrYes

proc askConvertFormsDefault*(forms: seq[string], target: string, atOpen = false): bool =
  ## `atOpen`: asked when a project that still has `.nfm` forms is opened.
  let list = if forms.len > 0: "\n\n" & forms.join("\n") else: ""
  let msg =
    if atOpen:
      "This project uses .nfm form files, which are no longer supported. Convert them to NIF now? " &
        "(the .nfm files go to the " & target & ")" & list
    else:
      "Convert " & $forms.len & " form file(s) to NIF?" & list &
        "\n\nThis saves all modified units, writes a .nif next to each .nfm, updates the loadForm" &
        " lines and other references, and moves the .nfm files to the " & target & "."
  messageDlg(msg, mtConfirmation, {mbYes, mbCancel}, mbCancel, "Convert Forms to NIF") == mrYes

proc showErrorDefault*(text: string) = messageDlg(text, mtError)

proc pickFileDefault*(ide: IdeForm): proc(title: string, filters: seq[(string, string)]): string =
  ## A file open dialog; it starts in the project's folder (the projects
  ## folder when there is none, and for "Open" over a NimRAD project).
  result = proc(title: string, filters: seq[(string, string)]): string =
    let dlg = newOpenDialog(ide)
    dlg.title = title
    dlg.initialDir = if ide.project != nil and (title != "Open" or ide.project.isFolder()): ide.project.dir
                     else: defaultProjectsDir()
    dlg.filters = filters & @[("All files", "*")]
    if dlg.executeModal(): dlg.fileName else: ""

proc pickFolderDefault*(ide: IdeForm): proc(title: string): string =
  ## A folder chooser dialog; it starts beside the open project (or in the
  ## default projects folder when there is none).
  result = proc(title: string): string =
    let dlg = newSelectFolderDialog(ide)
    dlg.title = title
    dlg.initialDir = if ide.project != nil: ide.project.dir.parentDir
                     else: defaultProjectsDir()
    if dlg.executeModal(): dlg.fileName else: ""

proc pickSavePathDefault*(ide: IdeForm): proc(title, suggested: string): string =
  ## The path to write to, as editable text starting at `suggested`.
  result = proc(title, suggested: string): string =
    var v = suggested
    if inputQuery(title, "File:", v) and v.strip.len > 0: v.strip else: ""

type
  RowDialog = object
    form: Form
    lv: ListView
    status: Label
    buttons: seq[Button]

proc newRowDialog(owner: Form, caption, intro: string, columns: openArray[(string, int)],
                  buttons: openArray[string]): RowDialog =
  ## A sizeable dialog: an intro line, a report list, a status line and a row
  ## of buttons (plus Close).
  let d = newForm(owner, 700, 380)
  d.caption = caption
  d.borderStyle = bsSizeable
  d.position = poScreenCenter
  d.constraints = constraints(minWidth = 520, minHeight = 260)
  result.form = d
  let top = newPanel(d)
  top.align = alTop
  top.height = 40
  top.borderStyle = pbNone
  top.padding = spacing(12, 10, 12, 6)
  let intro = newLabel(top, intro, 0, 0, 660)
  intro.align = alClient
  let bot = newPanel(d)
  bot.align = alBottom
  bot.height = 76
  bot.borderStyle = pbNone
  bot.padding = spacing(12, 6, 12, 10)
  result.status = newLabel(bot, "", 0, 0, 660)
  result.status.align = alTop
  result.status.height = 24
  result.status.muted = true
  let bar = newPanel(bot)
  bar.align = alClient
  bar.borderStyle = pbNone
  var x = 0'f32
  for b in buttons:
    let w = 24'f32 + b.len.float32 * 8
    result.buttons.add newButton(bar, b, x, 4, w, 30)
    x += w + 8
  let close = newButton(bar, "Close", 0, 4, 84, 30)
  close.align = alRight
  close.modalResult = mrCancel
  close.isCancel = true
  let lv = newListView(d)
  lv.align = alClient
  lv.viewStyle = vsReport
  lv.rowSelect = true
  lv.readOnly = true
  for (c, w) in columns: discard lv.columns.add(c, w.float32)
  result.lv = lv
  d.onShow = proc(s: Control) = d.activeControl = lv

proc askRecoverDefault*(owner: Form, rows: seq[RecoverRow],
                        act: proc(i: int, a: RecoverAction): ActResult) =
  ## Recover unsaved changes: Restore, Save as Copy, Discard per row; Close
  ## keeps the copies that are left for next time.
  let r = newRowDialog(owner, "Recover Unsaved Changes",
    "NimRAD did not close normally. These files had unsaved changes:",
    [("File", 260), ("Copy saved", 150), ("On disk", 230)],
    ["&Restore", "Save as &Copy...", "&Discard"])
  var shown: seq[int]                 # list row -> index in `rows`
  proc fill() =
    r.lv.beginUpdate()
    r.lv.items.clear()
    for i in shown:
      let it = r.lv.items.add(rows[i].file)
      it.subItems.add rows[i].time
      it.subItems.add (if rows[i].changed: "! " else: "") & rows[i].status
    r.lv.endUpdate()
    if shown.len > 0: r.lv.itemIndex = 0
    for b in r.buttons: b.enabled = shown.len > 0
  for i in 0 ..< rows.len: shown.add i
  fill()
  proc run(a: RecoverAction) =
    let k = r.lv.itemIndex
    if k < 0 or k >= shown.len: return
    let res = act(shown[k], a)
    if res.msg.len > 0: r.status.caption = res.msg
    if res.ok and a in {raRestore, raDiscard}:
      shown.delete k
      fill()
      if shown.len > 0: r.lv.itemIndex = min(k, shown.high)
  r.buttons[0].onClick = proc(s: Control) = run(raRestore)
  r.buttons[1].onClick = proc(s: Control) = run(raSaveCopy)
  r.buttons[2].onClick = proc(s: Control) = run(raDiscard)
  withModal(r.form):
    discard

proc useKeyboard(split: Splitter, d: Form) =
  ## Makes `split` a tab stop. It needs Escape for itself after an arrow key, so
  ## the `onKeyDown` of `d` leaves that key alone while `split` has the focus; what
  ## `split` does not use closes the dialog here.
  split.tabStop = true
  d.ui.addKeyHandler("splitter", proc(key: var Key, shift: ShiftState) =
    if key == keyEscape and shift == {}:
      d.modalResult = mrCancel
      key = Key(0))

proc reviewChangesDefault*(review: ChangeReview): bool =
  ## Only replacements offer checkboxes. Rename remains all-or-nothing.
  let selectable = review.files.len > 0 and review.files[0].rebuild != nil
  let message = if review.warning.len > 0: review.warning else: review.notice
  let d = newForm(nil, 1160, 700)
  d.caption = "Review Changes - " & review.title
  d.borderStyle = bsSizeable
  d.position = poScreenCenter
  d.constraints = constraints(minWidth = 740, minHeight = 320)
  let header = newPanel(d)
  header.align = alTop
  header.borderStyle = pbNone
  header.padding = spacing(12, 8, 12, 6)
  header.height = if message.len > 0: 86 else: 40
  let title = newLabel(header, "", 0, 0, 600, 24)
  title.align = alTop
  var warning: Label
  if message.len > 0:
    warning = newLabel(header, (if review.warning.len > 0: "Warning: " else: "") & message,
                       0, 0, 600, 44)
    warning.wordWrap = true
    warning.align = alClient
  proc syncHeaderHeight() =
    if warning == nil: return
    let availW = max(d.width - header.padding.horizontal, 200'f32)
    let want =
      if warning.canMeasure:
        let h = warning.measure(warning.caption, warning.font, availW).h
        max(86'f32, 44'f32 + float32(int(h) + 1))
      else:
        let estLines = max(2, (warning.caption.len + 79) div 80)
        max(86'f32, float32(44 + estLines * 22))
    if abs(header.height - want) > 0.5'f32:
      header.height = want
  syncHeaderHeight()
  let footer = newPanel(d)
  footer.align = alBottom
  footer.height = 54
  footer.borderStyle = pbNone
  footer.padding = spacing(12, 10, 12, 10)
  let cancel = newButton(footer, "Cancel", 0, 0, 96, 34)
  cancel.modalResult = mrCancel
  cancel.isCancel = true
  cancel.align = alRight
  let apply = newButton(footer, "", 0, 0, 190, 34)
  apply.align = alRight
  apply.margins = spacing(0, 0, 8, 0)
  apply.modalResult = mrOk
  proc updateCounts() =
    let count = review.totalChanges
    var selected, saved = 0
    for f in review.files:
      if f.changes > 0:
        inc selected
        if f.onDisk: inc saved
    var summary = $count & (if count == 1: " change in " else: " changes in ") &
                  $selected & (if selected == 1: " file" else: " files")
    if review.canApply or selectable:
      if saved > 0 or selectable:
        summary.add "    Apply saves " & $saved &
          (if saved == 1: " closed file" else: " closed files") & " to disk."
      if saved < selected: summary.add "    Open files stay unsaved."
    title.caption = summary
    apply.caption = "Apply " & $count & (if count == 1: " Change" else: " Changes")
    apply.enabled = review.canApply
    apply.isDefault = review.canApply
  updateCounts()
  let hint = newLabel(footer, "F7   Next change      Shift+F7   Previous change", 0, 0, 390)
  hint.align = alClient
  hint.muted = true
  let tree = if selectable: newTreeView(d) else: nil
  let files = if selectable: nil else: newListBox(d)
  let navigator = if selectable: Control(tree) else: Control(files)
  navigator.align = alLeft
  navigator.width = if selectable: 320 else: 248
  let split = newSplitter(d, alLeft)
  split.minSize = 140
  split.useKeyboard(d)
  let view = newDiffView(d)
  view.align = alClient
  var diffs = newSeq[LineDiff](review.files.len)
  var diffed = newSeq[bool](review.files.len)
  proc preview(i: int) =
    if i notin 0 ..< review.files.len: return
    let f = review.files[i]
    f.refresh()
    if not diffed[i]:
      diffs[i] = lineDiff(f.current, f.proposed)
      diffed[i] = true
    let source = if f.onDisk: "disk" else: "editor"
    let lexer = guessHighlighter(f.path)
    view.setComparison(diffs[i], "Current (" & source & ") - " & f.path,
                       "Proposed - " & f.path, lexer)
  # Toggling only marks a file stale. The text and diff of the file on show are
  # rebuilt once the toggling pauses, so holding Space stays responsive.
  let previewTimer = newTimer(d, 60)
  previewTimer.enabled = false
  var queued = -1
  proc fileNode(node: TreeNode): TreeNode =
    if node.parent == nil: node else: node.parent
  previewTimer.onTimer = proc(sender: Timer) =
    previewTimer.enabled = false
    let i = queued
    queued = -1
    if i >= 0 and tree != nil and tree.selected != nil and tree.selected.fileNode.index == i:
      preview(i)
  if selectable:
    proc caption(f: ReviewFile): string =
      $f.changes & "/" & $f.matches.len & "    " & f.path
    tree.checkboxes = true
    tree.beginUpdate()
    for f in review.files:
      let root = tree.items.add(nil, caption(f))
      var checked = 0
      for m in f.matches:
        root.addChild(m.label).checked = m.checked
        if m.checked: inc checked
      root.checked = if checked == 0: cbUnchecked
                     elif checked == f.matches.len: cbChecked else: cbGrayed
    tree.propagateChecks = true
    tree.items[0].expand()
    tree.endUpdate()
    tree.onChange = proc(s: Control, node: TreeNode) =
      # Moving within the file whose rebuild is pending keeps the debounce.
      if node != nil and node.fileNode.index == queued: return
      previewTimer.enabled = false
      queued = -1
      if node != nil: preview(node.fileNode.index)
    tree.onChecked = proc(s: Control, node: TreeNode) =
      let root = node.fileNode
      let i = root.index
      let file = review.files[i]
      file.setChecked(if root == node: -1 else: node.index, node.checked == cbChecked,
                      lazy = true)
      root.text = caption(file)
      diffed[i] = false
      updateCounts()
      if tree.selected != nil and tree.selected.fileNode == root:
        queued = i
        previewTimer.enabled = false
        previewTimer.enabled = true
      else: tree.selected = node
    tree.selected = tree.items[0]
  else:
    for f in review.files: files.items.add $f.changes & "    " & f.path
    files.onChange = proc(s: Control) = preview(files.itemIndex)
    if review.files.len > 0: files.itemIndex = 0
  d.onShow = proc(s: Control) =
    syncHeaderHeight()
    d.activeControl = navigator
  d.onResize = proc(s: Control) =
    syncHeaderHeight()
  d.keyPreview = true
  d.onKeyDown = proc(s: Control, key: var Key, shift: ShiftState) =
    if key == keyEscape and not split.focused:
      d.modalResult = mrCancel
      key = Key(0)
    elif key == keyF7 and (shift - {ssShift}) == {}:
      if ssShift in shift: view.previousChange() else: view.nextChange()
      key = Key(0)
  withModal(d):
    result = dlgResult == mrOk and review.canApply

proc showDiffPairDefault*(title, leftCaption, rightCaption, fileName: string,
                          data: sink LineDiff) =
  # showModal chooses the active window as parent. Do not keep large
  # comparison snapshots in the main form's owned components after close.
  let d = newForm(nil, 1100, 700)
  d.caption = title
  d.borderStyle = bsSizeable
  d.constraints = constraints(minWidth = 520, minHeight = 260)
  d.position = poScreenCenter
  let view = newDiffView(d)
  view.align = alClient
  let lexer = guessHighlighter(fileName)
  view.setComparison(data, leftCaption, rightCaption, lexer)
  d.onShow = proc(s: Control) = d.activeControl = view
  d.keyPreview = true
  d.onKeyDown = proc(s: Control, key: var Key, shift: ShiftState) =
    if key == keyEscape:
      d.modalResult = mrCancel
      key = Key(0)
  withModal(d):
    discard

proc showDiffDefault*(file, caption: string, data: sink LineDiff) =
  showDiffPairDefault("Compare " & file & " with " & caption,
                      caption & " - " & file, "Current - " & file, file, data)

proc showHistoryDefault*(owner: Form, title: string, rows: seq[HistoryRow],
                         act: proc(i: int, a: HistoryAction): ActResult) =
  ## Open and Restore close the list. Compare and Save as Copy keep it open.
  let r = newRowDialog(owner, title, "Saved versions, newest first:",
    [("Saved", 180), ("File", 300), ("Size", 120)],
    ["&Open", "Co&mpare", "&Restore", "Save as &Copy..."])
  r.form.constraints = constraints(minWidth = 570, minHeight = 260)
  for row in rows:
    let it = r.lv.items.add(row.time)
    it.subItems.add row.file
    it.subItems.add row.size
  if rows.len > 0: r.lv.itemIndex = 0
  proc run(a: HistoryAction) =
    let k = r.lv.itemIndex
    if k < 0 or k >= rows.len: return
    let res = act(k, a)
    if res.msg.len > 0: r.status.caption = res.msg
    if res.ok and a in {haOpen, haRestore}: r.form.modalResult = mrOk
  r.buttons[0].onClick = proc(s: Control) = run(haOpen)
  r.buttons[1].onClick = proc(s: Control) = run(haCompare)
  r.buttons[2].onClick = proc(s: Control) = run(haRestore)
  r.buttons[3].onClick = proc(s: Control) = run(haSaveCopy)
  r.lv.onDblClick = proc(s: Control) = run(haOpen)
  withModal(r.form):
    discard

proc showBranchesDefault*(owner: Form, title: string, rows: seq[BranchRow],
                          act: proc(i: int, a: UndoBranchAction): ActResult) =
  ## Preview keeps the list open. Restore closes it: the list is out of date then.
  let r = newRowDialog(owner, title,
    "Texts that an edit after Undo discarded, newest first. Restoring is one undo step.",
    [("Abandoned", 150), ("Lines", 70), ("Restoring changes", 150), ("", 260)],
    ["&Preview", "&Restore"])
  r.form.constraints = constraints(minWidth = 570, minHeight = 260)
  for row in rows:
    let it = r.lv.items.add(row.time)
    it.subItems.add row.lines
    it.subItems.add row.change
    it.subItems.add row.note
  if rows.len > 0: r.lv.itemIndex = 0
  proc run(a: UndoBranchAction) =
    let k = r.lv.itemIndex
    if k < 0 or k >= rows.len: return
    let res = act(k, a)
    if res.msg.len > 0: r.status.caption = res.msg
    if res.ok and a == ubRestore: r.form.modalResult = mrOk
  r.buttons[0].onClick = proc(s: Control) = run(ubPreview)
  r.buttons[1].onClick = proc(s: Control) = run(ubRestore)
  r.lv.onDblClick = proc(s: Control) = run(ubPreview)
  withModal(r.form):
    discard

proc radioColumn(d: Form, title: string, items: openArray[string], left, top, width: float32,
                 selected: int): seq[RadioButton] =
  let box = newGroupBox(d, title, left, top, width, 24 + 28 * items.len.float32 + 8)
  for i, it in items:
    result.add newRadioButton(box, it, i == selected, 12, 24 + 28 * i.float32, width - 24)

proc askAlignDefault*(o: var AlignOptions): bool =
  let d = newForm(nil, 440, 300)
  d.caption = "Alignment"
  d.borderStyle = bsSingle
  d.position = poScreenCenter
  let hs = radioColumn(d, "Horizontal", ["No change", "Left sides", "Centers", "Right sides",
                                         "Space equally", "Center in window"],
                       16, 12, 200, ord o.horizontal)
  let vs = radioColumn(d, "Vertical", ["No change", "Tops", "Centers", "Bottoms",
                                       "Space equally", "Center in window"],
                       224, 12, 200, ord o.vertical)
  addOkCancel(d, 244, 252)
  withModal(d):
    if dlgResult == mrOk:
      for i, b in hs:
        if b.checked: o.horizontal = HorzAlign(i)
      for i, b in vs:
        if b.checked: o.vertical = VertAlign(i)
      result = true

proc askSizeDefault*(o: var SizeOptions): bool =
  let d = newForm(nil, 440, 250)
  d.caption = "Size"
  d.borderStyle = bsSingle
  d.position = poScreenCenter
  let names = ["No change", "Shrink to smallest", "Grow to largest", "Width:"]
  let hnames = ["No change", "Shrink to smallest", "Grow to largest", "Height:"]
  let ws = radioColumn(d, "Width", names, 16, 12, 200, ord o.widthMode)
  let hs = radioColumn(d, "Height", hnames, 224, 12, 200, ord o.heightMode)
  let wv = newSpinEdit(d, o.width, 120, 12 + 24 + 28 * 3, 84, 24)
  wv.minValue = 1
  wv.maxValue = 10000
  wv.onChange = proc(s: Control) = ws[3].checked = true
  let hv = newSpinEdit(d, o.height, 328, 12 + 24 + 28 * 3, 84, 24)
  hv.minValue = 1
  hv.maxValue = 10000
  hv.onChange = proc(s: Control) = hs[3].checked = true
  addOkCancel(d, 244, 200)
  withModal(d):
    if dlgResult == mrOk:
      for i, b in ws:
        if b.checked: o.widthMode = SizeMode(i)
      for i, b in hs:
        if b.checked: o.heightMode = SizeMode(i)
      o.width = wv.value
      o.height = hv.value
      result = true

proc askOrderDefault*(title: string, items: seq[string]): seq[int] =
  ## A list with Move Up and Move Down; OK gives the indexes in the new order.
  let d = newForm(nil, 380, 380)
  d.caption = title
  d.borderStyle = bsSingle
  d.position = poScreenCenter
  var order = toSeq(0 ..< items.len)
  let lb = newListBox(d, 16, 16, 250, 270)
  for i in order: lb.items.add items[i]
  lb.itemIndex = 0
  proc move(by: int) =
    let i = lb.itemIndex
    let j = i + by
    if i < 0 or j < 0 or j >= order.len: return
    swap(order[i], order[j])
    lb.items[i] = items[order[i]]
    lb.items[j] = items[order[j]]
    lb.itemIndex = j
  let up = newButton(d, "Move &Up", 276, 16, 90, 32)
  up.onClick = proc(sender: Control) = move(-1)
  let down = newButton(d, "Move &Down", 276, 56, 90, 32)
  down.onClick = proc(sender: Control) = move(1)
  addOkCancel(d, 188, 306)
  d.activeControl = lb
  withModal(d):
    if dlgResult == mrOk: result = order

const OptionsPreviewCode* = """## The color preview: a doc comment
import std/strutils

type
  Shape* = object      # a plain comment
    name: string
    sides: int

const Greeting = "Hello"
proc describe*(s: Shape): string {.inline.} =
  if s.sides > 2 and s.name.len != 0:
    result = Greeting & ", " & s.name & '!' & $(s.sides * 0x10)
  else:
    result = "nothing"
"""

type
  OptionsLayout = ref object
    categories: ListBox
    okBtn, cancelBtn: Button
    scrolls: array[6, ScrollBox]
    # editor
    familyLbl, fontSizeLbl, tabWidthLbl: Label
    displayBox: GroupBox
    # colors
    schemeLbl, colorLbl, colorNote: Label
    # lsp
    acDelayLbl, acMinCharsLbl: Label
    lspBox: GroupBox
    lspPathLbl, lspNote, lspTimeoutLbl: Label
    # toolchain
    nimLbl, nimNote, fmtLbl, fmtNote: Label
    # privacy
    clipLimitLbl, pvNote: Label
    # recovery
    histVerLbl, histDaysLbl, histMBLbl, rhNote: Label

  OptionsDialog* = ref object
    ## The Tools > Options dialog, built but not shown (`newOptionsDialog`);
    ## `askEditorOptionsDefault` shows it. Tests drive the controls directly.
    form*: Form
    pages*: PageControl
    # editor
    family*: ComboBox
    fontSize*, tabWidth*: SpinEdit
    insertSpaces*, lineNumbers*, indentGuides*, whitespace*, currentLine*,
      brackets*, folding*, minimap*, trailingNewline*, sticky*: CheckBox
    # syntax colors
    scheme*: ComboBox
    tokens*: ListBox
    tokenColor*: Edit
    swatch*: Panel
    tokenBold*, tokenItalic*: CheckBox
    resetToken*: Button
    preview*: CodeEdit
    schemeIds*: seq[string]
    overrides*: Table[string, TokenOverride]
    # code insight and the language server
    autoComplete*: CheckBox
    acDelay*, acMinChars*: SpinEdit
    lspEnabled*: CheckBox
    lspPath*: Edit
    lspTimeout*: SpinEdit
    # toolchain and lint
    nimPath*: Edit
    styleCheck*, checkOnSave*, formatOnSave*, notices*: CheckBox
    formatter*: ComboBox
    # privacy
    when not defined(nimradNoAi):
      aiEnabled*: CheckBox      ## on the AI page
      aiNote: Label
      aiHost*: Panel            ## where the settings of AI Chat are shown
    recordTerminal*, recordClipboard*: CheckBox
    clipLimit*: SpinEdit        ## KiB
    # recovery and local history
    recovery*, history*: CheckBox
    historyVersions*, historyDays*, historyMB*: SpinEdit
    clearHistory*: Button       ## Clear history for this project (disabled without a project)
    clearHistoryNote*: Label
    onClearHistory*: proc(): string
      ## Deletes the open project's history now; the text says what was done.
    resetDefaults*: Button
    loading: bool               ## controls are being filled by code (no events)
    syncingPage: bool           ## syncing category list and PageControl selection
    browsingCategories: bool    ## user is arrowing through the category list
    layout: OptionsLayout

const
  FormatterChoices = ["nimpretty", "nph", "none"]
  OptionsCategories = @[
    "Editor",
    "Syntax Colors",
    "Code Insight & LSP",
    "Toolchain & Lint",
    "Privacy",
    "Recovery & History",
  ] & (when defined(nimradNoAi): newSeq[string]() else: @["AI"])
  OptionsPageEditor* = 0
  OptionsPageColors* = 1
  OptionsPageLsp* = 2
  OptionsPageToolchain* = 3
  OptionsPagePrivacy* = 4
  OptionsPageRecovery* = 5
  OptionsPageAi* = 6            ## not in an AI-free build

proc selectedToken*(d: OptionsDialog): TokenKind =
  let i = clamp(d.tokens.itemIndex, 0, EditableTokenKinds.high)
  EditableTokenKinds[i]

proc selectedScheme*(d: OptionsDialog): string =
  let i = d.scheme.itemIndex
  if i >= 0 and i < d.schemeIds.len: d.schemeIds[i] else: DefaultColorScheme

proc showToken(d: OptionsDialog, syncColorField = true) =
  ## The color, bold and italic of the selected token as the scheme (with the
  ## overrides) has them.
  let k = d.selectedToken
  let r = resolveScheme(d.selectedScheme, currentTheme(), d.overrides)
  let st = r.styles.table[k]
  d.loading = true
  if syncColorField:
    d.tokenColor.text = formatHexColor(st.color)
  d.swatch.color = st.color
  d.tokenBold.checked = fsBold in st.style
  d.tokenItalic.checked = fsItalic in st.style
  d.resetToken.enabled = d.overrides.hasKey(tokenKey(k))
  d.loading = false

proc refreshPreview*(d: OptionsDialog, syncColorField = true) =
  ## The preview and the token fields follow the scheme and the overrides.
  applySyntaxColors(d.preview, d.selectedScheme, d.overrides)
  d.showToken(syncColorField)

proc setOverride(d: OptionsDialog, change: proc(o: var TokenOverride),
                 syncColorField = true) =
  let key = tokenKey(d.selectedToken)
  var o = d.overrides.getOrDefault(key)
  change(o)
  d.overrides[key] = o
  d.overrides = cleanTokenOverrides(d.overrides)
  d.refreshPreview(syncColorField)

proc load*(d: OptionsDialog, o: EditorOptions) =
  ## Fills every control from `o`.
  d.loading = true
  d.family.text = if o.fontFamily.len > 0: o.fontFamily else: d.family.items[0]
  d.fontSize.value = o.fontSize
  d.tabWidth.value = o.tabWidth
  d.insertSpaces.checked = o.insertSpaces
  d.lineNumbers.checked = o.lineNumbers
  d.indentGuides.checked = o.showIndentGuides
  d.whitespace.checked = o.showWhitespace
  d.currentLine.checked = o.highlightCurrentLine
  d.brackets.checked = o.highlightBrackets
  d.folding.checked = o.codeFolding
  d.minimap.checked = o.showMinimap
  d.sticky.checked = o.stickyScroll
  d.trailingNewline.checked = o.ensureTrailingNewline
  d.scheme.itemIndex = max(d.schemeIds.find(normalizeColorScheme(o.colorScheme)), 0)
  d.overrides = cleanTokenOverrides(o.tokenOverrides)
  d.autoComplete.checked = o.autoComplete
  d.acDelay.value = o.autoCompleteDelayMs
  d.acMinChars.value = o.autoCompleteMinChars
  d.lspEnabled.checked = o.lspEnabled
  d.lspPath.text = o.lspPath
  d.lspTimeout.value = o.lspTimeoutMs
  d.nimPath.text = o.nimPath
  d.styleCheck.checked = o.styleCheck
  d.checkOnSave.checked = o.checkOnSave
  d.formatter.itemIndex = max(FormatterChoices.find(normalizeFormatter(o.formatter)), 0)
  d.formatOnSave.checked = o.formatOnSave
  d.notices.checked = o.showNotices
  when not defined(nimradNoAi): d.aiEnabled.checked = o.aiEnabled
  d.recordTerminal.checked = o.recordTerminalHistory
  d.recordClipboard.checked = o.recordClipboardHistory
  d.clipLimit.value = max(o.clipboardMaxBytes div 1024, 1)
  d.recovery.checked = o.recoveryEnabled
  d.history.checked = o.historyEnabled
  d.historyVersions.value = o.historyMaxVersions
  d.historyDays.value = o.historyMaxDays
  d.historyMB.value = o.historyMaxMB
  d.loading = false
  d.refreshPreview()

proc collect*(d: OptionsDialog): EditorOptions =
  ## The values of the controls.
  let t = d.family.text.strip
  result.fontFamily = if t == d.family.items[0] or t.len == 0: "" else: t
  result.fontSize = d.fontSize.value
  result.tabWidth = d.tabWidth.value
  result.insertSpaces = d.insertSpaces.checked
  result.lineNumbers = d.lineNumbers.checked
  result.showIndentGuides = d.indentGuides.checked
  result.showWhitespace = d.whitespace.checked
  result.highlightCurrentLine = d.currentLine.checked
  result.highlightBrackets = d.brackets.checked
  result.codeFolding = d.folding.checked
  result.showMinimap = d.minimap.checked
  result.stickyScroll = d.sticky.checked
  result.ensureTrailingNewline = d.trailingNewline.checked
  result.colorScheme = d.selectedScheme
  result.tokenOverrides = cleanTokenOverrides(d.overrides)
  result.autoComplete = d.autoComplete.checked
  result.autoCompleteDelayMs = d.acDelay.value
  result.autoCompleteMinChars = d.acMinChars.value
  result.lspEnabled = d.lspEnabled.checked
  result.lspPath = d.lspPath.text.strip
  result.lspTimeoutMs = d.lspTimeout.value
  result.nimPath = d.nimPath.text.strip
  result.styleCheck = d.styleCheck.checked
  result.checkOnSave = d.checkOnSave.checked
  let fi = clamp(d.formatter.itemIndex, 0, FormatterChoices.high)
  result.formatter = FormatterChoices[fi]
  result.formatOnSave = d.formatOnSave.checked
  result.showNotices = d.notices.checked
  when not defined(nimradNoAi): result.aiEnabled = d.aiEnabled.checked
  result.recordTerminalHistory = d.recordTerminal.checked
  result.recordClipboardHistory = d.recordClipboard.checked
  result.clipboardMaxBytes = d.clipLimit.value * 1024
  result.recoveryEnabled = d.recovery.checked
  result.historyEnabled = d.history.checked
  result.historyMaxVersions = d.historyVersions.value
  result.historyMaxDays = d.historyDays.value
  result.historyMaxMB = d.historyMB.value

proc spin(parent: Container, value, lo, hi: int, left, top: float32, width = 96'f32): SpinEdit =
  result = newSpinEdit(parent, value, left, top, width, 24)
  result.minValue = lo
  result.maxValue = hi

proc measureTextW(c: Control, text: string): float32 =
  if c.canMeasure: ceil(c.measure(displayText(text), c.font).w)
  else: ceil(float32(displayText(text).len) * c.font.size * 0.58'f32)

proc measureLineH(c: Control): float32 =
  if c.canMeasure: max(ceil(c.measure("Ag", c.font).h), ceil(c.font.size))
  else: ceil(c.font.size * 1.3'f32)

proc measureWrapH(l: Label, width: float32): float32 =
  let lineH = measureLineH(l)
  if width <= 0 or l.caption.len == 0: return lineH
  if l.canMeasure:
    max(lineH, ceil(l.measure(displayText(l.caption), l.font, width).h))
  else:
    let perLine = max(1, int(floor(width / max(l.font.size * 0.55'f32, 4'f32))))
    var lines = 0
    for part in displayText(l.caption).split('\n'):
      lines += max(1, (part.len + perLine - 1) div perLine)
    max(lineH, float32(lines) * lineH)

proc checkboxWidth(cb: CheckBox): float32 =
  measureTextW(cb, cb.caption) + 30'f32

proc firstFieldOfPage(d: OptionsDialog, page: int): Control =
  case page
  of OptionsPageEditor: d.family
  of OptionsPageColors: d.scheme
  of OptionsPageLsp: d.autoComplete
  of OptionsPageToolchain: d.nimPath
  of OptionsPagePrivacy: d.recordTerminal
  of OptionsPageRecovery: d.recovery
  else:
    when defined(nimradNoAi): d.family else: d.aiEnabled

proc focusCurrentPage(d: OptionsDialog) =
  let target = d.firstFieldOfPage(d.pages.activePageIndex)
  if target != nil:
    d.form.activeControl = target

proc syncOptionsLayout(d: OptionsDialog) =
  let f = d.form
  let l = d.layout
  let lineH = measureLineH(f)
  let ctrlH = max(f.theme.controlHeight, lineH + 10'f32)
  let btnH = max(30'f32, ctrlH + 2'f32)
  let checkH = max(24'f32, lineH + 8'f32)
  let gap = max(8'f32, round(lineH * 0.45'f32))
  let pad = 16'f32
  let outerPad = 12'f32

  # Outer shell: category list + page host + bottom button bar
  var maxCatW = 0'f32
  for cat in OptionsCategories:
    maxCatW = max(maxCatW, measureTextW(l.categories, cat))
  let catW = clamp(maxCatW + 32'f32, 168'f32, max(220'f32, f.width * 0.32'f32))

  let resetW = max(130'f32, measureTextW(d.resetDefaults, d.resetDefaults.caption) + 28'f32)
  let okW = max(90'f32, measureTextW(l.okBtn, l.okBtn.caption) + 28'f32)
  let cancelW = max(90'f32, measureTextW(l.cancelBtn, l.cancelBtn.caption) + 28'f32)
  let barY = max(f.height - outerPad - btnH, 120'f32)
  let bodyH = max(barY - 2 * outerPad, 200'f32)

  l.categories.setBounds(outerPad, outerPad, catW, bodyH)
  let pcW = max(f.width - 3 * outerPad - catW, 320'f32)
  d.pages.setBounds(outerPad + catW + outerPad, outerPad, pcW, bodyH)

  d.resetDefaults.setBounds(outerPad, barY, resetW, btnH)
  l.cancelBtn.setBounds(f.width - outerPad - cancelW, barY, cancelW, btnH)
  l.okBtn.setBounds(l.cancelBtn.left - outerPad - okW, barY, okW, btnH)

  # Reserve space for a vertical scrollbar so wrapped notes never hide under it.
  let innerW = max(pcW - 2 * pad - 18'f32, 280'f32)
  let rowStep = max(ctrlH, lineH) + gap
  let checkStep = checkH + max(4'f32, gap * 0.5'f32)
  let labelOffY = max(0'f32, round((ctrlH - lineH) * 0.5'f32))
  let groupTop = max(24'f32, lineH + 10'f32)

  proc placeNote(lbl: Label, x, y, w: float32): float32 =
    lbl.wordWrap = true
    let avail = max(w, 120'f32)
    let h = measureWrapH(lbl, avail)
    lbl.setBounds(x, y, avail, h)
    h

  # ---------------------------------------------------------------- Editor
  var y = pad
  let edLblW = max(measureTextW(l.familyLbl, l.familyLbl.caption),
                   max(measureTextW(l.fontSizeLbl, l.fontSizeLbl.caption),
                       measureTextW(l.tabWidthLbl, l.tabWidthLbl.caption))) + 12'f32
  let edFieldX = pad + edLblW
  let edSpinW = max(96'f32, measureTextW(d.fontSize, "40") + 52'f32)

  l.familyLbl.setBounds(pad, y + labelOffY, edLblW, lineH + 2'f32)
  d.family.setBounds(edFieldX, y, max(innerW - edLblW, 160'f32), ctrlH)
  y += rowStep

  l.fontSizeLbl.setBounds(pad, y + labelOffY, edLblW, lineH + 2'f32)
  d.fontSize.setBounds(edFieldX, y, edSpinW, ctrlH)
  y += rowStep

  l.tabWidthLbl.setBounds(pad, y + labelOffY, edLblW, lineH + 2'f32)
  d.tabWidth.setBounds(edFieldX, y, edSpinW, ctrlH)
  y += rowStep + 4'f32

  let col1 = [d.insertSpaces, d.lineNumbers, d.indentGuides, d.whitespace, d.minimap]
  let col2 = [d.currentLine, d.brackets, d.folding, d.trailingNewline, d.sticky]
  var col1W, col2W = 0'f32
  for cb in col1: col1W = max(col1W, checkboxWidth(cb))
  for cb in col2: col2W = max(col2W, checkboxWidth(cb))
  let twoCols = col1W + col2W + 36'f32 <= innerW
  let boxW = if twoCols: innerW else: max(innerW, max(col1W, col2W) + 24'f32)
  var by = groupTop
  if twoCols:
    let c1w = max(col1W, floor((innerW - 36'f32) * 0.5'f32))
    let c2x = 12'f32 + c1w + 12'f32
    let c2w = max(col2W, innerW - c2x - 12'f32)
    for i in 0 ..< col1.len:
      col1[i].setBounds(12'f32, by, c1w, checkH)
      col2[i].setBounds(c2x, by, c2w, checkH)
      by += checkStep
  else:
    for cb in col1:
      cb.setBounds(12'f32, by, max(innerW - 24'f32, checkboxWidth(cb)), checkH)
      by += checkStep
    for cb in col2:
      cb.setBounds(12'f32, by, max(innerW - 24'f32, checkboxWidth(cb)), checkH)
      by += checkStep
  l.displayBox.setBounds(pad, y, boxW, by + 8'f32)

  # --------------------------------------------------------- Syntax Colors
  y = pad
  let scLblW = measureTextW(l.schemeLbl, l.schemeLbl.caption) + 12'f32
  l.schemeLbl.setBounds(pad, y + labelOffY, scLblW, lineH + 2'f32)
  d.scheme.setBounds(pad + scLblW, y, max(innerW - scLblW, 180'f32), ctrlH)
  y += rowStep + 2'f32

  let tokensTop = y
  var maxTokW = 0'f32
  for i in 0 ..< d.tokens.items.count:
    maxTokW = max(maxTokW, measureTextW(d.tokens, d.tokens.items[i]))
  let tokW = clamp(maxTokW + 30'f32, 160'f32, max(180'f32, floor(innerW * 0.40'f32)))
  let rightX = pad + tokW + 16'f32
  let rightW = max(innerW - tokW - 16'f32, 160'f32)

  let colorLblW = measureTextW(l.colorLbl, l.colorLbl.caption) + 8'f32
  let swatchSz = ctrlH
  let editW = max(96'f32, min(max(110'f32, measureTextW(d.tokenColor, "#ffffff") + 24'f32),
                              max(96'f32, rightW - colorLblW - swatchSz - 8'f32)))
  l.colorLbl.setBounds(rightX, y + labelOffY, colorLblW, lineH + 2'f32)
  d.tokenColor.setBounds(rightX + colorLblW, y, editW, ctrlH)
  d.swatch.setBounds(d.tokenColor.left + d.tokenColor.width + 8'f32, y, swatchSz, swatchSz)
  y += rowStep

  let boldW = checkboxWidth(d.tokenBold)
  let italicW = checkboxWidth(d.tokenItalic)
  if boldW + italicW + 12'f32 <= rightW:
    d.tokenBold.setBounds(rightX, y, boldW, checkH)
    d.tokenItalic.setBounds(rightX + boldW + 12'f32, y, italicW, checkH)
    y += checkStep
  else:
    d.tokenBold.setBounds(rightX, y, max(boldW, rightW), checkH)
    y += checkStep
    d.tokenItalic.setBounds(rightX, y, max(italicW, rightW), checkH)
    y += checkStep

  let resetTokW = max(120'f32, measureTextW(d.resetToken, d.resetToken.caption) + 28'f32)
  d.resetToken.setBounds(rightX, y, min(resetTokW, rightW), btnH)
  y += btnH + gap

  let colorNoteH = placeNote(l.colorNote, rightX, y, rightW)
  let topSectionBottom = max(tokensTop + 140'f32, l.colorNote.top + colorNoteH)
  d.tokens.setBounds(pad, tokensTop, tokW, topSectionBottom - tokensTop)

  let previewTop = topSectionBottom + gap + 2'f32
  let previewH = max(158'f32, bodyH - previewTop - pad - 4'f32)
  d.preview.setBounds(pad, previewTop, innerW, previewH)

  # ------------------------------------------------- Code Insight & LSP
  y = pad
  d.autoComplete.setBounds(pad, y, max(innerW, checkboxWidth(d.autoComplete)), checkH)
  y += checkStep + 2'f32

  let acLblW = max(measureTextW(l.acDelayLbl, l.acDelayLbl.caption),
                   measureTextW(l.acMinCharsLbl, l.acMinCharsLbl.caption)) + 12'f32
  let acSpinX = 36'f32 + acLblW
  let acSpinW = max(96'f32, measureTextW(d.acDelay, "2000") + 52'f32)

  l.acDelayLbl.setBounds(36'f32, y + labelOffY, acLblW, lineH + 2'f32)
  d.acDelay.setBounds(acSpinX, y, acSpinW, ctrlH)
  y += rowStep

  l.acMinCharsLbl.setBounds(36'f32, y + labelOffY, acLblW, lineH + 2'f32)
  d.acMinChars.setBounds(acSpinX, y, acSpinW, ctrlH)
  y += rowStep + 4'f32

  var ly = groupTop
  let lspInnerW = max(innerW - 24'f32, 220'f32)
  let lspChkW = checkboxWidth(d.lspEnabled)
  d.lspEnabled.setBounds(12'f32, ly, max(lspInnerW, lspChkW), checkH)
  ly += checkStep + 2'f32

  let lspLblW = max(measureTextW(l.lspPathLbl, l.lspPathLbl.caption),
                    measureTextW(l.lspTimeoutLbl, l.lspTimeoutLbl.caption)) + 12'f32
  let lspFieldX = 12'f32 + lspLblW
  let lspFieldW = max(lspInnerW - lspLblW, 140'f32)

  l.lspPathLbl.setBounds(12'f32, ly + labelOffY, lspLblW, lineH + 2'f32)
  d.lspPath.setBounds(lspFieldX, ly, lspFieldW, ctrlH)
  ly += ctrlH + max(4'f32, gap * 0.5'f32)

  ly += placeNote(l.lspNote, lspFieldX, ly, lspFieldW) + gap

  let lspSpinW = max(110'f32, measureTextW(d.lspTimeout, "60000") + 52'f32)
  l.lspTimeoutLbl.setBounds(12'f32, ly + labelOffY, lspLblW, lineH + 2'f32)
  d.lspTimeout.setBounds(lspFieldX, ly, lspSpinW, ctrlH)
  ly += ctrlH + 12'f32

  let lspBoxW = max(innerW, lspChkW + 24'f32)
  l.lspBox.setBounds(pad, y, lspBoxW, ly)

  # ------------------------------------------------- Toolchain & Lint
  y = pad
  let tcLblW = max(measureTextW(l.nimLbl, l.nimLbl.caption),
                   measureTextW(l.fmtLbl, l.fmtLbl.caption)) + 12'f32
  let tcFieldX = pad + tcLblW
  let tcFieldW = max(innerW - tcLblW, 160'f32)

  l.nimLbl.setBounds(pad, y + labelOffY, tcLblW, lineH + 2'f32)
  d.nimPath.setBounds(tcFieldX, y, tcFieldW, ctrlH)
  y += ctrlH + max(4'f32, gap * 0.5'f32)

  y += placeNote(l.nimNote, tcFieldX, y, tcFieldW) + gap

  d.styleCheck.setBounds(pad, y, max(innerW, checkboxWidth(d.styleCheck)), checkH)
  y += checkStep
  d.checkOnSave.setBounds(pad, y, max(innerW, checkboxWidth(d.checkOnSave)), checkH)
  y += checkStep + 4'f32

  var maxFmtW = 0'f32
  for i in 0 ..< d.formatter.items.count:
    maxFmtW = max(maxFmtW, measureTextW(d.formatter, d.formatter.items[i]))
  l.fmtLbl.setBounds(pad, y + labelOffY, tcLblW, lineH + 2'f32)
  d.formatter.setBounds(tcFieldX, y, max(180'f32, maxFmtW + 44'f32), ctrlH)
  y += rowStep

  d.formatOnSave.setBounds(pad, y, max(innerW, checkboxWidth(d.formatOnSave)), checkH)
  y += checkStep + 4'f32
  y += placeNote(l.fmtNote, pad, y, innerW) + gap
  d.notices.setBounds(pad, y, max(innerW, checkboxWidth(d.notices)), checkH)

  # ------------------------------------------------------------ Privacy
  y = pad
  d.recordTerminal.setBounds(pad, y, max(innerW, checkboxWidth(d.recordTerminal)), checkH)
  y += checkStep
  d.recordClipboard.setBounds(pad, y, max(innerW, checkboxWidth(d.recordClipboard)), checkH)
  y += checkStep + 2'f32

  let pvLblW = measureTextW(l.clipLimitLbl, l.clipLimitLbl.caption) + 12'f32
  let pvSpinW = max(110'f32, measureTextW(d.clipLimit, "10240") + 52'f32)
  if 36'f32 + pvLblW + pvSpinW <= pad + innerW:
    l.clipLimitLbl.setBounds(36'f32, y + labelOffY, pvLblW, lineH + 2'f32)
    d.clipLimit.setBounds(36'f32 + pvLblW, y, pvSpinW, ctrlH)
    y += rowStep + 4'f32
  else:
    let lblH = placeNote(l.clipLimitLbl, 36'f32, y, innerW - 20'f32)
    y += lblH + 4'f32
    d.clipLimit.setBounds(36'f32, y, pvSpinW, ctrlH)
    y += rowStep + 4'f32
  discard placeNote(l.pvNote, pad, y, innerW)
  when not defined(nimradNoAi):
    d.aiEnabled.height = checkH
    d.aiNote.height = measureWrapH(d.aiNote, max(pcW - 2 * pad, 120'f32)) + 4'f32

  # ------------------------------------------------- Recovery & History
  y = pad
  d.recovery.setBounds(pad, y, max(innerW, checkboxWidth(d.recovery)), checkH)
  y += checkStep
  d.history.setBounds(pad, y, max(innerW, checkboxWidth(d.history)), checkH)
  y += checkStep + 2'f32

  let rhLblW = max(measureTextW(l.histVerLbl, l.histVerLbl.caption),
                   max(measureTextW(l.histDaysLbl, l.histDaysLbl.caption),
                       measureTextW(l.histMBLbl, l.histMBLbl.caption))) + 12'f32
  let rhSpinW = max(110'f32, measureTextW(d.historyVersions, "10000") + 52'f32)
  if 36'f32 + rhLblW + rhSpinW <= pad + innerW:
    let rhSpinX = 36'f32 + rhLblW
    l.histVerLbl.setBounds(36'f32, y + labelOffY, rhLblW, lineH + 2'f32)
    d.historyVersions.setBounds(rhSpinX, y, rhSpinW, ctrlH)
    y += rowStep
    l.histDaysLbl.setBounds(36'f32, y + labelOffY, rhLblW, lineH + 2'f32)
    d.historyDays.setBounds(rhSpinX, y, rhSpinW, ctrlH)
    y += rowStep
    l.histMBLbl.setBounds(36'f32, y + labelOffY, rhLblW, lineH + 2'f32)
    d.historyMB.setBounds(rhSpinX, y, rhSpinW, ctrlH)
    y += rowStep + 4'f32
  else:
    for pair in [(l.histVerLbl, d.historyVersions),
                 (l.histDaysLbl, d.historyDays),
                 (l.histMBLbl, d.historyMB)]:
      y += placeNote(pair[0], 36'f32, y, innerW - 20'f32) + 4'f32
      pair[1].setBounds(36'f32, y, rhSpinW, ctrlH)
      y += rowStep

  let clearW = max(220'f32, measureTextW(d.clearHistory, d.clearHistory.caption) + 28'f32)
  d.clearHistory.setBounds(pad, y, min(clearW, innerW), btnH)
  let noteRightAvail = innerW - d.clearHistory.width - 12'f32
  if noteRightAvail >= 160'f32:
    let chNoteH = placeNote(d.clearHistoryNote, pad + d.clearHistory.width + 12'f32,
                            y + max(0'f32, round((btnH - lineH) * 0.5'f32)), noteRightAvail)
    y += max(btnH, chNoteH) + gap
  else:
    y += btnH + 6'f32
    y += placeNote(d.clearHistoryNote, pad, y, innerW) + gap
  discard placeNote(l.rhNote, pad, y, innerW)

proc newOptionsDialog*(o: EditorOptions, onClearHistory: proc(): string = nil,
                       aiSettings: Control = nil): OptionsDialog =
  ## Builds the Options dialog (pages with a category list) with the values of `o`.
  ## `aiSettings` moves to the AI page. The caller takes it back afterwards.
  let d = OptionsDialog()
  let l = OptionsLayout()
  d.layout = l
  let f = newForm(nil, 820, 520)
  d.form = f
  f.caption = "Options"
  f.borderStyle = bsSizeable
  f.position = poScreenCenter
  f.constraints = constraints(minWidth = 680, minHeight = 460)
  f.keyPreview = true

  let cats = newListBox(f, 12, 12, 176, 452)
  for c in OptionsCategories: cats.items.add c
  cats.itemIndex = 0
  l.categories = cats

  let pc = newPageControl(f, 200, 12, 608, 452)
  pc.showTabs = false
  d.pages = pc

  proc pageScroll(sheet: TabSheet, idx: int): ScrollBox =
    let sb = newScrollBox(sheet)
    sb.align = alClient
    sb.padding = spacing(0, 0, 0, 12)
    l.scrolls[idx] = sb
    sb

  # ---------------------------------------------------------------- Editor
  let ed = pageScroll(newTabSheet(pc, "Editor"), OptionsPageEditor)
  l.familyLbl = newLabel(ed, "Font:", 16, 20, 120)
  d.family = newComboBox(ed, csDropDown, 150, 16, 300)
  l.familyLbl.focusControl = d.family
  d.family.items.add "(default monospace)"
  var seen: seq[string]
  for fam in systemFontFamilies() & registeredFontFamilies():
    if fam notin seen:
      seen.add fam
      d.family.items.add fam
  l.fontSizeLbl = newLabel(ed, "Font size (6 - 40):", 16, 60, 130)
  d.fontSize = spin(ed, o.fontSize, 6, 40, 150, 56)
  l.fontSizeLbl.focusControl = d.fontSize.edit
  l.tabWidthLbl = newLabel(ed, "Tab width (1 - 16):", 16, 98, 130)
  d.tabWidth = spin(ed, o.tabWidth, 1, 16, 150, 94)
  l.tabWidthLbl.focusControl = d.tabWidth.edit
  let box = newGroupBox(ed, "Display", 16, 136, 560, 186)
  l.displayBox = box
  d.insertSpaces = newCheckBox(box, "Insert spaces for Tab", false, 12, 26, 260)
  d.lineNumbers = newCheckBox(box, "Show line numbers", false, 12, 56, 260)
  d.indentGuides = newCheckBox(box, "Show indent guides", false, 12, 86, 260)
  d.whitespace = newCheckBox(box, "Show whitespace", false, 12, 116, 260)
  d.minimap = newCheckBox(box, "Show minimap", false, 12, 146, 260)
  d.currentLine = newCheckBox(box, "Highlight the current line", false, 286, 26, 260)
  d.brackets = newCheckBox(box, "Highlight matching brackets", false, 286, 56, 260)
  d.folding = newCheckBox(box, "Code folding", false, 286, 86, 260)
  d.trailingNewline = newCheckBox(box, "End files with a line break on save", false, 286, 116, 260)
  d.sticky = newCheckBox(box, "Sticky scroll (pin block headers)", false, 286, 146, 260)

  # --------------------------------------------------------- Syntax Colors
  let sc = pageScroll(newTabSheet(pc, "Syntax Colors"), OptionsPageColors)
  l.schemeLbl = newLabel(sc, "Color scheme:", 16, 18, 110)
  d.scheme = newComboBox(sc, csDropDownList, 130, 14, 260)
  l.schemeLbl.focusControl = d.scheme
  for s in builtinSchemes():
    d.schemeIds.add s.id
    d.scheme.items.add s.name
  d.tokens = newListBox(sc, 16, 50, 180, 140)
  for k in EditableTokenKinds: d.tokens.items.add tokenDisplayName(k)
  d.tokens.itemIndex = 0
  l.colorLbl = newLabel(sc, "Color:", 212, 54, 60)
  d.tokenColor = newEdit(sc, "", 272, 50, 110)
  l.colorLbl.focusControl = d.tokenColor
  d.swatch = newPanel(sc, "", 390, 50, 28, 24)
  d.tokenBold = newCheckBox(sc, "Bold", false, 212, 86, 90)
  d.tokenItalic = newCheckBox(sc, "Italic", false, 308, 86, 90)
  d.resetToken = newButton(sc, "Reset &Token", 212, 120, 120, 30)
  let note = newLabel(sc, "Reset Token restores the selected token’s color and style from the current scheme.",
                      212, 160, 360)
  note.wordWrap = true
  note.muted = true
  l.colorNote = note
  d.preview = newCodeEdit(sc, OptionsPreviewCode, 16, 200, 550, 158)
  d.preview.highlighter = newNimHighlighter()
  d.preview.readOnly = true

  # ------------------------------------------------- Code Insight & LSP
  let ci = pageScroll(newTabSheet(pc, "Code Insight && LSP"), OptionsPageLsp)
  d.autoComplete = newCheckBox(ci, "Open the completion list automatically while typing",
                               false, 16, 16, 540)
  l.acDelayLbl = newLabel(ci, "Delay (ms, 0 - 2000):", 36, 54, 200)
  d.acDelay = spin(ci, o.autoCompleteDelayMs, MinAutoCompleteDelayMs, MaxAutoCompleteDelayMs, 250, 50)
  l.acDelayLbl.focusControl = d.acDelay.edit
  l.acMinCharsLbl = newLabel(ci, "Characters typed first (1 - 8):", 36, 92, 200)
  d.acMinChars = spin(ci, o.autoCompleteMinChars, MinAutoCompleteMinChars, MaxAutoCompleteMinChars, 250, 88)
  l.acMinCharsLbl.focusControl = d.acMinChars.edit
  let lsp = newGroupBox(ci, "Language server", 16, 134, 560, 176)
  l.lspBox = lsp
  d.lspEnabled = newCheckBox(lsp, "Use nimlangserver (diagnostics, hover, Go to Definition)",
                             false, 12, 26, 530)
  l.lspPathLbl = newLabel(lsp, "Path:", 12, 64, 100)
  d.lspPath = newEdit(lsp, "", 120, 60, 420)
  l.lspPathLbl.focusControl = d.lspPath
  let lspNote = newLabel(lsp, "Empty: nimlangserver is looked for in PATH and ~/.nimble/bin.",
                         120, 90, 420)
  lspNote.wordWrap = true
  lspNote.muted = true
  l.lspNote = lspNote
  l.lspTimeoutLbl = newLabel(lsp, "Timeout (ms):", 12, 122, 100)
  d.lspTimeout = spin(lsp, o.lspTimeoutMs, MinLspTimeoutMs, MaxLspTimeoutMs, 120, 118, 110)
  l.lspTimeoutLbl.focusControl = d.lspTimeout.edit

  # ------------------------------------------------- Toolchain & Lint
  let tc = pageScroll(newTabSheet(pc, "Toolchain && Lint"), OptionsPageToolchain)
  l.nimLbl = newLabel(tc, "Nim compiler:", 16, 20, 120)
  d.nimPath = newEdit(tc, "", 140, 16, 430)
  l.nimLbl.focusControl = d.nimPath
  let nimNote = newLabel(tc, "\"nim\" runs the compiler found in PATH.", 140, 46, 430)
  nimNote.wordWrap = true
  nimNote.muted = true
  l.nimNote = nimNote
  d.styleCheck = newCheckBox(tc, "Style check (--styleCheck:hint)", false, 16, 82, 540)
  d.checkOnSave = newCheckBox(tc, "Syntax check on save (when LSP off)", false, 16, 114, 540)
  l.fmtLbl = newLabel(tc, "Formatter:", 16, 158, 120)
  d.formatter = newComboBox(tc, csDropDownList, 140, 154, 180)
  l.fmtLbl.focusControl = d.formatter
  for n in ["nimpretty", "nph", "None"]: d.formatter.items.add n
  d.formatOnSave = newCheckBox(tc, "Format unit on save", false, 16, 192, 540)
  let fmtNote = newLabel(tc, "Edit > Format Unit formats the current unit at any time.",
                         16, 224, 540)
  fmtNote.wordWrap = true
  fmtNote.muted = true
  l.fmtNote = fmtNote
  d.notices = newCheckBox(tc, "Pop-up when a build ends, a file is not saved or the language server fails",
                          false, 16, 260, 540)

  # ------------------------------------------------------------ Privacy
  let pv = pageScroll(newTabSheet(pc, "Privacy"), OptionsPagePrivacy)
  d.recordTerminal = newCheckBox(pv, "Save Terminal commands separately for each project",
                                 false, 16, 16, 540)
  d.recordClipboard = newCheckBox(pv, "Remember clipboard texts (kept in memory only)",
                                  false, 16, 48, 540)
  l.clipLimitLbl = newLabel(pv, "Largest clipboard text kept (KiB):", 36, 86, 250)
  d.clipLimit = spin(pv, max(o.clipboardMaxBytes div 1024, 1), MinClipboardMaxBytes div 1024,
                     MaxClipboardMaxBytes div 1024, 300, 82, 110)
  l.clipLimitLbl.focusControl = d.clipLimit.edit
  let pvNote = newLabel(pv, "Hiding a list does not stop recording. Clear the checkbox to stop saving new entries. Texts larger than the limit are skipped.",
                        16, 124, 540)
  pvNote.wordWrap = true
  pvNote.muted = true
  l.pvNote = pvNote

  # ------------------------------------------------- Recovery & History
  let rh = pageScroll(newTabSheet(pc, "Recovery && History"), OptionsPageRecovery)
  d.recovery = newCheckBox(rh, "Keep recovery copies of unsaved changes (every few seconds while editing)",
                           false, 16, 16, 540)
  d.history = newCheckBox(rh, "Keep a local history of saved versions", false, 16, 48, 540)
  l.histVerLbl = newLabel(rh, "Versions kept per file:", 36, 86, 250)
  d.historyVersions = spin(rh, o.historyMaxVersions, MinHistoryMaxVersions, MaxHistoryMaxVersions, 300, 82, 110)
  l.histVerLbl.focusControl = d.historyVersions.edit
  l.histDaysLbl = newLabel(rh, "Delete versions older than (days):", 36, 120, 250)
  d.historyDays = spin(rh, o.historyMaxDays, MinHistoryMaxDays, MaxHistoryMaxDays, 300, 116, 110)
  l.histDaysLbl.focusControl = d.historyDays.edit
  l.histMBLbl = newLabel(rh, "Largest history per project (MB):", 36, 154, 250)
  d.historyMB = spin(rh, o.historyMaxMB, MinHistoryMaxMB, MaxHistoryMaxMB, 300, 150, 110)
  l.histMBLbl.focusControl = d.historyMB.edit
  d.onClearHistory = onClearHistory
  d.clearHistory = newButton(rh, "C&lear History for This Project", 16, 196, 240, 30)
  d.clearHistory.enabled = onClearHistory != nil
  d.clearHistoryNote = newLabel(rh, if onClearHistory != nil: "" else: "Open a project to clear its history.",
                                266, 202, 300)
  d.clearHistoryNote.wordWrap = true
  d.clearHistoryNote.muted = true
  let rhNote = newLabel(rh, "Both are kept outside the project, in the settings folder. The oldest versions go first.",
                        16, 244, 540)
  rhNote.wordWrap = true
  rhNote.muted = true
  l.rhNote = rhNote

  when not defined(nimradNoAi):
    # -------------------------------------------------------------- AI
    let ai = newPanel(newTabSheet(pc, "AI"))
    ai.align = alClient
    ai.borderStyle = pbNone
    ai.padding = spacing(16, 16, 16, 0)
    d.aiEnabled = newCheckBox(ai, "Enable AI integration", height = 28)
    d.aiEnabled.align = alTop
    d.aiEnabled.hint = "Adds View > AI Chat. Nothing is contacted or sent until you approve it."
    d.aiNote = newLabel(ai, "", width = 540, height = 44)
    d.aiNote.align = alTop
    d.aiNote.wordWrap = true
    d.aiNote.muted = true
    d.aiHost = newPanel(ai)
    d.aiHost.align = alClient
    d.aiHost.borderStyle = pbNone
    if aiSettings != nil: aiSettings.parent = d.aiHost
    proc showAi() =
      d.aiHost.visible = aiSettings != nil and d.aiEnabled.checked
      d.aiNote.caption = if not d.aiEnabled.checked: "Off. Nothing about AI is shown, contacted or sent."
        elif aiSettings == nil: "Choose OK, then connect an AI in View > AI Chat. Its settings will be on this page."
        else: "Connections and keys apply at once. Limits apply when you choose OK."
    d.aiEnabled.onChange = proc(s: Control) =
      showAi()
      d.syncOptionsLayout()
    showAi()

  # ----------------------------------------------------------- buttons
  d.resetDefaults = newButton(f, "Reset &Defaults", 12, 476, 130, 32)
  let okBtn = newButton(f, "OK", 616, 476, 90, 32)
  okBtn.modalResult = mrOk
  okBtn.isDefault = true
  l.okBtn = okBtn
  let cancelBtn = newButton(f, "Cancel", 718, 476, 90, 32)
  cancelBtn.modalResult = mrCancel
  cancelBtn.isCancel = true
  l.cancelBtn = cancelBtn

  # ------------------------------------------------------------ events
  d.scheme.onChange = proc(s: Control) =
    if not d.loading: d.refreshPreview()
  d.tokens.onChange = proc(s: Control) =
    if not d.loading: d.showToken()
  d.tokenColor.onChange = proc(s: Control) =
    if d.loading: return
    var c: Color
    let t = d.tokenColor.text.strip
    if t.len in [4, 7] and parseHexColor(t, c):     # #rgb or #rrggbb, once complete
      d.setOverride(proc(o: var TokenOverride) = o.color = formatHexColor(c),
                    syncColorField = false)
  d.tokenBold.onChange = proc(s: Control) =
    if d.loading: return
    let v = d.tokenBold.checked
    d.setOverride(proc(o: var TokenOverride) =
      o.hasBold = true
      o.bold = v)
  d.tokenItalic.onChange = proc(s: Control) =
    if d.loading: return
    let v = d.tokenItalic.checked
    d.setOverride(proc(o: var TokenOverride) =
      o.hasItalic = true
      o.italic = v)
  d.resetToken.onClick = proc(s: Control) =
    d.overrides.del tokenKey(d.selectedToken)
    d.refreshPreview()
  d.resetDefaults.onClick = proc(s: Control) = d.load(defaultEditorOptions())
  d.clearHistory.onClick = proc(s: Control) =
    if d.onClearHistory == nil: return
    if messageDlg("Delete every saved version of this project's files?", mtWarning,
                  {mbYes, mbCancel}, mbCancel, "Clear Local History") != mrYes: return
    d.clearHistoryNote.caption = d.onClearHistory()
    d.syncOptionsLayout()

  cats.onKeyDown = proc(s: Control, key: var Key, shift: ShiftState) =
    if key == keyUp or key == keyDown or key == keyHome or key == keyEnd or
       key == keyPageUp or key == keyPageDown:
      d.browsingCategories = true
    elif key == keyEnter or key == keySpace:
      d.browsingCategories = false
      d.focusCurrentPage()
      key = Key(0)
  cats.onMouseDown = proc(s: Control, button: MouseButton, shift: ShiftState,
                          x, y: float32) =
    d.browsingCategories = false
  cats.onExit = proc(s: Control) =
    d.browsingCategories = false
  cats.onClick = proc(s: Control) =
    d.browsingCategories = false
    d.focusCurrentPage()
  cats.onChange = proc(s: Control) =
    if d.syncingPage: return
    let idx = cats.itemIndex
    if idx in 0 ..< pc.pageCount:
      pc.activePageIndex = idx
  pc.onChange = proc(s: Control) =
    let idx = pc.activePageIndex
    if not d.syncingPage and idx in 0 ..< cats.items.count:
      d.syncingPage = true
      cats.itemIndex = idx
      d.syncingPage = false
    if not d.browsingCategories:
      d.focusCurrentPage()

  f.onKeyDown = proc(s: Control, key: var Key, shift: ShiftState) =
    if (key == keyTab or key == keyPageDown or key == keyPageUp) and
       ssCtrl in shift and ssAlt notin shift:
      let delta = if key == keyPageUp or ssShift in shift: -1 else: 1
      let n = pc.pageCount
      if n > 0:
        d.browsingCategories = false
        pc.activePageIndex = (pc.activePageIndex + delta + n) mod n
        key = Key(0)
  f.onShow = proc(s: Control) =
    d.syncOptionsLayout()
    d.focusCurrentPage()
  f.onResize = proc(s: Control) =
    d.syncOptionsLayout()

  d.load(o)
  d.syncOptionsLayout()
  d

proc askEditorOptionsDefault*(o: var EditorOptions, initialPage = 0,
                              onClearHistory: proc(): string = nil,
                              aiSettings: Control = nil): bool =
  ## Tools > Options: Editor, Syntax Colors, Code Insight & LSP, Toolchain &
  ## Lint, Privacy, Recovery & History, AI. `onClearHistory` is what the Clear
  ## History button does (nil without a project).
  let d = newOptionsDialog(o, onClearHistory, aiSettings)
  if initialPage in 0 ..< d.pages.pageCount:
    d.pages.activePageIndex = initialPage
  d.focusCurrentPage()
  withModal(d.form):
    if dlgResult == mrOk:
      o = d.collect()
      result = true

proc askProjectSearch(o: var FindOptions, replacement: var string, replacing: bool): bool =
  let extra = if replacing: 42'f32 else: 0'f32
  let d = newForm(nil, 460, 290 + extra)
  d.caption = if replacing: "Replace in Files" else: "Find in Files"
  d.borderStyle = bsSingle
  d.position = poScreenCenter
  let textLbl = newLabel(d, "Text to find:", 20, 24, 100)
  let text = newEdit(d, o.text, 130, 20, 310)
  textLbl.focusControl = text
  var repl: Edit
  if replacing:
    let replLbl = newLabel(d, "Replace with:", 20, 66, 108)
    repl = newEdit(d, replacement, 130, 62, 310)
    replLbl.focusControl = repl
  let cs = newCheckBox(d, "Case sensitive", o.caseSensitive, 20, 62 + extra, 200)
  let ww = newCheckBox(d, "Whole words only", o.wholeWord, 20, 92 + extra, 200)
  let rx = newCheckBox(d, "Regular expression", o.regex, 20, 122 + extra, 200)
  let scope = radioColumn(d, "Where", ["All units of the project", "The project folder"],
                          236, 56 + extra, 204, ord o.scope)
  if replacing:
    newLabel(d, "Review each change before applying. Leave replacement", 20, 205, 425)
    newLabel(d, "empty to delete. In regex mode, use $1 for a capture.", 20, 227, 425)
  let ok = addOkCancel(d, 264, 232 + extra)
  ok.enabled = text.text.len > 0             # there is nothing to look for
  text.onChange = proc(s: Control) = ok.enabled = text.text.len > 0
  d.onShow = proc(s: Control) = d.activeControl = text
  withModal(d):
    if dlgResult == mrOk:
      o.text = text.text
      if replacing: replacement = repl.text
      o.caseSensitive = cs.checked
      o.wholeWord = ww.checked
      o.regex = rx.checked
      o.scope = if scope[1].checked: fsFolder else: fsUnits
      result = o.text.len > 0

proc askFindInFilesDefault*(o: var FindOptions): bool =
  var unused: string
  askProjectSearch(o, unused, false)

proc askReplaceInFilesDefault*(o: var FindOptions, replacement: var string): bool =
  askProjectSearch(o, replacement, true)

type
  QuickOpenBufferLookup* = proc(path: string): tuple[found: bool, text: string, unsaved: bool]
    ## Resolves an open editor's current in-memory text (saved or unsaved)
    ## without touching disk.

  QuickPreviewOptions* = object
    projectDir*: string
    hostWidth*, hostHeight*: float32
    delayMs*: int                     ## debounce delay before disk IO (`<= 0` = default)
    maxBytes*: int                    ## max file size to preview (`<= 0` = default)
    openBuffer*: QuickOpenBufferLookup
    hasFont*: bool
    monoFont*: FontSpec
    tabWidth*: int
    colorScheme*: string
    tokenOverrides*: Table[string, TokenOverride]

proc postQuickPreviewReply(r: sink QuickPreviewReply) {.nimcall, gcsafe.} =
  runOnUi(r, deliverQuickPreview)

setQuickPreviewPoster(postQuickPreviewReply)

func previewCacheKey(req: QuickPreviewRequest): string =
  req.path & "|" & $req.targetLine & "|" & $req.targetCol & "|" & req.symbolName

proc askQuickOpenWithPreview*(initialQuery: string,
                              search: proc(q: string): seq[QuickOpenItem],
                              preview: QuickPreviewOptions): tuple[ok: bool, item: QuickOpenItem] =
  ## Quick Open (`Ctrl+P`), File Symbols (`Shift+Ctrl+O`), Recent Files (`Ctrl+E`),
  ## and Command Palette (`Shift+Ctrl+P`) with a read-only excerpt preview pane
  ## for files and symbols. Commands (`>`) and narrow layouts stay compact.
  proc captionFor(q: string): string =
    let s = q.strip
    if s.startsWith(">"): "Command Palette"
    elif s.startsWith("#"): "Go to Symbol in File"
    else: "Quick Open"

  var effHostW = preview.hostWidth
  var effHostH = preview.hostHeight
  if effHostW <= 0 or effHostH <= 0:
    let scr = primaryScreenArea()
    if scr.ok and scr.w >= int(QuickOpenMinW) and scr.h >= int(QuickOpenMinH):
      if effHostW <= 0: effHostW = float32(scr.w)
      if effHostH <= 0: effHostH = float32(scr.h)

  let initSz = quickOpenInitialSize(initialQuery, effHostW, effHostH)
  let d = newForm(nil, initSz.w, initSz.h)
  d.caption = captionFor(initialQuery)
  d.borderStyle = bsSizeable
  d.position = poScreenCenter
  d.constraints = constraints(minWidth = QuickOpenMinW, minHeight = QuickOpenMinH)
  d.keyPreview = true

  let topBar = newPanel(d)
  topBar.align = alTop
  topBar.height = 48
  topBar.borderStyle = pbNone
  topBar.padding = spacing(12, 10, 12, 6)

  let filter = newEdit(topBar, initialQuery)
  filter.align = alClient
  filter.placeholder = "Type a file name, file:line, @symbol, #file-symbol, or >command..."
  filter.autoSelect = false
  filter.caretPos = initialQuery.len

  let body = newPanel(d)
  body.align = alClient
  body.borderStyle = pbNone
  body.padding = spacing(12, 0, 12, 12)

  let lb = newListBox(body)
  let splitter = newSplitter(body, alLeft)
  splitter.minSize = QuickOpenMinListW
  splitter.useKeyboard(d)
  let previewPane = newQuickPreviewPane(body)
  previewPane.align = alClient
  previewPane.applyAppearance(preview.monoFont, preview.hasFont, preview.tabWidth,
                              preview.colorScheme, preview.tokenOverrides)

  let initInnerW = max(initSz.w - 24'f32, QuickOpenMinListW)
  var savedListW = clamp(round(initInnerW * QuickOpenListRatio),
                         QuickOpenMinListW,
                         max(QuickOpenMinListW, initInnerW - QuickOpenMinPreviewW - splitter.width))
  splitter.onMoved = proc(s: Control) =
    if lb.align == alLeft and lb.width >= QuickOpenMinListW:
      savedListW = lb.width

  var items: seq[QuickOpenItem]
  var closed = false
  var shown = false
  var refiltering = false
  var previewShown = false
  var activeKey = ""
  var loadedKey = ""
  var cacheOrder: seq[string]
  var cacheMap: Table[string, QuickPreviewExcerpt]

  let delayMs = if preview.delayMs > 0: preview.delayMs else: DefaultPreviewDelayMs
  let maxBytes = if preview.maxBytes > 0: preview.maxBytes else: DefaultPreviewMaxFileBytes
  let pendingTimer = newTimer(d, delayMs)

  proc stopPreviewWork() =
    pendingTimer.enabled = false
    cancelQuickPreview()

  proc cacheGet(key: string, ex: var QuickPreviewExcerpt): bool =
    if key in cacheMap:
      ex = cacheMap[key]
      return true
    false

  proc cachePut(key: string, ex: QuickPreviewExcerpt) =
    if key notin cacheMap:
      if cacheOrder.len >= DefaultPreviewCacheEntries:
        let oldest = cacheOrder[0]
        cacheOrder.delete(0)
        cacheMap.del(oldest)
      cacheOrder.add key
    cacheMap[key] = ex

  proc runSelectedPreview() =
    if closed or not previewShown: return
    let idx = lb.itemIndex
    if idx notin 0 ..< items.len:
      activeKey = ""
      loadedKey = ""
      cancelQuickPreview()
      previewPane.setExcerpt(QuickPreviewExcerpt(
        status: psEmpty,
        message: if items.len == 0: "No matching items" else: "Select a file or symbol to preview"
      ))
      return
    let item = items[idx]
    let (ok, req) = previewRequestForItem(item, preview.projectDir, maxBytes = maxBytes)
    if not ok:
      activeKey = ""
      loadedKey = ""
      cancelQuickPreview()
      previewPane.setExcerpt(QuickPreviewExcerpt(
        status: psEmpty,
        message: "Preview unavailable for commands"
      ))
      return
    let key = previewCacheKey(req)
    if key == loadedKey:
      return

    # Open editor buffer (including unsaved edits): zero disk IO.
    if preview.openBuffer != nil:
      let buf = preview.openBuffer(req.path)
      if buf.found:
        cancelQuickPreview()
        let ex =
          if buf.text.len > maxBytes:
            statusExcerpt(psTooLarge, req,
              "Large file (" & formatByteSize(int64(buf.text.len)) & ") — preview skipped",
              fileSize = int64(buf.text.len))
          else:
            extractPreviewExcerpt(buf.text, req,
                                  fromOpenBuffer = true,
                                  fromUnsaved = buf.unsaved)
        activeKey = key
        loadedKey = key
        previewPane.setExcerpt(ex)
        return

    # Per-dialog bounded disk cache: zero repeated disk IO.
    var cached: QuickPreviewExcerpt
    if cacheGet(key, cached):
      cancelQuickPreview()
      activeKey = key
      loadedKey = key
      previewPane.setExcerpt(cached)
      return

    # Bounded asynchronous disk read with stale-result and close guards.
    activeKey = key
    loadedKey = ""
    previewPane.setExcerpt(statusExcerpt(psLoading, req, "Loading preview..."))
    let expectKey = key
    discard requestQuickPreview(req, proc(ex: QuickPreviewExcerpt) =
      if closed or not previewShown or activeKey != expectKey:
        return
      if ex.status in {psReady, psBinary, psTooLarge, psEmpty}:
        cachePut(expectKey, ex)
      loadedKey = expectKey
      previewPane.setExcerpt(ex))

  proc schedulePreview() =
    if closed or not previewShown:
      stopPreviewWork()
      return
    let idx = lb.itemIndex
    if idx notin 0 ..< items.len:
      stopPreviewWork()
      activeKey = ""
      loadedKey = ""
      previewPane.setExcerpt(QuickPreviewExcerpt(
        status: psEmpty,
        message: if items.len == 0: "No matching items" else: "Select a file or symbol to preview"
      ))
      return
    let item = items[idx]
    let (ok, req) = previewRequestForItem(item, preview.projectDir, maxBytes = maxBytes)
    if not ok:
      stopPreviewWork()
      activeKey = ""
      loadedKey = ""
      previewPane.setExcerpt(QuickPreviewExcerpt(
        status: psEmpty,
        message: "Preview unavailable for commands"
      ))
      return
    let key = previewCacheKey(req)
    if key == loadedKey:
      cancelQuickPreview()
      activeKey = key
      pendingTimer.enabled = false
      return

    # Supersede any stale in-flight load immediately and delay disk IO until
    # selection settles (avoiding file IO on keystrokes and flicker on rapid moves).
    cancelQuickPreview()
    activeKey = key
    if loadedKey.len == 0:
      previewPane.setExcerpt(statusExcerpt(psLoading, req, "Loading preview..."))
    if shown:
      pendingTimer.enabled = false
      pendingTimer.enabled = true

  pendingTimer.onTimer = proc(sender: Timer) =
    pendingTimer.enabled = false
    runSelectedPreview()

  proc syncLayout(scheduleOnShow = true) =
    let want = shouldShowPreview(filter.text, d.width)
    if want:
      # not `body.width`: before the first layout that is not its real width yet
      let bodyW = max(d.width - 24'f32, QuickOpenMinListW)
      let maxListW = max(QuickOpenMinListW, bodyW - QuickOpenMinPreviewW - splitter.width)
      let targetW = clamp(if savedListW > 0: savedListW else: round(bodyW * QuickOpenListRatio),
                          QuickOpenMinListW, maxListW)
      if lb.align != alLeft: lb.align = alLeft
      if not previewShown or lb.width > maxListW or lb.width < QuickOpenMinListW:
        lb.width = targetW
      if not splitter.visible: splitter.visible = true
      if not previewPane.visible: previewPane.visible = true
      let becameVisible = not previewShown
      previewShown = true
      if becameVisible and scheduleOnShow:
        schedulePreview()
    else:
      if previewShown:
        if lb.align == alLeft and lb.width >= QuickOpenMinListW:
          savedListW = lb.width
        previewShown = false
      if previewPane.visible: previewPane.visible = false
      if splitter.visible: splitter.visible = false
      if lb.align != alClient: lb.align = alClient
      stopPreviewWork()

  proc refilter() =
    refiltering = true
    try:
      d.caption = captionFor(filter.text)
      items = if search != nil: search(filter.text) else: @[]
      var rows = newSeqOfCap[string](items.len)
      for it in items: rows.add formatQuickRow(it)
      lb.items = rows
      lb.itemIndex = if items.len > 0: 0 else: -1
    finally:
      refiltering = false
    syncLayout(scheduleOnShow = false)
    schedulePreview()

  proc accept() =
    if lb.itemIndex in 0 ..< items.len:
      d.modalResult = mrOk

  filter.onChange = proc(s: Control) = refilter()
  filter.onKeyDown = proc(s: Control, key: var Key, shift: ShiftState) =
    if shift != {}: return
    case key
    of keyDown:
      if items.len > 0:
        lb.itemIndex = min(lb.itemIndex + 1, items.high)
      key = Key(0)
    of keyUp:
      if items.len > 0:
        lb.itemIndex = max(lb.itemIndex - 1, 0)
      key = Key(0)
    of keyPageDown:
      if items.len > 0:
        let step = max(1, int(lb.viewport.h / max(lb.itemHeight, 1'f32)) - 1)
        lb.itemIndex = min(lb.itemIndex + step, items.high)
      key = Key(0)
    of keyPageUp:
      if items.len > 0:
        let step = max(1, int(lb.viewport.h / max(lb.itemHeight, 1'f32)) - 1)
        lb.itemIndex = max(lb.itemIndex - step, 0)
      key = Key(0)
    of keyEnter:
      accept()
      key = Key(0)
    of keyEscape:
      d.modalResult = mrCancel
      key = Key(0)
    else: discard

  lb.onChange = proc(s: Control) =
    if not refiltering:
      schedulePreview()
  lb.onDblClick = proc(s: Control) = accept()
  lb.onKeyDown = proc(s: Control, key: var Key, shift: ShiftState) =
    if shift != {}: return
    if key == keyEnter:
      accept()
      key = Key(0)
    elif key == keyEscape:
      d.modalResult = mrCancel
      key = Key(0)

  d.onKeyDown = proc(s: Control, key: var Key, shift: ShiftState) =
    if shift == {} and key == keyEscape and not splitter.focused:
      d.modalResult = mrCancel
      key = Key(0)
  d.onResize = proc(s: Control) =
    syncLayout(scheduleOnShow = shown)

  # Establish initial layout and items before showing the dialog.
  syncLayout(scheduleOnShow = false)
  refilter()
  d.onShow = proc(s: Control) =
    shown = true
    d.activeControl = filter
    filter.caretPos = filter.text.len
    syncLayout(scheduleOnShow = false)
    if previewShown and lb.itemIndex in 0 ..< items.len:
      pendingTimer.enabled = false
      pendingTimer.enabled = true

  try:
    withModal(d):
      if dlgResult == mrOk and lb.itemIndex in 0 ..< items.len:
        result = (true, items[lb.itemIndex])
  finally:
    closed = true
    pendingTimer.free()
    cancelQuickPreview()

proc askQuickOpenDefault*(initialQuery: string,
                          search: proc(q: string): seq[QuickOpenItem]): tuple[ok: bool, item: QuickOpenItem] =
  ## Quick Open (`Ctrl+P`), File Symbols (`Shift+Ctrl+O`), and Command Palette (`Shift+Ctrl+P`).
  askQuickOpenWithPreview(initialQuery, search, QuickPreviewOptions())

proc askRenameDefault*(oldName: string, newName: var string): bool =
  ## Rename Symbol (`F2`) modal dialog.
  let d = newForm(nil, 420, 148)
  d.caption = "Rename Symbol"
  d.borderStyle = bsSingle
  d.position = poScreenCenter
  let lbl = newLabel(d, "New name for '" & oldName & "':", 16, 16, 388)
  let edit = newEdit(d, newName, 16, 44, 388, 28)
  lbl.focusControl = edit
  addOkCancel(d, 228, 96)
  d.onShow = proc(s: Control) =
    d.activeControl = edit
    edit.selectAll()
  withModal(d):
    if dlgResult == mrOk:
      newName = edit.text.strip
      result = newName.len > 0

proc askColorDefault*(initial: Color, chosen: var Color): bool =
  ## Gutter swatches use RGB literals. Preserve the caller's output on cancel.
  var color = initial
  if pickColor(color, title = "Pick Color", showAlpha = false):
    chosen = color
    return true

proc showKeybindsDialog*(owner: Form) =
  ## Searchable reference dialog of all NimRAD keyboard shortcuts (`Help > Keyboard Shortcuts...`).
  let d = newForm(owner, 680, 540)
  d.caption = "Keyboard Shortcuts"
  d.borderStyle = bsSizeable
  d.position = poScreenCenter
  d.constraints = constraints(minWidth = 480, minHeight = 340)

  let topBar = newPanel(d)
  topBar.align = alTop
  topBar.height = 44
  topBar.borderStyle = pbNone
  topBar.padding = spacing(12, 8, 12, 6)

  let filterEdit = newEdit(topBar, "")
  filterEdit.align = alClient
  filterEdit.placeholder = "Filter shortcuts by command, category, or key..."

  let botBar = newPanel(d)
  botBar.align = alBottom
  botBar.height = 44
  botBar.borderStyle = pbNone
  botBar.padding = spacing(12, 6, 12, 8)

  let closeBtn = newButton(botBar, "Close", 0, 0, 84, 30)
  closeBtn.align = alRight
  closeBtn.modalResult = mrCancel
  closeBtn.isCancel = true

  let hintLbl = newLabel(botBar, "", 0, 0, 400)
  hintLbl.align = alClient
  hintLbl.muted = true

  let lv = newListView(d)
  lv.align = alClient
  lv.viewStyle = vsReport
  lv.rowSelect = true
  lv.readOnly = true
  discard lv.columns.add("Category", 130)
  discard lv.columns.add("Command", 260)
  discard lv.columns.add("Shortcut", 190)

  let ide = if owner of IdeForm: IdeForm(owner) else: nil
  let acts = if ide != nil: ide.acts else: nil
  var all = shortcutEntries(acts)
  var shown: seq[ShortcutEntry]

  proc refill(q: string) =
    let needle = q.strip.toLowerAscii
    shown.setLen 0
    lv.beginUpdate()
    lv.items.clear()
    for e in all:
      if needle.len == 0 or
         needle in e.category.toLowerAscii or
         needle in e.command.toLowerAscii or
         needle in e.key.toLowerAscii or
         needle in e.hint.toLowerAscii:
        shown.add e
        let it = lv.items.add(e.category)
        it.subItems.add e.command
        it.subItems.add e.key
    lv.endUpdate()
    if shown.len > 0:
      lv.itemIndex = 0
      hintLbl.caption = shown[0].hint
    else:
      hintLbl.caption = "No matching shortcuts"

  lv.onSelectItem = proc(s: Control, item: ListItem, selected: bool) =
    if selected and lv.itemIndex >= 0 and lv.itemIndex < shown.len:
      hintLbl.caption = shown[lv.itemIndex].hint

  filterEdit.onChange = proc(s: Control) =
    refill(filterEdit.text)

  if acts != nil and ide.settingsFile.len > 0:
    let path = keybindingsPath(ide.settingsFile)
    let controls = newPanel(d)
    controls.align = alBottom
    controls.height = 40
    controls.borderStyle = pbNone
    let edit = newButton(controls, "Edit JSON", 12, 4, 108, 30)
    let reload = newButton(controls, "Reload", 126, 4, 94, 30)
    let reset = newButton(controls, "Reset", 226, 4, 94, 30)
    let save = newButton(controls, "Save", 326, 4, 94, 30)
    let draft = newMemo(d)
    draft.align = alBottom
    draft.height = 116
    draft.visible = false
    draft.hint = path
    save.enabled = false
    reset.enabled = false
    var original = ""
    var existed = false
    proc finishEdit() =
      draft.visible = false
      save.enabled = false
      reset.enabled = false
      edit.enabled = true
      reload.enabled = true
      all = shortcutEntries(acts)
      refill(filterEdit.text)
      d.activeControl = filterEdit
    edit.onClick = proc(sender: Control) =
      try:
        existed = fileExists(path)
        original = if existed: readFile(path) else: "{}"
        draft.text = original
        draft.visible = true
        edit.enabled = false
        reload.enabled = false
        reset.enabled = true
        save.enabled = true
        d.activeControl = draft
      except CatchableError as err:
        ide.showError(err.msg)
    reset.onClick = proc(sender: Control) =
      if messageDlg("Replace the draft with default shortcuts? Save to apply.",
                    mtWarning, {mbYes, mbCancel}, mbCancel, "Reset shortcuts") == mrYes:
        draft.text = "{}"
    save.onClick = proc(sender: Control) =
      try:
        acts.saveKeybindings(path, draft.text, original, existed)
        finishEdit()
      except CatchableError as err:
        ide.showError(err.msg)
    reload.onClick = proc(sender: Control) =
      let problem = acts.reloadKeybindings(path)
      if problem.len > 0: ide.showError(problem)
      else: finishEdit()
    closeBtn.modalResult = mrNone
    closeBtn.onClick = proc(sender: Control) = d.close()
    d.onCloseQuery = proc(sender: Form, canClose: var bool) =
      if draft.visible and draft.text != original:
        canClose = messageDlg("Discard unsaved shortcut changes?", mtWarning,
          {mbYes, mbCancel}, mbCancel, "Keyboard Shortcuts") == mrYes

  refill("")
  d.onShow = proc(s: Control) =
    d.activeControl = filterEdit
  withModal(d):
    discard

proc healthStatusIcon(s: HealthStatus): int =
  case s
  of hsOk: icSuccess
  of hsWarning: icWarning
  of hsMissing: icError

type
  HealthGather* = proc(input: HealthInput,
                       cancel: ptr Atomic[bool]): HealthReport {.nimcall, gcsafe.}
    ## What the worker runs; tests replace `gatherHealth`.

  HealthJobArgs = object
    gen: int
    input: HealthInput
    gather: HealthGather
    cancel, done: ptr Atomic[bool]   ## owned by the `HealthJob`

  HealthJob = ref object
    ## One worker. The UI thread keeps it until the worker has set `done`, so
    ## it never waits for a running one.
    thread: Thread[HealthJobArgs]
    cancel, done: Atomic[bool]

  HealthJobMsg = object
    gen: int
    report: HealthReport

var
  healthJobs: seq[HealthJob]   ## UI thread only
  healthGen: int
  healthDeliverCb: proc(r: HealthReport)

proc reapHealthJobs() =
  ## Joins the workers that have finished (which does not block).
  for i in countdown(healthJobs.high, 0):
    if healthJobs[i].done.load:
      joinThread healthJobs[i].thread
      healthJobs.delete(i)

proc waitHealthJobs*(timeoutMs: int): bool =
  ## Waits up to `timeoutMs` for abandoned health workers (for shutdown and
  ## tests); false when one is still running.
  let deadline = getMonoTime() + initDuration(milliseconds = timeoutMs)
  while true:
    reapHealthJobs()
    if healthJobs.len == 0: return true
    if getMonoTime() >= deadline: return false
    sleep 5

proc shutdownHealthCheck*() =
  ## Cancels the health workers and gives them a moment to stop their probes.
  for job in healthJobs: job.cancel.store true
  discard waitHealthJobs(2_000)

proc deliverHealthMsg(m: HealthJobMsg) =
  reapHealthJobs()
  if m.gen != healthGen: return
  let cb = healthDeliverCb
  if cb != nil: cb(m.report)

proc healthWorker(a: HealthJobArgs) {.thread.} =
  var r: HealthReport
  try:
    {.cast(gcsafe).}:
      r = a.gather(a.input, a.cancel)
  except CatchableError as e:
    r = pendingHealthReport(a.input)
    failPendingRows(r, "The check failed: " & e.msg)
  runOnUi(HealthJobMsg(gen: a.gen, report: r), deliverHealthMsg)
  a.done[].store true            # last: the UI thread may free the job now

proc runHealthCheckDialog(owner: Form, initial: HealthReport, icons: ImageList,
                          asyncInput: ptr HealthInput, gather: HealthGather,
                          onCopy: proc(text: string),
                          onSave: proc(text: string): string): SettingsTarget =
  let d = newForm(owner, 740, 440)
  d.caption = "Project Health Check"
  d.borderStyle = bsSizeable
  d.position = poScreenCenter
  d.constraints = constraints(minWidth = 560, minHeight = 320)

  var current = initial

  let topBar = newPanel(d)
  topBar.align = alTop
  topBar.height = 38
  topBar.borderStyle = pbNone
  topBar.padding = spacing(12, 8, 12, 6)

  let summaryLbl = newLabel(topBar, "", 0, 0, 680)
  summaryLbl.align = alClient

  let botBar = newPanel(d)
  botBar.align = alBottom
  botBar.height = 76
  botBar.borderStyle = pbNone
  botBar.padding = spacing(12, 6, 12, 10)

  let detailLbl = newLabel(botBar, "", 0, 0, 700)
  detailLbl.align = alTop
  detailLbl.height = 24
  detailLbl.muted = true

  let btnBar = newPanel(botBar)
  btnBar.align = alClient
  btnBar.borderStyle = pbNone

  let settingsBtn = newButton(btnBar, "Open &Settings...", 0, 4, 136, 30)
  let copyBtn = newButton(btnBar, "&Copy Report", 144, 4, 118, 30)
  let saveBtn = newButton(btnBar, "&Save Report...", 270, 4, 124, 30)
  let closeBtn = newButton(btnBar, "Close", 0, 4, 84, 30)
  closeBtn.align = alRight
  closeBtn.modalResult = mrCancel
  closeBtn.isCancel = true

  let lv = newListView(d)
  lv.align = alClient
  lv.viewStyle = vsReport
  lv.rowSelect = true
  lv.readOnly = true
  if icons != nil:
    lv.smallImages = icons
  discard lv.columns.add("Item", 145)
  discard lv.columns.add("Status", 80)
  discard lv.columns.add("Version / Value", 215)
  discard lv.columns.add("Detail", 270)

  proc canOpenTarget(t: SettingsTarget): bool =
    t != hstNone

  proc updateSelection() =
    let idx = lv.itemIndex
    if idx >= 0 and idx < current.rows.len:
      let r = current.rows[idx]
      detailLbl.caption = if r.detail.len > 0: r.name & ": " & r.detail else: r.name & ": " & r.value
      settingsBtn.enabled = not current.checking and canOpenTarget(r.settingsHint)
    else:
      detailLbl.caption = ""
      settingsBtn.enabled = false

  proc populate(report: HealthReport) =
    current = report
    let summary = healthSummary(current)
    summaryLbl.caption = summary.text
    var sf = summaryLbl.font
    if current.checking:
      sf.color = currentTheme().textMuted
    elif summary.missingCount > 0:
      sf.color = rgb(0xdc, 0x26, 0x26)
    elif current.incomplete or summary.warnCount > 0:
      sf.color = rgb(0xd9, 0x77, 0x06)
    else:
      sf.color = rgb(0x16, 0xa3, 0x4a)
    summaryLbl.font = sf

    let prevIdx = lv.itemIndex
    lv.beginUpdate()
    lv.items.clear()
    for r in current.rows:
      let it = lv.items.add(r.name)
      it.imageIndex = if current.checking and r.value == "Checking...": icInfo
                      else: healthStatusIcon(r.status)
      it.subItems.add(if current.checking and r.value == "Checking...": "..." else: statusLabel(r.status))
      it.subItems.add r.value
      it.subItems.add r.detail
    lv.endUpdate()
    if current.rows.len > 0:
      lv.itemIndex = clamp(if prevIdx >= 0: prevIdx else: 0, 0, current.rows.high)
    let finished = not current.checking and not current.incomplete
    copyBtn.enabled = finished
    saveBtn.enabled = finished
    updateSelection()

  var requestedTarget = hstNone

  lv.onSelectItem = proc(s: Control, item: ListItem, selected: bool) =
    if selected: updateSelection()

  settingsBtn.onClick = proc(s: Control) =
    let idx = lv.itemIndex
    if not current.checking and idx >= 0 and idx < current.rows.len and
       canOpenTarget(current.rows[idx].settingsHint):
      requestedTarget = current.rows[idx].settingsHint
      d.modalResult = mrOk

  copyBtn.onClick = proc(s: Control) =
    let text = exportHealthReport(current)
    if onCopy != nil:
      onCopy(text)
      detailLbl.caption = "Copied redacted health report to clipboard."
    elif setClipboard(text):
      detailLbl.caption = "Copied redacted health report to clipboard."
    else:
      detailLbl.caption = "Could not copy report to clipboard."

  saveBtn.onClick = proc(s: Control) =
    let text = exportHealthReport(current)
    if onSave != nil:
      let msg = onSave(text)
      if msg.len > 0: detailLbl.caption = msg
      return
    let dlg = newSaveDialog(d)
    dlg.title = "Save Health Report"
    dlg.initialDir = if current.projectDir.len > 0: current.projectDir else: getHomeDir()
    dlg.filters = @[("Markdown", "md"), ("Text files", "txt"), ("All files", "*")]
    if dlg.executeModal() and dlg.fileName.len > 0:
      try:
        writeFileAtomic(dlg.fileName, text)
        detailLbl.caption = "Saved redacted report to " & extractFilename(dlg.fileName)
      except CatchableError as e:
        detailLbl.caption = "Could not save report: " & e.msg

  populate(initial)

  var job: HealthJob
  if asyncInput != nil:
    reapHealthJobs()
    inc healthGen
    let myGen = healthGen
    healthDeliverCb = proc(r: HealthReport) =
      if myGen == healthGen:
        populate(r)
    job = HealthJob()
    try:
      createThread(job.thread, healthWorker,
                   HealthJobArgs(gen: myGen, input: asyncInput[], gather: gather,
                                 cancel: addr job.cancel, done: addr job.done))
      healthJobs.add job
    except CatchableError as e:
      job = nil
      healthDeliverCb = nil
      var failed = current
      failPendingRows(failed, "Could not start the check: " & e.msg)
      populate(failed)

  d.onShow = proc(s: Control) =
    d.activeControl = lv
  try:
    withModal(d):
      if dlgResult == mrOk:
        result = requestedTarget
  finally:
    if asyncInput != nil:
      inc healthGen              # a late result is dropped
      healthDeliverCb = nil
      if job != nil:
        job.cancel.store true    # the worker finishes on its own
      reapHealthJobs()

proc showHealthCheckDialog*(owner: Form, report: HealthReport, icons: ImageList,
                            onCopy: proc(text: string) = nil,
                            onSave: proc(text: string): string = nil): SettingsTarget =
  ## Project Health Check modal dialog with a pre-gathered `report`.
  runHealthCheckDialog(owner, report, icons, nil, nil, onCopy, onSave)

proc showHealthCheckAsync*(owner: Form, input: HealthInput, icons: ImageList,
                           onCopy: proc(text: string) = nil,
                           onSave: proc(text: string): string = nil,
                           gather: HealthGather = gatherHealth): SettingsTarget =
  ## Project Health Check modal dialog (`Tools > Project Health Check...`):
  ## shows `"Checking..."` rows immediately and runs external probes off the UI
  ## thread, filling in results when done.
  var inp = input
  runHealthCheckDialog(owner, pendingHealthReport(inp), icons, addr inp, gather,
                       onCopy, onSave)

# ------------------------------------------------------- Build Profiles dialog

type
  BuildProfilesDialog* = ref object
    ## Manage Build Profiles modal dialog (`Project > Build Profiles...` /
    ## `Run > Build Profile > Manage Build Profiles...`). Built without showing
    ## (`newBuildProfilesDialog`) so headless tests can drive its controls directly.
    form*: Form
    project*: Project
    profiles*: seq[BuildProfile]
    activeProfileId*: string
    retiredIds*: seq[string]  ## IDs of deleted profiles (project's and this session's): never reused
    selectedIdx*: int
    approveOutside*: proc(profiles: seq[BuildProfile]): bool
      ## Offered when OK finds only folders outside the project wrong: asks the
      ## user and records the approval; true when the folders were approved.
    list*: ListBox
    addBtn*, dupBtn*, delBtn*, setActiveBtn*: Button
    idLabel*: Label
    nameEdit*, outputDirEdit*, nimcacheDirEdit*, compilerArgsEdit*, runArgsEdit*, workingDirEdit*: Edit
    modeCombo*: ComboBox
    favCheck*: CheckBox
    targetPreviewLabel*, errorLabel*: Label
    okBtn*, cancelBtn*: Button
    loading: bool

const BuildModeChoices = [bmDebug, bmRelease, bmCustom]

proc profileRowCaption(p: BuildProfile, activeId: string): string =
  result = (if p.favourite: "* " else: "") & p.name
  if p.id == activeId: result.add " (active)"

proc updatePreviewAndValidation*(d: BuildProfilesDialog) =
  let err = d.project.validateProjectProfiles(d.profiles)
  d.errorLabel.caption = err
  var ef = d.errorLabel.font
  ef.color = if err.len > 0: rgb(0xdc, 0x26, 0x26) else: currentTheme().textMuted
  d.errorLabel.font = ef
  if d.selectedIdx in 0 ..< d.profiles.len:
    let prof = sanitizeProfilePaths(d.profiles[d.selectedIdx])
    let exe = d.project.profileDisplayExe(prof)
    let cache = d.project.profileNimcachePath(prof)
    var relCache = cache
    try:
      let r = relativePath(cache, d.project.dir).replace('\\', '/')
      if r.len > 0 and not r.startsWith(".."): relCache = r
    except ValueError, OSError: discard
    d.targetPreviewLabel.caption = "Target: " & exe & "    Cache: " & relCache
  else:
    d.targetPreviewLabel.caption = ""

proc syncList*(d: BuildProfilesDialog) =
  let keep = clamp(d.selectedIdx, 0, max(d.profiles.high, 0))
  d.loading = true
  try:
    var rows = newSeqOfCap[string](d.profiles.len)
    for p in d.profiles:
      rows.add profileRowCaption(p, d.activeProfileId)
    d.list.items = rows
    if d.profiles.len > 0:
      d.list.itemIndex = keep
      d.selectedIdx = keep
    else:
      d.list.itemIndex = -1
      d.selectedIdx = -1
  finally:
    d.loading = false

proc loadSelected*(d: BuildProfilesDialog) =
  d.loading = true
  try:
    let has = d.selectedIdx in 0 ..< d.profiles.len
    d.dupBtn.enabled = has
    d.setActiveBtn.enabled = has and d.profiles[d.selectedIdx].id != d.activeProfileId
    d.delBtn.enabled = has and not d.profiles[d.selectedIdx].builtin
    d.nameEdit.enabled = has
    d.modeCombo.enabled = has
    d.favCheck.enabled = has
    d.outputDirEdit.enabled = has
    d.nimcacheDirEdit.enabled = has
    d.compilerArgsEdit.enabled = has
    d.runArgsEdit.enabled = has
    d.workingDirEdit.enabled = has
    if not has:
      d.idLabel.caption = ""
      d.nameEdit.text = ""
      d.modeCombo.itemIndex = 0
      d.favCheck.checked = false
      d.outputDirEdit.text = ""
      d.nimcacheDirEdit.text = ""
      d.compilerArgsEdit.text = ""
      d.runArgsEdit.text = ""
      d.workingDirEdit.text = ""
    else:
      let p = d.profiles[d.selectedIdx]
      d.idLabel.caption = "Stable ID: " & p.id & (if p.builtin: " (built-in)" else: "")
      d.nameEdit.text = p.name
      d.modeCombo.itemIndex = ord(p.buildMode)
      d.favCheck.checked = p.favourite
      d.outputDirEdit.text = p.outputDir
      d.nimcacheDirEdit.text = p.nimcacheDir
      d.compilerArgsEdit.text = p.compilerArgs.map(quoteArg).join(" ")
      d.runArgsEdit.text = p.runArgs.map(quoteArg).join(" ")
      d.workingDirEdit.text = p.workingDir
  finally:
    d.loading = false
  d.updatePreviewAndValidation()

proc saveSelectedFromControls*(d: BuildProfilesDialog) =
  if d.loading or d.selectedIdx notin 0 ..< d.profiles.len: return
  var p = d.profiles[d.selectedIdx]
  p.name = d.nameEdit.text.strip
  let mi = clamp(d.modeCombo.itemIndex, 0, BuildModeChoices.high)
  p.buildMode = BuildModeChoices[mi]
  p.favourite = d.favCheck.checked
  p.outputDir = d.outputDirEdit.text.strip.replace('\\', '/')
  p.nimcacheDir = d.nimcacheDirEdit.text.strip.replace('\\', '/')
  p.compilerArgs = splitArgs(d.compilerArgsEdit.text)
  p.runArgs = splitArgs(d.runArgsEdit.text)
  p.workingDir = d.workingDirEdit.text.strip.replace('\\', '/')
  d.profiles[d.selectedIdx] = p
  if d.selectedIdx < d.list.items.count:
    d.list.items[d.selectedIdx] = profileRowCaption(p, d.activeProfileId)
  d.setActiveBtn.enabled = p.id != d.activeProfileId
  d.updatePreviewAndValidation()

proc addProfile*(d: BuildProfilesDialog, baseName = "Custom") =
  d.saveSelectedFromControls()
  let name = nextProfileName(d.profiles, baseName)
  let id = nextProfileId(d.profiles, name, d.retiredIds)
  d.profiles.add BuildProfile(id: id, name: name, builtin: false, buildMode: bmCustom)
  d.selectedIdx = d.profiles.high
  d.syncList()
  d.loadSelected()

proc duplicateSelected*(d: BuildProfilesDialog) =
  d.saveSelectedFromControls()
  if d.selectedIdx notin 0 ..< d.profiles.len: return
  let copyProf = duplicateProfile(d.profiles, d.profiles[d.selectedIdx], d.retiredIds)
  d.profiles.add copyProf
  d.selectedIdx = d.profiles.high
  d.syncList()
  d.loadSelected()

proc deleteSelected*(d: BuildProfilesDialog): bool {.discardable.} =
  d.saveSelectedFromControls()
  if d.selectedIdx notin 0 ..< d.profiles.len: return false
  let target = d.profiles[d.selectedIdx]
  if target.builtin: return false
  d.profiles.delete(d.selectedIdx)
  if target.id notin d.retiredIds: d.retiredIds.add target.id
  if d.activeProfileId == target.id:
    d.activeProfileId = DefaultProfileId
  d.selectedIdx = min(d.selectedIdx, d.profiles.high)
  d.syncList()
  d.loadSelected()
  true

proc setSelectedActive*(d: BuildProfilesDialog) =
  d.saveSelectedFromControls()
  if d.selectedIdx notin 0 ..< d.profiles.len: return
  d.activeProfileId = d.profiles[d.selectedIdx].id
  d.syncList()
  d.loadSelected()

proc validate*(d: BuildProfilesDialog): string =
  d.saveSelectedFromControls()
  d.updatePreviewAndValidation()
  d.errorLabel.caption

proc collect*(d: BuildProfilesDialog): tuple[profiles: seq[BuildProfile], activeProfileId: string] =
  d.saveSelectedFromControls()
  var cleaned: seq[BuildProfile]
  for p in d.profiles: cleaned.add sanitizeProfilePaths(p)
  (cleaned, d.activeProfileId)

proc newBuildProfilesDialog*(project: Project, profiles: seq[BuildProfile],
                             activeProfileId: string): BuildProfilesDialog =
  ## Builds the Manage Build Profiles dialog (780 x 540).
  let d = BuildProfilesDialog(
    project: project,
    profiles: normalizeBuildProfiles(profiles),
    activeProfileId: if activeProfileId.len > 0: activeProfileId else: DefaultProfileId,
    retiredIds: project.retiredProfileIds,
    selectedIdx: 0
  )
  for i, p in d.profiles:
    if p.id == d.activeProfileId:
      d.selectedIdx = i
      break

  let f = newForm(nil, 780, 540)
  d.form = f
  f.caption = "Build Profiles"
  f.borderStyle = bsSingle
  f.position = poScreenCenter

  # Left column: profile list + actions
  d.list = newListBox(f, 16, 38, 236, 360)
  newLabel(f, "Profiles (* = favourite):", 16, 14, 230).focusControl = d.list
  d.addBtn = newButton(f, "&Add", 16, 408, 74, 30)
  d.dupBtn = newButton(f, "D&uplicate", 96, 408, 82, 30)
  d.delBtn = newButton(f, "&Delete", 184, 408, 68, 30)
  d.setActiveBtn = newButton(f, "Set Acti&ve", 16, 446, 236, 30)

  # Right column: profile details
  let rx = 272'f32
  let fx = 408'f32
  let fw = 352'f32
  d.idLabel = newLabel(f, "", rx, 14, 488)
  d.idLabel.muted = true

  d.nameEdit = newEdit(f, "", fx, 40, fw)
  newLabel(f, "Name:", rx, 44, 130).focusControl = d.nameEdit

  d.modeCombo = newComboBox(f, csDropDownList, fx, 78, 170)
  newLabel(f, "Build mode:", rx, 82, 130).focusControl = d.modeCombo
  for m in BuildModeChoices: d.modeCombo.items.add buildModeLabel(m)

  d.favCheck = newCheckBox(f, "Pin as favourite", false, fx + 186, 82, 166)

  d.outputDirEdit = newEdit(f, "", fx, 118, fw)
  newLabel(f, "Output folder:", rx, 122, 130).focusControl = d.outputDirEdit
  d.outputDirEdit.placeholder = "Auto (" & project.outputDir & "/<id>)"

  d.nimcacheDirEdit = newEdit(f, "", fx, 158, fw)
  newLabel(f, "Nimcache folder:", rx, 162, 130).focusControl = d.nimcacheDirEdit
  d.nimcacheDirEdit.placeholder = "Auto (<outputDir>/nimcache)"

  d.compilerArgsEdit = newEdit(f, "", fx, 198, fw)
  newLabel(f, "Compiler args:", rx, 202, 130).focusControl = d.compilerArgsEdit
  d.compilerArgsEdit.placeholder = "e.g. --opt:speed -d:myFlag"

  let compHint = newLabel(f, "Structured flags passed directly to nim (no shell). Quote args with spaces.",
                          fx, 228, fw)
  compHint.muted = true

  d.runArgsEdit = newEdit(f, "", fx, 256, fw)
  newLabel(f, "Run args:", rx, 260, 130).focusControl = d.runArgsEdit
  d.runArgsEdit.placeholder = "e.g. --port 8080 \"data file.txt\""

  let runHint = newLabel(f, "Structured program arguments passed directly without a shell.",
                         fx, 286, fw)
  runHint.muted = true

  d.workingDirEdit = newEdit(f, "", fx, 314, fw)
  newLabel(f, "Working dir:", rx, 318, 130).focusControl = d.workingDirEdit
  d.workingDirEdit.placeholder = "Project folder (default)"

  d.targetPreviewLabel = newLabel(f, "", rx, 362, 488)
  d.targetPreviewLabel.muted = true

  d.errorLabel = newLabel(f, "", rx, 396, 488, 44)
  d.errorLabel.wordWrap = true

  # Footer OK / Cancel
  d.okBtn = newButton(f, "OK", 576, 492, 88, 32)
  d.okBtn.isDefault = true
  d.cancelBtn = newButton(f, "Cancel", 672, 492, 88, 32)
  d.cancelBtn.modalResult = mrCancel
  d.cancelBtn.isCancel = true

  # Events
  d.list.onChange = proc(s: Control) =
    if d.loading: return
    d.saveSelectedFromControls()
    d.selectedIdx = d.list.itemIndex
    d.loadSelected()
  d.list.onDblClick = proc(s: Control) =
    d.setSelectedActive()
  d.addBtn.onClick = proc(s: Control) = d.addProfile()
  d.dupBtn.onClick = proc(s: Control) = d.duplicateSelected()
  d.delBtn.onClick = proc(s: Control) = discard d.deleteSelected()
  d.setActiveBtn.onClick = proc(s: Control) = d.setSelectedActive()
  for ed in [d.nameEdit, d.outputDirEdit, d.nimcacheDirEdit,
             d.compilerArgsEdit, d.runArgsEdit, d.workingDirEdit]:
    ed.onChange = proc(s: Control) = d.saveSelectedFromControls()
  d.modeCombo.onChange = proc(s: Control) = d.saveSelectedFromControls()
  d.favCheck.onChange = proc(s: Control) = d.saveSelectedFromControls()
  d.okBtn.onClick = proc(s: Control) =
    var err = d.validate()
    if err.len > 0 and d.approveOutside != nil and d.approveOutside(d.profiles):
      err = d.validate()
    if err.len == 0:
      f.modalResult = mrOk

  d.syncList()
  d.loadSelected()
  f.onShow = proc(s: Control) = f.activeControl = d.list
  d

proc askBuildProfilesDefault*(project: Project, profiles: var seq[BuildProfile],
                              activeProfileId: var string,
                              approveOutside: proc(profiles: seq[BuildProfile]): bool = nil): bool =
  ## Shows the Manage Build Profiles modal dialog.
  let d = newBuildProfilesDialog(project, profiles, activeProfileId)
  d.approveOutside = approveOutside
  withModal(d.form):
    if dlgResult == mrOk:
      let res = d.collect()
      profiles = res.profiles
      activeProfileId = res.activeProfileId
      result = true
