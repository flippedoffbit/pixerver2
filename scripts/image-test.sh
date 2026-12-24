#!/usr/bin/env bash
# Black-box test of a pixerver2 Docker image.
#
#   ./image-test.sh IMAGE
#
# Needs bash, curl, python3 (stdlib only) and docker 20.10+. Never pulls.
# Creates one container, one volume and one network, all with the same random
# suffix (pixerver-test-*-<random>), and one mktemp directory. The EXIT trap
# removes exactly those, by full name. The service is published on 127.0.0.1
# only, on a random free port.
#
# Outbound traffic: one PUT of a 16-pixel-wide generated gradient to
# https://example.com/pixerver-test/ (the service retries only on 429, 5xx
# and connection errors, at most 3 attempts in total).
#
# Callbacks are not tested. The receiver would have to listen on a
# non-loopback address (the docker bridge) to be reachable from the
# container, and the service refuses private addresses by default anyway.

set -u -o pipefail
umask 077

if [ "$#" -ne 1 ] || [ -z "$1" ] || [ "${1#-}" != "$1" ]; then
  echo "usage: $0 IMAGE" >&2
  exit 2
fi
IMAGE=$1

for tool in docker curl python3 mktemp timeout; do
  command -v "$tool" >/dev/null 2>&1 || { echo "missing tool: $tool" >&2; exit 2; }
done
if ! docker image inspect "$IMAGE" >/dev/null; then
  echo "image '$IMAGE' is not available locally (this script never pulls)" >&2
  exit 2
fi

new_token() { python3 -I -c 'import secrets; print(secrets.token_hex(24))'; }
RUN_ID=$(python3 -I -c 'import secrets; print(secrets.token_hex(6))') || exit 2
ADMIN_TOKEN=$(new_token) || exit 2
[ "${#RUN_ID}" -eq 12 ] || { echo "could not generate a run id" >&2; exit 2; }

CONTAINER="pixerver-test-svc-$RUN_ID"
VOLUME="pixerver-test-data-$RUN_ID"
NETWORK="pixerver-test-net-$RUN_ID"
TENANT="pixerver-test"
WORK=""
TRIED_CONTAINER=0
TRIED_VOLUME=0
TRIED_NETWORK=0
FAILURES=0

