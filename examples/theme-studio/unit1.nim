## unit1: the code of ThemeStudioForm. The form itself is described in unit1.nif.
{.push warning[UnusedImport]: off.}
import nimvcl/prelude
import nimvcl/dsl/formload
# nimrad: imports begin
import nimvcl/controls/button
import nimvcl/controls/colordialog
import nimvcl/controls/flowpanel
import nimvcl/controls/fontdialog
import nimvcl/controls/label
import nimvcl/controls/panel
import nimvcl/controls/statusbar
import nimvcl/controls/toggleswitch
# nimrad: imports end
{.pop.}

loadForm ThemeStudioForm, "unit1.nif":
  var editCount: int

proc refreshStatus(self: ThemeStudioForm) =
  let f = self.SampleLabel.font
  let fam = if f.family.len > 0: f.family else: "default"
  self.StatusBar1.simpleText =
    "Colour: " & $self.PreviewPanel.color &
    "  |  Font: " & fam & " " & $f.size & "pt" &
    "  |  Edits: " & $self.editCount

proc applyAccent(self: ThemeStudioForm, c: Color) =
  inc self.editCount
  self.PreviewPanel.color = c
  self.refreshStatus()

proc FormCreate(self: ThemeStudioForm, sender: Control) =
  self.Picker1.selectedColor = self.PreviewPanel.color
  self.refreshStatus()

proc Picker1Change(self: ThemeStudioForm, sender: Control) =
  self.applyAccent(self.Picker1.selectedColor)

proc Swatches1Pick(self: ThemeStudioForm, sender: Control, color: Color) =
  self.Picker1.selectedColor = color
  self.applyAccent(color)

proc PickColorBtnClick(self: ThemeStudioForm, sender: Control) =
  self.ColorDlg.color = self.PreviewPanel.color
  if self.ColorDlg.executeModal():
    self.Picker1.selectedColor = self.ColorDlg.color
    self.applyAccent(self.ColorDlg.color)

proc PickFontBtnClick(self: ThemeStudioForm, sender: Control) =
  self.FontDlg.font = self.SampleLabel.font
  if self.FontDlg.executeModal():
    inc self.editCount
    self.SampleLabel.font = self.FontDlg.font
    self.refreshStatus()

proc DarkSwitchChange(self: ThemeStudioForm, sender: Control) =
  Application.theme = if self.DarkSwitch.checked: themeDark() else: themeLight()
