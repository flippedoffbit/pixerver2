## Shared helpers for the high-level image codec wrappers.

import std/[cpuinfo, json, math, strutils]

import pixerver2/rawimage

type
  CodecError* = object of CatchableError
    ## Base exception for high-level codec wrappers.

  UnsupportedCodecError* = object of CodecError
    ## Raised when a codec operation is intentionally unavailable.

  ImageCodec* = distinct int
    ## Handle of a registered format. Get one from `parseCodec`, `sniffCodec`
    ## or the `codecJpeg`-style constants; the numbers mean nothing.

  SniffProc* = proc(data: openArray[uint8]): bool {.nimcall, gcsafe.}
    ## True when `data` starts like a file of this format. Must be cheap.

  DecodeProc* = proc(data: openArray[uint8]): RawImage {.nimcall, gcsafe.}
    ## Turns a file into pixels. The data is untrusted; raise `CodecError` for
    ## anything malformed.

  EncodeProc* = proc(image: RawImage; settings: JsonNode): seq[uint8] {.nimcall, gcsafe.}
    ## Turns pixels into a file. `settings` is the request's `settings`
    ## object, or nil; read it with `settingInt` and friends.

  CodecDef* = object
    ## Everything pixerver2 knows about a format. The built-in formats and the
    ## ones in `extensions/` are described the same way.
    name*: string
      ## Lowercase name used in requests, reports and output names.
    aliases*: seq[string]
      ## Other accepted names and file extensions, without the dot.
    extension*: string
      ## Extension of written files, without the dot; `name` when empty.
    mimes*: seq[string]
      ## MIME types; written files get the first one.
    sniff*: SniffProc
      ## Recognizes the format by content. Nil when it has no signature: the
      ## file name or MIME type then decides.
    decode*: DecodeProc
      ## Nil for a format that can only be written.
    encode*: EncodeProc
      ## Nil for a format that can only be read.
    encodes*: set[PixelFormat]
      ## Pixel formats `encode` accepts besides `rgba8`. Other images are
      ## converted to `rgba8` first.

proc `==`*(a, b: ImageCodec): bool {.borrow.}

proc hasBytes*(data: openArray[uint8]; offset: int; expected: openArray[uint8]): bool =
  ## True when `data` has these bytes at `offset`. Never reads past the end.
  if offset < 0 or offset + expected.len > data.len:
    return false
  for i, b in expected:
    if data[offset + i] != b:
      return false
  true

proc hasAscii*(data: openArray[uint8]; offset: int; expected: string): bool =
  ## Like `hasBytes`, for a text signature.
  if offset < 0 or offset + expected.len > data.len:
    return false
  for i, c in expected:
    if data[offset + i] != uint8(ord(c)):
      return false
  true

proc hasBrand*(data: openArray[uint8]; brands: openArray[string]): bool =
  ## True for an ISO media file (AVIF, HEIF and relatives) whose `ftyp` box
  ## lists one of these four-letter brands.
  if data.len < 16 or not hasAscii(data, 4, "ftyp"):
    return false
  let boxSize = (data[0].int shl 24) or (data[1].int shl 16) or
                (data[2].int shl 8) or data[3].int
  let stop = if boxSize >= 16: min(boxSize, data.len) else: min(data.len, 64)
  var at = 8 # major brand; 12..15 is the minor version
  while at + 4 <= stop:
    for brand in brands:
      if at != 12 and hasAscii(data, at, brand):
        return true
    at += 4

const MaxDecodePixels* {.intdefine: "pixerverMaxDecodePixels".} = 268_435_456
  ## Upper bound on width * height accepted by decoders (default 16384^2),
  ## so a small malicious file cannot request a huge pixel buffer.

var decodePixelLimit* = MaxDecodePixels
  ## The limit in use; the service lowers it. Set before any thread starts.

var decodeLimitNote* = ""
  ## Added to errors about the limit: where the program that set it lets it be
  ## changed. Set before any thread starts.

proc limitNote*(): string =
  {.cast(gcsafe).}: # written once, before the threads that read it exist
    result = decodeLimitNote

proc checkDecodeDimensions*(width, height: int; codec: string) =
  if width <= 0 or height <= 0:
    raise newException(CodecError, codec & " image has invalid dimensions")
  if width > decodePixelLimit div height:
    raise newException(CodecError, codec & " image exceeds the decode pixel limit (" &
      $width & "x" & $height & ", at most " & $(decodePixelLimit div 1_000_000) & " megapixels" & limitNote() & ")")

proc clampInt*(value, low, high: int): int =
  max(low, min(value, high))

proc setting*(settings: JsonNode; key: string): JsonNode =
  if settings != nil and settings.kind == JObject and settings.hasKey(key):
    settings[key]
  else:
    nil

proc settingInt*(settings: JsonNode; key: string; default: int): int =
  let node = setting(settings, key)
  if node == nil:
    return default
  case node.kind
  of JInt:
    node.getInt()
  of JFloat:
    int(round(node.getFloat()))
  of JBool:
    if node.getBool(): 1 else: 0
  of JString:
    try:
      parseInt(node.getStr())
    except ValueError:
      default
  else:
    default

proc settingFloat*(settings: JsonNode; key: string; default: float): float =
  let node = setting(settings, key)
  if node == nil:
    return default
  case node.kind
  of JFloat:
    node.getFloat()
  of JInt:
    node.getInt().float
  of JBool:
    if node.getBool(): 1.0 else: 0.0
  of JString:
    try:
      parseFloat(node.getStr())
    except ValueError:
      default
  else:
    default

