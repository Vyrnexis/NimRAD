## The IDE's commands: one `ActionList` holds every action; the menu items and
## the toolbar buttons are all linked to these actions, so a caption, icon,
## shortcut or enabled state is defined (and changed) in one place.
##
## `IdeActions` only creates the actions (caption, hint, shortcut, icon); the
## main form assigns `onExecute` and `onUpdate`.

import std/strutils
import nimvcl
import ./icons

type
  ActId* = enum
    aNewApp, aNewForm, aNewFrame, aNewDataModule, aNewInheritedForm, aOpenProject, aOpenFolder, aSave, aSaveAs, aSaveProjectAs, aSaveAll,
    aCompareSaved, aCompareHead, aLocalHistory, aRevealFile, aClose, aExit,
    aUndo, aRedo, aUndoBranches, aCut, aCopy, aPaste, aDelete, aSelectAll, aCodeComplete, aCodeTemplate, aParamHints, aFormatUnit, aRevertProp, aRevertComponent, aAlignDlg, aSizeDlg, aTabOrder, aTabOrderBadges, aLockControls, aAnchorEditor,
    aFind, aReplace, aFindNext, aFindInFiles, aReplaceInFiles, aQuickOpen, aFileSymbols, aRecentFiles, aGotoLine, aGotoDef, aFindUsages, aRenameSymbol, aIntroduceVar, aExtractProc, aNavBack, aNavForward, aFindUnit, aQuickFix, aKeyboardHints,
    aViewProjectMgr, aViewInspector, aViewTree, aViewMessages, aViewTodo, aViewGitChanges, aViewTerminal, aViewTerminalHistory, aTerminalAllKeys, aSendNextKey, aViewClipboard, aViewExplorer, aViewPalette, aNextPanel, aPreviousPanel, aMaximizeEditor, aCodeLayout, aFocusSplit, aResetLayout, aToggleView, aSplitView, aSwapSplitPanes, aViewFormAsText, aTheme,
    aViewUnits, aViewForms,
    aAddToProject, aAddFont, aRemoveFont, aRemoveFromProject, aDeleteUnit, aViewSource, aConvertForms, aProjectOptions, aBuildProfiles, aFolderTrust,
    aCompile, aBuild, aSyntaxCheck, aRun, aRerunLast, aReset, aSwitchProfile, aToggleProfileFav, aRunParameters, aShowHints, aNextMessage,
    aRunTestFile, aRunAllTests, aRerunFailedTests, aViewTests,
    aPointer, aInsertFrame, aOpenSourceFrame, aDesignerPreview, aFindComponent, aBringToFront, aSendToBack, aAlignLefts, aAlignTops, aCenterH, aCenterV,
    aToggleBookmark0, aToggleBookmark1, aToggleBookmark2, aToggleBookmark3, aToggleBookmark4, aToggleBookmark5, aToggleBookmark6, aToggleBookmark7, aToggleBookmark8, aToggleBookmark9,
    aGotoBookmark0, aGotoBookmark1, aGotoBookmark2, aGotoBookmark3, aGotoBookmark4, aGotoBookmark5, aGotoBookmark6, aGotoBookmark7, aGotoBookmark8, aGotoBookmark9,
    aPasteClip1, aPasteClip2, aPasteClip3, aPasteClip4, aPasteClip5, aPasteClip6, aPasteClip7, aPasteClip8, aPasteClip9,
    aCommandPalette, aEditorOptions, aHealthCheck, aClearTerminalHistory, aClearAllTerminalHistory, aClearClipboardHistory, aKeybinds, aAbout

  IdeActions* = ref object
    list*: ActionList
    icons*: ImageList          ## the `ic*` icons (`ActionList.images`)
    acts: array[ActId, Action]
    customized*: set[ActId]  ## Commands whose current keys differ from defaults.
    onChanged*: proc()       ## Called after a keybinding profile is installed.

  ActDef = tuple[id: ActId, caption, hint, key: string, icon: int]

