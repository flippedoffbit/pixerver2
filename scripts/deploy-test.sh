#!/usr/bin/env bash
# Runs the configs in deploy/ with real nginx and Caddy in front of a pixerver2
# image, and uploads through each of them.
#
#   scripts/deploy-test.sh IMAGE
#
# Needs bash, docker 20.10+, openssl and python3 (stdlib only). Uses the images
# NGINX_IMAGE (nginx:alpine) and CADDY_IMAGE (caddy:2), which docker pulls when
# they are missing. Creates containers, volumes and one network without a way
# out, all named pixerver-deploy-*-<random>, and one mktemp directory. The EXIT
# trap removes exactly those. Nothing is published on the host.

set -u -o pipefail
umask 022

if [ "$#" -ne 1 ] || [ -z "$1" ] || [ "${1#-}" != "$1" ]; then
  echo "usage: $0 IMAGE" >&2
  exit 2
fi
IMAGE=$1
NGINX_IMAGE=${NGINX_IMAGE:-nginx:alpine}
CADDY_IMAGE=${CADDY_IMAGE:-caddy:2}
ROOT=$(cd "$(dirname "$0")/.." && pwd)

for tool in docker openssl python3 mktemp; do
  command -v "$tool" >/dev/null 2>&1 || { echo "missing tool: $tool" >&2; exit 2; }
done
docker image inspect "$IMAGE" >/dev/null || { echo "image '$IMAGE' is not available locally" >&2; exit 2; }

RUN_ID=$(python3 -I -c 'import secrets; print(secrets.token_hex(6))') || exit 2
ADMIN_TOKEN=$(python3 -I -c 'import secrets; print(secrets.token_hex(24))') || exit 2
P="pixerver-deploy"
NET="$P-net-$RUN_ID"
SVC_HTTP="$P-http-$RUN_ID"
SVC_FCGI="$P-fcgi-$RUN_ID"
NGINX="$P-nginx-$RUN_ID"
CADDY="$P-caddy-$RUN_ID"
CADDY_FCGI="$P-caddyfcgi-$RUN_ID"
VOL_HTTP="$P-data-http-$RUN_ID"
VOL_FCGI="$P-data-fcgi-$RUN_ID"
CONTAINERS="$SVC_HTTP $SVC_FCGI $NGINX $CADDY $CADDY_FCGI"
WORK=""
FAILURES=0

cleanup() {
  local rc=$?
  trap - EXIT
  trap '' INT TERM HUP
  for name in $CONTAINERS; do docker rm -f "$name" >/dev/null 2>&1; done
  docker volume rm "$VOL_HTTP" "$VOL_FCGI" >/dev/null 2>&1
  docker network rm "$NET" >/dev/null 2>&1
  case "$WORK" in */pixerver-deploy.*) rm -rf "$WORK" ;; esac
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP

pass() { echo "PASS  $1: $2"; }
fail() { echo "FAIL  $1: $2"; FAILURES=$((FAILURES + 1)); }
finish() {
  if [ "$FAILURES" -eq 0 ]; then echo "---- all checks passed"; exit 0; fi
  for name in $NGINX $CADDY $SVC_HTTP $SVC_FCGI; do
    echo "---- last lines of $name"; docker logs --tail 8 "$name" 2>&1
  done
  echo "---- $FAILURES check(s) failed"
  exit 1
}
# is LABEL WHAT GOT EXPECTED
is() { if [ "$3" = "$4" ]; then pass "$1" "$2: $3"; else fail "$1" "$2: got '$3', expected '$4'"; fi; }

WORK=$(mktemp -d "${TMPDIR:-/tmp}/pixerver-deploy.XXXXXX") || exit 2
mkdir "$WORK/nginx" "$WORK/certs" "$WORK/client" "$WORK/caddy"

# ---------------------------------------------------------------------------
# The files from deploy/, with test names instead of the example ones

openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=pixerver-deploy-test" \
  -addext "subjectAltName=DNS:uploads.test,DNS:uploads-fcgi.test,DNS:img.test" \
  -keyout "$WORK/certs/key.pem" -out "$WORK/certs/cert.pem" >/dev/null 2>&1 ||
  { echo "could not make a certificate" >&2; exit 2; }
chmod 644 "$WORK/certs/key.pem"