# The flags are set just before each create, so an interrupted create is
# still cleaned up. The random suffix means the names cannot be anyone else's.
cleanup() {
  local rc=$? left=0
  trap - EXIT
  trap '' INT TERM HUP
  if [ "$TRIED_CONTAINER" -eq 1 ]; then
    docker rm -f "$CONTAINER" >/dev/null 2>&1
    if docker container inspect "$CONTAINER" >/dev/null 2>&1; then
      echo "WARNING: could not remove container $CONTAINER" >&2; left=1
    fi
  fi
  if [ "$TRIED_VOLUME" -eq 1 ]; then
    docker volume rm "$VOLUME" >/dev/null 2>&1
    if docker volume inspect "$VOLUME" >/dev/null 2>&1; then
      echo "WARNING: could not remove volume $VOLUME" >&2; left=1
    fi
  fi
  if [ "$TRIED_NETWORK" -eq 1 ]; then
    docker network rm "$NETWORK" >/dev/null 2>&1
    if docker network inspect "$NETWORK" >/dev/null 2>&1; then
      echo "WARNING: could not remove network $NETWORK" >&2; left=1
    fi
  fi
  if [ -n "$WORK" ] && [ -d "$WORK" ]; then
    rm -rf -- "$WORK"
  fi
  if [ "$left" -ne 0 ] && [ "$rc" -eq 0 ]; then rc=1; fi
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

WORK=$(mktemp -d "${TMPDIR:-/tmp}/pixerver-test-XXXXXXXXXX") || exit 2

pass() { echo "PASS  $1: $2"; }
fail() { echo "FAIL  $1: $2"; FAILURES=$((FAILURES + 1)); }
info() { echo "INFO  $1"; }
finish() {
  if [ "$FAILURES" -gt 0 ]; then
    echo "---- last container log lines"
    docker logs --tail 30 "$CONTAINER" 2>&1
    echo "---- $FAILURES check(s) failed"
    exit 1
  fi
  echo "---- all checks passed"
  exit 0
}

# ---------------------------------------------------------------------------
# Python helper (stdlib only)

cat > "$WORK/helper.py" <<'PY'
import json, os, re, struct, sys, zlib


def png(width, height, path):
    rows = bytearray()
    for y in range(height):
        rows.append(0)
        for x in range(width):
            rows += bytes((x * 255 // (width - 1), y * 255 // (height - 1),
                           255 - x * 255 // (width - 1)))

    def chunk(kind, data):
        return (struct.pack(">I", len(data)) + kind + data +
                struct.pack(">I", zlib.crc32(kind + data) & 0xFFFFFFFF))

    with open(path, "wb") as f:
        f.write(b"\x89PNG\r\n\x1a\n" +
                chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)) +
                chunk(b"IDAT", zlib.compress(bytes(rows), 9)) + chunk(b"IEND", b""))


def load(path):
    with open(path, encoding="utf-8") as f:
        return json.load(f)


def get(path, *keys):
    node = load(path)
    for key in keys:
        node = node[int(key)] if isinstance(node, list) else node[key]
    print(node if isinstance(node, str) else json.dumps(node))


def watermark(image, out):
    import base64
    with open(image, "rb") as f:
        data = base64.b64encode(f.read()).decode()
    with open(out, "w") as f:
        json.dump({"value": {"image": data, "position": "bottom-right",
                             "opacity": 0.5, "width": 0.2}}, f)


SIZES = {"small": (120, 80), "large": (300, 200)}
TYPES = ("avif", "webp", "jpeg", "jxl", "png")


def job(path):
    d = load(path)
    problems = []
    if d.get("status") != "succeeded":
        problems.append("status is %s %s" % (d.get("status"), d.get("error", "")))
    summary = d.get("summary", {})
    if summary.get("failed") != 0 or summary.get("succeeded") != 10:
        problems.append("summary is %s, expected 10 succeeded and 0 failed" % summary)
    seen = set()
    for o in d.get("outputs", []):
        label = "%s/%s" % (o["job"], o["resolution"])
        seen.add((o["job"], o["resolution"]))
        if (o.get("width"), o.get("height")) != SIZES.get(o["resolution"]):
            problems.append("%s is %sx%s" % (label, o.get("width"), o.get("height")))
        for dest in o["destinations"]:
            if dest["status"] != "stored":
                problems.append("%s: %s" % (label, dest.get("error")))
    if seen != {(t, s) for t in TYPES for s in SIZES}:
        problems.append("unexpected outputs: %s" % sorted(seen))
    if problems:
        sys.exit("; ".join(problems))
    print("10 outputs stored in %s ms" % summary.get("processingMs"))


def magic_ok(kind, b):
    if kind == "avif":
        return b[4:8] == b"ftyp" and b[8:12] in (b"avif", b"avis")
    if kind == "webp":
        return b[:4] == b"RIFF" and b[8:12] == b"WEBP"
    if kind == "jpeg":
        return b[:3] == b"\xff\xd8\xff"
    if kind == "jxl":
        return b[:2] == b"\xff\x0a" or b[:12] == b"\x00\x00\x00\x0cJXL \r\n\x87\n"
    return kind == "png" and b[:8] == b"\x89PNG\r\n\x1a\n"


def files(path, root):
    d = load(path)
    problems, count, total = [], 0, 0
    for o in d["outputs"]:
        key = o["destinations"][0]["key"]
        if not re.fullmatch(r"upload-[0-9]+/[a-z]+/[a-z]+\.[a-z]+", key):
            problems.append("unexpected key %r" % key)
            continue
        try:
            with open(os.path.join(root, key), "rb") as f:
                data = f.read()
        except OSError as e:
            problems.append("%s: %s" % (key, e.strerror))
            continue
        if not data:
            problems.append("%s is empty" % key)
        elif not magic_ok(o["job"], data):
            problems.append("%s has magic %s" % (key, data[:12].hex()))
        elif len(data) != o["bytes"]:
            problems.append("%s has %d bytes, reported %d" % (key, len(data), o["bytes"]))
        count += 1
        total += len(data)
    if count != 10:
        problems.append("read %d files, expected 10" % count)
    if problems:
        sys.exit("; ".join(problems))
    print("%d files, %d bytes, magic bytes and sizes match" % (count, total))


def bearer(path, key, out):
    with open(out, "w") as f:
        f.write("Authorization: Bearer %s\n" % load(path)[key])


def token(answer, upload_id, request, tenant, out):
    """Signs an upload token as a tenant's backend would: the claims are the
    request plus the name and the expiry of one upload."""
    import base64, hashlib, hmac, time

    def part(data):
        return base64.urlsafe_b64encode(data).rstrip(b"=").decode()

    claims = dict(load(request), jti=upload_id, exp=int(time.time()) + 600)
    signed = part(b'{"alg":"HS256","typ":"JWT"}') + "." + part(json.dumps(claims).encode())
    mac = hmac.new(load(answer)["secret"].encode(), signed.encode(), hashlib.sha256).digest()
    with open(out, "w") as f:
        f.write("Authorization: Bearer %s.%s\nX-Pixerver-Tenant: %s\n" % (signed, part(mac), tenant))


def desterror(path):
    d = load(path)
    if d.get("error"):
        sys.exit("job error: %s" % d["error"])
    dest = d["outputs"][0]["destinations"][0]
    text = "STORED" if dest["status"] == "stored" else dest["error"]
    print(" ".join(text.split())[:200])


cmd, args = sys.argv[1], sys.argv[2:]
try:
    if cmd == "png":
        png(int(args[0]), int(args[1]), args[2])
    else:
        {"get": get, "watermark": watermark, "job": job, "files": files,
         "desterror": desterror, "bearer": bearer, "token": token}[cmd](*args)
except (KeyError, IndexError, TypeError, ValueError, OSError) as e:
    sys.exit("%s: %s: %s" % (cmd, type(e).__name__, e))
PY
helper() { python3 -I "$WORK/helper.py" "$@"; }

# ---------------------------------------------------------------------------
# HTTP helpers. Tokens go through 0600 files, never through argv.

printf 'Authorization: Bearer %s\n' "$ADMIN_TOKEN" > "$WORK/admin.hdr"
BASE=""
CODE=""

# api admin|tenant|upload METHOD PATH OUTFILE [curl args...]; sets CODE (000: no
# answer). tenant.hdr and upload.hdr are written once the service issued them.
api() {
  local who=$1 method=$2 path=$3 out=$4
  shift 4
  : > "$out"
  CODE=$(curl -q -s --noproxy '*' --max-time 30 -X "$method" -H "@$WORK/$who.hdr" \
    -o "$out" -w '%{http_code}' "$@" "$BASE$path")
}

find_base() {
  local addr
  addr=$(docker port "$CONTAINER" 8080/tcp 2>/dev/null | head -n 1)
  case "$addr" in
    127.0.0.1:[0-9]*) BASE="http://$addr" ;;
    *) return 1 ;;
  esac
}

