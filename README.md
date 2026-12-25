<p align="center">
  <a href="https://flippedoffbit.github.io/pixerver2/"><img src="docs/assets/banner.svg" alt="pixerver2: self-hosted image upload pipeline, in one small static binary" width="100%"></a>
</p>

<h1 align="center">Self-hosted image uploads: converted to AVIF, WebP and JPEG XL, delivered to your storage</h1>

<p align="center">
  <a href="https://github.com/flippedoffbit/pixerver2/actions/workflows/release.yml"><img src="https://img.shields.io/github/actions/workflow/status/flippedoffbit/pixerver2/release.yml?style=flat-square&label=release%20build" alt="Status of the last release build, which runs the tests"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-f97316?style=flat-square" alt="MIT license"></a>
  <img src="https://img.shields.io/badge/Nim-2.2.10%2B-fbbf24?style=flat-square" alt="Nim 2.2.10 or newer">
  <img src="https://img.shields.io/badge/container-under%2030%20MB-34d399?style=flat-square" alt="Container image under 30 MB">
  <img src="https://img.shields.io/badge/runtime%20dependencies-0-60a5fa?style=flat-square" alt="No runtime dependencies">
</p>

<p align="center">
  <a href="#quick-start"><b>Quick start</b></a> &nbsp;·&nbsp;
  <a href="https://flippedoffbit.github.io/pixerver2/"><b>Command generator</b></a> &nbsp;·&nbsp;
  <a href="#add-your-own-format"><b>Add a format</b></a> &nbsp;·&nbsp;
  <a href="#documentation"><b>Docs</b></a> &nbsp;·&nbsp;
  <a href="#working-with-an-ai-assistant"><b>AI assistants</b></a>
</p>

pixerver2 is an open source upload pipeline that small developers can host
themselves. Your users upload a picture straight to it. It makes every format
and size you asked for, writes them to your storage and tells your backend what
happened. One server takes several apps or clients, each as its own tenant.

It runs behind nginx or Caddy, over HTTP or FastCGI, and the [files for
that](docs/deploying.md) are included: HTTPS, Docker Compose, systemd, and
serving the stored images with one address that answers AVIF, WebP or JPEG.

It is also a command line converter, and a codec platform you extend by adding
a folder.

<table>
  <tr>
    <td width="33%" valign="top"><b>One file to deploy</b><br>Codecs, TLS, SFTP and SQLite are compiled in. The container image holds no shell and no libc. <a href="docs/deploying.md">Tested configs</a> put it behind nginx or Caddy.</td>
    <td width="33%" valign="top"><b>Your formats too</b><br>One Nim file adds a format to the service and the command line. C and C++ libraries work as well.</td>
    <td width="33%" valign="top"><b>Made for untrusted uploads</b><br>Every upload needs a token signed by your backend that says what to do with it. It works once and is checked before the upload is read.</td>
  </tr>
  <tr>
    <td valign="top"><b>Good output</b><br>Color profiles are kept, EXIF orientation is applied, and resizing is Lanczos with correct transparency.</td>
    <td valign="top"><b>Delivers anywhere</b><br>Local disk, HTTP, S3 and compatible stores, Google Cloud, Azure Blob, FTP(S) and SFTP.</td>
    <td valign="top"><b>Reports everything</b><br>Poll by your own name for the upload or get a callback. Failed writes are retried and every single one is reported.</td>
  </tr>
</table>

## Quick start

**Download** the program for your system, unpack it and run it:

