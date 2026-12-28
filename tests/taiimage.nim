## Pictures: what is read, what is sent, and to which wire format.
when not defined(nimradNoAi) and defined(posix):
  import std/[assertions, base64, json, os, strutils, tempfiles]
  import nimvcl/graphics/[color, image]
  import ide/[acpprotocol, aiimage, apiprotocol]

  proc fails(path, why: string) =
    try:
      discard readPicture(path)
      doAssert false, path
    except ValueError as e: doAssert why in e.msg, e.msg

  proc main() =
    let root = createTempDir("picture-", "")
    defer: removeDir(root)
    let mock = newImage(320, 200, rgb(250, 250, 250))
    for x in 20..200: mock.setPixel(x, 40, rgb(20, 40, 200))
    let plain = mock.encode(ifPng)
    # A text chunk stands for the metadata that a real picture can carry.
    proc chunk(kind, data: string): string =
      result = "\0\0\0" & char(data.len) & kind & data & "\0\0\0\0"
    writeFile(root / "a.png", plain[0 ..< 33] & chunk("tEXt", "GPS\0secret-place") & plain[33 .. ^1])
    let p = readPicture(root / "a.png")
    let bytes = decode(p.data)
    doAssert p.media == "image/png" and (p.width, p.height) == (320, 200) and p.bytes == bytes.len
    doAssert "secret-place" notin bytes and imageFromMemory(bytes).getPixel(100, 40) == rgb(20, 40, 200)
    doAssert readPicture(root / "a.png").hash == p.hash and "320×200" in p.describe()

    # Large ones shrink, JPEG works, and transparency goes on white.
    let big = newImage(3000, 1000, rgb(9, 9, 9))
    writeFile(root / "b.jpg", big.encode(ifJpeg))
    let small = readPicture(root / "b.jpg")
    doAssert (small.width, small.height) == (1568, 522)
    let clear = newImage(4, 4)
    let packed = packPicture(4, 4, clear.pixels())
    doAssert imageFromMemory(decode(packed.data)).getPixel(1, 1) == rgb(255, 255, 255)
    doAssertRaises ValueError: discard packPicture(100000, 100000, "xxxx")

    # A tiny file that claims a gigantic picture is refused before it is decoded.
    var bomb = plain
    bomb[16..23] = "\0\0\xFF\xFF\0\0\xFF\xFF"
    writeFile(root / "bomb.png", bomb)
    fails(root / "bomb.png", "40 million")
    writeFile(root / "cut.png", plain[0 .. 60])
    fails(root / "cut.png", "damaged")
    writeFile(root / "text.png", "not a picture at all, only text")
    fails(root / "text.png", "Only PNG and JPEG")
    writeFile(root / "empty.png", "")
    fails(root / "empty.png", "up to 20 MB")
    fails(root / "missing.png", "Cannot read")
    fails(root, "regular picture file")
    doAssert execShellCmd("mkfifo " & quoteShell(root / "pipe.png")) == 0
    fails(root / "pipe.png", "regular picture file")

    # The request body stays small until the worker puts the data in.
    for kind in ApiKind:
      let message = firstMessage(kind, "What is this?", [p])
      let body = $message
      doAssert p.data notin body and body.len < 1000
      let sent = parseJson(withPictures(body, [p]))[0]
      case kind
      of akOpenAi:
        doAssert sent["content"][1]["image_url"]["url"].getStr() == "data:image/png;base64," & p.data
      of akAnthropic:
        doAssert sent["content"][0]["source"]["data"].getStr() == p.data
        doAssert sent["content"][1]["text"].getStr() == "What is this?"
      of akGemini:
        doAssert sent["parts"][0]["inlineData"]["data"].getStr() == p.data
      # Text that names a picture stays text.
      for text in ["nimrad-picture-" & p.hash, "\"data\":\"nimrad-picture-" & p.hash & "\""]:
        doAssert withPictures($firstMessage(kind, text, [p]), [p]).count(p.data) == 1
      doAssert $firstMessage(kind, "x") == $firstMessage(kind, "x", [])

    # Only what a provider says about its models counts.
    let router = parseModels(akOpenAi, """{"data":[
      {"id":"sees","architecture":{"input_modalities":["text","image"]}},
      {"id":"blind","architecture":{"input_modalities":["text"]}},{"id":"quiet"}]}""", false)
    doAssert (router[0].vision, router[1].vision, router[2].vision) == (viYes, viNo, viUnknown)
    let claude = parseModels(akAnthropic, """{"data":[
      {"id":"a","capabilities":{"image_input":{"supported":true}}},
      {"id":"b","capabilities":{"image_input":{"supported":false}}},{"id":"c"}]}""", false)
    doAssert (claude[0].vision, claude[1].vision, claude[2].vision) == (viYes, viNo, viUnknown)

    # An ACP agent gets a picture only after it said that it takes them.
    for (takes, session) in [(true, "{\"sessionId\":\"s\"}"), (false, "{\"sessionId\":\"s\"}"),
        (true, "{\"sessionId\":\"s\",\"configOptions\":[]}")]:
      var acp = AcpProtocol()
      var chunk = ""
      discard acp.beginAcp("look", "", "", AcpOptions(cwd: "/", pictures: @[p]))
      discard acp.receive($(%*{"jsonrpc": "2.0", "id": 1, "result": {"protocolVersion": 1,
        "agentCapabilities": {"promptCapabilities": {"image": takes}}}}), chunk)
      let next = acp.receive("{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":" & session & "}", chunk)
      if takes:
        doAssert parseJson(next)["params"]["prompt"][1]["data"].getStr() == p.data, next
      else: doAssert acp.done and not acp.prompted and "does not accept pictures" in acp.error and p.data notin next

  main()
  echo "ok"
