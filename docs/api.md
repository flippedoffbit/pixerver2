# Jobs API

One upload plus one request makes a job. The request travels inside an **upload
token**: your backend signs what is to be done with the upload, and your user
sends the file with that token, straight to the service. Jobs run in the
background: poll for the result or receive a callback. Tenants, tenant tokens
and signing secrets are set up in [configuration.md](configuration.md#tenants).

## Upload and poll

```sh
# Your backend, with one of your tenant's signing secrets:
UPLOAD=$(pixerver2 token --id avatar-42 request.json)

# Your user:
curl localhost:8080/v1/jobs -H "X-Pixerver-Tenant: acme" -H "Authorization: Bearer $UPLOAD" \
  -F file=@photo.jpg
# 202 {"jobId": "01mahc...", "uploadId": "avatar-42", "status": "queued", "statusUrl": "/v1/jobs/01mahc..."}

# Your backend, with its tenant token, or your user with the same upload token:
curl localhost:8080/v1/jobs/avatar-42 -H "Authorization: Bearer pxt_..."
```

## Every route, by who calls it

**The user**, with an upload token and the `X-Pixerver-Tenant` header. Browsers of
any site may call these:

| Route | |
|---|---|
| `GET /v1/upload-token` | [what the token allows](#look-at-a-token-before-uploading), without using it up |
| `POST /v1/jobs` | multipart form with the upload in `file`; 202 once it is saved |
| `GET /v1/jobs/:id` | the job of that token only, also after the token expired. `?wait=30` [answers when it is finished](#wait-instead-of-polling) |

What the user reads of the job is shorter than what you read: whether each file was
stored and where, but a failed write only says "could not be stored", an address
loses its query, and the callback's error is left out. What a storage answered is
yours.

**The tenant's backend**, with its tenant token:

| Route | |
|---|---|
| `POST /v1/requests/check` | [check a request](#check-a-request) without an upload; `?write=true` stores a test picture to prove the storage |
| `GET /v1/jobs` | its jobs, newest first: `?status=`, `?uploadIdPrefix=`, `?limit=` (50, at most 500), `?before=` for [the next page](#pages) |
| `GET /v1/jobs/:id` | any of its jobs, by `jobId` or by your `uploadId`; `?wait=` as above |
| `POST /v1/jobs/:id/cancel` | [end a job](#cancel-try-again-forget) that waits for a worker or for its next attempt |
| `POST /v1/jobs/:id/retry` | the next attempt now, not when it is due |
| `POST /v1/jobs/:id/callback` | send the callback once more |
| `DELETE /v1/jobs/:id` | forget a finished job |
| `GET /v1/tenant`, `/v1/secrets`, `/v1/limits`, `/v1/keys` | [its settings](configuration.md#what-a-tenant-does-with-its-tenant-token) |

**Anyone**, without a credential: `GET /health` answers 200 while the service runs,
for web servers and monitors.

**You, who run the service**, with the admin token: tenants, their tokens, the
state of the service and `GET /admin/v1/metrics` for Prometheus, under
[`/admin/v1`](configuration.md#what-you-do-with-the-admin-token).

Most routes also have a [command](configuration.md#commands) of the program, such as
`pixerver2 jobs show avatar-42 --wait 30`.

Requests with an upload token name the tenant in the `X-Pixerver-Tenant` header:
that is whose secret the signature is checked with. A user can only read: changing
a job needs the tenant token.

## Upload tokens

An upload token is a JWT signed with HS256 and one of the tenant's signing
secrets. Its claims:

| Claim | | |
|---|---|---|
| `jti` | required | Your own unique name for this upload, such as the id of the record it belongs to: 1 to 128 characters of `A-Z a-z 0-9 _ . -`, starting with a letter or digit. The token works **once**, every stored file's name starts with it, and you poll by it. Never use a name twice; names that differ only in upper and lower case count as the same, since many storages cannot tell them apart. |
| `exp` | required | When it stops working, in seconds since 1970. At most the tenant's `maxTokenSeconds` from now (an hour unless changed). |
| `nbf` | | Not valid before this time. |
| `reference` | | Any JSON value of yours, up to 2 KB. It comes back unchanged in the report and the callback. |
| `maxBytes` | | Largest upload this token allows, below the tenant's and the service's limit. |
| `iss` | | The tenant's name. Not needed; when present it has to match the header. |
| everything else | required | The request, described below. |

The header's `kid` may name the signing secret that was used; without it, each
of the tenant's secrets is tried. Other algorithms than HS256 are refused. A token
is up to 15 KB.

Any JWT library can make one, and so can [a few lines of Python or
JavaScript](examples.md#from-your-own-code) or `pixerver2 token`.

What the answers mean:

| | |
|---|---|
| 202 | the upload is saved and will be processed |
| 400 | the request in the token is wrong; the answer says what. The token can be used again |
| 401 | no token, a wrong signature or tenant, or the token expired |
| 403 | the tenant's uploads are [suspended](configuration.md#what-you-do-with-the-admin-token) |
| 409 | this token, or another one with the same `jti`, was used before; `jobId` names its job |
| 413 | the upload is larger than allowed |
| 503 | too many jobs are waiting, or the upload could not be saved. The token can be used again |

An error that comes from a limit says whose limit it is and where it is set: the
token's `maxBytes`, the tenant's `limits`, or the name of the operator's
[setting](configuration.md#environment-variables), as in `the upload is larger than the
104857600 bytes allowed by the service (PIXERVER_MAX_UPLOAD_MB)`.

Keep tenant tokens and signing secrets on your server. A stolen upload token is
worth one upload, to where you said, until it expires.

### Look at a token before uploading

An app can ask what its upload token allows before it sends a large file. This uses
nothing up and can be repeated:

```sh
curl localhost:8080/v1/upload-token -H "X-Pixerver-Tenant: acme" -H "Authorization: Bearer $UPLOAD"
# {"tenant":"acme","uploadId":"avatar-43","used":false,"expiresAt":"2026-12-24T11:16:36Z","maxBytes":104857600}
```

`maxBytes` is the smallest of the token's, the tenant's and the service's limit. Once the
token was used, `used` is true and `jobId` and `statusUrl` name its job. A token that an
upload would be refused with gets the same answer here: 401 when it is expired or
wrongly signed, 400 when its request is wrong, 403 when the tenant is suspended.

## The request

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

- **Object keys** are `{uploadId}/{name}/{resolution}.{ext}`: the upload id is the
  token's `jti`, so you know every name before the upload. The name defaults to the
  output type.
- **The original** is [kept](#originals) unless `keepOriginal` is `false`.
- **Resolutions** take `width` and/or `height` (0 means "derive from the
  aspect ratio"), plus:
  - `fit`: `inside` (default), `cover` or `fill`. `cover` fills the box and crops
    what sticks out. A picture too small to fill it is not enlarged: the largest
    piece with the box's shape is kept, so 100x50 for a 200x200 box becomes 50x50.
  - `filter`: `lanczos3` (default) or `linear`.
  - `enlarge`: default false. With only `width` or only `height`, the other side
    follows the picture's shape, and enlarging stops when either side reaches
    16384 pixels.
- **Output settings**, per type:
  - jpeg: `quality`, `subsampling` (444/422/420/gray), `progressive`,
    `optimize`, `background`, `strip`.
  - png: `compressionLevel`, `alpha` (auto/keep/drop), `strip`.
  - webp: `quality`, `lossless`, `method`, `alphaQuality`, `exact`, `strip`.
  - avif: `quality`, `speed`/`effort`, `lossless`, `pixelFormat`,
    `alphaQuality`, `threads`, `strip`.
  - jxl: `quality` or `distance`, `effort`, `lossless`, `threads`, `strip`.
  - qoi: none.

  Every format except QOI keeps the source's ICC color profile, so wide-gamut
  photos look right; `strip` leaves it out. `threads` is capped at the CPU count.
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
{"jobId": "...", "uploadId": "avatar-42", "reference": {"user": 7}, "status": "partial",
 "source": {"type": "jpeg", "width": 4032, "height": 3024, "orientation": 6},
 "outputs": [{"job": "avif", "resolution": "large", "width": 1600, "height": 1200,
              "destinations": [{"backend": "s3:public", "key": "...", "status": "stored",
                                "location": "https://acme-media.s3.eu-west-1.amazonaws.com/img/..."}]}],
 "summary": {"succeeded": 5, "failed": 1}}
```

### Check a request

Before you sign a request into tokens, ask what it would do. Nothing is uploaded,
written or connected to; the answer is what an upload with it would get:

```sh
curl -X POST "localhost:8080/v1/requests/check?uploadId=avatar-43" -H "Authorization: Bearer pxt_..." -d @request.json
# {"ok":true,
#  "writes":[{"output":"avif","resolution":"thumb","backend":"directory","key":"avatar-43/avif/thumb.avif"}, ...],
#  "original":{"kept":true,"backends":["private"]},
#  "callback":false}
```

`writes` lists every file with its key, in the form of `passed` and `failed` in a
report. Without `?uploadId=`, keys start with `{uploadId}`. A request that is wrong
gets 400 with `{"ok": false, "error": "..."}`, for example
`backends.directory.configKey: key 'flies' is not set for this tenant`. It checks
the request and the settings in your keys, not whether a bucket accepts your
credentials: that shows with the first upload. Members that the service does not know,
such as a misspelled `resolutons`, are named in `"ignored"` of the answer. A name that
is listed twice in `resolutions` or `destinationBackends` of one output is refused,
here and in an upload: both would write the same file.

To find out whether the storage takes the files, add `?write=true`. The service then
makes a small test picture and runs the request with it as a real job: every output
is converted and written through every backend, with your keys.

```sh
curl -X POST "localhost:8080/v1/requests/check?write=true" -H "Authorization: Bearer pxt_..." -d @request.json
# 202 {"ok":true,"writes":[...],"original":{...},"callback":false,
#      "jobId":"01mant...","uploadId":"pixerver-check-3bf35853","statusUrl":"/v1/jobs/01mant...","note":"..."}
```

Poll the job as any other; `passed` and `failed` say what each backend did, with its
answer. The test files stay in your storage under `pixerver-check-...`, or under the
`?uploadId=` you gave, which is then used up: the service never deletes or reads
stored files, so remove them yourself. No callback is sent, and the test picture is
not kept as an original in the service's private folder. `pixerver2 check FILE
--write` does all of it and waits for the result.

### Originals

Every upload is kept, unless the request has `"keepOriginal": false` or the service
is [configured](configuration.md#environment-variables) otherwise. Name a backend, as
in the request above, and it is written there as `{uploadId}/original.{ext}`. **Don't use
a public bucket:** the address can be guessed from any output's, and photos often
contain the place they were taken.

Without a backend it goes to a private folder on the server, and the report lists it
under `original` with the backend `private`. The API only writes: it never serves
originals or outputs. Files that cannot be read as an image are not kept.

### Status and callbacks

`status` is `queued`, `running`, `succeeded`, `partial` or `failed`.
Callbacks of one tenant are sent two at a time, so a slow endpoint delays its own
tenant's callbacks only. A callback is a POST with the tenant's `callbackCredentialsKey` value as a
bearer token and an `X-Pixerver-Job` header. When it cannot be
delivered, it is tried 3 times within seconds and then again after 1, 5 and 30 minutes, the
same [delays](configuration.md#environment-variables) as for failed writes. Its delivery
state appears under `callback` when polling, with `nextAttemptAt` while it waits. The
result itself can be polled right away.

#### Wait instead of polling

`GET /v1/jobs/:id?wait=30` answers as soon as the job is finished, or after that many
seconds (at most 60) with what there is by then. One request does for most uploads:

```sh
curl "localhost:8080/v1/jobs/avatar-43?wait=30" -H "X-Pixerver-Tenant: acme" -H "Authorization: Bearer $UPLOAD"
```

A job that waits for another attempt is not finished, so look at `status` in the
answer. When more than 128 requests of one tenant wait at once, the next one is
answered at once with what there is and `Retry-After: 1`. Behind a web server, keep `wait` below its timeout for answers; the nginx
files in [`deploy/`](deploying.md) allow 120 seconds.

#### What passed, what failed, and retries

Besides the details under `outputs`, the same report has every write in one of two
flat lists, and the state of the retries:

```json
{"status": "partial",
 "passed": [{"output": "webp", "resolution": "thumb", "backend": "s3:cdn",
             "key": "01mahc.../webp/thumb.webp", "location": "https://..."}],
 "failed": [{"output": "original", "resolution": "", "backend": "s3:archive",
             "key": "01mahc.../original.jpg", "error": "backend 's3:archive' returned HTTP 503"}],
 "retry": {"count": 3, "max": 3, "lastAttemptAt": "2026-12-24T10:36:05.120Z", "nextAttemptAt": null}}
```

When a write fails in a way that may pass, the job goes back to `queued` and is tried
again up to 3 times, after 1, 5 and 30 minutes unless
[configured](configuration.md#environment-variables) otherwise. Only what is missing
is written again. After a backend fails, the rest of its files wait for the retry, so
a slow one does not hold up the others. Meanwhile, polling shows what is stored so
far and `nextAttemptAt`. The callback is sent once, with the final result.

A write that the storage refused, such as a 403 for a wrong credential or a 404 for
a bucket that is not there, is tried again as well, and on purpose: every attempt
uses your keys as they are at that time. Correct the key, then wait or call
[retry](#cancel-try-again-forget), and the job completes without a new upload.

When the image itself cannot be read, `error` says why, both lists are empty and there
is no retry. Under `outputs`, `"temporary": false` marks a failure that trying again
won't fix.

### Cancel, try again, forget

With the tenant token, by `jobId` or `uploadId`:

| Route | Works for | Else |
|---|---|---|
| `POST /v1/jobs/:id/cancel` | a job that waits for a worker or for its next attempt. It ends as `failed`, or `partial` when files were stored already, with `"error": "cancelled"`, and its callback is sent | 409: a worker has it, or it is finished |
| `POST /v1/jobs/:id/retry` | a job that waits for its next attempt: that one starts within a second. Answers 202 | 409: it does not wait. A finished job cannot be run again, because its upload is deleted when it ends |
| `POST /v1/jobs/:id/callback` | a finished job whose request had a `callbackUrl`: the same report is sent once more. Also brings forward a callback that waits for its next try. Answers 202 | 409: the job is not finished, has no callback, or the service was restarted since the callback was settled |
| `DELETE /v1/jobs/:id` | a finished job: its report is gone, 204 | 409: it is not finished (cancel it first), or its callback is still being sent |

Deleting a job removes the report only. The stored files stay where they are: the
service never reads or deletes what it delivered. The upload id stays taken until its
token has expired.

A JPEG that ends before its picture does, as after an interrupted upload, fails
with "the JPEG is cut off" and nothing is stored for it.

### Pages

`GET /v1/jobs` returns at most `limit` jobs. When there are more, the answer has
`"next"`; pass it as `?before=` together with the same filters:

```sh
curl "localhost:8080/v1/jobs?limit=2" -H "Authorization: Bearer pxt_..."            # {"jobs":[...], "next":"01makv..."}
curl "localhost:8080/v1/jobs?limit=2&before=01makv..." -H "Authorization: Bearer pxt_..."
```

Queued and running jobs [survive a restart](configuration.md#environment-variables).
An interrupted job runs again and writes the same object keys; a callback can
arrive more than once, so recognize it by `uploadId`.
