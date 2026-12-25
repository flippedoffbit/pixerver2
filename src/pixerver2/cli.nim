## Command line conversion: `pixerver2 convert INPUT OUTPUT...`.
##
## Runs the same decode, transform and encode steps as the service, without
## a server, tenants or a data directory.

import std/[base64, json, os, sequtils, strutils]

import pixerver2/ids
import pixerver2/imagecodecs
import pixerver2/imageops
import pixerver2/pipeline
import pixerver2/spec

const ConvertUsage* = """
usage: pixerver2 convert INPUT OUTPUT... [options]

Converts INPUT to every OUTPUT. The output format comes from the file
extension; 'pixerver2 formats' lists what this build reads and writes. Use
"-" for standard input or output (writing to "-" needs --format).

  --width N, --height N     size limit; the aspect ratio is kept
  --fit inside|cover|fill   how to use both limits (default inside)
  --filter lanczos3|linear|nearest
  --enlarge                 allow scaling up
  --crop W:H                center-crop to an aspect ratio, or
  --crop X,Y,W,H            crop to a rectangle in pixels
  --rotate 90|180|270       clockwise, after any crop
  --flip horizontal|vertical
  --watermark FILE          image to draw on every output
  --watermark-position P    e.g. bottom-right (default), center, top-left
  --watermark-width F       fraction of the output width (default 0.2)
  --watermark-margin F      fraction of the shorter side (default 0.02)
  --watermark-opacity F     0 to 1 (default 0.5)
  --quality N               0 to 100
  --strip                   leave out the color profile
  --format F                output format, overriding the extension
  --set KEY=VALUE           any other output setting, e.g. --set lossless=true
  --quiet                   do not list the written files
"""

type
  UsageError = object of CatchableError

  ConvertOptions = object
    input: string
    outputs: seq[string]
    format: string
    resolution: ResolutionPlan
    transforms: seq[TransformPlan]
    settings: JsonNode
    quiet: bool

proc usage(msg: string) {.noreturn.} =
  raise newException(UsageError, msg)

proc number(name, value: string; low, high: int): int =
  try:
    result = parseInt(value)
  except ValueError:
    usage(name & " must be a whole number")
  if result < low or result > high:
    usage(name & " must be between " & $low & " and " & $high)

proc fraction(name, value: string): float =
  try:
    result = parseFloat(value)
  except ValueError:
    usage(name & " must be a number")
  if not (result >= 0 and result <= 1):
    usage(name & " must be between 0 and 1")

proc cropSettings(value: string): JsonNode =
  if ':' in value:
    return %*{"aspectRatio": value}
  let parts = value.split(',')
  if parts.len != 4:
    usage("--crop must look like 16:9 or X,Y,WIDTH,HEIGHT")
  result = newJObject()
  for i, key in ["x", "y", "width", "height"]:
    result[key] = %number("--crop", parts[i].strip(), 0, high(int32).int)

proc readInput(path: string): string =
  if path == "-": stdin.readAll() else: readFile(path)

proc parseArgs(args: seq[string]): ConvertOptions =
  result.settings = newJObject()
  result.resolution = ResolutionPlan(name: "output", fit: fitInside, filter: filterLanczos3)
  var crop, rotate, watermark: JsonNode
  var watermarkFile = ""
  watermark = newJObject()
  var files: seq[string]
  var i = 0
  var optionsEnded = false
  while i < args.len:
    let arg = args[i]
    inc i
    if optionsEnded or arg == "-" or not arg.startsWith("-"):
      files.add arg
      continue
    if arg == "--":
      optionsEnded = true
      continue
    let eq = arg.find('=')
    let name = if eq > 0: arg[0 ..< eq] else: arg
    if name in ["--enlarge", "--strip", "--quiet"]:
      if eq > 0:
        usage(name & " does not take a value")
      case name
      of "--enlarge": result.resolution.enlarge = true
      of "--strip": result.settings["strip"] = %true
      else: result.quiet = true
      continue
    if name notin ["--width", "--height", "--fit", "--filter", "--crop", "--rotate", "--flip",
                   "--watermark", "--watermark-position", "--watermark-width",
                   "--watermark-margin", "--watermark-opacity", "--quality", "--format",
                   "--set"]:
      usage("unknown option " & name)
    var value: string
    if eq > 0:
      value = arg[eq + 1 .. ^1]
    elif i < args.len:
      value = args[i]
      inc i
    else:
      usage(name & " needs a value")
    try:
      case name
      of "--width": result.resolution.width = number(name, value, 1, MaxOutputDimension)
      of "--height": result.resolution.height = number(name, value, 1, MaxOutputDimension)
      of "--fit": result.resolution.fit = parseFitMode(value)
      of "--filter": result.resolution.filter = parseResizeFilter(value)
      of "--crop": crop = cropSettings(value)
      of "--rotate":
        if rotate == nil: rotate = newJObject()
        rotate["degrees"] = %number(name, value, -360, 360)
      of "--flip":
        if value notin ["horizontal", "vertical"]:
          usage("--flip must be horizontal or vertical")
        if rotate == nil: rotate = newJObject()
        rotate["flip"] = %value
      of "--watermark": watermarkFile = value
      of "--watermark-position":
        discard parseAnchor(value)
        watermark["position"] = %value
      of "--watermark-width": watermark["width"] = %fraction(name, value)
      of "--watermark-margin": watermark["margin"] = %fraction(name, value)
      of "--watermark-opacity": watermark["opacity"] = %fraction(name, value)
      of "--quality": result.settings["quality"] = %number(name, value, 0, 100)
      of "--format": result.format = value
      else: # --set
        let at = value.find('=')
        if at <= 0:
          usage("--set needs KEY=VALUE")
        result.settings[value[0 ..< at]] = %value[at + 1 .. ^1]
    except ValueError as e:
      usage(name & ": " & e.msg)

  if files.len < 2:
    usage("an input and at least one output are required")
  result.input = files[0]
  result.outputs = files[1 .. ^1]
  if sequtils.count(result.outputs, "-") > 1:
    usage("only one output can be standard output")
  if watermarkFile.len == 0 and watermark.len > 0:
    usage("the --watermark-* options need --watermark FILE")
  if watermarkFile == "-" and result.input == "-":
    usage("only one of the input and the watermark can be standard input")

  if crop != nil:
    result.transforms.add TransformPlan(name: "crop", kind: "crop", settings: $crop)
  if rotate != nil:
    result.transforms.add TransformPlan(name: "rotate", kind: "rotate", settings: $rotate)
  if watermarkFile.len > 0:
    watermark["image"] = %base64.encode(readInput(watermarkFile))
    result.transforms.add TransformPlan(name: "watermark", kind: "watermark",
                                        settings: $watermark)

