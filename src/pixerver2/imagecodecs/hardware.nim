## EXPERIMENTAL: AV1 encoding on graphics hardware, for AVIF.
##
## The encoders of NVIDIA, Intel and AMD have not been tested by the authors.
## `pixerver2 hardware` tries them; reports are welcome.
##
## A static program cannot load graphics drivers, so this starts the machine's
## own `ffmpeg`, hands it the pixels of one frame through a pipe and gets the
## compressed frame back the same way. The AVIF file around it is written here.
## Nothing goes to disk. ffmpeg is optional: without it, or when anything goes
## wrong, the built-in encoder does the work.

import std/[atomics, locks, monotimes, os, osproc, posix, strutils, times]

type
  HardwareEncoder* = enum
    hwNone = "off"
    hwNvenc = "nvenc"     ## NVIDIA, RTX 40 or newer
    hwQsv = "qsv"         ## Intel, Arc or Core Ultra
    hwVaapi = "vaapi"     ## AMD and Intel on Linux
    hwAmf = "amf"         ## AMD, RX 7000 or newer
    hwSvtAv1 = "svtav1"   ## no hardware: ffmpeg's software encoder, for tests

  HardwareError* = object of CatchableError

const
  MinSide = 256
    ## Encoders refuse very small frames, and starting ffmpeg would take
    ## longer than encoding them.
  MaxSide = 8192
  MaxOutput = 256 * 1024 * 1024

var hardwareTimeoutMs* = 30_000
  ## A hanging driver must not hold a worker thread. Set before use only.

proc fail(msg: string) {.noreturn.} =
  raise newException(HardwareError, msg)

proc hardwareEncoder*(): HardwareEncoder =
  ## The encoder chosen with PIXERVER_HARDWARE_ENCODER.
  let name = getEnv("PIXERVER_HARDWARE_ENCODER").strip().toLowerAscii()
  if name.len == 0:
    return hwNone
  for encoder in HardwareEncoder:
    if $encoder == name:
      return encoder
  raise newException(ValueError, "PIXERVER_HARDWARE_ENCODER must be nvenc, qsv, vaapi, amf or off, not '" &
    name & "'")

proc hardwareAccepts*(width, height: int): bool =
  width in MinSide .. MaxSide and height in MinSide .. MaxSide and
    width mod 2 == 0 and height mod 2 == 0

proc ffmpegArgs*(encoder: HardwareEncoder; width, height, quality: int): seq[string] =
  let qp = max(1, min(255, (100 - quality) * 255 div 100)) # AV1's own scale
  result = @["-hide_banner", "-nostdin", "-loglevel", "error"]
  if encoder == hwVaapi:
    result.add ["-vaapi_device", getEnv("PIXERVER_VAAPI_DEVICE", "/dev/dri/renderD128")]
  result.add ["-f", "rawvideo", "-pix_fmt", "yuv420p", "-video_size", $width & "x" & $height,
              "-i", "pipe:0", "-frames:v", "1"]
  result.add:
    case encoder
    of hwNone: @[]
    of hwNvenc: @["-c:v", "av1_nvenc", "-preset", "p6", "-rc", "constqp", "-qp", $qp]
    of hwQsv: @["-vf", "format=nv12", "-c:v", "av1_qsv", "-q:v", $qp]
    of hwVaapi: @["-vf", "format=nv12,hwupload", "-c:v", "av1_vaapi", "-rc_mode", "CQP",
                  "-global_quality", $qp]
    of hwAmf: @["-c:v", "av1_amf", "-quality", "quality", "-rc", "cqp", "-qp_i", $qp]
    of hwSvtAv1: @["-c:v", "libsvtav1", "-preset", "8", "-crf", $(max(1, qp div 4))]
  result.add ["-f", "obu", "pipe:1"]

# ---------------------------------------------------------------------------
# Running ffmpeg

var spawnLock: Lock
spawnLock.initLock()

