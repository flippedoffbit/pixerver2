## High-level JPEG XL helpers for `RawImage`.

import std/json

import pixerver2/rawimage
import pixerver2/codecs/jxl
import pixerver2/imagecodecs/[cbridge, common]

proc toJxlOrientation(orientation: ImageOrientation): JxlOrientation =
  case orientation
  of orientIdentity:
    JXL_ORIENT_IDENTITY
  of orientFlipHorizontal:
    JXL_ORIENT_FLIP_HORIZONTAL
  of orientRotate180:
    JXL_ORIENT_ROTATE_180
  of orientFlipVertical:
    JXL_ORIENT_FLIP_VERTICAL
  of orientTranspose:
    JXL_ORIENT_TRANSPOSE
  of orientRotate90Cw:
    JXL_ORIENT_ROTATE_90_CW
  of orientAntiTranspose:
    JXL_ORIENT_ANTI_TRANSPOSE
  of orientRotate90Ccw:
    JXL_ORIENT_ROTATE_90_CCW

proc toImageOrientation(orientation: JxlOrientation): ImageOrientation =
  case orientation
  of JXL_ORIENT_IDENTITY:
    orientIdentity
  of JXL_ORIENT_FLIP_HORIZONTAL:
    orientFlipHorizontal
  of JXL_ORIENT_ROTATE_180:
    orientRotate180
  of JXL_ORIENT_FLIP_VERTICAL:
    orientFlipVertical
  of JXL_ORIENT_TRANSPOSE:
    orientTranspose
  of JXL_ORIENT_ROTATE_90_CW:
    orientRotate90Cw
  of JXL_ORIENT_ANTI_TRANSPOSE:
    orientAntiTranspose
  of JXL_ORIENT_ROTATE_90_CCW:
    orientRotate90Ccw

proc jxlDistanceFromQuality(quality: int): float =
  if quality >= 100:
    0.0
  else:
    max(0.01, (100 - clampInt(quality, 0, 100)).float / 10.0)

proc raiseJxl(status: JxlEncoderStatus; action: string) =
  if status != JXL_ENC_SUCCESS:
    raise newException(CodecError, action & " failed")

proc raiseJxlDec(status: JxlDecoderStatus; action: string) =
  if status != JXL_DEC_SUCCESS:
    raise newException(CodecError, action & " failed")

proc encodeJxl*(image: RawImage; settings: JsonNode = nil): seq[uint8] =
  ## Encodes RGBA pixels as JPEG XL.
  ##
  ## Settings: `quality` 0..100 or direct `distance`, `lossless`, `effort`
  ## 1..9, `container`, `threads`, `strip` to omit the ICC profile, plus common
  ## resize settings.
  let input = imageForEncode(image, settings)
  let encoder = JxlEncoderCreate(nil)
  if encoder == nil:
    raise newException(CodecError, "could not allocate JXL encoder")

  var runner: pointer
  try:
    let lossless = settingBool(settings, "lossless", false)
    let threads = settingThreads(settings)
    if threads > 1:
      runner = JxlThreadParallelRunnerCreate(nil, threads.csize_t)
      if runner == nil:
        raise newException(CodecError, "could not allocate JXL thread runner")
      JxlEncoderSetParallelRunner(encoder, JxlThreadParallelRunner, runner)
        .raiseJxl("JXL parallel runner setup")

    JxlEncoderUseContainer(
      encoder,
      if settingBool(settings, "container", true): JXL_TRUE else: JXL_FALSE
    ).raiseJxl("JXL container setup")

    var info: JxlBasicInfo
    JxlEncoderInitBasicInfo(addr info)
    info.xsize = input.width.uint32
    info.ysize = input.height.uint32
    info.bits_per_sample = pixelDepth(input.format).uint32
    info.exponent_bits_per_sample = if input.format == rgbaF16: 5'u32 else: 0'u32
    info.num_color_channels = 3
    info.num_extra_channels = 1
    info.alpha_bits = pixelDepth(input.format).uint32
    info.alpha_exponent_bits = if input.format == rgbaF16: 5'u32 else: 0'u32
    info.alpha_premultiplied = if input.alphaMode == alphaPremultiplied: JXL_TRUE else: JXL_FALSE
    info.orientation = toJxlOrientation(input.orientation)
    info.uses_original_profile = if lossless: JXL_TRUE else: JXL_FALSE
    JxlEncoderSetBasicInfo(encoder, addr info).raiseJxl("JXL basic info setup")
    let profile = profileToEmbed(input, settings)
    if profile.len > 0 and
        pixerver2JxlSetIcc(encoder, profilePtr(profile), profile.len.csize_t) == 0:
      raise newException(CodecError, "JXL ICC profile setup failed")

    let frameSettings = JxlEncoderFrameSettingsCreate(encoder, nil)
    if frameSettings == nil:
      raise newException(CodecError, "could not allocate JXL frame settings")

    if lossless:
      JxlEncoderSetFrameLossless(frameSettings, JXL_TRUE).raiseJxl("JXL lossless setup")
    else:
      let distance =
        if setting(settings, "distance") != nil:
          max(0.0, settingFloat(settings, "distance", 1.0))
        else:
          jxlDistanceFromQuality(settingInt(settings, "quality", 90))
      JxlEncoderSetFrameDistance(frameSettings, distance.cfloat)
        .raiseJxl("JXL distance setup")

    let effort = clampInt(settingInt(settings, "effort", 7), 1, 9)
    JxlEncoderFrameSettingsSetOption(
      frameSettings,
      JXL_ENC_FRAME_SETTING_EFFORT,
      effort.int64
    ).raiseJxl("JXL effort setup")

    var buffer = toJxlConstBuffer(input)
    JxlEncoderAddImageFrame(
      frameSettings,
      addr buffer.pixelFormat,
      buffer.data,
      buffer.size
    ).raiseJxl("JXL frame encode")
    JxlEncoderCloseInput(encoder)

    var chunk = newSeq[uint8](16 * 1024)
    while true:
      var nextOut = addr chunk[0]
      var availOut = chunk.len.csize_t
      let status = JxlEncoderProcessOutput(encoder, addr nextOut, addr availOut)
      let used = chunk.len - availOut.int
      if used > 0:
        let oldLen = result.len
        result.setLen(oldLen + used)
        copyMem(addr result[oldLen], addr chunk[0], used)
      case status
      of JXL_ENC_SUCCESS:
        break
      of JXL_ENC_NEED_MORE_OUTPUT:
        discard
      of JXL_ENC_ERROR:
        raise newException(CodecError, "JXL encode failed: " & $JxlEncoderGetError(encoder))
    if result.len == 0:
      raise newException(CodecError, "JXL encode produced no output")
  finally:
    if runner != nil:
      JxlThreadParallelRunnerDestroy(runner)
    JxlEncoderDestroy(encoder)

