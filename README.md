# pixerver2

A multi-tenant image conversion service in Nim. Clients upload one image
with a JSON request; the service decodes it, applies EXIF orientation and
transformers, renders every requested resolution in every requested format,
and writes the results to the tenant's storage backends. Jobs are
asynchronous: poll for the result or receive a callback.

It ships as **one fully static binary**: every codec, TLS included, comes
from vendored sources in `vendor/`. The container image is `FROM scratch`.

| | |
|---|---|
| Input | JPEG, PNG, WebP, AVIF, JPEG XL, and HEIF/HEIC [if built in](#license) (detected by content) |
| Output | JPEG, PNG, WebP, AVIF, JPEG XL |
| Storage | local directory, HTTP endpoint, S3 and S3-compatible APIs, GCS, Azure Blob, FTP/FTPS, SFTP |
| Transformers | crop, rotate, watermark |

## Build and run

```sh
git submodule update --init --recursive
make codecs          # build the vendored static libraries once (build/vendor)
nimble test
make release         # ./pixerver2, optimized
make static          # fully static Linux (musl) binary
make image           # scratch container image (docker build), without HEIC input
make image HEIC=1    # the same with HEIC input

PIXERVER_ADMIN_TOKEN=$(openssl rand -hex 24) ./pixerver2
```

### Command line

The same binary converts files directly, without a server or any setup:

```sh
pixerver2 convert photo.jpg photo.avif photo.webp --width 1600 --quality 70
pixerver2 convert in.jpg thumb.jpg --width 200 --height 200 --fit cover
pixerver2 convert in.png out.jxl --set lossless=true
cat in.jpg | pixerver2 convert - - --format webp > out.webp
```

The output format comes from the file extension. `pixerver2 convert --help`
lists every option (crop, rotate, flip, watermark, color profile and more).
It exits 0 on success, 1 when a file could not be converted and 2 for bad
arguments. From the container image, mount a directory:

```sh
docker run --rm -u "$(id -u):$(id -g)" -v "$PWD:/work" pixerver2 convert /work/in.jpg /work/out.avif
```

### Environment

| Variable | Default | Meaning |
|---|---|---|
| `PIXERVER_HOST` | `0.0.0.0` | listen address |
| `PIXERVER_PORT` | `8080` | listen port |
| `PIXERVER_DATA_DIR` | `./data` (`/data` in the image) | root of the directory backend |
| `PIXERVER_ADMIN_TOKEN` | unset | enables `/admin/v1` (at least 24 characters) |
| `PIXERVER_STATE_DB` | `<data dir>/pixerver.db` | SQLite database for tenants, keys and job records; `off` keeps everything in memory |
| `PIXERVER_TENANTS_FILE` | unset | JSON file that seeds an empty state database (or the in-memory store) |
| `PIXERVER_WORKERS` | CPU count | processing threads |
| `PIXERVER_MAX_UPLOAD_MB` | `100` | largest accepted upload, also for chunked requests |
| `PIXERVER_MAX_PENDING_JOBS` | `1000` | queued and running jobs before 503 |
| `PIXERVER_JOB_RETENTION_MIN` | `1440` | minutes a finished job stays pollable |
| `PIXERVER_ALLOW_PRIVATE_NETWORKS` | `false` | let callbacks and network backends reach loopback and private addresses |
| `SSL_CERT_FILE`, `SSL_CERT_DIR` | the image's CA bundle | trust store for outbound HTTPS |

Tokens are checked before an upload is read. A connection is closed when a
request's headers take longer than 15 seconds or its body pauses for 30.

`pixerver2 healthcheck` exits 0 when `/health` answers, which is useful in
images without a shell. `pixerver2 version` prints the version.

Tenants, keys and job records are kept in an SQLite database. It's the
vendored SQLite, compiled into the binary; the file is created with mode
0600 because it holds tokens and credentials.
- Admin changes are written as they happen, one small WAL transaction each.
- After a restart, finished jobs can still be polled until retention
  expires.
- Jobs that were queued or running, and callbacks not yet delivered, are
  reported as failed with an explanation. Uploads are never stored.

The in-memory copy serves requests, so run a single replica per database,
or route each tenant to a fixed replica.

## Tenants and keys

Each tenant has a bearer token and its own key map. A request refers to
configuration and secrets by key name only, so credentials never travel
with uploads. Key values are strings; JSON objects are stored as JSON text.

```sh
ADMIN="Authorization: Bearer $PIXERVER_ADMIN_TOKEN"
curl -X PUT localhost:8080/admin/v1/tenants/acme -H "$ADMIN" \
  -d '{"token": "acme-token-0123456789abcdefgh", "allowedHosts": ["*.acme.com", "*.amazonaws.com"]}'
curl -X PUT localhost:8080/admin/v1/tenants/acme/keys/s3-public -H "$ADMIN" \
  -d '{"value": {"bucket": "acme-media", "region": "eu-west-1", "prefix": "img"}}'
curl -X PUT localhost:8080/admin/v1/tenants/acme/keys/s3-creds -H "$ADMIN" \
  -d '{"value": {"accessKeyId": "AKIA...", "secretAccessKey": "..."}}'
```

| Route | |
|---|---|
| `PUT /admin/v1/tenants/:tenant` | create the tenant, or rotate its token: `{"token", "allowedHosts"?}`; leaving out `allowedHosts` keeps the current list, `[]` clears it |
| `GET /admin/v1/tenants/:tenant` | allowed hosts and key count |
| `DELETE /admin/v1/tenants/:tenant` | remove the tenant |
| `GET /admin/v1/tenants/:tenant/keys` | key names (never values) |
| `PUT /admin/v1/tenants/:tenant/keys/:key` | `{"value": ...}`, up to 1 MiB |
| `DELETE /admin/v1/tenants/:tenant/keys/:key` | |

`allowedHosts` restricts where callbacks and network backends may connect,
for example `["hooks.acme.com", "*.blob.core.windows.net"]`. An empty list
allows any public host. Regardless of the allowlist, outbound requests never
go to loopback, private, link-local or cloud-metadata addresses (unless
`PIXERVER_ALLOW_PRIVATE_NETWORKS` is set), and they never follow redirects.

The tenants file has the same shape:

```json
{"tenants": {"acme": {"token": "acme-token-0123456789abcdefgh",
                      "allowedHosts": ["*.acme.com"],
                      "keys": {"dir": {"path": "out"}, "cb-token": "secret"}}}}
```

## Jobs

```sh
curl localhost:8080/v1/jobs -H "Authorization: Bearer acme-token-0123456789abcdefgh" \
  -F file=@photo.jpg -F request=@request.json
# 202 {"jobId": "01mahc...", "status": "queued", "statusUrl": "/v1/jobs/01mahc..."}
curl localhost:8080/v1/jobs/01mahc... -H "Authorization: Bearer acme-token-..."
```

A request:

```json
{
  "backends": {
    "s3:public": {"configKey": "s3-public", "credentialsKey": "s3-creds"},
    "directory": {"configKey": "dir"}
  },
  "transformers": {"crop:square": "square-crop", "watermark": "logo"},
  "resolutions": {
    "thumbnail": {"width": 160, "height": 160, "fit": "cover"},
    "large": {"width": 1600}
  },
  "keepOriginal": {"keep": true, "destinationBackend": "directory"},
  "conversionJobs": [
    {"type": "avif", "resolutions": ["thumbnail", "large"],
     "transformers": ["watermark"], "destinationBackends": ["s3:public"],
     "settings": {"quality": 60}},
    {"type": "webp", "name": "square", "resolutions": ["thumbnail"],
     "transformers": ["crop:square"], "destinationBackends": ["s3:public", "directory"]}
  ],
  "callbackUrl": "https://hooks.acme.com/images",
  "callbackCredentialsKey": "cb-token"
}
```

- **Object keys** are `{jobId}/{name}/{resolution}.{ext}`. The name defaults
  to the output type; the original goes to `{jobId}/original.{ext}`.
- **Resolutions** take `width` and/or `height` (0 means "derive from the
  aspect ratio"), plus:
  - `fit`: `inside` (default), `cover` or `fill`.
  - `filter`: `lanczos3` (default) or `linear`.
  - `enlarge`: default false.
- **Output settings**, per type:
  - jpeg: `quality`, `subsampling` (444/422/420/gray), `progressive`,
    `optimize`, `background`, `strip`.
  - png: `compressionLevel`, `alpha` (auto/keep/drop), `strip`.
  - webp: `quality`, `lossless`, `method`, `alphaQuality`, `exact`, `strip`.
  - avif: `quality`, `speed`/`effort`, `lossless`, `pixelFormat`,
    `alphaQuality`, `threads`, `strip`.
  - jxl: `quality` or `distance`, `effort`, `lossless`, `threads`, `strip`.

  Every format keeps the source's ICC color profile, so wide-gamut photos
  look right; `strip` leaves it out. `threads` is capped at the CPU count.
- **Transformer settings** live in the referenced key:
  - crop: `{"x", "y", "width", "height"}` or `{"aspectRatio": "1:1"}`.
  - rotate: `{"degrees": 90|180|270, "flip": "horizontal"|"vertical"}`.
  - watermark: `{"image": "<base64>", "position": "bottom-right",
    "opacity": 0.5, "width": 0.2, "margin": 0.02}`. `width` and `margin`
    are fractions of the output size. Watermarks are drawn last, on each
    resized output, so `cover` never crops them away.

The job status, which is also the callback body, reports every write
separately:

```json
{"jobId": "...", "status": "partial",
 "source": {"type": "jpeg", "width": 4032, "height": 3024, "orientation": 6},
 "outputs": [{"job": "avif", "resolution": "large", "width": 1600, "height": 1200,
              "destinations": [{"backend": "s3:public", "key": "...", "status": "stored",
                                "location": "https://acme-media.s3.eu-west-1.amazonaws.com/img/..."}]}],
 "summary": {"succeeded": 5, "failed": 1}}
```

`status` is `queued`, `running`, `succeeded`, `partial` or `failed`.
A callback is a POST with the tenant's `callbackCredentialsKey` value as a
bearer token and an `X-Pixerver-Job` header. It is retried after 1 s, 5 s
and 30 s, and its delivery state appears under `callback` when polling.

## Storage backends

The backend kind is the part of the name before `:`. Each backend reads
its config and credentials from the keys it names.

| Kind | Config | Credentials |
|---|---|---|
| `directory` | `{"path": "sub/dir"}` under `$PIXERVER_DATA_DIR/tenants/<tenant>/` | none |
| `http` | `{"url": "https://host/base/" or ".../{key}", "method": "PUT"/"POST", "headers": {}}` | bearer token string, `{"bearer"}`, `{"basic": {"username", "password"}}` or `{"header", "value"}` |
| `s3` | `{"bucket", "region", "endpoint"?, "pathStyle"?, "prefix"?, "acl"?, "cacheControl"?, "storageClass"?, "publicBaseUrl"?}` | `{"accessKeyId", "secretAccessKey", "sessionToken"?}` |
| `gcs` | same as s3; the endpoint defaults to `storage.googleapis.com` | GCS HMAC key, same shape |
| `azure` | `{"account", "container", "endpoint"?, "prefix"?, "cacheControl"?, "publicBaseUrl"?}` | `{"accountKey"}` (Shared Key) or `{"sasToken"}` |
| `ftp` | `{"host", "port"?, "tls"?: "explicit" (default) / "implicit" / "none", "path"?, "publicBaseUrl"?, "timeoutSeconds"?}` | `{"username", "password"}` |
| `sftp` | `{"host", "port"?, "hostKeySha256", "path"? (home-relative, or absolute with a leading /), "publicBaseUrl"?, "timeoutSeconds"?}` | `{"username", "password"}` or `{"username", "privateKey", "passphrase"?}` |

Set `endpoint` to use S3-compatible stores such as R2, MinIO or Wasabi.
Backend configs are validated when a job is submitted, so mistakes return
400 instead of failing later.

FTP and SFTP go through the vendored libcurl (with libssh2):
- FTP uses TLS unless `"tls": "none"` is set explicitly, and passive mode
  only. The address in the server's PASV reply is ignored.
- SFTP requires the server's host key fingerprint (`ssh-keygen -lf`
  prints it as `SHA256:...`).
- On Linux a private key is passed to libssh2 through an in-memory file
  and never written to disk.
- Every upload goes to a temporary name first and is renamed into place.

All outbound connections (callbacks and every network backend) go through
libcurl and connect only to the addresses the network policy checked.
Environment proxy variables are ignored.

## Testing

`nimble test` runs every suite against the vendored libraries (run `make codecs` first):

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
- `test_sftp`: the SFTP backend against a throwaway OpenSSH server on
  127.0.0.1 with key-only login. Skipped when `sshd` isn't installed.
- `test_daemon`: a black-box test of the real binary. It builds
  `src/pixerver2.nim` and runs it as its own process, configured only through
  environment variables. It then covers:
  - one job reaching every backend, and the callback;
  - EXIF orientation;
  - SIGTERM, then a restart on the same database;
  - the private-network refusal when `PIXERVER_ALLOW_PRIVATE_NETWORKS` is off;
  - `pixerver2 convert`.

`scripts/image-test.sh IMAGE` tests a built container image on any Linux host
with Docker: a locked-down run, conversions, outbound HTTPS, the
private-network refusal and a restart. It removes everything it creates.

On a shared machine, limit the image build's parallel compiles with
`docker build --build-arg JOBS=4 -t pixerver2 .`

## Layout

- `src/pixerver2/`:
  - HTTP layer: `server`, `router`, `context`, `multipart`.
  - Image layer: `imagecodecs` (and `codecs/` raw bindings), `imageops`.
  - Command line: `cli`.
  - Service layer: `service`, `api`, `tenants`, `spec`, `jobs`,
    `pipeline`, `storage` (and `backends/`), `netpolicy`, `httpout`,
    `crypto`.
- `examples/demo.nim`: router and middleware usage.
- `tests/`: unit tests plus end-to-end tests against local fake servers.

## License

pixerver2 is under the [MIT license](LICENSE). Its binaries are statically
linked with other projects' libraries; their licenses are in
[THIRD_PARTY_NOTICES.txt](THIRD_PARTY_NOTICES.txt), which the container image
carries under `/licenses`. Include both files when you pass on a binary.

HEIC input is optional, because it adds two kinds of conditions:

- libheif and libde265 are under the LGPL. If you distribute a binary with
  them, recipients must be able to relink it with their own versions.
- HEVC, the compression inside HEIC, is covered by patents in some countries.

Local builds (`make codecs`, `make release`, `make static`) include HEIC;
add `HEIC=0` to each to leave it out. The container image leaves it out unless
built with `HEIC=1`. Without it, HEIC uploads fail with a clear message.