proc exchange(p: Process; input: openArray[uint8]): tuple[output, errors: string] =
  ## Feeds `input` and collects both outputs at once, so that no full pipe
  ## can block either side, until the output ends.
  let deadline = getMonoTime() + initDuration(milliseconds = hardwareTimeoutMs)
  let handles = [p.inputHandle.cint, p.outputHandle.cint, p.errorHandle.cint]
  for fd in handles:
    discard fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) or O_NONBLOCK)
  var buffer = newString(64 * 1024)
  var sent = 0
  var errorsOpen = true
  while true:
    let left = (deadline - getMonoTime()).inMilliseconds
    if left <= 0:
      fail("ffmpeg did not finish in " & $(hardwareTimeoutMs div 1000) & " seconds")
    var fds: array[3, TPollfd]
    fds[0] = TPollfd(fd: if sent < input.len: handles[0] else: -1, events: POLLOUT)
    fds[1] = TPollfd(fd: handles[1], events: POLLIN)
    fds[2] = TPollfd(fd: if errorsOpen: handles[2] else: -1, events: POLLIN)
    if poll(addr fds[0], 3, left.cint) < 0 and errno != EINTR:
      fail("poll failed: " & $strerror(errno))
    if fds[0].revents != 0:
      let n = posix.write(handles[0], unsafeAddr input[sent], input.len - sent)
      if n > 0: sent += n
      elif errno notin [EAGAIN, EINTR]: sent = input.len # it stopped reading
      if sent == input.len:
        # ffmpeg waits for the end of its input. Replacing the pipe instead of
        # closing it keeps the number taken until `p.close`, so that no other
        # thread's file can get it in between.
        let null = posix.open("/dev/null", O_WRONLY or O_CLOEXEC)
        if null < 0 or dup2(null, handles[0]) < 0:
          fail("could not end ffmpeg's input: " & $strerror(errno))
        discard posix.close(null)
        discard fcntl(handles[0], F_SETFD, FD_CLOEXEC)
    if fds[2].revents != 0:
      let n = posix.read(handles[2], addr buffer[0], buffer.len)
      if n > 0:
        if result.errors.len < 4096: result.errors.add buffer[0 ..< n]
      elif n == 0 or errno notin [EAGAIN, EINTR]: errorsOpen = false
    if fds[1].revents != 0:
      let n = posix.read(handles[1], addr buffer[0], buffer.len)
      if n > 0:
        result.output.add buffer[0 ..< n]
        if result.output.len > MaxOutput: fail("ffmpeg wrote too much")
      elif n == 0:
        break
      elif errno notin [EAGAIN, EINTR]:
        fail("could not read from ffmpeg: " & $strerror(errno))
  if errorsOpen and result.errors.len == 0: # written just before it ended
    let n = posix.read(handles[2], addr buffer[0], buffer.len)
    if n > 0: result.errors.add buffer[0 ..< n]

proc encodeFrame*(encoder: HardwareEncoder; yuv: openArray[uint8];
                  width, height, quality: int): string =
  ## One 8-bit 4:2:0 frame as AV1 data ("OBUs"). Raises `HardwareError`.
  discard signal(SIGPIPE, SIG_IGN) # ffmpeg may end before it read everything
  let command = getEnv("PIXERVER_FFMPEG", "ffmpeg")
  var p: Process
  {.cast(gcsafe).}:
    # One at a time, so that no child inherits another one's pipe ends.
    withLock spawnLock:
      try:
        p = startProcess(command, args = ffmpegArgs(encoder, width, height, quality),
                         options = {poUsePath})
      except OSError as e:
        fail("could not start " & command & ": " & e.msg)
      for fd in [p.inputHandle, p.outputHandle, p.errorHandle]:
        discard fcntl(fd.cint, F_SETFD, FD_CLOEXEC)
  try:
    let (output, errors) = exchange(p, yuv)
    let code = p.waitForExit(2_000)
    if code != 0 or output.len == 0:
      if "Unknown encoder" in errors or "Unrecognized option" in errors:
        fail("this ffmpeg was built without the encoder")
      let lines = errors.strip().splitLines()
      fail(if lines[0].len > 0: lines[0 ..< min(3, lines.len)].join("; ")
           else: "ffmpeg ended with code " & $code & " and no output")
    output
  finally:
    if p.peekExitCode() == -1:
      p.kill()
      discard p.waitForExit()
    p.close()

