import std/[options, os]
import unittest

import pixerver2/rawimage
import pixerver2/imagecodecs
import pixerver2/imageops
from pixerver2/imagecodecs/common import decodePixelLimit
import pixerver2/ids

proc idImage(w, h: int): RawImage =
  ## Each pixel's R/G channels hold its x/y; makes geometry checks exact.
  result = initRawImage(w, h, rgba8)
  result.alphaMode = alphaNone
  for y in 0 ..< h:
    for x in 0 ..< w:
      let o = result.rowOffset(y) + x * 4
      result.data[o] = uint8(x)
      result.data[o + 1] = uint8(y)
      result.data[o + 2] = 7
      result.data[o + 3] = 255

proc at(img: RawImage; x, y: int): (int, int) =
  let o = img.rowOffset(y) + x * 4
  (img.data[o].int, img.data[o + 1].int)

proc solid(w, h: int; r, g, b, a: uint8; format = rgba8): RawImage =
  result = initRawImage(w, h, format)
  result.alphaMode = alphaStraight
  for y in 0 ..< h:
    for x in 0 ..< w:
      if format == rgba8:
        let o = result.rowOffset(y) + x * 4
        result.data[o] = r; result.data[o + 1] = g
        result.data[o + 2] = b; result.data[o + 3] = a
      else:
        let p = cast[ptr array[4, uint16]](addr result.data[result.rowOffset(y) + x * 8])
        p[0] = r.uint16 * 257; p[1] = g.uint16 * 257
        p[2] = b.uint16 * 257; p[3] = a.uint16 * 257

