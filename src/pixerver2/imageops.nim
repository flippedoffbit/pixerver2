## Pixel operations on `RawImage`: EXIF orientation, crop, rotate/flip, and resampling resize with fit modes.
##
## Geometry operations (orientation, crop, rotate) copy whole pixels and work
## for every `PixelFormat`. Resampling supports `rgba8` and `rgba16` and
## filters in premultiplied alpha so transparent edges do not darken.

import std/[math, strutils]

import pixerver2/rawimage
import pixerver2/imagecodecs/common

type
  ResizeFilter* = enum
    filterNearest
    filterLinear
    filterLanczos3

  FitMode* = enum
    fitInside  ## Scale to fit inside the box, keeping the aspect ratio.
    fitCover   ## Scale to cover the box, then center-crop to it.
    fitFill    ## Stretch to exactly the box.

proc parseFitMode*(value: string): FitMode =
  case value.strip().normalize()
  of "inside", "contain": fitInside
  of "cover": fitCover
  of "fill", "stretch": fitFill
  else: raise newException(ValueError, "fit must be inside, cover or fill")

proc parseResizeFilter*(value: string): ResizeFilter =
  case value.strip().normalize()
  of "nearest": filterNearest
  of "linear", "bilinear", "triangle": filterLinear
  of "lanczos", "lanczos3": filterLanczos3
  else: raise newException(ValueError, "filter must be nearest, linear or lanczos3")

# ---------------------------------------------------------------------------
# Geometry

proc copyMeta(dst: var RawImage; src: RawImage) =
  dst.iccProfile = src.iccProfile
  dst.transfer = src.transfer
  dst.primaries = src.primaries
  dst.alphaMode = src.alphaMode
  dst.orientation = src.orientation

template remapInto(src: RawImage; dstW, dstH: int; sxExpr, syExpr: untyped): RawImage =
  var dst = initRawImage(dstW, dstH, src.format)
  copyMeta(dst, src)
  let bpp = bytesPerPixel(src.format)
  for y {.inject.} in 0 ..< dstH:
    let drow = dst.rowOffset(y)
    for x {.inject.} in 0 ..< dstW:
      let sx = sxExpr
      let sy = syExpr
      copyMem(addr dst.data[drow + x * bpp],
              unsafeAddr src.data[src.rowOffset(sy) + sx * bpp], bpp)
  dst

proc reorient*(image: RawImage; orientation: ImageOrientation): RawImage =
  ## Applies the pixel transform that the EXIF `orientation` value describes.
  ## Metadata, including `image.orientation`, is copied unchanged.
  let w = image.width
  let h = image.height
  case orientation
  of orientIdentity: image
  of orientFlipHorizontal: remapInto(image, w, h, w - 1 - x, y)
  of orientRotate180: remapInto(image, w, h, w - 1 - x, h - 1 - y)
  of orientFlipVertical: remapInto(image, w, h, x, h - 1 - y)
  of orientTranspose: remapInto(image, h, w, y, x)
  of orientRotate90Cw: remapInto(image, h, w, y, h - 1 - x)
  of orientAntiTranspose: remapInto(image, h, w, w - 1 - y, h - 1 - x)
  of orientRotate90Ccw: remapInto(image, h, w, w - 1 - y, x)

proc applyOrientation*(image: RawImage): RawImage =
  ## Bakes `image.orientation` into the pixels so the result displays
  ## upright, and resets the orientation to `orientIdentity`.
  result = reorient(image, image.orientation)
  result.orientation = orientIdentity

proc rotate*(image: RawImage; degrees: int): RawImage =
  ## Rotates clockwise by a multiple of 90 degrees (negative is counter-clockwise).
  let normalized = ((degrees mod 360) + 360) mod 360
  case normalized
  of 0: image
  of 90: reorient(image, orientRotate90Cw)
  of 180: reorient(image, orientRotate180)
  of 270: reorient(image, orientRotate90Ccw)
  else: raise newException(ValueError, "rotation must be a multiple of 90 degrees")

proc flipHorizontal*(image: RawImage): RawImage =
  reorient(image, orientFlipHorizontal)

proc flipVertical*(image: RawImage): RawImage =
  reorient(image, orientFlipVertical)

