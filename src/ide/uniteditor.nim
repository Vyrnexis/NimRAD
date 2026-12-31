## `UnitEditor`: the editor of one project unit. A form unit has two views,
## the form designer (the form built from its form file through the property
## registry, with a `FormDesigner` on top) and the code (`CodeEdit` on the
## `.nim`); a plain unit only has the code. F12 (see `toggleView`) switches.
## A form unit has a third view, the text of its form file (Alt+F12, see
## `viewFormAsText`): editing it and going back (`viewFormAsForm`) rebuilds the
## designer from it.
##
## The designed form is a hidden `Form` object (the model: it carries the
## form's own properties, its handler names and its name) whose children are
## moved into a "design form" panel (a window look-alike with a title bar) so
## that they can be shown, selected and edited inside the IDE window. Saving
## writes the model's properties and the panel's children back to the form file.
##
## Everything here is single threaded UI code; build the editor after
## `Application.init()`.

import std/[os, strutils, tables, sets, times, algorithm, math]
import nimvcl
import nimvcl/dsl/[props, props_std, nfm, nifform]
import nimvcl/controls/[inspector, propeditors]
import ./[project, folderproject, codegen, fileio, formfile, nimsource, unitimports, bookmarks, sha1hex, reloaddiff,
          foldkeeper, undobranches, standins]
export undobranches
export reloaddiff.ReloadKind, reloaddiff.FallbackReason
from ./ideconfig import DefaultTabWidth
from ./anchoreditor import validAnchorTargets
from ./findinfiles import readSource
from std/unicode import validateUtf8
from ./fastsyms import FileSyms, extractNimSyms
from ./wordindex import FileWordIndex, buildFileWordIndex

type
  UnitEditor* = ref object of RootObj
    project*: Project
    unitName*: string
    onSelectionChanged*: proc(e: UnitEditor)
    onModifiedChanged*: proc(e: UnitEditor)
    onDesignChanged*: proc(e: UnitEditor)
      ## The form was edited (any change, also when it was modified before).
    onFormTextEdit*: proc()
    onStructureChanged*: proc(e: UnitEditor)
      ## The set or the names of the components changed (the Object TreeView follows).
    onMessage*: proc(e: UnitEditor, msg: string)
      ## A problem or hint for the status line (a refused rename, ...).
    openDescendant*: DescendantLookup
      ## The in-memory form text and code of an open editor of the unit
      ## `unitName` (`open` false when there is none). Empty-handler pruning
      ## asks it so that an unsaved binding in an open descendant form keeps
      ## the ancestor's handler.
    bookmarks*: Bookmarks
      ## the numbered bookmarks of the code view
    branches*: BranchKeeper
      ## the alternate undo branches of the code view (nil for an external file)
    lastReload*: tuple[kind: ReloadKind, reason: FallbackReason]
      ## How the last reload of the code from disk went: `rkDiff` and
      ## `rkNoChange` kept the undo history, `rkFallback` replaced the text
      ## (the `reason` says why). Untouched when the reload was asked to
      ## discard the history (`reloadFromDisk` without `preserveUndo`).
    loadError*: string
      ## Why the form could not be loaded ("" when fine); the unit then only
      ## has its code view and `save` leaves the form file alone.
    savedFiles*: seq[tuple[path, content: string]]
      ## The files the last `save` wrote (the `.nim`, the form file or both)
      ## and the exact bytes written, for the check after the save and the
      ## local history (no reading back).
    externalPath*: string
      ## The absolute, normalized path of a file outside the project that this
      ## editor shows read-only ("" for an editor of a project unit), see
      ## `newExternalEditor`. Such an editor has no project, no designer, is
      ## never modified and never saved.
    navBufferId*: uint64
      ## Monotonic, never-reused identity for this editor instance (used by `navengine`
      ## buffer stamps so closing and reopening a file never hits stale parse caches).
    fUnit: ProjectUnit
    fView: Panel
    fScroll: ScrollBox
    fFrame, fBody: Panel
    fTitle: Panel
    fForm: Component               ## the model of the designed form, frame, or data module
    fDesigner: FormDesigner
    fLocked: bool                  ## Lock Controls, given to every designer made here
    onTabOrderModeChanged*: proc(e: UnitEditor)
    previewPages: seq[tuple[pages: PageControl, original, shown: TabSheet]]
    fDesignerMenu: PopupMenu
    fCode: CodeEdit
    symbolVersion: int
    symbols: FileSyms
    wordVersion: int
    wordCache: FileWordIndex
    generatedStubs: Table[string, string]  ## exact stubs inserted since the last save
    fFormText: CodeEdit            ## the text of the form file, made on first use (see `viewFormAsText`)
    fTextBase: string              ## the form text `fFormText` was filled with; edits are measured against it
    fBaseGen: int                  ## changes with `fTextBase`
    fPendingKey: (int, int)        ## the text version and `fBaseGen` `fPendingVal` is for
    fPendingVal: bool              ## `textPending` then
    fTextProblem: string           ## why the last `applyText` could not build the form
    fSplit: bool                   ## form and code are shown side by side (see `showSplitView`)
    fSplitCodeActive: bool         ## last focused split pane (true: code, false: designer)
    fSplitCodeLeft: bool           ## false: designer left / code right (default); true: code left / designer right
    fDividerX: float32             ## desired left pane width, negative until dragged
    fSplitter: Splitter            ## the divider between them, made on first use
    fInsp: ObjectInspector
    fHost: PropEditorHost          ## where the "..." editors find pictures (see `propHost`)
    fNfmEol: string
    fDesignDirty: bool
    fPendingNfm: string            ## unsaved form changes kept when a rebase could not build the form
    fUnsavedNfm: string            ## the form text of a save that did not reach the disk whole
    fNotUtf8: bool                 ## the code file holds bytes that are not UTF-8 (see `notUtf8`)
    fHasUnsavedNfm: bool           ## `fUnsavedNfm` counts (it may be empty: an emptied form text)
    fDesignGen: int                ## bumped whenever the design surface is torn down or built
    fDesignEdits: int              ## bumped by every change of the designed form (`touchDesign`)
    fTextSync: (int, int)          ## (`fDesignEdits`, `fDesignGen`) when the text view last matched the form
    fLastCodeModified: bool        ## last reported unsaved state of the code ...
    fLastFormModified: bool        ## ... and, separately, of the form
    fNames: Table[Component, string]
    fExtra: Component              ## selected through the tree, outside the designer
      ## the handler an event had before the Object Inspector changes it
    fPasteCount: int
    fAnc: Obj                      ## cached read-only copy of the ancestor form (see `ancestorCopy`)
    fAncStamp: string              ## path, size and time of the file `fAnc` was read from
    fAncChecked: float             ## when the stamp was last compared with the file (`epochTime`)
    fNimStamp, fNfmStamp: string   ## size and time of the `.nim` / form file when read or last written
    fNimDigest, fNfmDigest: string ## their SHA-1 then ("" = larger than `DigestBytes`, or unknown)
    fFailedNfmStamp: string        ## stamp of a form file a safe reload could not load (retry
                                   ## suppression only: never the overwrite baseline `fNfmStamp`)
    fDiskNotified: string          ## the disk stamps a conflict with unsaved edits was last reported for
    fReloadSels: seq[Selection]    ## the carets a reload inside an enclosing undo group mapped,
                                   ## for that group to restore once it is complete
    fReloadFolds: seq[int]         ## the folds a reload inside an enclosing undo group kept (where it
                                   ## put them), for that group to collapse again once it is complete
    fFolds: FoldKeeper             ## the collapsed folds through undo and redo of a reload
    fGoneNotified: string          ## the vanished files the idle poll last asked about
    fPreviewBar: Panel             ## Rendered / Source toggle bar for external Markdown files
    fPreviewBtn: Button
    fPreview: RichView
    fPreviewVisible: bool
    onLinkClick*: proc(href: string)
    fBusy: bool                    ## ignore designer callbacks while rebuilding

  DesignTitle = ref object of Panel
  DesignBody = ref object of Panel

const
  TitleH = 28'f32
  FramePad = 1'f32
  ClipMark = "(.nif27)\n(form :nvclipboard Panel"
  AnchorControlProps: array[Anchor, string] = [
    akLeft: "anchorLeftControl",
    akTop: "anchorTopControl",
    akRight: "anchorRightControl",
    akBottom: "anchorBottomControl"
  ]
  NestedLinkedReadOnlyMsg =
    "Nested linked frame children are read-only; edit the source frame instead."
  DataModuleOnlyMsg = "DataModules hold non-visual components only."

# ------------------------------------------------------------------ painting

method paint(p: DesignTitle, c: Canvas) =
  let t = p.theme
  let r = p.clientRect
  c.fillRect(r, t.accent)
  c.textRect(p.caption, font(t.font.family, t.font.size, {fsBold}),
             r.inflate(-t.spacing), t.accentText, taLeft, vaCenter)
  # window buttons: minimise, maximise, close
  let cy = r.y + r.h / 2
  var x = r.right - 20
  for i in 0 .. 2:
    case 2 - i
    of 0: c.line(x - 5, cy + 3, x + 5, cy + 3, t.accentText, 1.4)
    of 1: c.strokeRoundRect(rectF(x - 5, cy - 5, 10, 9), 0, t.accentText, 1.4)
    else:
      c.line(x - 5, cy - 5, x + 5, cy + 5, t.accentText, 1.4)
      c.line(x - 5, cy + 5, x + 5, cy - 5, t.accentText, 1.4)
    x -= 26
  procCall paint(Control(p), c)

method paint(p: DesignBody, c: Canvas) =
  c.fillRect(p.clientRect, if p.parentColor: p.theme.window else: p.color)
  procCall paint(Control(p), c)

# ------------------------------------------------------------------- helpers

proc isControlClass(ci: ClassInfo): bool =
  var c = ci
  while c != nil:
    if c.name == "Control": return true
    c = c.parent
  false

proc isNonVisualClass(ci: ClassInfo): bool =
  if ci.isStandIn: return ci.parent.isNonVisualClass
  ci != nil and not ci.abstract and not ci.isControlClass and ci.name != "Form" and
    (ci.name in ["Timer", "ImageList", "ActionList", "PopupMenu", "MainMenu"] or
     ci.parent != nil and ci.parent.name in ["Component", "FileDialogBase"])

func codeOf(e: UnitEditor): string = e.fCode.text

proc say(e: UnitEditor, msg: string) =
  if e.onMessage != nil: e.onMessage(e, msg)

# --------------------------------------------------------------- accessors

proc view*(e: UnitEditor): Control = e.fView
proc isForm*(e: UnitEditor): bool = e.fUnit.isForm
proc code*(e: UnitEditor): CodeEdit = e.fCode

proc codeSymbols*(e: UnitEditor): lent FileSyms =
  ## One snapshot per editor. Each load, edit, undo and redo advances the
  ## model version, so commands can query unsaved changes even before idle.
  let version = e.fCode.model.version
  if e.symbolVersion != version:
    e.symbols = extractNimSyms(e.fCode.text)
    e.symbolVersion = version
  e.symbols

proc codeWords*(e: UnitEditor): lent FileWordIndex =
  ## Cached per-version word index of `e.fCode.text` for completion fallback.
  let version = e.fCode.model.version
  if e.wordVersion != version:
    e.wordCache = buildFileWordIndex(e.fCode.text)
    e.wordVersion = version
  e.wordCache

proc designer*(e: UnitEditor): FormDesigner = e.fDesigner
proc hasDesigner*(e: UnitEditor): bool = e.fDesigner != nil
  ## The form was loaded and has a design surface (false for a plain unit and
  ## for a form whose form file could not be loaded: guard `designer` with it).
proc designedForm*(e: UnitEditor): Container =
  ## The design root: the panel that holds the controls of the form.
  if e.fBody == nil: nil else: Container(e.fBody)
proc setDesignerMenu*(e: UnitEditor, pm: PopupMenu) =
  ## Attaches the Form Designer's right-click context menu to the design root
  ## and remembers it so reloads and rebases re-attach it automatically.
  e.fDesignerMenu = pm
  if e.fBody != nil: e.fBody.popupMenu = pm
func splitView*(e: UnitEditor): bool = e.fSplit
  ## The form and the code are shown side by side (see `showSplitView`).
func splitCodeLeft*(e: UnitEditor): bool = e.fSplitCodeLeft
  ## True when split view places code on the left and the form designer on the right.
proc designerView*(e: UnitEditor): ScrollBox = e.fScroll
  ## The scroll container holding the form designer surface (nil for non-form units).
proc splitter*(e: UnitEditor): Splitter = e.fSplitter
  ## The divider between the form designer and code panes (nil until split view is used).
proc splitCodeActive(e: UnitEditor): bool =
  if not e.fSplit: return false
  if Control(e.fCode).focused: return true
  if not e.fSplitCodeActive: return false
  let root = e.fCode.root
  if root of Form and Form(root).activeControl == nil: return false
  true

proc noteCodeExit(e: UnitEditor) =
  if not e.fSplit: return
  let root = e.fCode.root
  if root of Form:
    let ac = Form(root).activeControl
    if ac == nil or (e.fScroll != nil and (ac == Control(e.fScroll) or e.fScroll.isAncestorOf(ac))):
      e.fSplitCodeActive = false

proc designerVisible*(e: UnitEditor): bool =
  ## The designer is the active view. In split view both are on screen and the
  ## one that last had the keyboard focus is the active one: the code when its
  ## editor is focused (or was the last focused split pane while focus sits in
  ## a dock panel), the designer otherwise.
  e.fDesigner != nil and e.fScroll != nil and e.fScroll.visible and
    not e.splitCodeActive()

proc isInherited*(e: UnitEditor): bool =
  ## The unit's form inherits from another form of the project.
  e.fUnit.isForm and e.fUnit.ancestor.len > 0

proc isDataModule*(e: UnitEditor): bool =
  ## True when the designed root is a non-visual `DataModule`.
  e.fForm != nil and e.fForm of DataModule

proc isExternal*(e: UnitEditor): bool = e.externalPath.len > 0
  ## A read-only view of a file outside the project (a unit of nimvcl, the
  ## standard library...). Not a unit of the project: it is not saved, not
  ## remembered in the session and `project` is nil.

proc isNimFile*(e: UnitEditor): bool =
  ## True when this editor is backed by a `.nim` source file (false for
  ## `.nimble`, `.nims`, `.cfg`, Markdown, JSON, unpaired `.nif`, etc.).
  if e == nil: return false
  if e.isExternal: return isNimFilePath(e.externalPath)
  if e.project == nil: return false
  isNimFilePath(e.project.nimPathOf(e.fUnit))

proc watchedFiles*(e: UnitEditor): seq[string] =
  ## Absolute paths of the files backing this editor (`.nim` and, for forms,
  ## the form file; for an external editor, `externalPath`).
  if e.isExternal:
    if e.externalPath.len > 0: result.add e.externalPath
    return
  if e.project == nil: return
  result.add e.project.nimPathOf(e.fUnit)
  if e.fUnit.isForm and e.fUnit.nfmPath.len > 0:
    result.add e.project.nfmPathOf(e.fUnit)

proc notUtf8*(e: UnitEditor): bool = e.fNotUtf8
  ## The code file is in another encoding (Latin-1, say). The editor can only
  ## show it with replacement characters, and saving those would destroy the
  ## file's text: the code is read-only and is never written.

proc takeEncoding(e: UnitEditor, data: string) =
  ## After the code was loaded from the bytes `data`.
  e.fNotUtf8 = validateUtf8(data) != -1
  e.fCode.readOnly = e.fNotUtf8 or e.isExternal

func normEol(s: string): string = s.replace("\r\n", "\n")

proc formTextNow(e: UnitEditor): string =
  ## What the text view holds, with "\n" line ends ("" before it was made).
  if e.fFormText == nil: "" else: e.fFormText.text.normEol

proc textPending*(e: UnitEditor): bool =
  ## The text view holds edits that are not applied to the form yet.
  ## Cheap when asked again (every idle look asks `modified`): the text is
  ## compared only when it or its base changed since.
  if e.fFormText == nil or not e.fFormText.modified: return false
  let key = (e.fFormText.model.version, e.fBaseGen + 1)   # never the (0, 0) of a new editor
  if key != e.fPendingKey:
    e.fPendingKey = key
    e.fPendingVal = e.formTextNow != e.fTextBase
  e.fPendingVal

proc modified*(e: UnitEditor): bool =
  not e.isExternal and (e.fDesignDirty or e.fPendingNfm.len > 0 or e.fHasUnsavedNfm or
                        e.fCode.modified or
                        e.textPending)
proc designModified*(e: UnitEditor): bool =
  ## The form has unsaved changes (the code may have too, see `modified`).
  ## Also true while the unsaved changes are only kept as text because the
  ## form could not be built on a changed ancestor (see `rebaseOnAncestor`), and
  ## while the text view has edits that are not applied yet.
  e.fDesignDirty or e.fPendingNfm.len > 0 or e.fHasUnsavedNfm or e.textPending
proc textViewVisible*(e: UnitEditor): bool = e.fFormText != nil and e.fFormText.visible
  ## The text of the form file is the active view (see `viewFormAsText`).
proc codeShown*(e: UnitEditor): bool =
  ## The unit's Nim code is on screen (or the unit has no form): not the
  ## designer alone and not the text of the form file.
  not (e.fUnit.isForm and (e.designerVisible or e.textViewVisible))
proc formText*(e: UnitEditor): CodeEdit = e.fFormText
  ## The editor of the form file's text; nil until the text view was first shown.
proc activeCode*(e: UnitEditor): CodeEdit =
  ## The text editor that has the screen: the form's text in the text view, else the code.
  if e.textViewVisible: e.fFormText else: e.fCode
proc designGen*(e: UnitEditor): int = e.fDesignGen
  ## Changes every time the designed form is torn down or built again: the
  ## components of an earlier generation are freed (see `refreshTree`).

proc designAheadOfText*(e: UnitEditor): bool =
  ## The designed form changed after the text view was last loaded from it or
  ## built into it: stepping the text view's history would hide those changes.
  e.fFormText != nil and (e.fDesignEdits, e.fDesignGen) != e.fTextSync

proc changeKey*(e: UnitEditor): tuple[code, design, gen, text, pending: int] =
  ## Changes whenever the unsaved state of the editor may have changed: the
  ## code's text version, the design edits and generation, the text view's
  ## version and the kept form text. Cheap: no text is built.
  (e.fCode.model.version, e.fDesignEdits, e.fDesignGen,
   (if e.fFormText != nil: e.fFormText.model.version else: -1),
   e.fPendingNfm.len + 1_000_003 * e.fUnsavedNfm.len + (if e.fHasUnsavedNfm: 7 else: 0))

