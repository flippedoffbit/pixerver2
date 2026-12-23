## High-level image codec helpers for `RawImage`.
##
## The modules under `pixerver2/codecs/` expose raw C APIs. The modules under
## `pixerver2/imagecodecs/` provide per-codec `RawImage` wrappers. This module
## is the unified public surface and dispatch layer.

import std/[json, strutils]

import pixerver2/rawimage
import pixerver2/imagecodecs/[avif, common, heif, jpeg, jxl, png, webp]

export avif, common, heif, jpeg, jxl, png, webp

proc codec*(kind: ImageCodecType): ImageCodec =
  ## Maps a bounded type-string enum to its codec family.
  case kind
  of imageTypeWebp:
    codecWebp
  of imageTypeAvif, imageTypeAv1:
    codecAvif
  of imageTypeJxl, imageTypeJpegXl:
    codecJxl
  of imageTypeHeif, imageTypeHeic:
    codecHeif
  of imageTypeJpeg, imageTypeJpg:
    codecJpeg
  of imageTypePng:
    codecPng

proc codec*(mime: ImageMimeType): ImageCodec =
  ## Maps a bounded MIME enum to its codec family.
  case mime
  of mimeImageWebp:
    codecWebp
  of mimeImageAvif:
    codecAvif
  of mimeImageJxl, mimeImageJpegXl:
    codecJxl
  of mimeImageHeif, mimeImageHeic, mimeImageHeifSequence, mimeImageHeicSequence:
    codecHeif
  of mimeImageJpeg:
    codecJpeg
  of mimeImagePng:
    codecPng

proc canonicalType*(codec: ImageCodec): ImageCodecType =
  ## Returns the preferred type-string enum for `codec`.
  case codec
  of codecWebp:
    imageTypeWebp
  of codecAvif:
    imageTypeAvif
  of codecJxl:
    imageTypeJxl
  of codecHeif:
    imageTypeHeif
  of codecJpeg:
    imageTypeJpeg
  of codecPng:
    imageTypePng

proc canonicalMime*(codec: ImageCodec): ImageMimeType =
  ## Returns the preferred MIME enum for `codec`.
  case codec
  of codecWebp:
    mimeImageWebp
  of codecAvif:
    mimeImageAvif
  of codecJxl:
    mimeImageJxl
  of codecHeif:
    mimeImageHeif
  of codecJpeg:
    mimeImageJpeg
  of codecPng:
    mimeImagePng

proc typeString*(kind: ImageCodecType): string =
  ## Returns the external type string for a bounded type enum.
  case kind
  of imageTypeWebp:
    "webp"
  of imageTypeAvif:
    "avif"
  of imageTypeAv1:
    "av1"
  of imageTypeJxl:
    "jxl"
  of imageTypeJpegXl:
    "jpeg-xl"
  of imageTypeHeif:
    "heif"
  of imageTypeHeic:
    "heic"
  of imageTypeJpeg:
    "jpeg"
  of imageTypeJpg:
    "jpg"
  of imageTypePng:
    "png"

proc mimeString*(mime: ImageMimeType): string =
  ## Returns the external MIME string for a bounded MIME enum.
  case mime
  of mimeImageWebp:
    "image/webp"
  of mimeImageAvif:
    "image/avif"
  of mimeImageJxl:
    "image/jxl"
  of mimeImageJpegXl:
    "image/jpeg-xl"
  of mimeImageHeif:
    "image/heif"
  of mimeImageHeic:
    "image/heic"
  of mimeImageHeifSequence:
    "image/heif-sequence"
  of mimeImageHeicSequence:
    "image/heic-sequence"
  of mimeImageJpeg:
    "image/jpeg"
  of mimeImagePng:
    "image/png"

proc codecName*(codec: ImageCodec): string =
  typeString(canonicalType(codec))

proc normalizedMediaType(value: string): string =
  let mediaType = value.split(';', maxsplit = 1)[0]
  mediaType.strip().normalize()

proc parseCodecType*(value: string): ImageCodecType =
  ## Parses file/type strings such as `webp`, `avif`, `jxl`, `heif`, or `heic`.
  let normalized = value.strip().normalize()
  case normalized
  of "webp", ".webp":
    imageTypeWebp
  of "avif", ".avif":
    imageTypeAvif
  of "av1":
    imageTypeAv1
  of "jxl", ".jxl":
    imageTypeJxl
  of "jpegxl", ".jpegxl", "jpeg-xl", ".jpeg-xl":
    imageTypeJpegXl
  of "heif", ".heif":
    imageTypeHeif
  of "heic", ".heic":
    imageTypeHeic
  of "jpeg", ".jpeg", "jpe", ".jpe", "jfif", ".jfif":
    imageTypeJpeg
  of "jpg", ".jpg":
    imageTypeJpg
  of "png", ".png":
    imageTypePng
  else:
    raise newException(ValueError, "unknown image codec type: " & value)

