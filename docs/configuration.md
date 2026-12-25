# Configuration

The service is configured with environment variables, which can come from a
[settings file](#the-settings-file). You onboard [tenants](#tenants) through the
admin API or with [the program itself](#commands), and each tenant manages its own
signing secrets and storage settings.

## The settings file

A file of `NAME=value` lines, the form that systemd's `EnvironmentFile` and Docker's
`--env-file` also read. The service and every command look for it in this order and
read the first that is there:

1. `pixerver2 --config FILE ...`
2. the file named in `PIXERVER_CONFIG`
3. `pixerver2.env` in the current folder
4. `/etc/pixerver2.env`, when this user may read it

```sh
# pixerver2.env
PIXERVER_HOST=127.0.0.1
PIXERVER_PORT=8080
PIXERVER_DATA_DIR=/var/lib/pixerver2
PIXERVER_ADMIN_TOKEN=...
```

A variable that is set in the environment wins over the file, so one setting can be
changed for one start. Lines that start with `#` are comments, quotes around a value
are dropped, and a line that is not `NAME=value` stops the start with its line
number. The file takes the names on this page and no others: a line that sets
`PATH`, say, is refused, because the file would then decide which programs get
started. `convert`, `formats`, `hardware` and `update` do not read it at all, so a
file that lies in a folder of pictures has no say when you convert them. `pixerver2 init` writes such a file, readable by you only, since it holds
the admin token. At its start the service says which file it read.

## Environment variables

Every setting is an environment variable, and none is required to start. A number
that cannot be read or is outside its range is refused when the service starts,
with a message that names the variable, instead of being replaced silently.

### Where it listens

| Variable | Default | What it does | Why you would change it |
|---|---|---|---|
| `PIXERVER_HOST` | `0.0.0.0` | address to listen on | set `127.0.0.1` when the web server runs on the same machine, so nothing else reaches the service; keep the default inside a container |
| `PIXERVER_PORT` | `8080` | port to listen on, 1 to 65535 | another program has 8080 |
| `PIXERVER_SOCKET` | unset | path of a Unix socket to listen on instead of host and port | a web server on the same machine: no port to protect, and file permissions decide who connects |
| `PIXERVER_SOCKET_MODE` | `600` | permissions of that socket | `660` when the web server runs as another user that shares a group with the service |
| `PIXERVER_PROTOCOL` | `http` | `fastcgi` speaks [FastCGI](deploying.md#fastcgi) instead of HTTP | your web server is set up for FastCGI programs; both end in the same routes |
| `FCGI_WEB_SERVER_ADDRS` | unset | with FastCGI over TCP: the only addresses that may connect, separated by commas | FastCGI has no login of its own, so name the web server when it is on another machine |

### Where it keeps things

| Variable | Default | What it does | Why you would change it |
|---|---|---|---|
| `PIXERVER_DATA_DIR` | `./data` (`/data` in the image) | folder of the directory backend (`tenants/`), kept originals (`originals/`), the state database and uploads that wait | put it on the disk with room for your files, and mount it as a volume in a container: everything that must survive a restart is here |
| `PIXERVER_STATE_DB` | `<data dir>/pixerver.db` | path of the SQLite database with tenants, keys, jobs and the queue; `off` keeps all of it in memory | another path to keep it on a faster or backed-up disk. `off` only for trying things out: a restart then loses tenants and waiting jobs |
| `PIXERVER_TENANTS_FILE` | unset | JSON file with [tenants](#tenants) that fills an empty state database, or the in-memory store, at the start | set a deployment up from files instead of calls to `/admin/v1`. It is not read again once the database has tenants |
| `PIXERVER_KEEP_ORIGINALS` | `true` | keeps every upload in the private `originals/` folder; `false` keeps one only when its request asks | turn it off when disk space matters more than being able to convert again later, or when uploads must not be retained |
| `PIXERVER_JOB_RETENTION_DAYS` | `1` | days until the report of a finished job is deleted, 0 to 36500 | raise it when your backend polls late or you want a longer record of what failed; the reports are small |
| `PIXERVER_JOB_RETENTION_MIN` | unset | the same in minutes; when set it is used instead of the days | the older name of the setting, still read; useful for a retention under a day |

### Who may use it

| Variable | Default | What it does | Why you would change it |
|---|---|---|---|
| `PIXERVER_ADMIN_TOKEN` | unset | your token as the operator, at least 24 characters. Without it `/admin/v1` does not exist | needed to onboard [tenants](#tenants) over the API. Leave it unset when tenants come from `PIXERVER_TENANTS_FILE` and nobody should change them while it runs |
| `PIXERVER_ALLOW_PRIVATE_NETWORKS` | `false` | lets callbacks and network backends reach loopback and private addresses | only when your storage or callback endpoint is inside your own network, such as MinIO beside the service. It also lets any tenant aim requests at your internal services, so leave it off when tenants are not yourself |
| `SSL_CERT_FILE`, `SSL_CERT_DIR` | the image's CA bundle | certificate authorities trusted for outbound HTTPS and FTPS | a storage or callback endpoint with a certificate from your own authority |

### How much it takes on

| Variable | Default | What it does | Why you would change it |
|---|---|---|---|
| `PIXERVER_WORKERS` | CPU count | threads that convert images, 1 to 1024 | lower it to leave processors and memory for other programs: each worker can hold one decoded image |
| `PIXERVER_MAX_UPLOAD_MB` | `100` | largest accepted upload, 1 to 65536, also for chunked requests. A tenant and an upload token can only lower it. Every request that is not an upload is limited to 1 MB, whatever this says | match what your users send, and set the web server's body limit to the same |
| `PIXERVER_MAX_IMAGE_MEGAPIXELS` | `128` | largest image that is decoded, 1 to 268 | decoding takes about 4 MB of memory per megapixel and worker, more for some formats. Lower it on a small machine; raise it for photos from 200-megapixel phones |
| `PIXERVER_MAX_JPEG_SCANS` | `500` | most scans a progressive JPEG may have, 0 to 65535; `0` allows any number | a small file can make the decoder go over the whole picture once per scan, which ties up a worker. Cameras and editors write about ten, so raise it only if real files of yours are refused |
| `PIXERVER_MAX_PENDING_JOBS` | `1000` | jobs that may wait or run at once, 1 to 10000000; the next upload gets 503 | each waiting job keeps its upload on the disk, so this bounds disk use: leave room for twice this many uploads |
| `PIXERVER_MAX_PENDING_PER_TENANT` | half of the above | the same for one tenant, 1 to 10000000 | stops one tenant from filling the queue for all. With a single tenant, set it to the same number |
| `PIXERVER_JOB_RETRY_MIN` | `1,5,30` | minutes to wait before each new attempt when an output could not be stored or a callback was not delivered, each 0 to 10080; `off` for none | more or longer waits when your storage has long outages; `off` when your backend would rather hear of a failure at once and send the upload again |

### What it tells you

| Variable | Default | What it does | Why you would change it |
|---|---|---|---|
| `PIXERVER_LOG_FORMAT` | `text` | `json` prints every log line as one JSON object with `time`, `level` (`info`, `warning`, `error`) and `message` | a log collector such as Loki, CloudWatch or Datadog that parses JSON and filters by level |

The numbers are in [`GET /admin/v1/metrics`](#metrics-logs-and-backups).

### For the commands

Read by the [commands](#commands) of the program, not by the service.

| Variable | Default | What it does | Why you would change it |
|---|---|---|---|
| `PIXERVER_CONFIG` | unset | the [settings file](#the-settings-file) to read | the file is neither in the current folder nor `/etc/pixerver2.env`, and you don't want to pass `--config` each time |
| `PIXERVER_TENANT` | unset | the tenant that `key` means when `--tenant` is left out | you manage one tenant from this terminal; `init` writes it for the first tenant |
| `PIXERVER_TENANT_TOKEN` | unset | the tenant token that `secret`, `jobs` and `check` use | the same; keep it out of files that others can read |

### Hardware encoding and the token command

| Variable | Default | What it does | Why you would change it |
|---|---|---|---|
| `PIXERVER_HARDWARE_ENCODER` | `off` | [experimental](#hardware-encoding-experimental): `nvenc`, `qsv`, `vaapi` or `amf` encode AVIF on a graphics card through ffmpeg | to try AVIF encoding on a graphics card; untested on real hardware |
| `PIXERVER_FFMPEG` | `ffmpeg` | the ffmpeg program that the hardware encoder starts | your ffmpeg with the encoder is not the first one on the path |
| `PIXERVER_VAAPI_DEVICE` | `/dev/dri/renderD128` | the device for `vaapi` | a machine with more than one graphics device |
| `PIXERVER_SIGNING_SECRET` | unset | read by `pixerver2 token` only: the tenant's signing secret for the upload token it prints | keeps the secret out of the command line and the shell history. The service itself never reads it |

The files in [`deploy/`](deploying.md) use three names of their own, which the
service does not read: `PIXERVER_IMAGE` (the image that `compose.yaml` runs),
`PIXERVER_ADMIN_PORT` (the port on 127.0.0.1 where it publishes the service for
your admin calls) and `PIXERVER_UPSTREAM` (where the Caddyfile finds the service).

Upload tokens are checked before an upload is read. A connection is closed when a
request's headers take longer than 15 seconds, its body pauses for 30, or the body
as a whole arrives slower than 8 KB a second. A tenant token is checked again once
the body is there, so a request that was opened before a token was revoked does
nothing.

`pixerver2 healthcheck` exits 0 when `/health` answers, which is useful in
images without a shell. `pixerver2 version` prints the version.

Tenants, keys and job records are kept in an SQLite database. It's the
vendored SQLite, compiled into the binary; the file is created with mode
0600 because it holds signing secrets and credentials. Tenant tokens are kept
as SHA-256 only.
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
  neither loses nor hurries a retry. When no further attempt can follow, writes
  that were only put off because an earlier one failed are tried once before the
  job is final. A broken image or a
  refused address is not tried again. A write that the storage refused, such as a
  403 for a wrong key or a bucket that does not exist, is tried again on purpose:
  each attempt uses the tenant's keys as they are then, so correcting the key
  completes the job without a new upload. `pixerver2 check --write` finds such a
  mistake before any user does. This needs the state database.
- The report stays in the database for `PIXERVER_JOB_RETENTION_DAYS`, readable
  with the tenant token or the upload token of that job, also when its callback
  could not be delivered.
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

## Commands

The program that runs the service also sets it up and manages it. Each command
talks to the service of this machine, on `PIXERVER_SOCKET` or
`127.0.0.1:PIXERVER_PORT`, with the credential from the settings file or the
environment, and prints what the API answered. The exit code is 0 when it worked,
1 when the service refused, and 2 for wrong usage, a missing credential or a service
that does not answer. `pixerver2 COMMAND --help` explains
each.

| Command | Credential | What it does |
|---|---|---|
| `init [--dir DIR] [--tenant NAME] [--port N]` | none | sets a folder up: `pixerver2.env` with a new admin token, a first tenant with its token, signing secret and a `files` key, and a sample `request.json`. Refuses a folder that is set up already |
| `dev` | none | sets up `./pixerver2-dev`, starts, and prints an upload command with a token that works |
| `systemd [--bin PATH] [--user NAME] [--env FILE] [--socket] [--fastcgi]` | none | prints a systemd unit for this program; `deploy/systemd/pixerver2.service` is its output. Its first lines say what belongs in the settings file, which is where the other commands look for the socket and the data folder |
| `status` | admin token | what `GET /admin/v1/status` says |
| `tenant list`, `add NAME [--host H]`, `show`, `suspend`, `resume`, `remove`, `token`, `revoke` | admin token | onboard and manage tenants; `add` and `token` print a tenant token once |
| `key list`, `set NAME JSON`, `remove NAME` (`--tenant`) | admin token | a tenant's storage settings |
| `secret set ID [SECRET]`, `remove ID` | tenant token | signing secrets |
| `jobs list`, `show ID [--wait N]`, `retry`, `cancel`, `callback`, `forget` | tenant token | the tenant's jobs |
| `check FILE [--upload-id ID] [--write]` | tenant token | what a request would do; with `--write` it [stores a test picture](api.md#check-a-request) and waits for the report |
| `token` | signing secret | signs an upload token, as a tenant's backend does |
| `doctor [--url URL]` | admin token, if set | looks at this setup and says what is wrong |
| `backup FILE` | none; reads the database | a consistent copy of the state database |
| `update [--version X.Y.Z] [--from ARCHIVE]` | none | replaces this program with the latest release, checked against its checksums, through the installer it carries. For a program that the installer put there; a running service keeps the old one until restarted |
| `healthcheck`, `version`, `formats`, `hardware`, `convert` | none | |

## Metrics, logs and backups

`GET /admin/v1/metrics` answers in the text format that Prometheus reads. In the
scrape job, set the metrics path to `/admin/v1/metrics` and the admin token as the
bearer credentials.

| Metric | |
|---|---|
| `pixerver2_jobs_pending`, `pixerver2_jobs_pending_limit` | jobs that wait or run, and `PIXERVER_MAX_PENDING_JOBS`. Near the limit, uploads are about to get 503: add workers or a faster machine |
| `pixerver2_jobs_waiting_for_retry` | jobs between two attempts; a number that stays up means a storage is failing |
| `pixerver2_jobs_total{status}` | ended jobs: `succeeded`, `partial`, `failed` |
| `pixerver2_writes_total{result}` | files of ended jobs: `stored`, `failed` |
| `pixerver2_job_retries_total` | further attempts that were scheduled |
| `pixerver2_callbacks_total{result}` | callbacks: `delivered`, `failed` (given up) |
| `pixerver2_uploads_total`, `pixerver2_upload_bytes_total` | accepted uploads |
| `pixerver2_workers`, `pixerver2_tenants`, `pixerver2_start_time_seconds`, `pixerver2_build_info{version}` | |

Counters start at zero with every start of the service, as Prometheus expects.

`pixerver2 doctor` checks what usually goes wrong: that the settings are found, the
data folder can be written to and has room, the state database is readable by its
owner only, certificate authorities for outbound HTTPS are there, and the service
answers. With `--url https://uploads.example.com` it also asks through your web
server, as a user would: that `/health` answers, that a header of 12 KB gets
through (upload tokens are that large; nginx refuses them unless told otherwise),
and that `/admin/` is closed from where you are. It exits 1 when something has to
be fixed.

`pixerver2 backup FILE` writes a copy of the state database while the service runs:
tenants, their tokens, signing secrets and keys, job reports and the queue, at one
consistent moment. It never replaces a file, and the copy is readable by you only.
Uploads that wait for their job are not in it, and neither are stored files. To
restore, stop the service and put the copy in place of `pixerver.db`.

## Behind HTTPS

Users talk to the service directly, and tokens travel in headers, so it has to
run behind a web server that speaks HTTPS. [Deploying](deploying.md) has working
files for nginx and Caddy, over HTTP or FastCGI, and for serving the stored
images.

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
  built-in encoder. The first failure is printed. After three failures in a row
  the encoder is left alone for five minutes, so a device that hangs does not
  cost every image the full wait.
- **Quality:** `quality` works, but the files differ from the built-in encoder's
  and are usually larger. `speed` and `effort` have no effect.
- **Not in the container image,** which has no ffmpeg. Run the program directly
  on the computer with the graphics card.
- **Not on Macs:** ffmpeg has no AV1 encoder for Apple's hardware.
- `PIXERVER_FFMPEG` names another ffmpeg, and `PIXERVER_VAAPI_DEVICE` another
  device.

## Tenants

A tenant is one app or client. Three credentials are involved, each for one
purpose:

| Credential | Who holds it | What it is for |
|---|---|---|
| Admin token (`PIXERVER_ADMIN_TOKEN`) | you, who run the service | onboard tenants, issue and revoke their tenant tokens |
| Tenant token (`pxt_...`) | the tenant's backend | set its signing secrets, limits and keys; see all of its jobs |
| [Upload token](api.md#upload-tokens) | the tenant's user | upload one file, and ask about that upload |

1. You create the tenant. The answer has its tenant token, **shown this once**:
   the service keeps only its SHA-256.
2. The tenant's backend sets a signing secret and its keys with that token.
3. For every upload, the tenant's backend signs an upload token with the secret.
   Checking a signature needs the secret itself, so signing secrets are stored as
   they are, in the state database, which only the service's user can read.

```sh
# You
curl -X PUT localhost:8080/admin/v1/tenants/acme -H "Authorization: Bearer $PIXERVER_ADMIN_TOKEN" \
  -d '{"allowedHosts": ["*.acme.com", "*.amazonaws.com"]}'
# {"tenant":"acme","created":true,"allowedHosts":[...],"suspended":false,"token":"pxt_...","tokenId":"..."}

# The tenant
TENANT="Authorization: Bearer pxt_..."
curl -X PUT localhost:8080/v1/secrets/main -H "$TENANT"      # {"id":"main","created":true,"secret":"pxs_..."}
curl -X PUT localhost:8080/v1/limits -H "$TENANT" -d '{"maxUploadBytes": 20000000, "maxTokenSeconds": 600}'
curl -X PUT localhost:8080/v1/keys/s3-public -H "$TENANT" \
  -d '{"value": {"bucket": "acme-media", "region": "eu-west-1", "prefix": "img"}}'
curl -X PUT localhost:8080/v1/keys/s3-creds -H "$TENANT" \
  -d '{"value": {"accessKeyId": "AKIA...", "secretAccessKey": "..."}}'
```

### What you do, with the admin token

| Route | |
|---|---|
| `GET /admin/v1/status` | the version, the output types of this build, worker threads, jobs pending and waiting for a retry, and the limits in force |
| `GET /admin/v1/metrics` | the same numbers and counters since the start, [for Prometheus](#metrics-logs-and-backups) |
| `GET /admin/v1/tenants` | every tenant: whether it is suspended, how many tokens, secrets and keys it has, and its pending jobs |
| `PUT /admin/v1/tenants/:tenant` | create the tenant and get its first tenant token, or change `{"allowedHosts", "suspended"}`. What is left out stays as it is; `"allowedHosts": []` clears the list |
| `GET /admin/v1/tenants/:tenant` | suspended or not, allowed hosts, limits, and the names of its tokens, secrets and keys |
| `DELETE /admin/v1/tenants/:tenant` | remove the tenant with its keys, tokens, job reports and upload ids; stored files stay. A job that is being converted still finishes, without a report or callback |
| `POST /admin/v1/tenants/:tenant/tokens` | another tenant token, shown once. A tenant has at most two, so that the old one keeps working while the tenant switches |
| `DELETE /admin/v1/tenants/:tenant/tokens/:id` | revoke one |
| `GET`, `PUT`, `DELETE /admin/v1/tenants/:tenant/keys[/:key]` | the tenant's keys, as below |

**Suspending** a tenant, with `{"suspended": true}`, stops its users' uploads: they get
403, and their tokens are not used up. Everything else goes on. Jobs that are queued
still run, the tenant can read its jobs and change its settings, and users can poll.
A check that writes (`?write=true`) is refused too, since it stores files like an upload.
`{"suspended": false}` lifts it. Deleting the tenant is the other choice, and takes its
keys and secrets with it.

```sh
curl localhost:8080/admin/v1/tenants -H "Authorization: Bearer $PIXERVER_ADMIN_TOKEN"
# {"tenants":[{"tenant":"acme","suspended":false,"tokens":1,"secrets":1,"keys":1,"pendingJobs":0}]}
curl localhost:8080/admin/v1/status -H "Authorization: Bearer $PIXERVER_ADMIN_TOKEN"
# {"version":"0.2.1","outputTypes":["webp","avif","jxl","jpeg","png","qoi"],"workers":8,"tenants":1,
#  "jobs":{"pending":0,"waitingForRetry":0,"known":3},
#  "limits":{"maxUploadBytes":104857600,"maxPendingJobs":1000,"maxPendingPerTenant":500,"jobRetentionSeconds":86400},
#  "stateDatabase":true}
curl -X PUT localhost:8080/admin/v1/tenants/acme -H "Authorization: Bearer $PIXERVER_ADMIN_TOKEN" -d '{"suspended": true}'
```

### What a tenant does, with its tenant token

| Route | |
|---|---|
| `GET /v1/tenant` | whether it is suspended, its limits and the names of its tokens, secrets and keys (never a value) |
| `PUT /v1/secrets/:id` | a signing secret. Without a body the service makes one up and shows it once; `{"secret": "..."}` sets your own, of 32 characters or more. At most four, all valid, so a new one can be rolled out before the old one is deleted. `:id` is the `kid` of upload tokens |
| `DELETE /v1/secrets/:id` | upload tokens signed with it stop working |
| `PUT /v1/limits` | `{"maxUploadBytes"?, "maxTokenSeconds"?}`: the largest upload (0: the service's limit) and how far ahead an upload token may expire (3600 unless changed, at most 86400) |
| `GET /v1/keys` | key names (never values) |
| `PUT /v1/keys/:key` | `{"value": ...}`, up to 1 MiB |
| `DELETE /v1/keys/:key` | |
| `POST /v1/requests/check` | [what a request would write](api.md#check-a-request), or what is wrong with it |
| `GET /v1/jobs`, `GET /v1/jobs/:id` | its [jobs](api.md#every-route-by-who-calls-it) |
| `POST /v1/jobs/:id/cancel`, `/retry`, `/callback`, `DELETE /v1/jobs/:id` | [cancel, try again, forget](api.md#cancel-try-again-forget) |

### Keys

Each tenant has its own key map. A request refers to configuration and secrets
by key name only, so credentials never travel with uploads. Key values are
strings; JSON objects are stored as JSON text.

`allowedHosts` restricts where callbacks and network backends may connect,
for example `["hooks.acme.com", "*.blob.core.windows.net"]`. An empty list
allows any public host. Regardless of the allowlist, outbound requests never
go to loopback, private, link-local or cloud-metadata addresses (unless
`PIXERVER_ALLOW_PRIVATE_NETWORKS` is set), and they never follow redirects.

A tenants file (`PIXERVER_TENANTS_FILE`) sets tenants up without the API, when
the state database is still empty. Here the tenant token is of your choosing, 24
characters or more:

```json
{"tenants": {"acme": {"token": "acme-token-0123456789abcdefgh",
                      "allowedHosts": ["*.acme.com"], "suspended": false,
                      "secrets": {"main": "a-signing-secret-0123456789abcdef"},
                      "limits": {"maxTokenSeconds": 600},
                      "keys": {"dir": {"path": "out"}, "cb-token": "secret"}}}}
```
