## Black-box end-to-end test of the real daemon: builds src/pixerver2.nim,
## starts it as a separate process configured only through environment
## variables (as in the container), and drives it over HTTP like a client:
## admin provisioning, upload, polling, callback delivery and every storage
## backend (directory, HTTP, S3, Azure, FTPS, and SFTP when sshd exists),
## then SIGTERM, restart with the same state database, and the outbound
## network policy with private networks disallowed.

import std/[asyncdispatch, asynchttpserver, base64, httpclient, json, os, osproc,
            streams, strtabs, strutils, tables, times]
import std/[exitprocs, nativesockets, net]
import unittest

import pixerver2/imagecodecs
import pixerver2/pipeline
import pixerver2/rawimage
import pixerver2/statedb
import pixerver2/ids
import pixerver2/uploadtoken
import pixerver2/fastcgi
import ./fakes
import ./ftpfake

const
  DaemonPort = 18760
  HookPort = 18761
  StorePort = 18762
  FtpsPort = 18763
  SshPort = 18764
  Base = "http://127.0.0.1:" & $DaemonPort
  StoreBase = "http://127.0.0.1:" & $StorePort
  AdminToken = "admin-token-0123456789abcdef"
  AzureKey = "azure-test-account-key-0123456789"

let root = currentSourcePath().parentDir().parentDir()
let work = getTempDir() / ("pixerver-daemon-" & $getCurrentProcessId())
removeDir(work)
createDir(work)
let dataDir = work / "data"
let binary = root / "tests" / "pixerver2_daemon"
writeFile(work / "cert.pem", TestCert)
writeFile(work / "key.pem", TestKey)

# ---------------------------------------------------------------------------
# Build and run the daemon

block build:
  let (output, code) = execCmdEx("nim c --hints:off --path:src -d:NimblePkgVersion=e2e-test -o:" &
                                 quoteShell(binary) & " " &
                                 quoteShell(root / "src" / "pixerver2.nim"),
                                 workingDir = root)
  if code != 0:
    echo output
    quit("could not build the daemon", 1)

proc daemonEnv(allowPrivate: bool): StringTableRef =
  result = newStringTable()
  for k, v in envPairs():
    result[k] = v
  result["PIXERVER_HOST"] = "127.0.0.1"
  result["PIXERVER_PORT"] = $DaemonPort
  result["PIXERVER_DATA_DIR"] = dataDir
  result["PIXERVER_ADMIN_TOKEN"] = AdminToken
  result["PIXERVER_WORKERS"] = "2"
  result["SSL_CERT_FILE"] = work / "cert.pem" # trust the FTPS test server
  if allowPrivate:
    result["PIXERVER_ALLOW_PRIVATE_NETWORKS"] = "true"
  elif result.hasKey("PIXERVER_ALLOW_PRIVATE_NETWORKS"):
    result.del("PIXERVER_ALLOW_PRIVATE_NETWORKS")

proc call(meth: HttpMethod; path, token: string; body = ""): (int, JsonNode) =
  let client = newAsyncHttpClient()
  try:
    client.headers = newHttpHeaders({"Authorization": "Bearer " & token,
                                     "Content-Type": "application/json"})
    let resp = waitFor client.request(Base & path, meth, body)
    let text = waitFor resp.body
    (resp.code.int, if text.len > 0: parseJson(text) else: newJNull())
  finally:
    client.close()

proc healthy(): bool =
  let client = newAsyncHttpClient()
  try:
    let resp = waitFor client.get(Base & "/health")
    resp.code == Http200
  except CatchableError:
    false
  finally:
    client.close()

proc startDaemon(allowPrivate: bool): Process =
  result = startProcess(binary, workingDir = work, env = daemonEnv(allowPrivate),
                        options = {poStdErrToStdOut})
  for _ in 0 ..< 200:
    if healthy(): return
    waitFor sleepAsync(25)
  echo result.outputStream.readAll()
  quit("the daemon did not become healthy", 1)

proc stopDaemon(p: Process): (int, string) =
  p.terminate() # SIGTERM
  let code = p.waitForExit(5000)
  let output = p.outputStream.readAll()
  p.close()
  (code, output)

# The tenant token and the signing secret come from the service.
var AcmeToken, acmeSecret: string

proc mint(spec: JsonNode; id = newJobId()): string =
  ## What the tenant's backend does: the request, signed.
  var claims = spec.copy()
  claims["jti"] = %id
  claims["exp"] = %(getTime().toUnix() + 300)
  signUploadToken(acmeSecret, claims)

proc upload(token, image: string): (int, JsonNode) =
  ## What the tenant's user does.
  let client = newAsyncHttpClient()
  try:
    client.headers = newHttpHeaders({"Authorization": "Bearer " & token,
                                     "X-Pixerver-Tenant": "acme"})
    var form = newMultipartData()
    form.add("file", image, "photo.jpg", "image/jpeg", useStream = false)
    let resp = waitFor client.post(Base & "/v1/jobs", multipart = form)
    (resp.code.int, parseJson(waitFor resp.body))
  finally:
    client.close()

proc submit(image: string; spec: JsonNode): (int, JsonNode) =
  upload(mint(spec), image)

proc settle(id: string): JsonNode =
  ## Polls until the job and its callback are final; the event loop keeps
  ## serving the fake backends meanwhile.
  for _ in 0 ..< 600:
    let (code, body) = call(HttpGet, "/v1/jobs/" & id, AcmeToken)
    doAssert code == 200, $body
    if body["status"].getStr() notin ["queued", "running"] and
        (not body.hasKey("callback") or body["callback"]["status"].getStr() != "pending"):
      return body
    waitFor sleepAsync(50)
  raise newException(AssertionDefect, "job did not settle")

# ---------------------------------------------------------------------------
# Fake backends (served by this process's event loop)

let (hookServer, hooks) = startHookServer(HookPort)
let (storeServer, store) = startStoreServer(StorePort)
let ftps = newFakeFtp("acme", "ftp-pass-123",
                      newContext(certFile = work / "cert.pem", keyFile = work / "key.pem",
                                 verifyMode = CVerifyNone), requireTls = true)
