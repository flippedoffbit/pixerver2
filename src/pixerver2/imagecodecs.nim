## The format registry: every codec, built in or from `extensions/`, behind
## one interface.
##
## `pixerver2/codecs/` has the raw C bindings, `pixerver2/imagecodecs/` a
## wrapper and a `CodecDef` per format. Nothing outside this module and those
## wrappers knows a particular format.

import std/[json, options, strutils]

import pixerver2/rawimage
import pixerver2/imagecodecs/[avif, common, extensions, heif, jpeg, jxl, png, webp]

export avif, common, heif, jpeg, jxl, png, webp

const Registry: seq[CodecDef] =
  @[webpCodec, avifCodec, jxlCodec, heifCodec, jpegCodec, pngCodec] & ExtensionCodecs
  ## Signatures are tried in this order.

func indexOf(name: string): int {.compileTime.} =
  for i, def in Registry:
    if def.name == name:
      return i
  doAssert false, "no codec named " & name

const
  codecWebp* = ImageCodec(indexOf("webp"))
  codecAvif* = ImageCodec(indexOf("avif"))
  codecJxl* = ImageCodec(indexOf("jxl"))
  codecHeif* = ImageCodec(indexOf("heif"))
  codecJpeg* = ImageCodec(indexOf("jpeg"))
  codecPng* = ImageCodec(indexOf("png"))

static: # Mistakes in a definition stop the build with an explanation.
  var names, mimes: seq[string]
  for def in Registry:
    let where = "format '" & def.name & "': "
    doAssert def.name.len > 0 and def.name[0] in {'a'..'z'} and
      def.name.allCharsInSet({'a'..'z', '0'..'9'}),
      where & "name must be lowercase letters and digits"
    doAssert def.decode != nil or def.encode != nil, where & "needs decode, encode or both"
    doAssert def.mimes.len > 0, where & "needs at least one MIME type"
    doAssert def.extension.allCharsInSet({'a'..'z', '0'..'9'}),
      where & "extension must be lowercase letters and digits, without the dot"
    for name in @[def.name] & def.aliases:
      doAssert name notin names, where & "the name '" & name & "' is already taken"
      doAssert name.len > 0 and name == name.toLowerAscii() and '.' notin name,
        where & "alias '" & name & "' must be lowercase, without a dot"
      names.add name
    for mime in def.mimes:
      doAssert mime notin mimes, where & "the MIME type '" & mime & "' is already taken"
      doAssert '/' in mime and mime == mime.toLowerAscii(),
        where & "'" & mime & "' is not a lowercase MIME type"
      mimes.add mime

iterator allCodecs*(): ImageCodec =
  ## Every registered format.
  for i in 0 ..< Registry.len:
    yield ImageCodec(i)

proc definition*(codec: ImageCodec): CodecDef =
  Registry[int(codec)]

proc codecName*(codec: ImageCodec): string =
  Registry[int(codec)].name

proc `$`*(codec: ImageCodec): string =
  codecName(codec)

proc codecMime*(codec: ImageCodec): string =
  ## The MIME type written files get.
  Registry[int(codec)].mimes[0]

proc extensionFor*(codec: ImageCodec): string =
  ## The extension written files get, without the dot.
  let def = Registry[int(codec)]
  if def.extension.len > 0: def.extension else: def.name

proc canDecode*(codec: ImageCodec): bool =
  Registry[int(codec)].decode != nil and (HeicSupported or codec != codecHeif)

proc canEncode*(codec: ImageCodec): bool =
  Registry[int(codec)].encode != nil

proc outputNames*(): string =
  ## The formats that can be written, for messages: "avif, jpeg, png".
  for codec in allCodecs():
    if canEncode(codec):
      if result.len > 0: result.add ", "
      result.add codecName(codec)

proc parseCodec*(name: string): ImageCodec =
  ## Finds a format by name, alias or file extension, in any case.
  var wanted = name.strip().toLowerAscii()
  wanted.removePrefix('.')
  for codec in allCodecs():
    let def = Registry[int(codec)]
    if wanted == def.name or wanted in def.aliases or
        (def.extension.len > 0 and wanted == def.extension):
      return codec
  raise newException(ValueError, "unknown image format: " & name)