const defs: array[ActId, ActDef] = [
  (aNewApp, "New &Application", "Create a new application", "", icNewApp),
  (aNewForm, "New &Form", "Add a new form to the project", "", icNewForm),
  (aNewFrame, "New F&rame", "Add a new reusable frame unit to the project", "", icFormUnit),
  (aNewDataModule, "New &DataModule", "Add a new non-visual data module unit to the project", "", icFormUnit),
  (aNewInheritedForm, "New &Inherited Form...", "Add a form that inherits from another form of the project", "", icFormUnit),
  (aOpenProject, "&Open...", "Open a NimRAD project, a Nimble package or a single Nim file", "Ctrl+F11", icOpen),
  (aOpenFolder, "Open &Folder...", "Open a folder and browse its files", "", icOpen),
  (aSave, "&Save", "Save the current unit", "Ctrl+S", icSave),
  (aSaveAs, "Save &As...", "Save the current unit under another name", "", icSave),
  (aSaveProjectAs, "Save Project As&...", "Rename the project", "", -1),
  (aSaveAll, "Save &All", "Save every unit and the project", "Shift+Ctrl+S", icSaveAll),
  (aCompareSaved, "Compare with Saved", "Compare the current editor with the file on disk", "", -1),
  (aCompareHead, "Compare with Git HEAD", "Compare the current editor with the last Git commit", "", -1),
  (aLocalHistory, "Local &History...", "Open, compare, restore or copy saved versions of the current unit", "", -1),
  (aRevealFile, "Re&veal in File Manager", "Show the current file in the system file manager", "", -1),
  (aClose, "&Close", "Close the current unit", "Ctrl+W", icClose),
  (aExit, "E&xit", "Quit the IDE", "Alt+F4", icExit),
  (aUndo, "&Undo", "Undo", "Ctrl+Z", icUndo),
  (aRedo, "&Redo", "Redo", "Shift+Ctrl+Z", icRedo),
  (aUndoBranches, "Undo &Branches...", "Preview and restore alternate edit branches that an edit after Undo discarded", "", -1),
  (aCut, "Cu&t", "Cut", "Ctrl+X", icCut),
  (aCopy, "&Copy", "Copy", "Ctrl+C", icCopy),
  (aPaste, "&Paste", "Paste", "Ctrl+V", icPaste),
  (aDelete, "&Delete", "Delete the selection", "Ctrl+Del", icDelete),
  (aSelectAll, "Select &All", "Select all", "Ctrl+A", -1),
  (aCodeComplete, "Complete Co&de", "Offer the names that fit the word at the caret (components, properties, events, unit and nimvcl names, keywords)", "Ctrl+Space", -1),
  (aCodeTemplate, "Insert &Template...", "Expand the code template named before the caret, or pick one from the list", "Ctrl+J", -1),
  (aParamHints, "Parameter &Hints", "Show the parameters of the procedure called at the caret", "Shift+Ctrl+Space", -1),
  (aFormatUnit, "For&mat Unit", "Format the code of the current unit with nimpretty or nph (Tools > Options)", "Shift+Alt+F", icFormat),
  (aRevertProp, "Revert to &Inherited", "Put the selected property of an inherited component back to the ancestor form's value", "", -1),
  (aRevertComponent, "Revert Component to Inherited", "Put every property of the selected inherited component back to the ancestor form's values", "", -1),
  (aAlignDlg, "&Align...", "Align the selected controls: sides, centers, equal spacing, centered in the window", "", -1),
  (aSizeDlg, "&Size...", "Give the selected controls the same width and height, or an exact size", "", -1),
  (aTabOrder, "Ta&b Order...", "Set the order in which Tab visits the controls of the selected control's parent", "", -1),
  (aTabOrderBadges, "Sho&w Tab Order", "Number the controls on the form in tab order; click them to change it", "", -1),
  (aLockControls, "&Lock Controls", "Keep controls from being moved or resized with the mouse, the keyboard or the align commands", "", -1),
  (aAnchorEditor, "Anchor &Editor...", "Configure side-to-side sibling and parent anchoring for the selected control", "", -1),
  (aFind, "&Find...", "Find text", "Ctrl+F", icFind),
  (aReplace, "&Replace...", "Find and replace text", "Ctrl+H", -1),
  (aFindNext, "Find &Next", "Find the next match", "F3", -1),
  (aFindInFiles, "Find in &Files...", "Search the units of the project or its folder for text; the lines found are listed in Messages", "Shift+Ctrl+F", icFindFiles),
  (aReplaceInFiles, "Replace &in Files...", "Review and replace selected matches across the project", "Shift+Ctrl+H", -1),
  (aQuickOpen, "&Quick Open...", "Jump to a project file, file:line, @symbol, #file-symbol, or >command", "Ctrl+P", -1),
  (aFileSymbols, "Go to &Symbol in File...", "Jump to a symbol in the active file", "Shift+Ctrl+O", -1),
  (aRecentFiles, "Recent &Files...", "Switch to a recently visited file", "Ctrl+E", -1),
  (aGotoLine, "&Go to Line Number...", "Jump to a line", "Alt+G", -1),
  (aGotoDef, "Go to &Definition", "Jump to where the identifier at the caret is declared (language server)", "Ctrl+Alt+G", -1),
  (aFindUsages, "Find &Usages", "Find all references to the identifier at the caret across the project", "Shift+F7", -1),
  (aRenameSymbol, "&Rename Symbol...", "Rename the identifier at the caret across the project", "F2", -1),
  (aIntroduceVar, "Introduce &Variable...", "Extract the selected expression into a local let variable", "Shift+Ctrl+V", -1),
  (aExtractProc, "Extract &Proc...", "Extract the selected statements into a new procedure", "Shift+Ctrl+M", -1),
  (aNavBack, "Navigate &Back", "Go back to the previous cursor location", "Alt+Left", -1),
  (aNavForward, "Navigate &Forward", "Go forward to the next cursor location", "Alt+Right", -1),
  (aFindUnit, "Find &Unit...", "Add the import of the nimvcl module that declares the identifier at the caret", "Shift+Ctrl+A", -1),
  (aQuickFix, "&Quick Fix", "Apply the fix of the selected compiler message (add a missing import, correct a name)", "Ctrl+.", -1),
  (aKeyboardHints, "Keyboard &Hints", "Label everything one can jump to in the focused view; type a label to go there (with Shift: copy it)", "Ctrl+F6", -1),
  (aViewProjectMgr, "&Project Manager", "Show or hide the Project Manager", "Ctrl+Alt+P", icProjectMgr),
  (aViewInspector, "&Object Inspector", "Show or hide the Object Inspector", "F11", icInspectorIc),
  (aViewTree, "Object Tree&View", "Show or hide the Object TreeView", "Shift+Alt+F11", icTreeIc),
  (aViewMessages, "&Messages", "Show or hide the Messages window", "Alt+0", icMessagesIc),
  (aViewTodo, "&To-Do List", "Show or hide the To-Do List: the TODO, FIXME and NOTE comments of the project's units", "", icHint),
  (aViewGitChanges, "&Git Changes", "Show or hide the Git Changes panel: staged, unstaged and unsaved changes with diffs and staging", "", icToggle),
  (aViewTerminal, "&Terminal", "Show or hide the integrated Terminal command runner", "Shift+Alt+T", icMessagesIc),
  (aViewTerminalHistory, "Terminal &History", "Show or hide the list of recent Terminal commands", "", icMessagesIc),
  (aTerminalAllKeys, "All &Keys Go to the Program", "While a program runs in the Terminal and has the focus, every key and shortcut goes to it (the panel keys, F6, still leave)", "", -1),
  (aSendNextKey, "Send Next &Key to the Program", "The next key press goes to the program in the Terminal, also when it is an IDE shortcut", "Shift+Ctrl+Q", -1),
  (aViewClipboard, "Clip&board History", "Show or hide the Clipboard History: the last 30 texts that were copied, newest first (select a row to preview it; double-click it, press Enter or Alt+1..9 to paste it)", "", icMessagesIc),
  (aViewExplorer, "Code E&xplorer", "Show or hide the Code Explorer: the types, procs, constants, variables and imports of the current unit", "", icUnit),
  (aViewPalette, "Tool &Palette", "Show or hide the Tool Palette: the components to place on a form", "", icPalette),
  (aNextPanel, "Next Panel", "Move focus to the next visible workspace panel", "F6", -1),
  (aPreviousPanel, "Previous Panel", "Move focus to the previous visible workspace panel", "Shift+F6", -1),
  (aMaximizeEditor, "Ma&ximize Editor", "Hide or restore all docked panels to maximize the editor", "Shift+Ctrl+F12", -1),
  (aCodeLayout, "Code Layout", "Show Code Explorer and hide form tools, or restore the previous layout", "", -1),
  (aFocusSplit, "Focus Split View", "Show form and code without panels until you leave Split or change tabs", "", -1),
  (aResetLayout, "Reset &Layout", "Restore the default docking layout of the IDE windows", "", -1),
  (aToggleView, "Toggle &Form/Unit", "Switch between the form and its code", "F12", icToggle),
  (aSplitView, "&Split Form & Code", "Show the form designer and its code side by side", "Ctrl+\\", icToggle),
  (aSwapSplitPanes, "S&wap Split Panes", "Swap the left and right panes in split view", "", -1),
  (aViewFormAsText, "Toggle Form/&Text", "Show the text of the form file; edit it and go back to rebuild the form from it", "Alt+F12", icToggle),
  (aTheme, "&Dark Theme", "Switch between the light and dark theme", "", icTheme),
  (aViewUnits, "&Units...", "Open a unit of the project", "Ctrl+F12", icUnit),
  (aViewForms, "Fo&rms...", "Open a form of the project", "Shift+F12", icFormUnit),
  (aAddToProject, "&Add to Project...", "Add an existing unit to the project", "Shift+F11", icAdd),
  (aAddFont, "Add &Font File...", "Copy a .ttf or .otf into the project's fonts folder and embed it in the program", "", -1),
  (aRemoveFont, "Remove Fo&nt...", "Remove a font from the project, its embed block and the fonts folder", "", -1),
  (aRemoveFromProject, "&Remove from Project", "Remove the current unit from the project", "", icRemove),
  (aDeleteUnit, "Move Unit to &Trash...", "Remove the unit from the project and move its files to the Trash", "", icDelete),
  (aViewSource, "&View Source", "Show the main program file", "", icProject),
  (aConvertForms, "Convert Forms to &NIF...", "Convert the project's .nfm form files to .nif (the .nfm files go to the Trash)", "", -1),
  (aProjectOptions, "&Options...", "Compiler flags and output folder", "Shift+Ctrl+F11", icOptions),
  (aBuildProfiles, "&Build Profiles...", "Manage named build and run profiles (outputs, caches, flags, arguments, favourites)", "", icOptions),
  (aFolderTrust, "Folder Tr&ust...", "Choose whether NimRAD may start the Nim tools and Git in this folder", "", -1),
  (aCompile, "&Compile", "Compile the project", "Ctrl+F9", icCompile),
  (aBuild, "&Build", "Compile the project again from scratch (nim c -f), ignoring what is up to date", "Shift+F9", icCompile),
  (aSyntaxCheck, "&Syntax Check", "Check the project for errors without making a program (nim check)", "", icCheck),
  (aRun, "&Run", "Compile (if needed) and run", "F9", icRun),
  (aRerunLast, "Re&run Last", "Rerun the last selected build/run profile", "Shift+Ctrl+F9", icRerun),
  (aReset, "Program Re&set", "Stop the running program", "Ctrl+F2", icReset),
  (aSwitchProfile, "Switch Build &Profile...", "Switch the active build and run profile", "", icOptions),
  (aToggleProfileFav, "Pin Active Profile as &Favourite", "Pin or unpin the active build profile as a favourite", "", -1),
  (aRunParameters, "&Parameters...", "Command line arguments of the program", "", icOptions),
  (aShowHints, "Show &Hints", "Show compiler hints in Messages", "", icHint),
  (aNextMessage, "&Next Message", "Go to the next compiler message", "F8", -1),
  (aRunTestFile, "Run &Test File", "Compile and run the test file in the editor (or the selected file, suite or test of the Tests page)", "", icRun),
  (aRunAllTests, "Run &All Tests", "Compile and run every test file of the project (tests/ and test/); the results are listed in Messages > Tests", "", icRun),
  (aRerunFailedTests, "Rerun Fai&led Tests", "Run the tests that failed again", "", icRerun),
  (aViewTests, "Test E&xplorer", "Show the Tests page of the Messages window", "", icCheck),
  (aPointer, "&Pointer", "Stop placing components", "", icPointer),
  (aInsertFrame, "Insert &Frame...", "Insert a live-linked instance of a project frame onto the active form", "", icFormUnit),
  (aOpenSourceFrame, "Open Source Frame", "Open the source frame unit of the selected linked frame", "", -1),
  (aDesignerPreview, "Designer Preview and Accessibility...", "Preview UI scales and longer captions, and check layout and keyboard access", "", -1),
  (aFindComponent, "Find &Component", "Search the component palette", "Ctrl+Alt+C", -1),
  (aBringToFront, "Bring to &Front", "Bring the selection to the front", "", -1),
  (aSendToBack, "&Send to Back", "Send the selection to the back", "", -1),
  (aAlignLefts, "Align &Left Edges", "Align the selection to the left edge", "", -1),
  (aAlignTops, "Align &Top Edges", "Align the selection to the top edge", "", -1),
  (aCenterH, "Center &Horizontally", "Center the selection horizontally", "", -1),
  (aCenterV, "Center &Vertically", "Center the selection vertically", "", -1),
  (aToggleBookmark0, "Bookmark &0", "Set bookmark 0 on the current line, or remove it when it is there", "Shift+Ctrl+0", -1),
  (aToggleBookmark1, "Bookmark &1", "Set bookmark 1 on the current line, or remove it when it is there", "Shift+Ctrl+1", -1),
  (aToggleBookmark2, "Bookmark &2", "Set bookmark 2 on the current line, or remove it when it is there", "Shift+Ctrl+2", -1),
  (aToggleBookmark3, "Bookmark &3", "Set bookmark 3 on the current line, or remove it when it is there", "Shift+Ctrl+3", -1),
  (aToggleBookmark4, "Bookmark &4", "Set bookmark 4 on the current line, or remove it when it is there", "Shift+Ctrl+4", -1),
  (aToggleBookmark5, "Bookmark &5", "Set bookmark 5 on the current line, or remove it when it is there", "Shift+Ctrl+5", -1),
  (aToggleBookmark6, "Bookmark &6", "Set bookmark 6 on the current line, or remove it when it is there", "Shift+Ctrl+6", -1),
  (aToggleBookmark7, "Bookmark &7", "Set bookmark 7 on the current line, or remove it when it is there", "Shift+Ctrl+7", -1),
  (aToggleBookmark8, "Bookmark &8", "Set bookmark 8 on the current line, or remove it when it is there", "Shift+Ctrl+8", -1),
  (aToggleBookmark9, "Bookmark &9", "Set bookmark 9 on the current line, or remove it when it is there", "Shift+Ctrl+9", -1),
  (aGotoBookmark0, "Bookmark &0", "Go to bookmark 0", "Ctrl+0", -1),
  (aGotoBookmark1, "Bookmark &1", "Go to bookmark 1", "Ctrl+1", -1),
  (aGotoBookmark2, "Bookmark &2", "Go to bookmark 2", "Ctrl+2", -1),
  (aGotoBookmark3, "Bookmark &3", "Go to bookmark 3", "Ctrl+3", -1),
  (aGotoBookmark4, "Bookmark &4", "Go to bookmark 4", "Ctrl+4", -1),
  (aGotoBookmark5, "Bookmark &5", "Go to bookmark 5", "Ctrl+5", -1),
  (aGotoBookmark6, "Bookmark &6", "Go to bookmark 6", "Ctrl+6", -1),
  (aGotoBookmark7, "Bookmark &7", "Go to bookmark 7", "Ctrl+7", -1),
  (aGotoBookmark8, "Bookmark &8", "Go to bookmark 8", "Ctrl+8", -1),
  (aGotoBookmark9, "Bookmark &9", "Go to bookmark 9", "Ctrl+9", -1),
  (aPasteClip1, "Paste Clipboard Row &1", "Paste row 1 of the Clipboard History (while the window is shown) without changing the clipboard", "Alt+1", -1),
  (aPasteClip2, "Paste Clipboard Row &2", "Paste row 2 of the Clipboard History (while the window is shown) without changing the clipboard", "Alt+2", -1),
  (aPasteClip3, "Paste Clipboard Row &3", "Paste row 3 of the Clipboard History (while the window is shown) without changing the clipboard", "Alt+3", -1),
  (aPasteClip4, "Paste Clipboard Row &4", "Paste row 4 of the Clipboard History (while the window is shown) without changing the clipboard", "Alt+4", -1),
  (aPasteClip5, "Paste Clipboard Row &5", "Paste row 5 of the Clipboard History (while the window is shown) without changing the clipboard", "Alt+5", -1),
  (aPasteClip6, "Paste Clipboard Row &6", "Paste row 6 of the Clipboard History (while the window is shown) without changing the clipboard", "Alt+6", -1),
  (aPasteClip7, "Paste Clipboard Row &7", "Paste row 7 of the Clipboard History (while the window is shown) without changing the clipboard", "Alt+7", -1),
  (aPasteClip8, "Paste Clipboard Row &8", "Paste row 8 of the Clipboard History (while the window is shown) without changing the clipboard", "Alt+8", -1),
  (aPasteClip9, "Paste Clipboard Row &9", "Paste row 9 of the Clipboard History (while the window is shown) without changing the clipboard", "Alt+9", -1),
  (aCommandPalette, "Command &Palette...", "Search and run any IDE command", "Shift+Ctrl+P", -1),
  (aEditorOptions, "&Options...", "Editor, syntax colors, code insight, language server, compiler and formatter options", "", icOptions),
  (aHealthCheck, "Project &Health Check...", "Inspect the active Nim compiler, nimvcl, SDL3, formatter and language server", "", icCheck),
  (aClearTerminalHistory, "Clear &Terminal History", "Forget the Terminal commands of this project and delete their saved file", "", -1),
  (aClearAllTerminalHistory, "Clear Terminal History of All &Projects...", "Forget the Terminal commands of every project and delete their saved files", "", -1),
  (aClearClipboardHistory, "Clear Clip&board History", "Forget every text of the Clipboard History", "", -1),
  (aKeybinds, "&Keyboard Shortcuts...", "Show all NimRAD keyboard shortcuts", "", icHelp),
  (aAbout, "&About NimRAD", "About", "", icHelp)]