proc crop*(image: RawImage; x, y, width, height: int): RawImage =
  ## Crops to the rectangle, clipped to the image bounds.
  # The numbers come from a tenant's settings: bounded first, so that the sums
  # below cannot overflow.
  const Far = 1 shl 40
  let (x, y) = (clamp(x, -Far, Far), clamp(y, -Far, Far))
  let (width, height) = (clamp(width, -Far, Far), clamp(height, -Far, Far))
  let x0 = clamp(x, 0, image.width)
  let y0 = clamp(y, 0, image.height)
  let x1 = clamp(x + width, 0, image.width)
  let y1 = clamp(y + height, 0, image.height)
  if x1 <= x0 or y1 <= y0:
    raise newException(ValueError, "crop rectangle does not overlap the image")
  result = initRawImage(x1 - x0, y1 - y0, image.format)
  copyMeta(result, image)
  let bpp = bytesPerPixel(image.format)
  let rowBytes = (x1 - x0) * bpp
  for row in 0 ..< result.height:
    copyMem(addr result.data[result.rowOffset(row)],
            unsafeAddr image.data[image.rowOffset(y0 + row) + x0 * bpp], rowBytes)

proc cropToAspect*(image: RawImage; aspectWidth, aspectHeight: float): RawImage =
  ## Center-crops the largest rectangle with the given aspect ratio.
  let target = aspectWidth / aspectHeight
  # Written so that "not a number" and infinity are refused too.
  if not (aspectWidth > 0 and aspectHeight > 0 and target > 0 and target < Inf):
    raise newException(ValueError, "aspect ratio must be positive")
  let current = image.width / image.height
  if current > target:
    let w = max(1, int(round(image.height.float * target)))
    crop(image, (image.width - w) div 2, 0, w, image.height)
  else:
    let h = max(1, int(round(image.width.float / target)))
    crop(image, 0, (image.height - h) div 2, image.width, h)

# ---------------------------------------------------------------------------
# Resampling

type Contribution = object
  start: int
  weights: seq[float32]

proc filterSupport(filter: ResizeFilter): float =
  case filter
  of filterNearest: 0.5
  of filterLinear: 1.0
  of filterLanczos3: 3.0

proc filterWeight(filter: ResizeFilter; x: float): float =
  case filter
  of filterNearest:
    (if x >= -0.5 and x < 0.5: 1.0 else: 0.0)
  of filterLinear:
    max(0.0, 1.0 - abs(x))
  of filterLanczos3:
    let ax = abs(x)
    if ax < 1e-8: 1.0
    elif ax >= 3.0: 0.0
    else:
      let px = PI * x
      3.0 * sin(px) * sin(px / 3.0) / (px * px)