# The published port changes on every start, so it is read again each time.
wait_healthy() {
  local deadline=$((SECONDS + 30))
  while [ "$SECONDS" -lt "$deadline" ]; do
    [ "$(docker inspect -f '{{.State.Running}}' "$CONTAINER" 2>/dev/null)" = true ] || return 1
    if find_base &&
       [ "$(curl -q -s --noproxy '*' --max-time 3 -o /dev/null -w '%{http_code}' "$BASE/health")" = 200 ]; then
      return 0
    fi
    sleep 0.25
  done
  return 1
}

# submit IMAGE SPEC; signs an upload token for the request and uploads with it.
# Sets JOB_ID and UPLOAD_ID, or REASON on failure
UPLOADS=0
submit() {
  JOB_ID=""
  UPLOADS=$((UPLOADS + 1))
  UPLOAD_ID="upload-$UPLOADS"
  if ! helper token "$WORK/secret.json" "$UPLOAD_ID" "$2" "$TENANT" "$WORK/upload.hdr"; then
    REASON="could not sign an upload token"
    return 1
  fi
  api upload POST /v1/jobs "$WORK/submit.json" -F "file=@$1;type=image/png"
  if [ "$CODE" != 202 ]; then
    REASON="submit returned HTTP $CODE: $(head -c 300 "$WORK/submit.json")"
    return 1
  fi
  JOB_ID=$(helper get "$WORK/submit.json" jobId 2>&1)
  if ! [[ "$JOB_ID" =~ ^[0-9a-z]{26}$ ]]; then
    REASON="unexpected job id: $JOB_ID"
    JOB_ID=""
    return 1
  fi
}

