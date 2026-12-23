## High-level WebP helpers for `RawImage`.

import std/json

import pixerver2/rawimage
import pixerver2/codecs/webp
import pixerver2/imagecodecs/[cbridge, common]

proc encodeWebp*(image: RawImage; settings: JsonNode = nil): seq[uint8] =
  ## Encodes RGBA8 pixels as WebP.
  ##
  ## Settings: `quality` 0..100, `lossless`, `effort`/`method` 0..6,
  ## `alphaQuality` 0..100, `exact`, `threads`, plus common `width`,
  ## `height`, `maxWidth`, `maxHeight`, and `resize: "nearest"`.
  let input = imageForEncode(image, settings)
  requireRgba8(input, "WebP")

  var outData: ptr uint8
  let quality = clampInt(settingInt(settings, "quality", 75), 0, 100).cfloat
  let lossless = settingBool(settings, "lossless", false)
  let methodDefault = settingInt(settings, "effort", 4)
  let webpMethod = clampInt(settingInt(settings, "method", methodDefault), 0, 6)
  let alphaQuality = clampInt(settingInt(settings, "alphaQuality", 100), 0, 100)
  let exact = settingBool(settings, "exact", true)
  let threads = settingBool(settings, "threads", false) or settingInt(settings, "threads", 0) > 1

  let size = pixerver2WebpEncodeRgba(
    dataPtr(input.data),
    input.width.cint,
    input.height.cint,
    input.stride.cint,
    quality,
    (if lossless: 1 else: 0).cint,
    webpMethod.cint,
    alphaQuality.cint,
    (if exact: 1 else: 0).cint,
    (if threads: 1 else: 0).cint,
    addr outData
  )
  if size == 0 or outData == nil:
    raise newException(CodecError, "WebP encode failed")
  try:
    copyCBuffer(outData, size)
  finally:
    pixerver2FreeCBuffer(outData)

proc decodeWebp*(data: openArray[uint8]): RawImage =
  ## Decodes WebP bytes to RGBA8 `RawImage`.
  if data.len == 0:
    raise newException(ValueError, "WebP input is empty")
  var width, height: cint
  let decoded = WebPDecodeRGBA(dataPtr(data), data.len.csize_t, addr width, addr height)
  if decoded == nil or width <= 0 or height <= 0:
    raise newException(CodecError, "WebP decode failed")
  try:
    result = initRawImage(width.int, height.int, rgba8)
    result.alphaMode = alphaStraight
    copyMem(addr result.data[0], decoded, result.data.len)
  finally:
    WebPFree(decoded)

let webpCodec* = ImageCodecBinding(
  codec: codecWebp,
  canonicalType: imageTypeWebp,
  canonicalMime: mimeImageWebp,
  decode: decodeWebp,
  encode: encodeWebp
)
