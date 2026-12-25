## The experimental hardware encoder path. No graphics hardware is needed: a
## stand-in for ffmpeg returns AV1 data made by the built-in encoder. When a
## real ffmpeg with libsvtav1 is installed, it is used as well.

import std/[json, monotimes, os, osproc, strutils, times]
import unittest

import pixerver2/[imagecodecs, rawimage]
import pixerver2/imagecodecs/hardware

let dir = getTempDir() / "pixerver2-hardware-" & $getCurrentProcessId()
createDir(dir)

proc picture(width, height: int): RawImage =
  result = initRawImage(width, height)
  result.alphaMode = alphaNone
  for y in 0 ..< height:
    for x in 0 ..< width:
      let at = result.rowOffset(y) + x * 4
      for c, value in [x * 255 div width, y * 255 div height, 90, 255]:
        result.data[at + c] = uint8(value)

proc difference(a, b: RawImage): float =
  for y in 0 ..< a.height:
    for x in 0 ..< a.width * 4:
      result += abs(a.data[a.rowOffset(y) + x].int - b.data[b.rowOffset(y) + x].int).float
  result / float(a.width * a.height * 4)

proc fakeFfmpeg(script: string) =
  writeFile(dir / "ffmpeg", "#!/bin/sh\n" & script & "\n")
  setFilePermissions(dir / "ffmpeg", {fpUserRead, fpUserWrite, fpUserExec})

proc content(file: seq[uint8]; kind: string): string =
  ## What is in the top-level box of this kind.
  let data = cast[string](file)
  var at = 0
  while at + 8 <= data.len:
    var size = 0
    for i in 0 .. 3: size = size shl 8 or data[at + i].int
    if data[at + 4 ..< at + 8] == kind: return data[at + 8 ..< at + size]
    at += size

let image = picture(320, 256)
putEnv("PIXERVER_HARDWARE_ENCODER", "off")
let builtIn = encode(codecAvif, image)
putEnv("PIXERVER_FFMPEG", dir / "ffmpeg")
putEnv("PIXERVER_HARDWARE_ENCODER", "nvenc")
hardwarePauseMs = 0 # each test on its own; the pause has its test
writeFile(dir / "frame.obu", content(builtIn, "mdat"))
let working = "echo \"$*\" >'" & dir & "/args'; cat | wc -c >'" & dir & "/size'; cat '" & dir & "/frame.obu'"

suite "hardware encoding":
  test "the encoder's frame becomes a readable AVIF file":
    fakeFfmpeg(working)
    let data = encode(codecAvif, image, %*{"quality": 60})
    check data != builtIn
    let back = decode(codecAvif, data)
    check (back.width, back.height) == (320, 256)
    check readFile(dir / "size").strip() == $(320 * 256 * 3 div 2)
    let args = readFile(dir / "args")
    check "-video_size 320x256" in args
    check "-c:v av1_nvenc" in args
    check "-qp 102" in args

  test "the color profile is kept":
    fakeFfmpeg(working)
    var tagged = image
    tagged.iccProfile = newString(200)
    tagged.iccProfile[16 .. 19] = "RGB "
    tagged.iccProfile[36 .. 39] = "acsp"
    check decode(codecAvif, encode(codecAvif, tagged)).iccProfile == tagged.iccProfile
    check decode(codecAvif, encode(codecAvif, tagged, %*{"strip": true})).iccProfile.len == 0

  test "anything that goes wrong falls back to the built-in encoder":
    for script in ["exit 1", "cat >/dev/null; echo broken >&2; exit 1", "cat >/dev/null",
                   "cat >/dev/null; echo not av1 data", "exec cat",
                   "cat >/dev/null; head -c 30 '" & dir & "/frame.obu'",
                   "head -c 200000 /dev/zero >&2; cat >/dev/null; exit 1"]:
      checkpoint(script)
      fakeFfmpeg(script)
      check encode(codecAvif, image) == builtIn
    removeFile(dir / "ffmpeg")
    check encode(codecAvif, image) == builtIn

  test "a frame of another size is not used":
    fakeFfmpeg(working)
    let other = picture(384, 256)
    putEnv("PIXERVER_HARDWARE_ENCODER", "off")
    let expected = encode(codecAvif, other)
    putEnv("PIXERVER_HARDWARE_ENCODER", "nvenc")
    check encode(codecAvif, other) == expected

  test "a hanging ffmpeg is stopped":
    hardwareTimeoutMs = 400
    for script in ["exec sleep 20", "cat >/dev/null; exec sleep 20"]:
      fakeFfmpeg(script)
      let started = getMonoTime()
      check encode(codecAvif, image) == builtIn
      check (getMonoTime() - started).inSeconds < 10
    hardwareTimeoutMs = 30_000

  test "images it cannot handle do not reach it":
    fakeFfmpeg("touch '" & dir & "/used'; exit 1")
    var transparent = picture(320, 256)
    transparent.alphaMode = alphaStraight
    transparent.data[3] = 0
    discard encode(codecAvif, transparent)
    discard encode(codecAvif, picture(100, 100))
    discard encode(codecAvif, picture(321, 257))
    discard encode(codecAvif, image, %*{"lossless": true})
    discard encode(codecAvif, image, %*{"pixelFormat": "yuv444"})
    check not fileExists(dir / "used")

  test "after three failures in a row it is left alone for a while":
    hardwareResume()
    hardwarePauseMs = 60_000
    fakeFfmpeg("touch '" & dir & "/ran'; exit 1")
    for _ in 1 .. 3:
      check encode(codecAvif, image) == builtIn
    check fileExists(dir / "ran")
    removeFile(dir / "ran")
    fakeFfmpeg("touch '" & dir & "/ran'; " & working)
    check encode(codecAvif, image) == builtIn
    check not fileExists(dir / "ran")
    hardwareResume()
    check encode(codecAvif, image) != builtIn or fileExists(dir / "ran")
    check fileExists(dir / "ran")
    hardwarePauseMs = 0

  test "a wrong name is refused":
    putEnv("PIXERVER_HARDWARE_ENCODER", "warp")
    expect ValueError:
      discard encode(codecAvif, image)

  test "a real ffmpeg":
    putEnv("PIXERVER_FFMPEG", "ffmpeg")
    if "libsvtav1" notin execCmdEx("ffmpeg -hide_banner -encoders").output:
      echo "  [SKIPPED] no ffmpeg with libsvtav1"
    else:
      let frame = encodeFrame(hwSvtAv1, newSeq[uint8](320 * 256 * 3 div 2), 320, 256, 75)
      check (readObus(frame).width, readObus(frame).height) == (320, 256)
      putEnv("PIXERVER_HARDWARE_ENCODER", "svtav1")
      let data = encode(codecAvif, image, %*{"quality": 90})
      check data != builtIn
      check difference(decode(codecAvif, data), image) < 3

removeDir(dir)
