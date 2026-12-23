# Building

The [command generator](https://flippedoffbit.github.io/pixerver2/) puts these commands together for you; in a
clone, open `docs/index.html`.

`./build.sh` does everything: it fetches the sources, builds the native
libraries, and builds `build/pixerver2`. Run it again after any change; only
what is out of date is rebuilt.

| Command | |
|---|---|
| `./build.sh doctor` | checks tools, sources, libraries and added formats |
| `./build.sh setup` | fetches the vendored sources |
| `./build.sh deps [LIB...]` | builds the native libraries that are out of date |
| `./build.sh release` | builds `build/pixerver2` |
| `./build.sh static` | the same as one fully static file, on Linux with musl |
| `./build.sh image` | builds the container image |
| `./build.sh test [NAME...]` | runs all tests, or `tests/test_NAME.nim` |
| `./build.sh new NAME` | starts a [new format](adding-a-format.md) |
| `./build.sh notices` | regenerates `THIRD_PARTY_NOTICES.txt` |
| `./build.sh clean` | deletes the compiled libraries |

Options go before the command: `-j N` limits parallel jobs, `--no-heic` and
`--heic` choose HEIC input, `--force` rebuilds libraries that are up to date,
`-v` shows their full output. `make codecs`, `make release` and the other old
targets still work and call the script.

## Requirements

A C and C++ compiler, CMake 3.22, make, Perl and Nim 2.2.10, or newer, and
`nasm` on x86. Perl is only there to configure OpenSSL, whose build system is
written in it. macOS and Linux are supported; Windows is not. No other libraries are needed:
the sources of all of them are git submodules in `vendor/`, each fixed to an
exact version. `setup` fetches them without history, and leaves out the many
nested submodules that are not used.

## Container image

```sh
./build.sh setup
./build.sh image                                  # pixerver2:latest
IMAGE=registry.example.com/pixerver2:1 ./build.sh -j 4 image
```

The build runs inside Docker, so the host needs neither Nim nor a compiler.
It takes 10 to 20 minutes the first time. Editing Nim files or extensions
later only repeats the last steps. The result is one static binary, a CA
bundle and the license texts in an otherwise empty image.
`scripts/image-test.sh IMAGE` tests it on any Linux host with Docker.

Convert files with the image by mounting a directory:

```sh
docker run --rm -u "$(id -u):$(id -g)" -v "$PWD:/work" pixerver2 convert /work/in.jpg /work/out.avif
```

## Ready-made programs

[Releases](https://github.com/flippedoffbit/pixerver2/releases) have programs for Linux (x64 and
arm64, any distribution) and macOS 13 or newer on Apple silicon. They leave out
[HEIC](#heic), so building it yourself is recommended if you need iPhone photos
or your own formats.

- Check a download: `shasum -a 256 -c SHA256SUMS --ignore-missing`
- The macOS program is not notarized by Apple. When you download it with a
  browser, macOS refuses to open it until you run
  `xattr -d com.apple.quarantine pixerver2`. With `curl` this does not happen.

To publish a release, raise `version` in `pixerver2.nimble`, merge that, and
push a tag with the same number, such as `v0.2.0`. The release workflow builds
and tests each program on its own kind of machine and publishes them.

## HEIC

HEIC input is optional because it adds two kinds of conditions:

- libheif and libde265 are under the LGPL. If you distribute a binary with
  them, recipients must be able to relink it with their own versions.
- HEVC, the compression inside HEIC, is covered by patents in some countries.

Local builds include it; `./build.sh --no-heic` leaves it out. Releases and the
container image leave it out; `./build.sh --heic image` includes it, which you want if
people upload iPhone photos. Without it, HEIC files are refused with a clear
message.

## Updating a library

```sh
git -C vendor/libwebp fetch --tags
git -C vendor/libwebp checkout v1.7.0
./build.sh deps && ./build.sh test
./build.sh notices
```

The script sees that the sources changed and rebuilds the library and
everything that uses it. Commit `vendor/libwebp` and the notices together.

Build settings are in `scripts/deps/NAME.sh`, one short file per library.

## When something fails

- **Start with `./build.sh doctor`.**
- A library that fails to build prints the end of its log. The whole log is in
  `build/vendor/.logs/`; `./build.sh -v deps NAME` shows it live.
- After an interrupted build, run the same command again.
- `./build.sh --force deps NAME` rebuilds one library, and the ones it needs,
  from scratch.
- "is empty; run ./build.sh setup" also appears after downloading the source
  as a zip file: GitHub leaves submodules out of those. Clone the repository.
- Out of memory while compiling: use `-j 2`.
