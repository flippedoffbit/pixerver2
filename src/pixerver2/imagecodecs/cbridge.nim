## Small C helpers used by high-level codec wrappers.

import pixerver2/codecs/[avif, webp]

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
