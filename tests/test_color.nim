## Color profiles and orientation through every codec, watermark placement,
## and limits on codec settings.

import std/[base64, cpuinfo, json, math, strutils]
import unittest

import pixerver2/imagecodecs
import pixerver2/pipeline
import pixerver2/rawimage
import pixerver2/spec
import pixerver2/imageops

proc be32(v: int): string =
  for shift in [24, 16, 8, 0]: result.add char((v shr shift) and 255)

proc fixed(v: float): string = be32(int(round(v * 65536)) and 0xFFFFFFFF)

proc matrixProfile(space = "RGB "): string =
  ## A minimal ICC v2 display profile with Display P3 primaries, gamma 2.2.
  proc xyz(x, y, z: float): string = "XYZ " & be32(0) & fixed(x) & fixed(y) & fixed(z)
  let curve = "curv" & be32(0) & be32(1) & "\x02\x33\x00\x00"
  let desc = "desc" & be32(0) & be32(8) & "Test P3\0" & be32(0) & be32(0) &
             "\0\0\0" & repeat('\0', 67) & "\0\0"
  var tags = @[("desc", desc), ("cprt", "text" & be32(0) & "none\0\0\0\0"),
               ("wtpt", xyz(0.9642, 1.0, 0.8249))]
  if space == "RGB ":
    tags.add [("rXYZ", xyz(0.51512, 0.24120, -0.00105)), ("gXYZ", xyz(0.29198, 0.69225, 0.04189)),
              ("bXYZ", xyz(0.15710, 0.06657, 0.78407)),
              ("rTRC", curve), ("gTRC", curve), ("bTRC", curve)]
  else:
    tags.add ("kTRC", curve)
  var table = be32(tags.len)
  var data = ""
  let base = 128 + 4 + 12 * tags.len
  for (name, value) in tags:
    table.add name & be32(base + data.len) & be32(value.len)
    data.add value
    while data.len mod 4 != 0: data.add '\0'
  result = be32(base + data.len) & "none" & be32(0x02400000) & "mntr" & space & "XYZ " &
    repeat('\0', 12) & "acsp" & repeat('\0', 28) & fixed(0.9642) & fixed(1.0) & fixed(0.8249) &
    repeat('\0', 48)
  doAssert result.len == 128
  result.add table & data

proc sample(w = 24, h = 16): RawImage =
  result = initRawImage(w, h, rgba8)
  result.alphaMode = alphaNone
  for i in 0 ..< w * h:
    result.data[i * 4] = uint8(i mod 200)
    result.data[i * 4 + 1] = 120
    result.data[i * 4 + 2] = 40
    result.data[i * 4 + 3] = 255

const Outputs = [codecJpeg, codecPng, codecWebp, codecAvif, codecJxl]

suite "color profiles":

  test "every output format keeps the profile":
    var image = sample()
    image.iccProfile = matrixProfile()
    for codec in Outputs:
      for lossless in [false, true]:
        checkpoint(codecName(codec) & " lossless=" & $lossless)
        let decoded = decode(codec, encode(codec, image, %*{"lossless": lossless}))
        check decoded.width == image.width
        if codec == codecJxl and not lossless:
          # Lossy JXL stores its own color space; the pixels come back as sRGB.
          discard
        else:
          check decoded.iccProfile == image.iccProfile

  test "lossy JXL converts through the profile instead of ignoring it":
    # The same numbers mean a stronger red in P3 than in sRGB.
    var image = initRawImage(32, 32, rgba8)
    image.alphaMode = alphaNone
    for i in 0 ..< 32 * 32:
      image.data[i * 4] = 200
      image.data[i * 4 + 1] = 80
      image.data[i * 4 + 2] = 80
      image.data[i * 4 + 3] = 255
    let plain = decode(codecJxl, encode(codecJxl, image, nil))
    image.iccProfile = matrixProfile()
    let tagged = decode(codecJxl, encode(codecJxl, image, nil))
    let center = 4 * (16 * 32 + 16)
    checkpoint($plain.data[center] & " -> " & $tagged.data[center] & ", profile " &
               $tagged.iccProfile.len)
    check tagged.iccProfile.len > 0 or tagged.data[center].int > plain.data[center].int + 5

  test "strip leaves the profile out":
    var image = sample()
    image.iccProfile = matrixProfile()
    for codec in Outputs:
      checkpoint(codecName(codec))
      check decode(codec, encode(codec, image, %*{"strip": true})).iccProfile.len == 0

  test "profiles that do not describe RGB pixels are dropped, not embedded":
    for profile in [matrixProfile("GRAY"), "garbage", repeat('x', 500)]:
      var image = sample()
      image.iccProfile = profile
      for codec in Outputs:
        checkpoint(codecName(codec))
        check decode(codec, encode(codec, image, nil)).iccProfile.len == 0

  test "images without a profile stay without one":
    for codec in Outputs:
      checkpoint(codecName(codec))
      check decode(codec, encode(codec, sample(), nil)).iccProfile.len == 0

suite "orientation":
  test "AVIF rotation and mirroring properties are read":
    for value in ImageOrientation:
      var image = sample()
      image.orientation = value
      check decode(codecAvif, encode(codecAvif, image, nil)).orientation == value

suite "HEIC support":
  test "builds without HEIC say so":
    # The opening box of a HEIC file: enough to be recognized, not decoded.
    let heic = "\0\0\0\x18ftypheic\0\0\0\0mif1heic"
    var message = ""
    try:
      discard decodeSource(heic.toOpenArrayByte(0, heic.high))
    except ValueError as e:
      message = e.msg
    check "could not decode heif input" in message
    check ("does not include HEIC" in message) == not HeicSupported

suite "codec settings":
  test "threads never exceed the machine's cores":
    check settingThreads(%*{"threads": 100_000}) == countProcessors()
    check settingThreads(%*{"threads": -5}) == 1
    check settingThreads(nil) == 1

suite "watermarks":
  test "the mark stays visible on a cover thumbnail":
    var mark = initRawImage(20, 10, rgba8)
    for i in 0 ..< 200:
      mark.data[i * 4] = 255
      mark.data[i * 4 + 3] = 255
    let encoded = encode(codecPng, mark, nil)
    let settings = $(%*{"image": base64.encode(encoded), "opacity": 1, "width": 0.2,
                        "margin": 0.05})
    var base = initRawImage(300, 100, rgba8)
    base.alphaMode = alphaNone
    for i in 0 ..< 300 * 100:
      base.data[i * 4 + 2] = 255
      base.data[i * 4 + 3] = 255
    let prepared = prepareOutput(base, OutputPlan(settings: "{}", transforms: @[
      TransformPlan(name: "watermark", kind: "watermark", settings: settings)]))
    let thumb = render(prepared, codecPng, ResolutionPlan(width: 100, height: 100,
      fit: fitCover, filter: filterLinear))
    check (thumb.width, thumb.height) == (100, 100)
    let image = decode(codecPng, thumb.data)
    proc red(x, y: int): bool = image.data[image.rowOffset(y) + x * 4] > 200'u8
    check red(85, 90)      # 20x10 mark, 5 px from the bottom right corner
    check not red(50, 50)
    check not red(98, 98)
