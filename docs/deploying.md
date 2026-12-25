# Deploying

pixerver2 speaks plain HTTP, and since users upload to it directly, it **has to
run behind a web server that speaks HTTPS**. That web server can also serve the
stored images. This guide has working files for both, in
[`deploy/`](https://github.com/flippedoffbit/pixerver2/tree/main/deploy):

| File | For |
|---|---|
| [`compose.yaml`](https://github.com/flippedoffbit/pixerver2/blob/main/deploy/compose.yaml) and [`Caddyfile`](https://github.com/flippedoffbit/pixerver2/blob/main/deploy/Caddyfile) | the quickest way: Docker Compose with Caddy, which gets certificates by itself |
| [`nginx/pixerver2.conf`](https://github.com/flippedoffbit/pixerver2/blob/main/deploy/nginx/pixerver2.conf) | nginx in front, over HTTP, and nginx serving the images |
| [`nginx/pixerver2-fastcgi.conf`](https://github.com/flippedoffbit/pixerver2/blob/main/deploy/nginx/pixerver2-fastcgi.conf) | the same over FastCGI |
| [`systemd/pixerver2.service`](https://github.com/flippedoffbit/pixerver2/blob/main/deploy/systemd/pixerver2.service) | the service itself on a Linux machine |

- [What the web server has to do](#what-the-web-server-has-to-do)
- [Docker Compose with Caddy](#docker-compose-with-caddy)
- [nginx](#nginx)
- [FastCGI](#fastcgi)
- [Serving the images](#serving-the-images)
- [What was tested](#what-was-tested)

## What the web server has to do

Whichever you use, it has to:

- speak HTTPS to the outside and be the only one that reaches the service
  (`PIXERVER_HOST=127.0.0.1`, or a Unix socket);
- accept request headers of 16 KB: an upload token is one header of up to 15 KB,
  and nginx allows 8 KB unless told otherwise;
- accept bodies as large as `PIXERVER_MAX_UPLOAD_MB`, and better pass them on as
  they arrive than write them to its own disk first;
- pass `Authorization` and `X-Pixerver-Tenant` on unchanged;
- keep `/admin/` away from the internet. Only you need the admin API.

The files here do all of that.

## Docker Compose with Caddy

On a machine with Docker, and two names that point to it:

```sh
./build.sh setup && ./build.sh image          # once: the pixerver2 image
export PIXERVER_ADMIN_TOKEN=$(openssl rand -hex 24)
export UPLOADS_HOST=uploads.example.com IMAGES_HOST=img.example.com
docker compose -f deploy/compose.yaml up -d
```

Caddy gets and renews the certificates. The upload API is then on
`https://uploads.example.com`. The admin API is only on the machine itself:

```sh
curl -X PUT http://127.0.0.1:8080/admin/v1/tenants/acme -H "Authorization: Bearer $PIXERVER_ADMIN_TOKEN"
```

`https://img.example.com` serves what the tenant `acme` stores with the
`directory` backend; `IMAGES_TENANT` names another tenant. See
[Serving the images](#serving-the-images).

## nginx

1. Install the service: a user of its own, the admin token in
   `/etc/pixerver2.env`, data in `/var/lib/pixerver2`, listening on
   `127.0.0.1:8080`. Three ways lead there:
   - the installer, run as root, downloads the release, checks it and does all of
     it: `curl --proto '=https' --tlsv1.2 -sSf https://flippedoffbit.github.io/pixerver2/install.sh | sh`.
     Run again, it updates the program and restarts the service if it runs;
     `--uninstall` removes the unit only when the installer wrote it;
   - the Debian package of a release, `dpkg -i pixerver2_*.deb`, does the same;
   - by hand: `pixerver2 systemd > /etc/systemd/system/pixerver2.service` prints
     the unit, with the remaining commands in its first lines. `--socket` and
     `--fastcgi` print it for a Unix socket or FastCGI, `--user` and `--env` change
     the user and the settings file.
     [`pixerver2.service`](https://github.com/flippedoffbit/pixerver2/blob/main/deploy/systemd/pixerver2.service)
     is that output.

   Then `pixerver2 tenant add NAME` as root onboards a tenant, and
   `pixerver2 doctor --url https://uploads.example.com` checks the whole path once
   the web server is up.
2. Copy [`nginx/pixerver2.conf`](https://github.com/flippedoffbit/pixerver2/blob/main/deploy/nginx/pixerver2.conf) to
   `/etc/nginx/conf.d/` and change the two names, the certificates and the
   tenant's folder.
3. `nginx -t && systemctl reload nginx`.

What matters in that file:

```nginx
client_max_body_size 102m;          # PIXERVER_MAX_UPLOAD_MB, plus the form around the file
large_client_header_buffers 4 32k;  # an upload token is one header of up to 15 KB

location /admin/ { return 404; }    # use the admin API on the machine itself, on port 8080

location / {
    proxy_pass http://127.0.0.1:8080;
    proxy_http_version 1.1;
    proxy_set_header Connection "";
    proxy_set_header Host $host;
    proxy_request_buffering off;    # pass an upload on as it arrives
    proxy_read_timeout 120s;
}
```

With `proxy_request_buffering off` the service sees an upload's token before the
upload: a request without a valid one is refused before the file is sent on.

**A Unix socket instead of a port:** set `PIXERVER_SOCKET=/run/pixerver2/pixerver2.sock`
and `PIXERVER_SOCKET_MODE=660`, add nginx's user to the service's group
(`usermod -aG pixerver www-data`), and write
`proxy_pass http://unix:/run/pixerver2/pixerver2.sock;`. The socket file is only
for its owner unless you set the mode.

## FastCGI

The service can speak FastCGI instead of HTTP, for a web server that passes
requests on that way. Everything else is the same: the same API, the same
tokens, the same checks before an upload is read.

HTTP is the simpler choice and loses nothing. Use FastCGI when your setup or
your hosting already runs everything through it.

```sh
PIXERVER_PROTOCOL=fastcgi PIXERVER_SOCKET=/run/pixerver2/pixerver2.sock PIXERVER_SOCKET_MODE=660 pixerver2
```

```nginx
location / {
    include fastcgi_params;
    fastcgi_pass unix:/run/pixerver2/pixerver2.sock;
    fastcgi_request_buffering off;
    fastcgi_read_timeout 120s;
}
```

[`nginx/pixerver2-fastcgi.conf`](https://github.com/flippedoffbit/pixerver2/blob/main/deploy/nginx/pixerver2-fastcgi.conf) is the
whole file. In it:

- **The admin API** is let through for the machine itself, because with FastCGI
  there is no other way to it:
  `curl --resolve uploads.example.com:443:127.0.0.1 https://uploads.example.com/admin/v1/...`
- **Below a prefix** of a site, such as `/uploads/v1/jobs`, the web server says
  which path the service sees with the `PATH_INFO` parameter. `statusUrl` in
  answers is still without the prefix.
- **Over TCP** (`fastcgi_pass 127.0.0.1:8080;`, with `PIXERVER_PORT`) anything
  that reaches the port can talk to the service, as with HTTP.
  `FCGI_WEB_SERVER_ADDRS=127.0.0.1` limits it to the web server's address.

**Started by a process manager.** A program that starts FastCGI programs, such as
`spawn-fcgi`, opens the socket and hands it over as standard input. pixerver2
notices that and serves FastCGI on it, without `PIXERVER_PROTOCOL`:

```sh
spawn-fcgi -s /run/pixerver2/pixerver2.sock -M 660 -u pixerver -n -- /usr/local/bin/pixerver2
```

What FastCGI here is not:

- **One process, kept running.** Jobs run in the background and one process
  owns the state database, so a second one refuses to start. Process managers
  that start several copies or stop idle ones, such as Apache's `mod_fcgid`,
  don't fit. `spawn-fcgi` starts one, which is right.
- **Not plain CGI.** A program started per request cannot run jobs afterwards.
- **Responder only,** with one request at a time on a connection, which is what
  nginx, Apache's `mod_proxy_fcgi`, Caddy and lighttpd send.
- `pixerver2 healthcheck` asks over FastCGI when `PIXERVER_PROTOCOL=fastcgi` is
  set for it, on `PIXERVER_SOCKET` or `PIXERVER_PORT`.

With Caddy, FastCGI is two lines, which the [`Caddyfile`](https://github.com/flippedoffbit/pixerver2/blob/main/deploy/Caddyfile)
has as a comment:

```
reverse_proxy 127.0.0.1:8080 {
	transport fastcgi
}
```

## Serving the images

The service only writes files. Who serves them depends on where a tenant stores
them:

- **S3, R2, Google Cloud, Azure:** the bucket or the CDN in front of it. Nothing
  to set up here.
- **The `directory` backend:** the web server, straight from the tenant's folder,
  `PIXERVER_DATA_DIR/tenants/TENANT`.

For the second, tell the tenant's key where its folder is served, and job
reports and callbacks name each file's address:

```sh
curl -X PUT $API/v1/keys/files -H "$TENANT" \
  -d '{"value": {"path": "images", "publicBaseUrl": "https://img.example.com"}}'
# "location": "https://img.example.com/images/avatar-42/avif/thumb.avif"
```

The second `server` block of [`nginx/pixerver2.conf`](https://github.com/flippedoffbit/pixerver2/blob/main/deploy/nginx/pixerver2.conf)
and the second site of the [`Caddyfile`](https://github.com/flippedoffbit/pixerver2/blob/main/deploy/Caddyfile) serve such a folder:

- **Cached for a year.** A stored file never changes, because its name starts
  with an upload's id and an id is used once:
  `Cache-Control: public, max-age=31536000, immutable`.
- **One address for every browser.** `https://img.example.com/images/avatar-42/thumb`,
  without format and extension, answers with AVIF to a browser that takes it,
  else WebP, else JPEG. The request has to make those three, with their default
  names:

  ```html
  <img src="https://img.example.com/images/avatar-42/thumb" width="256" height="256" alt="">
  ```

  Put a CDN in front only if it keeps apart what it stores by the `Accept`
  header; otherwise use the full addresses in a `<picture>` element.
- **Unfinished files are hidden.** While a file is written, its name starts with a
  dot. Requests for such names get 404.
- **Originals stay private.** What the service keeps of uploads is in
  `PIXERVER_DATA_DIR/originals`, outside of every tenant's folder and readable by
  the service only. An original that a request sends to a `directory` backend
  with `keepOriginal` is served like any other file there, so give it a backend
  with another `path` that the web server does not serve.
- **Permissions.** The service writes files that everyone on the machine can
  read and only it can change, unless its umask says otherwise. The web server
  needs no more than that.

## What was tested

[`scripts/deploy-test.sh IMAGE`](https://github.com/flippedoffbit/pixerver2/blob/main/scripts/deploy-test.sh) starts the service
behind real nginx and real Caddy, each over HTTP and over FastCGI, with the
files from `deploy/`, and checks through each of them: an upload with a token
of 12 KB, the same token again, no token, a file that is too large, the job's
result, the admin API from outside, and for the images their type, caching, the
one address for every browser and a file that is still being written. Run it
after changing a file there.

Also run, by hand, on Linux:

- `compose.yaml` with Caddy, and through it an upload from a page in Chrome on
  another origin, which then showed the stored image from its one address;
- `spawn-fcgi` 1.6.6 with a Unix socket and with a port.

Not run: certificates from Let's Encrypt (the tests use plain HTTP for Caddy and
a certificate of their own for nginx), the systemd unit beyond
`systemd-analyze verify`, and Apache or lighttpd.
