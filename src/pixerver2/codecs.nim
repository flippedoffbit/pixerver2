## Raw Nim bindings for the vendored image codec libraries.
##
## This module only re-exports the per-library C surfaces. It intentionally
## does not introduce a unified codec abstraction.
##
## Import this when a caller wants all vendored codec symbols available:
##
##   import pixerver2/codecs
##
## Import `pixerver2/codecs/webp`, `pixerver2/codecs/avif`,
## `pixerver2/codecs/jxl`, `pixerver2/codecs/heif`, `pixerver2/codecs/jpeg`, or
## `pixerver2/codecs/png` directly when only one
## codec surface is needed.
## These bindings expect the static libraries under `build/vendor`, which are
## produced by `./build.sh deps`.

import pixerver2/codecs/[avif, jpeg, jxl, png, webp]
export avif, jpeg, jxl, png, webp

when not defined(pixerverNoHeic):
  import pixerver2/codecs/heif
  export heif