| | |
|---|---|
| Linux, Intel or AMD | [pixerver2-linux-x64.tar.gz](https://github.com/flippedoffbit/pixerver2/releases/latest/download/pixerver2-linux-x64.tar.gz) |
| Linux, 64-bit ARM | [pixerver2-linux-arm64.tar.gz](https://github.com/flippedoffbit/pixerver2/releases/latest/download/pixerver2-linux-arm64.tar.gz) |
| macOS 13 or newer, Apple silicon | [pixerver2-macos-arm64.tar.gz](https://github.com/flippedoffbit/pixerver2/releases/latest/download/pixerver2-macos-arm64.tar.gz) |

```sh
curl -fsSL https://github.com/flippedoffbit/pixerver2/releases/latest/download/pixerver2-linux-x64.tar.gz | tar -xz
pixerver2/pixerver2 convert photo.jpg photo.avif
```

**Or install it** with one command. It picks the download for your machine, checks
it, puts it in `~/.local/bin` and adds that to your PATH:

```sh
curl --proto '=https' --tlsv1.2 -sSf https://flippedoffbit.github.io/pixerver2/install.sh | sh
```

Run again, it updates; so does `pixerver2 update`. As root on a Linux machine with
systemd it also sets the service up, with a user of its own and a new admin token.
`... | sh -s -- --uninstall` removes the program and the PATH line.

With Homebrew, on macOS or Linux:

```sh
brew tap flippedoffbit/pixerver2 https://github.com/flippedoffbit/pixerver2
brew install pixerver2
```

Releases newer than 0.1.3 also have Debian packages and a container image,
`ghcr.io/flippedoffbit/pixerver2`.

> [!NOTE]
> Downloads leave out HEIC, for [license and patent reasons](docs/building.md#heic).
> Building it yourself is recommended: you get HEIC, which iPhone photos need,
> and your own formats. Windows is not supported.

<a href="https://flippedoffbit.github.io/pixerver2/">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/generator-dark.webp">
    <img src="docs/assets/generator-light.webp" alt="The command generator: options on the left, commands to copy on the right" width="100%">
  </picture>
</a>

<p align="center">
  <a href="https://flippedoffbit.github.io/pixerver2/"><b>Open the interactive command generator</b></a><br>
  <sub>Pick your system and options, copy the exact commands to download or build. In a clone, open <code>docs/index.html</code>.</sub>
</p>

**Build it yourself** with a C/C++ compiler, CMake, Perl and
[Nim](https://nim-lang.org/install.html) 2.2.10 or newer, plus `nasm` on x86:

```sh
git clone https://github.com/flippedoffbit/pixerver2
cd pixerver2
./build.sh          # fetches the sources, builds everything: build/pixerver2
```

> [!TIP]
> `./build.sh doctor` lists what is missing on your computer and how to install it.

### Convert files

```sh
build/pixerver2 convert photo.jpg photo.avif photo.webp --width 1600 --quality 70
build/pixerver2 convert photo.jpg thumb.jpg --width 200 --height 200 --fit cover
build/pixerver2 formats        # what this build reads and writes
```

### Run the service

To try it, one command sets up a folder, starts, and prints an upload that works:

```sh
build/pixerver2 dev
```

To set it up for real, `init` writes the settings with a new admin token, onboards
a first tenant and prints the three commands of a first upload:

```sh
mkdir pixerver && cd pixerver
pixerver2 init      # pixerver2.env, data/, request.json
pixerver2           # starts with the settings of this folder
```

The same program then manages the running service, with no curl and no API docs:

```sh
pixerver2 tenant add shop          # onboard a client; prints its tenant token once
pixerver2 check request.json --write   # really store a test picture where the request says
pixerver2 jobs list --status failed
pixerver2 doctor                   # what is wrong with this setup, in words
pixerver2 systemd > /etc/systemd/system/pixerver2.service
```

Or by hand, with only an environment variable:

```sh
export PIXERVER_ADMIN_TOKEN=$(openssl rand -hex 24)
build/pixerver2
```

<details>
<summary><b>Or run it in a container</b></summary>

```sh
./build.sh setup && ./build.sh image
docker run -p 8080:8080 -e PIXERVER_ADMIN_TOKEN -v pixerver-data:/data pixerver2
```

</details>

> [!IMPORTANT]
> On the internet it needs a web server with HTTPS in front. [Deploying](docs/deploying.md)
> has the files for nginx and Caddy, with Docker Compose or systemd.

<details>
<summary><b>Send a first upload: one file, two formats, two sizes</b></summary>

In a second terminal with the same `PIXERVER_ADMIN_TOKEN`:

```sh
API=http://localhost:8080

# 1. You onboard a client. The answer has its tenant token (pxt_...), shown once.
curl -X PUT $API/admin/v1/tenants/acme -H "Authorization: Bearer $PIXERVER_ADMIN_TOKEN"
TENANT="Authorization: Bearer pxt_..."

# 2. The client's backend gets a signing secret (pxs_...) and says where files go.
curl -X PUT $API/v1/secrets/main -H "$TENANT"
curl -X PUT $API/v1/keys/dir -H "$TENANT" -d '{"value": {"path": "out"}}'

# 3. For each upload, the client's backend signs what is to be done with it.
cat > request.json <<'EOF'
{"backends": {"directory": {"configKey": "dir"}},
 "resolutions": {"thumb": {"width": 200}, "large": {"width": 1600}},
 "conversionJobs": [
   {"type": "avif", "resolutions": ["thumb", "large"], "destinationBackends": ["directory"]},
   {"type": "webp", "resolutions": ["thumb", "large"], "destinationBackends": ["directory"]}]}
EOF
export PIXERVER_SIGNING_SECRET=pxs_...
UPLOAD=$(build/pixerver2 token --id avatar-42 request.json)

# 4. The client's user uploads with that token, straight to the service.
curl $API/v1/jobs -H "X-Pixerver-Tenant: acme" -H "Authorization: Bearer $UPLOAD" -F file=@photo.jpg

# 5. The client asks by its own name for the upload, and the answer comes when the job
#    is finished. Files are in data/tenants/acme/out/avatar-42/.
curl "$API/v1/jobs/avatar-42?wait=30" -H "$TENANT"
```

An upload token is a JWT, so step 3 is [a few lines in any
language](docs/examples.md#from-your-own-code). The [API guide](docs/api.md)
covers callbacks, watermarks, crops and every setting, and has [every route by who
calls it](docs/api.md#every-route-by-who-calls-it): checking a request before
using it, cancelling and retrying jobs, and suspending a client.

</details>

## What it is good for

- **Uploads straight from a browser or app:** your backend only [signs a
  token](docs/examples.md#one-upload-many-files); the file never passes through it.
- **A website or app with pictures:** [AVIF and WebP in every width](docs/examples.md#responsive-images-for-a-website),
  [square avatars](docs/examples.md#square-thumbnails) and [watermarks](docs/examples.md#watermarks) from one upload.
- **Scripts and build steps:** convert [a file](docs/examples.md#convert-one-file),
  [a pipe](docs/examples.md#in-a-pipe) or [a whole folder](docs/examples.md#a-whole-folder).
- **Your own storage:** deliver to [S3, R2 or MinIO](docs/examples.md#deliver-to-s3-r2-or-minio),
  Google Cloud, Azure, FTP or SFTP, and get [a callback](docs/examples.md#get-a-callback).
- **Several apps or clients on one server,** [kept apart](docs/examples.md#several-clients).
- **A small server of your own:** [nginx or Caddy in front](docs/deploying.md), which also
  [serves the images](docs/deploying.md#serving-the-images), cached for a year.
- **Unusual file types:** [add yours](docs/adding-a-format.md) and it works everywhere.

Not for resizing while a visitor waits, video, or Windows.

## Formats

| Format | Read | Write | Notes |
|---|:-:|:-:|---|
| JPEG, PNG, WebP, AVIF, JPEG XL | ✓ | ✓ | with color profiles |
| QOI | ✓ | ✓ | [an extension](extensions/qoi/codec.nim), and the example to copy |
| HEIC / HEIF | ✓ | | [optional](docs/building.md#heic); off in the container image |
| **Yours** | ✓ | ✓ | [add a folder](#add-your-own-format) |

## Add your own format

```sh
./build.sh new myformat        # creates extensions/myformat/codec.nim
./build.sh test codecs         # checks it against the rules for every format
./build.sh                     # it is now in the service and the command line
```

There is nothing to register. The new file is a small format that already
works; replace its parts with the real thing. This is all pixerver2 needs to
know:

```nim
const codec* = CodecDef(
  name: "myformat",
  mimes: @["image/x-myformat"],
  sniff: sniff,       # does this file look like mine?
  decode: decode,     # bytes to pixels
  encode: encode      # pixels to bytes; leave it out for a read-only type
)
```

A type doesn't have to be a picture format. Anything you can render to
pixels, such as an SVG or the first page of a PDF, can be a read-only type.
The [guide](docs/adding-a-format.md) goes through it step by step, including
how to link a C library.

## How it works

The image is decoded once for all outputs, and a failed write to one
destination never affects the others.

```mermaid
flowchart LR
  U[Upload] --> A[Check the signed<br>upload token] --> D[Decode<br>once]
  C[convert command] --> D
  D --> G[Orient, crop,<br>rotate] --> R[Resize,<br>watermark] --> E[Encode]
  E --> S[(Disk, S3, GCS,<br>Azure, HTTP,<br>FTP, SFTP)]
  E --> F[Local files]
  X["extensions/"] -. formats .-> D
  X -. formats .-> E
```

## Documentation

| Guide | What it covers |
|---|---|
| [Examples and use cases](docs/examples.md) | direct uploads, websites, avatars, watermarks, batch jobs, S3 and R2, Python and JavaScript, callbacks |
| [Adding a format](docs/adding-a-format.md) | write a codec or file type, link a C library, test it |
| [Command generator](https://flippedoffbit.github.io/pixerver2/) | pick options, copy the download, build and run commands |
| [Building](docs/building.md) | `build.sh`, container image, HEIC, releases, updating libraries, troubleshooting |
| [Jobs API](docs/api.md) | upload tokens, requests, output settings, watermarks, callbacks |
| [Configuration](docs/configuration.md) | environment variables, tenants, tokens, secrets and keys, [hardware encoding](docs/configuration.md#hardware-encoding-experimental) (untested) |
| [Deploying](docs/deploying.md) | HTTPS in front with nginx or Caddy, Docker Compose, systemd, FastCGI, serving the stored images |
| [Storage](docs/storage.md) | every backend and its settings |
| [Architecture](docs/architecture.md) | life of a request, source layout, tests, [examples](docs/architecture.md#examples) such as a CSV checker and a server that issues upload tokens |

## Working with an AI assistant

[AGENTS.md](AGENTS.md) tells coding assistants how the project is built,
tested and extended; Claude Code, Codex, Cursor and others read it on their
own. For a chat without access to the files, start with
[llms.txt](docs/llms.txt), which is also [on the website](https://flippedoffbit.github.io/pixerver2/llms.txt). To add a format, a prompt like this is enough:

> Read AGENTS.md and docs/adding-a-format.md. Add read and write support for
> the TGA image format as an extension, with no C library. Run
> `./build.sh test codecs` until it passes, and compare the output with
> another program that reads TGA.

## License

pixerver2 is under the [MIT license](LICENSE). Binaries contain other
projects' libraries, whose licenses are in
[THIRD_PARTY_NOTICES.txt](THIRD_PARTY_NOTICES.txt); pass both files on with a
binary (the container image has them in `/licenses`). Builds with HEIC input
come with [extra conditions](docs/building.md#heic).
