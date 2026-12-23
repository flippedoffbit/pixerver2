# AGENTS.md

Guidance for coding agents working in this repository.

## Project Overview

`pixerver2` is a Nim web server/router package. The public entry point is
`src/pixerver2.nim`, which re-exports the package modules and starts the image
service (`pixerver2/service`) under `when isMainModule`. The router/middleware
demo lives in `examples/demo.nim`.

Core modules live in `src/pixerver2/`:

- `server.nim`: HTTP reader (limits, timeouts), connections and dispatch; bodies
  are read after the middlewares, right before the route handler
- `router.nim`: route registration, groups, params, middleware chaining
- `context.nim`: request/response helpers, body/form parsing, context values
- `multipart.nim`: multipart parser and upload support
- `types.nim`: shared types and exceptions
- `cli.nim`: the `convert` subcommand, on the same `pipeline` steps as jobs
- service layer: `service`, `api`, `tenants`, `spec`, `jobs`, `pipeline`,
  `storage` + `backends/`, `netpolicy`, `httpout`, `crypto` (see README.md)

Tests live in `tests/`.

## Build And Test

Use the project-local commands where possible:

- `nimble test` to run the test suite
- `nimble build` to build the package binary
- `nim c -r --path:src src/pixerver2.nim` to run the service locally
- `make codecs` to build the vendored static native libraries (image codecs,
  OpenSSL, libcurl/libssh2 and SQLite); all builds, including `nimble test`,
  link them
- `make release` for an optimized local binary, `make static` for a fully static
  Linux (musl) binary, `make image` to build the scratch container image
- `HEIC=0` on any make target leaves out libheif/libde265 (Nim define
  `pixerverNoHeic`); the container image is built that way by default
- `make notices` regenerates `THIRD_PARTY_NOTICES.txt`; run it after adding or
  updating anything in `vendor/`
- `config.nims` enables HTTPS by statically linking the vendored OpenSSL

The `vendor/` and `build/` directories can be large or generated. Avoid editing
vendored sources or generated build outputs unless the task explicitly requires
that.

## Coding Notes

- Keep Nim code idiomatic and compatible with the version declared in
  `pixerver2.nimble` (`nim >= 2.2.10`).
- Preserve the async style used by handlers and middleware:
  `proc ... {.async, gcsafe.}` where existing APIs require it.
- Context values are stored as `RootRef`; values intended for typed retrieval
  should be `ref object of RootObj`.
- Prefer existing helpers on `Context` for responses and request access
  (`json`, `text`, `html`, `badRequest`, `tooLarge`, `header`, `query`,
  `field`, `file`, and related helpers).
- Keep route and middleware behavior aligned with the demo in
  `examples/demo.nim`; it doubles as a usage example.
- For parser changes, add focused tests in `tests/test1.nim` or split tests only
  when a new file improves clarity.
- Service behavior is covered in-process by `tests/test_service.nim` and
  against the real binary by `tests/test_daemon.nim`; shared fakes live in
  `tests/fakes.nim` and `tests/ftpfake.nim`.

## Repository Hygiene

- Do not commit generated binaries or build artifacts from `build/` or the root
  `pixerver2` binary unless explicitly requested.
- Do not run destructive cleanup commands without confirming intent.
- Before finishing a behavior change, run the narrow relevant tests first, then
  `nimble test` when feasible.
