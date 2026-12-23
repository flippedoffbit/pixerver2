#!/bin/sh
# Prints THIRD_PARTY_NOTICES.txt from the license files of the vendored
# sources. Run it after updating a submodule or adding a library:
#
#   ./build.sh notices
#
# which sets NIM_LICENSE to the Nim compiler's copying.txt.
set -eu
cd "$(dirname "$0")/.."

RULE='================================================================================'

section() { # title, then files
  title=$1; shift
  printf '\n%s\n%s\n%s\n' "$RULE" "$title" "$RULE"
  for f in "$@"; do
    [ -s "$f" ] || { echo "missing license file: $f" >&2; exit 1; }
    printf '\n'
    tr -d '\r' < "$f" | sed 's/[[:space:]]*$//'
  done
}

cat <<'EOF'
Third-party notices for pixerver2

pixerver2 itself is under the MIT license (see LICENSE). Its binaries are
statically linked with the libraries below, which keep their own licenses.
Their exact sources are the git submodules in vendor/ of
https://github.com/flippedoffbit/pixerver2.

libheif and libde265 (LGPL) are only part of builds with HEIC input. The
container image leaves them out unless it is built with --heic. Their terms
are at the end of this file.

SQLite is in the public domain and needs no notice.

This software is based in part on the work of the Independent JPEG Group.

Compiler runtime: Linux binaries contain parts of libgcc and libstdc++ (GPL
version 3 with the GCC Runtime Library Exception, which permits this use
under any terms).

CA certificates: the container image contains the Mozilla CA certificate list
as packaged by Alpine Linux, at /etc/ssl/certs/ca-certificates.crt. It is
covered by the Mozilla Public License 2.0, https://www.mozilla.org/MPL/2.0/,
and derived from Mozilla's certdata.txt. The source is available from
https://gitlab.alpinelinux.org/alpine/ca-certificates.
EOF

section 'libwebp (with SharpYUV)' vendor/libwebp/COPYING vendor/libwebp/PATENTS
section 'libavif' vendor/libavif/LICENSE
section 'libaom' vendor/aom/LICENSE vendor/aom/PATENTS
section 'libaom: fastfeat' vendor/aom/third_party/fastfeat/LICENSE
section 'libaom: vector' vendor/aom/third_party/vector/LICENSE
section 'libaom: x86inc' vendor/aom/third_party/x86inc/LICENSE
section 'libyuv' vendor/libyuv/LICENSE vendor/libyuv/PATENTS
section 'libjxl' vendor/libjxl/LICENSE vendor/libjxl/PATENTS
section 'Brotli' vendor/libjxl/third_party/brotli/LICENSE
section 'Highway (used under its BSD 3-clause option)' vendor/libjxl/third_party/highway/LICENSE-BSD3
section 'skcms' vendor/libjxl/third_party/skcms/LICENSE
section 'libjpeg-turbo' vendor/libjpeg-turbo/LICENSE.md vendor/libjpeg-turbo/README.ijg
section 'libjpeg-turbo: libspng' vendor/libjpeg-turbo/src/spng/LICENSE
section 'libpng' vendor/libpng/LICENSE
section 'zlib' vendor/zlib/LICENSE
section 'OpenSSL' vendor/openssl/LICENSE.txt
section 'curl' vendor/curl/COPYING
section 'libssh2' vendor/libssh2/COPYING
section 'Nim standard library and runtime' "${NIM_LICENSE:?set NIM_LICENSE to the copying.txt of the Nim compiler}"

printf '\n%s\n%s\n%s\n\n' "$RULE" 'musl (Linux static binaries)' "$RULE"
cat <<'EOF'
Copyright (c) 2005-2020 Rich Felker, et al.

Permission is hereby granted, free of charge, to any person obtaining
a copy of this software and associated documentation files (the
"Software"), to deal in the Software without restriction, including
without limitation the rights to use, copy, modify, merge, publish,
distribute, sublicense, and/or sell copies of the Software, and to
permit persons to whom the Software is furnished to do so, subject to
the following conditions:

The above copyright notice and this permission notice shall be
included in all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND,
EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF
MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT.
IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY
CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT,
TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE
SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
EOF

# Extensions: a LICENSE file beside codec.nim, and for libraries built by a
# recipe the files it lists in "licenses".
for dir in "${EXTENSIONS_DIR:-extensions}"/[a-z]*/; do
  [ -f "$dir/codec.nim" ] || continue
  dir=${dir%/}
  name=$(basename "$dir")
  for f in "$dir"/LICENSE*; do
    if [ -f "$f" ]; then section "Format $name" "$f"; fi
  done
  if [ -f "$dir/build.sh" ]; then
    licenses=
    . "$dir/build.sh"
    [ -n "$licenses" ] || { echo "$dir/build.sh: set licenses to the library's license files" >&2; exit 1; }
    for f in $licenses; do
      if [ -f "$dir/$f" ]; then section "Format $name: ${f%%/*}" "$dir/$f"
      else section "Format $name: ${f%%/*}" "vendor/$f"; fi
    done
  fi
done

section 'ONLY IN BUILDS WITH HEIC INPUT: libheif' vendor/libheif/COPYING
section 'ONLY IN BUILDS WITH HEIC INPUT: libde265' vendor/libde265/COPYING