proc diskDigests*(e: UnitEditor): tuple[nim, nfm: string] =
  ## The SHA-1 of the `.nim` and the form file as this editor last read or
  ## wrote them ("" when unknown or too large).
  (e.fNimDigest, e.fNfmDigest)

proc diskStamps*(e: UnitEditor): tuple[nim, nfm: string] =
  ## The size and time (`fileio.fileStamp`) of the `.nim` and the form file when
  ## this editor last read or wrote them ("" when never).
  (e.fNimStamp, e.fNfmStamp)

proc checkModified(e: UnitEditor) =
  ## Reports a change of the code's or of the form's unsaved state. The two are
  ## tracked apart: when the code is already unsaved, the form turning unsaved
  ## (or the reverse) still changes which files have unsaved edits.
  let code = not e.isExternal and e.fCode.modified
  let form = not e.isExternal and e.designModified
  if code != e.fLastCodeModified or form != e.fLastFormModified:
    e.fLastCodeModified = code
    e.fLastFormModified = form
    if e.onModifiedChanged != nil: e.onModifiedChanged(e)

proc touchDesign(e: UnitEditor) =
  if e.fBusy: return
  inc e.fDesignEdits
  e.fDesignDirty = true
  e.fUnsavedNfm = ""; e.fHasUnsavedNfm = false                   # the designer holds the newer form
  e.checkModified()
  if e.onDesignChanged != nil: e.onDesignChanged(e)

# ------------------------------------------------------------------ the tree

proc tiles(e: UnitEditor): seq[NonVisualTile] =
  if e.fDesigner == nil: @[] else: e.fDesigner.nonVisuals

proc tileOf(e: UnitEditor, c: Component): NonVisualTile =
  for t in e.tiles:
    if t.component == c: return t

proc componentOf(e: UnitEditor, c: Control): Component =
  ## The component a design control stands for: the form model for the design
  ## root, the component of a tile, else the control itself.
  if c == nil: nil
  elif c == Control(e.fBody): Component(e.fForm)
  elif c of NonVisualTile: NonVisualTile(c).component
  else: Component(c)

proc walkNames(e: UnitEditor, f: proc(c: Component)) =
  ## Every named thing of the form: the form, its controls (any depth), tiles.
  if e.fForm == nil: return
  f(Component(e.fForm))
  proc rec(o: Obj) =
    for k in kidsOf(o):
      if k of Component:
        f(Component(k))
        rec(k)
  rec(Obj(e.fBody))
  for t in e.tiles:
    f(t.component)
    rec(Obj(t.component))

proc syncNames(e: UnitEditor) =
  e.fNames.clear()
  e.walkNames(proc(c: Component) = e.fNames[c] = c.name)
  if e.onStructureChanged != nil: e.onStructureChanged(e)

proc nameTaken(e: UnitEditor, name: string, skip: Component = nil): bool =
  let key = name.styleKey
  var hit = false
  e.walkNames(proc(c: Component) =
    if c != skip and c.name.styleKey == key: hit = true)
  if hit: return true
  if e.fUnit.formType.styleKey == key: return true
  isReservedFieldName(name)       # `caption`, `show`...: a field or proc of Component, Control or Form

proc freshName(e: UnitEditor, className: string, extra: HashSet[string] = initHashSet[string]()): string =
  var base = className
  if base.len == 0: base = "Control"
  var used = initHashSet[string]()
  for name in e.fNames.values: used.incl name.styleKey
  if e.fUnit.formType.len > 0: used.incl e.fUnit.formType.styleKey
  var n = 1
  while true:
    let cand = base & $n
    let key = cand.styleKey
    if key notin used and key notin extra and not isReservedFieldName(cand):
      return cand
    inc n

proc treeRec(o: Obj, depth: int, res: var seq[(Component, int)]) =
  for k in kidsOf(o):
    if k of Component:
      res.add (Component(k), depth)
      treeRec(k, depth + 1, res)

proc componentTree*(e: UnitEditor): seq[(Component, int)] =
  ## (component, depth) in tree order, for the Object TreeView: the form,
  ## then its controls and tiles with their own children.
  if e.fForm == nil: return
  result.add (Component(e.fForm), 0)
  treeRec(Obj(e.fBody), 1, result)
  for t in e.tiles:
    result.add (t.component, 1)
    treeRec(Obj(t.component), 2, result)

proc selection*(e: UnitEditor): seq[Component] =
  if e.fExtra != nil: return @[e.fExtra]
  if e.fDesigner == nil: return
  for c in e.fDesigner.selection:
    let x = e.componentOf(c)
    if x != nil and x notin result: result.add x

# ------------------------------------------------------------------ lock controls

proc `controlsLocked=`*(e: UnitEditor, v: bool) =
  ## Lock Controls: see `FormDesigner.locked`.
  e.fLocked = v
  if e.fDesigner != nil: e.fDesigner.locked = v

# ------------------------------------------------------------------ tab order

proc tabControls*(e: UnitEditor): seq[Component] =
  ## The controls Tab visits among the children of the selected control's
  ## parent (the form's own children when the form, a tile or nothing is
  ## selected), in tab order: by `tabOrder`, then by position among the siblings.
  if e.fDesigner == nil: return
  var scope: Container = e.fBody
  let sel = e.fDesigner.selection
  if sel.len > 0 and sel[0] != Control(e.fBody) and not (sel[0] of NonVisualTile) and
     sel[0].parent != nil:
    scope = sel[0].parent
  var order: seq[(int, int)]
  for i, c in scope.children:
    # a composite control (SpinEdit, drop-down ComboBox) focuses a part of itself
    if c.focusTarget.canFocus: order.add (c.tabOrder, i)
  order.sort()
  for (_, i) in order: result.add Component(scope.children[i])

# ------------------------------------------------------------------- code edits

proc posOf(s: string, off: int): CodePos =
  var line = 0
  var last = -1
  for i in 0 ..< off:
    if s[i] == '\n':
      inc line
      last = i
  (line, off - last - 1)

proc isCont(s: string, i: int): bool = i in 0 ..< s.len and (ord(s[i]) and 0xC0) == 0x80

proc codeLines(m: CodeModel): seq[string] =
  result = newSeqOfCap[string](m.lineCount)
  for i in 0 ..< m.lineCount: result.add m.line(i)

proc applyHunkEdits(m: CodeModel, hunks: openArray[LineHunk], newLines: seq[string],
                    edited: var int): bool =
  ## Turns the lines of the model into `newLines` with edits that leave the
  ## selection alone, one set per hunk (`hunks` of `diffLines`; `edited` counts
  ## the edits that changed something). The caller makes them one undo step
  ## (inside a group) and sets the selection. False when a hunk would empty the
  ## whole text: that is not a hunk; the lines before it are changed already.
  let total = m.lineCount
  var made = 0
  defer: edited += made
  proc newText(h: LineHunk, first, count: int): string =
    for j in 0 ..< count:
      if j > 0: result.add '\n'
      result.add newLines[h.newStart + first + j]
  proc put(a, b: CodePos, repl: string) =
    # an edit that changes nothing is fine; whatever went wrong shows in the final comparison
    if m.replaceInGroup(a, b, repl): inc made
  for i in countdown(hunks.high, 0):       # bottom to top: the lines above keep their numbers
    let h = hunks[i]
    let s = h.oldStart
    let common = min(h.oldCount, h.newCount)
    # Each hunk is made of edits whose undo moves the markers (bookmarks) back
    # to where they were: first the lines that are replaced one for one (the
    # markers stay on their lines), then the lines that are added or removed
    # at the end of the block (added after, removed whole).
    if common > 0:
      put((s, 0), (s + common - 1, m.lineLen(s + common - 1)), h.newText(0, common))
    if h.newCount > common:                 # lines added before old line `s + oldCount`
      let rest = h.newText(common, h.newCount - common)
      let p = s + h.oldCount
      if p < total: put((p, 0), (p, 0), rest & "\n")
      else:                                 # after the last line
        let a: CodePos = (total - 1, m.lineLen(total - 1))
        put(a, a, "\n" & rest)
    elif h.oldCount > common:               # lines removed, `newCount` of the block stay
      let first = s + common                # the first line to go
      if s + h.oldCount < total: put((first, 0), (s + h.oldCount, 0), "")
      elif first > 0:                       # the last lines, and the break before them
        put((first - 1, m.lineLen(first - 1)), m.docEnd, "")
      else:
        return false                        # the whole text: not a hunk
  true

proc setCodeText(e: UnitEditor, newText: string) =
  ## Makes the editor hold `newText` as one undo step (the line ending of the
  ## file is kept). The lines that differ are replaced hunk by hunk, so the
  ## markers and bookmarks of the lines between them stay where they are; the
  ## caret follows its line. A change that cannot be told in hunks replaces the
  ## one span that differs.
  if e.isExternal or e.fNotUtf8: return
  let old = e.fCode.text
  if old == newText: return
  let m = e.fCode.model
  let oldLines = m.codeLines
  let newLines = newText.split('\n')
  let d = diffLines(oldLines, newLines)
  if d.reason == frNone and d.hunks.len > 0 and
     applyWork(d.hunks, oldLines.len) <= reloadLimits.maxApplyWork:
    let was = m.selection
    var edited = 0
    m.withGroup:
      if m.applyHunkEdits(d.hunks, newLines, edited):
        m.setSelection(sel(mapPos(d.hunks, was.anchor, newLines),
                           mapPos(d.hunks, was.caret, newLines)))
    e.fCode.touched(follow = false)
  let now = e.fCode.text                   # whatever the hunks did not bring: the span that differs
  if now != newText:
    let m = min(now.len, newText.len)
    var a = 0
    while a < m and now[a] == newText[a]: inc a
    while a > 0 and (now.isCont(a) or newText.isCont(a)): dec a
    var b = 0
    while b < m - a and now[now.len - 1 - b] == newText[newText.len - 1 - b]: inc b
    while b > 0 and newText.isCont(newText.len - b): dec b
    e.fCode.replaceRange(posOf(now, a), posOf(now, now.len - b),
                         newText[a ..< newText.len - b], keepSelection = true)
  e.checkModified()

proc editCode*(e: UnitEditor, change: proc(src: string): string): bool {.discardable.} =
  ## Applies `change` to the text of the code view (one undo step); true when
  ## the text changed. The editor is modified afterwards; save it to keep it.
  if e.isExternal: return false
  let old = e.fCode.text
  let res = change(old)
  if res == old: return false
  e.setCodeText res
  true

proc restoreBranchText*(e: UnitEditor, text: string): bool =
  ## Makes the code view hold `text`, the text of an undo branch, as ONE undo
  ## step: the lines that differ are replaced hunk by hunk, so bookmarks and
  ## markers follow their lines, and the editor is unsaved afterwards. False
  ## (nothing changed) for a read-only or external editor and for the text it
  ## holds already; also false, with the step undone again, if the text did not
  ## come out as asked.
  if e.isExternal or e.fCode.readOnly or e.fCode.text == text: return false
  e.fCode.beginUndoGroup()
  try: e.setCodeText text
  finally: e.fCode.endUndoGroup()
  result = e.fCode.text == text

proc leaveSplit(e: UnitEditor) =
  ## Back to the single-view layout: both views fill the editor again.
  if not e.fSplit: return
  e.fSplit = false
  e.fSplitCodeActive = false
  if e.fSplitter != nil: e.fSplitter.visible = false
  if e.fScroll != nil: e.fScroll.align = alClient
  e.fCode.align = alClient

proc applyPendingText(e: UnitEditor): bool
  ## Builds the form from the text view's unapplied edits (true when there are
  ## none). False: the text could not be built; the text view is shown at the error.

proc refreshFormText(e: UnitEditor)
proc refreshInspector(e: UnitEditor)

proc textViewChanged(e: UnitEditor) =
  ## The text view was shown or left: the Object Inspector and the structure
  ## tree show nothing while it is shown (`objsOf`, and `refreshTree` of the IDE), and the
  ## form again after.
  e.refreshInspector()
  if e.onStructureChanged != nil: e.onStructureChanged(e)

proc hideFormText(e: UnitEditor) =
  if e.fFormText == nil or not e.fFormText.visible: return
  e.fFormText.visible = false             # its edits stay, see `textPending`
  e.textViewChanged()

proc previewView*(e: UnitEditor): RichView = e.fPreview
func hasMarkdownPreview*(e: UnitEditor): bool = e.fPreview != nil
func markdownPreviewVisible*(e: UnitEditor): bool = e.fPreview != nil and e.fPreviewVisible

proc markdownFocusTarget*(e: UnitEditor): Control =
  ## An empty RichView does not take the keyboard focus.
  result = if e.fPreview.canTakeFocus(): Control(e.fPreview) else: Control(e.fPreviewBtn)

proc showMarkdownPreview*(e: UnitEditor, show: bool) =
  if e.fPreview == nil: return
  e.fPreviewVisible = show
  e.fPreview.visible = show
  e.fCode.visible = not show
  if e.fPreviewBtn != nil:
    e.fPreviewBtn.caption = if show: "View Source" else: "View Rendered"
  if show: e.markdownFocusTarget().setFocus()
  else: e.fCode.setFocus()

proc showCode*(e: UnitEditor) =
  e.leaveSplit()
  if e.fScroll != nil: e.fScroll.visible = false
  if e.fPreview != nil:
    e.fPreviewVisible = false
    e.fPreview.visible = false
    if e.fPreviewBtn != nil: e.fPreviewBtn.caption = "View Rendered"
  e.hideFormText()
  e.fCode.visible = true
  e.fCode.setFocus()

proc showDesigner*(e: UnitEditor) =
  ## Shows the form. Edits of the text view are applied first; when they do not
  ## build, the text view is shown at the error instead.
  if not e.applyPendingText() or e.fDesigner == nil: return
  e.leaveSplit()
  e.fCode.visible = false
  e.hideFormText()
  e.fScroll.visible = true

proc revealCode*(e: UnitEditor) =
  ## Makes the code visible for an action that works in it (a new handler, a
  ## jump to a line): in split view the code is already shown, so only the
  ## focus moves to it and the split stays; otherwise as `showCode`.
  if e.fSplit and e.fCode.visible:
    e.fSplitCodeActive = true
    e.fCode.setFocus()
  else: e.showCode()

proc revealDesigner*(e: UnitEditor) =
  ## Makes the form visible for an action that works on it (placing a
  ## component): in split view the form is already shown and the split stays;
  ## otherwise as `showDesigner`.
  if e.fSplit and e.fScroll != nil and e.fScroll.visible: return
  e.showDesigner()

proc focusDesigner*(e: UnitEditor) =
  ## Gives the keyboard focus to the form's surface.
  if e.fScroll != nil:
    e.fSplitCodeActive = false
    e.fScroll.setFocus()

