# Examples and use cases

The command line examples need only the `pixerver2` program and a picture of
yours in place of `photo.jpg`, `logo.png` or `drawing.png`. The service examples
start from [one setup](#set-up-the-service) and build on each other.

- [What people use it for](#what-people-use-it-for)
- [On the command line](#on-the-command-line)
- [As a service](#as-a-service)
- [From your own code](#from-your-own-code)
- [Building on it](#building-on-it)

## What people use it for

| You want to | Use |
|---|---|
| make a website's images smaller | [AVIF and WebP in several widths](#responsive-images-for-a-website) |
| accept profile pictures | [square crops of any upload](#square-thumbnails) |
| protect or brand photos | [watermarks](#watermarks) |
| convert a folder once | [a shell loop](#a-whole-folder) |
| add uploads to an app | [the jobs API](#one-upload-many-files), with [polling](#wait-for-the-result) or [callbacks](#get-a-callback) |
| find a mistake in a request before users meet it | [check it](#check-a-request-before-you-use-it) |
| stop one client's uploads for a while | [suspend it](#see-what-the-service-is-doing) |
| put it on the internet, behind nginx or Caddy | [the deploying guide](deploying.md), with files to copy |
| serve the stored images, one address for AVIF, WebP and JPEG | [nginx or Caddy](deploying.md#serving-the-images) |
| store files in S3, R2, MinIO, Google Cloud or Azure | [a storage key](#deliver-to-s3-r2-or-minio) |
| let users upload straight from a browser or app | [signed upload tokens](#one-upload-many-files), made in [Python](#python-sign-a-token-on-your-backend) or [JavaScript](#javascript-sign-a-token-on-your-backend) |
| serve several clients from one server | [one tenant for each](#several-clients) |
| accept iPhone photos | a [build with HEIC](building.md#heic) |
| support a file type nobody else does | [your own format](adding-a-format.md) |

It is not a good fit for resizing on the fly while a visitor waits for the
image, for animations and video, or for editing beyond crop, rotation, flip and
watermark. Windows is not supported.

## On the command line

### Convert one file

```sh
pixerver2 convert photo.jpg photo.avif                       # format from the extension
pixerver2 convert photo.jpg photo.avif photo.webp photo.jxl  # several at once
pixerver2 convert photo.jpg small.webp --width 800 --quality 70
```

The aspect ratio is kept and nothing is scaled up unless you add `--enlarge`.
EXIF orientation is applied, and color profiles are kept unless you add
`--strip`.

### Responsive images for a website

```sh
for width in 480 960 1600; do
  pixerver2 convert photo.jpg "photo-$width.avif" "photo-$width.webp" --width "$width" --quality 60
done
pixerver2 convert photo.jpg photo-960.jpg --width 960 --quality 80
```

```html
<picture>
  <source type="image/avif" srcset="photo-480.avif 480w, photo-960.avif 960w, photo-1600.avif 1600w" sizes="100vw">
  <source type="image/webp" srcset="photo-480.webp 480w, photo-960.webp 960w, photo-1600.webp 1600w" sizes="100vw">
  <img src="photo-960.jpg" alt="Describe the photo here">
</picture>
```

### Square thumbnails

```sh
pixerver2 convert photo.jpg avatar.webp --width 256 --height 256 --fit cover
```

`cover` fills the square and cuts off the rest, `inside` (the default) fits the
whole picture in, and `fill` stretches it.

### Crop, rotate and flip

```sh
pixerver2 convert photo.jpg wide.jpg --crop 16:9
pixerver2 convert photo.jpg part.png --crop 100,50,400,300     # x, y, width, height
pixerver2 convert photo.jpg turned.jpg --rotate 90 --flip horizontal
```

### Watermarks

```sh
pixerver2 convert photo.jpg marked.jpg --watermark logo.png \
  --watermark-position bottom-right --watermark-width 0.15 --watermark-opacity 0.6
```

### Without losing quality

```sh
pixerver2 convert drawing.png drawing.webp --set lossless=true
pixerver2 convert drawing.png drawing.jxl --set lossless=true
```

### In a pipe

```sh
cat photo.jpg | pixerver2 convert - - --format webp --width 640 > piped.webp
```

### A whole folder

```sh
mkdir -p converted
for file in photos/*.jpg; do
  name=$(basename "$file" .jpg)
  pixerver2 convert "$file" "converted/$name.avif" --width 1600 --quiet || echo "failed: $file"
done
```

The exit code is 0 when every output was written, 1 when a conversion failed and
2 when the command itself was wrong.

## Install it

```sh
curl --proto '=https' --tlsv1.2 -sSf https://flippedoffbit.github.io/pixerver2/install.sh | sh
# Downloading https://github.com/flippedoffbit/pixerver2/releases/latest/download/pixerver2-macos-arm64.tar.gz
# Installed pixerver2 0.1.3 as /Users/you/.local/bin/pixerver2
# Added /Users/you/.local/bin to the PATH in: /Users/you/.profile /Users/you/.zshenv
# It holds in new terminals. For this one:  export PATH="/Users/you/.local/bin:$PATH"
```

The download is checked against the release's checksums before anything is
installed. Running it again updates, and so does `pixerver2 update`. To remove the
program and the PATH line, and leave settings and data:

```sh
curl --proto '=https' --tlsv1.2 -sSf https://flippedoffbit.github.io/pixerver2/install.sh | sh -s -- --uninstall
```

`PIXERVER_PREFIX=/opt/px` puts it elsewhere, `PIXERVER_VERSION=0.1.3` picks a
release, and `PIXERVER_NO_MODIFY_PATH=1` leaves your shell profiles alone. With
Homebrew: `brew tap flippedoffbit/pixerver2 https://github.com/flippedoffbit/pixerver2`,
then `brew install pixerver2`.

## As a service

Three kinds of people talk to the service, each with its own credential:

| Who | Credential | What for |
|---|---|---|
| You, who run it | the admin token | onboard clients (tenants) |
| A client's backend | its tenant token | set its signing secret and storage, see its jobs |
| A client's user | an upload token, signed by that backend | upload one file |

If the only client is your own app, you are the first two.

### Set up the service

The short way: `init` writes the settings, onboards a first tenant and prints the
commands of a first upload. The rest of this page does the same by hand, with curl,
to show what happens.

```sh
mkdir pixerver && cd pixerver
pixerver2 init
# Set up /home/you/pixerver
#   pixerver2.env    settings, with the admin token; readable by you only
#   data/            the state database, and what the tenant 'main' stores
#   request.json     what to make of an upload: change it to your needs
# ...
pixerver2          # in one terminal; in another, in the same folder:
TOKEN=$(pixerver2 token --id first-upload request.json)
curl http://127.0.0.1:8080/v1/jobs -H "X-Pixerver-Tenant: main" \
     -H "Authorization: Bearer $TOKEN" -F file=@photo.jpg
# {"jobId":"01mantmkvaw9xyb9sg2qv7aczz","uploadId":"first-upload","status":"queued","statusUrl":"/v1/jobs/01mantmkvaw9xyb9sg2qv7aczz"}
pixerver2 jobs show first-upload --wait 30
# { "jobId": "01mantmkvaw9xyb9sg2qv7aczz", "uploadId": "first-upload", "status": "succeeded", ...
ls data/tenants/main/images/first-upload/webp
# large.webp  thumb.webp
```

`pixerver2 dev` does all of that in `./pixerver2-dev` and prints one upload command
with a token in it, to try the service in a minute.

By hand: start it in one terminal:

```
export PIXERVER_ADMIN_TOKEN=$(openssl rand -hex 24)
pixerver2
```

### Onboard a client

In another terminal with the same `PIXERVER_ADMIN_TOKEN`. The answer has the
client's tenant token, which is shown this once:

```sh
API=http://localhost:8080
curl -sf -X PUT $API/admin/v1/tenants/acme -H "Authorization: Bearer $PIXERVER_ADMIN_TOKEN"
# {"tenant":"acme","created":true,"allowedHosts":[],"token":"pxt_...","tokenId":"..."}
```

Give that token to the client. Everything below is the client's own doing.

### The client sets itself up

A signing secret, which the service makes up and shows once, and a key that says
where files go, here `./data/tenants/acme/images`:

```sh
TENANT="Authorization: Bearer pxt_..."     # the tenant token from above

curl -sf -X PUT $API/v1/secrets/main -H "$TENANT"
# {"id":"main","created":true,"secret":"pxs_..."}
curl -sf -X PUT $API/v1/keys/files -H "$TENANT" -d '{"value": {"path": "images"}}'
curl -sf $API/v1/tenant -H "$TENANT"
# {"tenant":"acme",...,"secrets":["main"],"keys":1,"keyNames":["files"]}
```

### One upload, many files

The request says what to make of an upload and where to store it:

```sh
cat > request.json <<'EOF'
{
  "backends": {"directory": {"configKey": "files"}},
  "resolutions": {
    "thumb": {"width": 256, "height": 256, "fit": "cover"},
    "large": {"width": 1600}
  },
  "conversionJobs": [
    {"type": "avif", "resolutions": ["thumb", "large"],
     "destinationBackends": ["directory"], "settings": {"quality": 60}},
    {"type": "webp", "resolutions": ["thumb", "large"],
     "destinationBackends": ["directory"]}
  ]
}
EOF
```

The client's backend signs it into an upload token for one file. `--id` is the
client's own name for the upload, such as the id of the record it belongs to:

```sh
export PIXERVER_SIGNING_SECRET=pxs_...     # the signing secret from above
UPLOAD=$(pixerver2 token --id avatar-42 --minutes 10 request.json)
```

The client's user uploads with it, straight to the service:

```sh
curl -sf $API/v1/jobs -H "X-Pixerver-Tenant: acme" -H "Authorization: Bearer $UPLOAD" -F file=@photo.jpg
# {"jobId":"01...","uploadId":"avatar-42","status":"queued","statusUrl":"/v1/jobs/01..."}
```

This writes `avatar-42/avif/thumb.avif`, `avatar-42/avif/large.avif` and the same for
WebP, so the client knows the names before the upload. The token works once: a
second upload with it gets 409.

### Check a request before you use it

Ask what a request would do, without an upload. A mistake comes back as 400 with
the reason:

```sh
curl -s -X POST "$API/v1/requests/check?uploadId=avatar-43" -H "$TENANT" -d @request.json
# {"ok":true,"writes":[{"output":"avif","resolution":"thumb","backend":"directory","key":"avatar-43/avif/thumb.avif"},...],
#  "original":{"kept":true,"backends":["private"],"key":"avatar-43/original.{ext}"},"callback":false}
sed 's/"files"/"flies"/' request.json | curl -s -X POST $API/v1/requests/check -H "$TENANT" -d @-
# {"ok":false,"error":"backends.directory.configKey: key 'flies' is not set for this tenant"}
```

To know that the storage really takes the files, let the check write. It stores a
small test picture through every backend of the request and waits for the report:

```sh
pixerver2 check request.json --write
# { ... "status": "succeeded",
#   "passed": [ ..., {"output": "webp", "resolution": "large", "backend": "directory",
#                     "key": "pixerver-check-3bf35853/webp/large.webp",
#                     "location": "images/pixerver-check-3bf35853/webp/large.webp"}],
#   "failed": [], ...}
# pixerver2: every write worked. The test files stay in your storage; remove them yourself.
```

With curl it is `POST "$API/v1/requests/check?write=true"`, which answers 202 with a
job to poll.

### Wait for the result

The client's backend asks by its own name for the upload:

```sh
while :; do
  STATUS=$(curl -sf $API/v1/jobs/avatar-42 -H "$TENANT")
  case $STATUS in
    *'"status":"queued"'*|*'"status":"running"'*) sleep 1 ;;
    *) break ;;
  esac
done
echo "$STATUS"
```

`succeeded` means that every file reached every destination. With `partial` some
did; `passed` and `failed` say which, and why the others failed.

The user can ask too, with the upload token it has, about its own upload only:

```sh
curl -sf $API/v1/jobs/avatar-42 -H "X-Pixerver-Tenant: acme" -H "Authorization: Bearer $UPLOAD"
```

Or in one request: `?wait=30` answers when the job is finished, or after 30 seconds
with what there is. The user's app can ask first what its token allows:

```sh
curl -s $API/v1/upload-token -H "X-Pixerver-Tenant: acme" -H "Authorization: Bearer $UPLOAD"
# {"tenant":"acme","uploadId":"avatar-43","used":false,"expiresAt":"2026-12-24T11:16:36Z","maxBytes":104857600}
curl -s "$API/v1/jobs/avatar-43?wait=30" -H "X-Pixerver-Tenant: acme" -H "Authorization: Bearer $UPLOAD"
```

### See all jobs

```sh
curl -sf "$API/v1/jobs?limit=20" -H "$TENANT"
curl -sf "$API/v1/jobs?status=failed" -H "$TENANT"
curl -sf "$API/v1/jobs?uploadIdPrefix=avatar-" -H "$TENANT"
curl -sf "$API/v1/jobs?limit=2&before=NEXT" -H "$TENANT"     # the next page: "next" of the answer before
```

### Cancel, try again, forget

The client's backend can end a job that still waits, bring its next attempt forward,
have the callback sent again, and delete the report of a finished job. Each says why
when it does not apply:

```sh
curl -s -X POST $API/v1/jobs/avatar-44/cancel -H "$TENANT"     # {"error":"the job is finished"}
curl -s -X POST $API/v1/jobs/avatar-44/retry -H "$TENANT"      # {"error":"the job is not waiting for another attempt"}
curl -s -X POST $API/v1/jobs/avatar-44/callback -H "$TENANT"   # 409 here: this request has no callbackUrl
curl -s -X DELETE $API/v1/jobs/avatar-44 -H "$TENANT"          # 204; the stored files stay
```

### See what the service is doing

You, with the admin token:

```sh
curl -s $API/admin/v1/tenants -H "Authorization: Bearer $PIXERVER_ADMIN_TOKEN"
# {"tenants":[{"tenant":"acme","suspended":false,"tokens":1,"secrets":1,"keys":1,"pendingJobs":0}]}
curl -s $API/admin/v1/status -H "Authorization: Bearer $PIXERVER_ADMIN_TOKEN"
# {"version":"0.1.3","outputTypes":["webp","avif","jxl","jpeg","png","qoi"],"workers":8,"tenants":1,"jobs":{"pending":0,...},...}
```

The same without curl, in the folder with the settings file or with
`PIXERVER_ADMIN_TOKEN` set:

```sh
pixerver2 tenant add shop
# { "tenant": "shop", "created": true, "allowedHosts": [], "suspended": false, "token": "pxt_...", "tokenId": "c95eeb61" }
pixerver2 tenant list
pixerver2 key set cdn '{"bucket":"my-bucket","region":"eu-central-1","accessKeyId":"AKIA...","secretAccessKey":"..."}' --tenant shop
# done
pixerver2 status
pixerver2 doctor
# ok   settings from /home/you/pixerver/pixerver2.env
# ok   the data folder /home/you/pixerver/data can be written to
# ok   1.999GiB free in the data folder
# ok   PIXERVER_ADMIN_TOKEN is set
# ok   the state database /home/you/pixerver/data/pixerver.db is there, readable by its owner only
# ok   certificates for outbound HTTPS: /etc/ssl/certs/ca-certificates.crt
# ok   the service answers on 127.0.0.1:8080
# ok   version 0.1.3, 2 tenants, 0 jobs pending of 1000, 0 waiting for a retry
#
# Nothing is wrong that doctor can see.
pixerver2 backup /var/backups/pixerver-$(date +%F).db
# Copied /home/you/pixerver/data/pixerver.db to /var/backups/pixerver-2026-12-25.db (52KiB, readable by you only: ...)
```

Numbers for Prometheus, or for a look:

```sh
curl -s $API/admin/v1/metrics -H "Authorization: Bearer $PIXERVER_ADMIN_TOKEN" | grep -v "^#"
# pixerver2_build_info{version="0.1.3"} 1
# pixerver2_jobs_pending 0
# pixerver2_jobs_waiting_for_retry 0
# pixerver2_jobs_pending_limit 1000
# pixerver2_uploads_total 2
# pixerver2_upload_bytes_total 32984
# pixerver2_jobs_total{status="succeeded"} 2
# pixerver2_jobs_total{status="partial"} 0
# pixerver2_jobs_total{status="failed"} 0
# pixerver2_writes_total{result="stored"} 5
# pixerver2_writes_total{result="failed"} 0
# pixerver2_callbacks_total{result="delivered"} 0
# ...
```

To stop a client's uploads without deleting it, suspend it. Its users then get 403,
and everything else goes on:

```sh
curl -s -X PUT $API/admin/v1/tenants/acme -H "Authorization: Bearer $PIXERVER_ADMIN_TOKEN" -d '{"suspended": true}'
# {"tenant":"acme","created":false,"allowedHosts":[],"suspended":true}
curl -s -X PUT $API/admin/v1/tenants/acme -H "Authorization: Bearer $PIXERVER_ADMIN_TOKEN" -d '{"suspended": false}'
```

### Watermark, crop and keep the original

Settings that are reused live in keys, so a request only names them:

```sh
{ printf '{"value": {"position": "bottom-right", "opacity": 0.6, "image": "'
  base64 < logo.png | tr -d '\n'
  printf '"}}'; } | curl -sf -X PUT $API/v1/keys/logo -H "$TENANT" -d @-
curl -sf -X PUT $API/v1/keys/square -H "$TENANT" -d '{"value": {"aspectRatio": "1:1"}}'

cat > product.json <<'EOF'
{
  "backends": {"directory": {"configKey": "files"}},
  "transformers": {"watermark": "logo", "crop": "square"},
  "resolutions": {"shop": {"width": 800}},
  "keepOriginal": {"keep": true, "destinationBackend": "directory"},
  "conversionJobs": [{"type": "jpeg", "name": "product", "resolutions": ["shop"],
                      "transformers": ["crop", "watermark"],
                      "destinationBackends": ["directory"]}]
}
EOF
curl -sf $API/v1/jobs -H "X-Pixerver-Tenant: acme" -F file=@photo.jpg \
  -H "Authorization: Bearer $(pixerver2 token --id product-7 product.json)"
```

### Deliver to S3, R2 or MinIO

This is setup, done once by the client's backend with its tenant token. It has
nothing to do with an upload token: it saves two **keys** on the service, one with
where the bucket is and one with the login for it. Upload tokens then only name
those keys, so the login never travels with an upload and a user never sees it.

```sh
curl -sf -X PUT $API/v1/keys/bucket -H "$TENANT" -d '{"value": {
  "bucket": "acme-media", "region": "auto", "prefix": "img",
  "endpoint": "https://ACCOUNT.r2.cloudflarestorage.com"}}'
curl -sf -X PUT $API/v1/keys/bucket-login -H "$TENANT" -d '{"value": {
  "accessKeyId": "...", "secretAccessKey": "..."}}'
```

The JSON after `"value"` is what is saved under that name. Then requests name the
backend and the two keys:
`"backends": {"s3": {"configKey": "bucket", "credentialsKey": "bucket-login"}}`.
Leave `endpoint` out for Amazon S3. One request can use several backends at once.
The [storage guide](storage.md) has Google Cloud, Azure, HTTP, FTP and SFTP.

### Several clients

Each tenant has its own tokens, secrets, keys, jobs and folder, and cannot see
another one's. `allowedHosts` limits where its files and callbacks may go:

```sh
curl -sf -X PUT $API/admin/v1/tenants/globex -H "Authorization: Bearer $PIXERVER_ADMIN_TOKEN" \
  -d '{"allowedHosts": ["*.globex.com"]}'
```

### Replace a token or a secret without a gap

Two tenant tokens can be valid at once, and several signing secrets:

```sh
# You: issue a second tenant token, and revoke the first one when the client has switched
curl -sf -X POST $API/admin/v1/tenants/acme/tokens -H "Authorization: Bearer $PIXERVER_ADMIN_TOKEN"
curl -sf $API/admin/v1/tenants/acme -H "Authorization: Bearer $PIXERVER_ADMIN_TOKEN"   # "tokens": the ids
curl -sf -X DELETE $API/admin/v1/tenants/acme/tokens/TOKEN_ID -H "Authorization: Bearer $PIXERVER_ADMIN_TOKEN"

# The client: add a secret, sign with it, then delete the old one
curl -sf -X PUT $API/v1/secrets/2027 -H "$TENANT"
curl -sf -X DELETE $API/v1/secrets/main -H "$TENANT"
```

## From your own code

An upload token is a JWT signed with HS256, so every JWT library can make one.
Its claims are the request plus `jti`, your name for the upload, and `exp`.

### Python: sign a token on your backend

With the standard library only; `jwt.encode(claims, secret, "HS256")` of PyJWT
gives the same:

```python
import base64, hashlib, hmac, json, os, time

def part(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()

def upload_token(secret: str, upload_id: str, request: dict, minutes: int = 10, reference=None) -> str:
    claims = dict(request, jti=upload_id, exp=int(time.time()) + minutes * 60)
    if reference is not None:
        claims["reference"] = reference          # comes back in the report and the callback
    signed = part(b'{"alg":"HS256","typ":"JWT"}') + "." + part(json.dumps(claims).encode())
    return signed + "." + part(hmac.new(secret.encode(), signed.encode(), hashlib.sha256).digest())

request = {
    "backends": {"directory": {"configKey": "files"}},
    "resolutions": {"web": {"width": 1200}},
    "conversionJobs": [{"type": "avif", "resolutions": ["web"],
                        "destinationBackends": ["directory"]}],
}
print(upload_token(os.environ["PIXERVER_SIGNING_SECRET"], "post-1001", request,
                   reference={"user": 7}))
```

Give the token to the user's browser or app, together with your tenant's name.

### PHP: sign a token on your backend

With PHP 8 and no library; `JWT::encode($claims, $secret, 'HS256')` of
firebase/php-jwt gives the same:

```php
<?php
function part(string $data): string {
    return rtrim(strtr(base64_encode($data), '+/', '-_'), '=');
}

function upload_token(string $secret, string $uploadId, array $request, int $minutes = 10, $reference = null): string {
    $claims = $request + ['jti' => $uploadId, 'exp' => time() + $minutes * 60];
    if ($reference !== null) {
        $claims['reference'] = $reference;       // comes back in the report and the callback
    }
    $signed = part('{"alg":"HS256","typ":"JWT"}') . '.' . part(json_encode($claims, JSON_UNESCAPED_SLASHES));
    return $signed . '.' . part(hash_hmac('sha256', $signed, $secret, true));
}

$request = [
    'backends' => ['directory' => ['configKey' => 'files']],
    'resolutions' => ['web' => ['width' => 1200]],
    'conversionJobs' => [['type' => 'avif', 'resolutions' => ['web'],
                          'destinationBackends' => ['directory']]],
];
echo upload_token(getenv('PIXERVER_SIGNING_SECRET'), 'post-1002', $request, 10, ['user' => 7]), "\n";
```

### JavaScript: sign a token on your backend

In Node 20 or newer:

```js
import { createHmac } from "node:crypto";

const part = (data) => Buffer.from(data).toString("base64url");

export function uploadToken(secret, uploadId, request, minutes = 10) {
  const claims = { ...request, jti: uploadId, exp: Math.floor(Date.now() / 1000) + minutes * 60 };
  const signed = part('{"alg":"HS256","typ":"JWT"}') + "." + part(JSON.stringify(claims));
  return signed + "." + createHmac("sha256", secret).update(signed).digest("base64url");
}
```

### JavaScript: upload and wait, in a browser or in Node

This is what runs on the user's side. It only ever sees the upload token:

```js
export async function upload(api, tenant, token, file) {
  const headers = { "X-Pixerver-Tenant": tenant, Authorization: "Bearer " + token };
  const form = new FormData();
  form.append("file", file);
  const answer = await fetch(api + "/v1/jobs", { method: "POST", body: form, headers });
  let job = await answer.json();
  if (!answer.ok) throw new Error(job.error);   // 400 names the mistake, 409: used before
  while (job.status === "queued" || job.status === "running") {
    await new Promise((done) => setTimeout(done, 500));
    job = await (await fetch(api + "/v1/jobs/" + job.jobId, { headers })).json();
  }
  return job;
}
```

Keep the tenant token and the signing secret on your server; a browser gets
upload tokens only.

[`examples/browser/upload.js`](https://github.com/flippedoffbit/pixerver2/tree/main/examples/browser)
is the same as a module to copy, with upload progress, a way to stop, and errors that
carry the HTTP status. The page beside it uploads what you drop on it:

```js
import { upload } from "./upload.js";

const job = await upload({ api: "https://uploads.example.com", tenant: "acme", token, file,
                           onProgress: (sent, total) => bar.value = sent / total });
// job.status: "succeeded"; job.passed: [{key: "avatar-42/webp/thumb.webp", location: ...}]
// a token used twice: UploadError, status 409, "this upload token was already used"
```

### Get a callback

Instead of polling, add `"callbackUrl"` to the request. The finished job is sent
there as JSON, with the value of the `callbackCredentialsKey` key as a bearer
token:

```python
import hmac, json
from http.server import BaseHTTPRequestHandler, HTTPServer

SECRET = "the value of the callback key"

class Receiver(BaseHTTPRequestHandler):
    def do_POST(self):
        sent = self.headers.get("Authorization", "")
        if not hmac.compare_digest(sent.encode(), ("Bearer " + SECRET).encode()):
            self.send_response(401)
            self.end_headers()
            return
        job = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        print(job["uploadId"], job["status"], job.get("reference"), flush=True)
        self.send_response(204)
        self.end_headers()

HTTPServer(("127.0.0.1", 9000), Receiver).serve_forever()
```

A callback can arrive twice, so use `uploadId` to recognize it. Callbacks to your
own computer or a private network need `PIXERVER_ALLOW_PRIVATE_NETWORKS=true`
on the service.

## Building on it

- **A new image format** is one folder, and `./build.sh new NAME` makes a working
  start: [adding a format](adding-a-format.md).
- **Things that are not pictures** can become one. A reader that draws a
  waveform, a map tile, a font sample or the first page of a document gives
  you previews in every size and format, with storage and callbacks.
- **The web toolkit alone** has nothing to do with images. The
  [example programs](architecture.md#examples) check CSV uploads and issue
  upload tokens over a Unix socket.
- **A graphics card** can encode AVIF: [experimental and
  untested](configuration.md#hardware-encoding-experimental).
