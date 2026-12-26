## unit1: the code of ContactForm. The form itself is described in unit1.nif.
##
## The fields and the list are tied to `Contacts` (a DataSource) with `dataSource`
## and `dataField` in the form, so no code here copies values to and fro.
{.push warning[UnusedImport]: off.}
import std/strutils
import nimvcl/prelude
import nimvcl/dsl/formload
# nimrad: imports begin
import nimvcl/controls/button
import nimvcl/controls/calendar
import nimvcl/controls/checkbox
import nimvcl/controls/datasource
import nimvcl/controls/edit
import nimvcl/controls/formstorage
import nimvcl/controls/label
import nimvcl/controls/listview
import nimvcl/controls/maskedit
import nimvcl/controls/notifier
import nimvcl/controls/panel
import nimvcl/controls/searchedit
import nimvcl/controls/splitter
import nimvcl/controls/statusbar
import nimvcl/controls/taskdialog
import nimvcl/controls/validator
# nimrad: imports end
{.pop.}

type Contact = object
  name, email, phone, birthday: string
  favourite: bool

loadForm ContactForm, "unit1.nif":
  var people: DataList[Contact]

proc updateStatus(self: ContactForm) =
  let n = self.people.len
  self.StatusBar1.simpleText = $n & (if n == 1: " contact" else: " contacts")
  self.DeleteBtn.enabled = n > 0
  self.RemindBtn.enabled = n > 0

proc FormCreate(self: ContactForm, sender: Control) =
  self.people = newDataList(@[
    Contact(name: "Ada Lovelace", email: "ada@example.com", phone: "(020) 555-0110",
            birthday: "1815-12-10", favourite: true),
    Contact(name: "Alan Turing", email: "alan@example.com", phone: "(020) 555-0123",
            birthday: "1912-06-23"),
    Contact(name: "Grace Hopper", email: "grace@example.com", phone: "(212) 555-0145",
            birthday: "1906-12-09", favourite: true)])
  self.Contacts.data = self.people
  self.updateStatus()

proc ContactsIndexChange(self: ContactForm, sender: DataSource) =
  if self.people != nil: self.updateStatus()

proc ContactsDataChange(self: ContactForm, sender: DataSource) =
  if self.people != nil: self.updateStatus()

proc SearchEdit1Search(self: ContactForm, sender: Control) =
  ## Goes to the next contact with the text in its name.
  let text = self.SearchEdit1.text.strip().toLowerAscii
  if text.len == 0: return
  let n = self.people.len
  for step in 1 .. n:
    let i = (self.Contacts.index + step) mod n
    if text in self.people[i].name.toLowerAscii:
      self.Contacts.moveTo(i)
      return
  self.StatusBar1.simpleText = "No contact with \"" & text & "\""

proc AddBtnClick(self: ContactForm, sender: Control) =
  # false when the current contact has a value that a Validator refuses
  if self.Contacts.append(): self.activeControl = self.NameEdit

proc DeleteBtnClick(self: ContactForm, sender: Control) =
  self.DeleteDialog.title = "Delete " & self.Contacts.fieldText("name") & "?"
  if self.DeleteDialog.execute() and self.DeleteDialog.buttonIndex == 0:
    self.Contacts.delete()

proc RemindBtnClick(self: ContactForm, sender: Control) =
  let shown = self.Notifier1.notify("Call " & self.Contacts.fieldText("name"),
                                    self.Contacts.fieldText("phone"))
  if shown == 0: self.StatusBar1.simpleText = "This desktop shows no notifications"