# settle ID OUTFILE; polls until the job is finished, or sets REASON
settle() {
  local deadline=$((SECONDS + 150)) status=""
  while [ "$SECONDS" -lt "$deadline" ]; do
    api tenant GET "/v1/jobs/$1" "$2"
    if [ "$CODE" != 200 ]; then
      REASON="polling returned HTTP $CODE"
      return 1
    fi
    status=$(helper get "$2" status 2>&1)
    case "$status" in
      succeeded|partial|failed) return 0 ;;
    esac
    sleep 0.5
  done
  REASON="job still '$status' after 150 s"
  return 1
}

# network_job CONFIG_KEY; one tiny PNG to an http backend. Sets RESULT to the
# destination error (or STORED), or REASON on failure.
network_job() {
  RESULT=""
  cat > "$WORK/net.json" <<EOF
{"backends": {"http": {"configKey": "$1"}},
 "resolutions": {"tiny": {"width": 16}},
 "conversionJobs": [{"type": "png", "name": "png", "resolutions": ["tiny"],
                     "destinationBackends": ["http"]}]}
EOF
  submit "$WORK/tiny.png" "$WORK/net.json" || return 1
  settle "$JOB_ID" "$WORK/net-status.json" || return 1
  if ! RESULT=$(helper desterror "$WORK/net-status.json" 2>&1); then
    REASON=$RESULT
    return 1
  fi
}

echo "image $IMAGE, run id $RUN_ID"

# ---------------------------------------------------------------------------
# 1. Image metadata

user=$(docker image inspect -f '{{.Config.User}}' "$IMAGE")
size=$(docker image inspect -f '{{.Size}}' "$IMAGE")
if [ "$user" = "65532:65532" ]; then
  pass "1 image" "runs as $user, size $size bytes ($((size / 1048576)) MiB)"
else
  fail "1 image" "runs as '$user', expected 65532:65532; size $size bytes"
fi

# ---------------------------------------------------------------------------
# 2. Start, /health, subcommands

helper png 600 400 "$WORK/photo.png" && helper png 32 24 "$WORK/tiny.png" ||
  { fail "setup" "could not generate the test images"; exit 1; }

TRIED_NETWORK=1
docker network create "$NETWORK" >/dev/null || { fail "setup" "network create failed"; exit 1; }
TRIED_VOLUME=1
docker volume create "$VOLUME" >/dev/null || { fail "setup" "volume create failed"; exit 1; }

# "-e NAME" without a value takes it from this environment, not from argv.
# Two workers match --cpus 2; the default would be the host's CPU count.
# Without retries a refused write ends the job at once instead of in minutes.
export PIXERVER_ADMIN_TOKEN=$ADMIN_TOKEN
TRIED_CONTAINER=1
if ! docker run -d --pull never --name "$CONTAINER" \
    --memory 1g --memory-swap 1g --cpus 2 --pids-limit 256 \
    --read-only --cap-drop ALL --security-opt no-new-privileges \
    --network "$NETWORK" -p 127.0.0.1::8080 -v "$VOLUME:/data" \
    -e PIXERVER_ADMIN_TOKEN -e PIXERVER_WORKERS=2 -e PIXERVER_JOB_RETRY_MIN=off \
    "$IMAGE" >/dev/null; then
  fail "2 start" "docker run failed"
  finish
fi
unset PIXERVER_ADMIN_TOKEN

if ! wait_healthy; then
  fail "2 health" "/health did not answer 200 within 30 s, or the container exited"
  finish
fi
pass "2 health" "/health answers on $BASE"

if timeout 15 docker exec "$CONTAINER" /pixerver2 healthcheck >/dev/null 2>&1; then
  pass "2 healthcheck" "exit code 0"
else
  fail "2 healthcheck" "exit code $?"
fi
version=$(timeout 15 docker exec "$CONTAINER" /pixerver2 version 2>&1)
rc=$?
if [ "$rc" -eq 0 ] && [[ "$version" == "pixerver2 "* ]]; then
  pass "2 version" "$version"
else
  fail "2 version" "exit code $rc, output '$version'"
fi

# ---------------------------------------------------------------------------
# 3. Admin API

api admin PUT "/admin/v1/tenants/$TENANT" "$WORK/tenant.json"
if [ "$CODE" = 201 ] && helper bearer "$WORK/tenant.json" token "$WORK/tenant.hdr"; then
  pass "3 tenant" "created, with a tenant token"