proc contributions(srcLen, dstLen: int; filter: ResizeFilter): seq[Contribution] =
  let scale = srcLen / dstLen
  let filterScale = max(1.0, scale) # widen the kernel when downscaling
  let support = filterSupport(filter) * filterScale
  result = newSeq[Contribution](dstLen)
  for i in 0 ..< dstLen:
    let center = (i.float + 0.5) * scale
    let lo = max(0, int(floor(center - support)))
    let hi = min(srcLen, int(ceil(center + support)))
    var weights = newSeq[float32](max(0, hi - lo))
    var total = 0.0
    for j in lo ..< hi:
      let w = filterWeight(filter, (j.float + 0.5 - center) / filterScale)
      weights[j - lo] = w.float32
      total += w
    if total.abs < 1e-12:
      result[i] = Contribution(start: clamp(int(center), 0, srcLen - 1), weights: @[1'f32])
    else:
      for w in weights.mitems:
        w = float32(w / total)
      result[i] = Contribution(start: lo, weights: weights)

proc resize*(image: RawImage; width, height: int;
             filter = filterLanczos3): RawImage =
  ## Resamples to exactly `width` x `height`.
  validateRawImage(image)
  if width <= 0 or height <= 0:
    raise newException(ValueError, "target dimensions must be positive")
  if width == image.width and height == image.height:
    return image
  if filter == filterNearest:
    return resizeNearest(image, width, height)
  if image.format == rgbaF16:
    raise newException(ValueError, "resampling rgbaF16 images is not supported")

  let sixteen = image.format == rgba16
  let maxValue = if sixteen: 65535'f32 else: 255'f32
  let premultiply = image.alphaMode == alphaStraight
  let srcW = image.width
  let srcH = image.height
  let hc = contributions(srcW, width, filter)
  let vc = contributions(srcH, height, filter)

  # Horizontal pass into a float buffer of width x srcH (premultiplied). A tall
  # source that is made much wider would need many times what decoding did.
  if width > (decodePixelLimit * 2) div srcH:
    raise newException(ValueError, "resizing " & $srcW & "x" & $srcH & " to " & $width & "x" &
      $height & " needs more memory than twice the largest image allowed (" &
      $(decodePixelLimit div 1_000_000) & " megapixels" & limitNote() & ")")
  var tmp = newSeq[float32](width * srcH * 4)
  var rowBuf = newSeq[float32](srcW * 4)
  for y in 0 ..< srcH:
    let row = image.rowOffset(y)
    for x in 0 ..< srcW:
      var px: array[4, float32]
      if sixteen:
        let p = cast[ptr array[4, uint16]](unsafeAddr image.data[row + x * 8])
        for c in 0 .. 3: px[c] = p[c].float32 / maxValue
      else:
        for c in 0 .. 3: px[c] = image.data[row + x * 4 + c].float32 / maxValue
      if premultiply:
        for c in 0 .. 2: px[c] *= px[3]
      for c in 0 .. 3: rowBuf[x * 4 + c] = px[c]
    let base = y * width * 4
    for x in 0 ..< width:
      var acc: array[4, float32]
      let start = hc[x].start
      for k in 0 ..< hc[x].weights.len:
        let w = hc[x].weights[k]
        let s = (start + k) * 4
        for c in 0 .. 3: acc[c] += rowBuf[s + c] * w
      for c in 0 .. 3: tmp[base + x * 4 + c] = acc[c]

  # Vertical pass, unpremultiply, quantize.
  result = initRawImage(width, height, image.format)
  copyMeta(result, image)
  for y in 0 ..< height:
    let drow = result.rowOffset(y)
    let start = vc[y].start
    for x in 0 ..< width:
      var acc: array[4, float32]
      for k in 0 ..< vc[y].weights.len:
        let w = vc[y].weights[k]
        let s = ((start + k) * width + x) * 4
        for c in 0 .. 3: acc[c] += tmp[s + c] * w
      let a = clamp(acc[3], 0'f32, 1'f32)
      var px: array[4, float32]
      if premultiply:
        if a > 0:
          for c in 0 .. 2: px[c] = clamp(acc[c] / a, 0'f32, 1'f32)
      else:
        for c in 0 .. 2: px[c] = clamp(acc[c], 0'f32, 1'f32)
      px[3] = a
      if sixteen:
        let p = cast[ptr array[4, uint16]](addr result.data[drow + x * 8])
        for c in 0 .. 3: p[c] = uint16(px[c] * 65535'f32 + 0.5'f32)
      else:
        for c in 0 .. 3: result.data[drow + x * 4 + c] = uint8(px[c] * 255'f32 + 0.5'f32)

const MaxEnlargedSide* = 16384
  ## Longest side that enlarging produces; the largest box a request may name.

proc fitDimensions*(srcW, srcH, boxW, boxH: int; fit: FitMode;
                    enlarge: bool): tuple[width, height: int] =
  ## Output size `resizeToFit` produces, without touching pixels.
  if boxW <= 0 and boxH <= 0:
    return (srcW, srcH)
  let sw = srcW.float
  let sh = srcH.float
  if boxW <= 0 or boxH <= 0 or fit == fitInside:
    var scale =
      if boxW <= 0: boxH.float / sh
      elif boxH <= 0: boxW.float / sw
      else: min(boxW.float / sw, boxH.float / sh)
    if not enlarge: scale = min(scale, 1.0)
    if scale > 1:
      # A side that the box leaves open follows the shape of the picture, which
      # the uploader chooses: a thin one must not become a huge output.
      scale = max(1.0, min(scale, min(MaxEnlargedSide.float / sw, MaxEnlargedSide.float / sh)))
    return (max(1, int(round(sw * scale))), max(1, int(round(sh * scale))))
  case fit
  of fitFill:
    if enlarge: (boxW, boxH) else: (min(boxW, srcW), min(boxH, srcH))
  of fitCover:
    var scale = max(boxW.float / sw, boxH.float / sh)
    if not enlarge and scale > 1:
      # Too small to fill the box: the largest piece with the box's shape, so
      # that a row of thumbnails stays a row of squares.
      let part = min(sw / boxW.float, sh / boxH.float)
      return (clamp(int(round(boxW.float * part)), 1, srcW), clamp(int(round(boxH.float * part)), 1, srcH))
    (min(boxW, max(1, int(round(sw * scale)))), min(boxH, max(1, int(round(sh * scale)))))
  of fitInside:
    (srcW, srcH) # handled above

proc resizeToFit*(image: RawImage; boxWidth, boxHeight: int; fit = fitInside;
                  filter = filterLanczos3; enlarge = false): RawImage =
  ## Resizes into a box. A zero box dimension means "derive from the other
  ## one"; both zero keeps the original size. Without `enlarge`, images are
  ## never scaled up.
  if boxWidth < 0 or boxHeight < 0:
    raise newException(ValueError, "box dimensions cannot be negative")
  let (outW, outH) = fitDimensions(image.width, image.height, boxWidth, boxHeight,
                                   fit, enlarge)
  if fit == fitCover and boxWidth > 0 and boxHeight > 0:
    # Crop the source to the output aspect ratio first, centered, so the
    # resampler only touches pixels that end up in the result.
    let scale = max(outW / image.width, outH / image.height)
    let cropW = clamp(int(round(outW.float / scale)), 1, image.width)
    let cropH = clamp(int(round(outH.float / scale)), 1, image.height)
    let cropped = crop(image, (image.width - cropW) div 2,
                       (image.height - cropH) div 2, cropW, cropH)
    return resize(cropped, outW, outH, filter)
  resize(image, outW, outH, filter)

# ---------------------------------------------------------------------------
# Compositing

type Anchor* = enum
  anchorTopLeft, anchorTop, anchorTopRight, anchorLeft, anchorCenter,
  anchorRight, anchorBottomLeft, anchorBottom, anchorBottomRight

proc parseAnchor*(value: string): Anchor =
  case value.strip().toLowerAscii().replace("_", "-")
  of "top-left", "northwest": anchorTopLeft
  of "top", "north": anchorTop
  of "top-right", "northeast": anchorTopRight
  of "left", "west": anchorLeft
  of "center", "centre": anchorCenter
  of "right", "east": anchorRight
  of "bottom-left", "southwest": anchorBottomLeft
  of "bottom", "south": anchorBottom
  of "bottom-right", "southeast": anchorBottomRight
  else: raise newException(ValueError, "position must be one of top-left, top, top-right, " &
    "left, center, right, bottom-left, bottom, bottom-right")

proc anchorOffset*(anchor: Anchor; baseW, baseH, overW, overH, margin: int): (int, int) =
  let left = margin
  let right = baseW - overW - margin
  let top = margin
  let bottom = baseH - overH - margin
  let cx = (baseW - overW) div 2
  let cy = (baseH - overH) div 2
  case anchor
  of anchorTopLeft: (left, top)
  of anchorTop: (cx, top)
  of anchorTopRight: (right, top)
  of anchorLeft: (left, cy)
  of anchorCenter: (cx, cy)
  of anchorRight: (right, cy)
  of anchorBottomLeft: (left, bottom)
  of anchorBottom: (cx, bottom)
  of anchorBottomRight: (right, bottom)

proc readPixel(img: RawImage; x, y: int): array[4, float32] {.inline.} =
  case img.format
  of rgba8:
    let o = img.rowOffset(y) + x * 4
    for c in 0 .. 3: result[c] = img.data[o + c].float32 / 255'f32
  of rgba16:
    let p = cast[ptr array[4, uint16]](unsafeAddr img.data[img.rowOffset(y) + x * 8])
    for c in 0 .. 3: result[c] = p[c].float32 / 65535'f32
  of rgbaF16:
    raise newException(ValueError, "compositing rgbaF16 images is not supported")
  if img.alphaMode == alphaNone:
    result[3] = 1'f32

proc writePixel(img: var RawImage; x, y: int; px: array[4, float32]) {.inline.} =
  case img.format
  of rgba8:
    let o = img.rowOffset(y) + x * 4
    for c in 0 .. 3: img.data[o + c] = uint8(clamp(px[c], 0'f32, 1'f32) * 255'f32 + 0.5'f32)
  of rgba16:
    let p = cast[ptr array[4, uint16]](addr img.data[img.rowOffset(y) + x * 8])
    for c in 0 .. 3: p[c] = uint16(clamp(px[c], 0'f32, 1'f32) * 65535'f32 + 0.5'f32)
  of rgbaF16:
    raise newException(ValueError, "compositing rgbaF16 images is not supported")

proc compositeOver*(base: RawImage; overlay: RawImage; x, y: int;
                    opacity = 1.0): RawImage =
  ## Draws `overlay` over `base` with its top-left corner at (x, y), using
  ## straight alpha and an extra `opacity` factor. Parts outside the base are
  ## clipped. Premultiplied inputs are not supported.
  if base.alphaMode == alphaPremultiplied or overlay.alphaMode == alphaPremultiplied:
    raise newException(ValueError, "compositing expects straight alpha")
  result = base
  let op = clamp(opacity, 0.0, 1.0).float32
  let x0 = max(0, x)
  let y0 = max(0, y)
  let x1 = min(base.width, x + overlay.width)
  let y1 = min(base.height, y + overlay.height)
  for by in y0 ..< y1:
    for bx in x0 ..< x1:
      let o = readPixel(overlay, bx - x, by - y)
      let oa = o[3] * op
      if oa <= 0'f32:
        continue
      let b = readPixel(base, bx, by)
      let outA = oa + b[3] * (1'f32 - oa)
      var px: array[4, float32]
      if outA > 0'f32:
        for c in 0 .. 2:
          px[c] = (o[c] * oa + b[c] * b[3] * (1'f32 - oa)) / outA
      px[3] = outA
      writePixel(result, bx, by, px)
