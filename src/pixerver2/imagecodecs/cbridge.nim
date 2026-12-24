## Small C helpers used by high-level codec wrappers.

import pixerver2/codecs/[avif, jxl, webp]

const CodecBridgeC = staticRead("cbridge.c")

{.emit: CodecBridgeC.}

proc pixerver2FreeCBuffer*(p: pointer) {.importc: "pixerver2_free_c_buffer", cdecl.}

proc pixerver2WebpEncodeRgba*(
  rgba: ptr uint8;
  width, height, stride: cint;
  quality: cfloat;
  lossless, webpMethod, alphaQuality, exact, threadLevel: cint;
  outData: ptr ptr uint8
): csize_t {.importc: "pixerver2_webp_encode_rgba", cdecl.}

proc pixerver2AvifConfigureEncoder*(
  encoder: ptr avifEncoder;
  quality, qualityAlpha, speed, maxThreads: cint;
  tileRowsLog2, tileColsLog2, autoTiling: cint
) {.importc: "pixerver2_avif_configure_encoder", cdecl.}

proc pixerver2AvifConfigureImageForRgbLossless*(
  image: ptr avifImage
) {.importc: "pixerver2_avif_configure_image_for_rgb_lossless", cdecl.}

proc pixerver2AvifUseVideoRange*(image: ptr avifImage) {.
  importc: "pixerver2_avif_use_video_range", cdecl.}

proc pixerver2AvifCopyYuv420*(image: ptr avifImage; output: ptr uint8) {.
  importc: "pixerver2_avif_copy_yuv420", cdecl.}

proc pixerver2WebpWithIcc*(webp: ptr uint8; webpSize: csize_t; icc: ptr uint8;
                           iccSize: csize_t; outData: ptr ptr uint8): csize_t {.
  importc: "pixerver2_webp_with_icc", cdecl.}

proc pixerver2WebpIcc(webp: ptr uint8; webpSize: csize_t; outData: ptr ptr uint8): csize_t {.
  importc: "pixerver2_webp_icc", cdecl.}
proc pixerver2AvifIcc(image: ptr avifImage; outData: ptr ptr uint8): csize_t {.
  importc: "pixerver2_avif_icc", cdecl.}
proc pixerver2JxlIcc(decoder: ptr JxlDecoder; outData: ptr ptr uint8): csize_t {.
  importc: "pixerver2_jxl_icc", cdecl.}

proc pixerver2AvifParsedSize*(decoder: ptr avifDecoder; width, height: ptr uint32) {.
  importc: "pixerver2_avif_parsed_size", cdecl.}

proc pixerver2AvifOrientation*(image: ptr avifImage): cint {.
  importc: "pixerver2_avif_orientation", cdecl.}

proc pixerver2AvifSetOrientation*(image: ptr avifImage; orientation: cint) {.
  importc: "pixerver2_avif_set_orientation", cdecl.}

proc pixerver2JxlSetIcc*(encoder: ptr JxlEncoder; icc: ptr uint8; iccSize: csize_t): cint {.
  importc: "pixerver2_jxl_set_icc", cdecl.}

template takeProfile(call: untyped): string =
  var data {.inject.}: ptr uint8
  let size = call
  var profile = newString(size.int)
  if size > 0:
    copyMem(addr profile[0], data, size.int)
  pixerver2FreeCBuffer(data)
  profile

proc webpIccProfile*(webp: ptr uint8; size: csize_t): string =
  ## The embedded ICC profile, or "".
  takeProfile(pixerver2WebpIcc(webp, size, addr data))

proc avifIccProfile*(image: ptr avifImage): string =
  takeProfile(pixerver2AvifIcc(image, addr data))

proc jxlIccProfile*(decoder: ptr JxlDecoder): string =
  ## Profile of the decoded pixels, or "" for plain sRGB.
  takeProfile(pixerver2JxlIcc(decoder, addr data))
