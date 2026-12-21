## unit1: the code of MiniCodeDiffForm. The form itself is described in unit1.nif.
{.push warning[UnusedImport]: off.}
import std/os
import nimvcl/prelude
import nimvcl/dsl/formload
# nimrad: imports begin
import nimvcl/controls/actions
import nimvcl/controls/codeedit
import nimvcl/controls/dialogs
import nimvcl/controls/diffview
import nimvcl/controls/findbar
import nimvcl/controls/menus
import nimvcl/controls/pagecontrol
import nimvcl/controls/panel
import nimvcl/controls/statusbar
import nimvcl/controls/toolbar
# nimrad: imports end
{.pop.}

const StarterCode = """import std/strutils

proc greet(name: string): string =
  "Hello, " & name.strip() & "!"

echo greet("NimRAD")
"""

loadForm MiniCodeDiffForm, "unit1.nif":
  var baseline: string
  var currentFile: string

proc FormCreate(self: MiniCodeDiffForm, sender: Control) =
  self.baseline = StarterCode
  self.CodeEdit1.text = StarterCode
  self.DiffView1.setTexts(self.baseline, self.CodeEdit1.text,
                          leftCaption = "Baseline", rightCaption = "Current")

proc ActOpenExecute(self: MiniCodeDiffForm, sender: Action) =
  if self.OpenDlg.executeModal():
    self.currentFile = self.OpenDlg.fileName
    let content = readFile(self.currentFile)
    self.baseline = content
    self.CodeEdit1.text = content
    self.StatusBar1.simpleText = "Opened " & extractFilename(self.currentFile)

proc ActSaveExecute(self: MiniCodeDiffForm, sender: Action) =
  if self.SaveDlg.executeModal():
    self.currentFile = self.SaveDlg.fileName
    writeFile(self.currentFile, self.CodeEdit1.text)
    self.StatusBar1.simpleText = "Saved " & extractFilename(self.currentFile)

proc ActSnapshotExecute(self: MiniCodeDiffForm, sender: Action) =
  self.baseline = self.CodeEdit1.text
  self.StatusBar1.simpleText = "Updated comparison baseline"

proc ActCompareExecute(self: MiniCodeDiffForm, sender: Action) =
  self.DiffView1.setTexts(self.baseline, self.CodeEdit1.text,
                          leftCaption = "Baseline", rightCaption = "Current")
  self.Pages1.activePageIndex = 1
  self.StatusBar1.simpleText = "Comparing baseline against current editor"
