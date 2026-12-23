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
| store files in S3, R2, MinIO, Google Cloud or Azure | [a storage key](#deliver-to-s3-r2-or-minio) |
| serve several customers from one server | [one tenant for each](#several-customers) |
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

## As a service

### Set up the service

Start it in one terminal:

```
export PIXERVER_ADMIN_TOKEN=$(openssl rand -hex 24)
pixerver2
```

In another one with the same `PIXERVER_ADMIN_TOKEN`, create a tenant and a key
that says where its files go, here `./data/tenants/acme/images`:

```sh
API=http://localhost:8080
ADMIN="Authorization: Bearer $PIXERVER_ADMIN_TOKEN"
TOKEN=$(openssl rand -hex 24)

curl -f -X PUT $API/admin/v1/tenants/acme -H "$ADMIN" -d "{\"token\": \"$TOKEN\"}"
curl -f -X PUT $API/admin/v1/tenants/acme/keys/files -H "$ADMIN" -d '{"value": {"path": "images"}}'
```

### One upload, many files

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
JOB=$(curl -sf $API/v1/jobs -H "Authorization: Bearer $TOKEN" \
  -F file=@photo.jpg -F "request=<request.json" | sed 's/.*"jobId": *"\([^"]*\)".*/\1/')
echo "$JOB"
```

This writes `$JOB/avif/thumb.avif`, `$JOB/avif/large.avif` and the same for WebP.

### Wait for the result

```sh
while :; do
  STATUS=$(curl -sf $API/v1/jobs/$JOB -H "Authorization: Bearer $TOKEN")
  case $STATUS in
    *'"status":"queued"'*|*'"status":"running"'*) sleep 1 ;;
    *) break ;;
  esac
done
echo "$STATUS"
```

`succeeded` means that every file reached every destination. With `partial` some
did; `outputs` says which, and why the others failed.

### Watermark, crop and keep the original

Settings that you reuse live in keys, so a request only names them:

```sh
{ printf '{"value": {"position": "bottom-right", "opacity": 0.6, "image": "'
  base64 < logo.png | tr -d '\n'
  printf '"}}'; } | curl -f -X PUT $API/admin/v1/tenants/acme/keys/logo -H "$ADMIN" -d @-
curl -f -X PUT $API/admin/v1/tenants/acme/keys/square -H "$ADMIN" -d '{"value": {"aspectRatio": "1:1"}}'

curl -f $API/v1/jobs -H "Authorization: Bearer $TOKEN" -F file=@photo.jpg -F 'request={
  "backends": {"directory": {"configKey": "files"}},
  "transformers": {"watermark": "logo", "crop": "square"},
  "resolutions": {"shop": {"width": 800}},
  "keepOriginal": {"keep": true, "destinationBackend": "directory"},
  "conversionJobs": [{"type": "jpeg", "name": "product", "resolutions": ["shop"],
                      "transformers": ["crop", "watermark"],
                      "destinationBackends": ["directory"]}]}'
```

### Deliver to S3, R2 or MinIO

```sh
curl -f -X PUT $API/admin/v1/tenants/acme/keys/bucket -H "$ADMIN" -d '{"value": {
  "bucket": "acme-media", "region": "auto", "prefix": "img",
  "endpoint": "https://ACCOUNT.r2.cloudflarestorage.com"}}'
curl -f -X PUT $API/admin/v1/tenants/acme/keys/bucket-login -H "$ADMIN" -d '{"value": {
  "accessKeyId": "...", "secretAccessKey": "..."}}'
```

Then name the backend in requests:
`"backends": {"s3": {"configKey": "bucket", "credentialsKey": "bucket-login"}}`.
Leave `endpoint` out for Amazon S3. One request can use several backends at once.
The [storage guide](storage.md) has Google Cloud, Azure, HTTP, FTP and SFTP.

### Several customers

Each tenant has its own token, keys, jobs and folder, and cannot see another
one's. `allowedHosts` limits where its files and callbacks may go:

```sh
curl -f -X PUT $API/admin/v1/tenants/globex -H "$ADMIN" \
  -d "{\"token\": \"$(openssl rand -hex 24)\", \"allowedHosts\": [\"*.globex.com\"]}"
```

## From your own code

### Python: upload and wait

With `pip install requests`:

```python
import json, os, time
import requests

API = "http://localhost:8080"
session = requests.Session()
session.headers["Authorization"] = "Bearer " + os.environ["TOKEN"]

request = {
    "backends": {"directory": {"configKey": "files"}},
    "resolutions": {"web": {"width": 1200}},
    "conversionJobs": [{"type": "avif", "resolutions": ["web"],
                        "destinationBackends": ["directory"]}],
}
with open("photo.jpg", "rb") as photo:
    answer = session.post(API + "/v1/jobs", files={"file": photo},
                          data={"request": json.dumps(request)})
answer.raise_for_status()  # 400 names the mistake in the request
job = answer.json()

while job["status"] in ("queued", "running"):
    time.sleep(0.5)
    job = session.get(API + "/v1/jobs/" + job["jobId"]).json()

for output in job.get("outputs", []):
    for target in output["destinations"]:
        print(target["status"], target.get("key"), target.get("error", ""))
```

### JavaScript

In Node 20 or newer, or on any server with `fetch`:

```js
import { readFile } from "node:fs/promises";

const form = new FormData();
form.append("file", new Blob([await readFile("photo.jpg")]), "photo.jpg");
form.append("request", JSON.stringify({
  backends: { directory: { configKey: "files" } },
  resolutions: { web: { width: 1200 } },
  conversionJobs: [{ type: "webp", resolutions: ["web"], destinationBackends: ["directory"] }],
}));
const answer = await fetch("http://localhost:8080/v1/jobs", {
  method: "POST", body: form, headers: { Authorization: "Bearer " + process.env.TOKEN },
});
console.log(answer.status, await answer.json());
```

Keep the token on your server; do not send it to browsers.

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
        print(job["jobId"], job["status"], flush=True)
        self.send_response(204)
        self.end_headers()

HTTPServer(("127.0.0.1", 9000), Receiver).serve_forever()
```

A callback can arrive twice, so use `jobId` to recognize it. Callbacks to your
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
  tokens over a Unix socket.
- **A graphics card** can encode AVIF: [experimental and
  untested](configuration.md#hardware-encoding-experimental).