proc parseCodecMime*(value: string): ImageMimeType =
  ## Parses image MIME strings, accepting optional content-type parameters.
  case normalizedMediaType(value)
  of "image/webp":
    mimeImageWebp
  of "image/avif":
    mimeImageAvif
  of "image/jxl":
    mimeImageJxl
  of "image/jpegxl", "image/jpeg-xl":
    mimeImageJpegXl
  of "image/heif":
    mimeImageHeif
  of "image/heic":
    mimeImageHeic
  of "image/heifsequence", "image/heif-sequence":
    mimeImageHeifSequence
  of "image/heicsequence", "image/heic-sequence":
    mimeImageHeicSequence
  of "image/jpeg", "image/jpg", "image/pjpeg":
    mimeImageJpeg
  of "image/png", "image/x-png":
    mimeImagePng
  else:
    raise newException(ValueError, "unknown image MIME type: " & value)

proc parseCodec*(name: string): ImageCodec =
  ## Parses a codec type string and returns its codec family.
  codec(parseCodecType(name))

proc codecFromType*(value: string): ImageCodec =
  codec(parseCodecType(value))

proc codecFromMime*(value: string): ImageCodec =
  codec(parseCodecMime(value))

proc codecForDecode*(value: string): ImageCodec =
  ## Resolves either a MIME string or a type string to the codec used to decode.
  if value.contains("/") or value.contains(";"):
    codecFromMime(value)
  else:
    codecFromType(value)

proc codecBinding*(codec: ImageCodec): ImageCodecBinding =
  ## Returns the unified per-codec function table.
  case codec
  of codecWebp:
    webpCodec
  of codecAvif:
    avifCodec
  of codecJxl:
    jxlCodec
  of codecHeif:
    heifCodec
  of codecJpeg:
    jpegCodec
  of codecPng:
    pngCodec

proc codecBinding*(kind: ImageCodecType): ImageCodecBinding =
  codecBinding(codec(kind))

proc codecBinding*(mime: ImageMimeType): ImageCodecBinding =
  codecBinding(codec(mime))

proc codecBindings*(): array[ImageCodec, ImageCodecBinding] =
  ## Returns every registered codec binding keyed by `ImageCodec`.
  result[codecWebp] = webpCodec
  result[codecAvif] = avifCodec
  result[codecJxl] = jxlCodec
  result[codecHeif] = heifCodec
  result[codecJpeg] = jpegCodec
  result[codecPng] = pngCodec

proc codecFromSettings*(settings: JsonNode): ImageCodec =
  ## Resolves codec settings from `codec`, `type`, `mime`, or `contentType`.
  let explicitCodec = setting(settings, "codec")
  if explicitCodec != nil:
    return parseCodec(settingString(settings, "codec", ""))
  let typeNode = setting(settings, "type")
  if typeNode != nil:
    return codecFromType(settingString(settings, "type", ""))
  let mimeNode = setting(settings, "mime")
  if mimeNode != nil:
    return codecFromMime(settingString(settings, "mime", ""))
  codecFromMime(settingString(settings, "contentType", ""))

proc encode*(codec: ImageCodec; image: RawImage; settings: JsonNode = nil): seq[uint8] =
  ## Encodes `image` with the selected codec.
  codecBinding(codec).encode(image, settings)

proc decode*(codec: ImageCodec; data: openArray[uint8]): RawImage =
  ## Decodes `data` with the selected codec.
  codecBinding(codec).decode(data)

proc decode*(kind: ImageCodecType; data: openArray[uint8]): RawImage =
  ## Decodes `data` using a bounded codec type.
  decode(codec(kind), data)

proc decode*(mime: ImageMimeType; data: openArray[uint8]): RawImage =
  ## Decodes `data` using a bounded image MIME type.
  decode(codec(mime), data)

proc decodeByType*(data: openArray[uint8]; value: string): RawImage =
  ## Decodes `data` using a codec type string.
  decode(codecFromType(value), data)

proc decodeByMime*(data: openArray[uint8]; value: string): RawImage =
  ## Decodes `data` using an image MIME string.
  decode(codecFromMime(value), data)

proc encode*(image: RawImage; settings: JsonNode): seq[uint8] =
  ## Encodes using `settings["codec"]`.
  encode(codecFromSettings(settings), image, settings)

proc decode*(data: openArray[uint8]; settings: JsonNode): RawImage =
  ## Decodes using `settings["codec"]`.
  decode(codecFromSettings(settings), data)