adapt() { # the changes a reader of the file is told to make, plus a small upload limit
  sed -e 's|/etc/letsencrypt/live/[a-z.]*/fullchain.pem|/certs/cert.pem|' \
      -e 's|/etc/letsencrypt/live/[a-z.]*/privkey.pem|/certs/key.pem|' \
      -e 's|root /var/lib/pixerver2/tenants/acme;|root /srv/http/tenants/nginx;|' \
      -e 's|client_max_body_size 102m;|client_max_body_size 3m;|' "$@"
}
adapt -e 's|uploads.example.com|uploads.test|; s|img.example.com|img.test|' \
      -e "s|http://127.0.0.1:8080|http://$SVC_HTTP:8080|" \
      "$ROOT/deploy/nginx/pixerver2.conf" > "$WORK/nginx/pixerver2.conf"
adapt -e 's|uploads.example.com|uploads-fcgi.test|' \
      -e "s|unix:/run/pixerver2/pixerver2.sock|$SVC_FCGI:9000|" \
      "$ROOT/deploy/nginx/pixerver2-fastcgi.conf" > "$WORK/nginx/pixerver2-fastcgi.conf"
sed -e 's|max_size 102MB|max_size 3MB|' "$ROOT/deploy/Caddyfile" > "$WORK/caddy/Caddyfile"
# The FastCGI lines that the Caddyfile has as a comment, in place of the HTTP one.
python3 -I - "$WORK/caddy/Caddyfile" "$WORK/caddy/Caddyfile.fcgi" <<'PY' || { echo "could not adapt the Caddyfile" >&2; exit 2; }
import re, sys
text = open(sys.argv[1]).read()
plain = "\treverse_proxy {$PIXERVER_UPSTREAM:127.0.0.1:8080}\n"
block = re.search(r"\t# (reverse_proxy [^\n]*\{)\n\t# (\ttransport fastcgi)\n\t# (\})\n", text)
assert plain in text and block, "the Caddyfile changed"
text = text.replace(plain, "", 1).replace(block.group(0), "\t%s\n\t%s\n\t%s\n" % block.groups(), 1)
open(sys.argv[2], "w").write(text)
PY

cp "$ROOT/docs/assets/generator-light.webp" "$WORK/client/photo.webp"
head -c 4000000 /dev/zero > "$WORK/client/big.bin"
python3 -I - "$WORK/client/request.json" <<'PY'
import json, sys
json.dump({
    "backends": {"directory": {"configKey": "files"}},
    "resolutions": {"thumb": {"width": 64}},
    "conversionJobs": [{"type": t, "resolutions": ["thumb"], "destinationBackends": ["directory"]}
                       for t in ("avif", "webp", "jpeg")],
    # Makes the upload token about 13 KB, close to the largest one.
    "comment": "x" * 9000,
}, open(sys.argv[1], "w"))
PY

