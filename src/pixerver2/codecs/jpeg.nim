## Raw TurboJPEG (libjpeg-turbo) bindings.
##
## Only the TurboJPEG 3 API is bound: it is handle-based and reports errors via
## return codes, so it needs no setjmp/longjmp glue. Buffers returned by
## TurboJPEG must be released with `tj3Free`.
##
## The default link path points at the vendored static install prefix
## populated by `./build.sh deps`:
##
##   build/vendor/jpeg-prefix/include
##   build/vendor/jpeg-prefix/lib
##
## Override at compile time with `-d:pixerverJpegInclude=...` and
## `-d:pixerverJpegLib=...`.

import std/os

const
  PixerverRoot = currentSourcePath().parentDir().parentDir().parentDir().parentDir()
  DefaultJpegInclude = PixerverRoot / "build/vendor/jpeg-prefix/include"
  DefaultJpegLib = PixerverRoot / "build/vendor/jpeg-prefix/lib"

const
  JpegInclude* {.strdefine: "pixerverJpegInclude".} = DefaultJpegInclude
  JpegLib* {.strdefine: "pixerverJpegLib".} = DefaultJpegLib

{.passC: "-I" & JpegInclude.}
{.passL: JpegLib / "libturbojpeg.a".}

type
  ## Opaque TurboJPEG instance.
  tjhandle* = pointer

# Enum constants are read from the header rather than restated here, so the
# values always match the vendored library.
var
  TJINIT_COMPRESS* {.importc, header: "<turbojpeg.h>".}: cint
  TJINIT_DECOMPRESS* {.importc, header: "<turbojpeg.h>".}: cint

  TJPF_RGB* {.importc, header: "<turbojpeg.h>".}: cint
  TJPF_RGBA* {.importc, header: "<turbojpeg.h>".}: cint

  TJSAMP_444* {.importc, header: "<turbojpeg.h>".}: cint
  TJSAMP_422* {.importc, header: "<turbojpeg.h>".}: cint
  TJSAMP_420* {.importc, header: "<turbojpeg.h>".}: cint
  TJSAMP_GRAY* {.importc, header: "<turbojpeg.h>".}: cint

  TJCS_RGB* {.importc, header: "<turbojpeg.h>".}: cint
  TJCS_YCbCr* {.importc, header: "<turbojpeg.h>".}: cint
  TJCS_GRAY* {.importc, header: "<turbojpeg.h>".}: cint
  TJCS_CMYK* {.importc, header: "<turbojpeg.h>".}: cint
  TJCS_YCCK* {.importc, header: "<turbojpeg.h>".}: cint

  TJPARAM_STOPONWARNING* {.importc, header: "<turbojpeg.h>".}: cint
  TJPARAM_QUALITY* {.importc, header: "<turbojpeg.h>".}: cint
  TJPARAM_SUBSAMP* {.importc, header: "<turbojpeg.h>".}: cint
  TJPARAM_JPEGWIDTH* {.importc, header: "<turbojpeg.h>".}: cint
  TJPARAM_JPEGHEIGHT* {.importc, header: "<turbojpeg.h>".}: cint
  TJPARAM_PRECISION* {.importc, header: "<turbojpeg.h>".}: cint
  TJPARAM_COLORSPACE* {.importc, header: "<turbojpeg.h>".}: cint
  TJPARAM_OPTIMIZE* {.importc, header: "<turbojpeg.h>".}: cint
  TJPARAM_PROGRESSIVE* {.importc, header: "<turbojpeg.h>".}: cint
  TJPARAM_MAXPIXELS* {.importc, header: "<turbojpeg.h>".}: cint
  TJPARAM_SAVEMARKERS* {.importc, header: "<turbojpeg.h>".}: cint
  TJPARAM_SCANLIMIT* {.importc, header: "<turbojpeg.h>".}: cint

  TJERR_WARNING* {.importc, header: "<turbojpeg.h>".}: cint
  TJERR_FATAL* {.importc, header: "<turbojpeg.h>".}: cint

## Creates a TurboJPEG instance (`TJINIT_COMPRESS` or `TJINIT_DECOMPRESS`).
proc tj3Init*(initType: cint): tjhandle {.importc, header: "<turbojpeg.h>".}

## Destroys a TurboJPEG instance.
proc tj3Destroy*(handle: tjhandle) {.importc, header: "<turbojpeg.h>".}

## Returns the last error message for `handle`.
proc tj3GetErrorStr*(handle: tjhandle): cstring {.importc, header: "<turbojpeg.h>".}

## Returns `TJERR_WARNING` or `TJERR_FATAL` for the last error.
proc tj3GetErrorCode*(handle: tjhandle): cint {.importc, header: "<turbojpeg.h>".}

## Sets a `TJPARAM_*` value. Returns 0 on success.
proc tj3Set*(handle: tjhandle; param, value: cint): cint {.importc, header: "<turbojpeg.h>".}

## Reads a `TJPARAM_*` value, or -1 when unknown.
proc tj3Get*(handle: tjhandle; param: cint): cint {.importc, header: "<turbojpeg.h>".}

## Frees a buffer allocated by TurboJPEG.
proc tj3Free*(buffer: pointer) {.importc, header: "<turbojpeg.h>".}

## Associates an ICC profile (copied) with a compression instance.
proc tj3SetICCProfile*(handle: tjhandle; iccBuf: ptr uint8;
                       iccSize: csize_t): cint {.importc, header: "<turbojpeg.h>".}

## Retrieves the ICC profile extracted by `tj3DecompressHeader`.
proc tj3GetICCProfile*(handle: tjhandle; iccBuf: ptr ptr uint8;
                       iccSize: ptr csize_t): cint {.importc, header: "<turbojpeg.h>".}

## Compresses 8-bit packed pixels. With `jpegBuf[] == nil` TurboJPEG allocates
## the output, which must be released with `tj3Free`.
proc tj3Compress8*(handle: tjhandle; srcBuf: ptr uint8;
                   width, pitch, height, pixelFormat: cint;
                   jpegBuf: ptr ptr uint8; jpegSize: ptr csize_t): cint {.
  importc, header: "<turbojpeg.h>".}

## Parses the JPEG header; dimensions are then readable via `tj3Get`.
proc tj3DecompressHeader*(handle: tjhandle; jpegBuf: ptr uint8;
                          jpegSize: csize_t): cint {.importc, header: "<turbojpeg.h>".}

## Decompresses an 8-bit-per-sample JPEG into `dstBuf`.
proc tj3Decompress8*(handle: tjhandle; jpegBuf: ptr uint8; jpegSize: csize_t;
                     dstBuf: ptr uint8; pitch, pixelFormat: cint): cint {.
  importc, header: "<turbojpeg.h>".}
