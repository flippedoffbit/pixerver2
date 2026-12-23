## High-level HEIF/HEIC helpers for `RawImage`.

import std/json

import pixerver2/rawimage
import pixerver2/imagecodecs/common

const HeicSupported* = not defined(pixerverNoHeic)
  ## False in builds made with `-d:pixerverNoHeic` (`make HEIC=0`), which
  ## contain neither libheif nor libde265.

when HeicSupported:
  import pixerver2/codecs/heif

proc decodeHeif*(data: openArray[uint8]): RawImage =
  ## Decodes the primary HEIF/HEIC image to RGBA8 `RawImage`.
  when HeicSupported:
    decodeHeifPrimaryToRawImage(data, rgba8)
  else:
    raise newException(UnsupportedCodecError, "this build does not include HEIC input")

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