else
  fail "3 tenant" "HTTP $CODE"
  finish
fi

# The tenant sets itself up with that token: a signing secret for upload tokens.
api tenant PUT /v1/secrets/main "$WORK/secret.json"
if [ "$CODE" = 201 ] && [[ "$(helper get "$WORK/secret.json" secret 2>/dev/null)" == pxs_* ]]; then
  pass "3 secret" "signing secret issued"
else
  fail "3 secret" "HTTP $CODE"
  finish
fi

echo '{"value": {"path": "out"}}' > "$WORK/key-dir.json"
echo '{"value": {"url": "https://example.com/pixerver-test/"}}' > "$WORK/key-example.json"
echo '{"value": {"url": "http://169.254.169.254/"}}' > "$WORK/key-metadata.json"
helper watermark "$WORK/tiny.png" "$WORK/key-watermark.json"
KEYS=4
bad=""
for key in dir watermark example metadata; do
  api admin PUT "/admin/v1/tenants/$TENANT/keys/$key" "$WORK/out.json" \
    --data-binary "@$WORK/key-$key.json"
  [ "$CODE" = 204 ] || bad="$bad $key: HTTP $CODE $(head -c 200 "$WORK/out.json");"
done
if [ -z "$bad" ]; then
  pass "3 keys" "directory, watermark and two http keys set"
else
  fail "3 keys" "$bad"
fi

# ---------------------------------------------------------------------------
# 4. Conversion job

cat > "$WORK/request.json" <<'EOF'
{"backends": {"directory": {"configKey": "dir"}},
 "transformers": {"watermark": "watermark"},
 "resolutions": {"small": {"width": 120}, "large": {"width": 300}},
 "conversionJobs": [
  {"type": "avif", "name": "avif", "resolutions": ["small", "large"],
   "transformers": ["watermark"], "destinationBackends": ["directory"]},
  {"type": "webp", "name": "webp", "resolutions": ["small", "large"], "destinationBackends": ["directory"]},
  {"type": "jpeg", "name": "jpeg", "resolutions": ["small", "large"], "destinationBackends": ["directory"]},
  {"type": "jxl", "name": "jxl", "resolutions": ["small", "large"], "destinationBackends": ["directory"]},
  {"type": "png", "name": "png", "resolutions": ["small", "large"], "destinationBackends": ["directory"]}]}
EOF
MAIN_JOB=""
MAIN_UPLOAD=""
if submit "$WORK/photo.png" "$WORK/request.json" && settle "$JOB_ID" "$WORK/status.json"; then
  MAIN_JOB=$JOB_ID
  MAIN_UPLOAD=$UPLOAD_ID
  if out=$(helper job "$WORK/status.json" 2>&1); then
    pass "4 job" "$out"
  else
    fail "4 job" "$out"
  fi
else
  fail "4 job" "$REASON"
fi

# An upload token works once, and afterwards still reads its own job.
if [ -n "$MAIN_JOB" ]; then
  api upload POST /v1/jobs "$WORK/out.json" -F "file=@$WORK/tiny.png;type=image/png"
  again=$CODE
  api upload GET "/v1/jobs/$MAIN_UPLOAD" "$WORK/out.json"
  if [ "$again" = 409 ] && [ "$CODE" = 200 ]; then
    pass "4 upload token" "a second upload is refused (409), its own job is readable"
  else
    fail "4 upload token" "second upload: HTTP $again (expected 409), own job: HTTP $CODE"
  fi
fi

# ---------------------------------------------------------------------------
# 5. Output files

if [ -z "$MAIN_JOB" ]; then
  fail "5 files" "not checked, the job did not finish"
else
  mkdir "$WORK/outputs"
  if ! out=$(docker cp "$CONTAINER:/data/tenants/$TENANT/out/$MAIN_UPLOAD" "$WORK/outputs/" 2>&1); then
    fail "5 files" "docker cp failed: $out"
  elif out=$(helper files "$WORK/status.json" "$WORK/outputs" 2>&1); then
    pass "5 files" "$out"
  else
    fail "5 files" "$out"
  fi
fi

# ---------------------------------------------------------------------------
# 6. DNS and trust store: any HTTP status proves both worked

if ! network_job example; then
  fail "6 https" "$REASON"
