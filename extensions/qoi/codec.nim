## QOI, the "Quite OK Image" format: https://qoiformat.org
##
## Lossless, very fast, and simple enough to implement here without a C
## library. It doubles as the worked example for docs/adding-a-format.md.
## QOI cannot store a color profile, so wide-gamut photos lose theirs.

import pixerver2/codecapi

const
  HeaderSize = 14
  EndMarker = [0'u8, 0, 0, 0, 0, 0, 0, 1]

type Pixel = array[4, uint8] # r, g, b, a

func slot(p: Pixel): int =
  (p[0].int * 3 + p[1].int * 5 + p[2].int * 7 + p[3].int * 11) and 63

proc sniff(data: openArray[uint8]): bool =
  hasAscii(data, 0, "qoif")

proc decode(data: openArray[uint8]): RawImage =
  if data.len < HeaderSize + EndMarker.len or not sniff(data):
    raise newException(CodecError, "not a QOI file")

  func bigEndian(data: openArray[uint8]; at: int): int =
    (data[at].int shl 24) or (data[at + 1].int shl 16) or
      (data[at + 2].int shl 8) or data[at + 3].int
  let width = bigEndian(data, 4)
  let height = bigEndian(data, 8)
  let channels = data[12]
  # The file decides how much memory the pixels take, so check before
  # allocating: first the general limit, then what this many bytes can hold
  # (one byte covers at most 62 pixels).
  checkDecodeDimensions(width, height, "QOI")
  let stop = data.len - EndMarker.len
  if channels notin {3'u8, 4'u8} or width * height > (stop - HeaderSize) * 62:
    raise newException(CodecError, "QOI file is damaged")

  result = initRawImage(width, height)
  result.alphaMode = if channels == 4: alphaStraight else: alphaNone
  var seen: array[64, Pixel]
  var pixel: Pixel = [0'u8, 0, 0, 255]
  var at = HeaderSize
  var run = 0

  template next(): uint8 =
    # Every read is checked: an out-of-range index would be a Defect, which
    # ends the worker thread instead of failing one job.
    if at >= stop:
      raise newException(CodecError, "QOI file is truncated")
    let b = data[at]
    inc at
    b

  for i in 0 ..< width * height:
    if run > 0:
      dec run
    else:
      let tag = next()
      case tag
      of 0xFE: # RGB
        for c in 0 .. 2: pixel[c] = next()
      of 0xFF: # RGBA
        for c in 0 .. 3: pixel[c] = next()
      of 0x00 .. 0x3F: # a color seen before
        pixel = seen[tag]
      of 0x40 .. 0x7F: # small difference; arithmetic wraps around
        pixel[0] += ((tag shr 4) and 3) - 2
        pixel[1] += ((tag shr 2) and 3) - 2
        pixel[2] += (tag and 3) - 2
      of 0x80 .. 0xBF: # larger difference, relative to green
        let green = (tag and 0x3F) - 32
        let rest = next()
        pixel[0] += green + (rest shr 4) - 8
        pixel[1] += green
        pixel[2] += green + (rest and 15) - 8
      of 0xC0 .. 0xFD: # repeat
        run = int(tag and 0x3F)
      seen[slot(pixel)] = pixel
    copyMem(addr result.data[i * 4], addr pixel[0], 4)
  if channels == 3: # alpha is meaningless here
    for i in 0 ..< width * height:
      result.data[i * 4 + 3] = 255

proc encode(image: RawImage; settings: JsonNode): seq[uint8] =
  validateRawImage(image)
  requireRgba8(image, "QOI") # guaranteed by the pipeline; see CodecDef.encodes
  let opaque = not hasVisibleAlpha(image)
  result = newSeqOfCap[uint8](image.width * image.height + HeaderSize + EndMarker.len)
  for c in "qoif": result.add uint8(c)
  for value in [image.width, image.height]:
    for shift in [24, 16, 8, 0]: result.add uint8((value shr shift) and 255)
  result.add(if opaque: 3'u8 else: 4'u8)
  result.add 0'u8 # sRGB

  var seen: array[64, Pixel]
  var previous: Pixel = [0'u8, 0, 0, 255]
  var run = 0
  template flushRun() =
    if run > 0:
      result.add 0xC0'u8 or uint8(run - 1)
      run = 0

  for y in 0 ..< image.height:
    let row = image.rowOffset(y) # rows can be padded: never assume width * 4
    for x in 0 ..< image.width:
      var pixel: Pixel
      copyMem(addr pixel[0], unsafeAddr image.data[row + x * 4], 4)
      if opaque: pixel[3] = 255
      if pixel == previous:
        inc run
        if run == 62: flushRun()
        continue
      flushRun()
      if seen[slot(pixel)] == pixel:
        result.add uint8(slot(pixel))
      else:
        seen[slot(pixel)] = pixel
        if pixel[3] != previous[3]:
          result.add 0xFF'u8
          result.add pixel
        else:
          let dr = pixel[0] - previous[0] # wrap around, as the format wants
          let dg = pixel[1] - previous[1]
          let db = pixel[2] - previous[2]
          if dr + 2 < 4 and dg + 2 < 4 and db + 2 < 4:
            result.add 0x40'u8 or ((dr + 2) shl 4) or ((dg + 2) shl 2) or (db + 2)
          elif dg + 32 < 64 and dr - dg + 8 < 16 and db - dg + 8 < 16:
            result.add 0x80'u8 or (dg + 32)
            result.add ((dr - dg + 8) shl 4) or (db - dg + 8)
          else:
            result.add 0xFE'u8
            result.add pixel.toOpenArray(0, 2)
      previous = pixel
  flushRun()
  result.add EndMarker

const codec* = CodecDef(
  name: "qoi",
  mimes: @["image/qoi", "image/x-qoi"],
  sniff: sniff,
  decode: decode,
  encode: encode
)
