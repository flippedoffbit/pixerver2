## Synchronous job execution: decode once, orient, crop/rotate, resize,
## watermark, encode and store every requested output. Runs on worker threads; it only touches
## its `JobPlan` and the input bytes.

import std/[base64, json, math, monotimes, options, strutils, tables, times]

import pixerver2/rawimage
import pixerver2/imagecodecs
import pixerver2/imageops
import pixerver2/netpolicy
import pixerver2/spec
import pixerver2/storage

type
  JobOutcome* = enum
    outcomeSucceeded = "succeeded"
    outcomePartial = "partial"
    outcomeFailed = "failed"

  DestinationReport* = object
    backend*: string
    key*: string
    ok*: bool
    location*: string
    error*: string
    temporary*: bool ## the write failed in a way that a later try may not

  OutputReport* = object
    job*: string
    codec*: string
    resolution*: string
    mime*: string
    width*, height*, bytes*: int
    error*: string
    destinations*: seq[DestinationReport]

  SourceReport* = object
    codec*: string
    mime*: string
    width*, height*, bytes*: int
    orientation*: int

  JobReport* = object
    outcome*: JobOutcome
    error*: string
    source*: SourceReport
    original*: seq[DestinationReport]
    outputs*: seq[OutputReport]
    succeeded*, failed*: int
    processingMs*: int

proc parseSettings(text, what: string): JsonNode =
  try:
    result = parseJson(text)
  except JsonParsingError, ValueError:
    raise newException(ValueError, what & " is not valid JSON")
  if result.kind != JObject:
    raise newException(ValueError, what & " must be a JSON object")

type
  Watermark = object
    image: RawImage
    anchor: Anchor
    opacity, width, margin: float

proc loadWatermark(s: JsonNode): Watermark =
  ## Settings: `image` (base64 of any supported format, required),
  ## `position` (default bottom-right), `opacity` 0..1 (default 0.5),
  ## `width` as a fraction of the output width (default 0.2), `margin` as a
  ## fraction of its shorter side (default 0.02).
  if not s.hasKey("image") or s["image"].kind != JString:
    raise newException(ValueError, "watermark needs a base64 \"image\"")
  var raw: string
  try:
    raw = base64.decode(s["image"].getStr().strip())
  except ValueError:
    raise newException(ValueError, "watermark image is not valid base64")
  let codec = sniffCodec(raw.toOpenArrayByte(0, raw.high))
  if codec.isNone:
    raise newException(ValueError, "watermark image format is not recognized")
  result.image = applyOrientation(decode(codec.get, raw.toOpenArrayByte(0, raw.high)))

  proc num(key: string; default: float): float =
    if not s.hasKey(key): return default
    if s[key].kind notin {JInt, JFloat}:
      raise newException(ValueError, "watermark " & key & " must be a number")
    s[key].getFloat()

  result.width = num("width", 0.2)
  if not (result.width > 0 and result.width <= 1):
    raise newException(ValueError, "watermark width must be in (0, 1]")
  result.margin = num("margin", 0.02)
  if not (result.margin >= 0 and result.margin <= 1):
    raise newException(ValueError, "watermark margin must be in [0, 1]")
  result.opacity = num("opacity", 0.5)
  result.anchor = parseAnchor(
    if s.hasKey("position"): s["position"].getStr() else: "bottom-right")

proc draw(image: RawImage; w: Watermark): RawImage =
  let targetW = max(1, int(round(image.width.float * w.width)))
  let targetH = clamp(int(round(w.image.height.float * targetW.float / w.image.width.float)),
                      1, MaxOutputDimension)
  let mark = resize(w.image, targetW, targetH)
  let margin = int(round(min(image.width, image.height).float * w.margin))
  let (x, y) = anchorOffset(w.anchor, image.width, image.height, mark.width, mark.height, margin)
  compositeOver(image, mark, x, y, w.opacity)