suite "format sniffing":
  test "every encodable codec is recognized from its bytes":
    let img = solid(8, 8, 10, 200, 30, 255)
    for codec in [codecJpeg, codecPng, codecWebp, codecAvif, codecJxl]:
      let encoded = encode(codec, img, nil)
      check sniffCodec(encoded) == some(codec)

  test "unknown bytes are not recognized":
    check sniffCodec(@[1'u8, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16]).isNone
    check sniffCodec(newSeq[uint8]()).isNone

suite "geometry":
  test "orientation 6 rotates 90 degrees clockwise":
    let src = idImage(3, 2)
    var tagged = src
    tagged.orientation = orientRotate90Cw
    let out6 = applyOrientation(tagged)
    check out6.width == 2
    check out6.height == 3
    check out6.orientation == orientIdentity
    check out6.at(0, 0) == (0, 1) # bottom-left moves to top-left
    check out6.at(1, 0) == (0, 0)
    check out6.at(1, 2) == (2, 0)

  test "orientation 8 rotates counter-clockwise and 3 rotates 180":
    let src = idImage(3, 2)
    let out8 = reorient(src, orientRotate90Ccw)
    check out8.at(0, 0) == (2, 0) # top-right moves to top-left
    let out3 = reorient(src, orientRotate180)
    check out3.at(0, 0) == (2, 1)

  test "every orientation is undone by its inverse":
    let src = idImage(5, 3)
    let inverse = [orientIdentity, orientFlipHorizontal, orientRotate180,
                   orientFlipVertical, orientTranspose, orientRotate90Ccw,
                   orientAntiTranspose, orientRotate90Cw]
    for o in ImageOrientation:
      let back = reorient(reorient(src, o), inverse[ord(o) - 1])
      check back.data == src.data

  test "rotate accepts negative and full turns":
    let src = idImage(4, 3)
    check rotate(rotate(src, 90), -90).data == src.data
    check rotate(src, 360).data == src.data
    expect ValueError:
      discard rotate(src, 45)

  test "crop clips to bounds and rejects empty rectangles":
    let src = idImage(6, 4)
    let c = crop(src, 4, 2, 10, 10)
    check c.width == 2
    check c.height == 2
    check c.at(0, 0) == (4, 2)
    expect ValueError:
      discard crop(src, 10, 10, 2, 2)

  test "crop numbers of any size are an error, not a crash":
    let src = idImage(6, 4)
    for (x, y, w, h) in [(high(int), 0, 1, 1), (0, high(int), 1, 1), (low(int), low(int), high(int), high(int)),
                         (1, 1, low(int), low(int)), (high(int), high(int), high(int), high(int))]:
      expect ValueError:
        discard crop(src, x, y, w, h)
    let all = crop(src, 0, 0, high(int), high(int))
    check (all.width, all.height) == (6, 4)
    for (w, h) in [(NaN, 1.0), (1.0, NaN), (Inf, 1.0), (1.0, Inf), (Inf, Inf), (0.0, 1.0), (-1.0, 1.0)]:
      expect ValueError:
        discard cropToAspect(src, w, h)

  test "cropToAspect center-crops":
    let c = cropToAspect(idImage(16, 12), 1, 1)
    check c.width == 12
    check c.height == 12
    check c.at(0, 0) == (2, 0)

suite "resampling":
  test "solid colors survive lanczos resizing in rgba8 and rgba16":
    for format in [rgba8, rgba16]:
      let src = solid(40, 30, 200, 100, 50, 255, format)
      let small = resize(src, 13, 7)
      check small.width == 13
      check small.height == 7
      check small.format == format
      let big = resize(src, 81, 61)
      for img in [small, big]:
        for y in 0 ..< img.height:
          for x in 0 ..< img.width:
            if format == rgba8:
              let o = img.rowOffset(y) + x * 4
              check abs(img.data[o].int - 200) <= 1
              check abs(img.data[o + 2].int - 50) <= 1
            else:
              let p = cast[ptr array[4, uint16]](unsafeAddr img.data[img.rowOffset(y) + x * 8])
              check abs(p[0].int - 200 * 257) <= 300

  test "transparent pixels do not darken edges":
    var src = solid(32, 32, 255, 255, 255, 255)
    for y in 0 ..< 32:
      for x in 16 ..< 32:
        let o = src.rowOffset(y) + x * 4
        for c in 0 .. 3: src.data[o + c] = 0 # transparent black
    let small = resize(src, 8, 8)
    var sawEdge = false
    for y in 0 ..< 8:
      for x in 0 ..< 8:
        let o = small.rowOffset(y) + x * 4
        let a = small.data[o + 3]
        if a > 10 and a < 245:
          sawEdge = true
          check small.data[o] >= 250'u8
    check sawEdge

  test "fit dimensions":
    check fitDimensions(4000, 3000, 800, 600, fitInside, false) == (800, 600)
    check fitDimensions(3000, 4000, 800, 600, fitInside, false) == (450, 600)
    check fitDimensions(3000, 4000, 800, 600, fitCover, false) == (800, 600)
    check fitDimensions(3000, 4000, 800, 600, fitFill, false) == (800, 600)
    check fitDimensions(100, 75, 800, 600, fitInside, false) == (100, 75)
    check fitDimensions(100, 75, 800, 600, fitInside, true) == (800, 600)
    check fitDimensions(4000, 3000, 400, 0, fitInside, false) == (400, 300)
    check fitDimensions(4000, 3000, 0, 0, fitCover, false) == (4000, 3000)

  test "a side that the box leaves open is not enlarged without end":
    check fitDimensions(100, 2000, 16384, 0, fitInside, true) == (819, 16384)
    check fitDimensions(1, 4000, 16384, 0, fitInside, true) == (4, 16384)
    check fitDimensions(4000, 1, 0, 2000, fitInside, true) == (16384, 4)
    check fitDimensions(100, 200, 400, 0, fitInside, true) == (400, 800)
    # Not enlarging leaves a long source as it is.
    check fitDimensions(20000, 100, 0, 200, fitInside, false) == (20000, 100)
    check fitDimensions(20000, 100, 0, 200, fitInside, true) == (20000, 100)

  test "cover keeps the shape of the box for a small picture":
    check fitDimensions(100, 50, 200, 200, fitCover, false) == (50, 50)
    check fitDimensions(300, 100, 160, 160, fitCover, false) == (100, 100)
    check fitDimensions(100, 75, 800, 600, fitCover, false) == (100, 75)
    check fitDimensions(100, 50, 200, 200, fitCover, true) == (200, 200)
    let small = resizeToFit(idImage(30, 20), 100, 100, fitCover)
    check (small.width, small.height) == (20, 20)
    check small.data[0] == 5 # the middle: columns 5 to 24

  test "a resize that would need many times the decoded picture is refused":
    let limit = decodePixelLimit
    decodePixelLimit = 1000
    try:
      expect ValueError: discard resize(idImage(10, 100), 30, 100)
      check resize(idImage(10, 100), 20, 50).width == 20
    finally:
      decodePixelLimit = limit

  test "cover crops to the exact box":
    let out1 = resizeToFit(idImage(60, 20), 10, 10, fitCover)
    check out1.width == 10
    check out1.height == 10

suite "compositing":
  proc px(img: RawImage; x, y: int): (int, int, int, int) =
    let o = img.rowOffset(y) + x * 4
    (img.data[o].int, img.data[o + 1].int, img.data[o + 2].int, img.data[o + 3].int)

  test "an opaque overlay replaces pixels and opacity blends":
    let base = solid(10, 10, 0, 0, 255, 255)
    let over = solid(4, 4, 255, 0, 0, 255)
    let full = compositeOver(base, over, 6, 6, 1.0)
    check full.px(8, 8) == (255, 0, 0, 255)
    check full.px(2, 2) == (0, 0, 255, 255)
    let half = compositeOver(base, over, 6, 6, 0.5)
    let (r, _, b, a) = half.px(8, 8)
    check abs(r - 128) <= 1
    check abs(b - 127) <= 1
    check a == 255

  test "overlays are clipped at the edges":
    let base = solid(10, 10, 0, 0, 255, 255)
    let over = solid(4, 4, 255, 0, 0, 255)
    let out1 = compositeOver(base, over, 8, -2, 1.0)
    check out1.px(9, 0) == (255, 0, 0, 255)
    check out1.px(9, 2) == (0, 0, 255, 255)
    discard compositeOver(base, over, 50, 50, 1.0)

  test "transparent overlay pixels leave the base alone":
    let base = solid(4, 4, 10, 20, 30, 255)
    let over = solid(4, 4, 255, 255, 255, 0)
    check compositeOver(base, over, 0, 0, 1.0).data == base.data

  test "anchors place the overlay with a margin":
    check anchorOffset(anchorBottomRight, 100, 80, 20, 10, 5) == (75, 65)
    check anchorOffset(anchorCenter, 100, 80, 20, 10, 5) == (40, 35)
    check anchorOffset(anchorTopLeft, 100, 80, 20, 10, 5) == (5, 5)
    check parseAnchor("Bottom_Right") == anchorBottomRight
    expect ValueError:
      discard parseAnchor("middle-ish")

suite "job ids":
  test "ids are 26 lowercase base32 characters and sort by time":
    let a = newJobId()
    sleep(3)
    let b = newJobId()
    check a.len == 26
    check isJobId(a)
    check isJobId(b)
    check a < b
    check not isJobId("ILOU" & a[4 .. ^1])
