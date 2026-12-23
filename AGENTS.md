# AGENTS.md

Guidance for coding agents and people working in this repository.

## What this is

`pixerver2` is a multi-tenant image conversion service and command line
converter in Nim, shipped as one static binary. Its main promise is that
anyone can add a codec or file type as a folder in `extensions/`.

Read next, depending on the task:

- a new format: `docs/adding-a-format.md` and `extensions/qoi/codec.nim`
- how the parts fit together: `docs/architecture.md`
- the build: `docs/building.md`

## Commands

```sh
./build.sh doctor          # what is missing, in words
./build.sh                 # fetch, build libraries, build build/pixerver2
./build.sh deps            # native libraries only; quick when up to date
./build.sh release         # the binary only
./build.sh test codecs     # one suite: tests/test_codecs.nim
./build.sh test            # everything; needed before finishing a change
./build.sh new NAME        # start a format
./build.sh notices         # after changing vendor/ or a library in extensions/
```

The first library build takes minutes; let it finish. Use `./build.sh test`
rather than `nim c -r`, which can miss a newly added format.

## Task: add a format

1. `./build.sh new NAME`. Do not start from an empty file.
2. Edit only `extensions/NAME/`. Nothing has to be registered. If you find
   yourself changing `src/` to support one format, stop: the contract in
   `docs/adding-a-format.md` probably covers it.
3. Import only `pixerver2/codecapi` and the standard library.
4. In `decode`, check every length before reading, call
   `checkDecodeDimensions` before allocating, and raise `CodecError`. An index
   out of range is a `Defect` and ends a worker thread.
5. In `encode`, go through `image.rowOffset(y)`; rows can be padded.
6. C libraries: a static build described in `extensions/NAME/build.sh`, with
   `licenses` set. Never a system library.
7. `./build.sh test codecs` must pass. Do not loosen `tests/test_codecs.nim`
   to get there.
8. Compare with an independent program in both directions, for example
   ImageMagick or ffmpeg. If none is available, say that this was not done.
9. Say in the format's module comment what it cannot store, such as color
   profiles or transparency.

## Rules for the code

- Nim 2.2.10 or newer. Handlers and middleware are
  `proc ... {.async, gcsafe.}`.
- Use the `Context` helpers for requests and responses (`json`, `text`,
  `badRequest`, `tooLarge`, `header`, `query`, `field`, `file`). Values stored
  in a context are `ref object of RootObj`.
- Code outside `imagecodecs/` must not name a particular format. Ask the
  registry (`canEncode`, `codecMime`, `outputNames`).
- Native libraries are git submodules, built statically by a recipe in
  `scripts/deps/`. Do not edit anything in `vendor/`, and do not add a
  dependency on a system library: the container image is empty.
- `build.sh` and the recipes are POSIX sh. They run in dash, in BusyBox and in
  the macOS shell.
- Outbound connections go through `httpout` or `curl`, which enforce the
  network policy.
- Keep the programs in `examples/` working; they document the web toolkit.
- Hardware encoding (`imagecodecs/hardware.nim`) is experimental. Do not describe
  an encoder as working unless it was run on that hardware.

## Tests

- HTTP parsing: `tests/test1.nim` and `tests/test_server.nim`.
- Service behavior: `tests/test_service.nim` (in-process) and
  `tests/test_daemon.nim` (the real binary). Shared fakes are in
  `tests/fakes.nim` and `tests/ftpfake.nim`.
- GitHub runners are for releases. `.github/workflows/test.yml` only runs when code
  lands on `main`, for the badge. Do not add triggers for pull requests; run the
  tests locally.
- Run the closest suite first, then everything. Report failures as they are.

## Repository hygiene

- Do not commit anything from `build/`, or binaries.
- Do not run destructive cleanup commands without asking.
- Documentation lives in `docs/`. Change it together with the behavior.
- `docs/examples.md` has only commands that were run. Run what you add. Keep the
  facts and limits in `docs/llms.txt`, which other AI agents read, up to date.
- `docs/` is also the website, built by Jekyll. A new guide needs a title and a
  description in `docs/_config.yml` and a link in `docs/_layouts/default.html`.
  Link to files outside `docs/` with their full GitHub address.
- `docs/index.html` generates download and build commands. Update it when an option of
  `build.sh` changes; it must stay one file without dependencies.
