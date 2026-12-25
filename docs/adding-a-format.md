# Adding a format

A format is a folder in `extensions/` with one Nim file. When it is there, the
next build includes it everywhere: job requests, uploads, watermarks, the
`convert` command, `pixerver2 formats` and the tests. Nothing else needs
editing, so your fork stays easy to update.

- [Start](#start)
- [The four parts](#the-four-parts)
- [Pixels: RawImage](#pixels-rawimage)
- [Untrusted input](#untrusted-input)
- [Output settings](#output-settings)
- [Using a C or C++ library](#using-a-c-or-c-library)
- [Files that are not images](#files-that-are-not-images)
- [Testing](#testing)
- [Limits](#limits)

## Start

```sh
./build.sh new myformat
./build.sh test codecs
```

The name is lowercase letters and digits. `extensions/myformat/codec.nim` now
holds a tiny format that passes every test. Replace its parts one at a time
and keep the tests passing. [`extensions/qoi`](https://github.com/flippedoffbit/pixerver2/blob/main/extensions/qoi/codec.nim) is
a complete real format in under 150 lines.

When it works:

```sh
./build.sh
build/pixerver2 formats
build/pixerver2 convert photo.jpg photo.myformat
```

To leave a format out without deleting it, start the folder's name with `_`.

## The four parts

One import, `pixerver2/codecapi`, has everything. The file ends with a
constant named `codec`:

```nim
const codec* = CodecDef(
  name: "myformat",
  aliases: @["mf"],
  extension: "myf",
  mimes: @["image/x-myformat"],
  sniff: sniff,
  decode: decode,
  encode: encode,
  encodes: {rgba16}
)
```

| Field | |
|---|---|
| `name` | required, the same as the folder; used as `type` in requests |
| `aliases` | other accepted names and file extensions |
| `extension` | extension of written files; `name` when left out |
| `mimes` | required; written files get the first |
| `sniff` | recognizes a file by its first bytes; without it the file name or MIME type decides |
| `decode` | file to pixels; leave it out for a write-only format |
| `encode` | pixels to file; leave it out for a read-only format |
| `encodes` | pixel formats the encoder takes besides `rgba8`; other images are converted to `rgba8` first |

Names, aliases and MIME types must be unique. A clash or a missing part stops
the build with a message that says which.

The three procs:

```nim
proc sniff(data: openArray[uint8]): bool
proc decode(data: openArray[uint8]): RawImage
proc encode(image: RawImage; settings: JsonNode): seq[uint8]
```

They run on several threads at once. Keep everything in local variables; the
compiler rejects procs that use global strings, sequences or objects.

## Pixels: RawImage

`initRawImage(width, height, format)` makes an image.

- **Format:** `rgba8` (4 bytes per pixel) or `rgba16` (8 bytes, in the
  machine's byte order). `rgbaF16` exists for HDR; few encoders take it. There
  is always an alpha channel: set it to the maximum when the file has none.
- **Rows:** row `y` starts at `image.rowOffset(y)`. Rows can be longer than
  `width * 4`, so never treat `data` as one block when encoding.
- **`alphaMode`:** set `alphaNone` for opaque files, `alphaStraight` otherwise.
  A decoder whose file stores colors multiplied by their transparency may return
  them so with `alphaPremultiplied`: they are made plain right after `decode`, so
  `encode` never sees that mode for 8- and 16-bit images and needs no case for it.
- **`iccProfile`:** set it when the file has a color profile. When encoding,
  `profileToEmbed(image, settings)` returns the one to write, or "". A format
  that cannot store profiles changes the look of wide-gamut photos; say so in
  its documentation.
- **`orientation`:** set it when the file has an EXIF-style orientation. Do
  not rotate the pixels yourself; pixerver2 does it once, after decoding.

## Untrusted input

`decode` gets files from strangers.

- **Check the length before every read.** In Nim an index out of range is a
  `Defect`. The service catches it only as a last resort and fails the whole
  job with "internal error", every other output included. In C, or with
  `copyMem`, it can read or write other memory.
- **Call `checkDecodeDimensions(width, height, "NAME")` before allocating.**
  A 20-byte file can claim to be 60000 pixels wide.
- **Then check that the file is long enough** for that many pixels, where the
  format allows it. The QOI decoder shows how.
- **Raise `CodecError`** with a short message for anything wrong. The client
  sees it: "could not decode myformat input: file is truncated".

## Output settings

`settings` is the `settings` object of the request, or what `--quality` and
`--set` gave on the command line. It can be nil. Read it with a default:

```nim
let quality = clampInt(settingInt(settings, "quality", 80), 0, 100)
let lossless = settingBool(settings, "lossless", false)
```

There are also `settingFloat`, `settingString` and `settingThreads`. Use
`quality` with 0 to 100 if your format has anything like it. Raise
`ValueError` for a value you cannot accept. Resizing has already happened.

## Using a C or C++ library

**A few C files:** put them in the folder and compile them with the format.

```nim
{.compile: "tiny.c".}
proc tinyDecode(data: ptr uint8; size: csize_t): cint {.importc: "tiny_decode".}
```

**A library with its own build:** add it as a submodule, so that the version is
fixed, and describe the build in `extensions/myformat/build.sh`:

```sh
git submodule add https://github.com/example/libfoo extensions/myformat/libfoo
```

```sh
# extensions/myformat/build.sh
sources="libfoo"             # beside this file, or in vendor/
licenses="libfoo/COPYING"    # added to THIRD_PARTY_NOTICES.txt

build() {
  cmake_install libfoo -DFOO_BUILD_TOOLS=OFF -DFOO_BUILD_TESTS=OFF
}
```

`./build.sh deps ext-myformat` builds it, and rebuilds it when its sources or
this file change. Then link it in `codec.nim`:

```nim
import std/os
import pixerver2/codecapi

const Prefix = VendorBuildDir / "ext-myformat"
{.passC: "-I" & Prefix / "include".}
{.passL: Prefix / "lib" / "libfoo.a".}

proc fooDecode(data: ptr uint8; size: csize_t): cint {.importc: "foo_decode", header: "foo.h".}
```

Good to know:

- `cmake_install` builds a static release library and installs it into
  `$PREFIX`. For other build systems, write the commands yourself; they can
  use `$HERE` (this folder), `$PREFIX`, `$BUILD`, `$JOBS`, `$CC`, `$CXX` and
  `$AR`. The recipes in [`scripts/deps/`](https://github.com/flippedoffbit/pixerver2/tree/main/scripts/deps) have the same form.
- To use a library pixerver2 already builds, name it: `needs="zlib"`.
- Link static libraries only (`.a`), or the container image cannot be built.
  C++ libraries also need `{.passL: "-lstdc++".}` on Linux, `-lc++` on macOS.
- Free what the library allocates in a `finally` block.
- C code that reports errors with `longjmp` must not jump over Nim code. Write
  a small C function around it, as
  [`pngbridge.c`](https://github.com/flippedoffbit/pixerver2/blob/main/src/pixerver2/imagecodecs/pngbridge.c) does.
- Check the library's license. Everything is linked into one binary, which
  makes GPL and LGPL libraries a decision for whoever distributes it.
- Run `./build.sh notices` and commit the result.

## Files that are not images

`decode` only has to return pixels. A read-only type can render an SVG, the
first page of a PDF, a camera raw file or a frame of a video. Leave out
`encode`, choose a sensible size, and give `sniff` something reliable to look
for. If the file has no fixed signature, leave out `sniff` too; the upload's
file name or MIME type is then used.

Two warnings: such libraries are large, and they have a long history of
security problems. They run inside the service, with its access to your
tenants' credentials.

## Testing

`./build.sh test codecs` runs these checks on every format:

- written files are recognized, read back and keep their size and color;
- odd sizes, padded rows, transparency and 16-bit images work;
- more than 100 truncated and corrupted files are refused without a crash;
- files in `extensions/myformat/samples/` are read, whole and damaged. Add a
  few small ones made by another program. For a read-only type this is the
  only way it gets tested.

Your own tests go in `extensions/myformat/test_myformat.nim`;
`./build.sh test` runs them with the rest. Also compare with another program
that knows the format: a decoder and an encoder with the same mistake agree
with each other.

If `decode` uses `copyMem` or C, run the tests with the address sanitizer
once. It catches reads past the end that go unnoticed otherwise:

```sh
nim c -r --path:src -d:useMalloc --passC:-fsanitize=address --passL:-fsanitize=address \
  -o:build/tests/asan tests/test_codecs.nim
```

## Limits

- One picture per file. Animations and further pages are not supported.
- `decode` gets no settings, so a client cannot choose, say, a page.
- Formats are compiled in. There are no plugins loaded at run time, because
  the container image has nothing that could load them.
