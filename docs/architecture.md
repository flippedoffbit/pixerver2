# Architecture

## Life of a request

1. **`server`** reads the request head, with limits on size and time.
2. **`api`** checks the upload token before any of the body is read:
   **`uploadtoken`** reads it, and its signature has to match a signing secret of
   the tenant that the request names (**`tenants`**). It must not have expired or
   been used. Then the upload is taken. The request is the rest of the token.
3. **`spec`** turns the request into a plan and rejects mistakes with 400:
   unknown formats, backends, resolutions and keys. The token is then still unused.
4. **`jobs`** saves the request in the database and the upload beside it, queues
   the plan for a worker thread and answers 202. Splitting the form and writing the
   upload happen on two upload threads, so a big upload holds up nobody else.
5. **`pipeline`** decodes once, turns the image upright, and for every output
   crops and rotates, resizes, draws watermarks and encodes.
6. **`storage`** hands each file to its backends. A failed write affects only
   that destination.
7. **`jobs`** records the result and sends the callback, with retries. A job
   leaves the queue, and its upload is deleted, only once the result is in the
   database; when the database refuses it, saving is tried again every second.
   At most two callbacks of one tenant are under way at a time, so an address
   that never answers holds up nobody else's.

`pixerver2 convert` uses step 5 directly.

## Source layout

| Path | |
|---|---|
| `src/pixerver2/server`, `router`, `context`, `multipart` | HTTP layer |
| `src/pixerver2/service`, `api`, `tenants`, `uploadtoken`, `spec`, `jobs`, `statedb` | the service |
| `src/pixerver2/setup`, `control`, `logging` | the settings file, `init`, `dev`, `systemd` and `backup`; the commands that talk to a running service, and `doctor`; log lines as text or JSON |
| `docs/install.sh`, `scripts/deb.sh`, `scripts/formula.sh` | the installer, which the website serves and `pixerver2 update` carries; the Debian package of a release; the Homebrew formula in `Formula/` |
| `src/pixerver2/fastcgi` | the FastCGI records that `server` speaks instead of HTTP when asked to |
| `deploy/` | files for nginx, Caddy, Docker Compose and systemd, run by `scripts/deploy-test.sh` |
| `src/pixerver2/pipeline`, `imageops`, `rawimage` | pixels |
| `src/pixerver2/imagecodecs` | the format registry |
| `src/pixerver2/imagecodecs/` | built-in formats, one file each, ending in a `CodecDef` |
| `src/pixerver2/imagecodecs/hardware` | experimental AV1 encoding through an installed ffmpeg |
| `src/pixerver2/codecs/` | raw C bindings of the built-in formats |
| `src/pixerver2/codecapi` | what extensions import |
| `src/pixerver2/storage`, `backends/` | storage |
| `src/pixerver2/netpolicy`, `httpout`, `curl`, `crypto` | outbound connections |
| `src/pixerver2/cli` | the `convert` and `formats` commands |
| `extensions/` | added formats |
| `vendor/`, `scripts/deps/` | native libraries and how to build them |
| `examples/` | [using only the web toolkit](#examples) |

## Formats

`imagecodecs/extensions` lists the folders in `extensions/` while compiling and
imports each `codec.nim`. `imagecodecs` puts those after the built-in formats
in one constant table and checks it for clashes. The rest of the program only
uses that table (`sniffCodec`, `parseCodec`, `decode`, `encode`), and the
built-in formats have no privileges that an added one lacks. Being constant,
the table can be used from every worker thread without locks.

## Examples

The HTTP server, router and upload handling work without the image service.

- `examples/demo.nim`: routes, middleware, forms and JSON.
- `examples/tokenserver.nim`: what a tenant's backend does. It issues upload
  tokens over HTTP on a Unix socket: a base token, which is the request, plus the
  name and the expiry of one upload, signed. There is no port; only programs of
  the same user can connect.
- `examples/browser/`: `upload.js`, which uploads from a web page with progress and
  waits for the result, a page that uses it, and `selftest.html`, which a headless
  browser runs.
- `examples/csvcheck.nim` (experimental): checks uploaded CSV files and lists the
  problems by line. It can require a token from the token server.

```sh
export TOKEN_SECRET=$(openssl rand -hex 32)   # for pixerver2: a signing secret of the tenant
export BASE_TOKEN=basetoken.json              # the request that every token carries
nim c -r examples/tokenserver.nim     # in one terminal
nim c -r examples/csvcheck.nim        # in another, with the same TOKEN_SECRET

curl --unix-socket token.sock http://local/tokens -d '{"id": "avatar-42", "minutes": 10}'
curl -H "Authorization: Bearer $TOKEN" -F file=@people.csv \
  'http://127.0.0.1:8090/check?require=email'
```

The image service accepts these tokens when `TOKEN_SECRET` is one of the tenant's
[signing secrets](configuration.md#tenants) and the keys that the base token names
exist. `basetoken.json` is the owner's sketch of a request; its key names are
placeholders.

## Tests

`./build.sh test` runs every suite:

- `test_codecs`: the rules for every format, including added ones.
- `test1`, `test_imageops`, `test_signing`, `test_crypto_net`, `test_tenants`,
  `test_statedb`: unit tests, including the AWS SigV4 documentation vectors and
  network policy edge cases.
- `test_server`: the HTTP reader over raw sockets: size limits, chunked bodies,
  authentication before upload, malformed requests and timeouts.
- `test_color`: ICC profiles and orientation through every codec, and watermark
  placement.
- `test_service`: the app in-process over real HTTP, with fake S3/Azure/HTTP
  stores, a fake FTP server with explicit TLS, HTTPS callbacks with a trusted
  and an untrusted certificate, retries, tenant isolation and the state
  database.
- `test_hardware`: hardware encoding with a stand-in for ffmpeg that fails, hangs
  and sends nonsense, and with a real one when installed.
- `test_fastcgi`: FastCGI over raw records: bodies in pieces, refusal before the
  body, kept connections, other roles, and peers that send nonsense.
- `test_examples`: the token server and the CSV checker.
- `test_queue`: what happens to jobs, uploads and callbacks after a restart.
- `test_sftp`: the SFTP backend against a throwaway OpenSSH server on
  127.0.0.1 with key-only login. Skipped when `sshd` isn't installed.
- `test_daemon`: a black-box test of the real binary. It builds
  `src/pixerver2.nim` and runs it as its own process, configured only through
  environment variables. It then covers:
  - one job reaching every backend, and the callback;
  - EXIF orientation;
  - SIGTERM, then a restart on the same database;
  - SIGKILL with eight unfinished jobs, which all finish after a restart;
  - the private-network refusal when `PIXERVER_ALLOW_PRIVATE_NETWORKS` is off;
  - `pixerver2 convert`;
  - FastCGI on a Unix socket from onboarding to the stored file, a listening
    socket handed over as standard input, and HTTP on a Unix socket.

`scripts/dev.sh test` runs the suites on a Linux machine over SSH, from your own
working tree. `scripts/dev.sh help` explains the setup.

`scripts/deploy-test.sh IMAGE` runs the files in `deploy/` on such a host: the
service behind real nginx and Caddy, over HTTP and over FastCGI, with uploads
through each. [Deploying](deploying.md#what-was-tested) lists what it checks.

`scripts/image-test.sh IMAGE` tests a built container image on any Linux host
with Docker: a locked-down run, conversions, outbound HTTPS, the
private-network refusal and a restart. It removes everything it creates.

