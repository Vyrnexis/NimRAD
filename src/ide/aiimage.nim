## Pictures for an AI request. A worker decodes each one, scales it and encodes it
## again, so the bytes on show are the bytes that are sent, without any metadata.

when defined(nimradNoAi):
  {.error: "AI-free builds must not import aiimage".}

import std/[base64, os, strutils]
import nimvcl
from sdl3 import getClipboardData, hasClipboardData, sdlFree
import ./[apiprotocol, sha1hex]

const
  MaxPictures* = 3
  MaxSourceBytes = 20 * 1024 * 1024
  MaxPixels = 40_000_000
  MaxSide = 1568                 # Larger pictures are scaled down by the providers anyway.
  MaxPictureBytes = 1536 * 1024

func be(data: string, at, size: int): int =
  result = 0
  for i in at ..< at + size: result = result shl 8 or ord(data[i])

func headerSize(data: string): tuple[w, h: int] =
  ## From the header alone, so a small file cannot unpack into gigabytes first.
  ## Zero for anything but PNG and JPEG.
  result = (0, 0)
  if data.len >= 24 and data.startsWith("\x89PNG\r\n\x1A\n") and data[12..15] == "IHDR":
    return (data.be(16, 4), data.be(20, 4))
  if not data.startsWith("\xFF\xD8"): return
  var at = 2
  while at + 9 <= data.len and data[at] == '\xFF':
    let marker = ord(data[at + 1])
    if marker == 0xFF: inc at
    elif marker in 0xC0..0xCF and marker notin [0xC4, 0xC8, 0xCC]:
      return (data.be(at + 7, 2), data.be(at + 5, 2))
    elif marker in 0xD0..0xD7 or marker == 0x01: at += 2
    else: at += 2 + max(data.be(at + 2, 2), 2)

proc need(ok: bool, reason: string) =
  if not ok: raise newException(ValueError, reason)

proc encoded(image: Image): Picture =
  let small = image.scaledImage(MaxSide).flattened()
  result = Picture(media: "image/png", width: small.width, height: small.height)
  var bytes = small.encode(ifPng)
  if bytes.len > MaxPictureBytes:
    result.media = "image/jpeg"
    bytes = small.encode(ifJpeg, 85)
  need(bytes.len <= MaxPictureBytes, "The picture is still larger than 1.5 MB after scaling")
  result.bytes = bytes.len
  result.hash = sha1Hex(bytes)
  result.data = encode(bytes)
  result.raw = move bytes

proc decodePicture*(data: string): Picture =
  ## Worker only. Raises ValueError with a message to show.
  result = Picture()
  need(data.len in 1..MaxSourceBytes, "Choose a picture up to 20 MB")
  let (w, h) = headerSize(data)
  need(w > 0 and h > 0, "Only PNG and JPEG pictures can be attached")
  need(w <= MaxPixels div h, "The picture has more than 40 million pixels")
  try: result = encoded(imageFromMemory(data))
  except ImageError: raise newException(ValueError, "The picture is damaged")

proc readPicture*(path: string): Picture =
  ## Worker only. Raises ValueError with a message to show.
  result = Picture()
  try:
    let info = getFileInfo(path)
    need(info.kind == pcFile and not info.isSpecial, "Choose a regular picture file")
    need(info.size in 1..MaxSourceBytes, "Choose a picture file up to 20 MB")
    var data = newString(info.size)
    let file = open(path)
    defer: file.close()
    data.setLen(file.readBuffer(addr data[0], data.len))
    result = decodePicture(data)
  except IOError, OSError: raise newException(ValueError, "Cannot read the picture")

proc clipboardPicture*(): string =
  ## The PNG or JPEG bytes, still encoded, so a worker can check the size first.
  result = ""
  for kind in ["image/png", "image/jpeg"]:
    if not hasClipboardData(kind.cstring): continue
    var size: csize_t = 0
    let data = getClipboardData(kind.cstring, size)
    if data == nil: continue
    defer: sdlFree(data)
    if size == 0 or size > csize_t(MaxSourceBytes): continue
    result = newString(int(size))
    copyMem(addr result[0], data, int(size))
    return

proc pixels*(image: Image): string =
  ## Packed RGBA, which can move to a worker.
  let row = image.width * 4
  result = newString(row * image.height)
  for y in 0 ..< image.height:
    copyMem(addr result[y * row], addr image.surface.pixels[y * image.surface.pitch], row)

proc packPicture*(width, height: int, pixels: string): Picture =
  ## Worker only.
  result = Picture()
  need(width > 0 and height > 0 and width <= MaxPixels div height, "The picture has more than 40 million pixels")
  try: result = encoded(imageFromRgba(width, height, pixels.toOpenArrayByte(0, pixels.high)))
  except ImageError: raise newException(ValueError, "The picture cannot be used")

func describe*(p: Picture): string =
  result = $p.width & "×" & $p.height & ", " & $max(p.bytes div 1024, 1) & " KB, " & p.hash[0..7]

proc showPicture*(p: Picture, attach: bool): bool =
  ## The exact picture that would be sent. True once the user wants to attach it.
  let d = newForm(nil, 860, 680)
  defer: d.freeWindow()
  d.caption = if attach: "Attach This Picture?" else: "Attached Picture"
  d.position = poScreenCenter
  d.constraints = constraints(minWidth = 420, minHeight = 320)
  let note = newLabel(d, "The AI gets exactly this picture, " & p.describe() & ". The file's name, " &
    "place and other details are removed. NimRAD cannot hide private text in a picture, so check it.")
  note.align = alTop
  note.height = 48
  note.margins = spacing(12, 8, 12, 4)
  note.wordWrap = true
  let footer = newPanel(d)
  footer.align = alBottom
  footer.height = 56
  footer.borderStyle = pbNone
  footer.padding = spacing(12, 10, 12, 10)
  proc answer(caption: string, choice: ModalResult): Button =
    result = newButton(footer, caption, 0, 0, 96, 34)
    result.align = alRight
    result.margins = spacing(8, 0, 0, 0)
    result.modalResult = choice
  answer(if attach: "Cancel" else: "Close", mrCancel).isCancel = true
  if attach: answer("&Attach", mrOk).isDefault = true
  let view = newImageControl(d)
  view.align = alClient
  view.stretch = true
  view.proportional = true
  view.picture = imageFromMemory(p.raw)
  result = d.showModal() == mrOk