field() { python3 -I -c 'import json,sys
node = json.load(open(sys.argv[1]))
for key in sys.argv[2:]:
    node = node[int(key)] if isinstance(node, list) else node[key]
print(node)' "$@" 2>/dev/null; }

# ---------------------------------------------------------------------------
# Start everything

docker network create --internal "$NET" >/dev/null || { fail setup "network"; exit 1; }
docker volume create "$VOL_HTTP" >/dev/null && docker volume create "$VOL_FCGI" >/dev/null ||
  { fail setup "volumes"; exit 1; }

export PIXERVER_ADMIN_TOKEN=$ADMIN_TOKEN
service() { # NAME VOLUME [docker args...]
  local name=$1 volume=$2
  shift 2
  docker run -d --pull never --name "$name" --network "$NET" --memory 1g --cpus 2 --pids-limit 256 \
    --read-only --cap-drop ALL --security-opt no-new-privileges -v "$volume:/data" \
    -e PIXERVER_ADMIN_TOKEN -e PIXERVER_WORKERS=2 -e PIXERVER_MAX_UPLOAD_MB=2 \
    -e PIXERVER_JOB_RETRY_MIN=off "$@" "$IMAGE" >/dev/null
}
service "$SVC_HTTP" "$VOL_HTTP" || { fail setup "the HTTP service did not start"; finish; }
service "$SVC_FCGI" "$VOL_FCGI" -e PIXERVER_PROTOCOL=fastcgi -e PIXERVER_PORT=9000 ||
  { fail setup "the FastCGI service did not start"; finish; }
unset PIXERVER_ADMIN_TOKEN

docker run -d --name "$NGINX" --network "$NET" --memory 256m --cpus 1 \
  --network-alias uploads.test --network-alias img.test --network-alias uploads-fcgi.test \
  -v "$WORK/nginx:/etc/nginx/conf.d:ro" -v "$WORK/certs:/certs:ro" -v "$WORK/client:/client:ro" \
  -v "$VOL_HTTP:/srv/http:ro" "$NGINX_IMAGE" >/dev/null || { fail setup "nginx did not start"; finish; }
caddy() { # NAME CADDYFILE UPSTREAM NAMES...
  local name=$1 file=$2 upstream=$3
  shift 3
  docker run -d --name "$name" --network "$NET" --memory 256m --cpus 1 \
    --network-alias "$1" --network-alias "$2" \
    -e "UPLOADS_HOST=http://$1" -e "IMAGES_HOST=http://$2" -e "PIXERVER_UPSTREAM=$upstream" \
    -e IMAGES_ROOT=/srv/http/tenants/caddy -v "$file:/etc/caddy/Caddyfile:ro" \
    -v "$VOL_HTTP:/srv/http:ro" "$CADDY_IMAGE" >/dev/null
}
caddy "$CADDY" "$WORK/caddy/Caddyfile" "$SVC_HTTP:8080" uploads-caddy.test img-caddy.test ||
  { fail setup "Caddy did not start"; finish; }
caddy "$CADDY_FCGI" "$WORK/caddy/Caddyfile.fcgi" "$SVC_FCGI:9000" uploads-caddyfcgi.test img-caddyfcgi.test ||
  { fail setup "Caddy with FastCGI did not start"; finish; }

# Every request is made by curl inside the nginx container.
curl_in() { docker exec "$NGINX" curl -q -sS -k --max-time 90 "$@" 2>&1; }
code() { curl_in -o /dev/null -w '%{http_code}' "$@"; }

ready=0
for _ in $(seq 1 120); do
  if [ "$(code https://uploads.test/health)" = 200 ] && [ "$(code https://uploads-fcgi.test/health)" = 200 ] &&
     [ "$(code http://uploads-caddy.test/health)" = 200 ] &&
     [ "$(code http://uploads-caddyfcgi.test/health)" = 200 ]; then
    ready=1; break
  fi
  sleep 0.5
done
if [ "$ready" -ne 1 ]; then
  fail start "not every web server answered /health with 200"
  finish
fi
pass start "nginx and Caddy answer /health, over HTTP and over FastCGI"

# ---------------------------------------------------------------------------
# One round through a web server

# sign SECRET_FILE ID > the header file for curl
sign() {
  local secret
  secret=$(field "$1" secret) || return 1
  PIXERVER_SIGNING_SECRET=$secret docker run --rm --pull never --network none \
    -e PIXERVER_SIGNING_SECRET -v "$WORK/client:/client:ro" "$IMAGE" \
    token --id "$2" /client/request.json
}

# round LABEL API IMAGES REFUSED ADMIN...
#   LABEL is also the tenant's name. API: the address users and backends use.
#   IMAGES: the address of the stored files, or "". REFUSED: what the admin API
#   answers there. ADMIN: curl arguments ending in the address where the
#   operator reaches the admin API.
round() {
  local label=$1 api=$2 images=$3 refused=$4 id="photo-$1" out="$WORK/round-$1"
  shift 4
  mkdir "$out"
  printf 'Authorization: Bearer %s\n' "$ADMIN_TOKEN" > "$WORK/client/admin.hdr"

  is "$label" "the admin API from outside" \
    "$(code -X PUT -H @/client/admin.hdr "$api/admin/v1/tenants/$label")" "$refused"
  curl_in -X PUT -H @/client/admin.hdr "${@:1:$#-1}" "${!#}/admin/v1/tenants/$label" > "$out/tenant.json"
  printf 'Authorization: Bearer %s\n' "$(field "$out/tenant.json" token)" > "$WORK/client/$label-tenant.hdr"
  curl_in -X PUT -H "@/client/$label-tenant.hdr" "$api/v1/secrets/main" > "$out/secret.json"
  local key='{"value": {"path": "images"}}'
  [ -n "$images" ] && key="{\"value\": {\"path\": \"images\", \"publicBaseUrl\": \"$images\"}}"
  is "$label" "the tenant sets a key" \
    "$(code -X PUT -H "@/client/$label-tenant.hdr" -d "$key" "$api/v1/keys/files")" 204

  local token
  token=$(sign "$out/secret.json" "$id") || { fail "$label" "could not sign a token"; return; }
  printf 'Authorization: Bearer %s\nX-Pixerver-Tenant: %s\n' "$token" "$label" > "$WORK/client/$label-upload.hdr"
  is "$label" "an upload with a token of ${#token} bytes" \
    "$(code -H "@/client/$label-upload.hdr" -F file=@/client/photo.webp "$api/v1/jobs")" 202
  is "$label" "the same token again" \
    "$(code -H "@/client/$label-upload.hdr" -F file=@/client/photo.webp "$api/v1/jobs")" 409
  is "$label" "an upload without a token" "$(code -F file=@/client/photo.webp "$api/v1/jobs")" 401
  is "$label" "an upload larger than the web server allows" \
    "$(code -H "@/client/$label-upload.hdr" -F file=@/client/big.bin "$api/v1/jobs")" 413

  local status=""
  for _ in $(seq 1 120); do
    curl_in -H "@/client/$label-tenant.hdr" "$api/v1/jobs/$id" > "$out/job.json"
    status=$(field "$out/job.json" status)
    case "$status" in queued|running|"") sleep 0.5 ;; *) break ;; esac
  done
  is "$label" "the job" "$status" succeeded
  is "$label" "the user asks with the upload token" \
    "$(code -H "@/client/$label-upload.hdr" "$api/v1/jobs/$id")" 200

  [ -n "$images" ] || return 0
  # A file as the service leaves it while it is writing.
  docker run --rm --pull never --network none -v "$VOL_HTTP:/d" --entrypoint sh "$NGINX_IMAGE" \
    -c "echo x > /d/tenants/$label/images/.partial.jpg.tmp-1" || fail "$label" "could not write a file"
  local location
  location=$(field "$out/job.json" outputs 0 destinations 0 location)
  is "$label" "the reported address" "$location" "$images/images/$id/avif/thumb.avif"
  is "$label" "that file" "$(curl_in -o /dev/null -w '%{http_code} %{content_type}' "$location")" "200 image/avif"
  is "$label" "its caching" \
    "$(curl_in -o /dev/null -D - "$location" | tr -d '\r' | grep -i '^cache-control:' | cut -d' ' -f2-)" \
    "public, max-age=31536000, immutable"
  local any="$images/images/$id/thumb"
  is "$label" "one address, a browser with AVIF" \
    "$(curl_in -o /dev/null -w '%{http_code} %{content_type}' -H 'Accept: image/avif,image/webp,*/*' "$any")" "200 image/avif"
  is "$label" "one address, a browser with WebP" \
    "$(curl_in -o /dev/null -w '%{http_code} %{content_type}' -H 'Accept: image/webp,*/*' "$any")" "200 image/webp"
  is "$label" "one address, any other program" \
    "$(curl_in -o /dev/null -w '%{http_code} %{content_type}' -H 'Accept: */*' "$any")" "200 image/jpeg"
  is "$label" "an address that does not exist" "$(code "$images/images/$id/huge")" 404
  is "$label" "a file that is still being written" "$(code "$images/images/.partial.jpg.tmp-1")" 404
  is "$label" "the folder itself" "$(code "$images/images/")" "$LISTING"
}

