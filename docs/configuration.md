# Configuration

The service is configured with environment variables. Tenants, their tokens
and their storage settings are managed through the admin API.

## Environment variables

| Variable | Default | Meaning |
|---|---|---|
| `PIXERVER_HOST` | `0.0.0.0` | listen address |
| `PIXERVER_PORT` | `8080` | listen port |
| `PIXERVER_DATA_DIR` | `./data` (`/data` in the image) | root of the directory backend |
| `PIXERVER_ADMIN_TOKEN` | unset | enables `/admin/v1` (at least 24 characters) |
| `PIXERVER_STATE_DB` | `<data dir>/pixerver.db` | SQLite database for tenants, keys, jobs and the queue; `off` keeps everything in memory, and a restart loses it |
| `PIXERVER_TENANTS_FILE` | unset | JSON file that seeds an empty state database (or the in-memory store) |
| `PIXERVER_WORKERS` | CPU count | processing threads |
| `PIXERVER_MAX_UPLOAD_MB` | `100` | largest accepted upload, also for chunked requests |
| `PIXERVER_MAX_PENDING_JOBS` | `1000` | queued and running jobs before 503 |
| `PIXERVER_MAX_PENDING_PER_TENANT` | half of the above | the same for one tenant, so that nobody can fill the queue; with a single tenant, set it to the same number |
| `PIXERVER_MAX_IMAGE_MEGAPIXELS` | `128` | largest image that is read, up to 268. Decoding takes about 4 MB of memory per megapixel and worker, more for some formats. Raise it for photos from 200-megapixel phones |
| `PIXERVER_JOB_RETENTION_DAYS` | `1` | days until the report of a finished job is deleted |
| `PIXERVER_KEEP_ORIGINALS` | `true` | keep every upload in a private folder; `false` keeps them only when a request asks for it |
| `PIXERVER_JOB_RETRY_MIN` | `1,5,30` | minutes to wait before each new attempt when an output could not be stored or a callback was not delivered; `off` for none |
| `PIXERVER_HARDWARE_ENCODER` | `off` | [experimental](#hardware-encoding-experimental): `nvenc`, `qsv`, `vaapi` or `amf` |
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
- Jobs that were queued or running when the service stopped, even by a crash,
  run again from the start under the same id. Callbacks that were not
  delivered are sent again.
- A job is accepted (202) only after its upload and request are on the disk, so
  it survives a crash or a power cut. When they cannot be saved, the answer is 503.
- The upload waits in `pixerver.db.uploads/`, readable only by the service. It is
  deleted when the job is done and its callback was delivered or given up. Leave room for twice
  `PIXERVER_MAX_PENDING_JOBS` uploads: queued jobs, and jobs waiting for a retry.
- When an output could not be stored, the job is tried again after
  `PIXERVER_JOB_RETRY_MIN`, for the missing writes only. The retry queue is in the
  database with the number of attempts and the last and next time, so a restart
  neither loses nor hurries a retry. A broken image or a
  refused address is not tried again. This needs the state database.
- The report stays in the database for `PIXERVER_JOB_RETENTION_DAYS`, readable
  with the tenant's token, also when its callback could not be delivered.
- A resumed job uses the tenant's current keys. If the service crashes three times
  while a job is running, the job is reported as failed instead of tried again.
  Stopping it with SIGTERM, as `docker stop` does, doesn't count.
- Tenants take turns: a job of one tenant doesn't wait until the long queue of another
  is empty.
- A power cut can lose the last moments of progress; that work is then repeated.

Originals without a [backend of their own](api.md#originals) are kept in
`<data dir>/originals/<tenant>/`, readable only by the service's user. The service
never reads or deletes them, also not when the tenant is removed, so watch the disk. On the same
volume as the state database, keeping one takes no second write.

The in-memory copy serves requests, so run a single replica per database; a
second service on the same database refuses to start. To use several, give each
its own database and route each tenant to a fixed one.

## Hardware encoding (experimental)

> **Untested.** Nobody has run this on real graphics hardware yet. If you have
> some, please try it and [report the result](https://github.com/flippedoffbit/pixerver2/issues),
> good or bad.

AVIF files can be encoded by a graphics card that has an AV1 encoder. pixerver2
does this through an `ffmpeg` that you install yourself, because a static
program cannot load graphics drivers.

| Value | Hardware |
|---|---|
| `nvenc` | NVIDIA RTX 40 series or newer |
| `qsv` | Intel Arc or Core Ultra |
| `vaapi` | AMD and Intel on Linux, through `/dev/dri/renderD128` |
| `amf` | AMD Radeon RX 7000 series or newer |

Try all of them, then use one:

```sh
pixerver2 hardware
PIXERVER_HARDWARE_ENCODER=vaapi pixerver2 convert photo.jpg photo.avif
```

- **Used for** opaque 8-bit images with even sides of 256 to 8192 pixels, and
  the default `pixelFormat`. Everything else, and every failure, goes to the
  built-in encoder. The first failure is printed.
- **Quality:** `quality` works, but the files differ from the built-in encoder's
  and are usually larger. `speed` and `effort` have no effect.
- **Not in the container image,** which has no ffmpeg. Run the program directly
  on the computer with the graphics card.
- **Not on Macs:** ffmpeg has no AV1 encoder for Apple's hardware.
- `PIXERVER_FFMPEG` names another ffmpeg, and `PIXERVER_VAAPI_DEVICE` another
  device.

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