proc splitSpace(e: UnitEditor): float32 =
  max(0'f32, e.fView.width - e.fView.padding.horizontal - e.fSplitter.width)

proc sizeSplit(e: UnitEditor) =
  # Hidden tabs and restored sessions get their real width only on layout.
  # Keep the requested divider position even while a narrow window clamps it.
  if not e.fSplit or e.fScroll == nil: return
  let space = e.splitSpace
  let minimum = min(e.fSplitter.minSize, space / 2)
  let x = if e.fDividerX < 0: round(space / 2)
          else: clamp(e.fDividerX, minimum, space - minimum)
  e.fScroll.width = if e.fSplitCodeLeft: space - x else: x

proc showSplitView*(e: UnitEditor): bool {.discardable.} =
  ## Shows the form and the code side by side with a splitter between them
  ## (default: form on the left, code on the right; reversed when
  ## `splitCodeLeft` is set). Only a form unit with a loaded designer has both:
  ## false (nothing changes) for any other unit.
  if e.isExternal or not (e.fUnit.isForm and e.fDesigner != nil and e.fScroll != nil):
    return false
  if not e.applyPendingText(): return false    # the text view's edits show in the form
  e.hideFormText()
  let side = if e.fSplitCodeLeft: alRight else: alLeft
  if e.fSplitter == nil:
    e.fDividerX = -1
    e.fSplitter = newSplitter(e.fView, side)
    e.fView.onResize = proc(s: Control) = e.sizeSplit()
    e.fSplitter.onMoved = proc(s: Control) =
      e.fDividerX = if e.fSplitCodeLeft: e.splitSpace - e.fScroll.width
                    else: e.fScroll.width
  e.fScroll.align = side
  e.fScroll.visible = true
  e.fSplitter.align = side
  e.fSplitter.visible = true
  e.fSplitter.bringToFront()
  e.fCode.align = alClient
  e.fCode.visible = true
  e.fSplitCodeActive = Control(e.fCode).focused
  e.fSplit = true
  e.sizeSplit()
  e.fView.layout()
  e.fView.invalidate()
  true

proc setSplitCodeLeft*(e: UnitEditor, codeLeft: bool) =
  ## Sets the split-view pane orientation for this editor: false (default) puts
  ## the form designer on the left and code on the right; true puts code on the
  ## left and the form designer on the right. When currently in split view,
  ## swaps the panes immediately while preserving the divider's physical x
  ## position, keyboard focus, and unsaved state.
  if e.fSplitCodeLeft == codeLeft: return
  e.fSplitCodeLeft = codeLeft
  if not e.fSplit or e.fScroll == nil or e.fSplitter == nil: return
  e.sizeSplit()
  let side = if codeLeft: alRight else: alLeft
  e.fScroll.align = side
  e.fSplitter.align = side
  e.fCode.align = alClient
  e.fSplitter.bringToFront()
  e.fView.layout()
  e.fView.invalidate()

proc toggleSplitView*(e: UnitEditor): bool {.discardable.} =
  ## Enters split view, or leaves it for the view that had the focus.
  if e.isExternal or not (e.fUnit.isForm and e.fDesigner != nil): return false
  if e.fSplit:
    if e.splitCodeActive(): e.showCode() else: e.showDesigner()
    return true
  e.showSplitView()

proc toggleView*(e: UnitEditor) =
  ## F12: the form and the code; from the text view to the code.
  if e.designerVisible or e.textViewVisible: e.showCode() else: e.showDesigner()

proc gotoLine*(e: UnitEditor, line, col: int) =
  ## Shows the code and puts the caret at (`line`, `col`), both 1-based as the
  ## compiler prints them (0 or less counts as 1). Split view stays.
  e.revealCode()
  e.fCode.gotoLine(max(line, 1) - 1, max(col, 1) - 1)

# ---------------------------------------------------------------- handlers

proc defaultEvent*(c: Component): string =
  ## The event a double click creates a handler for (nimvcl's `defaultEventOf`:
  ## Delphi's default event of the class, `onCreate` for the form).
  defaultEventOf(Obj(c))

proc isEvent(className, prop: string): bool =
  let ci = classByName(className)
  let p = if ci == nil: nil else: ci.findProp(prop)
  if p != nil: return p.kind == pkEvent
  # an event of the user's class is only known by its name: `onSomething`
  ci.isStandIn and prop.len > 2 and prop.startsWith("on") and prop[2] in {'A' .. 'Z'}

proc parentLinkedFrame(c: Component): Frame =
  ## Nearest linked `Frame` strictly enclosing `c` (excludes `c` itself).
  if c != nil and c of Control and Control(c).parent != nil:
    return enclosingLinkedFrame(Control(c).parent)
  nil

proc isNestedLinkedDescendant*(c: Component): bool =
  ## True when `c` lies inside a linked `Frame` that is itself nested inside
  ## another linked `Frame`. Such descendants cannot yet persist overrides on
  ## the outer host, so they are read-only in the host designer.
  let lf = parentLinkedFrame(c)
  lf != nil and parentLinkedFrame(Component(lf)) != nil

proc handlerNameFor(e: UnitEditor, c: Component, event: string): string =
  let tail = if event.startsWith("on") and event.len > 2: event[2 .. ^1] else: event
  ## Delphi style: component name plus the event, e.g. `Button1Click`, `FormShow`.
  if c == Component(e.fForm):
    let prefix = if e.fForm of DataModule: "DataModule"
                 elif e.fForm of Frame: "Frame"
                 else: "Form"
    return prefix & tail
  let lf = parentLinkedFrame(c)
  if lf != nil:
    return lf.name & c.name & tail
  c.name & tail

proc createHandler(e: UnitEditor, target: Component, event, handler: string,
                   inheritedBinding = false): StubResult =
  ## Makes sure the handler exists in the code (the stub is inserted when it
  ## does not) and returns where its body starts.
  let ci = classOf(Obj(target))
  var ancType = ""
  if inheritedBinding and target.inherited and e.fUnit.ancestor.len > 0:
    let ancIdx = e.project.findUnit(e.fUnit.ancestor)
    if ancIdx >= 0: ancType = e.project.units[ancIdx].formType
  result = ensureHandlerFor(e.codeOf, e.fUnit.formType,
                            if ci != nil: ci.name else: "", event, handler, ancType)
  if result.inserted:
    e.setCodeText(result.text)
    e.generatedStubs[handler] = uniqueProcText(result.text, handler)

proc openHandler(e: UnitEditor, target: Component, event: string) =
  ## Names a handler for `event` of `target` when it has none, creates its stub
  ## and shows the code at it.
  if event.len == 0 or not e.isNimFile: return
  if isNestedLinkedDescendant(target):
    e.say NestedLinkedReadOnlyMsg
    return
  var h = handlerNameOf(Obj(target), event)
  let hadName = h.len > 0
  if h.len == 0:
    h = e.handlerNameFor(target, event)
    setProp(Obj(target), event, pvEvent(h))
    e.touchDesign()
  let r = e.createHandler(target, event, h, hadName)
  e.refreshInspector()
  e.revealCode()
  e.fCode.gotoLine(r.line, r.col)

# ------------------------------------------------------------------- geometry

proc syncGeometry(e: UnitEditor) =
  ## The frame, title and design root follow the form's size, caption, colour.
  var w = 320'f32
  var h = 240'f32
  if e.fForm of DataModule:
    let dm = DataModule(e.fForm)
    w = max(dm.width, 16)
    h = max(dm.height, 16)
    e.fTitle.caption = dm.name & " (DataModule)"
  elif e.fForm of Control:
    let ct = Control(e.fForm)
    w = max(ct.width, 16)
    h = max(ct.height, 16)
    e.fTitle.caption = if e.fForm of Frame: ct.name & " (Frame)" else: ct.caption
    if not ct.parentColor: e.fBody.color = ct.color
  e.fBody.setBounds(FramePad, FramePad + TitleH, w, h)
  e.fTitle.setBounds(FramePad, FramePad, w, TitleH)
  e.fFrame.setBounds(e.fFrame.left, e.fFrame.top, w + 2 * FramePad, h + TitleH + 2 * FramePad)
  e.fTitle.invalidate()
  e.fBody.invalidate()

# ------------------------------------------------------------------- loading

proc nfmDir(e: UnitEditor): string =
  ## Image paths of the form are relative to the folder of its form file.
  e.project.nfmPathOf(e.fUnit).parentDir

const DigestBytes* = 1024 * 1024
  ## Files up to this size get a SHA-1 when read or written (about 5 ms per MB).

proc boundedDigest(data: string): string =
  if data.len <= DigestBytes: sha1Hex(data) else: ""

proc readNfm(e: UnitEditor): string =
  let path = e.project.nfmPathOf(e.fUnit)
  e.fNfmStamp = fileStamp(path)           # before reading: a change meanwhile is noticed
  e.fFailedNfmStamp = ""
  result = readFile(path)
  e.fNfmDigest = boundedDigest(result)
  e.fNfmEol = if "\r\n" in result: "\r\n" else: "\n"

proc addTile(e: UnitEditor, comp: Component, className: string) =
  ## The tile goes where the component's `designLeft`/`designTop` say.
  e.fDesigner.addNonVisual(comp, className)

proc collectNonVisual(c: Component, seen: HashSet[Obj], res: var seq[Component]) =
  if c of Frame and Frame(c).isLinked: return
  for x in c.components:
    if x of Frame and Frame(x).isLinked: continue
    if x of Control:
      collectNonVisual(x, seen, res)
    elif Obj(x) notin seen and classOf(Obj(x)) != nil and classOf(Obj(x)).isNonVisualClass:
      res.add x

proc collectKids(o: Obj, seen: var HashSet[Obj]) =
  for k in kidsOf(o):
    seen.incl k
    collectKids(k, seen)

proc className(c: Component): string =
  let ci = classOf(Obj(c))
  if ci == nil: "" else: ci.name

proc selectionChanged(e: UnitEditor) =
  if e.fBusy: return
  if e.fSplit and e.fCode.root of Form and Form(e.fCode.root).activeControl == nil:
    e.fSplitCodeActive = false
  let selected = e.fDesigner.primary
  for i in countdown(e.previewPages.high, 0):
    let (pages, original, shown) = e.previewPages[i]
    if selected == nil or (selected != shown and not shown.isAncestorOf(selected)):
      if pages.activePage == shown: pages.activePage = original
      e.previewPages.delete(i)
  e.fExtra = nil
  e.refreshInspector()
  if e.onSelectionChanged != nil: e.onSelectionChanged(e)

proc defaultCaption(e: UnitEditor, c: Control) =
  ## Delphi gives a new Button the caption "Button1".
  let ci = classOf(Obj(c))
  if ci == nil: return
  for pn in ["caption", "text"]:
    let p = ci.findProp(pn)
    if p != nil and p.kind == pkString and p.get(Obj(c)).s.len == 0 and
       (pn == "caption" or ci.name == "Edit"):
      p.set(Obj(c), pvString(c.name))
      return

proc copySelection*(e: UnitEditor): bool {.discardable.}
proc paste*(e: UnitEditor): bool {.discardable.}
proc canDelete(e: UnitEditor, selection: seq[Control]): bool

proc clearIncomingLinks(e: UnitEditor, selection: seq[Control]) =
  # The property changes and the removal share one history entry. Undo first
  # reattaches the removed components, then restores links to them.
  var removed: HashSet[Obj]
  for c in selection:
    let obj = Obj(e.componentOf(c))
    removed.incl obj
    collectKids(obj, removed)
  for (client, _) in e.componentTree:
    let obj = Obj(client)
    if obj in removed: continue
    let ci = classOf(obj)
    if ci == nil: continue
    for prop in ci.propsOf:
      if prop.kind == pkObject and prop.stored and prop.get(obj).obj in removed:
        e.fDesigner.setProp(obj, prop.name, pvObject(nil))

proc installDesigner(e: UnitEditor) =
  let d = newFormDesigner(e.fBody, attachNow = false)
  d.canAcceptChild = proc(parent: Container, child: Control): bool =
    not e.isDataModule or child of NonVisualTile
  e.fDesigner = d
  d.componentOwner = e.fForm
  d.locked = e.fLocked
  d.onTabOrderModeChanged = proc(f: FormDesigner) =
    if e.onTabOrderModeChanged != nil: e.onTabOrderModeChanged(e)
  d.createControl = proc(className: string): Control =
    let ci = classByName(className)
    if ci == nil or ci.abstract or not ci.isControlClass: return nil
    try:
      let o = ci.createObject(nil, nil)
      if o == nil or not (o of Control): return nil
      Control(o).prepareForDesign()
      Control(o)
    except CatchableError: nil
  d.nameControl = proc(f: FormDesigner, c: Control, className: string): string =
    e.freshName(className)
  # nimvcl consumes designer shortcuts before menu actions. Ctrl+X always
  # attempts Delete after onCut, so veto that deletion if copying failed.
  var cutFailed = false
  d.onSelectionChanged = proc(f: FormDesigner, sel: seq[Control]) =
    cutFailed = false
    e.selectionChanged()
  d.onCopy = proc(f: FormDesigner, sel: seq[Control]) = discard e.copySelection()
  d.onPaste = proc(f: FormDesigner, target: Container) = discard e.paste()
  d.onCut = proc(f: FormDesigner, sel: seq[Control]) =
    cutFailed = not e.copySelection()
  d.onDeleting = proc(f: FormDesigner, sel: seq[Control], allow: var bool) =
    allow = not cutFailed and e.canDelete(sel)
    cutFailed = false
    if allow:
      f.beginGroup()
      e.clearIncomingLinks(sel)
  d.onModified = proc(f: FormDesigner) =
    e.touchDesign()
    e.syncNames()
    e.refreshInspector()
  d.onCreated = proc(f: FormDesigner, c: Control) =
    if not (c of Frame and Frame(c).isLinked):
      e.defaultCaption(c)
    e.touchDesign()
    e.syncNames()
  d.onDeleted = proc(f: FormDesigner, cs: seq[Control]) =
    f.endGroup()
    e.touchDesign()
    e.syncNames()
  d.onDoubleClick = proc(f: FormDesigner, c: Control) =
    let comp = e.componentOf(c)
    if comp == nil: return
    if isNestedLinkedDescendant(comp):
      e.say NestedLinkedReadOnlyMsg
      return
    let editor = case comp.className
      of "MainMenu", "PopupMenu": "items"
      of "ActionList": "actions"
      of "ImageList": "images"
      of "ToolBar": "buttons"
      of "PageControl": "pages"
      of "StatusBar": "panels"
      else: ""
    if editor.len > 0 and e.fInsp != nil:
      f.select(c)
      discard e.fInsp.openExtra(editor)
    else:
      e.openHandler(comp, defaultEvent(comp))
  d.attach()

proc buildDesign(e: UnitEditor, text: string, strict = true) =
  ## Builds the model form from `text` and the design surface for it. Raises
  ## `NfmError` (nothing is changed then); with `strict = false` what the
  ## loader cannot place (an override of something the ancestor no longer has)
  ## is skipped and reported through `onMessage`.
  let opt = newNfmOptions(strict = strict)
  opt.designMode = true
  e.project.ensureStandIns(text, e.project.nfmPathOf(e.fUnit))
  let form = loadNfmDesignRoot(text, nil, opt, e.project.nfmPathOf(e.fUnit))
  for w in opt.warnings: e.say w          # e.g. a picture that is not there
  inc e.fDesignGen
  e.fBusy = true
  defer: e.fBusy = false
  let frame = newPanel(e.fScroll, "", 16, 16, 100, 100)
  frame.borderStyle = pbSingle
  let title = DesignTitle()
  title.initPanel(frame)
  frame.insertControl title
  let body = DesignBody()
  body.initPanel(frame)
  frame.insertControl body
  body.borderStyle = pbNone
  body.name = "Parent"
  e.fFrame = frame
  e.fTitle = title
  e.fBody = body
  if e.fDesignerMenu != nil: e.fBody.popupMenu = e.fDesignerMenu
  e.fForm = form
  e.syncGeometry()
  # the designer resizes the design root: the form and the frame follow
  body.onResize = proc(s: Control) =
    if e.fForm == nil or e.fBody == nil: return
    let w = int(e.fBody.width)
    let h = int(e.fBody.height)
    if e.fForm of DataModule:
      let dm = DataModule(e.fForm)
      if w != int(dm.width) or h != int(dm.height):
        dm.width = float32(w)
        dm.height = float32(h)
        e.syncGeometry()
        e.touchDesign()
    elif e.fForm of Control:
      let ct = Control(e.fForm)
      if w != int(ct.width) or h != int(ct.height):
        ct.width = float32(w)
        ct.height = float32(h)
        e.syncGeometry()
        e.touchDesign()
  # tiles: menus and the components that are not controls
  var seen: HashSet[Obj]
  collectKids(Obj(form), seen)
  var comps: seq[Component]
  collectNonVisual(Component(form), seen, comps)
  var menus: seq[Component]
  if form of Container:
    let cont = Container(form)
    var kids = cont.children
    for c in kids:
      if c of MainMenu:
        menus.add c
        cont.removeControl c
      else:
        cont.removeControl(c, preserveAnchors = true)
        body.insertControl c
        for k in Anchor:
          let s = c.anchorSide(k)
          if s.control == Control(cont):
            discard c.setAnchorSide(k, Control(body), s.side, s.space)
  e.installDesigner()
  for m in menus: e.addTile(m, "MainMenu")
  for c in comps: e.addTile(c, c.className)
  title.onMouseDown = proc(s: Control, b: MouseButton, sh: ShiftState, x, y: float32) =
    if b == mbLeft and e.fDesigner != nil:
      e.fSplitCodeActive = false
      e.fDesigner.select(Control(e.fBody))
  e.syncNames()

proc stopCopyServices(o: Obj)

proc teardownDesign(e: UnitEditor) =
  e.previewPages.setLen(0)
  if e.fDesigner != nil or e.fForm != nil: inc e.fDesignGen
  if e.fDesigner != nil:
    e.fDesigner.clearUndo()
    e.fDesigner.detach()
    for t in e.tiles:
      if t.component of Timer: Timer(t.component).enabled = false
  if e.fBody != nil:
    stopCopyServices(Obj(e.fBody))
    e.fBody.popupMenu = nil
  if e.fFrame != nil: e.fFrame.free()
  # the hidden model form owns the non-visual components (action lists, menus,
  # image lists): free it like `releaseCopy` does, it has no window of its own
  if e.fForm != nil:
    stopCopyServices(Obj(e.fForm))
    try:
      if e.fForm of Control: Control(e.fForm).free()
      elif e.fForm of DataModule: DataModule(e.fForm).free()
    except CatchableError: discard
  e.fDesigner = nil
  e.fFrame = nil
  e.fBody = nil
  e.fTitle = nil
  e.fForm = nil
  e.fExtra = nil

proc dropAncestor(e: UnitEditor)

proc dispose*(e: UnitEditor) =
  ## Call when the editor is closed: the form's timers stop (they would keep
  ## firing, and keep the form alive, in the program-wide timer list).
  e.teardownDesign()
  e.dropAncestor()

# ---------------------------------------------------------------- inspector

proc objsOf(e: UnitEditor): seq[Obj] =
  ## What the Object Inspector shows: nothing while the text view is shown (it
  ## would edit a form that the text is about to replace).
  if e.textViewVisible: return
  for c in e.selection: result.add Obj(c)

proc refreshInspector(e: UnitEditor) =
  if e.fInsp == nil or e.fBusy: return
  e.fInsp.inspect(e.objsOf)

proc descendantProblem(e: UnitEditor, name: string): string =
  ## Why the component `name` cannot change or go: forms that inherit from this
  ## one use it ("" when none does).
  let (users, unreadable) = e.project.descendantDependencies(e.unitName, name, e.openDescendant)
  if users.len > 0:
    "`" & name & "` is used by " & users.join(", ") & ", which inherit from this form"
  elif unreadable.len > 0:
    "cannot check whether `" & name & "` is used by " & unreadable.join(", ") &
      ", which inherit from this form: its files cannot be read"
  else: ""

proc nameProblem(e: UnitEditor, c: Component, nw: string): string =
  ## Why `c` cannot be called `nw` ("" when it can).
  if c == Component(e.fForm): "rename the form from the project, not here"
  elif c.inherited: "`" & c.name & "` comes from the ancestor form or source frame and cannot be renamed here"
  elif not isValidIdent(nw): "`" & nw & "` is not a valid identifier"
  elif isReservedFieldName(nw): "`" & nw & "` is reserved (a field or property of Component, Control or Form)"
  elif e.nameTaken(nw, c): "the name `" & nw & "` is already used"
  else: e.descendantProblem(c.name)

proc renameKeptRefs(e: UnitEditor, old, nw: string) =
  ## A property only a user's class has that names the renamed component. The
  ## form file does not tell a component from an enum value, so it is said.
  var changed: seq[string] = @[]
  e.walkNames(proc(c: Component) =
    for kept in keptProps(Obj(c)):
      if kept.value.kind == nvIdent and kept.value.text == old and
         not isEvent(c.className, kept.name):
        var p = kept
        p.value.text = nw
        keepProp(Obj(c), p)
        changed.add c.name & "." & kept.name)
  if changed.len > 0:
    e.say "Renamed " & old & " to " & nw & ", also in " & changed.join(", ")

proc applyRename(e: UnitEditor, c: Component) =
  let old = e.fNames.getOrDefault(c, "")
  let nw = c.name
  if old == nw: return
  if old.len > 0:
    e.setCodeText(renameComponentRefs(e.codeOf, old, nw, e.fUnit.formType, e.unitName))
    e.renameKeptRefs(old, nw)
  e.fNames[c] = nw
  if e.onStructureChanged != nil: e.onStructureChanged(e)
  let t = e.tileOf(c)
  if t != nil: t.name = nw
  if c of Control: Control(c).invalidate()

proc handlerUsed(e: UnitEditor, name: string, but: Component, butEvent: string): bool =
  ## Whether an event other than `but.butEvent` is bound to the handler `name`.
  var hit = false
  e.walkNames(proc(c: Component) =
    for (ev, h) in c.handlerNames:
      if h == name and not (c == but and ev == butEvent): hit = true
    for (_, value) in unknownProps(Obj(c)):      # events of a user's class
      if sameIdent(value, name): hit = true)
  hit

proc propertyChanged(e: UnitEditor, target: Obj, prop: string, oldHandler = "") =
  if not (target of Component): return
  let c = Component(target)
  if prop == "name":
    e.applyRename(c)
  elif isEvent(c.className, prop):
    # a handler named by hand: its proc follows the new name (as Delphi renames
    # it) when nothing else uses the old one, else a stub is made
    let h = handlerNameOf(target, prop)
    let old = oldHandler
    if h.len > 0 and not hasProc(e.codeOf, h):
      if old.len > 0 and old != h and hasProc(e.codeOf, old) and not e.handlerUsed(old, c, prop):
        e.setCodeText(renameHandler(e.codeOf, old, h))
      else:
        discard e.createHandler(c, prop, h)
  if c == Component(e.fForm): e.syncGeometry()
  e.touchDesign()
  if e.fDesigner != nil: e.fDesigner.refresh()
  if e.fInsp != nil: e.fInsp.refresh()
  if c of Control and not (c of Form): Control(c).invalidate()

# ------------------------------------------------------ inherited values

proc findNamed(root: Obj, name: string, seen: var HashSet[Obj]): Obj =
  if root == nil or seen.containsOrIncl(root): return nil
  if name.len > 0 and objectName(root) == name: return root
  for k in kidsOf(root):
    result = findNamed(k, name, seen)
    if result != nil: return
  if root of Component:
    for x in Component(root).components:
      result = findNamed(Obj(x), name, seen)
      if result != nil: return

proc findNamed(root: Obj, name: string): Obj =
  var seen: HashSet[Obj]
  findNamed(root, name, seen)

proc stopCopyServices(o: Obj) =
  var seen: HashSet[Obj]
  proc stop(x: Obj) =
    if x == nil or seen.containsOrIncl(x): return
    if x of Timer: Timer(x).enabled = false
    elif x of Component: Component(x).prepareForDesign()
    for k in kidsOf(x): stop(k)
    if x of Component:
      for c in Component(x).components: stop(Obj(c))
  stop(o)

proc releaseCopy(o: Obj) =
  ## Frees a form, frame, or data module that was only built to be read
  ## (its timers and actions must not stay registered).
  stopCopyServices(o)
  try:
    if o of Control: Control(o).free()
    elif o of DataModule: DataModule(o).free()
    elif o of Component: Component(o).releaseResources()
  except CatchableError: discard

proc dropAncestor(e: UnitEditor) =
  if e.fAnc != nil: releaseCopy e.fAnc
  e.fAnc = nil
  e.fAncStamp = ""

proc ancestorCopy(e: UnitEditor, recheckAfter = 0.0): Obj =
  ## A read-only copy of the ancestor's form, as its file says now (nil when the
  ## form does not inherit or the file cannot be read). It is kept for as long
  ## as the ancestor file is unchanged (path, size, time), so repeated checks do
  ## not load the form again; never change or free it. The file is looked at
  ## again unless the last look was less than `recheckAfter` seconds ago (the
  ## Object Inspector asks once per row).
  if recheckAfter > 0 and e.fAnc != nil and epochTime() - e.fAncChecked < recheckAfter:
    return e.fAnc
  if e.fForm == nil or e.fForm.ancestorPath.len == 0:
    e.dropAncestor()
    return nil
  let path = e.fForm.ancestorPath
  let fs = fileStamp(path)
  if fs.len == 0:
    e.dropAncestor()
    return nil
  # built again after a design: it may stand in for a changed class
  let stamp = path & "|" & fs & "|" & $e.fDesignGen
  e.fAncChecked = epochTime()
  if e.fAnc != nil and stamp == e.fAncStamp: return e.fAnc
  e.dropAncestor()
  try:
    let opt = newNfmOptions(strict = false)
    opt.designMode = true
    e.project.ensureStandInsOfFile(path)
    e.fAnc = loadNfmFile(path, nil, opt)
    e.fAncStamp = stamp
  except CatchableError: discard
  e.fAnc

proc linkedCounterpart(c: Component): Obj =
  ## The source-frame counterpart of a linked `Frame` instance or one of its
  ## directly overridable children (nil for ordinary components and for nested
  ## linked-frame descendants, which are read-only in the host).
  if c == nil or isNestedLinkedDescendant(c): return nil
  let parentLf = parentLinkedFrame(c)
  if parentLf != nil:
    if parentLf.sourceDefaults != nil:
      for (cur, orig) in parentLf.sourceChildren:
        if cur == c: return Obj(orig)
    return nil
  if c of Frame and Frame(c).sourceDefaults != nil:
    return Obj(Frame(c).sourceDefaults)
  nil

proc counterpart(e: UnitEditor, c: Component, recheckAfter = 0.0): Obj =
  ## The reference object that `c` inherits from (its source frame snapshot for
  ## a linked Frame instance or child, else the ancestor form's counterpart).
  if c == nil or isNestedLinkedDescendant(c): return nil
  let lo = linkedCounterpart(c)
  if lo != nil: return lo
  let anc = e.ancestorCopy(recheckAfter)
  if anc == nil: return nil
  result = if c == Component(e.fForm): anc
           elif c.inherited: findNamed(anc, c.name)
           else: nil
  # a stand-in whose base changed in between: its properties do not fit
  if result != nil and classOf(result) != nil and classOf(result).isStandIn and
     classOf(result).parent != classOf(Obj(c)).parent:
    result = nil

proc isRevertibleTarget(e: UnitEditor, c: Component): bool =
  if c == nil or isNestedLinkedDescendant(c): return false
  c == Component(e.fForm) or c.inherited or
    (c of Frame and Frame(c).sourceDefaults != nil)

proc sameValue(e: UnitEditor, info: PropInfo, a, b: Obj): bool =
  try:
    if info.kind == pkEvent: return handlerNameOf(a, info.name) == handlerNameOf(b, info.name)
    # a value that follows the parent (parentColor, parentFont) is "not set": two
    # of those are the same, whatever the parents make of it
    if isDefault(a, info) and isDefault(b, info): return true
    if info.kind == pkFont:                  # no text form: compare the fonts
      return info.get(a).font == info.get(b).font
    if info.kind == pkObject:
      let va = info.get(a).obj
      let vb = info.get(b).obj
      if va == nil and vb == nil: return true
      if va == nil or vb == nil: return false
      if a of Component:
        let lf = parentLinkedFrame(Component(a))
        if lf != nil and lf.sourceDefaults != nil:
          let aIsFrameRoot = va == Obj(lf)
          let bIsFrameRoot = vb == Obj(lf.sourceDefaults)
          if aIsFrameRoot and bIsFrameRoot: return true
          if aIsFrameRoot != bIsFrameRoot: return false
      let aIsFormRoot = va == Obj(e.fBody) or va == Obj(e.fForm)
      let bIsAncRoot = e.fAnc != nil and vb == e.fAnc
      if aIsFormRoot and bIsAncRoot: return true
      if aIsFormRoot != bIsAncRoot: return false
      return objectName(va) == objectName(vb)
    let x = toNfmValue(info, info.get(a))
    let y = toNfmValue(info, info.get(b))
    x.kind == y.kind and x.text == y.text and x.items == y.items
  except PropError:
    true                       # no text form: not something a form file records

proc revertible(info: PropInfo): bool =
  info != nil and info.name != "name" and info.kind != pkCollection and info.stored

proc canRevert*(e: UnitEditor, c: Component, prop: string, recheckAfter = 0.0): bool =
  ## Whether the property differs from what the ancestor form or source frame
  ## says (and can be put back). False for a component of this form's own and
  ## for an unknown property.
  if not e.isRevertibleTarget(c): return false
  let ci = classOf(Obj(c))
  let info = if ci == nil: nil else: ci.findProp(prop)
  if not info.revertible: return false
  let o = e.counterpart(c, recheckAfter)
  o != nil and not e.sameValue(info, Obj(c), o)

proc overridden*(e: UnitEditor, prop: string): bool =
  ## The single selected inherited or linked-frame component's property differs
  ## from its ancestor or source frame (what the Object Inspector draws bold).
  let sel = e.selection
  sel.len == 1 and e.canRevert(sel[0], prop, 0.25)  # one stat per refresh, not per row

proc refreshAfterRevert(e: UnitEditor, c: Component) =
  if c == Component(e.fForm): e.syncGeometry()
  e.touchDesign()
  if e.fDesigner != nil: e.fDesigner.refresh()
  if e.fInsp != nil: e.fInsp.refresh()
  if c of Control and not (c of Form): Control(c).invalidate()
  e.syncNames()

proc putBack(e: UnitEditor, info: PropInfo, c: Component, o: Obj): bool =
  ## Sets the property of `c` to the value `o` (its ancestor's object) has.
  try:
    case info.kind
    of pkEvent:
      info.set(Obj(c), pvEvent(handlerNameOf(o, info.name)))
      let i = c.handlerOverrides.find(info.name)
      if i >= 0: c.handlerOverrides.delete i
    of pkObject:
      let v = info.get(o)
      if v.obj == nil: info.set(Obj(c), pvObject(nil))
      else:
        # a reference to another component: the same one of this frame or form
        var t: Obj = nil
        let lf = parentLinkedFrame(c)
        if lf != nil and lf.sourceDefaults != nil and v.obj == Obj(lf.sourceDefaults):
          t = Obj(lf)
        elif e.fAnc != nil and v.obj == e.fAnc:
          t = if c of Control and Control(c).parent == Container(e.fBody): Obj(e.fBody)
              else: Obj(e.fForm)
        if t == nil:
          let name = objectName(v.obj)
          if name.len > 0:
            var seen = initHashSet[Obj]()
            if lf != nil: t = findNamed(Obj(lf), name, seen)
            if t == nil:
              seen.clear()
              for k in kidsOf(Obj(e.fBody)):
                t = findNamed(k, name, seen)
                if t != nil: break
            if t == nil:
              for tile in e.tiles:
                t = findNamed(Obj(tile.component), name)
                if t != nil: break
        if t == nil: return false
        info.set(Obj(c), pvObject(t))
    else:
      info.set(Obj(c), info.get(o))
      # setting an own value ends the inheritance (parentColor, parentFont):
      # restore the flag as the ancestor has it, so the parent is followed again
      let base = if '.' in info.name: info.name[0 ..< info.name.find('.')] else: info.name
      let ci = classOf(Obj(c))
      let bp = if ci == nil: nil else: ci.findProp(base)
      if bp != nil and bp.defaultWhen.len > 0:
        let flag = ci.findProp(bp.defaultWhen)
        if flag != nil:
          flag.set(Obj(c), flag.get(o))
          forgetStored(Obj(c), flag.name)
    # a stand-in would keep writing what the designer once set
    forgetStored(Obj(c), info.name)
    true
  except PropError:
    false

proc revertProperty*(e: UnitEditor, c: Component, prop: string): bool {.discardable.} =
  ## Revert to Inherited for one property: sets it to what the ancestor form or
  ## source frame says, so it leaves this form's form file. False when it
  ## already is that, or cannot be put back.
  if not e.canRevert(c, prop): return false
  let o = e.counterpart(c)
  if o == nil: return false
  let info = classOf(Obj(c)).findProp(prop)
  if not e.putBack(info, c, o): return false
  e.refreshAfterRevert(c)
  true

proc revertComponent*(e: UnitEditor, c: Component): int =
  ## Revert to Inherited for a whole component: every property that differs from
  ## the ancestor's or source frame's is put back (its position among the tiles
  ## too). Returns how many were.
  if not e.isRevertibleTarget(c): return 0
  let o = e.counterpart(c)
  if o == nil: return 0
  let ci = classOf(Obj(c))
  if ci == nil: return 0
  for info in ci.propsOf:
    if not info.revertible or e.sameValue(info, Obj(c), o): continue
    if info.name in ["left", "top"] and c == Component(e.fForm): continue
    if e.putBack(info, c, o): inc result
  let oc = Component(o)
  if (c.designLeft != oc.designLeft or c.designTop != oc.designTop) and c != Component(e.fForm):
    c.designLeft = oc.designLeft
    c.designTop = oc.designTop
    # the tile and the model move together: the designer copies the tile's place
    # back into the component when it refreshes
    let t = e.tileOf(c)
    if t != nil: t.setBounds(float32(oc.designLeft), float32(oc.designTop), t.width, t.height)
    inc result
  if result > 0: e.refreshAfterRevert(c)

proc canRevertComponent*(e: UnitEditor, c: Component, recheckAfter = 0.25): bool =
  ## Whether `c` is from the ancestor form or a source frame and has something
  ## to put back.
  if not e.isRevertibleTarget(c): return false
  let o = e.counterpart(c, recheckAfter)
  let ci = classOf(Obj(c))
  if o == nil or ci == nil: return false
  for info in ci.propsOf:
    if not info.revertible or e.sameValue(info, Obj(c), o): continue
    if info.name in ["left", "top"] and c == Component(e.fForm): continue
    return true
  let oc = Component(o)
  c != Component(e.fForm) and (c.designLeft != oc.designLeft or c.designTop != oc.designTop)

proc itemAdded(e: UnitEditor, parent, item: Obj) =
  ## A collection editor made `item` (a menu item, a page, a column...): it
  ## gets a name (when it is a component) and a caption.
  let ci = classOf(item)
  if item of Component:
    let c = Component(item)
    c.name = e.freshName(if ci != nil: ci.name else: "Item")
    if ci != nil and ci.name in ["MenuItem", "TabSheet", "Action"]:
      let p = ci.findProp("caption")
      if p != nil: p.set(item, pvString(c.name))
  elif ci != nil and ci.name in ["ListColumn", "TreeColumn"]:
    let p = ci.findProp("caption")
    if p != nil: p.set(item, pvString("Column" & $(kidsOf(parent).len)))
  e.syncNames()

proc propHost*(e: UnitEditor): PropEditorHost =
  ## What the Object Inspector's "..." editors work with: pictures are stored
  ## relative to the form file and copied into the project's `images/` folder when
  ## they come from elsewhere. (Tests replace `runModal` to drive the dialogs.)
  if e.fHost == nil:
    let h = newPropEditorHost()
    h.onChanged = proc(t: Obj, prop: string) = e.propertyChanged(t, prop)
    h.onItemAdded = proc(parent, item: Obj) = e.itemAdded(parent, item)
    h.onItemRemoved = proc(parent, item: Obj) =
      if item of Component and e.fDesigner != nil:
        e.syncNames()
        e.fDesigner.refresh()
    e.fHost = h
  e.fHost.baseDir = e.nfmDir
  e.fHost.imagesDir = e.project.dir() / "images"
  e.fHost

proc remapImages(e: UnitEditor, images: ImageList, before, after: seq[Image]) =
  ## Run inside the inspector's edit group, never during undo or redo.
  var indexes: seq[int]
  var changed = false
  for i, image in before:
    let j = if i < after.len and after[i] == image: i else: after.find(image)
    indexes.add j
    if j != i: changed = true
  if not changed: return
  # Gather before writing. An action can update several clients at once.
  var edits: seq[tuple[obj: Obj, prop: string, value: PropValue]]
  for (client, _) in e.componentTree:
    let o = Obj(client)
    if client of ListView:
      let view = ListView(client)
      if images != view.smallImages and images != view.largeImages: continue
      if view.smallImages != nil and view.largeImages != nil and
         view.smallImages != view.largeImages:
        e.say "Check image indexes on " & view.name & " because it uses separate small and large lists."
        continue
    elif linkedImageList(o) != images: continue
    let ci = classOf(o)
    if ci == nil: continue
    for name in ["imageIndex", "itemImages", "itemSelectedImages"]:
      let prop = ci.findProp(name)
      if prop == nil: continue
      let v = prop.get(o)
      if v.kind == pkInt and v.i in 0 ..< indexes.len and indexes[v.i] != v.i:
        edits.add (o, name, pvInt(indexes[v.i]))
      elif v.kind == pkStrings:
        var lines = v.strs
        for line in lines.mitems:
          let i = parseInt(line)
          if i in 0 ..< indexes.len: line = $indexes[i]
        if lines != v.strs: edits.add (o, name, pvStrings(lines))
  for edit in edits:
    e.fDesigner.setProp(edit.obj, edit.prop, edit.value)

proc bindInspector*(e: UnitEditor, insp: ObjectInspector) =
  ## While bound, `insp` shows the selection of this editor and its edits
  ## apply to the designed form.
  if insp == nil: return
  if e.isExternal:                # nothing to inspect in a read-only file
    insp.inspect(newSeq[Obj]())
    return
  e.fInsp = insp
  insp.isOverridden = proc(prop: string): bool = e.overridden(prop)
  insp.onPropertyChanging = proc(s: Control, t: Obj, prop: string, v: PropValue,
                                 accept: var bool, message: var string) =
    if t of Component and isNestedLinkedDescendant(Component(t)):
      accept = false
      message = NestedLinkedReadOnlyMsg
      return
    if prop == "name" and t of Component and v.kind == pkString:
      message = e.nameProblem(Component(t), v.s)
      accept = message.len == 0
  # edits go through the designer (undoable); it reports every change, undo
  # and redo included, with the old value (the old handler name of an event)
  insp.designer = e.fDesigner
  if e.fDesigner != nil:
    insp.onPropertyChangedEx = proc(s: Control, t: Obj, prop: string, oldValue, newValue: PropValue) =
      if t of ImageList and prop == "images" and newValue.kind == pkImages:
        e.remapImages(ImageList(t), oldValue.imgs, newValue.imgs)
    e.fDesigner.onPropertyChanged = proc(f: FormDesigner, t: Obj, prop: string,
                                         oldValue, newValue: PropValue) =
      e.propertyChanged(t, prop, if oldValue.kind == pkEvent: oldValue.handler else: "")
  else:
    insp.onPropertyChangedEx = proc(s: Control, t: Obj, prop: string, oldValue, newValue: PropValue) =
      e.propertyChanged(t, prop, if oldValue.kind == pkEvent: oldValue.handler else: "")
  insp.onCreateHandler = proc(s: Control, t: Obj, event: string): string =
    if not (t of Component): return ""
    let c = Component(t)
    if isNestedLinkedDescendant(c):
      e.say NestedLinkedReadOnlyMsg
      return ""
    let h = e.handlerNameFor(c, event)
    let r = e.createHandler(c, event, h)
    e.touchDesign()
    e.revealCode()
    e.fCode.gotoLine(r.line, r.col)
    h
  insp.onGetHandlers = proc(s: Control, t: Obj, event: string): seq[string] =
    handlerNames(e.codeOf, e.fUnit.formType)
  insp.knownHandlers = @[]
  attachEditors(insp, e.propHost)
  let baseExtra = insp.onEditExtra
  if baseExtra != nil:
    insp.onEditExtra = proc(s: Control, t: Obj, prop: string) =
      if t of Component and isNestedLinkedDescendant(Component(t)):
        e.say NestedLinkedReadOnlyMsg
        return
      baseExtra(s, t, prop)
  insp.onGetChoices = proc(s: Control, t: Obj, prop: string): seq[Obj] =
    ## the components of the designed form (the design surface sits inside the
    ## IDE window, so walking up from the target would find the IDE's own)
    result = @[]
    var anchorKind = akLeft
    var isAnchorCtrl = false
    case prop
    of "anchorLeftControl":
      anchorKind = akLeft; isAnchorCtrl = true
    of "anchorTopControl":
      anchorKind = akTop; isAnchorCtrl = true
    of "anchorRightControl":
      anchorKind = akRight; isAnchorCtrl = true
    of "anchorBottomControl":
      anchorKind = akBottom; isAnchorCtrl = true
    else: discard
    if isAnchorCtrl:
      if t of Control and Obj(t) != Obj(e.fBody) and Obj(t) != Obj(e.fForm):
        for target in validAnchorTargets(Control(t), anchorKind):
          result.add Obj(target)
      return
    for (c, _) in e.componentTree:
      if c != Component(e.fForm): result.add Obj(c)
  e.refreshInspector()

proc unbindInspector*(e: UnitEditor) =
  let insp = e.fInsp
  if insp == nil: return
  e.fInsp = nil
  insp.onPropertyChanging = nil
  insp.onPropertyChangedEx = nil
  insp.designer = nil
  if e.fDesigner != nil: e.fDesigner.onPropertyChanged = nil
  insp.onCreateHandler = nil
  insp.onGetHandlers = nil
  insp.onEditExtra = nil
  insp.onGetChoices = nil
  insp.isOverridden = nil
  insp.inspect(newSeq[Obj]())

proc inBody(e: UnitEditor, c: Control): bool =
  var p = c.parent
  while p != nil and p != Container(e.fBody): p = p.parent
  p != nil

proc selectComponent*(e: UnitEditor, c: Component) =
  if e.fDesigner == nil or c == nil: return
  e.fExtra = nil
  if c == Component(e.fForm) or c == Component(e.fBody):
    e.fDesigner.select(Control(e.fBody))
  elif e.tileOf(c) != nil:
    e.fDesigner.select(Control(e.tileOf(c)))
  elif c of Control and e.inBody(Control(c)):
    e.fDesigner.select(Control(c))
  else:
    # something the designer does not show (a menu item, a column): inspect it
    e.fDesigner.clearSelection()
    e.fExtra = c
    e.refreshInspector()
    if e.onSelectionChanged != nil: e.onSelectionChanged(e)

# ------------------------------------------------------------- creating things

proc beginCreate*(e: UnitEditor, className: string) =
  ## The next click or drag on the form creates a `className` (a control).
  ## A non-visual class (`Timer`, `ImageList`, ...) is added at once as a tile.
  if e.fDesigner == nil: return
  let ci = classByName(className)
  if ci == nil: return
  if e.isDataModule and ci.isControlClass:
    e.say DataModuleOnlyMsg
    return
  if ci.isControlClass and ci.name != "MainMenu":
    e.revealDesigner()
    e.fDesigner.beginCreate(className)
  elif ci.isNonVisualClass or ci.name == "MainMenu":     # a main menu is a tile too
    e.revealDesigner()
    var o: Obj
    try: o = ci.createObject(Component(e.fForm), nil)
    except CatchableError as ex:
      e.say ex.msg
      return
    if o == nil or not (o of Component): return
    let c = Component(o)
    if c.owner == nil: Component(e.fForm).insertComponent(c)
    c.name = e.freshName(className)
    c.prepareForDesign()
    if c of MainMenu and e.fForm of Form and Form(e.fForm).menu == nil:
      Form(e.fForm).menu = MainMenu(c)
      Form(e.fForm).removeControl(Control(c))
    e.addTile(c, className)
    e.fDesigner.select(Control(e.tileOf(c)))
    e.syncNames()
    e.touchDesign()

# ------------------------------------------------------------------ clipboard

proc topSelected(e: UnitEditor): seq[Control] =
  for c in e.fDesigner.selection:
    if c != Control(e.fBody) and not (c of NonVisualTile): result.add c

proc setOrReplaceProp(n: NfmNode, name: string, value: NfmValue) =
  for p in n.props.mitems:
    if p.name == name:
      p.value = value
      return
  n.props.add NfmProp(name: name, value: value)

proc stripOverrideEvents(o: NfmNode) =
  var kept: seq[NfmProp] = @[]
  for p in o.props:
    if not isEvent(o.className, p.name): kept.add p
  o.props = kept
  for sub in o.overrides:
    stripOverrideEvents(sub)

proc canCopySelection*(e: UnitEditor): bool =
  ## True when `copySelection` accepts the current designer selection (only
  ## non-root visual controls; tiles and the form itself are refused).
  if e == nil or e.fDesigner == nil: return false
  let sel = e.topSelected
  sel.len > 0 and sel.len == e.fDesigner.selection.len

proc copySelection*(e: UnitEditor): bool {.discardable.} =
  ## Puts the selected controls (with their children) on the clipboard as
  ## form file text. Tiles and the form itself are not copied.
  if not e.canCopySelection(): return false
  let sel = e.topSelected
  let root = newNfmNode("nvclipboard", "Panel")
  var references: seq[Obj]
  for (comp, _) in e.componentTree: references.add Obj(comp)
  for c in sel:
    let n = objectToNfmNode(Obj(c), references = references)
    if n != nil:
      if c.parent == Container(e.fBody):
        for k in Anchor:
          if c.anchorSide(k).control == Control(e.fBody):
            setOrReplaceProp(n, AnchorControlProps[k], nfmIdent("nvclipboard"))
      root.children.add n
  if root.children.len != sel.len: return false
  let clip = writeNifForm(root)
  Application.clipboard = clip
  if Application.clipboard.normEol != clip.normEol:
    e.say "Could not copy the selected controls"
    return false
  e.fPasteCount = 0
  true

proc canDelete(e: UnitEditor, selection: seq[Control]): bool =
  proc collect(o: Obj, into: var seq[Component]) =
    for k in kidsOf(o):
      if k of Component:
        into.add Component(k)
        collect(k, into)
  proc subtree(c: Component): seq[Component] =
    ## `c` and every component below it.
    result.add c
    collect(Obj(c), result)
  proc target(c: Control): Component =
    ## what a selected design control stands for: a tile's component (a menu,
    ## an action list...), whose items are its children, else the control
    if c of NonVisualTile: e.componentOf(c) else: Component(c)
  for c in selection:
    let t = target(c)
    if t == nil: continue
    if c.inherited or t.inherited:
      e.say "`" & t.name & "` comes from the ancestor form or source frame and cannot be deleted"
      return false
    if not (t of Frame and Frame(t).isLinked):
      for k in subtree(t):
        if k != t and k.inherited:
          e.say "`" & k.name & "` comes from the ancestor form or source frame and cannot be deleted"
          return false
  for c in selection:
    let t = target(c)
    if t == nil: continue
    for k in subtree(t):
      let problem = e.descendantProblem(k.name)
      if problem.len > 0:
        e.say problem
        return false
  true

proc deleteSelection*(e: UnitEditor): bool {.discardable.} =
  ## Both menu and keyboard deletion pass through the designer's onDeleting.
  e.fDesigner != nil and e.fDesigner.deleteSelection()

proc cutSelection*(e: UnitEditor): bool {.discardable.} =
  if e.copySelection(): e.deleteSelection() else: false

proc pasteText*(e: UnitEditor, clip: string): bool {.discardable.} =
  ## Pastes the controls of the clip `clip` (form file text from `copySelection`;
  ## a system clipboard may have turned its "\n" into "\r\n")
  ## into the selected container (else the form): names that are taken get a
  ## new one, the copies move by the grid. Other text pastes nothing.
  if e.fDesigner == nil: return false
  let text = clip.normEol
  if not text.startsWith(ClipMark): return false
  var root: NfmNode
  try: root = parseNifForm(text)
  except CatchableError: return false
  e.project.ensureStandIns(root, e.project.nfmPathOf(e.fUnit))   # copied from another form
  # new names for everything that collides, references follow
  var renamed = initTable[string, string]()
  var dupNodes = initHashSet[string]()   # new names of duplicated (not cut-and-pasted) controls
  var taken = initHashSet[string]()
  for top in root.children:
    for n in walk(top):
      if n.name.len > 0 and (e.nameTaken(n.name) or n.name.styleKey in taken):
        let fresh = e.freshName(n.className, taken)
        renamed[n.name] = fresh
        n.name = fresh
        dupNodes.incl fresh
      if n.name.len > 0: taken.incl n.name.styleKey
  for top in root.children:
    for n in walk(top):
      if n.name in dupNodes:
        # A duplicated copy gets fresh event handlers instead of hijacking the original's.
        var kept: seq[NfmProp] = @[]
        for p in n.props:
          if not isEvent(n.className, p.name): kept.add p
        n.props = kept
        for ov in n.overrides:
          stripOverrideEvents(ov)
      let ci = classByName(n.className)
      for p in n.props.mitems:
        if p.value.kind == nvIdent and p.value.text in renamed:
          let info = if ci == nil: nil else: ci.findProp(p.name)
          if (info != nil and info.kind == pkObject) or     # not an enum value of that name
             (info == nil and ci.isStandIn and not isEvent(n.className, p.name)):
            p.value.text = renamed[p.value.text]
    if e.fForm != nil and e.fForm.name.len > 0:
      for p in top.props.mitems:
        if p.value.kind == nvIdent and p.name in AnchorControlProps and
           p.value.text == e.fForm.name:
          p.value.text = "nvclipboard"
  var tmp: Obj
  let popt = newNfmOptions(strict = true)
  popt.designMode = true
  for (comp, _) in e.componentTree:
    if comp.name.len > 0: popt.referenceObjects[comp.name] = Obj(comp)
  popt.baseDir = e.nfmDir
  try: tmp = buildNfm(root, Component(e.fForm), popt)
  except CatchableError as ex:
    e.say "cannot paste: " & ex.msg
    return false
  if tmp == nil: return false
  defer:
    if tmp of Component: Component(e.fForm).removeComponent(Component(tmp))
    if tmp of Control: Control(tmp).free()
  if not (tmp of Container): return false
  inc e.fPasteCount
  let off = max(e.fDesigner.grid, 8) * float32(e.fPasteCount)
  var added: seq[Control]
  proc pasteTargetFor(c: Control): Container =
    result = e.fDesigner.targetContainer(c)
    if result != nil: return
    let pri = e.fDesigner.primary
    if pri == nil or enclosingLinkedFrame(pri) == nil: return nil
    var p = enclosingLinkedFrame(pri).parent
    while p != nil:
      if enclosingLinkedFrame(Control(p)) == nil and e.fDesigner.canAccept(p, c):
        return p
      if p == Container(e.fBody): break
      p = p.parent
    result = nil
  let pasted = Container(tmp).children
  for c in pasted:
    if pasteTargetFor(c) == nil:
      if e.isDataModule: e.say DataModuleOnlyMsg
      else: e.say "Place dock panels directly inside a DockSite and other controls inside its panels."
      return false
  if pasted.len == 0: return false
  let target = pasteTargetFor(pasted[0])
  for c in pasted:
    if not e.fDesigner.canAccept(target, c): return false
  type PasteAnchorSnap = object
    ctrl: Control
    anchors: set[Anchor]
    sides: array[Anchor, tuple[target: Control, side: AnchorSideRef, space: float32]]
  var anchorSnaps: seq[PasteAnchorSnap] = @[]
  for c in pasted:
    var snap = PasteAnchorSnap(ctrl: c, anchors: c.anchors)
    for k in Anchor:
      let s = c.anchorSide(k)
      let tgt = if s.control == Control(tmp): Control(target) else: s.control
      snap.sides[k] = (tgt, s.side, s.space)
    anchorSnaps.add snap
  e.fDesigner.beginGroup()
  defer: e.fDesigner.endGroup()
  for c in pasted:
    if c.align == alNone: c.setBounds(c.left + off, c.top + off, c.width, c.height)
    Component(e.fForm).insertComponent(c)
    var cn = classOf(Obj(c))
    e.fDesigner.insertNew(target, c, if cn != nil: cn.name else: "")
    added.add c
  for snap in anchorSnaps:
    snap.ctrl.anchors = snap.anchors
    for k in Anchor:
      let s = snap.sides[k]
      if s.target != nil or s.side != asrTop or s.space != 0'f32:
        discard snap.ctrl.setAnchorSide(k, s.target, s.side, s.space)
  if added.len > 0: e.fDesigner.select(added)
  e.syncNames()
  e.touchDesign()
  true

proc designNode(e: UnitEditor): NfmNode
proc designNfm(e: UnitEditor): string
proc syncImportsFrom(e: UnitEditor, nfm: string)

proc insertLinkedFrame*(e: UnitEditor, frameUnit: ProjectUnit): bool =
  ## Inserts a live-linked instance of `frameUnit` onto the designed form.
  if not e.hasDesigner or e.project == nil or not e.project.isFrame(frameUnit):
    return false
  if e.isDataModule:
    e.say DataModuleOnlyMsg
    return false
  if frameUnit.name == e.unitName:
    e.say "A frame cannot contain an instance of itself."
    return false
  let target = e.fDesigner.targetContainerFor("Frame")
  let host = if target != nil: target else: Container(e.fBody)
  if not e.fDesigner.canAcceptClass(host, "Frame"):
    e.say "Select a container that can hold a frame."
    return false
  let rel = relPosix(e.project.nfmPathOf(frameUnit), e.nfmDir)
  let baseName = if frameUnit.formType.len > 0: frameUnit.formType else: "Frame"
  let name = e.freshName(baseName)
  let opt = newNfmOptions(strict = true)
  opt.designMode = true
  var inst: Frame = nil
  try:
    e.project.ensureStandInsOfFile(e.project.nfmPathOf(frameUnit))
    inst = loadLinkedFrame(rel, e.project.nfmPathOf(e.fUnit), name, nil, nil, opt)
  except CatchableError as ex:
    e.say "Cannot insert frame " & frameUnit.name & ": " & ex.msg
    return false
  if not e.fDesigner.insertNew(host, inst, "Frame"):
    inst.free()
    e.say "Select a container that can hold a frame."
    return false
  e.syncNames()
  e.touchDesign()
  let nfm = e.designNfm
  if nfm.len > 0: e.syncImportsFrom(nfm)
  true

proc detachSubtreeFrames(o: Obj, saved: var seq[tuple[fr: Frame, defaults: Frame]]) =
  if o == nil: return
  if o of Frame:
    let fr = Frame(o)
    if fr.sourceDefaults != nil:
      saved.add (fr, fr.sourceDefaults)
      fr.sourceDefaults = nil
  for k in kidsOf(o):
    detachSubtreeFrames(k, saved)

proc insertFrameCopy*(e, source: UnitEditor, frame: Frame): bool =
  ## Copy a frame's layout and internal links as a detached, independent frame
  ## (works for open Frame unit roots, inline Frames, and live-linked Frame
  ## instances). Event handlers and references outside the frame belong to its
  ## source form.
  if not e.hasDesigner or not source.hasDesigner or frame == nil or
     e.isDataModule or e.project != source.project: return false
  let isSourceRoot = source.fForm != nil and Obj(frame) == Obj(source.fForm)
  if not isSourceRoot and not source.fBody.isAncestorOf(frame): return false
  var savedFrames: seq[tuple[fr: Frame, defaults: Frame]] = @[]
  var savedAncPath = ""
  var clearedAnc = false
  if isSourceRoot:
    detachSubtreeFrames(Obj(source.fBody), savedFrames)
    if source.fForm.ancestorPath.len > 0:
      savedAncPath = source.fForm.ancestorPath
      source.fForm.ancestorPath = ""
      clearedAnc = true
  else:
    detachSubtreeFrames(Obj(frame), savedFrames)
  defer:
    if clearedAnc: source.fForm.ancestorPath = savedAncPath
    for (fr, defs) in savedFrames:
      fr.sourceDefaults = defs
  let root = newNfmNode("nvclipboard", "Panel")
  let node = if isSourceRoot: source.designNode() else: objectToNfmNode(Obj(frame))
  if node == nil: return false
  node.frameSource = ""
  node.inherited = false
  node.ancestor = ""
  node.className = "Frame"
  node.overrides.setLen(0)
  root.children.add node
  proc relativeImage(path: string): string =
    if path.len == 0 or path.isAbsolute or source.nfmDir == e.nfmDir: return path
    relPosix(source.nfmDir / path, e.nfmDir)
  for n in walk(node):
    let ci = classByName(n.className)
    if ci == nil: return false
    n.frameSource = ""
    n.inherited = false
    n.overrides.setLen(0)
    var props: seq[NfmProp]
    for p in n.props:
      let info = ci.findProp(p.name)
      if isEvent(n.className, p.name): continue
      var copy = p
      if info != nil and info.kind == pkImage:
        copy.value.text = relativeImage(copy.value.text)
      elif info != nil and info.kind == pkImages:
        for path in copy.value.items.mitems: path = relativeImage(path)
      props.add copy
    n.props = props
  e.pasteText(writeNifForm(root))

proc paste*(e: UnitEditor): bool {.discardable.} =
  ## Pastes the clipboard's controls (see `pasteText`).
  if e.fDesigner == nil: return false
  e.pasteText(Application.clipboard)

proc undo*(e: UnitEditor): bool {.discardable.} =
  e.fDesigner != nil and e.fDesigner.undo()
proc redo*(e: UnitEditor): bool {.discardable.} =
  e.fDesigner != nil and e.fDesigner.redo()

# ---------------------------------------------------------------- save / load

proc revealPreviewPages*(e: UnitEditor, target: Control) =
  ## A preview jump is temporary navigation. Keep the designed startup page.
  var c = target
  while c != nil and c != e.fBody:
    if c of TabSheet and c.parent of PageControl:
      let pages = PageControl(c.parent)
      let sheet = TabSheet(c)
      if sheet.tabVisible and pages.activePage != sheet:
        e.previewPages.add (pages, pages.activePage, sheet)
        pages.activePage = sheet
    c = c.parent

proc designNode(e: UnitEditor): NfmNode =
  ## The form file tree of the designed form. An inherited form is written as the
  ## difference from its ancestor's file (read afresh).
  ## The references between the form's objects (`images`, `popupMenu`...) are
  ## written only when the target is in the saved tree, so every child is saved
  ## through one call that sees the whole tree.
  # Both tabIndex and the sheets' visibility are streamed by nimvcl.
  let revealed = e.previewPages        # a copy: page flips must not disturb it
  for (pages, original, shown) in revealed:
    pages.activePage = original
  defer:
    for (pages, original, shown) in revealed:
      pages.activePage = shown
  var kids: seq[Obj]
  for c in e.fBody.children: kids.add Obj(c)
  for t in e.tiles: kids.add Obj(t.component)
  result = formToNfmNode(e.fForm, kids, rootAlias = Obj(e.fBody))

proc newPreviewForm*(e: UnitEditor): Form =
  ## A detached copy with no event bindings, window or running timers.
  ## Use an owner so buildNfm also frees a partially built tree on failure.
  let owner = newComponent()
  let copy = buildNfm(e.designNode(), owner, newNfmOptions(),
                      e.project.nfmPathOf(e.fUnit))
  # Component is ORC-managed. Detach the root so the temporary owner dies here.
  if copy of Form:
    result = Form(copy)
    owner.removeComponent(result)
  elif copy of Frame:
    let fr = Frame(copy)
    owner.removeComponent(fr)
    result = newForm(nil, max(fr.width, 120'f32), max(fr.height, 80'f32))
    result.caption = fr.name & " (Frame)"
    result.insertControl(fr)
    fr.setBounds(0, 0, result.width, result.height)
  else:
    raise newException(NfmError, "cannot preview root object")
  stopCopyServices(copy)

proc designNfm(e: UnitEditor): string =
  if e.fForm == nil or e.fBody == nil: return ""
  result = writeNifForm(e.designNode())
  if e.fNfmEol == "\r\n": result = result.replace("\n", "\r\n")

proc designNfmText*(e: UnitEditor): string =
  ## The form file text of the designed form as it is in memory, saved or not
  ## ("" when the form is not loaded).
  e.designNfm

proc mayWriteForm*(e: UnitEditor): bool =
  ## Pruning a newly generated stub also clears the binding in the form.
  e.designModified or e.generatedStubs.len > 0

proc changedPaths(e: UnitEditor, deep = false): seq[string] =
  ## The files `save` is about to write that someone else changed since this
  ## editor read or wrote them (see `changedOnDisk`). `deep` also compares the
  ## bytes of a file whose size and time are those of the baseline: a change that
  ## keeps both is a change (`writeChecked` refuses it too).
  if e.isExternal: return
  proc differs(f, stamp, digest: string): bool =
    let st = fileStamp(f)
    if st.len == 0: return false
    if st != stamp: return true
    if deep and stamp.len > 0 and digest.len > 0:
      try: return sha1Hex(readFile(f)) != digest
      except IOError, OSError: return true
  if e.mayWriteForm:
    let f = e.project.nfmPathOf(e.fUnit)
    if differs(f, e.fNfmStamp, e.fNfmDigest): result.add f
  # Even clean code can be rewritten when the designer syncs managed imports.
  if e.fCode.modified or e.mayWriteForm or not fileExists(e.project.nimPathOf(e.fUnit)):
    let f = e.project.nimPathOf(e.fUnit)
    if differs(f, e.fNimStamp, e.fNimDigest): result.add f

proc changedOnDisk*(e: UnitEditor): seq[string] =
  ## The names of the files `save` is about to write that were changed (or made)
  ## by someone else since this editor read or wrote them. A file that is gone is
  ## not a change: saving makes it again. None for an external editor (it writes
  ## nothing). Cheap: size and time only (see `diskConflicts`).
  for f in e.changedPaths: result.add f.extractFilename

type DiskConflict* = tuple[path, stamp, digest: string]
  ## A file `save` would replace that changed on disk, as it was when looked at:
  ## its size and time, and the SHA-1 of the bytes read (`stamp` "" when it could
  ## not be read steadily: nothing can be approved for it).

proc diskConflicts*(e: UnitEditor): seq[DiskConflict] =
  ## `changedOnDisk` with the bytes compared too, each file as it is right now.
  ## What the user is asked about is exactly this list: `acceptDiskState` approves
  ## these states and nothing else.
  for f in e.changedPaths(deep = true):
    let before = fileStamp(f)           # before reading: a change meanwhile is noticed
    var data: string
    try: data = readFile(f)
    except IOError, OSError:
      result.add (f, "", "")
      continue
    if fileStamp(f) != before or before.len == 0:
      result.add (f, "", "")
    else:
      result.add (f, before, sha1Hex(data))

proc acceptDiskState*(e: UnitEditor, seen: seq[DiskConflict]) =
  ## The user agreed to overwrite the files of `seen` (from `diskConflicts`) as
  ## they were then: that state is what a save must still find right before it
  ## replaces them. A later change, to these files or to another one the prompt
  ## did not name, is not covered by the answer: every other file, and a file that
  ## could not be read steadily, keeps its old baseline, so the save refuses.
  for c in seen:
    if c.stamp.len == 0: continue
    if c.path == e.project.nimPathOf(e.fUnit):
      e.fNimStamp = c.stamp
      e.fNimDigest = c.digest
    elif e.fUnit.isForm and c.path == e.project.nfmPathOf(e.fUnit):
      e.fNfmStamp = c.stamp
      e.fNfmDigest = c.digest

proc diskChanged*(e: UnitEditor): tuple[nim, nfm: bool] =
  ## Which of the files this editor read or wrote were changed (or made) by
  ## someone else since: the `.nim` (the file itself for an external editor) and
  ## the form file. Unlike `changedOnDisk` it does not care whether the editor is
  ## modified. A file that is gone is not a change (there is nothing to read; a
  ## save makes it again).
  if e.isExternal:
    let st = fileStamp(e.externalPath)
    result.nim = st.len > 0 and st != e.fNimStamp
    return
  let n = fileStamp(e.project.nimPathOf(e.fUnit))
  result.nim = n.len > 0 and n != e.fNimStamp
  if e.fUnit.isForm and e.fUnit.nfmPath.len > 0 and not isNfmFile(e.fUnit.nfmPath):
    let f = fileStamp(e.project.nfmPathOf(e.fUnit))
    result.nfm = f.len > 0 and f != e.fNfmStamp and f != e.fFailedNfmStamp

proc vanishedFiles*(e: UnitEditor): seq[string] =
  ## The files this editor read or wrote that are gone now (deleted outside the
  ## IDE, or removed by a branch switch). A file that was never on disk (a new
  ## unsaved unit) has no stamp and is not listed. Nothing for an external editor.
  if e.isExternal: return
  let nim = e.project.nimPathOf(e.fUnit)
  if e.fNimStamp.len > 0 and not fileExists(nim): result.add nim
  if e.fUnit.isForm and e.fUnit.nfmPath.len > 0:
    let f = e.project.nfmPathOf(e.fUnit)
    if e.fNfmStamp.len > 0 and not fileExists(f): result.add f

proc newlyVanished*(e: UnitEditor): seq[string] =
  ## `vanishedFiles`, once per set of vanished files (the idle poll asks about
  ## each loss a single time).
  result = e.vanishedFiles
  let key = result.join(";")
  if key == e.fGoneNotified: return @[]
  e.fGoneNotified = key

proc recreateVanished*(e: UnitEditor) =
  ## The user agreed to write the vanished files again: they count as new, so
  ## the next `save` writes them (a form file from the designer).
  let gone = e.vanishedFiles
  for f in gone:
    if f == e.project.nimPathOf(e.fUnit):
      e.fNimStamp = ""
      e.fNimDigest = ""
    else:
      e.fNfmStamp = ""
      e.fNfmDigest = ""
      if e.fDesigner != nil: e.fDesignDirty = true
  e.fGoneNotified = ""
  e.checkModified()

proc diskConflict*(e: UnitEditor): bool =
  ## A file changed on disk that this editor cannot take because it holds unsaved
  ## edits of it (`.nim` with modified code, form file with a modified form). True
  ## once per disk state: the idle poll reports it, the next polls stay quiet
  ## until the file changes again (or the editor is saved or reloaded).
  if e.isExternal: return false
  let ch = e.diskChanged
  var key = ""
  if ch.nim and e.fCode.modified: key.add "n" & fileStamp(e.project.nimPathOf(e.fUnit)) & ";"
  if ch.nfm and e.designModified: key.add "f" & fileStamp(e.project.nfmPathOf(e.fUnit)) & ";"
  if key.len == 0 or key == e.fDiskNotified: return false
  e.fDiskNotified = key
  true

proc mentionsIdent(text, ident: string): bool =
  ## Whether `ident` is in `text` as a whole identifier (Nim's spelling rules).
  var i = 0
  while i < text.len:
    if text[i] in IdentStartChars:
      var j = i + 1
      while j < text.len and text[j] in IdentChars: inc j
      if sameIdent(text[i ..< j], ident): return true
      i = j
    else: inc i

proc bindsHandler(nfm, handler: string): bool =
  ## Whether a form file's text binds an event to `handler`
  ## (`(onClick handler)`). Text that cannot be read is assumed to bind it when
  ## the name is in it anywhere: a handler that is still used must not be removed.
  try:
    var bound: seq[string]
    parseFormText(nfm).boundHandlers(bound)
    for h in bound:
      if sameIdent(h, handler): return true
  except CatchableError:
    result = mentionsIdent(nfm, handler)

proc handlerKept(e: UnitEditor, handler: string, bound: seq[(Component, string)]): bool =
  ## Whether an empty handler must stay: an inherited component of this form is
  ## bound to it, other code of this unit mentions it, or a form that inherits
  ## from this one binds to it or mentions it.
  for (c, _) in bound:
    if c.inherited: return true
  # an event of a user's class, which the designer cannot unbind
  var kept = false
  e.walkNames(proc(c: Component) =
    for (_, value) in unknownProps(Obj(c)):
      if mentionsIdent(value, handler): kept = true)
  if kept: return true
  let without = removeEmptyHandler(e.codeOf, handler)
  if renameHandler(without, handler, handler & "_") != without: return true
  for d in e.project.descendantsOf(e.unitName):
    let idx = e.project.findUnit(d)
    if idx < 0: continue
    let u = e.project.units[idx]
    if e.openDescendant != nil:
      # an open descendant: what its editor holds, saved or not
      let o = e.openDescendant(d)
      if o.open:
        if o.nfm.len > 0 and bindsHandler(o.nfm, handler): return true
        if renameHandler(o.code, handler, handler & "_") != o.code: return true
        continue
    try:
      if u.nfmPath.len > 0 and fileExists(e.project.nfmPathOf(u)) and
         bindsHandler(readFile(e.project.nfmPathOf(u)), handler): return true
      if fileExists(e.project.nimPathOf(u)):
        let src = readFile(e.project.nimPathOf(u))
        if renameHandler(src, handler, handler & "_") != src: return true
    except CatchableError: return true      # cannot tell: keep it

proc removeEmptyHandlers*(e: UnitEditor) =
  ## Like Delphi, a handler that was only generated (its body is the stub's
  ## `discard`) is removed when the unit is saved, and the events bound to it
  ## are cleared first, so the form still compiles. A handler with any
  ## content of the user, one still used by an inherited component, by other
  ## code or by a descendant form (open ones as they are in memory) is kept.
  ## Called after the IDE has confirmed any disk conflicts and applied form text.
  if e.generatedStubs.len == 0 or e.fDesigner == nil or not e.fUnit.isForm or not e.isNimFile: return
  var removed = false
  for handler in emptyHandlers(e.codeOf, e.fUnit.formType):
    let h = handler
    let stub = e.generatedStubs.getOrDefault(h)
    if stub.len == 0 or uniqueProcText(e.codeOf, h) != stub: continue
    var bound: seq[(Component, string)]
    e.walkNames(proc(c: Component) =
      for (ev, name) in c.handlerNames:
        if name == h: bound.add (c, ev))
    if bound.len == 0 or e.handlerKept(h, bound): continue
    e.setCodeText(removeEmptyHandler(e.codeOf, h))
    for (c, ev) in bound: setProp(Obj(c), ev, pvEvent(""))
    removed = true
  if removed:
    e.touchDesign()
    if e.textViewVisible: e.refreshFormText()
    e.refreshInspector()

proc applyTextForSave(e: UnitEditor)
  ## Makes the text view's unapplied edits part of what `save` writes.

proc fileText*(e: UnitEditor): string =
  ## The code as `save` writes it: the file's line ending, its BOM, and the
  ## trailing line break when the editor adds one.
  result = if e.fCode.hasBom: "\xEF\xBB\xBF" else: ""
  result.add e.fCode.model.toText(e.fCode.ensureTrailingNewline)

proc diskProblem(path, stamp, digest: string): string =
  ## "" while `path` is still the file this editor read or last wrote (`stamp`,
  ## and `digest` of its bytes where known; no stamp: there was no file), else why
  ## a write must not replace it. The bytes are compared as well as size and time
  ## (a change that keeps both is a change).
  let name = path.extractFilename
  let now = fileStamp(path)
  if stamp.len == 0:
    return if now.len > 0 or symlinkExists(path): name & " was made on disk" else: ""
  if now.len == 0: return ""        # gone meanwhile: a save makes it again (the caller asked first)
  if now != stamp: return name & " changed on disk"
  if digest.len > 0:
    try:
      if sha1Hex(readFile(path)) != digest: return name & " changed on disk"
    except IOError, OSError: return name & " cannot be read"

proc writeChecked(path, target, content, stamp, digest: string) =
  ## `writeFileAtomic` of `target` (what the file `path` resolves to), when the file
  ## is still what the editor read or wrote: checked again right before the
  ## replacement. A file that was not there is only made, never replaced.
  if stamp.len == 0:
    if not writeFileAtomicNew(target, content):
      raise newException(IOError, path.extractFilename & " was made on disk")
  else:
    writeFileAtomicGuarded(target, content,
                           proc(): string = diskProblem(path, stamp, digest))

proc formPublished*(e: UnitEditor): bool =
  ## The last `save` put the form file on disk, and it holds exactly what was
  ## written (also when a later write of the same save failed).
  if e.isExternal or e.project == nil: return false
  let nfm = e.project.nfmPathOf(e.fUnit)
  for (f, content) in e.savedFiles:
    if f == nfm and fileHolds(f, content): return true

proc keepUnsaved*(e: UnitEditor, path, content: string) =
  ## `save` wrote `content` to `path`, but it is not on disk whole: that file
  ## stays unsaved with exactly that content (the code is the editor's text;
  ## the form text is kept as it was written) until a save gets it there.
  if e.isExternal or e.project == nil: return
  if e.fUnit.isForm and path == e.project.nfmPathOf(e.fUnit):
    e.fUnsavedNfm = content
    e.fHasUnsavedNfm = true
  else:
    e.fCode.modified = true
  e.checkModified()

proc folderWriteTarget(p: Project, path: string): string =
  ## Resolves the physical write destination for `path`, enforcing workspace
  ## containment for folder-backed projects (rejecting escaping symlinks).
  result = path
  if symlinkExists(path):
    try: result = expandFilename(path)
    except OSError: discard
  if p != nil and p.isFolder():
    if symlinkExists(path) or fileExists(path):
      let contained = resolveContainedPath(p.rootDir, path)
      if contained.len == 0:
        raise newException(IOError, path.extractFilename & " resolves outside the workspace")
      result = contained
    elif not isInsideWorkspace(p.rootDir, path):
      raise newException(IOError, path.extractFilename & " is outside the workspace")

proc save*(e: UnitEditor) =
  ## Writes the form file (when the form changed) and the `.nim` (when the code
  ## changed); both are clean afterwards. The control imports between the
  ## `nimrad: imports` markers of the `.nim` follow the classes of the form
  ## (see `unitimports`). Unapplied edits of the text view are applied first;
  ## text that does not build is written as it is (see `applyTextForSave`).
  ## A no-op for an external (read-only) editor.
  if e.isExternal: return
  e.savedFiles.setLen 0
  if e.fNotUtf8 and (e.fCode.modified or not fileExists(e.project.nimPathOf(e.fUnit))):
    raise newException(IOError, "the file is not UTF-8 text")
  e.applyTextForSave()
  e.removeEmptyHandlers()
  # the unsaved form, or the changes kept when it could not be rebuilt
  var nfm = ""
  var haveNfm = false
  if e.fDesigner != nil and e.fDesignDirty: nfm = e.designNfm
  elif e.fDesigner == nil and e.fPendingNfm.len > 0: nfm = e.fPendingNfm
  else:                             # a save that did not reach the disk: again
    nfm = e.fUnsavedNfm             # (an emptied form text is a text to write too)
    haveNfm = e.fHasUnsavedNfm
  if nfm.len > 0 or haveNfm:
    let nfmPath = e.project.nfmPathOf(e.fUnit)
    let nfmTarget = folderWriteTarget(e.project, nfmPath)
    writeChecked(nfmPath, nfmTarget, nfm, e.fNfmStamp, e.fNfmDigest)
    e.fNfmStamp = fileStamp(e.project.nfmPathOf(e.fUnit))
    e.fNfmDigest = boundedDigest(nfm)
    e.savedFiles.add (e.project.nfmPathOf(e.fUnit), nfm)
    e.fDesignDirty = false
    e.fPendingNfm = ""
    e.fUnsavedNfm = ""; e.fHasUnsavedNfm = false
    if e.fUnit.isForm and e.isNimFile:
      e.setCodeText(syncFromNfm(e.codeOf, nfm, e.nfmDir, e.project.importAll,
                                e.project.userClassImports(e.unitName)))
  if e.fCode.modified or not fileExists(e.project.nimPathOf(e.fUnit)):
    # `writeFileAtomic` checks every step and keeps the file's permissions; the text
    # is marked saved only once the file is in place. A symbolic link is
    # written through (the link stays, its target is replaced).
    let path = e.project.nimPathOf(e.fUnit)
    let target = folderWriteTarget(e.project, path)
    let content = e.fileText
    writeChecked(path, target, content, e.fNimStamp, e.fNimDigest)
    e.fNimStamp = fileStamp(path)
    e.fNimDigest = boundedDigest(content)
    e.savedFiles.add (path, content)
    e.fCode.modified = false
  e.generatedStubs.clear()
  e.fDiskNotified = ""
  e.checkModified()

proc loadCode(e: UnitEditor, content = "", preloaded = false) =
  let path = e.project.nimPathOf(e.fUnit)
  e.fNimStamp = fileStamp(path)
  e.fNimDigest = ""
  if preloaded:
    e.fCode.text = content
    e.fNimDigest = boundedDigest(content)
    e.takeEncoding(content)
  elif fileExists(path):
    let data = readFile(path)             # once: the digest is of the bytes the editor holds
    e.fCode.text = data
    e.fNimDigest = boundedDigest(data)
    e.takeEncoding(data)
  e.fCode.language = languageForFile(path)
  e.fCode.fileName = path

# Give the design surface a keyboard target without focusing a preview control.
type DesignerViewport = ref object of ScrollBox

method canFocus(v: DesignerViewport): bool = v.isVisible and v.isEnabled

proc ensureScroll(e: UnitEditor): bool =
  ## The scroll box the design surface sits in; made again when the form could
  ## not be loaded before. True when it was made now.
  if e.fScroll != nil: return false
  let sb = DesignerViewport()
  sb.initScrollBox(e.fView)
  sb.parent = e.fView
  sb.align = alClient
  sb.autoContentSize = true
  sb.padding = spacing(0)
  sb.onEnter = proc(s: Control) = e.fSplitCodeActive = false
  e.fScroll = sb
  true

proc dropScroll(e: UnitEditor) =
  ## The form cannot be shown: no scroll box, the code view only.
  if e.fScroll != nil: e.fScroll.free()
  e.fScroll = nil

proc syncImportsFrom(e: UnitEditor, nfm: string) =
  if not e.isNimFile: return
  e.setCodeText(syncFromNfm(e.codeOf, nfm, e.nfmDir,
                            e.project.importAll, e.project.userClassImports(e.unitName)))

proc syncLoadedImports(e: UnitEditor) =
  ## The imports of the unit follow the classes of the form file as it is on disk
  ## (it may have been edited outside the designer).
  ## A form the designer cannot show (a class of the user's that the IDE does
  ## not know) gets its imports too.
  ## A form file that cannot be read or parsed leaves the imports alone.
  if not e.isNimFile: return
  if e.fUnit.isForm and e.fUnit.nfmPath.len > 0 and fileExists(e.project.nfmPathOf(e.fUnit)):
    var nfm: string
    try: nfm = readFile(e.project.nfmPathOf(e.fUnit))
    except IOError: return
    e.syncImportsFrom(nfm)

proc refreshUnit(e: UnitEditor) =
  ## `fUnit` is a copy: take what the project says now (a renamed ancestor).
  let i = e.project.findUnit(e.unitName)
  if i >= 0: e.fUnit = e.project.units[i]

proc rebindUnit*(e: UnitEditor, newUnit: ProjectUnit) =
  ## Updates an open editor's unit identity, file path and highlighter after a
  ## folder file rename (without rewriting imports). The disk baseline stays that
  ## of the text the editor holds: a rename keeps size and time, so a file that
  ## another program changed just before still counts as changed.
  if e.isExternal or e.project == nil: return
  e.unitName = newUnit.name
  e.fUnit = newUnit
  let path = e.project.nimPathOf(newUnit)
  e.fCode.language = languageForFile(path)
  e.fCode.fileName = path
  e.fDiskNotified = ""
  e.fGoneNotified = ""

proc rebuildDesign(e: UnitEditor, text: string, fromFile, tolerant: bool,
                   dropped: var bool): bool =
  ## Tears the designed form down and builds it again from `text` (or from the
  ## form file), then restores the selection and which view is visible. A
  ## `tolerant` build retries without strict checks and sets `dropped`. False
  ## when the form could not be built: the code view only.
  var selName = ""
  let sel = e.selection
  if sel.len == 1: selName = sel[0].name
  let wasDesigner = e.designerVisible
  let wasText = e.textViewVisible
  # the Object Inspector edits through the designer: it must follow the new one
  # (the old one is detached, its undo stack would swallow the edits)
  let insp = e.fInsp
  if insp != nil: e.unbindInspector()
  defer:
    if insp != nil: e.bindInspector(insp)
  e.teardownDesign()
  let madeScroll = e.ensureScroll()          # the form could not be loaded at first
  proc fail(ex: ref CatchableError) =
    e.loadError = ex.msg
    e.say "cannot load " & e.fUnit.nfmPath & ": " & ex.msg
    if madeScroll: e.dropScroll()
  try:
    e.buildDesign(if fromFile: e.readNfm() else: text)
    result = true
  except CatchableError as ex:
    if not tolerant: fail(ex)
    else:
      try:
        e.buildDesign(text, strict = false)
        result = true
        dropped = true
        e.say "The ancestor form no longer has something this form changed; that change was dropped"
      except CatchableError as ex2: fail(ex2)
  if result:
    e.loadError = ""
    var target: Component = nil
    if selName.len > 0:
      for (c, _) in e.componentTree:
        if c.name == selName: target = c
    if target != nil: e.selectComponent(target) else: e.fDesigner.select(Control(e.fBody))
    e.fScroll.visible = wasDesigner or e.fSplit
    e.fCode.visible = not wasDesigner or e.fSplit
  else:
    e.leaveSplit()
    if e.fScroll != nil: e.fScroll.visible = false   # nothing to show there
    e.fCode.visible = true
  if wasText:                                  # the text view stays the visible one
    if e.fScroll != nil: e.fScroll.visible = false
    e.fCode.visible = false
    e.fFormText.visible = true

proc mergeSelections(list: seq[Selection]): seq[Selection] =
  ## The selections (the primary one first) with those that overlap or start at
  ## the same place merged into one, the way the code editor merges its carets
  ## (`CodeEdit.addCaret`): the primary one first, then the others in document
  ## order. A merged selection keeps the direction of the primary one when it
  ## takes part, else that of the first one.
  if list.len <= 1: return list
  func pc(a, b: CodePos): int = (if a.line != b.line: cmp(a.line, b.line) else: cmp(a.col, b.col))
  var idx = newSeq[int](list.len)
  for i in 0 ..< idx.len: idx[i] = i
  idx.sort(proc(x, y: int): int =
    result = pc(list[x].startPos, list[y].startPos)
    if result == 0: result = pc(list[x].endPos, list[y].endPos))
  var res: seq[Selection]
  var pri = 0
  for k in idx:
    let s = list[k]
    if res.len > 0 and (pc(s.startPos, res[^1].endPos) < 0 or s.startPos == res[^1].startPos):
      let prev = res[^1]
      let lo = prev.startPos
      let hi = if pc(prev.endPos, s.endPos) >= 0: prev.endPos else: s.endPos
      let fwd = if k == 0: pc(s.anchor, s.caret) <= 0 else: pc(prev.anchor, prev.caret) <= 0
      res[^1] = if fwd: sel(lo, hi) else: sel(hi, lo)
      if k == 0: pri = res.high
    else:
      res.add s
      if k == 0: pri = res.high
  result = @[res[pri]]
  for i, s in res:
    if i != pri: result.add s

proc survivingFolds(e: UnitEditor, plan: ReloadPlan): seq[int] =
  ## The collapsed fold headers that the plan keeps, where it takes them.
  if e.fCode.foldMap == nil: return
  for l in e.fCode.foldMap.collapsedLines:
    if survives(plan.hunks, l): result.add plan.mapLine(l)

proc restoreExtras(code: CodeEdit, sels: seq[Selection]) =
  ## The secondary carets of `sels` (the primary one is its first), in one pass.
  var extras = newSeqOfCap[ExtraCaret](max(sels.len - 1, 0))
  for i in 1 ..< sels.len: extras.add ExtraCaret(pos: sels[i].caret, anchor: sels[i].anchor)
  code.setExtraCarets(extras)

proc applyReloadPlan(e: UnitEditor, plan: ReloadPlan): bool =
  ## Turns the code into the file's lines with the plan's hunks as ONE undo
  ## step (an earlier history stays; undo leaves the old text unsaved) and
  ## marks the result saved. The caret and the selections move to the lines
  ## that survive (the secondary carets too, which undo and redo bring back with
  ## the step), the markers and numbered bookmarks follow their lines with
  ## the edit. False (nothing left changed) if the text did not come out as
  ## planned.
  let m = e.fCode.model
  let hunks = plan.hunks
  # the primary selection first, then the secondary carets (the model holds only the
  # primary one unless an edit with several carets is the latest thing that happened)
  var sels = @[m.selection]
  for x in e.fCode.extraCarets: sels.add sel(x.anchor, x.pos)
  let multi = sels.len > 1
  if multi: m.setSelections(sels)             # what undo brings back
  for s in sels.mitems:
    s = sel(plan.mapPos(s.anchor), plan.mapPos(s.caret))
  sels = mergeSelections(sels)                 # what redo brings back, as the editor shows it
  var edited = 0
  var failed = false
  # Every hunk is an edit of its own, and the fold map follows each one with a
  # pass over the whole text (its line caches are spliced, the regions rebuilt
  # for the caret): with thousands of hunks the IDE would freeze. The map is
  # dropped while the hunks go in and built once at the end, and the regions
  # that were collapsed (on lines that survive) are collapsed again.
  let folding = e.fCode.folding
  var collapsed: seq[int]
  if folding:
    if e.fCode.foldMap != nil: collapsed = e.fCode.foldMap.collapsedLines
    e.fCode.folding = false
  var ok = false
  defer:
    if folding:
      e.fCode.folding = true
      if collapsed.len > 0:
        var lines: seq[int]
        for l in collapsed:
          if not ok: lines.add l                        # undone: the old text is back
          elif survives(hunks, l): lines.add plan.mapLine(l)
        var seen: seq[int]                              # no caret is ever hidden
        if ok:
          for c in sels: seen.add c.caret.line
        else:
          seen.add m.caret.line
          for x in e.fCode.extraCarets: seen.add x.pos.line
        e.fCode.refold(lines, seen)
        if ok and m.inGroup: e.fReloadFolds = lines     # the group collapses them once it is complete
  m.withGroup:
    failed = not m.applyHunkEdits(hunks, plan.newLines, edited)
    if not failed: m.setSelections(sels)
  ok = not failed and m.lineCount == plan.newLines.len
  if ok:
    for i in 0 ..< m.lineCount:
      if m.line(i) != plan.newLines[i]:
        ok = false
        break
  if not ok:
    if edited > 0: discard m.undo()           # the step the group made
    return false
  e.fFolds.record(m.undoTopId, hunks, plan.oldLineCount, plan.newLines.len)
  if m.inGroup:                                # more edits join the step: the group restores them
    e.fReloadSels = sels
  elif multi:                                  # the edit dropped the extras: put them back
    e.fCode.restoreExtras(sels)
  m.markSaved()
  true

proc reloadCode(e: UnitEditor, path: string, preserveUndo = false): bool =
  ## Re-reads the code view from `path`; the caret, scroll position and
  ## numbered bookmarks stay where they were, as far as the new text has them.
  ## Undo history is cleared by the reload, except with `preserveUndo` for
  ## clean, writable code: then a bounded line diff (`reloaddiff`) is applied
  ## as one undo step, so Undo brings the previous (now unsaved) text back and
  ## earlier steps stay. A changed encoding or line ending style, a file too
  ## large or too different, or a diff that takes too long still loads the file
  ## as a whole. False (nothing changed) when the file cannot be read.
  let pos = e.fCode.caretPos
  let sx = e.fCode.scrollPosX
  let sy = e.fCode.scrollPosY
  var savedMarks: array[BookmarkSlots, int]
  for s in 0 ..< BookmarkSlots:
    savedMarks[s] = if e.bookmarks != nil: e.bookmarks.lineOf(s) else: -1
  let stamp = fileStamp(path)             # before reading: a change meanwhile is noticed
  var keep: seq[int]                      # collapsed folds that a fallback keeps
  var data: string
  let lang = languageForFile(path)
  if e.fCode.language != lang:
    e.fCode.language = lang
  if e.fCode.fileName != path:
    e.fCode.fileName = path
  if e.hasMarkdownPreview:
    if not readSource(path, data) or '\0' in data: return false
    data = decodeFileText(data)
  elif e.project != nil and e.project.isFolder():
    if not readSource(path, data) or '\0' in data: return false
  else:
    try: data = readFile(path)
    except IOError, OSError: return false
  if preserveUndo and not e.isExternal and not e.fCode.readOnly and not e.fCode.modified:
    let m = e.fCode.model
    let plan = planReload(m.codeLines, data,
                          TextFormat(bom: m.hasBom, crlf: m.lineEnding == leCRLF,
                                     mixed: m.mixedEndings))
    e.lastReload = (plan.kind, plan.reason)
    var kept = plan.kind == rkNoChange
    if plan.kind == rkDiff:
      kept = e.applyReloadPlan(plan)
      if not kept:
        e.lastReload = (rkFallback, frNone)
        keep = e.survivingFolds(plan)       # the plan still says where the folds go
    if kept:
      e.generatedStubs.clear()
      e.fNimStamp = stamp
      e.fNimDigest = boundedDigest(data)
      if plan.kind == rkDiff:
        e.fCode.touched(follow = false)
        e.fCode.scrollTo(sx, sy)
      return true
  e.fCode.text = data
  if not e.isExternal: e.takeEncoding(data)
  e.generatedStubs.clear()
  e.fNimStamp = stamp
  e.fNimDigest = boundedDigest(data)
  let maxLine = max(0, e.fCode.lineCount - 1)
  if e.bookmarks != nil and e.fCode.lineCount > 0:
    for s in 0 ..< BookmarkSlots:
      if savedMarks[s] >= 0:
        e.bookmarks.set(s, clamp(savedMarks[s], 0, maxLine))
  let line = clamp(pos.line, 0, maxLine)
  let text = e.fCode.lineAt(line)
  var col = clamp(pos.col, 0, text.len)
  while col > 0 and text.isCont(col): dec col
  e.fCode.caretPos = (line, col)
  e.fCode.refold(keep, [line])
  e.fCode.scrollTo(sx, sy)
  true

proc reloadFromDisk*(e: UnitEditor, nim = true, nfm = true, safe = false,
                     preserveUndo = false): bool {.discardable.} =
  ## Re-reads the `.nim` (when `nim`) and the form file (when `nfm`), dropping the
  ## unsaved changes of what is read (an external editor re-reads its file, if it
  ## is still there). The caret and the scroll position of the code stay. True
  ## when something was read. A file that is gone or cannot be read leaves the
  ## editor alone.
  ##
  ## A form is built again from the form file (selection and view kept, the design
  ## generation changes, `onStructureChanged` fires). With `safe` the form file is
  ## tried first: one that cannot be loaded (half written by another program)
  ## leaves the form as it is, with a message, instead of dropping to the code
  ## view with a `loadError`.
  ##
  ## The undo history of the code goes with the reload, unless `preserveUndo`
  ## asks for the reload to be one more undo step (`reloadCode`; only clean,
  ## writable code of a project unit keeps it, never an external file).
  if e.isExternal:
    if nim and fileExists(e.externalPath) and e.reloadCode(e.externalPath):
      if e.hasMarkdownPreview: e.fPreview.document = parseMarkdown(e.fCode.text)
      e.fDiskNotified = ""
      result = true
    return
  e.refreshUnit()
  if nim:
    let path = e.project.nimPathOf(e.fUnit)
    if fileExists(path):
      if e.reloadCode(path, preserveUndo): result = true
  if nfm and e.fUnit.isForm and fileExists(e.project.nfmPathOf(e.fUnit)):
    var ok = true
    var text, stamp: string          # `safe`: the one read that is validated, then built
    if safe:
      let path = e.project.nfmPathOf(e.fUnit)
      try:
        stamp = fileStamp(path)      # before reading: a change meanwhile is noticed
        text = readFile(path)
        let opt = newNfmOptions(strict = true)
        opt.designMode = true
        e.project.ensureStandIns(text, path)
        releaseCopy(Obj(loadNfmDesignRoot(text, nil, opt, path)))
      except CatchableError as ex:
        ok = false
        # Not tried again until it changes. The baseline `fNfmStamp` stays that of the
        # form the editor holds, so saving still notices the foreign file.
        e.fFailedNfmStamp = fileStamp(path)
        e.say "cannot reload " & path.extractFilename & ": " & ex.msg
    if ok:
      var dropped = false
      if safe:
        # Built from the bytes that were validated; the baseline moves to them only
        # when that worked. If not, the form on show is put back and stays the baseline.
        let shown = e.designNfm
        if e.rebuildDesign(text, false, false, dropped):
          e.fNfmStamp = stamp
          e.fNfmDigest = boundedDigest(text)
          e.fNfmEol = if "\r\n" in text: "\r\n" else: "\n"
          e.fFailedNfmStamp = ""
        else:
          ok = false
          let why = e.loadError
          e.fFailedNfmStamp = stamp
          if shown.len > 0 and e.rebuildDesign(shown, false, true, dropped):
            e.say "cannot reload " & e.project.nfmPathOf(e.fUnit).extractFilename & ": " & why
      else:
        discard e.rebuildDesign("", true, false, dropped)
    if ok:
      e.syncLoadedImports()
      e.fDesignDirty = false
      e.fPendingNfm = ""
      e.fUnsavedNfm = ""; e.fHasUnsavedNfm = false
      e.fExtra = nil
      e.refreshFormText()
      e.refreshInspector()
      if e.onStructureChanged != nil: e.onStructureChanged(e)
      result = true
  if result:
    e.fDiskNotified = ""
    e.checkModified()
    if e.onSelectionChanged != nil: e.onSelectionChanged(e)

proc reloadCleanFromDisk*(e: UnitEditor): tuple[nim, nfm: bool] =
  ## Takes what changed on disk where no unsaved edit is lost: the `.nim` unless
  ## its code is modified, the form file unless its form is. Gives what was
  ## reloaded; what the editor holds unsaved stays (see `diskConflict`).
  let ch = e.diskChanged
  if e.isExternal:
    result.nim = ch.nim and e.reloadFromDisk(nim = true, nfm = false)
    return
  let nimOk = ch.nim and not e.fCode.modified
  let nfmOk = ch.nfm and not e.designModified
  if not (nimOk or nfmOk): return
  if nimOk and not nfmOk:
    result.nim = e.reloadFromDisk(nim = true, nfm = false, preserveUndo = true)
  elif nfmOk and not nimOk:
    result.nfm = e.reloadFromDisk(nim = false, nfm = true, safe = true)
  else:
    # Both files changed. The imports of the unit then follow the form file (a
    # program that edits both may not have written them): that edit joins the
    # step the .nim diff made, so one undo takes both back. The imports are not
    # on disk, so the code stays modified - in every state of that step.
    # The carets the diff mapped (or, for a .nim with the same bytes, the carets
    # as they are) are restored (and recorded for redo) once the import edits
    # are made too: they follow those edits, and an edit drops the
    # editor's secondary carets.
    let m = e.fCode.model
    var sels: seq[Selection]
    var folds: seq[int]                      # the collapsed headers once the step is complete
    var foldsKept = false
    m.withGroup:
      e.fReloadSels.setLen 0
      e.fReloadFolds.setLen 0
      result.nim = e.reloadFromDisk(nim = true, nfm = false, preserveUndo = true)
      let kept = result.nim and e.lastReload.kind in {rkDiff, rkNoChange}
      if kept and e.lastReload.kind == rkDiff:
        sels = move e.fReloadSels
        folds = move e.fReloadFolds
        foldsKept = e.fCode.foldMap != nil
      elif kept:                             # the same text: the carets as they are
        if e.fCode.foldMap != nil:
          folds = e.fCode.foldMap.collapsedLines
          foldsKept = true
        sels = @[m.selection]
        for x in e.fCode.extraCarets: sels.add sel(x.anchor, x.pos)
        if sels.len > 1: m.setSelections(sels)   # what undo of the import edits brings back
      e.fReloadSels.setLen 0
      let onDisk = m.codeLines
      result.nfm = e.reloadFromDisk(nim = false, nfm = true, safe = true)
      let now = m.codeLines
      if kept and now != onDisk:
        let d = diffLines(onDisk, now)       # the import lines: a few hunks at the top
        if d.reason == frNone:
          e.fFolds.record(m.undoTopId, d.hunks, onDisk.len, now.len)
          var through: seq[int]              # the folds map through the import hunks too
          for l in folds:
            if survives(d.hunks, l): through.add mapLine(d.hunks, l, now.len)
          folds = through
          for s in sels.mitems:
            s = sel(mapPos(d.hunks, s.anchor, now), mapPos(d.hunks, s.caret, now))
          sels = mergeSelections(sels)
        # The save point of the diff step is the file, and the imports joined
        # that step: it is no save point any more. Without a diff the imports are
        # a step of their own and undoing it is the file again.
        if e.lastReload.kind == rkDiff: e.fCode.modified = true
        e.checkModified()
      if sels.len > 0: m.setSelections(sels)  # what redo brings back
    if foldsKept:                            # the edits of the step dropped the folds they touched
      var seen: seq[int]
      for s in m.selections: seen.add s.caret.line
      e.fCode.refold(folds, seen, replace = true)
    e.fCode.restoreExtras(sels)

proc pendingDesign*(e: UnitEditor): string =
  ## The form file text of the form's unsaved changes ("" when there are none), as
  ## the difference from the ancestor file as it is on disk now.
  ## When an earlier rebase could not build the form, the changes it kept.
  if e.fDesigner != nil and e.fDesignDirty and e.fForm != nil: e.designNfm
  elif e.fDesigner == nil and e.fPendingNfm.len > 0: e.fPendingNfm
  else: e.fUnsavedNfm

proc pendingFormText*(e: UnitEditor): string =
  ## The form file text that is not saved yet, as the text view (Alt+F12) shows
  ## it ("" when there is none): the edits the text view holds, else the unsaved
  ## design, else the changes kept when the form could not be built. Line ends
  ## are "\n".
  if e.textPending: e.formTextNow
  else: e.pendingDesign.normEol

proc rebaseOnAncestor*(e: UnitEditor, pending = ""): bool {.discardable.} =
  ## The ancestor's form file changed on disk: rebuilds the designed form on top of
  ## it, so the inherited components show the new state. The code view (and its
  ## unsaved text) is not touched, the selection and the visible view stay.
  ##
  ## `pending` is `pendingDesign` taken *before* the ancestor was written: the
  ## unsaved changes of this form, as differences from the old ancestor. They
  ## are laid over the new ancestor and stay unsaved. Without it the form is
  ## read from its file. An override of something the new ancestor no longer
  ## has is dropped, with a message, and the form is then marked modified.
  ## When the form cannot be built at all, the unsaved changes are kept as
  ## text (`pendingDesign` gives them back, `save` writes them) and the form
  ## stays modified.
  if not e.fUnit.isForm or e.fUnit.nfmPath.len == 0 or e.fScroll == nil and e.loadError.len == 0:
    return false
  if pending.len == 0 and not fileExists(e.project.nfmPathOf(e.fUnit)): return false
  var text = pending
  if text.len == 0: text = e.readNfm()
  var dropped = false
  let built = e.rebuildDesign(text, false, true, dropped)
  let dirty = pending.len > 0 or dropped
  e.fDesignDirty = dirty and built
  if built: e.fPendingNfm = ""
  elif pending.len > 0: e.fPendingNfm = pending
  e.fExtra = nil
  if built and e.fDesignDirty:
    # the unsaved form, not the stale file, says which classes are used
    let nfm = e.designNfm
    if nfm.len > 0: e.syncImportsFrom(nfm)
  elif e.fPendingNfm.len > 0: e.syncImportsFrom(e.fPendingNfm)
  else: e.syncLoadedImports()
  e.refreshInspector()
  e.checkModified()
  if e.onSelectionChanged != nil: e.onSelectionChanged(e)
  built

# ----------------------------------------------------------- the text view

proc formFileText(e: UnitEditor): string =
  ## The form file as it is on disk ("" when it cannot be read).
  try: readFile(e.project.nfmPathOf(e.fUnit)).normEol
  except CatchableError: ""

proc currentFormText(e: UnitEditor, preferFile = false): string =
  ## The form as text: the designed form as it is in memory, else the changes
  ## kept when it could not be built, else the file (which is how a form that
  ## failed to load is fixed). `preferFile` takes the file for a form without
  ## unsaved changes, so the lines are those of the file (a compiler error).
  if preferFile and not e.designModified:
    result = e.formFileText
    if result.len > 0: return
  if e.fDesigner != nil: result = e.designNfm.normEol
  if result.len == 0: result = e.fPendingNfm.normEol
  if result.len == 0: result = e.formFileText

proc ensureFormText(e: UnitEditor): CodeEdit =
  ## The editor of the form's text, made when first needed: no folding and no
  ## current-line highlight (the text is short and not Nim), no highlighter.
  if e.fFormText == nil:
    let ed = newCodeEdit(e.fView)
    ed.align = alClient
    ed.tabWidth = DefaultTabWidth
    ed.folding = false
    ed.highlightCurrentLine = false
    ed.visible = false
    ed.onKeyDown = e.code.onKeyDown
    ed.onChange = proc(s: Control) =
      e.checkModified()
      if e.onFormTextEdit != nil: e.onFormTextEdit()
    e.fFormText = ed
  e.fFormText

proc loadFormText(e: UnitEditor, text: string) =
  ## Makes the text view hold `text` as its unedited base (no undo history).
  let ed = e.ensureFormText()
  e.fTextBase = text
  inc e.fBaseGen
  ed.text = text
  ed.modified = false
  e.fTextSync = (e.fDesignEdits, e.fDesignGen)
  e.checkModified()

proc refreshFormText(e: UnitEditor) =
  ## The form was read from the file again: the text view follows it (its own
  ## edits go, as the unsaved form changes do).
  if e.fFormText != nil: e.loadFormText(e.currentFormText)

proc showFormText(e: UnitEditor) =
  e.leaveSplit()
  if e.fScroll != nil: e.fScroll.visible = false
  e.fCode.visible = false
  let was = e.textViewVisible
  e.fFormText.visible = true
  if not was: e.textViewChanged()
  e.fFormText.setFocus()

proc viewFormAsText*(e: UnitEditor, preferFile = false): bool {.discardable.} =
  ## Shows the text of the form file (Alt+F12) and gives it the keyboard focus:
  ## the form as it is in memory, or what could not be built, or the file. Edits
  ## the text view still holds are kept instead. Edit it and `viewFormAsForm`
  ## builds the form from it. False for a unit without a form and for an
  ## external editor.
  if e.isExternal or not e.fUnit.isForm or e.fUnit.nfmPath.len == 0: return false
  if isNfmFile(e.fUnit.nfmPath):          # a retired file: never edited or written here
    e.say "The form file is a retired .nfm; use Project > Convert Forms to NIF"
    return false
  if not e.textPending:
    let current = e.currentFormText(preferFile)
    if e.fFormText == nil or e.designAheadOfText() or e.formTextNow() != current:
      e.loadFormText(current)
  e.showFormText()
  true

proc formTextProblem(e: UnitEditor, text: string): ref CatchableError =
  ## Why `text` does not build a form (nil when it does). Builds a throwaway
  ## copy, so nothing of the designed form is touched.
  let path = e.project.nfmPathOf(e.fUnit)
  try:
    let opt = newNfmOptions(strict = true)
    opt.designMode = true
    e.project.ensureStandIns(text, path)
    releaseCopy(Obj(loadNfmDesignRoot(text, nil, opt, path)))
  except CatchableError as ex:
    result = ex

proc showTextProblem(e: UnitEditor, ex: ref CatchableError, reveal: bool) =
  ## Reports why the text could not be built; the caret goes to the error.
  e.fTextProblem = ex.msg
  e.say ex.msg
  if not reveal: return
  e.showFormText()
  if ex of NfmError:
    let ne = (ref NfmError)(ex)
    if ne.line > 0: e.fFormText.gotoLine(ne.line - 1, max(ne.col, 1) - 1)

proc applyText(e: UnitEditor, reveal = true): bool =
  ## Builds the designed form from the text view. It is checked on a throwaway
  ## copy first (`rebuildDesign` tears down before it builds), so a text that
  ## does not build leaves the form as it was. The form is modified afterwards
  ## when the text differs from what it started as (or the form was unsaved
  ## already), as if it had been edited in the designer. False: not built, the
  ## error is reported and, with `reveal`, shown in the text view.
  let text = e.formTextNow
  let ex = e.formTextProblem(text)
  if ex != nil:
    e.showTextProblem(ex, reveal)
    return false
  # a form text a save did not get to disk whole is not on disk: still unsaved
  let keepDirty = text != e.fTextBase or e.fPendingNfm.len > 0 or e.fHasUnsavedNfm
  var dropped = false
  if not e.rebuildDesign(text, false, false, dropped):
    e.fTextProblem = e.loadError
    if reveal: e.showFormText()
    return false
  e.fPendingNfm = ""
  e.fUnsavedNfm = ""; e.fHasUnsavedNfm = false                   # superseded by the form built from the text
  e.fExtra = nil
  e.fTextBase = text
  inc e.fBaseGen
  e.fFormText.modified = false
  e.refreshInspector()
  if keepDirty: e.touchDesign() else: e.checkModified()
  e.fTextSync = (e.fDesignEdits, e.fDesignGen)
  if e.onSelectionChanged != nil: e.onSelectionChanged(e)
  true

when not defined(nimradNoAi):
  proc designBuffer*(e: UnitEditor): CodeEdit =
    ## Keep consecutive reviewed designs in the form text editor's native history.
    if e.textPending() or e.textViewVisible() or not e.hasDesigner():
      raise newException(ValueError, "Return to the designer before applying")
    let current = e.currentFormText()
    if e.fFormText == nil or e.designAheadOfText() or e.formTextNow() != current:
      e.loadFormText(current)
    result = e.fFormText

  proc publishDesign*(e: UnitEditor): bool =
    ## Rebuild only after the paired code step succeeded. No file is saved.
    result = e.applyText(reveal = false)

proc applyPendingText(e: UnitEditor): bool =
  not e.textPending or e.applyText()

proc viewFormAsForm*(e: UnitEditor): bool {.discardable.} =
  ## Back from the text view (Alt+F12 again) to the form. Text that is as it was
  ## just shows the form; edited text builds the form again, strictly, and the
  ## form is modified (unsaved). When it does not build, the text view stays
  ## with the caret at the error and the message is reported. A form that could
  ## not be loaded is tried again from the text as it is.
  if e.fFormText == nil: return false
  if (e.fDesigner == nil or e.textPending) and not e.applyText(): return false
  if e.fDesigner == nil: return false
  e.showDesigner()
  true

proc toggleFormText*(e: UnitEditor): bool {.discardable.} =
  ## Alt+F12: the form's text, or back to the form.
  if e.textViewVisible: e.viewFormAsForm() else: e.viewFormAsText()

proc gotoFormText*(e: UnitEditor, line, col: int) =
  ## Shows the text of the form file with the caret at (`line`, `col`), both
  ## 1-based as the compiler prints them. A form without unsaved changes shows
  ## the file itself, so the line is the one the error names.
  if not e.viewFormAsText(preferFile = true):
    e.showDesigner()
    return
  e.fFormText.gotoLine(max(line, 1) - 1, max(col, 1) - 1)

proc applyTextForSave(e: UnitEditor) =
  if not e.textPending: return
  if e.applyText(reveal = false): return
  # Like Delphi: text that does not build is written as it is. The designer
  # goes (it would show, and a later save would write, the form from before the
  # edit); the unit is then like a form that failed to load, with the text view.
  let text = e.formTextNow
  let path = e.project.nfmPathOf(e.fUnit)
  let target = folderWriteTarget(e.project, path)
  let content = if e.fNfmEol == "\r\n": text.replace("\n", "\r\n") else: text
  writeChecked(path, target, content, e.fNfmStamp, e.fNfmDigest)
  e.fUnsavedNfm = ""; e.fHasUnsavedNfm = false                   # this text is newer than a save that failed
  e.fNfmStamp = fileStamp(path)
  e.fNfmDigest = boundedDigest(content)
  e.savedFiles.add (path, content)
  let insp = e.fInsp
  if insp != nil: e.unbindInspector()
  e.teardownDesign()
  e.dropScroll()
  if insp != nil: e.bindInspector(insp)
  e.syncNames()
  e.loadError = e.fTextProblem
  e.fDesignDirty = false
  e.fPendingNfm = ""
  e.fTextBase = text
  inc e.fBaseGen
  e.fFormText.modified = false
  e.say "Saved " & path.extractFilename & " as text, it cannot be loaded: " & e.fTextProblem
  e.refreshInspector()
  if e.onSelectionChanged != nil: e.onSelectionChanged(e)

# ------------------------------------------------------------------ creation

var gNextNavBufferId: uint64 = 0

proc nextNavBufferId(): uint64 =
  inc gNextNavBufferId
  result = gNextNavBufferId

proc newUnitEditor*(project: Project, unitName: string, parent: Container,
                    content = "", preloaded = false): UnitEditor =
  ## Builds a Panel (alClient in `parent`) holding the form designer (form
  ## units only) and the code editor of unit `unitName`.
  let idx = project.findUnit(unitName)
  if idx < 0: raise newException(ProjectError, "no unit " & unitName)
  new result
  let e = result
  e.navBufferId = nextNavBufferId()
  e.project = project
  e.unitName = unitName
  e.fUnit = project.units[idx]
  e.fNfmEol = "\n"
  let view = newPanel(parent)
  view.align = alClient
  view.borderStyle = pbNone
  e.fView = view
  # the code
  let ed = newCodeEdit(view)
  ed.align = alClient
  ed.tabWidth = DefaultTabWidth
  e.fCode = ed
  e.bookmarks = newBookmarks(ed)
  e.fFolds = newFoldKeeper(ed)
  e.branches = newBranchKeeper(ed)
  e.loadCode(content, preloaded)
  ed.onModifiedChanged = proc(s: Control) =
    e.branches.noteModified(ed.modified)
    e.checkModified()
  ed.onEnter = proc(s: Control) =
    if e.fSplit: e.fSplitCodeActive = true
  ed.onExit = proc(s: Control) = e.noteCodeExit()
  # the designer
  if e.fUnit.isForm and e.fUnit.nfmPath.len > 0 and
     fileExists(project.nfmPathOf(e.fUnit)):
    discard e.ensureScroll()
    try:
      e.buildDesign(e.readNfm())
    except CatchableError as ex:
      e.loadError = ex.msg
      e.dropScroll()
    if e.fDesigner != nil:
      ed.visible = false
      e.fDesigner.select(Control(e.fBody))
    e.syncLoadedImports()
  e.fLastCodeModified = not e.isExternal and e.fCode.modified   # the import sync may have changed the code
  e.fLastFormModified = not e.isExternal and e.designModified

proc newExternalEditor*(parent: Container, filePath: string, title = "",
                        content = "", preloaded = false): UnitEditor =
  ## A read-only code view (alClient in `parent`) of `filePath`, a file outside
  ## the project (a nimvcl or standard library unit reached by Go to
  ## Definition or a traceback). It is a `UnitEditor` without a project and
  ## without a designer: never modified, `save` does nothing, and the code
  ## cannot be typed into. `title` (default `<file> [RO]`) is its `unitName`,
  ## the tab caption. Raises `IOError` when the file cannot be read. With
  ## `preloaded` the file is not read: `content` (already read and checked by the
  ## caller, as the file's bytes) is what the view shows.
  let path = normalizedPath(absolutePath(filePath))
  new result
  let e = result
  e.navBufferId = nextNavBufferId()
  e.project = nil
  e.externalPath = path
  e.unitName = if title.len > 0: title else: path.extractFilename & " [RO]"
  e.fNfmEol = "\n"
  let view = newPanel(parent)
  view.align = alClient
  view.borderStyle = pbNone
  e.fView = view
  let ed = newCodeEdit(view)
  ed.align = alClient
  ed.tabWidth = DefaultTabWidth
  e.fCode = ed
  e.bookmarks = newBookmarks(ed)
  e.fNimStamp = fileStamp(path)
  try:
    if preloaded: ed.text = decodeFileText(content)
    else: ed.loadFromFile(path)
  except IOError, OSError:
    view.free()
    raise
  ed.fileName = path
  ed.readOnly = true
  if languageForFile(path) == "markdown":
    let bar = newPanel(view)
    bar.align = alTop
    bar.height = 30'f32
    bar.borderStyle = pbNone
    bar.padding = spacing(8, 4, 8, 4)
    let lbl = newLabel(bar, "Markdown preview")
    lbl.align = alLeft
    let btn = newButton(bar, "View Source")
    btn.align = alRight
    btn.width = 112'f32
    btn.onClick = proc(sender: Control) =
      e.showMarkdownPreview(not e.fPreviewVisible)
    let rv = newRichView(view)
    rv.align = alClient
    rv.padding = 16'f32
    rv.document = parseMarkdown(ed.text)
    rv.onLinkClick = proc(sender: Control, href: string) =
      if e.onLinkClick != nil: e.onLinkClick(href)
    e.fPreviewBar = bar
    e.fPreviewBtn = btn
    e.fPreview = rv
    e.fPreviewVisible = true
    ed.visible = false
  e.fLastCodeModified = false
  e.fLastFormModified = false
