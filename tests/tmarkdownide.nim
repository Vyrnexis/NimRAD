## Tests for Markdown rendering (RichView) and syntax highlighting in NimRAD.
import std/[unittest, os, exitprocs]
import nimvcl
import ide/[mainform, session, ideeditors, uniteditor, findinfiles, quickopen, actions]

if not existsEnv("SDL_VIDEO_DRIVER"): putEnv("SDL_VIDEO_DRIVER", "offscreen")
putEnv("SDL_RENDER_DRIVER", "software")

let root = getTempDir() / ("nimrad-markdown-" & $getCurrentProcessId())
removeDir root
createDir root
addExitProc(proc() = removeDir root)

Application.init()
let ide = newIdeForm(settingsFile = root / "settings.json")
ide.showWindow(1280, 800)

suite "markdown viewer in IDE":
  test "external markdown files open rendered in RichView with source toggle and link navigation":
    let docDir = root / "docs"
    createDir docDir
    let linked = docDir / "guide.md"
    writeFile(linked, "# Guide\n\nSecond document.\n")
    let mainMd = docDir / "tutorial.md"
    writeFile(mainMd, """# NimRAD Tutorial

Welcome to **NimRAD**!

- Open [Guide](guide.md)
- Press `F9` to run

```nim
echo "hello"
```
""")
    let ed = ide.openExternalFile(mainMd, title = "Tutorial [RO]")
    check ed != nil
    check ed.hasMarkdownPreview
    check ed.markdownPreviewVisible
    check ed.previewView != nil
    check ed.previewView.visible
    check not ed.code.visible
    check ed.previewView.document.blocks.len == 5
    check ed.code.language == "markdown"

    # Toggle to highlighted source view and back.
    ed.showMarkdownPreview(false)
    check not ed.markdownPreviewVisible
    check not ed.previewView.visible
    check ed.code.visible
    ed.showMarkdownPreview(true)
    check ed.markdownPreviewVisible
    check ed.previewView.visible

    for bad in ["screenshot.png", "large.md", "binary.md", "absent.md"]:
      if bad == "large.md": writeFile(docDir / bad, newString(MaxFileSize + 1))
      elif bad != "absent.md": writeFile(docDir / bad, "a\0b")
      ed.onLinkClick(bad)
      check ide.activeEditor == ed
    ed.onLinkClick(linked)
    check ide.activeEditor == ed
    ed.showMarkdownPreview(false)
    writeFile(mainMd, "# Updated\n\n[Guide](guide.md)")
    check ed.reloadFromDisk()
    check not ed.markdownPreviewVisible
    check ed.previewView.document.blocks[0].runs[0].text == "Updated"
    check ed.previewView.document.blocks[1].runs[0].href == "guide.md"
    ed.showMarkdownPreview(true)
    writeFile(mainMd, "bad\0data")
    check not ed.reloadFromDisk()
    check ed.previewView.document.blocks[0].runs[0].text == "Updated"

    # Relative Markdown link opens the target file in a rendered tab.
    ed.onLinkClick("guide.md")
    let active = ide.activeEditor
    check active != nil
    check active != ed
    check active.hasMarkdownPreview
    check active.markdownPreviewVisible
    check active.previewView.document.blocks.len == 2

  test "Quick Open finds markdown files while Find in Files excludes them":
    let projDir = root / "proj"
    check ide.newApplication(projDir, "ProjMd")
    writeFile(projDir / "README.md", "# Project\n")
    let qo = quickOpenFiles(ide.project)
    let fif = projectFiles(ide.project, fsFolder)
    var qoHasMd, fifHasMd = false
    for f in qo:
      if f.extractFilename == "README.md": qoHasMd = true
    for f in fif:
      if f.extractFilename == "README.md": fifHasMd = true
    check qoHasMd
    check not fifHasMd

    var query = "README.md"
    ide.askQuickOpen = proc(initial: string, search: proc(q: string): seq[QuickOpenItem]):
        tuple[ok: bool, item: QuickOpenItem] =
      let items = search(query)
      result = (true, items[0])
    ide.refreshActions()
    check ide.acts[aQuickOpen].execute()
    let opened = ide.activeEditor
    check opened.markdownPreviewVisible
    check ide.acts[aNextPanel].execute()
    check ide.acts[aPreviousPanel].execute()
    check ide.activeControl == opened.markdownFocusTarget()
    check ide.activeControl == opened.previewView
    # Edit > Select All and Copy work on the rendered text, not the hidden source
    let old = editClipboardSet
    var clip = ""
    editClipboardSet = proc(s: string) = clip = s
    ide.editSelectAll()
    ide.editCopy()
    editClipboardSet = old
    check clip == "Project"
    writeFile(projDir / "README.md", "")
    check opened.reloadFromDisk()
    check opened.markdownFocusTarget() of Button
    writeFile(projDir / "README.md", "[Guide](guide.md)")
    check opened.reloadFromDisk()
    check ide.acts[aNextPanel].execute()
    check ide.acts[aPreviousPanel].execute()
    check ide.activeControl == opened.previewView
    query = "README.md:1"
    check ide.acts[aQuickOpen].execute()
    check not opened.markdownPreviewVisible
    check opened.code.visible