asyncCheck ftps.serve(FtpsPort)

# SFTP: a throwaway OpenSSH server with key-only auth, when available.
var sshd: Process = nil
var sftpKey, sftpFingerprint: string
let sftpDir = work / "sftp"
block sftpSetup:
  let sshdPath = if fileExists("/usr/sbin/sshd"): "/usr/sbin/sshd" else: findExe("sshd")
  let keygen = findExe("ssh-keygen")
  if sshdPath.len == 0 or keygen.len == 0:
    break sftpSetup
  for name in ["host", "client"]:
    discard execProcess(keygen, args = ["-q", "-t", "ed25519", "-N", "", "-C", "t",
                                        "-f", work / name], options = {poUsePath})
  copyFile(work / "client.pub", work / "authorized_keys")
  writeFile(work / "sshd_config", ("Port $1\nListenAddress 127.0.0.1\nHostKey $2/host\n" &
    "AuthorizedKeysFile $2/authorized_keys\nPasswordAuthentication no\n" &
    "KbdInteractiveAuthentication no\nUsePAM no\nStrictModes no\n" &
    "Subsystem sftp internal-sftp\nPidFile $2/sshd.pid\n") % [$SshPort, work])
  sshd = startProcess(sshdPath, args = ["-D", "-e", "-f", work / "sshd_config"],
                      options = {poStdErrToStdOut})
  sftpKey = readFile(work / "client")
  sftpFingerprint = execProcess(keygen, args = ["-lf", work / "host.pub"],
                                options = {poUsePath}).splitWhitespace()[1]
  waitFor sleepAsync(300)
let haveSftp = sshd != nil and sshd.running
echo "  sftp backend: ", (if haveSftp: "covered (local sshd)" else: "skipped (no sshd)")

# ---------------------------------------------------------------------------

proc fullSpec(): JsonNode =
  result = %*{
    "backends": {
      "directory": {"configKey": "dir"},
      "http": {"configKey": "http-store", "credentialsKey": "http-secret"},
      "s3": {"configKey": "s3-store", "credentialsKey": "s3-secret"},
      "azure": {"configKey": "azure-store", "credentialsKey": "azure-secret"},
      "ftp:secure": {"configKey": "ftps-store", "credentialsKey": "ftps-secret"}},
    "transformers": {"crop:square": "square"},
    "resolutions": {"small": {"width": 32}, "thumb": {"width": 16, "height": 16, "fit": "cover"}},
    "keepOriginal": {"keep": true, "destinationBackend": "directory"},
    "conversionJobs": [
      {"type": "avif", "resolutions": ["small"],
       "destinationBackends": ["directory", "http", "s3", "azure", "ftp:secure"]},
      {"type": "webp", "name": "square", "resolutions": ["thumb"],
       "transformers": ["crop:square"], "destinationBackends": ["directory"]}],
    "callbackUrl": "http://127.0.0.1:" & $HookPort & "/done",
    "callbackCredentialsKey": "cb"}
  if haveSftp:
    result["backends"]["sftp"] = %*{"configKey": "sftp-store", "credentialsKey": "sftp-secret"}
    result["conversionJobs"][0]["destinationBackends"].add %"sftp"

var daemon: Process
var firstJob, firstToken: string

# Clean up on every exit path, including a crash or a failed quit().
addExitProc(proc () =
  for p in [daemon, sshd]:
    if p != nil:
      try:
        if p.running:
          p.terminate()
          discard p.waitForExit(3000)
      except CatchableError, OSError: discard
  try: removeFile(binary) except OSError: discard
  try: removeDir(work) except OSError: discard)

