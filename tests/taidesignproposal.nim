## Tests for the pure offline A5 native NIF design proposal engine.
when not defined(nimradNoAi):
  import std/[assertions, json, strutils]
  import nimvcl/dsl/[nifform, props, props_std]
  import ide/aidesignproposal

  const
    BaseNif = """
(.nif27)
(form :Form1 Form
  (width 640)
  (height 480)
  (caption "Customer")
  (object :SaveBtn Button
    (left 20)
    (top 100)
    (caption "Save")
    (tag 42)
    (hint "Persist customer")
    (onClick saveBtnClick)))
"""

    BaseCode = """
## unit1: the code of Form1.
{.push warning[UnusedImport]: off.}
import nimvcl/prelude
import nimvcl/dsl/formload
# nimrad: imports begin
import nimvcl/controls/button
# nimrad: imports end
{.pop.}

loadForm Form1, "unit1.nif":
  var
    dirtyFlag: bool

proc saveBtnClick(self: Form1, sender: Control) =
  self.hint = "saved"

proc helper(x: int): int = x + 1

proc wrongFormSig(self: Form1) =
  discard
"""

  block edits_may_name_a_later_component:
    # From a live reply: the label came before the memo that it belongs to.
    let res = prepareDesign(BaseNif, BaseCode, """{"edits":[
      {"add":"Label","parent":"Form1","name":"NotesLabel","props":{"focusControl":"Notes"}},
      {"add":"Memo","parent":"Form1","name":"Notes","props":{"left":20}}]}""")
    doAssert "(focusControl Notes)" in res.nif
    doAssertRaises ValueError:
      discard prepareDesign(BaseNif, BaseCode, """{"edits":[
        {"add":"Label","parent":"Form1","name":"NotesLabel","props":{"focusControl":"Missing"}}]}""")

  block edits_add_and_modify_with_handler_and_imports:
    let reply = """{"edits":[
      {"add":"Edit","parent":"Form1","name":"Email","props":{"left":20}},
      {"name":"Email","props":{"top":20,"width":220,"placeholder":"a@b.com","onChange":"emailChanged"}}
    ]}"""
    let res = prepareDesign(BaseNif, BaseCode, reply)
    let tree = parseFormText(res.nif)
    doAssert tree.name == "Form1"
    doAssert tree.children.len == 2
    doAssert tree.children[0].name == "SaveBtn"
    doAssert tree.children[1].name == "Email"
    doAssert tree.children[1].className == "Edit"
    doAssert "(import" notin res.nif
    doAssert "(left 20)" in res.nif
    doAssert "(top 20)" in res.nif
    doAssert "(width 220)" in res.nif
    doAssert "(placeholder \"a@b.com\")" in res.nif
    doAssert "(onChange emailChanged)" in res.nif
    doAssert "import nimvcl/controls/edit" in res.code
    doAssert "import nimvcl/controls/button" in res.code
    doAssert "proc emailChanged(self: Form1, sender: Control) =" in res.code
    doAssert "self.hint = \"saved\"" in res.code
    doAssert "dirtyFlag: bool" in res.code
    doAssert "Added Edit Email (Form1)" in res.summary
    doAssert "emailChanged" in res.summary
    doAssert "synced imports" in res.summary

  block complete_nif_proposal_preserves_and_generates:
    let fullNif = """(.nif27)
(form :Form1 Form
  (width 640)
  (height 480)
  (caption "Customer")
  (object :SaveBtn Button
    (left 20)
    (top 100)
    (caption "Save")
    (tag 42)
    (hint "Persist customer")
    (onClick saveBtnClick))
  (object :Email Edit
    (left 20)
    (top 20)
    (onChange emailChanged)))
"""
    let escaped = escapeJson(fullNif)
    let reply = "{\"nif\":" & escaped & "}"
    let res = prepareDesign(BaseNif, BaseCode, reply)
    doAssert "(object :Email Edit" in res.nif
    doAssert "(onChange emailChanged)" in res.nif
    doAssert "import nimvcl/controls/edit" in res.code
    doAssert "proc emailChanged(self: Form1, sender: Control) =" in res.code
    doAssert "proc saveBtnClick(self: Form1, sender: Control) =" in res.code
    doAssert "self.hint = \"saved\"" in res.code

  block crlf_code_preserved:
    let crlfCode = BaseCode.replace("\n", "\r\n")
    let reply = """{"edits":[{"add":"Edit","parent":"Form1","name":"Email","props":{"onChange":"emailChanged"}}]}"""
    let res = prepareDesign(BaseNif, crlfCode, reply)
    doAssert "\r\n" in res.code
    doAssert res.code.count("\r\n") == res.code.count("\n")

  block composite_and_typed_props:
    let nifWithLabel = """(.nif27)
(form :Form1 Form
  (width 640)
  (height 480)
  (object :Title Label
    (caption "Hi")
    (font (size 12) (style (set fsBold)))
    (anchors (set akLeft akTop))))
"""
    let reply = """{"edits":[
      {"name":"Title","props":{
        "font":{"size":16},
        "color":"#336699",
        "anchors":["akLeft","akRight"],
        "margins.left":8
      }},
      {"add":"Timer","parent":"Form1","name":"Ticker","props":{"interval":500,"designLeft":12,"designTop":24,"onTimer":"tickerTick"}}
    ]}"""
    let res = prepareDesign(nifWithLabel, BaseCode, reply)
    doAssert "(size 16)" in res.nif
    doAssert "(style (set fsBold))" in res.nif
    doAssert "(rgb 0x336699)" in res.nif
    doAssert "(set akLeft akRight)" in res.nif
    doAssert "(margins (left 8))" in res.nif
    doAssert "(designLeft 12)" in res.nif
    doAssert "import nimvcl/core/timer" in res.code
    doAssert "proc tickerTick(self: Form1, sender: Timer) =" in res.code

  block shared_compatible_handler_and_existing_handler:
    let reply = """{"edits":[
      {"add":"Button","parent":"Form1","name":"CancelBtn","props":{"onClick":"saveBtnClick"}},
      {"add":"Button","parent":"Form1","name":"ApplyBtn","props":{"onClick":"sharedAction"}},
      {"add":"Button","parent":"Form1","name":"OkBtn","props":{"onClick":"sharedAction"}}
    ]}"""
    let res = prepareDesign(BaseNif, BaseCode, reply)
    doAssert res.code.count("proc saveBtnClick(") == 1
    doAssert res.code.count("proc sharedAction(") == 1

  block form_close_signature_and_no_change_event_idempotent:
    let reply = """{"edits":[
      {"name":"SaveBtn","props":{"onClick":"saveBtnClick"}},
      {"name":"Form1","props":{"onClose":"formClosed"}}
    ]}"""
    let res = prepareDesign(BaseNif, BaseCode, reply)
    doAssert "proc formClosed(self: Form1, sender: Form, action: var CloseAction) =" in res.code
    doAssert res.code.count("proc saveBtnClick(") == 1

  block collection_and_container_rules:
    let reply = """{"edits":[
      {"add":"PageControl","parent":"Form1","name":"Pages"},
      {"add":"TabSheet","parent":"Pages","name":"GeneralTab","props":{"caption":"General"}},
      {"add":"Edit","parent":"GeneralTab","name":"Email","props":{"left":12}},
      {"add":"StatusBar","parent":"Form1","name":"Bar"},
      {"add":"StatusPanel","parent":"Bar","name":"StatusText","props":{"text":"Ready"}}
    ]}"""
    let res = prepareDesign(BaseNif, BaseCode, reply)
    doAssert "(object :GeneralTab TabSheet" in res.nif
    doAssert "(object :StatusText StatusPanel" in res.nif

  block reject_invalid_events_and_signatures:
    # Event does not exist on class.
    doAssertRaises ValueError:
      discard prepareDesign(BaseNif, BaseCode,
        """{"edits":[{"name":"SaveBtn","props":{"onChange":"badHandler"}}]}""")
    # Invalid handler identifiers.
    for bad in ["", "1bad", "end", "proc", "a;b", "a__b", "a_"]:
      doAssertRaises ValueError:
        discard prepareDesign(BaseNif, BaseCode,
          "{\"edits\":[{\"add\":\"Edit\",\"parent\":\"Form1\",\"name\":\"Email\",\"props\":{\"onChange\":" & escapeJson(bad) & "}}]}")
    # Incompatible existing proc signatures.
    doAssertRaises ValueError:
      discard prepareDesign(BaseNif, BaseCode,
        """{"edits":[{"add":"Edit","parent":"Form1","name":"Email","props":{"onChange":"helper"}}]}""")
    doAssertRaises ValueError:
      discard prepareDesign(BaseNif, BaseCode,
        """{"edits":[{"add":"Edit","parent":"Form1","name":"Email","props":{"onChange":"wrongFormSig"}}]}""")
    # Incompatible signatures bound to the same new handler name.
    doAssertRaises ValueError:
      discard prepareDesign(BaseNif, BaseCode,
        """{"edits":[
          {"add":"Button","parent":"Form1","name":"Btn2","props":{"onClick":"clash"}},
          {"name":"Form1","props":{"onClose":"clash"}}
        ]}""")
    # Replacing or clearing an existing event handler.
    doAssertRaises ValueError:
      discard prepareDesign(BaseNif, BaseCode,
        """{"edits":[{"name":"SaveBtn","props":{"onClick":"otherClick"}}]}""")
    doAssertRaises ValueError:
      discard prepareDesign(BaseNif, BaseCode,
        """{"edits":[{"name":"SaveBtn","props":{"onClick":""}}]}""")

  block reject_non_preserving_complete_nif:
    # Dropping SaveBtn.
    let dropBtn = "(.nif27)\n(form :Form1 Form\n  (width 640)\n  (height 480)\n  (caption \"Customer\"))\n"
    doAssertRaises ValueError:
      discard prepareDesign(BaseNif, BaseCode, "{\"nif\":" & escapeJson(dropBtn) & "}")
    # Dropping an existing property (hint).
    let dropHint = BaseNif.replace("    (hint \"Persist customer\")\n", "")
    doAssertRaises ValueError:
      discard prepareDesign(BaseNif, BaseCode, "{\"nif\":" & escapeJson(dropHint) & "}")
    # Modifying an existing handler.
    let modEvent = BaseNif.replace("(onClick saveBtnClick)", "(onClick otherClick)")
    doAssertRaises ValueError:
      discard prepareDesign(BaseNif, BaseCode, "{\"nif\":" & escapeJson(modEvent) & "}")
    # Changing class of existing component.
    let modClass = BaseNif.replace("(object :SaveBtn Button", "(object :SaveBtn Label")
    doAssertRaises ValueError:
      discard prepareDesign(BaseNif, BaseCode, "{\"nif\":" & escapeJson(modClass) & "}")
    # Renaming root form.
    let renameRoot = BaseNif.replace("(form :Form1 Form", "(form :OtherForm Form")
    doAssertRaises ValueError:
      discard prepareDesign(BaseNif, BaseCode, "{\"nif\":" & escapeJson(renameRoot) & "}")
    # Reparenting existing component.
    let reparent = """(.nif27)
(form :Form1 Form
  (width 640)
  (height 480)
  (caption "Customer")
  (object :Box Panel
    (object :SaveBtn Button
      (left 20)
      (top 100)
      (caption "Save")
      (tag 42)
      (hint "Persist customer")
      (onClick saveBtnClick))))
"""
    doAssertRaises ValueError:
      discard prepareDesign(BaseNif, BaseCode, "{\"nif\":" & escapeJson(reparent) & "}")

  block reject_unsupported_sources_and_unsafe_inputs:
    # Retired .nfm source as original or reply.
    let legacyNfm = "object Form1: Form\n  caption = 'x'\nend\n"
    doAssertRaises ValueError:
      discard prepareDesign(legacyNfm, BaseCode, """{"edits":[{"name":"Form1","props":{"caption":"y"}}]}""")
    doAssertRaises ValueError:
      discard prepareDesign(BaseNif, BaseCode, "{\"nif\":" & escapeJson(legacyNfm) & "}")
    # Unit referencing retired .nfm.
    doAssertRaises ValueError:
      discard prepareDesign(BaseNif, "loadForm Form1, \"unit1.nfm\"\n",
        """{"edits":[{"name":"Form1","props":{"caption":"y"}}]}""")
    # Mismatched loadForm type.
    doAssertRaises ValueError:
      discard prepareDesign(BaseNif, "loadForm OtherForm, \"unit1.nif\"\n",
        """{"edits":[{"name":"Form1","props":{"caption":"y"}}]}""")
    # Inherited form source.
    let inheritedNif = "(.nif27)\n(form :Form2 Form2\n  (ancestor \"unit1.nif\"))\n"
    doAssertRaises ValueError:
      discard prepareDesign(inheritedNif, BaseCode, """{"edits":[{"name":"Form2","props":{"width":500}}]}""")
    # Linked Frame source.
    let frameNif = "(.nif27)\n(form :Form1 Form\n  (object :Header Frame\n    (frameSource \"header.nif\")))\n"
    doAssertRaises ValueError:
      discard prepareDesign(frameNif, BaseCode, """{"edits":[{"name":"Form1","props":{"width":500}}]}""")
    # Adding a Frame instance in reply.
    doAssertRaises ValueError:
      discard prepareDesign(BaseNif, BaseCode, """{"edits":[{"add":"Frame","parent":"Form1","name":"Sub"}]}""")
    # Unsupported directive.
    let badDir = "(.nif27)\n(.indexat 1 2)\n(form :Form1 Form)\n"
    doAssertRaises ValueError:
      discard prepareDesign(badDir, BaseCode, """{"edits":[{"name":"Form1","props":{"width":500}}]}""")
    # Unknown class, abstract class, nested Form.
    doAssertRaises ValueError:
      discard prepareDesign(BaseNif, BaseCode, """{"edits":[{"add":"NoSuchWidget","parent":"Form1","name":"W"}]}""")
    doAssertRaises ValueError:
      discard prepareDesign(BaseNif, BaseCode, """{"edits":[{"add":"Control","parent":"Form1","name":"W"}]}""")
    doAssertRaises ValueError:
      discard prepareDesign(BaseNif, BaseCode, """{"edits":[{"add":"Form","parent":"Form1","name":"Sub"}]}""")
    # Invalid containment (Edit inside Button, Edit inside PageControl, TabSheet inside Form).
    doAssertRaises ValueError:
      discard prepareDesign(BaseNif, BaseCode, """{"edits":[{"add":"Edit","parent":"SaveBtn","name":"Sub"}]}""")
    doAssertRaises ValueError:
      discard prepareDesign(BaseNif, BaseCode, """{"edits":[
        {"add":"PageControl","parent":"Form1","name":"Pc"},
        {"add":"Edit","parent":"Pc","name":"Sub"}
      ]}""")
    doAssertRaises ValueError:
      discard prepareDesign(BaseNif, BaseCode, """{"edits":[{"add":"TabSheet","parent":"Form1","name":"Tab1"}]}""")
    # Image properties rejected offline.
    doAssertRaises ValueError:
      discard prepareDesign(BaseNif, BaseCode, """{"edits":[{"add":"ImageControl","parent":"Form1","name":"Pic","props":{"picture":"/etc/passwd"}}]}""")
    # NUL byte and invalid UTF-8.
    doAssertRaises ValueError:
      discard prepareDesign(BaseNif, BaseCode, "{\"edits\":[{\"name\":\"Form1\",\"props\":{\"caption\":\"a\0b\"}}]}")
    doAssertRaises ValueError:
      discard prepareDesign(BaseNif & "\xFF", BaseCode, """{"edits":[{"name":"Form1","props":{"width":500}}]}""")
    # Reserved / colliding / loadForm field names.
    doAssertRaises ValueError:
      discard prepareDesign(BaseNif, BaseCode, """{"edits":[{"add":"Edit","parent":"Form1","name":"caption"}]}""")
    doAssertRaises ValueError:
      discard prepareDesign(BaseNif, BaseCode, """{"edits":[{"add":"Edit","parent":"Form1","name":"Save_btn"}]}""")
    doAssertRaises ValueError:
      discard prepareDesign(BaseNif, BaseCode, """{"edits":[{"add":"Edit","parent":"Form1","name":"dirtyFlag"}]}""")
    doAssertRaises ValueError:
      discard prepareDesign(BaseNif, BaseCode, """{"edits":[{"name":"Form1","props":{"caption":"a\u0000b"}}]}""")
    doAssertRaises ValueError:
      discard prepareDesign(BaseNif, BaseCode, """{"edits":[{"name":"Form1","props":{"caption":"\uD800"}}]}""")

  block reject_strict_json_and_property_type_errors:
    # Duplicate keys, both nif & edits, empty edits, trailing data, markdown fence.
    doAssertRaises ValueError:
      discard prepareDesign(BaseNif, BaseCode, """{"nif":"x","nif":"y"}""")
    doAssertRaises ValueError:
      discard prepareDesign(BaseNif, BaseCode, """{"nif":"(.nif27)\n(form :Form1 Form)","edits":[]}""")
    doAssertRaises ValueError:
      discard prepareDesign(BaseNif, BaseCode, """{"edits":[]}""")
    doAssertRaises ValueError:
      discard prepareDesign(BaseNif, BaseCode, """{"edits":[{"name":"Form1","props":{"width":700}}]} trailing""")
    doAssertRaises ValueError:
      discard prepareDesign(BaseNif, BaseCode, "```json\n{\"edits\":[]}\n```")
    doAssertRaises ValueError:
      discard prepareDesign(BaseNif, BaseCode, """{"edits":[{"name":"Form1","props":{"left":1,"left":2}}]}""")
    # Wrong property types, unknown props, bad enum/set/color, negative width, dangling object ref.
    for badProps in [
      """{"left":"twenty"}""",
      """{"unknownProp":1}""",
      """{"width":-10}""",
      """{"opacity":2.0}""",
      """{"color":"red"}""",
      """{"anchors":["akLeft","akBogus"]}""",
      """{"anchors.akLeft":true}""",
      """{"font.size":0}""",
      """{"visible":1}""",
      """{"popupMenu":"NoSuchMenu"}""",
      """{"popupMenu":"SaveBtn"}"""
    ]:
      doAssertRaises ValueError:
        discard prepareDesign(BaseNif, BaseCode,
          "{\"edits\":[{\"name\":\"Form1\",\"props\":" & badProps & "}]}")
    # Wrong int vs float on pkInt, unknown enum on Edit.
    doAssertRaises ValueError:
      discard prepareDesign(BaseNif, BaseCode,
        """{"edits":[{"add":"Edit","parent":"Form1","name":"Email","props":{"maxLength":3.5}}]}""")
    doAssertRaises ValueError:
      discard prepareDesign(BaseNif, BaseCode,
        """{"edits":[{"add":"Edit","parent":"Form1","name":"Email","props":{"borderStyle":"ebInvalid"}}]}""")
    # Non-stored property rejected.
    doAssertRaises ValueError:
      discard prepareDesign(BaseNif, BaseCode,
        """{"edits":[{"add":"CheckBox","parent":"Form1","name":"Chk","props":{"checked":true}}]}""")
    # Unexpected key in edit op.
    doAssertRaises ValueError:
      discard prepareDesign(BaseNif, BaseCode,
        """{"edits":[{"delete":"SaveBtn"}]}""")
    # Exceeding max reply size.
    doAssertRaises ValueError:
      discard prepareDesign(BaseNif, BaseCode, repeat(' ', MaxReplyBytes + 1))

  block unnamed_components_are_kept_but_never_added:
    const Anonymous = """(.nif27)
(form :Form1 Form
  (object . Label
    (caption "Old")))
"""
    let kept = prepareDesign(Anonymous, BaseCode,
      "{\"nif\":" & escapeJson(Anonymous) & "}")
    doAssert "(caption \"Old\")" in kept.nif
    # An addition would not appear in the summary, nor have its properties checked.
    for (old, changed) in [
      ("(caption \"Old\")", "(caption \"Old\")\n    (onClick labelClick)"),
      ("(caption \"Old\")))", "(caption \"Old\"))\n  (object . Label (caption \"New\")))"),
      ("(caption \"Old\")))", "(caption \"Old\"))\n  (object . Button (caption \"New\")))")
    ]:
      let reply = Anonymous.replace(old, changed)
      doAssert reply != Anonymous
      doAssertRaises ValueError:
        discard prepareDesign(Anonymous, BaseCode, "{\"nif\":" & escapeJson(reply) & "}")

  block stand_in_custom_props_preserved:
    discard registerStandIn("TestBadge", classByName("Panel"))
    defer: removeStandIns()
    let customNif = """(.nif27)
(form :Form1 Form
  (width 640)
  (height 480)
  (object :Badge1 TestBadge
    (left 10)
    (customTag "keep")))
"""
    let res = prepareDesign(customNif, BaseCode,
      """{"edits":[{"add":"Edit","parent":"Form1","name":"Email","props":{"left":20}}]}""")
    doAssert "(customTag \"keep\")" in res.nif
    # Dropping stand-in custom property in complete NIF fails.
    let droppedCustom = customNif.replace("\n    (customTag \"keep\")", "")
    doAssert droppedCustom != customNif
    doAssertRaises ValueError:
      discard prepareDesign(customNif, BaseCode, "{\"nif\":" & escapeJson(droppedCustom) & "}")
