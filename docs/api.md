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

`status` is `queued`, `running`, `succeeded`, `partial` or `failed`.
A callback is a POST with the tenant's `callbackCredentialsKey` value as a
bearer token and an `X-Pixerver-Job` header. It is retried after 1 s, 5 s
and 30 s, and its delivery state appears under `callback` when polling.

Queued and running jobs [survive a restart](configuration.md#environment-variables).
An interrupted job runs again and writes the same object keys; a callback can
arrive more than once, so recognize it by `jobId`.
