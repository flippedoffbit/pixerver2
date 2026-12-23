## Shared helpers for the high-level image codec wrappers.

import std/[json, math, strutils]

import pixerver2/rawimage

type
  CodecError* = object of CatchableError
    ## Base exception for high-level codec wrappers.

  UnsupportedCodecError* = object of CodecError
    ## Raised when a codec operation is intentionally unavailable.

  ImageCodec* = enum
    ## Codec families supported by the high-level image codec dispatch layer.
    codecWebp
    codecAvif
    codecJxl
    codecHeif

  ImageCodecType* = enum
    ## Bounded type-string aliases accepted by the registry layer.
    imageTypeWebp
    imageTypeAvif
    imageTypeAv1
    imageTypeJxl
    imageTypeJpegXl
    imageTypeHeif
    imageTypeHeic

  ImageMimeType* = enum
    ## Bounded image MIME types accepted by the registry layer.
    mimeImageWebp
    mimeImageAvif
    mimeImageJxl
    mimeImageJpegXl
    mimeImageHeif
    mimeImageHeic
    mimeImageHeifSequence
    mimeImageHeicSequence

  ImageDecodeProc* = proc(data: openArray[uint8]): RawImage
    ## Per-codec decode function shape used by `ImageCodecBinding`.

  ImageEncodeProc* = proc(image: RawImage; settings: JsonNode): seq[uint8]
    ## Per-codec encode function shape used by `ImageCodecBinding`.

  ImageCodecBinding* = object
    ## Unified per-codec function table exported by codec wrapper modules.
    codec*: ImageCodec
    canonicalType*: ImageCodecType
    canonicalMime*: ImageMimeType
    decode*: ImageDecodeProc
    encode*: ImageEncodeProc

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
