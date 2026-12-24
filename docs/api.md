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

| Route | With | |
|---|---|---|
| `POST /v1/jobs` | an upload token | multipart form with the upload in `file`; 202 once it is saved |
| `GET /v1/jobs/:id` | the tenant token | any of the tenant's jobs, by `jobId` or by your `uploadId` |
| `GET /v1/jobs/:id` | an upload token | the job of that token only, also after the token expired |
| `GET /v1/jobs` | the tenant token | the tenant's jobs, newest first: `?status=`, `?uploadIdPrefix=`, `?limit=` (50, at most 500) |

Requests with an upload token name the tenant in the `X-Pixerver-Tenant` header:
that is whose secret the signature is checked with. Browsers of any site may
call these routes.

## Upload tokens

An upload token is a JWT signed with HS256 and one of the tenant's signing
secrets. Its claims:

| Claim | | |
|---|---|---|
| `jti` | required | Your own unique name for this upload, such as the id of the record it belongs to: 1 to 128 characters of `A-Z a-z 0-9 _ . -`, starting with a letter or digit. The token works **once**, every stored file's name starts with it, and you poll by it. Never use a name twice. |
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
| 409 | this token, or another one with the same `jti`, was used before; `jobId` names its job |
| 413 | the upload is larger than allowed |
| 503 | too many jobs are waiting, or the upload could not be saved. The token can be used again |

Keep tenant tokens and signing secrets on your server. A stolen upload token is
worth one upload, to where you said, until it expires.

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
A callback is a POST with the tenant's `callbackCredentialsKey` value as a
bearer token and an `X-Pixerver-Job` header. When it cannot be
delivered, it is tried 3 times within seconds and then again after 1, 5 and 30 minutes, the
same [delays](configuration.md#environment-variables) as for failed writes. Its delivery
state appears under `callback` when polling, with `nextAttemptAt` while it waits. The
result itself can be polled right away.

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

When the image itself cannot be read, `error` says why, both lists are empty and there
is no retry. Under `outputs`, `"temporary": false` marks a failure that trying again
won't fix.

Queued and running jobs [survive a restart](configuration.md#environment-variables).
An interrupted job runs again and writes the same object keys; a callback can
arrive more than once, so recognize it by `uploadId`.