# Over HTTP the operator uses the service's own port for the admin API.
LISTING=403 # nginx refuses to list a folder; Caddy says there is nothing
round nginx https://uploads.test https://img.test 404 "http://$SVC_HTTP:8080"
LISTING=404
round caddy http://uploads-caddy.test http://img-caddy.test 404 "http://$SVC_HTTP:8080"

# Over FastCGI there is no such port: nginx lets the machine itself through.
LOCAL="--resolve uploads-fcgi.test:443:127.0.0.1"
round nginx-fcgi https://uploads-fcgi.test "" 403 $LOCAL https://uploads-fcgi.test
round caddy-fcgi http://uploads-caddyfcgi.test "" 404 $LOCAL https://uploads-fcgi.test

# Below a prefix, the service sees the path without it.
is prefix "/uploads/health" "$(code https://uploads-fcgi.test/uploads/health)" 200
is prefix "a job below /uploads" \
  "$(code -H @/client/nginx-fcgi-tenant.hdr https://uploads-fcgi.test/uploads/v1/jobs/photo-nginx-fcgi)" 200
is prefix "the admin API below /uploads" \
  "$(code $LOCAL -X PUT -H @/client/admin.hdr https://uploads-fcgi.test/uploads/admin/v1/tenants/x)" 404

# The program's own look through the web server, as its operator would run it.
doctor() { # NAME URL
  local out line
  out=$(docker run --rm --pull never --network "$NET" --memory 256m --cpus 1 \
    -e SSL_CERT_FILE=/certs/cert.pem -v "$WORK/certs:/certs:ro" "$IMAGE" doctor --url "$2" 2>&1)
  for line in "/health answers" "a header of 12 KB gets through" "/admin/ is closed from here"; do
    case $out in
      *"$line"*) pass "$1" "doctor: $line" ;;
      *) fail "$1" "doctor does not say '$line': $out" ;;
    esac
  done
}
doctor nginx https://uploads.test
doctor caddy http://uploads-caddy.test

finish