suite "daemon end to end":
  test "version and healthcheck subcommands":
    let (version, vcode) = execCmdEx(quoteShell(binary) & " version")
    check vcode == 0
    check "e2e-test" in version
    daemon = startDaemon(allowPrivate = true)
    let env = daemonEnv(true)
    let hc = startProcess(binary, args = ["healthcheck"], env = env)
    check hc.waitForExit(5000) == 0
    hc.close()

  test "a job reaches every backend and the callback":
    for (key, value) in [
        ("dir", %*{"path": "out"}),
        ("cb", %"hook-secret-1"),
        ("square", %*{"aspectRatio": "1:1"}),
        ("http-store", %*{"url": StoreBase & "/upload/"}),
        ("http-secret", %"http-bearer-xyz"),
        ("s3-store", %*{"bucket": "media", "endpoint": StoreBase, "region": "eu-west-1"}),
        ("s3-secret", %*{"accessKeyId": "AKIDEXAMPLE", "secretAccessKey": "s3-secret-key"}),
        ("azure-store", %*{"account": "acmestore", "container": "images",
                           "endpoint": StoreBase & "/acmestore"}),
        ("azure-secret", %*{"accountKey": base64.encode(AzureKey)}),
        ("ftps-store", %*{"host": "127.0.0.1", "port": FtpsPort, "path": "media"}),
        ("ftps-secret", %*{"username": "acme", "password": "ftp-pass-123"}),
        ("sftp-store", %*{"host": "127.0.0.1", "port": SshPort, "path": sftpDir,
                          "hostKeySha256": sftpFingerprint}),
        ("sftp-secret", %*{"username": getEnv("USER", getEnv("LOGNAME")),
                           "privateKey": sftpKey})]:
      if key.startsWith("sftp") and not haveSftp: continue
      if key == "dir":
        # The operator onboards the tenant; the tenant does the rest itself.
        let (code, created) = call(HttpPut, "/admin/v1/tenants/acme", AdminToken)
        check code == 201
        AcmeToken = created["token"].getStr()
        acmeSecret = call(HttpPut, "/v1/secrets/main", AcmeToken)[1]["secret"].getStr()
      check call(HttpPut, "/v1/keys/" & key, AcmeToken, $(%*{"value": value}))[0] == 204

    # 48x32 pixels stored with EXIF orientation 6: displayed as 32x48.
    firstToken = mint(fullSpec(), "first-upload") # the tenant's own name for it
    let (code, accepted) = upload(firstToken, gradientJpeg(48, 32, orientation = 6))
    check code == 202
    firstJob = accepted["uploadId"].getStr()
    check firstJob == "first-upload"
    let done = settle(firstJob)
    checkpoint($done)
    check done["status"].getStr() == "succeeded"
    check done["source"]["orientation"].getInt() == 6
    check done["summary"]["failed"].getInt() == 0
    let avif = done["outputs"][0]
    check avif["width"].getInt() == 32
    check avif["height"].getInt() == 48
    check avif["destinations"].len == (if haveSftp: 6 else: 5)
    for d in avif["destinations"]:
      check d["status"].getStr() == "stored"
    check done["callback"]["status"].getStr() == "delivered"

    let key = firstJob & "/avif/small.avif"
    check fileExists(dataDir / "tenants" / "acme" / "out" / firstJob / "avif" / "small.avif")
    check fileExists(dataDir / "tenants" / "acme" / "out" / firstJob / "original.jpg")
    check fileExists(dataDir / "tenants" / "acme" / "out" / firstJob / "square" / "thumb.webp")
    var paths: seq[string]
    for r in store.requests:
      paths.add r.path
      check r.headers["content-type"] == "image/avif"
      if r.path.startsWith("/media/"):
        check r.headers.joined("authorization", ",").startsWith("AWS4-HMAC-SHA256 ")
      elif r.path.startsWith("/acmestore/"):
        check r.headers["authorization"].startsWith("SharedKey acmestore:")
      else:
        check r.headers["authorization"] == "Bearer http-bearer-xyz"
    check ("/media/" & key) in paths
    check ("/acmestore/images/" & key) in paths
    check ("/upload/" & key) in paths
    check ("/media/" & key) in ftps.files
    check "AUTH TLS" in ftps.commands
    if haveSftp:
      check fileExists(sftpDir / firstJob / "avif" / "small.avif")

    var delivered = 0
    for h in hooks.hooks:
      if firstJob in h.body:
        inc delivered
        check h.auth == "Bearer hook-secret-1"
    check delivered == 1
    for secret in ["s3-secret-key", "http-bearer-xyz", "ftp-pass-123", "hook-secret-1"]:
      check secret notin $done

  test "SIGTERM stops it cleanly and state survives a restart":
    let (code, output) = stopDaemon(daemon)
    checkpoint(output)
    check code == 0
    check not healthy()
    let hc = startProcess(binary, args = ["healthcheck"], env = daemonEnv(true))
    check hc.waitForExit(5000) == 1
    hc.close()
    check fileExists(dataDir / "pixerver.db")

    daemon = startDaemon(allowPrivate = false)
    let (pcode, polled) = call(HttpGet, "/v1/jobs/" & firstJob, AcmeToken)
    check pcode == 200
    check polled["status"].getStr() == "succeeded"
    check polled["callback"]["status"].getStr() == "delivered"
    let (tcode, tenant) = call(HttpGet, "/admin/v1/tenants/acme", AdminToken)
    check tcode == 200
    check tenant["keys"].getInt() >= 11
    # The token stays used, and the tenant's secret and token are still known.
    let (again, refused) = upload(firstToken, gradientJpeg(8, 8))
    check again == 409
    check refused["jobId"].getStr() == polled["jobId"].getStr()
    check AcmeToken notin readFile(dataDir / "pixerver.db") # only its hash is kept

  test "without PIXERVER_ALLOW_PRIVATE_NETWORKS, local destinations are refused":
    var spec = fullSpec()
    spec["conversionJobs"] = %*[{"type": "png", "resolutions": ["thumb"],
                                 "destinationBackends": ["directory", "http"]}]
    spec.delete("keepOriginal")
    let before = store.requests.len
    let hooksBefore = hooks.hooks.len
    let (code, accepted) = submit(gradientJpeg(20, 20), spec)
    check code == 202
    let done = settle(accepted["uploadId"].getStr())
    checkpoint($done)
    check done["status"].getStr() == "partial"
    for d in done["outputs"][0]["destinations"]:
      if d["backend"].getStr() == "http":
        check "non-public" in d["error"].getStr()
      else:
        check d["status"].getStr() == "stored"
    check done["callback"]["status"].getStr() == "failed"
    check "non-public" in done["callback"]["error"].getStr()
    check store.requests.len == before
    check hooks.hooks.len == hooksBefore

  test "a second service on the same database is refused":
    let env = daemonEnv(false)
    env["PIXERVER_PORT"] = $(StorePort + 50)
    let second = startProcess(binary, workingDir = work, env = env, options = {poStdErrToStdOut})
    let code = second.waitForExit(20_000)
    check code == 2
    check "another pixerver2" in second.outputStream.readAll()
    second.close()

  test "settings out of range are refused at the start":
    for (name, value) in [("PIXERVER_PORT", "70000"), ("PIXERVER_PORT", "0"),
                          ("PIXERVER_MAX_UPLOAD_MB", "0"), ("PIXERVER_MAX_PENDING_JOBS", "-1"),
                          ("PIXERVER_JOB_RETENTION_DAYS", "-1"), ("PIXERVER_WORKERS", "0"),
                          ("PIXERVER_MAX_JPEG_SCANS", "-1"), ("PIXERVER_MAX_JPEG_SCANS", "many"),
                          ("PIXERVER_MAX_PENDING_PER_TENANT", "0")]:
      checkpoint(name & "=" & value)
      let env = daemonEnv(false)
      env["PIXERVER_PORT"] = $(StorePort + 50)
      env[name] = value
      let p = startProcess(binary, workingDir = work, env = env, options = {poStdErrToStdOut})
      let code = p.waitForExit(20_000)
      if code != 2: p.kill()
      check code == 2
      check name in p.outputStream.readAll()
      p.close()

  test "a stop with SIGTERM is not held against a running job, and images have a limit":
    discard stopDaemon(daemon)
    putEnv("PIXERVER_MAX_IMAGE_MEGAPIXELS", "1")
    daemon = startDaemon(allowPrivate = true)
    var spec = fullSpec()
    spec.delete("keepOriginal")
    spec["resolutions"] = %*{"big": {"width": 900}}
    spec["conversionJobs"] = %*[{"type": "avif", "resolutions": ["big"], "settings": {"speed": 1},
                                 "destinationBackends": ["directory"]}]
    let large = settle(submit(gradientJpeg(1200, 1000), spec)[1]["uploadId"].getStr())
    checkpoint($large)
    check large["status"].getStr() == "failed"
    check "at most 1 megapixels" in large["error"].getStr()
    check "PIXERVER_MAX_IMAGE_MEGAPIXELS" in large["error"].getStr()

    let slow = submit(gradientJpeg(1000, 900), spec)[1]
    let id = slow["uploadId"].getStr()
    while call(HttpGet, "/v1/jobs/" & id, AcmeToken)[1]["status"].getStr() == "queued":
      waitFor sleepAsync(5)
    let (code, output) = stopDaemon(daemon)
    checkpoint(output)
    check code == 0
    let db = openStateDb(dataDir / "pixerver.db")
    check slow["jobId"].getStr() in db.queuedJobs() # it was still running
    check db.queuedJobs().getOrDefault(slow["jobId"].getStr()).starts == 0
    db.close()
    delEnv("PIXERVER_MAX_IMAGE_MEGAPIXELS")
    daemon = startDaemon(allowPrivate = true)
    check settle(id)["status"].getStr() == "succeeded"

  test "killed with work in the queue, it finishes everything after a restart":
    discard stopDaemon(daemon)
    daemon = startDaemon(allowPrivate = true)
    var spec = fullSpec()
    spec.delete("keepOriginal")
    spec["resolutions"] = %*{"big": {"width": 900}}
    spec["conversionJobs"] = %*[{"type": "avif", "resolutions": ["big"], "settings": {"speed": 2},
                                 "destinationBackends": ["directory"]}]
    let photo = gradientJpeg(900, 700)
    var ids: seq[string]
    for _ in 1 .. 8:
      let (code, accepted) = submit(photo, spec)
      check code == 202
      ids.add accepted["uploadId"].getStr()
    daemon.kill() # SIGKILL
    discard daemon.waitForExit(5000)
    daemon.close()
    var waiting = 0
    for _ in walkDir(dataDir / "pixerver.db.uploads"): inc waiting
    echo "  killed with ", waiting, " of 8 jobs unfinished"
    check waiting >= 4

    daemon = startDaemon(allowPrivate = true)
    for id in ids:
      let done = settle(id)
      checkpoint($done)
      check done["status"].getStr() == "succeeded"
      check done["callback"]["status"].getStr() == "delivered"
      check fileExists(dataDir / "tenants" / "acme" / "out" / id / "avif" / "big.avif")
      var delivered = 0
      for h in hooks.hooks:
        if id in h.body: inc delivered
      check delivered >= 1
    for _, path in walkDir(dataDir / "pixerver.db.uploads"):
      checkpoint(path)
      fail()

  test "202 is only sent for a saved upload":
    let uploads = dataDir / "pixerver.db.uploads"
    removeDir(uploads)
    writeFile(uploads, "in the way")
    let (code, body) = submit(gradientJpeg(20, 20), fullSpec())
    checkpoint($body)
    check code == 503
    check "could not save the upload" in $body
    removeFile(uploads)
    check submit(gradientJpeg(20, 20), fullSpec())[0] == 202