elif [[ "$RESULT" =~ returned\ HTTP\ ([1-5][0-9][0-9]) ]]; then
  pass "6 https" "example.com answered HTTP ${BASH_REMATCH[1]}, so DNS and TLS work"
elif [ "$RESULT" = STORED ]; then
  pass "6 https" "example.com accepted the upload (2xx), so DNS and TLS work"
elif [[ "$RESULT" == *"does not resolve"* ]]; then
  fail "6 https" "DNS error: $RESULT"
else
  fail "6 https" "no HTTP status (certificate or connection error): $RESULT"
fi

# ---------------------------------------------------------------------------
# 7. Private network refusal

if ! network_job metadata; then
  fail "7 private network" "$REASON"
elif [[ "$RESULT" == *non-public* ]]; then
  pass "7 private network" "$RESULT"
else
  fail "7 private network" "expected a non-public refusal, got: $RESULT"
fi

# ---------------------------------------------------------------------------
# 9. Peak memory (before the stop, because a restart gets a new cgroup)

peak=""
pid=$(docker inspect -f '{{.State.Pid}}' "$CONTAINER" 2>/dev/null)
if [ -n "$pid" ] && [ "$pid" != 0 ] && [ -r "/proc/$pid/cgroup" ]; then
  v2=$(awk -F: '$1 == "0" {print $3; exit}' "/proc/$pid/cgroup")
  v1=$(awk -F: '$2 == "memory" {print $3; exit}' "/proc/$pid/cgroup")
  # Require the container's own cgroup, never a parent or the root one.
  id=$(docker inspect -f '{{.Id}}' "$CONTAINER")
  if [[ "$v2" == *"$id"* ]] && [ -r "/sys/fs/cgroup$v2/memory.peak" ]; then
    peak=$(cat "/sys/fs/cgroup$v2/memory.peak")
  elif [[ "$v1" == *"$id"* ]] && [ -r "/sys/fs/cgroup/memory$v1/memory.max_usage_in_bytes" ]; then
    peak=$(cat "/sys/fs/cgroup/memory$v1/memory.max_usage_in_bytes")
  fi
fi
if [[ "$peak" =~ ^[0-9]+$ ]]; then
  info "9 memory: peak $((peak / 1048576)) MiB (cgroup, includes page cache)"
else
  info "9 memory: no peak available; current $(docker stats --no-stream --format '{{.MemUsage}}' "$CONTAINER" 2>/dev/null)"
fi

# ---------------------------------------------------------------------------
# 8. Stop, start, persistence

t0=$(python3 -I -c 'import time; print(time.monotonic_ns() // 1000000)')
docker stop -t 10 "$CONTAINER" >/dev/null
rc=$?
t1=$(python3 -I -c 'import time; print(time.monotonic_ns() // 1000000)')
ms=$((t1 - t0))
state=$(docker inspect -f '{{.State.Status}} {{.State.ExitCode}} {{.State.OOMKilled}}' "$CONTAINER")
if [ "$rc" -eq 0 ] && [ "$state" = "exited 0 false" ] && [ "$ms" -lt 5000 ]; then
  pass "8 stop" "exit code 0 in $ms ms"
else
  fail "8 stop" "docker stop returned $rc after $ms ms; status, exit code, OOM-killed: $state"
fi

if ! docker start "$CONTAINER" >/dev/null || ! wait_healthy; then
  fail "8 restart" "the container did not become healthy again"
  finish
fi
pass "8 restart" "healthy again on $BASE"

if [ -z "$MAIN_JOB" ]; then
  fail "8 job record" "not checked, the job did not finish"
else
  api tenant GET "/v1/jobs/$MAIN_JOB" "$WORK/status2.json"
  if [ "$CODE" = 200 ] && out=$(helper job "$WORK/status2.json" 2>&1); then
    pass "8 job record" "still succeeded after the restart"
  else
    fail "8 job record" "HTTP $CODE: $(head -c 300 "$WORK/status2.json")"
  fi
fi

api admin GET "/admin/v1/tenants/$TENANT" "$WORK/out.json"
count=$(helper get "$WORK/out.json" keys 2>&1)
if [ "$CODE" = 200 ] && [ "$count" = "$KEYS" ]; then
  pass "8 tenant" "still there with $count keys"
else
  fail "8 tenant" "HTTP $CODE, keys: $count (expected $KEYS)"
fi

finish