proc outputCodec(options: ConvertOptions; path: string): ImageCodec =
  let name = if options.format.len > 0: options.format else: splitFile(path).ext
  if name.len == 0:
    usage("cannot tell the format of '" & path & "'; add --format")
  try:
    result = parseCodec(name)
  except ValueError:
    usage("unknown output format '" & name & "'; use one of: " & outputNames())
  if not canEncode(result):
    usage(name & " output is not supported; use one of: " & outputNames())

proc writeOutput(path: string; data: seq[uint8]) =
  if path == "-":
    if stdout.writeBuffer(unsafeAddr data[0], data.len) != data.len:
      raise newException(IOError, "could not write to standard output")
    stdout.flushFile()
    return
  if getFileInfo(parentDir(absolutePath(path))).kind notin {pcDir, pcLinkToDir}:
    raise newException(IOError, "not a directory: " & parentDir(path))
  if fileExists(path) or not (dirExists(path) or symlinkExists(path)):
    # Written beside the target and renamed, so a failure never leaves a
    # broken file and the input can safely be its own output.
    # A link stays a link: the file it points to is replaced.
    let target = if symlinkExists(path): expandFilename(path) else: path
    let (dir, name) = splitPath(target)
    # File names end at 255 bytes; the temporary one must not be longer.
    let tmp = dir / ("." & name[0 ..< min(name.len, 200)] & ".tmp-" & randomToken(6))
    try:
      writeFile(tmp, data)
      moveFile(tmp, target)
    except OSError, IOError:
      let msg = getCurrentExceptionMsg()
      discard tryRemoveFile(tmp)
      raise newException(IOError, msg)
  else:
    writeFile(path, data) # e.g. /dev/null

proc printFormats*() =
  ## Prints one line per format: name, directions, extensions, MIME type.
  for codec in allCodecs():
    let def = definition(codec)
    var names = @[extensionFor(codec)]
    for name in @[def.name] & def.aliases:
      if name notin names: names.add name
    let modes = (if canDecode(codec): "read" else: "-") & "  " &
                (if canEncode(codec): "write" else: "-")
    echo alignLeft(def.name, 8), alignLeft(modes, 13), alignLeft(codecMime(codec), 20), names.join(" ")

proc runConvert*(args: seq[string]): int =
  ## Exit code: 0 done, 1 when anything could not be converted, 2 for bad
  ## arguments.
  if "--help" in args or "-h" in args:
    stdout.write ConvertUsage
    return 0
  try:
    let options = parseArgs(args)
    var codecs: seq[ImageCodec]
    for path in options.outputs: # refuse bad formats before doing any work
      codecs.add options.outputCodec(path)
    let data = readInput(options.input)
    let source = decodeSource(data.toOpenArrayByte(0, data.high), splitFile(options.input).ext)
    let prepared = prepareOutput(source.image,
      OutputPlan(transforms: options.transforms, settings: $options.settings))
    for i, path in options.outputs:
      try:
        let (encoded, width, height) = render(prepared, codecs[i], options.resolution)
        writeOutput(path, encoded)
        if not options.quiet and path != "-":
          stderr.writeLine path, "  ", codecName(codecs[i]), " ", width, "x", height, "  ",
            encoded.len, " bytes"
      except CatchableError as e:
        stderr.writeLine "pixerver2: ", path, ": ", e.msg
        result = 1
  except UsageError as e:
    stderr.writeLine "pixerver2: ", e.msg, "\nRun 'pixerver2 convert --help' for the options."
    return 2
  except CatchableError as e:
    stderr.writeLine "pixerver2: ", e.msg
    return 1