suite "command line conversion":

  test "formats lists built-in formats and extensions":
    let (output, code) = execCmdEx(quoteShell(binary) & " formats")
    check code == 0
    check output.splitLines().len == 8 # seven formats and the final newline
    for mime in ["image/jpeg", "image/heif", "image/qoi"]:
      check mime in output

  test "token refuses numbers out of range":
    for args in [@["--minutes", "99999999999999999999"], @["--minutes", "400000000000000000"],
                 @["--minutes", "0"], @["--max-bytes", "99999999999999999999"]]:
      checkpoint($args)
      let p = startProcess(binary, args = @["token"] & args & @["-"],
                           env = {"PIXERVER_SIGNING_SECRET": "a-secret-of-my-own-0123456789abcdef"}.newStringTable,
                           options = {poStdErrToStdOut})
      p.inputStream.write("{}")
      p.inputStream.close()
      check p.waitForExit(20_000) == 2
      check "must be" in p.outputStream.readAll()
      p.close()

  proc convertFrom(input: string; args: seq[string]): tuple[code: int, output: string] =
    ## Runs in an empty environment: the CLI needs no service settings.
    let cwd = work / "cli"
    createDir(cwd)
    let p = startProcess(binary, workingDir = cwd, args = @["convert"] & args,
                         env = newStringTable(), options = {})
    if input.len > 0:
      p.inputStream.write(input)
    p.inputStream.close()
    result.output = p.outputStream.readAll()
    result.code = p.waitForExit(20000)
    if result.code != 0 and result.output.len == 0:
      result.output = p.errorStream.readAll()
    p.close()

  proc convert(args: varargs[string]): tuple[code: int, output: string] =
    convertFrom("", @args)

  proc load(name: string): RawImage =
    let data = readFile(work / "cli" / name)
    decodeSource(data.toOpenArrayByte(0, data.high)).image

  createDir(work / "cli")
  writeFile(work / "cli" / "in.jpg", gradientJpeg(64, 48, orientation = 6))

  test "one input becomes several formats, upright and resized":
    let (code, output) = convert("in.jpg", "a.webp", "a.avif", "a.jxl", "a.png", "a.jpg",
                                 "--width", "24", "--quality=70")
    checkpoint(output)
    check code == 0
    for ext in ["webp", "avif", "jxl", "png", "jpg"]:
      let image = load("a." & ext)
      check (image.width, image.height) == (24, 32)
    check not dirExists(work / "cli" / "data") # no service state is created

  test "an output that is a link stays one, and a long name works":
    let cli = work / "cli"
    createDir(cli / "real")
    writeFile(cli / "real" / "target.png", "old")
    createSymlink(cli / "real" / "target.png", cli / "link.png")
    check convert("in.jpg", "link.png", "--width", "8").code == 0
    check symlinkExists(cli / "link.png")
    check load("real/target.png").width == 8
    let long = repeat('n', 246) & ".png" # 250 bytes: a longer temporary name would not fit
    let (code, output) = convert("in.jpg", long, "--width", "8")
    checkpoint(output)
    check code == 0
    check load(long).width == 8
    for f in walkDir(cli / "real"):
      check ".tmp-" notin f.path

  test "crop, rotate, fit and watermark options":
    check convert("in.jpg", "b.png", "--crop", "1:1", "--rotate", "90", "--width", "20",
                  "--height", "10", "--fit", "cover", "--watermark", "a.png",
                  "--watermark-position=center").code == 0
    check (load("b.png").width, load("b.png").height) == (20, 10)

  test "standard input and output":
    let (code, output) = convertFrom(gradientJpeg(24, 24),
                                     @["-", "-", "--format", "png", "--width", "12"])
    check code == 0
    check output.startsWith("\x89PNG")

  test "the input can be its own output and nothing is left behind":
    copyFile(work / "cli" / "a.png", work / "cli" / "self.png")
    check convert("self.png", "self.png", "--width", "10").code == 0
    check load("self.png").width == 10
    for kind, path in walkDir(work / "cli"):
      check ".tmp-" notin path

  test "mistakes are reported with exit codes":
    for args in [@["in.jpg"], @["in.jpg", "x.gif"], @["in.jpg", "x.heic"], @["in.jpg", "noext"],
                 @["in.jpg", "x.png", "--width", "abc"], @["in.jpg", "x.png", "--bogus"],
                 @["in.jpg", "x.png", "--width"], @["in.jpg", "x.png", "--crop", "1,2"],
                 @["in.jpg", "x.png", "--watermark-width", "0.5"]]:
      checkpoint($args)
      check convert(args).code == 2
    check convert("missing.jpg", "x.png").code == 1
    writeFile(work / "cli" / "bad.jpg", "not an image")
    check convert("bad.jpg", "x.png").code == 1
    check convert("in.jpg", "nodir/x.png", "ok.png").code == 1
    check fileExists(work / "cli" / "ok.png") # other outputs are still written
    check not fileExists(work / "cli" / "x.png")

