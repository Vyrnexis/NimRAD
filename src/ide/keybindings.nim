## Per-user IDE command bindings. Validate a complete snapshot before updating
## any Action, so a bad reload leaves menus and dispatch in sync.
import std/[os, parsejson, streams]
import nimvcl
import ./actions, ./fileio

proc keybindingsPath*(settingsFile: string): string =
  result = settingsFile.parentDir() / "keybindings.json"

proc parseOverrides(text: string): seq[ShortcutOverride] =
  # Stream the top-level members so duplicate JSON names cannot silently win.
  result = @[]
  var p = JsonParser()
  p.open(newStringStream(text), "keybindings.json")
  defer: p.close()
  template advance() =
    p.next()
    if p.kind == jsonError: raise newException(ValueError, p.errorMsg())
  advance()
  if p.kind != jsonObjectStart: raise newException(ValueError, "Expected a JSON object")
  advance()
  while p.kind != jsonObjectEnd:
    if p.kind != jsonString: raise newException(ValueError, "Expected a command ID")
    let id = p.str()
    var keys: seq[string] = @[]
    advance()
    case p.kind
    of jsonNull: discard
    of jsonString: keys.add(p.str())
    of jsonArrayStart:
      advance()
      while p.kind == jsonString:
        keys.add(p.str())
        advance()
      if keys.len == 0 or p.kind != jsonArrayEnd:
        raise newException(ValueError, id & " needs a non-empty array of shortcuts")
    else: raise newException(ValueError, id & " needs a shortcut, array or null")
    result.add((id, keys))
    advance()
  advance()
  if p.kind != jsonEof: raise newException(ValueError, "Unexpected trailing data")

proc validated(text: string): seq[ShortcutBinding] =
  let overrides = parseOverrides(text)
  let bindings = resolveShortcuts(defaultBindings(), overrides)
  # These keys belong to the editor even when no IDE command uses them.
  let reserved = ["Ctrl+G", "Ctrl+/", "Ctrl+K", "Ctrl+Shift+D", "Ctrl+Shift+K",
                  "Alt+Up", "Alt+Down", "Ctrl+D", "Ctrl+Shift+L", "Ctrl+Shift+[",
                  "Ctrl+Shift+]", "Ctrl+Y", "Ctrl+Shift+Y", "Ctrl+Enter", "Ctrl+Backspace",
                  "Ctrl+Left", "Ctrl+Right", "Ctrl+Up", "Ctrl+Down", "Ctrl+Home",
                  "Ctrl+End", "Ctrl+Shift+Left", "Ctrl+Shift+Right", "Ctrl+Shift+Home",
                  "Ctrl+Shift+End"]
  for binding in bindings:
    for sc in binding.keys:
      if $sc in reserved:
        raise newException(ValueError, binding.id & ": " & $sc & " is used by the code editor")
      if sc.shift * {ssCtrl, ssAlt} == {} and sc.key notin [
          keyF1, keyF2, keyF3, keyF4, keyF5, keyF6, keyF7, keyF8, keyF9,
          keyF10, keyF11, keyF12]:
        raise newException(ValueError, binding.id & ": use Ctrl or Alt with " & $sc)
  result = bindings

proc install(acts: IdeActions, bindings: seq[ShortcutBinding]) =
  let defaults = defaultBindings()
  acts.customized = {}
  for id in ActId:
    let keys = bindings[ord(id)].keys
    if keys != defaults[ord(id)].keys: acts.customized.incl(id)
    acts[id].secondaryShortcuts = if keys.len > 1: keys[1..^1] else: @[]
    acts[id].shortcut = if keys.len > 0: keys[0] else: noShortcut
  if acts.onChanged != nil: acts.onChanged()

proc applyKeybindings*(acts: IdeActions, text: string) =
  ## Apply a complete JSON profile, or "{}" to restore the original shortcuts.
  acts.install(validated(text))

proc saveKeybindings*(acts: IdeActions, path, text, original: string, existed: bool) =
  ## Reject conflicting edits on disk. Only update actions after a successful save.
  let bindings = validated(text)
  if existed:
    # The settings folder or the file itself may be a link (dotfile managers):
    # write to what it points at, the link stays.
    writeFileAtomicIfUnchanged(canonicalPath(path), text, original)
  else:
    createDir(path.parentDir())
    if not writeNewPrivateFile(path, text):
      raise newException(IOError, "Profile created elsewhere. Reload before saving.")
  acts.install(bindings)

proc reloadKeybindings*(acts: IdeActions, path: string): string =
  ## Return an error for display, keeping the last valid bindings on failure.
  result = ""
  try:
    if fileExists(path): acts.applyKeybindings(readFile(path))
    else: acts.applyKeybindings("{}")
  except CatchableError as err:
    result = path & ": " & err.msg
