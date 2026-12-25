## High-level JPEG helpers for `RawImage`, backed by TurboJPEG.

import std/[json, os, strutils]

import pixerver2/rawimage
import pixerver2/codecs/jpeg
import pixerver2/imagecodecs/common

proc tjCheck(handle: tjhandle; rc: cint; action: string) =
  if rc != 0:
    raise newException(CodecError, action & " failed: " & $tj3GetErrorStr(handle))

# ---------------------------------------------------------------------------
# EXIF orientation

proc exifRead16(data: openArray[uint8]; at, tiff, stop: int; little: bool): int =
  ## Reads a 16-bit TIFF value inside [tiff, stop), or -1 when out of bounds.
  if at < tiff or at + 2 > stop:
    return -1
  if little: data[at].int or (data[at + 1].int shl 8)
  else: (data[at].int shl 8) or data[at + 1].int

proc exifRead32(data: openArray[uint8]; at, tiff, stop: int; little: bool): int =
  let a = exifRead16(data, at, tiff, stop, little)
  let b = exifRead16(data, at + 2, tiff, stop, little)
  if a < 0 or b < 0:
    return -1
  if little: a or (b shl 16) else: (a shl 16) or b

proc exifOrientation(data: openArray[uint8]; start, length: int): int =
  ## Reads tag 0x0112 from IFD0 of an APP1 "Exif" payload; 0 when absent.
  let stop = start + length
  if length < 14 or stop > data.len:
    return 0
  const ExifHeader = [0x45'u8, 0x78, 0x69, 0x66, 0x00, 0x00] # "Exif\0\0"
  for i, b in ExifHeader:
    if data[start + i] != b:
      return 0
  let tiff = start + 6
  let little =
    if data[tiff] == 0x49 and data[tiff + 1] == 0x49: true
    elif data[tiff] == 0x4D and data[tiff + 1] == 0x4D: false
    else: return 0

  template read16(at: int): int = exifRead16(data, at, tiff, stop, little)
  template read32(at: int): int = exifRead32(data, at, tiff, stop, little)

  if read16(tiff + 2) != 42:
    return 0
  let ifdOffset = read32(tiff + 4)
  if ifdOffset < 8:
    return 0
  let ifd = tiff + ifdOffset
  let count = read16(ifd)
  if count < 0:
    return 0
  for i in 0 ..< count:
    let entry = ifd + 2 + i * 12
    let tag = read16(entry)
    if tag < 0:
      return 0
    if tag == 0x0112:
      let value = read16(entry + 8)
      return (if value in 1 .. 8: value else: 0)
  0

proc jpegExifOrientation*(data: openArray[uint8]): ImageOrientation =
  ## Returns the EXIF orientation stored in a JPEG's APP1 segment, or
  ## `orientIdentity` when there is none. Only the marker segments before the
  ## image data are scanned.
  result = orientIdentity
  if data.len < 4 or data[0] != 0xFF or data[1] != 0xD8:
    return
  var pos = 2
  while pos + 4 <= data.len:
    if data[pos] != 0xFF:
      return
    let marker = data[pos + 1]
    if marker == 0xFF: # fill byte
      inc pos
      continue
    if marker == 0xD9 or marker == 0xDA: # EOI / start of scan
      return
    if marker == 0x01 or marker in 0xD0'u8 .. 0xD7'u8: # standalone markers
      pos += 2
      continue
    let segLen = (data[pos + 2].int shl 8) or data[pos + 3].int
    if segLen < 2 or pos + 2 + segLen > data.len:
      return
    if marker == 0xE1:
      let value = exifOrientation(data, pos + 4, segLen - 2)
      if value != 0:
        return ImageOrientation(value)
    pos += 2 + segLen

# ---------------------------------------------------------------------------
# Encode

proc parseBackground(value: string): tuple[r, g, b: uint8] =
  var hex = value.strip()
  if hex.startsWith("#"):
    hex = hex[1 .. ^1]
  if hex.len == 3:
    hex = hex[0] & hex[0] & hex[1] & hex[1] & hex[2] & hex[2]
  if hex.len != 6:
    raise newException(ValueError, "background must be a #rgb or #rrggbb color")
  try:
    let n = parseHexInt(hex)
    ((n shr 16 and 0xFF).uint8, (n shr 8 and 0xFF).uint8, (n and 0xFF).uint8)
  except ValueError:
    raise newException(ValueError, "background must be a #rgb or #rrggbb color")

proc flattenAlpha(image: RawImage; bg: tuple[r, g, b: uint8]): RawImage =
  ## Composites straight-alpha RGBA8 onto an opaque background color.
  result = initRawImage(image.width, image.height, rgba8)
  result.iccProfile = image.iccProfile
  result.transfer = image.transfer
  result.primaries = image.primaries
  result.orientation = image.orientation
  result.alphaMode = alphaNone
  let back = [bg.r.int, bg.g.int, bg.b.int]
  for y in 0 ..< image.height:
    let src = image.rowOffset(y)
    let dst = result.rowOffset(y)
    for x in 0 ..< image.width:
      let s = src + x * 4
      let d = dst + x * 4
      let a = image.data[s + 3].int
      for c in 0 .. 2:
        result.data[d + c] = uint8((image.data[s + c].int * a + back[c] * (255 - a) + 127) div 255)
      result.data[d + 3] = 0xFF

proc subsampling(settings: JsonNode): cint =
  case settingString(settings, "subsampling", "420").normalize().replace(":", "")
  of "444": TJSAMP_444
  of "422": TJSAMP_422
  of "420": TJSAMP_420
  of "gray", "grey", "grayscale", "greyscale": TJSAMP_GRAY
  else:
    raise newException(ValueError, "JPEG subsampling must be 444, 422, 420 or gray")

proc encodeJpeg*(image: RawImage; settings: JsonNode = nil): seq[uint8] =
  ## Encodes RGBA8 pixels as baseline or progressive JPEG.
  ##
  ## Settings: `quality` 1..100 (default 82), `subsampling` `"420"`
  ## (default), `"422"`, `"444"` or `"gray"`, `progressive` (default
  ## true), `optimize` Huffman tables (default true), `background` color used
  ## to flatten transparency (default `"#ffffff"`), `strip` to omit the ICC
  ## profile, plus the common resize settings.
  let resized = imageForEncode(image, settings)
  requireRgba8(resized, "JPEG")
  let input =
    if hasVisibleAlpha(resized):
      flattenAlpha(resized, parseBackground(settingString(settings, "background", "#ffffff")))
    else:
      resized

  let handle = tj3Init(TJINIT_COMPRESS)
  if handle == nil:
    raise newException(CodecError, "could not allocate JPEG encoder")
  try:
    let quality = clampInt(settingInt(settings, "quality", 82), 1, 100)
    handle.tjCheck(tj3Set(handle, TJPARAM_QUALITY, quality.cint), "JPEG quality setup")
    handle.tjCheck(tj3Set(handle, TJPARAM_SUBSAMP, subsampling(settings)),
                   "JPEG subsampling setup")
    let progressive = settingBool(settings, "progressive", true)
    handle.tjCheck(tj3Set(handle, TJPARAM_PROGRESSIVE, (if progressive: 1 else: 0).cint),
                   "JPEG progressive setup")
    let optimize = settingBool(settings, "optimize", true)
    handle.tjCheck(tj3Set(handle, TJPARAM_OPTIMIZE, (if optimize: 1 else: 0).cint),
                   "JPEG optimize setup")
    let profile = profileToEmbed(input, settings, gray = subsampling(settings) == TJSAMP_GRAY)
    if profile.len > 0:
      handle.tjCheck(tj3SetICCProfile(handle, profilePtr(profile), profile.len.csize_t),
                     "JPEG ICC profile setup")

    var outData: ptr uint8
    var outSize: csize_t
    try:
      # TurboJPEG leaves its buffer in outData also when it fails.
      handle.tjCheck(tj3Compress8(handle, dataPtr(input.data), input.width.cint,
                                  input.stride.cint, input.height.cint, TJPF_RGBA,
                                  addr outData, addr outSize),
                     "JPEG encode")
      result = copyCBuffer(outData, outSize)
    finally:
      tj3Free(outData)
  finally:
    tj3Destroy(handle)

# ---------------------------------------------------------------------------
# Decode

const ScanLimitSetting* = "PIXERVER_MAX_JPEG_SCANS"

proc jpegScanLimit*(): int =
  ## Most scans a progressive JPEG may have; 0 means any number. A small file
  ## can ask for the whole picture to be decoded again for each of thousands
  ## of scans, while real ones have about ten.
  let text = getEnv(ScanLimitSetting).strip()
  if text.len == 0:
    return 500
  try:
    result = parseInt(text)
  except ValueError:
    result = -1
  if result notin 0 .. 65535:
    raise newException(ValueError, ScanLimitSetting & " must be between 0 and 65535, not '" & text & "'")

proc decodeJpegChecked(data: openArray[uint8]): RawImage =
  ## Decodes an 8-bit JPEG to opaque RGBA8 `RawImage`, keeping the embedded
  ## ICC profile and EXIF orientation. CMYK/YCCK and 12/16-bit JPEGs are
  ## rejected with `UnsupportedCodecError`.
  if data.len == 0:
    raise newException(ValueError, "JPEG input is empty")
  let handle = tj3Init(TJINIT_DECOMPRESS)
  if handle == nil:
    raise newException(CodecError, "could not allocate JPEG decoder")
  try:
    # 4 = keep only ICC profile (APP2) markers.
    handle.tjCheck(tj3Set(handle, TJPARAM_SAVEMARKERS, 4), "JPEG marker setup")
    handle.tjCheck(tj3Set(handle, TJPARAM_SCANLIMIT, jpegScanLimit().cint), "JPEG scan limit setup")
    handle.tjCheck(tj3DecompressHeader(handle, dataPtr(data), data.len.csize_t),
                   "JPEG header parse")
    let width = tj3Get(handle, TJPARAM_JPEGWIDTH).int
    let height = tj3Get(handle, TJPARAM_JPEGHEIGHT).int
    let precision = tj3Get(handle, TJPARAM_PRECISION)
    if precision != 8:
      raise newException(UnsupportedCodecError,
                         "only 8-bit JPEG is supported (got " & $precision & "-bit)")
    let colorspace = tj3Get(handle, TJPARAM_COLORSPACE)
    if colorspace == TJCS_CMYK or colorspace == TJCS_YCCK:
      raise newException(UnsupportedCodecError, "CMYK/YCCK JPEG is not supported")
    checkDecodeDimensions(width, height, "JPEG")

    result = initRawImage(width, height, rgba8)
    result.alphaMode = alphaNone

    var icc: ptr uint8
    var iccSize: csize_t
    if tj3GetICCProfile(handle, addr icc, addr iccSize) == 0 and icc != nil:
      try:
        result.iccProfile = newString(iccSize.int)
        if iccSize > 0:
          copyMem(addr result.iccProfile[0], icc, iccSize.int)
      finally:
        tj3Free(icc)

    let rc = tj3Decompress8(handle, dataPtr(data), data.len.csize_t,
                            dataPtr(result.data), result.stride.cint, TJPF_RGBA)
    # A few warnings are harmless and common in files from cameras and old
    # programs; the picture is whole. Anything else fails the decode. The
    # library's own "only a warning" is no guide: once a file has ended early
    # it stays set, also for the errors that follow, and the picture is gray
    # or garbage from there on. Storing that as a success would hide a
    # cut-off upload.
    if rc != 0:
      let said = $tj3GetErrorStr(handle)
      var harmless = false
      for known in ["extraneous bytes before marker", "Invalid SOS parameters for sequential JPEG",
                    "unknown JFIF revision number", "Unknown Adobe color transform code"]:
        if known.toLowerAscii() in said.toLowerAscii(): harmless = true
      if "premature end" in said.toLowerAscii():
        raise newException(CodecError, "the JPEG is cut off: it ends before the picture does")
      elif not harmless or tj3GetErrorCode(handle) != TJERR_WARNING:
        raise newException(CodecError, "JPEG decode failed: " & said)

    result.orientation = jpegExifOrientation(data)
  finally:
    tj3Destroy(handle)

proc decodeJpeg*(data: openArray[uint8]): RawImage =
  try:
    result = decodeJpegChecked(data)
  except CodecError as e:
    # libjpeg's own words for the scan limit; say where the number comes from.
    if "scans" in e.msg and jpegScanLimit() > 0:
      raise newException(CodecError, e.msg & " (the limit is " & ScanLimitSetting & ", " &
        $jpegScanLimit() & "; 0 allows any number)")
    raise

proc sniffJpeg(data: openArray[uint8]): bool =
  hasBytes(data, 0, [0xFF'u8, 0xD8, 0xFF])

const jpegCodec* = CodecDef(
  name: "jpeg",
  aliases: @["jpg", "jpe", "jfif"],
  extension: "jpg",
  mimes: @["image/jpeg", "image/jpg", "image/pjpeg"],
  sniff: sniffJpeg,
  decode: decodeJpeg,
  encode: encodeJpeg
)