suite "behind a web server":
  # What nginx does with fastcgi_pass, without nginx.
  let socketPath = work / "web.sock"
  const InheritedPort = 18766

  proc webEnv(): StringTableRef =
    result = daemonEnv(false)
    result["PIXERVER_DATA_DIR"] = work / "web-data"
    result.del("PIXERVER_PORT")

  proc viaSocket(): Socket =
    result = newSocket(Domain.AF_UNIX, SockType.SOCK_STREAM, nativesockets.IPPROTO_NONE)
    result.connectUnix(socketPath)

  proc viaPort(): Socket =
    result = newSocket()
    result.connect("127.0.0.1", Port(InheritedPort))

  proc ask(dial: proc(): Socket; meth, path: string; headers: openArray[(string, string)] = [];
           body = ""): (int, JsonNode) =
    let sock = dial()
    try:
      let r = sock.fastcgiCall(meth, path, headers, body)
      (r.code, if r.body.len > 0: parseJson(r.body) else: newJNull())
    finally:
      sock.close()

  proc waitHealthy(p: Process; env: StringTableRef) =
    for _ in 0 ..< 200:
      let hc = startProcess(binary, args = ["healthcheck"], env = env)
      let code = hc.waitForExit(3000)
      hc.close()
      if code == 0: return
      sleep(25)
    echo p.outputStream.readAll()
    quit("the service did not become healthy", 1)

  test "FastCGI on a Unix socket: onboard, upload, poll, public addresses":
    var env = webEnv()
    env["PIXERVER_PROTOCOL"] = "fastcgi"
    env["PIXERVER_SOCKET"] = socketPath
    env["PIXERVER_SOCKET_MODE"] = "660"
    let p = startProcess(binary, workingDir = work, env = env, options = {poStdErrToStdOut})
    p.waitHealthy(env)
    check fpGroupWrite in getFilePermissions(socketPath)

    let admin = {"Authorization": "Bearer " & AdminToken}
    let (created, tenant) = viaSocket.ask("PUT", "/admin/v1/tenants/web", admin)
    check created == 201
    let own = {"Authorization": "Bearer " & tenant["token"].getStr()}
    let (_, secret) = viaSocket.ask("PUT", "/v1/secrets/main", own)
    check viaSocket.ask("PUT", "/v1/keys/dir", own, $(%*{"value": {
      "path": "out", "publicBaseUrl": "https://img.example.test/files/"}}))[0] == 204
    check viaSocket.ask("PUT", "/v1/keys/bad", own, $(%*{"value": {
      "path": "out", "publicBaseUrl": "ftp://nowhere"}}))[0] == 204

    proc token(id, key: string): string =
      signUploadToken(secret["secret"].getStr(), %*{
        "jti": id, "exp": getTime().toUnix() + 300,
        "backends": {"directory": {"configKey": key}},
        "resolutions": {"small": {"width": 16}},
        "conversionJobs": [{"type": "png", "resolutions": ["small"],
                            "destinationBackends": ["directory"]}]})
    const Boundary = "xYzBoundary"
    let form = "--" & Boundary & "\r\nContent-Disposition: form-data; name=\"file\"; " &
      "filename=\"p.jpg\"\r\nContent-Type: image/jpeg\r\n\r\n" & gradientJpeg(40, 30) &
      "\r\n--" & Boundary & "--\r\n"
    proc send(id, key: string): (int, JsonNode) =
      viaSocket.ask("POST", "/v1/jobs", {"Authorization": "Bearer " & token(id, key),
        "X-Pixerver-Tenant": "web",
        "Content-Type": "multipart/form-data; boundary=" & Boundary}, form)

    check viaSocket.ask("POST", "/v1/jobs", {"X-Pixerver-Tenant": "web"}, form)[0] == 401
    let (refused, why) = send("bad-1", "bad")
    check refused == 400
    check "publicBaseUrl" in why["error"].getStr()
    let (accepted, job) = send("photo-1", "dir")
    checkpoint($job)
    check accepted == 202
    check send("photo-1", "dir")[0] == 409
    var done: JsonNode
    for _ in 0 ..< 200:
      done = viaSocket.ask("GET", "/v1/jobs/photo-1", own)[1]
      if done["status"].getStr() notin ["queued", "running"]: break
      sleep(50)
    checkpoint($done)
    check done["status"].getStr() == "succeeded"
    check done["outputs"][0]["destinations"][0]["location"].getStr() ==
      "https://img.example.test/files/out/photo-1/png/small.png"
    check fileExists(work / "web-data" / "tenants" / "web" / "out" / "photo-1" / "png" / "small.png")

    let (code, output) = stopDaemon(p)
    check code == 0
    check "unix:" & socketPath & " (FastCGI)" in output
    check not fileExists(socketPath)

  test "started with a listening socket as standard input, it serves FastCGI on it":
    # As spawn-fcgi and other process managers start a FastCGI program.
    let listener = newSocket(inheritable = true)
    listener.setSockOpt(OptReuseAddr, true)
    listener.bindAddr(Port(InheritedPort), "127.0.0.1")
    listener.listen()
    let p = startProcess("/bin/sh", workingDir = work, env = webEnv(), options = {poStdErrToStdOut},
                         args = ["-c", "exec \"$0\" 0<&" & $listener.getFd().int, binary])
    listener.close() # the service has its own copy
    var answer = (0, newJNull())
    for _ in 0 ..< 200:
      try:
        answer = viaPort.ask("GET", "/health")
        break
      except CatchableError:
        sleep(25)
    check answer[0] == 200
    check viaPort.ask("GET", "/v1/tenant")[0] == 401
    let (code, output) = stopDaemon(p)
    check code == 0
    check "descriptor 0 (FastCGI)" in output

  test "HTTP on a Unix socket, for proxy_pass":
    var env = webEnv()
    env["PIXERVER_SOCKET"] = socketPath
    let p = startProcess(binary, workingDir = work, env = env, options = {poStdErrToStdOut})
    p.waitHealthy(env)
    let sock = viaSocket()
    sock.send("GET /health HTTP/1.0\r\n\r\n")
    check sock.recv(15, timeout = 3000) == "HTTP/1.1 200 OK"
    sock.close()
    check getFilePermissions(socketPath) == {fpUserRead, fpUserWrite}
    check stopDaemon(p)[0] == 0
    env["PIXERVER_PROTOCOL"] = "gopher"
    let wrong = startProcess(binary, workingDir = work, env = env, options = {poStdErrToStdOut})
    check wrong.waitForExit(5000) == 2
    wrong.close()