proc `[]`*(a: IdeActions, id: ActId): Action = a.acts[id]

proc defaultBindings*(): seq[ShortcutBinding] =
  ## Indexed by ActId, independent of the order of the menu definitions.
  result = newSeq[ShortcutBinding](ord(high(ActId)) + 1)
  for d in defs:
    var keys: seq[Shortcut] = @[]
    if d.key.len > 0: keys.add(shortcut(d.key))
    if d.id == aNextMessage: keys.add(shortcut("Ctrl+Alt+Down"))
    elif d.id == aFindUsages: keys.add(shortcut("Alt+F7"))
    result[ord(d.id)] = ($d.id, keys)

proc shortcutLabel*(act: Action): string =
  result = $act.shortcut
  for sc in act.secondaryShortcuts:
    if result.len > 0: result.add(" / ")
    result.add($sc)

proc newIdeActions*(owner: Form, icons: ImageList): IdeActions =
  ## Creates the list (owned by `owner`, so the shortcuts work anywhere in the
  ## window) and every action.
  result = IdeActions(icons: icons)
  result.list = newActionList(owner)
  result.list.images = icons
  let defaults = defaultBindings()
  for d in defs:
    let keys = defaults[ord(d.id)].keys
    let a = newAction(result.list, d.caption, nil,
                      (if keys.len > 0: keys[0] else: noShortcut))
    a.hint = d.hint
    a.imageIndex = d.icon
    if keys.len > 1: a.secondaryShortcuts = keys[1..^1]
    result.acts[d.id] = a

