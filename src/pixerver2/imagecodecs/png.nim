## High-level PNG helpers for `RawImage`.

import std/[json, strutils]

import pixerver2/rawimage
import pixerver2/codecs/png
import pixerver2/imagecodecs/common

{.compile: "pngbridge.c".}

const ErrLen = 256

proc pngDecoderOpen(data: ptr uint8; size: csize_t;
                    width, height: ptr uint32; depth, hasAlpha, srgb: ptr cint;
                    errOut: cstring; errLen: csize_t): pointer {.
  importc: "pixerver2_png_decoder_open", cdecl.}
proc pngDecoderIcc(dec: pointer; icc: ptr ptr uint8; iccSize: ptr uint32) {.
  importc: "pixerver2_png_decoder_icc", cdecl.}
proc pngDecoderRead(dec: pointer; dst: ptr uint8; stride: csize_t;
                    errOut: cstring; errLen: csize_t): cint {.
  importc: "pixerver2_png_decoder_read", cdecl.}
proc pngDecoderClose(dec: pointer) {.importc: "pixerver2_png_decoder_close", cdecl.}
proc pngEncode(pixels: ptr uint8; width, height: uint32; stride: csize_t;
               depth, writeAlpha, compressionLevel: cint;
               icc: ptr uint8; iccSize: csize_t;
               outData: ptr ptr uint8; errOut: cstring; errLen: csize_t): csize_t {.
  importc: "pixerver2_png_encode", cdecl.}
proc pngFree(p: pointer) {.importc: "pixerver2_png_free", cdecl.}

proc decodePng*(data: openArray[uint8]): RawImage =
  ## Decodes PNG bytes to RGBA8, or RGBA16 for 16-bit sources. Palette,
  ## grayscale and tRNS images are expanded to RGBA; the embedded ICC profile
  ## and sRGB chunk are carried over.
  if data.len == 0:
    raise newException(ValueError, "PNG input is empty")
  var width, height: uint32
  var depth, hasAlpha, srgb: cint
  var err: array[ErrLen, char]
  let dec = pngDecoderOpen(dataPtr(data), data.len.csize_t, addr width, addr height,
                           addr depth, addr hasAlpha, addr srgb,
                           cast[cstring](addr err[0]), ErrLen)
  if dec == nil:
    raise newException(CodecError, "PNG decode failed: " & $cast[cstring](addr err[0]))
  try:
    checkDecodeDimensions(width.int, height.int, "PNG")
    result = initRawImage(width.int, height.int, if depth == 16: rgba16 else: rgba8)
    result.alphaMode = if hasAlpha != 0: alphaStraight else: alphaNone
    if srgb != 0:
      result.transfer = transferSRgb
      result.primaries = primariesSRgb

    var icc: ptr uint8
    var iccSize: uint32
    pngDecoderIcc(dec, addr icc, addr iccSize)
    if icc != nil and iccSize > 0:
      result.iccProfile = newString(iccSize.int)
      copyMem(addr result.iccProfile[0], icc, iccSize.int)

    if pngDecoderRead(dec, dataPtr(result.data), result.stride.csize_t,
                      cast[cstring](addr err[0]), ErrLen) == 0:
      raise newException(CodecError, "PNG decode failed: " & $cast[cstring](addr err[0]))
  finally:
    pngDecoderClose(dec)

proc encodePng*(image: RawImage; settings: JsonNode = nil): seq[uint8] =
  ## Encodes RGBA8 or RGBA16 pixels as PNG (lossless).
  ##
  ## Settings: `compressionLevel` (or `level`) 0..9, default 6;
  ## `alpha`: `"auto"` (default; drop the channel when every pixel is
  ## opaque), `"keep"`, or `"drop"`; `strip` to omit the ICC profile;
  ## plus the common resize settings.
  let input = imageForEncode(image, settings)
  if input.format == rgbaF16:
    raise newException(ValueError, "PNG wrapper requires rgba8 or rgba16 input")
  let depth = if input.format == rgba16: 16 else: 8
  let level = clampInt(
    settingInt(settings, "compressionLevel", settingInt(settings, "level", 6)), 0, 9)
  let writeAlpha =
    case settingString(settings, "alpha", "auto").normalize()
    of "auto": hasVisibleAlpha(input)
    of "keep", "true": true
    of "drop", "false": false
    else:
      raise newException(ValueError, "PNG alpha setting must be auto, keep or drop")
  let strip = settingBool(settings, "strip", false)
  let iccPtr =
    if strip or input.iccProfile.len == 0: nil
    else: cast[ptr uint8](unsafeAddr input.iccProfile[0])
  let iccLen = if iccPtr == nil: 0 else: input.iccProfile.len

  var outData: ptr uint8
  var err: array[ErrLen, char]
  let size = pngEncode(dataPtr(input.data), input.width.uint32, input.height.uint32,
                       input.stride.csize_t, depth.cint,
                       (if writeAlpha: 1 else: 0).cint, level.cint,
                       iccPtr, iccLen.csize_t, addr outData,
                       cast[cstring](addr err[0]), ErrLen)
  if size == 0 or outData == nil:
    raise newException(CodecError, "PNG encode failed: " & $cast[cstring](addr err[0]))
  try:
    copyCBuffer(outData, size)
  finally:
    pngFree(outData)

let pngCodec* = ImageCodecBinding(
  codec: codecPng,
  canonicalType: imageTypePng,
  canonicalMime: mimeImagePng,
  decode: decodePng,
  encode: encodePng
)
