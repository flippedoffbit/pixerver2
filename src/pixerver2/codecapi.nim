## Everything a format in `extensions/` needs, in one import:
##
## - `CodecDef`, the description of a format
## - `RawImage` and its helpers, the pixels passed in and out
## - `CodecError` and `checkDecodeDimensions` for untrusted input
## - `hasBytes` and `hasAscii` to recognize files
## - `settingInt`, `settingBool` and friends to read output settings
##
## See docs/adding-a-format.md and `extensions/qoi`.

import std/[json, os]

import pixerver2/rawimage
import pixerver2/imagecodecs/common

export json, rawimage, common

const VendorBuildDir* = currentSourcePath().parentDir().parentDir().parentDir() / "build" / "vendor"
  ## Where `build.sh` puts native libraries. The library that
  ## `extensions/foo/build.sh` installs is in `VendorBuildDir / "ext-foo"`.