iterator pairs*(a: IdeActions): (ActId, Action) =
  for id in ActId: yield (id, a.acts[id])

type
  ShortcutEntry* = tuple[category, command, key, hint: string]

proc actCategory(id: ActId): string =
  case id
  of aNewApp .. aExit: "File"
  of aUndo .. aAnchorEditor: "Edit"
  of aFind .. aKeyboardHints: "Search & Refactor"
  of aViewProjectMgr .. aViewForms: "View"
  of aAddToProject .. aFolderTrust: "Project"
  of aCompile .. aViewTests: "Build & Run"
  of aPointer .. aCenterV: "Designer"
  of aToggleBookmark0 .. aGotoBookmark9: "Bookmarks"
  of aPasteClip1 .. aPasteClip9: "Edit"
  of aCommandPalette .. aAbout: "Tools & Help"

proc cleanCaption(s: string): string =
  result = s.replace("&", "")
  if result.endsWith("..."): result.setLen(result.len - 3)

proc shortcutEntries*(acts: IdeActions = nil): seq[ShortcutEntry] =
  ## All keyboard shortcuts of NimRAD: IDE actions derived from `defs` plus
  ## built-in Code Editor, Multi-Cursor, and Form Designer bindings.
  result = @[]
  for d in defs:
    if acts != nil:
      let label = acts[d.id].shortcutLabel()
      result.add((actCategory(d.id), cleanCaption(d.caption),
                  (if label.len == 0: "Unbound" else: label), $d.id & " — " & d.hint))
      continue
    if d.key.len == 0: continue
    if d.id == aToggleBookmark0:
      result.add ("Bookmarks", "Toggle Bookmark 0–9", "Shift+Ctrl+0..9",
                  "Set or clear a numbered bookmark on the current line")
      continue
    if d.id in aToggleBookmark1 .. aToggleBookmark9: continue
    if d.id == aGotoBookmark0:
      result.add ("Bookmarks", "Go to Bookmark 0–9", "Ctrl+0..9",
                  "Jump to a numbered bookmark in the current unit")
      continue
    if d.id in aGotoBookmark1 .. aGotoBookmark9: continue
    if d.id == aPasteClip1:
      result.add ("Edit", "Paste Clipboard History Row 1–9", "Alt+1..9",
                  "Paste a row of the Clipboard History window (while it is shown)")
      continue
    if d.id in aPasteClip2 .. aPasteClip9: continue
    var key = d.key
    if d.id == aNextMessage: key.add " / Ctrl+Alt+Down"
    elif d.id == aFindUsages: key.add " / Alt+F7"
    result.add (actCategory(d.id), cleanCaption(d.caption), key, d.hint)
  # Built-in Code Editor, Multi-Cursor, and Form Designer shortcuts
  const extras: seq[ShortcutEntry] = @[
    ("Code Editor", "Go to Definition (Mouse)", "Ctrl+Click", "Jump to the declaration of the clicked identifier"),
    ("Code Editor", "Go to Line", "Ctrl+G", "Jump to a line number in the active editor"),
    ("Code Editor", "Toggle Line Comment", "Ctrl+/", "Comment or uncomment the current line or selection"),
    ("Code Editor", "Comment Lines", "Ctrl+K, Ctrl+C", "Comment the selected lines"),
    ("Code Editor", "Uncomment Lines", "Ctrl+K, Ctrl+U", "Uncomment the selected lines"),
    ("Code Editor", "Duplicate Line", "Shift+Ctrl+D", "Duplicate the current line or selection"),
    ("Code Editor", "Delete Line", "Shift+Ctrl+K", "Delete the current line"),
    ("Code Editor", "Move Line Up / Down", "Alt+Up / Alt+Down", "Move the current line or selection up or down"),
    ("Code Editor", "Select Next Occurrence", "Ctrl+D", "Add the next occurrence of the word/selection as an extra caret"),
    ("Code Editor", "Split Selection into Lines", "Shift+Ctrl+L", "Place a caret at the end of every selected line"),
    ("Code Editor", "Add / Remove Extra Caret", "Alt+Click", "Toggle an additional editing caret at the clicked position"),
    ("Code Editor", "Collapse Extra Carets", "Esc", "Return to a single caret (or close popups / find bar)"),
    ("Designer", "Free Move / Resize (No Snap)", "Alt+Drag", "Move or resize controls without snapping to the grid"),
    ("Designer", "Nudge Selection", "Arrow Keys", "Move selected controls by one grid step (Shift+Arrows resizes)")
  ]
  result.add extras
