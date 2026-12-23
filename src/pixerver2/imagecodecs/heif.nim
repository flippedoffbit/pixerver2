## High-level HEIF/HEIC helpers for `RawImage`.

import std/json

import pixerver2/rawimage
import pixerver2/codecs/heif
import pixerver2/imagecodecs/common

proc decodeHeif*(data: openArray[uint8]): RawImage =
  ## Decodes the primary HEIF/HEIC image to RGBA8 `RawImage`.
  decodeHeifPrimaryToRawImage(data, rgba8)

proc encodeHeif*(image: RawImage; settings: JsonNode = nil): seq[uint8] =
  ## HEIC encoding is deliberately unavailable in the default build.
  discard image
  discard settings
  raise newException(
    UnsupportedCodecError,
    "HEIF/HEIC encoding is not enabled; use AVIF, WebP, or JPEG XL for output"
  )

let heifCodec* = ImageCodecBinding(
  codec: codecHeif,
  canonicalType: imageTypeHeif,
  canonicalMime: mimeImageHeif,
  decode: decodeHeif,
  encode: encodeHeif
)
