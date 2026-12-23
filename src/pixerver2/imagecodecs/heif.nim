## High-level HEIF/HEIC helpers for `RawImage`.

import pixerver2/rawimage
import pixerver2/imagecodecs/common

const HeicSupported* = not defined(pixerverNoHeic)
  ## False in builds made with `-d:pixerverNoHeic` (`./build.sh --no-heic`), which
  ## contain neither libheif nor libde265.

when HeicSupported:
  import pixerver2/codecs/heif

proc decodeHeif*(data: openArray[uint8]): RawImage =
  ## Decodes the primary HEIF/HEIC image to RGBA8 `RawImage`.
  when HeicSupported:
    decodeHeifPrimaryToRawImage(data, rgba8)
  else:
    raise newException(UnsupportedCodecError, "this build does not include HEIC input")

proc sniffHeif(data: openArray[uint8]): bool =
  # AVIF files may list the generic mif1 brand as well.
  hasBrand(data, ["heic", "heix", "hevc", "hevx", "heim", "heis", "hevm",
                  "hevs", "mif1", "msf1", "mif2"]) and
    not hasBrand(data, ["avif", "avis"])

const heifCodec* = CodecDef(
  name: "heif",
  aliases: @["heic"],
  extension: "heic",
  mimes: @["image/heif", "image/heic", "image/heif-sequence", "image/heic-sequence"],
  sniff: sniffHeif,
  decode: decodeHeif # there is no encoder: input only
)