# ---------------------------------------------------------------------------
# Reading the AV1 data

type
  Av1Frame* = object
    data*: string  ## sequence header and frame, as AVIF stores them
    config*: string ## contents of the av1C box
    width*, height*: int

  BitReader = object
    data: string
    at: int

proc bits(r: var BitReader; count: int): int =
  for _ in 0 ..< count:
    if r.at div 8 >= r.data.len: fail("the AV1 sequence header is cut off")
    result = (result shl 1) or ((r.data[r.at div 8].int shr (7 - r.at mod 8)) and 1)
    inc r.at

proc flag(r: var BitReader): bool = r.bits(1) == 1

proc readSequenceHeader(payload: string; frame: var Av1Frame) =
  ## AV1 specification 5.5: only what the av1C box repeats.
  var r = BitReader(data: payload)
  let profile = r.bits(3)
  discard r.flag() # still_picture
  let reduced = r.flag()
  var level, tier = 0
  if reduced:
    level = r.bits(5)
  else:
    var delayBits = 0
    if r.flag(): # timing_info
      discard r.bits(32)
      discard r.bits(32)
      if r.flag(): # equal_picture_interval: a variable length number
        var zeros = 0
        while not r.flag():
          inc zeros
          if zeros > 32: fail("malformed AV1 sequence header")
        discard r.bits(zeros)
      if r.flag(): # decoder_model_info
        delayBits = r.bits(5) + 1
        discard r.bits(32)
        discard r.bits(10)
    let displayDelay = r.flag()
    for i in 0 .. r.bits(5):
      discard r.bits(12)
      let thisLevel = r.bits(5)
      let thisTier = if thisLevel > 7: r.bits(1) else: 0
      if i == 0: (level, tier) = (thisLevel, thisTier)
      if delayBits > 0 and r.flag():
        discard r.bits(delayBits)
        discard r.bits(delayBits)
        discard r.flag()
      if displayDelay and r.flag():
        discard r.bits(4)
  let widthBits = r.bits(4) + 1
  let heightBits = r.bits(4) + 1
  frame.width = r.bits(widthBits) + 1
  frame.height = r.bits(heightBits) + 1
  if not reduced and r.flag(): # frame_id_numbers
    discard r.bits(7)
  discard r.bits(3)
  if not reduced:
    discard r.bits(4)
    let orderHint = r.flag()
    if orderHint: discard r.bits(2)
    let forceScreenContent = if r.flag(): 2 else: r.bits(1)
    if forceScreenContent > 0 and not r.flag(): discard r.bits(1)
    if orderHint: discard r.bits(3)
  discard r.bits(3)
  if profile != 0 or r.flag() or r.flag():
    fail("the encoder did not produce 8-bit 4:2:0")
  let chromaPosition = 0
  frame.config = "\x81" & char(profile shl 5 or level) &
    char(tier shl 7 or 0b1100 or chromaPosition) & "\0"

proc readObus*(stream: string): Av1Frame =
  ## Splits the encoder's output and drops the parts that AVIF leaves out.
  const SequenceHeader = 1
  const Dropped = [2, 15] # temporal delimiter, padding
  var at = 0
  while at < stream.len:
    let start = at
    let header = stream[at].int
    let kind = (header shr 3) and 15
    if (header and 0x80) != 0 or (header and 2) == 0: fail("unexpected AV1 data from ffmpeg")
    at += 1 + ((header shr 2) and 1)
    var size, shift = 0
    while true:
      if at >= stream.len or shift > 28: fail("unexpected AV1 data from ffmpeg")
      let b = stream[at].int
      size = size or ((b and 127) shl shift)
      shift += 7
      inc at
      if b < 128: break
    if size > stream.len - at: fail("the AV1 data is cut off")
    if kind == SequenceHeader and result.config.len == 0:
      readSequenceHeader(stream[at ..< at + size], result)
    at += size
    if kind notin Dropped:
      result.data.add stream[start ..< at]
  if result.config.len == 0: fail("ffmpeg sent no AV1 sequence header")