proc decodeJxl*(data: openArray[uint8]): RawImage =
  ## Decodes JPEG XL bytes to `RawImage`.
  if data.len == 0:
    raise newException(ValueError, "JXL input is empty")
  let decoder = JxlDecoderCreate(nil)
  if decoder == nil:
    raise newException(CodecError, "could not allocate JXL decoder")

  var outBuffer: JxlRawImageBuffer
  var haveBuffer = false
  try:
    JxlDecoderSubscribeEvents(
      decoder,
      cint(ord(JXL_DEC_BASIC_INFO)) or cint(ord(JXL_DEC_COLOR_ENCODING)) or
        cint(ord(JXL_DEC_FULL_IMAGE))
    ).raiseJxlDec("JXL event subscription")
    JxlDecoderSetInput(decoder, dataPtr(data), data.len.csize_t).raiseJxlDec("JXL input setup")
    JxlDecoderCloseInput(decoder)

    while true:
      let status = JxlDecoderProcessInput(decoder)
      case status
      of JXL_DEC_BASIC_INFO:
        var info: JxlBasicInfo
        JxlDecoderGetBasicInfo(decoder, addr info).raiseJxlDec("JXL basic info read")
        let format =
          if info.exponent_bits_per_sample > 0:
            rgbaF16
          elif info.bits_per_sample > 8:
            rgba16
          else:
            rgba8
        checkDecodeDimensions(info.xsize.int, info.ysize.int, "JPEG XL")
        result = initRawImage(info.xsize.int, info.ysize.int, format)
        result.alphaMode =
          if info.alpha_bits == 0:
            alphaNone
          elif info.alpha_premultiplied == JXL_TRUE:
            alphaPremultiplied
          else:
            alphaStraight
        result.orientation = toImageOrientation(info.orientation)
        outBuffer = toJxlBuffer(result)
      of JXL_DEC_COLOR_ENCODING:
        result.iccProfile = jxlIccProfile(decoder)
      of JXL_DEC_NEED_IMAGE_OUT_BUFFER:
        if result.data.len == 0:
          raise newException(CodecError, "JXL decoder requested output before basic info")
        JxlDecoderSetImageOutBuffer(
          decoder,
          addr outBuffer.pixelFormat,
          outBuffer.data,
          outBuffer.size
        ).raiseJxlDec("JXL output setup")
        haveBuffer = true
      of JXL_DEC_FULL_IMAGE:
        if not haveBuffer:
          raise newException(CodecError, "JXL decode completed without output buffer")
        break
      of JXL_DEC_SUCCESS:
        if not haveBuffer:
          raise newException(CodecError, "JXL decode completed without image")
        break
      of JXL_DEC_ERROR:
        raise newException(CodecError, "JXL decode failed")
      else:
        discard
  finally:
    JxlDecoderDestroy(decoder)

proc sniffJxl(data: openArray[uint8]): bool =
  hasBytes(data, 0, [0xFF'u8, 0x0A]) or # bare codestream
    hasBytes(data, 0, [0x00'u8, 0x00, 0x00, 0x0C, 0x4A, 0x58, 0x4C, 0x20,
                       0x0D, 0x0A, 0x87, 0x0A])

const jxlCodec* = CodecDef(
  name: "jxl",
  aliases: @["jpegxl", "jpeg-xl"],
  mimes: @["image/jxl", "image/jpegxl", "image/jpeg-xl"],
  sniff: sniffJxl,
  decode: decodeJxl,
  encode: encodeJxl,
  encodes: {rgba16, rgbaF16}
)
