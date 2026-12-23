## The __NAME__ format.
##
## `./build.sh new __NAME__` made this file. As it stands it is a complete
## format: a signature, the size, and uncompressed pixels. Check that it works
## with `./build.sh test codecs`, then replace the parts marked TODO.

import pixerver2/codecapi

const
  Signature = "__NAME__" # TODO: the bytes real files start with
  HeaderSize = Signature.len + 8

proc sniff(data: openArray[uint8]): bool =
  ## Is this file ours? Look at a few bytes only.
  hasAscii(data, 0, Signature)

proc decode(data: openArray[uint8]): RawImage =
  ## File to pixels. `data` comes from strangers: check every length before
  ## using it, and raise CodecError when something is wrong.
  if data.len < HeaderSize or not sniff(data):
    raise newException(CodecError, "not a __NAME__ file")
  # TODO: read the real header.
  func number(data: openArray[uint8]; at: int): int =
    (data[at].int shl 24) or (data[at + 1].int shl 16) or
      (data[at + 2].int shl 8) or data[at + 3].int
  let width = number(data, Signature.len)
  let height = number(data, Signature.len + 4)
  checkDecodeDimensions(width, height, "__NAME__") # before allocating
  if data.len - HeaderSize < width * height * 4:
    raise newException(CodecError, "__NAME__ file is truncated")

  result = initRawImage(width, height) # rgba8, tightly packed
  result.alphaMode = alphaStraight     # or alphaNone when there is no alpha
  # TODO: decode the real pixel data.
  copyMem(addr result.data[0], unsafeAddr data[HeaderSize], result.data.len)

proc encode(image: RawImage; settings: JsonNode): seq[uint8] =
  ## Pixels to file. Delete this proc, and `encode` below, for a format that
  ## is only read.
  validateRawImage(image)
  # TODO: read settings, e.g. settingInt(settings, "quality", 80).
  for c in Signature: result.add uint8(c)
  for value in [image.width, image.height]:
    for shift in [24, 16, 8, 0]: result.add uint8((value shr shift) and 255)
  # TODO: encode for real. Rows can be padded, so go through rowOffset.
  for y in 0 ..< image.height:
    let row = image.rowOffset(y)
    result.add image.data.toOpenArray(row, row + image.width * 4 - 1)

const codec* = CodecDef(
  name: "__NAME__",            # must match the folder name
  mimes: @["image/x-__NAME__"], # TODO
  sniff: sniff,
  decode: decode,
  encode: encode
)