proc settingBool*(settings: JsonNode; key: string; default: bool): bool =
  let node = setting(settings, key)
  if node == nil:
    return default
  case node.kind
  of JBool:
    node.getBool()
  of JInt:
    node.getInt() != 0
  of JFloat:
    node.getFloat() != 0
  of JString:
    case node.getStr().normalize()
    of "1", "true", "yes", "on":
      true
    of "0", "false", "no", "off":
      false
    else:
      default
  else:
    default

proc settingString*(settings: JsonNode; key, default: string): string =
  let node = setting(settings, key)
  if node == nil:
    return default
  case node.kind
  of JString:
    node.getStr()
  else:
    $node

proc settingThreads*(settings: JsonNode): int =
  ## The `threads` setting, never more than the machine has cores: request
  ## settings are untrusted and libjxl starts as many threads as it is told.
  clampInt(settingInt(settings, "threads", 1), 1, max(1, countProcessors()))

proc profileToEmbed*(image: RawImage; settings: JsonNode; gray = false): string =
  ## ICC profile to store with an encoded image, or "" for none: `strip` is
  ## set, the output is grayscale, or the profile is not an RGB one (a gray
  ## or CMYK profile does not describe RGB pixels, and decoders reject it).
  let icc = image.iccProfile
  if gray or settingBool(settings, "strip", false) or icc.len < 128 or
      icc[16 .. 19] != "RGB " or icc[36 .. 39] != "acsp":
    ""
  else:
    icc

proc profilePtr*(profile: string): ptr uint8 =
  if profile.len == 0: nil else: cast[ptr uint8](unsafeAddr profile[0])

proc copyCBuffer*(data: pointer; size: csize_t): seq[uint8] =
  let count = size.int
  result = newSeq[uint8](count)
  if count > 0:
    copyMem(addr result[0], data, count)

proc dataPtr*(data: openArray[uint8]): ptr uint8 =
  if data.len == 0:
    nil
  else:
    cast[ptr uint8](unsafeAddr data[0])

proc validateRawImage*(image: RawImage) =
  if not image.isValid():
    raise newException(ValueError, "invalid raw image buffer")
  if image.width <= 0 or image.height <= 0:
    raise newException(ValueError, "image dimensions must be positive")

proc targetDimensions*(image: RawImage; settings: JsonNode): tuple[width, height: int] =
  result.width = image.width
  result.height = image.height

  let requestedWidth = settingInt(settings, "width", 0)
  let requestedHeight = settingInt(settings, "height", 0)
  if requestedWidth > 0 and requestedHeight > 0:
    result.width = requestedWidth
    result.height = requestedHeight
  elif requestedWidth > 0:
    result.width = requestedWidth
    result.height = max(1, int(round(image.height.float * requestedWidth.float / image.width.float)))
  elif requestedHeight > 0:
    result.height = requestedHeight
    result.width = max(1, int(round(image.width.float * requestedHeight.float / image.height.float)))

  let maxWidth = settingInt(settings, "maxWidth", 0)
  let maxHeight = settingInt(settings, "maxHeight", 0)
  if maxWidth > 0 and result.width > maxWidth:
    result.height = max(1, int(floor(result.height.float * maxWidth.float / result.width.float)))
    result.width = maxWidth
  if maxHeight > 0 and result.height > maxHeight:
    result.width = max(1, int(floor(result.width.float * maxHeight.float / result.height.float)))
    result.height = maxHeight

proc resizeNearest*(image: RawImage; width, height: int): RawImage =
  if width <= 0 or height <= 0:
    raise newException(ValueError, "target dimensions must be positive")
  result = initRawImage(width, height, image.format)
  result.iccProfile = image.iccProfile
  result.transfer = image.transfer
  result.primaries = image.primaries
  result.alphaMode = image.alphaMode
  result.orientation = image.orientation

  let bpp = bytesPerPixel(image.format)
  for y in 0 ..< height:
    let sy = min(image.height - 1, (y * image.height) div height)
    for x in 0 ..< width:
      let sx = min(image.width - 1, (x * image.width) div width)
      let src = image.rowOffset(sy) + sx * bpp
      let dst = result.rowOffset(y) + x * bpp
      copyMem(addr result.data[dst], unsafeAddr image.data[src], bpp)

proc imageForEncode*(image: RawImage; settings: JsonNode): RawImage =
  validateRawImage(image)
  let dims = targetDimensions(image, settings)
  if dims.width == image.width and dims.height == image.height:
    return image

  let filter = settingString(settings, "resize", "nearest").normalize()
  if filter != "nearest":
    raise newException(ValueError, "unsupported resize filter: " & filter)
  resizeNearest(image, dims.width, dims.height)

proc requireRgba8*(image: RawImage; codec: string) =
  if image.format != rgba8:
    raise newException(ValueError, codec & " wrapper currently requires rgba8 input")

proc pixelDepth*(format: PixelFormat): int =
  case format
  of rgba8:
    8
  of rgba16, rgbaF16:
    16

proc hasVisibleAlpha*(image: RawImage): bool =
  ## True when `image` has an alpha channel with at least one non-opaque
  ## pixel. `rgbaF16` images with alpha are conservatively reported as true.
  if image.alphaMode == alphaNone:
    return false
  case image.format
  of rgba8:
    for y in 0 ..< image.height:
      let row = image.rowOffset(y)
      for x in 0 ..< image.width:
        if image.data[row + x * 4 + 3] != 0xFF'u8:
          return true
    false
  of rgba16:
    for y in 0 ..< image.height:
      let row = image.rowOffset(y)
      for x in 0 ..< image.width:
        let a = row + x * 8 + 6
        if image.data[a] != 0xFF'u8 or image.data[a + 1] != 0xFF'u8:
          return true
    false
  of rgbaF16:
    true
