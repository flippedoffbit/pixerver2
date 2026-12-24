# Jobs API

One upload plus one JSON request makes a job. Jobs run in the background:
poll for the result or receive a callback. Tenants, tokens and keys are set
up in [configuration.md](configuration.md).

## Submit and poll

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
  to the output type.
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
{"jobId": "...", "status": "partial",
 "source": {"type": "jpeg", "width": 4032, "height": 3024, "orientation": 6},
 "outputs": [{"job": "avif", "resolution": "large", "width": 1600, "height": 1200,
              "destinations": [{"backend": "s3:public", "key": "...", "status": "stored",
                                "location": "https://acme-media.s3.eu-west-1.amazonaws.com/img/..."}]}],
 "summary": {"succeeded": 5, "failed": 1}}
```

### Originals

Every upload is kept, unless the request has `"keepOriginal": false` or the service
is [configured](configuration.md#environment-variables) otherwise. Name a backend, as
in the request above, and it is written there as `{jobId}/original.{ext}`. **Don't use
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
arrive more than once, so recognize it by `jobId`.