proc applyGeometry(image: RawImage; transforms: seq[TransformPlan];
                   marks: var seq[Watermark]): RawImage =
  ## Applies crops and rotations and collects the watermarks, which are drawn
  ## on each finished output instead: a mark drawn before a `cover` resize
  ## would be cropped away with the edges.
  result = image
  for t in transforms:
    let s = parseSettings(t.settings, "transformer '" & t.name & "' settings")
    case t.kind
    of "crop":
      if s.hasKey("aspectRatio"):
        let ratio = s["aspectRatio"]
        if ratio.kind == JString and ':' in ratio.getStr():
          let parts = ratio.getStr().split(':')
          try:
            result = cropToAspect(result, parseFloat(parts[0].strip()),
                                  parseFloat(parts[1].strip()))
          except ValueError:
            raise newException(ValueError, "crop aspectRatio must look like \"16:9\"")
        elif ratio.kind in {JInt, JFloat}:
          result = cropToAspect(result, ratio.getFloat(), 1.0)
        else:
          raise newException(ValueError, "crop aspectRatio must look like \"16:9\"")
      else:
        for k in ["x", "y", "width", "height"]:
          if not s.hasKey(k) or s[k].kind != JInt:
            raise newException(ValueError,
              "crop needs integer x, y, width and height, or an aspectRatio")
        result = crop(result, s["x"].getInt(), s["y"].getInt(),
                      s["width"].getInt(), s["height"].getInt())
    of "rotate":
      if s.hasKey("degrees"):
        if s["degrees"].kind != JInt:
          raise newException(ValueError, "rotate degrees must be an integer")
        result = rotate(result, s["degrees"].getInt())
      if s.hasKey("flip"):
        case s["flip"].getStr().normalize()
        of "horizontal": result = flipHorizontal(result)
        of "vertical": result = flipVertical(result)
        of "none", "": discard
        else: raise newException(ValueError, "rotate flip must be horizontal or vertical")
    of "watermark":
      marks.add loadWatermark(s)
    else:
      raise newException(ValueError, "unknown transformer '" & t.kind & "'")

proc codecSettings(text: string): JsonNode =
  ## Codec settings with resize keys removed: sizing is driven by the
  ## resolution entries, not by per-codec settings.
  result = parseSettings(text, "settings")
  for k in ["width", "height", "maxWidth", "maxHeight", "resize"]:
    if result.hasKey(k):
      result.delete(k)

const NotTried* = "not tried, an earlier write failed"

proc canRetry*(report: JobReport): bool =
  ## Whether a write failed that may work later. Images that cannot be decoded
  ## or encoded, and refused destinations, stay that way.
  for d in report.original:
    if d.temporary: return true
  for o in report.outputs:
    for d in o.destinations:
      if d.temporary: return true

proc writeTo(plan: JobPlan; backend, key: string; data: openArray[uint8];
             contentType: string; done: seq[DestinationReport];
             down: var Table[string, string]; skipDown: bool): DestinationReport =
  for d in done: # by an earlier attempt
    if d.ok and d.backend == backend and d.key == key:
      return d
  result = DestinationReport(backend: backend, key: key)
  if skipDown and backend in down:
    result.error = NotTried & ": " & down[backend]
    result.temporary = true
    return
  try:
    result.location = store(plan, backend, key, data, contentType).location
    result.ok = true
  except CatchableError as e:
    result.error = e.msg
    result.temporary = not (e of NetPolicyError) or e of ResolveError
    if result.temporary:
      down[backend] = e.msg

type
  PreparedOutput* = object
    ## An output's shared work, done once for all of its resolutions.
    base: RawImage
    marks: seq[Watermark]
    settings: JsonNode

proc decodeSource*(data: openArray[uint8]; hint = ""): tuple[image: RawImage, codec: ImageCodec,
                                                             source: SourceReport] =
  ## Decodes an input image and turns it upright. The format comes from the
  ## file's content; `hint` (MIME type or extension) is only a fallback.
  var codec = sniffCodec(data)
  if codec.isNone and hint.len > 0:
    try:
      codec = some(codecForDecode(hint))
    except ValueError:
      discard
  if codec.isNone:
    raise newException(ValueError, "unrecognized image format")
  result.codec = codec.get
  var image: RawImage
  try:
    image = decode(codec.get, data)
  except CatchableError as e:
    raise newException(ValueError, "could not decode " & codecName(codec.get) & " input: " & e.msg)
  result.source = SourceReport(codec: codecName(codec.get),
                               mime: codecMime(codec.get),
                               width: image.width, height: image.height,
                               bytes: data.len, orientation: ord(image.orientation))
  result.image = applyOrientation(image)

proc prepareOutput*(image: RawImage; output: OutputPlan): PreparedOutput =
  result.base = applyGeometry(image, output.transforms, result.marks)
  result.settings = codecSettings(output.settings)

