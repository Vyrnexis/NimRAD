## unit1: the code of PomodoroForm. The form itself is described in unit1.nif.
{.push warning[UnusedImport]: off.}
import std/strutils
import nimvcl/prelude
import nimvcl/dsl/formload
# nimrad: imports begin
import nimvcl/controls/button
import nimvcl/controls/imagelist
import nimvcl/controls/label
import nimvcl/controls/menus
import nimvcl/controls/progressbar
import nimvcl/controls/statusbar
import nimvcl/controls/toggleswitch
import nimvcl/controls/trayicon
import nimvcl/core/timer
# nimrad: imports end
{.pop.}

const SessionSeconds = 25 * 60

loadForm PomodoroForm, "unit1.nif":
  var remaining: int
  var running: bool

proc fmtTime(secs: int): string =
  let m = secs div 60
  let s = secs mod 60
  align($m, 2, '0') & ":" & align($s, 2, '0')

proc syncUi(self: PomodoroForm) =
  self.TimeLabel.caption = fmtTime(self.remaining)
  self.ProgressBar1.position = SessionSeconds - self.remaining
  self.StartBtn.caption = if self.running: "&Pause" else: "&Start"
  if self.remaining == 0:
    self.TrayIcon1.imageIndex = 2
    self.TrayIcon1.tooltip = "Tray Pomodoro — Done!"
    self.StatusBar1.simpleText = "Session complete!"
  elif self.running:
    self.TrayIcon1.imageIndex = 1
    self.TrayIcon1.tooltip = "Tray Pomodoro — " & fmtTime(self.remaining)
    self.StatusBar1.simpleText = "Focusing (" & fmtTime(self.remaining) & " remaining)"
  else:
    self.TrayIcon1.imageIndex = 0
    self.TrayIcon1.tooltip = "Tray Pomodoro — Paused (" & fmtTime(self.remaining) & ")"
    self.StatusBar1.simpleText = "Paused"

proc FormCreate(self: PomodoroForm, sender: Control) =
  self.remaining = SessionSeconds
  self.running = false
  self.syncUi()
  self.TrayIcon1.show()

proc FormClose(self: PomodoroForm, sender: Form, action: var CloseAction) =
  if self.CloseToTray.checked and self.TrayIcon1.available:
    action = caHide
  else:
    action = caFree

proc StartBtnClick(self: PomodoroForm, sender: Control) =
  if self.remaining == 0:
    self.remaining = SessionSeconds
  self.running = not self.running
  self.TickTimer.enabled = self.running
  self.syncUi()

proc ResetBtnClick(self: PomodoroForm, sender: Control) =
  self.running = false
  self.TickTimer.enabled = false
  self.remaining = SessionSeconds
  self.syncUi()

proc TickTimerTimer(self: PomodoroForm, sender: Timer) =
  if self.remaining > 0:
    dec self.remaining
  if self.remaining == 0:
    self.running = false
    self.TickTimer.enabled = false
  self.syncUi()

proc TrayIcon1Click(self: PomodoroForm) =
  self.bringToFront()

proc MiShowClick(self: PomodoroForm, sender: MenuItem) =
  self.bringToFront()

proc MiStartPauseClick(self: PomodoroForm, sender: MenuItem) =
  self.StartBtnClick(self.StartBtn)

proc MiResetClick(self: PomodoroForm, sender: MenuItem) =
  self.ResetBtnClick(self.ResetBtn)

proc MiQuitClick(self: PomodoroForm, sender: MenuItem) =
  Application.terminate()