proc codecFromMime*(value: string): ImageCodec =
  ## Finds a format by MIME type; parameters such as `; charset` are ignored.
  let wanted = value.split(';', maxsplit = 1)[0].strip().toLowerAscii()
  for codec in allCodecs():
    if wanted in Registry[int(codec)].mimes:
      return codec
  raise newException(ValueError, "unknown image MIME type: " & value)

proc codecForDecode*(value: string): ImageCodec =
  ## Finds a format by MIME type or by name.
  if '/' in value: codecFromMime(value) else: parseCodec(value)

proc sniffCodec*(data: openArray[uint8]): Option[ImageCodec] =
  ## Identifies the format from the file's content, independent of any
  ## client-supplied name or content type.
  for codec in allCodecs():
    let sniff = Registry[int(codec)].sniff
    if sniff != nil and sniff(data):
      return some(codec)
  none(ImageCodec)

proc checkCodecSettings*() =
  ## Raises `ValueError` for a setting of a format that the environment has
  ## wrong, so that a program can say so when it starts.
  discard jpegScanLimit()

proc toStraightAlpha*(image: var RawImage) =
  ## Colors that were stored multiplied by their transparency, as some formats
  ## allow, become plain colors. Most encoders only know those, and would
  ## darken every half transparent edge.
  if image.alphaMode != alphaPremultiplied or image.format notin {rgba8, rgba16}:
    return
  for y in 0 ..< image.height:
    let row = image.rowOffset(y)
    for x in 0 ..< image.width:
      if image.format == rgba8:
        let p = cast[ptr array[4, uint8]](addr image.data[row + x * 4])
        let a = p[3].int
        if a in 1 .. 254:
          for c in 0 .. 2: p[c] = uint8(min(255, (p[c].int * 255 + a div 2) div a))
      else:
        let p = cast[ptr array[4, uint16]](addr image.data[row + x * 8])
        let a = p[3].int
        if a in 1 .. 65534:
          for c in 0 .. 2: p[c] = uint16(min(65535, (p[c].int * 65535 + a div 2) div a))
  image.alphaMode = alphaStraight

proc decode*(codec: ImageCodec; data: openArray[uint8]): RawImage =
  let decoder = Registry[int(codec)].decode
  if decoder == nil:
    raise newException(UnsupportedCodecError, codecName(codec) & " input is not supported")
  result = decoder(data)
  # A decoder checks this itself, before it allocates. This is for one that forgot.
  checkDecodeDimensions(result.width, result.height, codecName(codec))
  toStraightAlpha(result)

proc toRgba8*(image: RawImage): RawImage =
  ## Narrows rgba16 to rgba8 for encoders that only take 8-bit input.
  if image.format == rgba8:
    return image
  if image.format != rgba16:
    raise newException(ValueError, "cannot convert " & $image.format & " to rgba8")
  result = initRawImage(image.width, image.height, rgba8)
  result.iccProfile = image.iccProfile
  result.transfer = image.transfer
  result.primaries = image.primaries
  result.alphaMode = image.alphaMode
  result.orientation = image.orientation
  for y in 0 ..< image.height:
    let src = image.rowOffset(y)
    let dst = result.rowOffset(y)
    for i in 0 ..< image.width * 4:
      let p = cast[ptr uint16](unsafeAddr image.data[src + i * 2])
      result.data[dst + i] = uint8((p[].int * 255 + 32767) div 65535)

proc encode*(codec: ImageCodec; image: RawImage; settings: JsonNode = nil): seq[uint8] =
  ## Encodes `image`, narrowed to 8 bits when the format needs that.
  let def = Registry[int(codec)]
  if def.encode == nil:
    raise newException(UnsupportedCodecError, def.name & " output is not supported; use one of: " &
      outputNames())
  if image.format == rgba8 or image.format in def.encodes:
    def.encode(image, settings)
  else:
    def.encode(toRgba8(image), settings)