proc render*(prepared: PreparedOutput; codec: ImageCodec;
             res: ResolutionPlan): tuple[data: seq[uint8], width, height: int] =
  ## Resizes, watermarks and encodes one resolution.
  var sized = resizeToFit(prepared.base, res.width, res.height, res.fit, res.filter,
                          res.enlarge)
  for mark in prepared.marks:
    sized = draw(sized, mark)
  (encode(codec, sized, prepared.settings),
   sized.width, sized.height)

proc finish(report: var JobReport; started: MonoTime) =
  report.succeeded = 0
  report.failed = 0
  for d in report.original:
    if not d.ok: inc report.failed
    elif d.backend != PrivateFolder: inc report.succeeded # a safety copy delivers nothing
  for o in report.outputs:
    for d in o.destinations:
      if d.ok: inc report.succeeded else: inc report.failed
  report.outcome =
    if report.error.len > 0 or report.succeeded == 0: outcomeFailed
    elif report.failed == 0: outcomeSucceeded
    else: outcomePartial
  report.processingMs = int((getMonoTime() - started).inMilliseconds)

proc processJob*(plan: JobPlan; data: openArray[uint8];
                 previous = JobReport(); uploadPath = "";
                 skipDown = false): JobReport =
  ## Runs every output in `plan`. Failures are recorded per destination; only
  ## a source that cannot be decoded fails the whole job. With the report of a
  ## `previous` attempt, only the writes that may work now are repeated.
  ## `uploadPath` is the file `data` came from, if any. With `skipDown`, a
  ## backend that failed gets no more writes in this attempt, so that it does
  ## not hold up the others; meant for when another attempt follows.
  let started = getMonoTime()
  var down: Table[string, string] # backend -> error
  var image: RawImage
  var codec: ImageCodec
  try:
    (image, codec, result.source) = decodeSource(data, plan.sourceHint)
  except CatchableError as e:
    result.error = e.msg
    finish(result, started)
    return

  if plan.keepOriginal:
    let key = plan.keyPrefix & "/original." & extensionFor(codec)
    if plan.originalBackends.len == 0:
      var kept = DestinationReport(backend: PrivateFolder, key: key)
      for d in previous.original:
        if d.ok: kept = d
      if not kept.ok:
        try:
          kept.location = keepOriginal(plan, data, uploadPath, extensionFor(codec)).location
          kept.ok = true
        except StorageError as e:
          kept.error = e.msg
          kept.temporary = true
      result.original.add kept
    for backend in plan.originalBackends:
      result.original.add writeTo(plan, backend, key, data,
                                  result.source.mime, previous.original, down, skipDown)

  proc earlier(output, resolution: string): OutputReport =
    for o in previous.outputs:
      if o.job == output and o.resolution == resolution: return o

  proc settled(o: OutputReport): bool =
    for d in o.destinations:
      if d.temporary: return false
    o.destinations.len > 0

  for output in plan.outputs:
    var open = false
    for res in output.resolutions:
      if not settled(earlier(output.name, res.name)): open = true
    if not open:
      for res in output.resolutions: result.outputs.add earlier(output.name, res.name)
      continue
    var prepared: PreparedOutput
    var jobError = ""
    try:
      prepared = prepareOutput(image, output)
    except CatchableError as e:
      jobError = e.msg

    for res in output.resolutions:
      let before = earlier(output.name, res.name)
      if settled(before):
        result.outputs.add before
        continue
      let key = plan.keyPrefix & "/" & output.name & "/" & res.name & "." &
                extensionFor(output.codec)
      var rep = OutputReport(job: output.name, codec: codecName(output.codec),
                             resolution: res.name,
                             mime: codecMime(output.codec),
                             error: jobError)
      if rep.error.len == 0:
        try:
          let (encoded, width, height) = render(prepared, output.codec, res)
          rep.width = width
          rep.height = height
          rep.bytes = encoded.len
          for backend in output.destinations:
            rep.destinations.add writeTo(plan, backend, key, encoded, rep.mime,
                                             before.destinations, down, skipDown)
        except CatchableError as e:
          rep.error = e.msg
      if rep.error.len > 0:
        for backend in output.destinations:
          rep.destinations.add DestinationReport(backend: backend, key: key,
                                                 error: rep.error)
      result.outputs.add rep

  finish(result, started)
