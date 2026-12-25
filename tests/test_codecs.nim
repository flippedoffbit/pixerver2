## Rules every registered format has to meet, built in or from `extensions/`.
## A new format is covered without writing a test. For formats that are only
## read, put a few small files in `extensions/<name>/samples/`.

import std/[options, os, strutils, unittest]

import pixerver2/rawimage
import pixerver2/imagecodecs
import pixerver2/imagecodecs/common
import pixerver2/imagecodecs/extensions
import pixerver2/pipeline
import pixerver2/spec

proc testImage(width, height: int; format = rgba8; alpha = false; padding = 0): RawImage =
  ## A gradient. Row padding is filled with junk that must not be encoded.
  let bpp = bytesPerPixel(format)
  result = initRawImage(width, height, format, stride = width * bpp + padding)
  result.alphaMode = if alpha: alphaStraight else: alphaNone
  for b in result.data.mitems: b = 0xEE
  for y in 0 ..< height:
    for x in 0 ..< width:
      let at = result.rowOffset(y) + x * bpp
      let rgba = [x * 255 div max(1, width - 1), y * 255 div max(1, height - 1), 128,
                  if alpha: 255 - x * 200 div width else: 255]
      for c, value in rgba:
        if format == rgba8:
          result.data[at + c] = uint8(value)
        else:
          cast[ptr uint16](addr result.data[at + c * 2])[] = uint16(value * 257)

proc attempt(codec: ImageCodec; data: openArray[uint8]): string =
  ## "" when `data` decodes to a consistent image or is refused properly.
  try:
    let image = decode(codec, data)
    if not image.isValid() or image.width < 1 or image.height < 1:
      result = "returned an inconsistent image"
  except CatchableError:
    discard
  except Defect as e:
    # In the service a Defect takes the worker thread down.
    result = "crashed with " & $e.name & ": " & e.msg

iterator damaged(data: seq[uint8]): seq[uint8] =
  ## Truncated and corrupted copies, the same ones on every run.
  for i in 0 .. 24:
    yield data[0 ..< data.len * i div 25]
  for i in 0 ..< min(16, data.len):
    for value in [0'u8, 0x7F, 0xFF]:
      var copy = data
      copy[i] = value
      yield copy
  var seed = 12345'u32
  for _ in 0 ..< 60:
    var copy = data
    for _ in 0 .. 2:
      seed = seed * 1103515245'u32 + 12345
      copy[int(seed shr 8) mod copy.len] = uint8(seed shr 24)
    yield copy

suite "every format":
  for codec in allCodecs():
    let name = codecName(codec)

    if canEncode(codec) and canDecode(codec):
      test name & ": a picture over the pixel limit is refused":
        let data = encode(codec, testImage(64, 48), nil)
        let before = decodePixelLimit
        decodePixelLimit = 1000
        try:
          expect CodecError:
            discard decode(codec, data)
        finally:
          decodePixelLimit = before
        check decode(codec, data).width == 64

    if canEncode(codec):
      test name & ": written files are recognized and read back":
        for (width, height) in [(64, 48), (33, 17), (1, 1), (1, 9), (9, 1)]:
          for alpha in [false, true]:
            checkpoint($width & "x" & $height & " alpha=" & $alpha)
            let image = testImage(width, height, alpha = alpha, padding = 12)
            let data = encode(codec, image, nil)
            check data.len > 0
            if definition(codec).sniff != nil:
              check sniffCodec(data) == some(codec)
            if canDecode(codec):
              let back = decode(codec, data)
              check back.isValid()
              check (back.width, back.height) == (width, height)

      test name & ": colors survive":
        if canDecode(codec):
          # A flat color, so that lossy formats have nothing to lose.
          var image = initRawImage(16, 16)
          image.alphaMode = alphaNone
          for i in 0 ..< 256:
            for c, value in [200'u8, 100, 50, 255]: image.data[i * 4 + c] = value
          let back = toRgba8(decode(codec, encode(codec, image, nil)))
          let at = back.rowOffset(8) + 8 * 4
          for c, value in [200, 100, 50, 255]:
            checkpoint("channel " & $c & ": " & $back.data[at + c])
            check abs(back.data[at + c].int - value) <= 6

      test name & ": 16-bit images are accepted":
        check encode(codec, testImage(20, 10, rgba16), nil).len > 0

      test name & ": works in the conversion pipeline":
        let source = encode(codecPng, testImage(80, 60), nil)
        let prepared = prepareOutput(decodeSource(source).image, OutputPlan(settings: "{}"))
        let output = render(prepared, codec, ResolutionPlan(width: 40))
        check (output.width, output.height) == (40, 30)
        if canDecode(codec):
          check decodeSource(output.data, extensionFor(codec)).codec == codec

    if canDecode(codec):
      test name & ": damaged files are refused, not crashed on":
        var inputs = @[newSeq[uint8](), @[0'u8], newSeq[uint8](4096)]
        if canEncode(codec):
          for bad in damaged(encode(codec, testImage(40, 30, alpha = true), nil)):
            inputs.add bad
        for kind, path in walkDir(ExtensionsDir / name / "samples"):
          if kind == pcFile and not splitPath(path).tail.startsWith("."):
            for bad in damaged(cast[seq[uint8]](readFile(path))):
              inputs.add bad
        for input in inputs:
          let problem = attempt(codec, input)
          if problem.len > 0:
            checkpoint(name & " " & problem & " on " & $input.len & " bytes starting " &
              $input[0 ..< min(20, input.len)])
            fail()
            break

      test name & ": sample files are read":
        for kind, path in walkDir(ExtensionsDir / name / "samples"):
          if kind == pcFile and not splitPath(path).tail.startsWith("."):
            checkpoint(path)
            let data = cast[seq[uint8]](readFile(path))
            let source = decodeSource(data, splitFile(path).ext)
            check source.codec == codec
            check source.image.isValid()

  test "names, extensions and MIME types resolve":
    for codec in allCodecs():
      let def = definition(codec)
      for name in @[def.name, extensionFor(codec)] & def.aliases:
        check parseCodec(name) == codec
        check parseCodec("." & name.toUpperAscii()) == codec
      for mime in def.mimes:
        check codecFromMime(mime & "; charset=binary") == codec

  test "colors multiplied by their transparency become plain colors":
    var image = initRawImage(2, 1, rgba8)
    image.alphaMode = alphaPremultiplied
    for i, value in [64, 32, 0, 128, 9, 9, 9, 0]: image.data[i] = uint8(value)
    toStraightAlpha(image)
    check image.alphaMode == alphaStraight
    check image.data[0 .. 3] == @[128'u8, 64, 0, 128]
    check image.data[4 .. 7] == @[9'u8, 9, 9, 0]

  test "WebP says what it cannot hold":
    let webp = parseCodec("webp")
    var message = ""
    try: discard encode(webp, initRawImage(16384, 1, rgba8), nil)
    except CodecError as e: message = e.msg
    check "at most 16383" in message
    let animated = "RIFF\x1e\0\0\0WEBPVP8X\x0a\0\0\0\x02\0\0\0\0\0\0\0\0\0ANIM"
    message = ""
    try: discard decode(webp, animated.toOpenArrayByte(0, animated.high))
    except CodecError as e: message = e.msg
    check message == "animated WebP is not supported"

  test "formats that cannot be read or written say so":
    for codec in allCodecs():
      if not canEncode(codec):
        expect UnsupportedCodecError:
          discard encode(codec, testImage(4, 4), nil)
