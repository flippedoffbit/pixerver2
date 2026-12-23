## libpng and zlib link configuration plus a minimal raw surface.
##
## libpng reports errors through setjmp/longjmp, which cannot safely cross Nim
## frames, so the real read/write paths live in C
## (`pixerver2/imagecodecs/pngbridge.c`). This module only provides include and
## link flags and a couple of setjmp-free helpers.
##
## The default link path points at the vendored static install prefix
## populated by `make png` (or `make codecs`), which also holds zlib:
##
##   build/vendor/png-prefix/include
##   build/vendor/png-prefix/lib
##
## Override at compile time with `-d:pixerverPngInclude=...` and
## `-d:pixerverPngLib=...`.

import std/os

const
  PixerverRoot = currentSourcePath().parentDir().parentDir().parentDir().parentDir()
  DefaultPngInclude = PixerverRoot / "build/vendor/png-prefix/include"
  DefaultPngLib = PixerverRoot / "build/vendor/png-prefix/lib"

const
  PngInclude* {.strdefine: "pixerverPngInclude".} = DefaultPngInclude
  PngLib* {.strdefine: "pixerverPngLib".} = DefaultPngLib

{.passC: "-I" & PngInclude.}
{.passL: PngLib / "libpng16.a".}
{.passL: PngLib / "libz.a".}
when defined(posix):
  {.passL: "-lm".}

## Returns the libpng version as an integer, e.g. 10659.
proc png_access_version_number*(): uint32 {.importc, header: "<png.h>".}

## Compares `numToCheck` bytes against the PNG signature; 0 means a match.
proc png_sig_cmp*(sig: ptr uint8; start, numToCheck: csize_t): cint {.
  importc, header: "<png.h>".}
