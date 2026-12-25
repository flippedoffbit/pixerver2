# AGENTS.md

Guidance for coding agents and people working in this repository.

## What this is

`pixerver2` is an open source image upload pipeline that small developers host
themselves, and a command line converter, in Nim, shipped as one static binary.
A tenant's users upload straight to it with a token that the tenant's backend
signed; it converts, writes to the tenant's storage and reports. It runs behind
a web server with HTTPS, speaking HTTP or FastCGI to it, and never serves files
itself. Its main promise is that anyone can add a codec or file type as a folder
in `extensions/`.

Read next, depending on the task:

- a new format: `docs/adding-a-format.md` and `extensions/qoi/codec.nim`
- how the parts fit together: `docs/architecture.md`
- running it behind a web server: `docs/deploying.md` and `deploy/`
- the build: `docs/building.md`
- what a job request is meant to be: `basetoken.json`, the owner's own example of
  a base token. The request is a signed contract: a tenant's backend adds the
  name and expiry of one upload and signs it (`uploadtoken.nim`), and the tenant's
  user uploads with that, directly. It shows the intent: named storage, sizes and edits, settings and secrets only by
  key name, the original kept in private storage, and a callback. Sizes and
  destinations are chosen per output on purpose: every format and size can go to
  the storage that suits it, such as the original to cold archive storage and
  thumbnails straight to the CDN's bucket. Don't merge them into one shared list.
  The service only writes: it never serves or reads back stored files, so don't
  add downloads, resizing by URL or reprocessing of stored originals. Serving is
  the storage's, a CDN's or the web server's job; `deploy/` shows the last one. New request
  features should fit it. Its key names are placeholders. Don't delete or
  "clean up" this file.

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
scripts/deploy-test.sh IMAGE   # after changing deploy/: real nginx and Caddy, needs Docker
```

The first library build takes minutes; let it finish. Use `./build.sh test`
rather than `nim c -r`, which can miss a newly added format.

When `git config pixerver.devhost` names a machine, build and test there with
`scripts/dev.sh test [SUITE]`. It copies the working tree over SSH and runs in a
container without network access and with limits, because that machine is shared:
don't run builds or tests on it any other way. macOS-only work still runs locally.

## Task: add a format

1. `./build.sh new NAME`. Do not start from an empty file.
2. Edit only `extensions/NAME/`. Nothing has to be registered. If you find
   yourself changing `src/` to support one format, stop: the contract in
   `docs/adding-a-format.md` probably covers it.
3. Import only `pixerver2/codecapi` and the standard library.
4. In `decode`, check every length before reading, call
   `checkDecodeDimensions` before allocating, and raise `CodecError`. An index
   out of range is a `Defect`: in the service it fails the whole job with
   "internal error", and in the command line converter it ends the program.
5. In `encode`, go through `image.rowOffset(y)`; rows can be padded.
6. C libraries: a static build described in `extensions/NAME/build.sh`, with
   `licenses` set. Never a system library.
7. `./build.sh test codecs` must pass. Do not loosen `tests/test_codecs.nim`
   to get there.
8. Compare with an independent program in both directions, for example
   ImageMagick or ffmpeg. If none is available, say that this was not done.
9. Say in the format's module comment what it cannot store, such as color
   profiles or transparency.

## Who may do what

Three credentials, each for one purpose. Don't merge them, let one stand in for
another, or add a fourth:

- the admin token: the operator onboards tenants and issues their tenant tokens;
- a tenant token: the tenant's backend sets its signing secrets, limits and keys,
  and reads all of its jobs. Only its SHA-256 is stored;
- an upload token: signed by the tenant's backend, for one upload by its user.
  Its `jti` is the tenant's own name for the upload: usable once, the start of the
  stored files' names, and what the tenant polls by. It is the only way to upload,
  and it reads only its own job. It never changes one: cancel, retry, resend and
  delete are the tenant token's.

Every route is listed by credential in `docs/api.md` and at the top of `api.nim`. A new
route goes into both, into `docs/llms.txt`, and gets a test that the other two
credentials are refused.

The file goes from the user straight to the service; only the signing happens on
the tenant's backend.

## Rules for the code

- Nim 2.2.10 or newer. Handlers and middleware are
  `proc ... {.async, gcsafe.}`.
- No `await` inside a try/except, neither in its body nor in a handler: Nim 2.2
  never frees what such a statement catches, and the server loses memory with
  every failed request. Catch in code that does not wait and answer after the
  try statement, or wait with `yield` and look at the future, as `server.nim`
  does. try/finally is fine. `tests/test_asyncleak.nim` checks `src/` and
  `examples/`.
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
- The server thread only reads requests, answers and keeps the job table. Anything
  that takes time with size (converting, splitting forms, writing uploads, sending
  files or callbacks) runs on the worker, upload or callback threads in `jobs.nim`.
- Settings of a backend or format use the names, structure and values of its own
  official documentation: `storageClass` for S3, `accessTier` for Azure. Don't invent
  common names across them or translate between them: an infrastructure expert
  should recognize a config at once and find each setting in the provider's docs.
- Outbound connections go through `httpout` or `curl`, which enforce the
  network policy.
- Keep the programs in `examples/` working; they document the web toolkit.
- The files in `deploy/` are what people copy. After changing one, or how the
  service listens, run `scripts/deploy-test.sh IMAGE` on a Linux machine with Docker.
  Don't describe a web server setup in the docs that was not run.
- The commands of the program (`setup.nim`, `control.nim`) are a second way to the
  same API, not another one: a command calls a route with one of the three
  credentials. A new command goes into `Usage` in `service.nim`, the table in
  `docs/configuration.md` and `docs/llms.txt`. `deploy/systemd/pixerver2.service` is
  the output of `pixerver2 systemd`; change the generator, and a test compares them.
- `docs/install.sh` is the installer: the website serves it and the program carries
  it for `pixerver2 update`. It is POSIX sh, changes nothing that is there except the
  program, and stays inside `main`, so that a download that was cut off runs nothing.
  After a release, `scripts/formula.sh VERSION` rewrites `Formula/pixerver2.rb`.
- Log with `logInfo`, `logWarning` and `logError` of `logging.nim`, not `echo`, so
  that `PIXERVER_LOG_FORMAT=json` holds for every line.
- HTTP and FastCGI end in the same router (`server.nim`). A route or check must
  not depend on which one a request came by.
- Hardware encoding (`imagecodecs/hardware.nim`) is experimental. Do not describe
  an encoder as working unless it was run on that hardware.

## Tests

- HTTP parsing: `tests/test1.nim` and `tests/test_server.nim`; FastCGI:
  `tests/test_fastcgi.nim`. A check on how requests are read belongs in both.
- Service behavior: `tests/test_service.nim` (in-process) and
  `tests/test_daemon.nim` (the real binary). Shared fakes are in
  `tests/fakes.nim` and `tests/ftpfake.nim`.
- GitHub runners are for releases only: a `v*` tag builds, tests and publishes.
  Nothing else starts a workflow. `.github/workflows/test.yml` runs only when
  someone starts it by hand; do not add triggers for pushes or pull requests to
  any workflow. Run the tests locally or on the dev host.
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
- `docs/index.html` is the landing page and generates download and build commands.
  Update it when an option of `build.sh` changes; it must stay one file without
  dependencies. Its code samples are copies from `docs/examples.md` and `docs/api.md`:
  change them together. The look of the guides is `docs/_layouts/default.html`; both
  files carry the same colors and header, so change those in both.