suite "plug and play":
  const PlugPort = 18780
  let plug = work / "plug"

  proc cleanEnv(): StringTableRef =
    ## No setting of the service: what a new user's terminal has.
    result = newStringTable()
    for k, v in envPairs():
      if not k.startsWith("PIXERVER_"): result[k] = v

  proc run(dir: string; args: varargs[string]): tuple[code: int, output: string] =
    let p = startProcess(binary, workingDir = dir, args = @args, env = cleanEnv(),
                         options = {poStdErrToStdOut})
    result.output = p.outputStream.readAll()
    result.code = p.waitForExit(60_000)
    p.close()

  test "init sets up a folder, and the commands it prints work":
    createDir(work / "elsewhere")
    let made = run(work / "elsewhere", "init", "--dir", plug, "--port", $PlugPort)
    checkpoint(made.output)
    check made.code == 0
    check "pxt_" in made.output and "pxs_" in made.output
    check getFilePermissions(plug / "pixerver2.env") == {fpUserRead, fpUserWrite}
    check fileExists(plug / "request.json")
    # A second time changes nothing and says why.
    let again = run(plug, "init")
    check again.code == 2
    check "was set up before" in again.output

    let service = startProcess(binary, workingDir = plug, env = cleanEnv(), options = {poStdErrToStdOut})
    var up = false
    for _ in 0 ..< 200:
      if run(plug, "healthcheck").code == 0:
        up = true
        break
      waitFor sleepAsync(50)
    check up

    let token = run(plug, "token", "--id", "first-upload", "request.json")
    check token.code == 0
    let client = newAsyncHttpClient()
    client.headers = newHttpHeaders({"Authorization": "Bearer " & token.output.strip(),
                                     "X-Pixerver-Tenant": "main"})
    var form = newMultipartData()
    form.add("file", gradientJpeg(64, 48), "photo.jpg", "image/jpeg", useStream = false)
    let resp = waitFor client.post("http://127.0.0.1:" & $PlugPort & "/v1/jobs", multipart = form)
    check resp.code == Http202
    client.close()

    let shown = run(plug, "jobs", "show", "first-upload", "--wait", "30")
    checkpoint(shown.output)
    check shown.code == 0
    check parseJson(shown.output)["status"].getStr() == "succeeded"
    check fileExists(plug / "data" / "tenants" / "main" / "images" / "first-upload" / "webp" / "thumb.webp")

    # The operator's commands.
    check parseJson(run(plug, "status").output)["version"].getStr() == "e2e-test"
    let added = run(plug, "tenant", "add", "shop", "--host", "*.shop.test")
    checkpoint(added.output)
    check added.code == 0
    check parseJson(added.output)["token"].getStr().startsWith("pxt_")
    check run(plug, "tenant", "add", "shop").code == 2 # no second token by accident
    check "\"shop\"" in run(plug, "tenant", "list").output
    check run(plug, "key", "set", "files", """{"path": "pictures"}""", "--tenant", "shop").code == 0
    check "files" in run(plug, "key", "list", "--tenant", "shop").output
    check run(plug, "tenant", "suspend", "shop").code == 0
    check parseJson(run(plug, "tenant", "show", "shop").output)["suspended"].getBool()
    check run(plug, "tenant", "remove", "shop").code == 0
    let gone = run(plug, "tenant", "show", "shop")
    check gone.code == 1 and "tenant not found" in gone.output

    # A tenant's commands.
    check parseJson(run(plug, "jobs", "list", "--status", "succeeded").output)["jobs"].len == 1
    let checked = run(plug, "check", "request.json", "--upload-id", "next")
    checkpoint(checked.output)
    check checked.code == 0 and "next/webp/large.webp" in checked.output
    let written = run(plug, "check", "request.json", "--write", "--upload-id", "stored-check")
    checkpoint(written.output)
    check written.code == 0 and "every write worked" in written.output
    check fileExists(plug / "data" / "tenants" / "main" / "images" / "stored-check" / "webp" / "large.webp")
    # Only an upload may be large: any other request, also one without a
    # credential, is refused before a megabyte of it is kept.
    block:
      let client = newHttpClient()
      let big = client.request("http://127.0.0.1:" & $PlugPort & "/health", HttpGet, body = repeat('x', 2 * 1024 * 1024))
      check big.code == Http413
      client.close()
    # A tenant token is judged when the body is here, not when it began: a
    # request that was opened before the tenant was removed does nothing.
    block:
      let added = run(plug, "tenant", "add", "leaving")
      check added.code == 0
      let leaving = parseJson(added.output)["token"].getStr()
      let slow = newSocket()
      slow.connect("127.0.0.1", Port(PlugPort))
      slow.send("PUT /v1/secrets/late HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer " & leaving &
                "\r\nContent-Length: 2\r\nConnection: close\r\n\r\n{")
      sleep(300)
      check run(plug, "tenant", "remove", "leaving").code == 0
      slow.send("}")
      var answer = ""
      check slow.recv(answer, 12, timeout = 5000) == 12
      slow.close()
      check answer == "HTTP/1.1 401"
    # Looking at it, and copying its state, while it runs.
    let doctor = run(plug, "doctor")
    checkpoint(doctor.output)
    check doctor.code == 0
    for line in ["the service answers on 127.0.0.1:" & $PlugPort, "version e2e-test, 1 tenants",
                 "can be written to", "readable by its owner only", "Nothing is wrong"]:
      check line in doctor.output
    let outside = run(plug, "doctor", "--url", "http://127.0.0.1:" & $PlugPort & "/")
    checkpoint(outside.output)
    check "/health answers" in outside.output
    check "a header of 12 KB gets through" in outside.output
    let copy = run(plug, "backup", work / "copy.db")
    checkpoint(copy.output)
    check copy.code == 0
    check getFilePermissions(work / "copy.db") == {fpUserRead, fpUserWrite}
    let restored = openStateDb(work / "copy.db")
    check restored.loadTenantDocument()["tenants"].hasKey("main")
    restored.close()
    check run(plug, "backup", work / "copy.db").code == 2 # never over a file that is there
    check run(plug, "secret", "set", "second").code == 0
    check run(plug, "jobs", "forget", "first-upload").code == 0

    service.terminate()
    check service.waitForExit(5000) == 0
    service.close()

  test "commands say what they need":
    let sick = run(plug, "doctor")
    check sick.code == 1
    check "no service answers" in sick.output and "1 to fix" in sick.output
    let down = run(plug, "status")
    check down.code == 2
    check "no service answers on 127.0.0.1:" & $PlugPort in down.output
    createDir(work / "bare")
    let noToken = run(work / "bare", "jobs", "list")
    check noToken.code == 2 and "PIXERVER_TENANT_TOKEN" in noToken.output
    writeFile(work / "bare" / "broken.env", "PIXERVER_PORT=1\nthis is not a setting\n")
    let broken = run(work / "bare", "--config", "broken.env", "status")
    check broken.code == 2 and "line 2" in broken.output
    # The file sets what the service reads and nothing else, such as the PATH.
    writeFile(work / "bare" / "path.env", "PIXERVER_PORT=1\nPATH=/somewhere/else\n")
    let foreign = run(work / "bare", "--config", "path.env", "status")
    check foreign.code == 2 and "PATH is not a setting of pixerver2" in foreign.output
    # A settings file that lies where someone converts pictures has no say there.
    createDir(work / "pictures")
    writeFile(work / "pictures" / "pixerver2.env", "this is not a setting\nPATH=/somewhere/else\n")
    check run(work / "pictures", "formats").code == 0
    check run(work / "pictures", "status").code == 2
    let missing = run(work / "bare", "--config", "nothing.env", "status")
    check missing.code == 2 and "nothing.env" in missing.output
    check run(work / "bare", "serve", "now").code == 2

  test "logs as JSON lines when asked":
    var env = cleanEnv()
    env["PIXERVER_LOG_FORMAT"] = "json"
    let p = startProcess(binary, workingDir = plug, env = env, options = {poStdErrToStdOut})
    for _ in 0 ..< 200:
      if run(plug, "healthcheck").code == 0: break
      waitFor sleepAsync(50)
    p.terminate()
    let lines = p.outputStream.readAll().strip().splitLines()
    check p.waitForExit(5000) == 0
    p.close()
    check lines.len >= 3
    var listening = false
    for line in lines:
      checkpoint(line)
      let entry = parseJson(line)
      check entry["level"].getStr() in ["info", "warning", "error"]
      check entry["time"].getStr().endsWith("Z")
      if entry["message"].getStr().startsWith("listening on http://127.0.0.1:"): listening = true
    check listening
    # A port that is taken is said in one line that names the setting.
    let holder = startProcess(binary, workingDir = plug, env = cleanEnv(), options = {poStdErrToStdOut})
    for _ in 0 ..< 200:
      if run(plug, "healthcheck").code == 0: break
      waitFor sleepAsync(50)
    var other = cleanEnv()
    other["PIXERVER_DATA_DIR"] = work / "other-data" # its own database, the same port
    let second = startProcess(binary, workingDir = plug, env = other, options = {poStdErrToStdOut})
    let said = second.outputStream.readAll()
    check second.waitForExit(5000) == 1
    second.close()
    holder.terminate()
    discard holder.waitForExit(5000)
    holder.close()
    checkpoint(said)
    check "could not listen on 127.0.0.1:" & $PlugPort in said and "PIXERVER_PORT" in said
    check "Traceback" notin said and "unhandled" notin said
    env["PIXERVER_LOG_FORMAT"] = "xml"
    let wrong = startProcess(binary, workingDir = plug, env = env, options = {poStdErrToStdOut})
    check "PIXERVER_LOG_FORMAT must be text or json" in wrong.outputStream.readAll()
    check wrong.waitForExit(5000) == 2
    wrong.close()

  test "the environment wins over the settings file":
    let p = startProcess(binary, workingDir = plug, args = @["status"],
                         env = {"PIXERVER_PORT": "1", "PATH": getEnv("PATH")}.newStringTable,
                         options = {poStdErrToStdOut})
    check "127.0.0.1:1" in p.outputStream.readAll()
    discard p.waitForExit(10_000)
    p.close()

  test "the installer installs, updates and removes, and touches only what it says":
    # A release archive of this very program, as scripts/package.sh makes it.
    let pack = work / "pack"
    createDir(pack / "pixerver2")
    copyFileWithPermissions(binary, pack / "pixerver2" / "pixerver2")
    let archive = work / "pixerver2-test.tar.gz"
    check execCmdEx("tar -czf " & quoteShell(archive) & " -C " & quoteShell(pack) & " pixerver2").exitCode == 0
    removeDir(pack)
    let home = work / "my home" # a space in it: profiles are told apart by line
    createDir(home)
    writeFile(home / ".bashrc", "alias ll='ls -l'\n")
    proc installer(args: string; extra: openArray[(string, string)] = []): tuple[output: string, exitCode: int] =
      var env = newStringTable({"HOME": home, "SHELL": "/bin/bash", "PATH": getEnv("PATH"),
                                "PIXERVER_INSTALL_FROM": archive})
      for (name, value) in extra: env[name] = value
      execCmdEx("sh " & quoteShell(root / "docs" / "install.sh") & " " & args, env = env)
    let first = installer("")
    checkpoint(first.output)
    check first.exitCode == 0
    let installed = home / ".local" / "bin" / "pixerver2"
    check "Installed pixerver2 e2e-test as " & installed in first.output
    check fileExists(installed)
    check "alias ll='ls -l'" in readFile(home / ".bashrc")       # what was there stays
    check (home / ".local" / "bin") in readFile(home / ".bashrc")
    check (home / ".local" / "bin") in readFile(home / ".profile")
    let again = installer("")
    check again.exitCode == 0 and "is installed again" in again.output
    check readFile(home / ".profile").count("pixerver2 installer") == 1  # one line, however often
    # The program updates itself with the installer it carries.
    let p = startProcess(installed, args = ["update", "--from", archive], env = cleanEnv(),
                         options = {poStdErrToStdOut})
    let updated = p.outputStream.readAll()
    check p.waitForExit(60_000) == 0
    p.close()
    checkpoint(updated)
    check "is installed again as " & installed in updated
    check run(work, "update", "--from", archive).code == 2       # not one the installer put there
    check installer("", {"PIXERVER_INSTALL_FROM": root / "LICENSE"}).exitCode == 1
    check installer("--frobnicate").exitCode == 1
    let removed = installer("--uninstall")
    checkpoint(removed.output)
    check removed.exitCode == 0
    check not fileExists(installed)
    check readFile(home / ".bashrc") == "alias ll='ls -l'\n"

  test "systemd prints the unit that deploy/ has":
    let unit = run(work, "systemd", "--bin", "/usr/local/bin/pixerver2")
    check unit.code == 0
    check unit.output == readFile(root / "deploy" / "systemd" / "pixerver2.service")
    let socket = run(work, "systemd", "--socket", "--fastcgi", "--user", "www-data")
    check "Environment=PIXERVER_SOCKET=/run/pixerver2/pixerver2.sock" in socket.output
    # The commands read only the settings file, so the unit says what goes there.
    check "#     PIXERVER_SOCKET=/run/pixerver2/pixerver2.sock" in socket.output
    check "#     PIXERVER_PROTOCOL=fastcgi" in socket.output
    check "#     PIXERVER_DATA_DIR=/var/lib/pixerver2" in unit.output
    check "Environment=PIXERVER_PROTOCOL=fastcgi" in socket.output
    check "User=www-data" in socket.output
    check "ExecStart=" & binary in socket.output
    check run(work, "systemd", "--bin", "relative/path").code == 2
    check run(work, "systemd", "--user", "Bad Name").code == 2

  test "dev sets itself up and prints an upload that works":
    let devDir = work / "devtry"
    createDir(devDir)
    let p = startProcess(binary, workingDir = devDir, args = @["dev"], env = cleanEnv(),
                         options = {poStdErrToStdOut})
    var text = ""
    var token = ""
    for _ in 0 ..< 400:
      waitFor sleepAsync(25)
      if fileExists(devDir / "pixerver2-dev" / "pixerver2.env") and
          run(devDir / "pixerver2-dev", "healthcheck").code == 0:
        break
    p.terminate()
    text = p.outputStream.readAll()
    check p.waitForExit(5000) == 0
    p.close()
    checkpoint(text)
    check "Authorization: Bearer ey" in text
    check "X-Pixerver-Tenant: dev" in text
    for line in text.splitLines():
      if "Authorization: Bearer " in line:
        token = line.split("Bearer ")[1].split('"')[0]
    let parsed = parseUploadToken(token)
    check parsed.id.startsWith("try-")

hookServer.close()
storeServer.close()
