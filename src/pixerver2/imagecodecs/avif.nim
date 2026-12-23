## High-level AVIF helpers for `RawImage`.

import std/[json, strutils]

import pixerver2/rawimage
import pixerver2/codecs/avif
import pixerver2/imagecodecs/[cbridge, common]

proc avifResultMessage(value: avifResult): string =
  $avifResultToString(value)

proc raiseAvif(result: avifResult; action: string) =
  if result != AVIF_RESULT_OK:
    raise newException(CodecError, action & " failed: " & avifResultMessage(result))

proc avifFormatFromSettings(settings: JsonNode; lossless: bool): avifPixelFormat =
  let defaultFormat = if lossless: "yuv444" else: "yuv420"
  case settingString(settings, "pixelFormat", defaultFormat).normalize()
  of "yuv444", "444":
    AVIF_PIXEL_FORMAT_YUV444
  of "yuv422", "422":
    AVIF_PIXEL_FORMAT_YUV422
  of "yuv420", "420":
    AVIF_PIXEL_FORMAT_YUV420
  of "yuv400", "400", "gray", "grayscale":
    AVIF_PIXEL_FORMAT_YUV400
  else:
    raise newException(ValueError, "unsupported AVIF pixelFormat")

proc encodeAvif*(image: RawImage; settings: JsonNode = nil): seq[uint8] =
  ## Encodes RGBA8/RGBA16 pixels as AVIF. 16-bit pixels are stored with 10
  ## bits per channel, or 12 with `lossless`.
  ##
  ## Settings: `quality` 0..100, `alphaQuality` 0..100, `lossless`, `effort`
  ## 0..10 or `speed` 0..10, `threads`, `pixelFormat`, `tileRowsLog2`,
  ## `tileColsLog2`, `autoTiling`, `strip` to omit the ICC profile, plus
  ## common resize settings.
  let input = imageForEncode(image, settings)
  if input.format == rgbaF16:
    raise newException(ValueError, "AVIF wrapper currently does not accept rgbaF16 input")

  let lossless = settingBool(settings, "lossless", false)
  let quality = clampInt(settingInt(settings, "quality", if lossless: 100 else: 75), 0, 100)
  let alphaQuality = clampInt(settingInt(settings, "alphaQuality", quality), 0, 100)
  let effort = settingInt(settings, "effort", -1)
  let speed =
    if setting(settings, "speed") != nil:
      clampInt(settingInt(settings, "speed", 6), 0, 10)
    elif effort >= 0:
      10 - clampInt(effort, 0, 10)
    else:
      6

  let yuvFormat = avifFormatFromSettings(settings, lossless)
  # AVIF stores at most 12 bits per channel; 10 is what every decoder reads.
  let depth = if input.format == rgba8: 8'u32 elif lossless: 12'u32 else: 10'u32
  let imagePtr = avifImageCreate(input.width.uint32, input.height.uint32, depth, yuvFormat)
  if imagePtr == nil:
    raise newException(CodecError, "could not allocate AVIF image")
  try:
    if lossless:
      pixerver2AvifConfigureImageForRgbLossless(imagePtr)
    pixerver2AvifSetOrientation(imagePtr, ord(input.orientation).cint)
    let profile = profileToEmbed(input, settings, gray = yuvFormat == AVIF_PIXEL_FORMAT_YUV400)
    if profile.len > 0:
      avifImageSetProfileICC(imagePtr, profilePtr(profile), profile.len.csize_t)
        .raiseAvif("AVIF ICC profile setup")

    var rgb: avifRGBImage
    avifRGBImageSetDefaults(addr rgb, imagePtr)
    rgb.width = input.width.uint32
    rgb.height = input.height.uint32
    rgb.depth = pixelDepth(input.format).uint32
    rgb.format = AVIF_RGB_FORMAT_RGBA
    rgb.alphaPremultiplied = if input.alphaMode == alphaPremultiplied: 1 else: 0
    rgb.pixels = dataPtr(input.data)
    rgb.rowBytes = input.stride.uint32

    avifImageRGBToYUV(imagePtr, addr rgb).raiseAvif("AVIF RGB conversion")

    let encoder = avifEncoderCreate()
    if encoder == nil:
      raise newException(CodecError, "could not allocate AVIF encoder")
    try:
      pixerver2AvifConfigureEncoder(
        encoder,
        quality.cint,
        alphaQuality.cint,
        speed.cint,
        settingThreads(settings).cint,
        clampInt(settingInt(settings, "tileRowsLog2", 0), 0, 6).cint,
        clampInt(settingInt(settings, "tileColsLog2", 0), 0, 6).cint,
        (if settingBool(settings, "autoTiling", false): 1 else: 0).cint
      )

      var output: avifRWData
      avifEncoderWrite(encoder, imagePtr, addr output).raiseAvif("AVIF encode")
      try:
        result = copyCBuffer(output.data, output.size)
      finally:
        avifRWDataFree(addr output)
    finally:
      avifEncoderDestroy(encoder)
  finally:
    avifImageDestroy(imagePtr)

proc decodeAvif*(data: openArray[uint8]): RawImage =
  ## Decodes AVIF bytes to RGBA8/RGBA16 `RawImage`.
  if data.len == 0:
    raise newException(ValueError, "AVIF input is empty")
  let decoder = avifDecoderCreate()
  if decoder == nil:
    raise newException(CodecError, "could not allocate AVIF decoder")
  try:
    let imagePtr = avifImageCreateEmpty()
    if imagePtr == nil:
      raise newException(CodecError, "could not allocate AVIF image")
    try:
      avifDecoderReadMemory(decoder, imagePtr, dataPtr(data), data.len.csize_t)
        .raiseAvif("AVIF decode")

      var rgb: avifRGBImage
      avifRGBImageSetDefaults(addr rgb, imagePtr)
      let format = if rgb.depth > 8: rgba16 else: rgba8
      result = initRawImage(rgb.width.int, rgb.height.int, format)
      result.alphaMode = if avifImageIsOpaque(imagePtr) != 0: alphaNone else: alphaStraight

      result.iccProfile = avifIccProfile(imagePtr)
      result.orientation = ImageOrientation(pixerver2AvifOrientation(imagePtr))

      rgb.format = AVIF_RGB_FORMAT_RGBA
      rgb.depth = pixelDepth(format).uint32
      rgb.pixels = dataPtr(result.data)
      rgb.rowBytes = result.stride.uint32
      avifImageYUVToRGB(imagePtr, addr rgb).raiseAvif("AVIF RGB conversion")
    finally:
      avifImageDestroy(imagePtr)
  finally:
    avifDecoderDestroy(decoder)

proc sniffAvif(data: openArray[uint8]): bool =
  hasBrand(data, ["avif", "avis"])

const avifCodec* = CodecDef(
  name: "avif",
  aliases: @["av1"],
  mimes: @["image/avif"],
  sniff: sniffAvif,
  decode: decodeAvif,
  encode: encodeAvif,
  encodes: {rgba16}
)