# ---------------------------------------------------------------------------
# Writing the AVIF file

proc be16(value: int): string = char((value shr 8) and 255) & char(value and 255)
proc be32(value: int): string = be16(value shr 16) & be16(value)
proc box(kind, content: string): string = be32(content.len + 8) & kind & content
proc fullBox(kind, content: string; version = 0): string =
  box(kind, char(version) & "\0\0\0" & content)

proc avifFile*(frame: Av1Frame; iccProfile = ""): string =
  ## Video range BT.601 with sRGB colors, or the colors of the ICC profile.
  let colors = if iccProfile.len > 0: 2 else: 1 # 2: unspecified
  let transfer = if iccProfile.len > 0: 2 else: 13
  var properties =
    fullBox("ispe", be32(frame.width) & be32(frame.height)) &
    fullBox("pixi", "\3\8\8\8") &
    box("av1C", frame.config) &
    box("colr", "nclx" & be16(colors) & be16(transfer) & be16(6) & "\0")
  var links = "\x01\x02\x83\x04" # numbers of the properties; 0x80 is "essential"
  if iccProfile.len > 0:
    properties.add box("colr", "prof" & iccProfile)
    links.add "\x05"
  proc meta(offset: int): string =
    fullBox("meta",
      fullBox("hdlr", be32(0) & "pict" & be32(0) & be32(0) & be32(0) & "\0") &
      fullBox("pitm", be16(1)) &
      fullBox("iloc", "\x44\0" & be16(1) & be16(1) & be16(0) & be16(1) &
        be32(offset) & be32(frame.data.len)) &
      fullBox("iinf", be16(1) & fullBox("infe", be16(1) & be16(0) & "av01" & "\0", version = 2)) &
      box("iprp", box("ipco", properties) &
        fullBox("ipma", be32(1) & be16(1) & char(links.len) & links)))
  let head = box("ftyp", "avif" & be32(0) & "avifmif1miafMA1B")
  head & meta(head.len + meta(0).len + 8) & box("mdat", frame.data)

proc encodeOnHardware*(encoder: HardwareEncoder; yuv: openArray[uint8];
                       width, height, quality: int; iccProfile = ""): seq[uint8] =
  let frame = readObus(encodeFrame(encoder, yuv, width, height, quality))
  if (frame.width, frame.height) != (width, height):
    # Some encoders pad to their block size.
    fail("the encoder changed the size to " & $frame.width & "x" & $frame.height)
  let data = avifFile(frame, iccProfile)
  result = newSeq[uint8](data.len)
  copyMem(addr result[0], unsafeAddr data[0], data.len)

var hardwarePauseMs* = 300_000
  ## How long the encoder is left alone after `FailuresBeforePause` failures in
  ## a row. A device that hangs costs the whole timeout for every image.
const FailuresBeforePause = 3
var failures: Atomic[int]
var pausedUntil: Atomic[int64] # milliseconds of the monotonic clock

proc nowMs(): int64 = getMonoTime().ticks div 1_000_000

proc hardwareUsable*(): bool =
  nowMs() >= pausedUntil.load

proc hardwareResume*() =
  failures.store(0)
  pausedUntil.store(0)

proc hardwareWorked*(worked: bool) =
  if worked:
    failures.store(0)
  elif failures.fetchAdd(1) + 1 >= FailuresBeforePause:
    failures.store(0)
    pausedUntil.store(nowMs() + hardwarePauseMs)

var reported: Atomic[bool]

proc reportFallback*(encoder: HardwareEncoder; problem: string) =
  ## Once per run: with a broken setup it would be every image.
  if not reported.exchange(true):
    stderr.writeLine "warning: hardware encoder " & $encoder &
      " failed, using the built-in encoder: " & problem
