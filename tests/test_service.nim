## End-to-end tests: admin provisioning, upload, async processing, polling,
## directory storage and callbacks, over real HTTP on localhost.

import std/[asyncdispatch, asynchttpserver, httpclient, json, os, strutils]
import unittest

import pixerver2/rawimage
import pixerver2/imagecodecs
import pixerver2/server
import pixerver2/jobs
import pixerver2/api
import pixerver2/ids

const
  ApiPort = 18741
  HookPort = 18742
  AdminToken = "admin-token-0123456789abcdef"
  AcmeToken = "acme-token-0123456789abcdefgh"
  BetaToken = "beta-token-0123456789abcdefgh"
  Base = "http://127.0.0.1:" & $ApiPort
  HookBase = "http://127.0.0.1:" & $HookPort

type
  Hook = object
    path, auth, body: string
  HookLog = ref object
    hooks: seq[Hook]

proc startHookServer(port: int): (AsyncHttpServer, HookLog) =
  ## Records callback deliveries; answers 500 on /fail.
  let log = HookLog()
  let srv = newAsyncHttpServer()
  proc cb(req: Request): Future[void] {.async, gcsafe.} =
    log.hooks.add Hook(path: req.url.path, auth: req.headers.getOrDefault("authorization"),
                       body: req.body)
    if req.url.path == "/fail":
      await req.respond(Http500, "nope")
    else:
      await req.respond(Http200, "ok")
  asyncCheck srv.serve(Port(port), cb, "127.0.0.1")
  (srv, log)

proc call(meth: HttpMethod; path, token: string; body = ""): (int, JsonNode) =
  let client = newAsyncHttpClient()
  try:
    client.headers = newHttpHeaders({"Content-Type": "application/json"})
    if token.len > 0:
      client.headers["Authorization"] = "Bearer " & token
    let resp = waitFor client.request(Base & path, meth, body)
    let text = waitFor resp.body
    (resp.code.int, (if text.len > 0: parseJson(text) else: newJNull()))
  finally:
    client.close()

proc submit(token: string; image: string; spec: JsonNode;
            filename = "photo.jpg"; contentType = "image/jpeg"): (int, JsonNode) =
  let client = newAsyncHttpClient()
  try:
    client.headers = newHttpHeaders({"Authorization": "Bearer " & token})
    var form = newMultipartData()
    form.add("request", $spec)
    form.add("file", image, filename, contentType, useStream = false)
    let resp = waitFor client.post(Base & "/v1/jobs", multipart = form)
    let text = waitFor resp.body
    (resp.code.int, parseJson(text))
  finally:
    client.close()

proc waitForJob(id, token: string): JsonNode =
  for _ in 0 ..< 400:
    let (code, body) = call(HttpGet, "/v1/jobs/" & id, token)
    doAssert code == 200, $body
    if body["status"].getStr() in ["succeeded", "partial", "failed"]:
      return body
    waitFor sleepAsync(25)
  raise newException(AssertionDefect, "job " & id & " did not finish")

proc waitForCallback(id, token: string): JsonNode =
  for _ in 0 ..< 400:
    let (_, body) = call(HttpGet, "/v1/jobs/" & id, token)
    if body.hasKey("callback") and body["callback"]["status"].getStr() in
        ["delivered", "failed"]:
      return body
    waitFor sleepAsync(25)
  raise newException(AssertionDefect, "callback for " & id & " did not settle")

proc gradientJpeg(w, h: int; orientation = 0): string =
  var img = initRawImage(w, h, rgba8)
  img.alphaMode = alphaNone
  for y in 0 ..< h:
    for x in 0 ..< w:
      let o = img.rowOffset(y) + x * 4
      img.data[o] = uint8(x * 255 div w)
      img.data[o + 1] = uint8(y * 255 div h)
      img.data[o + 2] = 90
      img.data[o + 3] = 255
  var bytes = encode(codecJpeg, img, %*{"quality": 90})
  if orientation != 0:
    let app1 = @[0xFF'u8, 0xE1, 0x00, 0x22, 0x45, 0x78, 0x69, 0x66, 0x00, 0x00,
                 0x4D, 0x4D, 0x00, 0x2A, 0x00, 0x00, 0x00, 0x08, 0x00, 0x01,
                 0x01, 0x12, 0x00, 0x03, 0x00, 0x00, 0x00, 0x01,
                 0x00, uint8(orientation), 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]
    bytes = bytes[0 .. 1] & app1 & bytes[2 .. ^1]
  result = newString(bytes.len)
  for i, b in bytes: result[i] = char(b)

proc baseSpec(): JsonNode =
  %*{
    "callbackUrl": HookBase & "/hook",
    "callbackCredentialsKey": "cb-token",
    "backends": {"directory": {"configKey": "dir-config"}},
    "transformers": {"rotate": "rotate-90"},
    "resolutions": {
      "small": {"width": 32, "height": 32},
      "thumbnail": {"width": 16, "height": 12, "fit": "cover"}
    },
    "keepOrginal": {"keep": true, "destinationBackend": "directory"},
    "conversionJobs": [
      {"type": "webp", "resolutions": ["small", "thumbnail"],
       "destinationBackends": ["directory"], "settings": {"quality": "80"}},
      {"type": "png", "resolutions": ["thumbnail"], "transformers": ["rotate"],
       "destinationBackends": ["directory"], "settings": {"compressionLevel": "9"}}
    ]
  }

let dataDir = getTempDir() / ("pixerver2-e2e-" & randomToken(6))
let manager = newJobManager(2)
manager.callbackDelaysMs = @[50, 50]
manager.callbackTimeoutMs = 2000
let app = newApp(manager, dataDir, AdminToken)
let apiServer = newServer(port = ApiPort, host = "127.0.0.1",
                          maxBodySize = 16 * 1024 * 1024)
mountApi(apiServer, app)
asyncCheck apiServer.start()
let (hookServer, hookLog) = startHookServer(HookPort)

suite "service end to end":

  test "admin API requires the admin token":
    check call(HttpPut, "/admin/v1/tenants/acme", "", $(%*{"token": AcmeToken}))[0] == 401
    check call(HttpPut, "/admin/v1/tenants/acme", AcmeToken, $(%*{"token": AcmeToken}))[0] == 401

  test "tenants and keys are provisioned through the admin API":
    check call(HttpPut, "/admin/v1/tenants/acme", AdminToken, $(%*{"token": AcmeToken}))[0] == 201
    check call(HttpPut, "/admin/v1/tenants/beta", AdminToken, $(%*{"token": BetaToken}))[0] == 201
    check call(HttpPut, "/admin/v1/tenants/bad", AdminToken, $(%*{"token": "short"}))[0] == 400
    for (key, value) in [("dir-config", %*{"path": "out"}),
                         ("cb-token", %"cb-secret-123"),
                         ("rotate-90", %*{"degrees": 90}),
                         ("s3-config", %*{"bucket": "x"}),
                         ("s3-creds", %"secret")]:
      check call(HttpPut, "/admin/v1/tenants/acme/keys/" & key, AdminToken,
                 $(%*{"value": value}))[0] == 204
    let (code, body) = call(HttpGet, "/admin/v1/tenants/acme/keys", AdminToken)
    check code == 200
    check body["keys"].len == 5

  test "tenant endpoints reject missing or unknown tokens":
    check call(HttpGet, "/v1/jobs/" & newJobId(), "")[0] == 401
    check call(HttpGet, "/v1/jobs/" & newJobId(), "nope-nope-nope-nope-nope-nope")[0] == 401

  test "a full job succeeds, stores files and delivers the callback":
    # EXIF orientation 6: the 64x48 source displays as 48x64.
    let (code, accepted) = submit(AcmeToken, gradientJpeg(64, 48, orientation = 6), baseSpec())
    check code == 202
    let id = accepted["jobId"].getStr()
    check isJobId(id)
    check accepted["statusUrl"].getStr() == "/v1/jobs/" & id

    let done = waitForJob(id, AcmeToken)
    checkpoint($done)
    check done["status"].getStr() == "succeeded"
    check done["source"]["type"].getStr() == "jpeg"
    check done["source"]["orientation"].getInt() == 6
    check done["summary"]["failed"].getInt() == 0
    check done["summary"]["succeeded"].getInt() == 4 # original + 3 outputs
    check done["original"][0]["location"].getStr() == "out/" & id & "/original.jpg"

    var dims: seq[(string, int, int)]
    for o in done["outputs"]:
      dims.add (o["job"].getStr() & "/" & o["resolution"].getStr(),
                o["width"].getInt(), o["height"].getInt())
    check ("webp/small", 24, 32) in dims      # upright 48x64 fit inside 32x32
    check ("webp/thumbnail", 16, 12) in dims  # cover crops to the box
    check ("png/thumbnail", 16, 12) in dims   # rotated 64x48, then cover

    let root = dataDir / "tenants" / "acme" / "out" / id
    check fileExists(root / "original.jpg")
    let small = readFile(root / "webp" / "small.webp")
    let decoded = decode(codecWebp, small.toOpenArrayByte(0, small.high))
    check decoded.width == 24
    check decoded.height == 32
    check fileExists(root / "png" / "thumbnail.png")

    let settled = waitForCallback(id, AcmeToken)
    check settled["callback"]["status"].getStr() == "delivered"
    var found = false
    for hook in hookLog.hooks:
      if hook.path == "/hook" and id in hook.body:
        found = true
        check hook.auth == "Bearer cb-secret-123"
        let payload = parseJson(hook.body)
        check payload["status"].getStr() == "succeeded"
        check not payload.hasKey("callback")
        check "cb-secret" notin hook.body
    check found

  test "an unavailable backend gives a partial result":
    var spec = baseSpec()
    spec["backends"]["s3"] = %*{"configKey": "s3-config", "credentialsKey": "s3-creds"}
    spec["conversionJobs"][0]["destinationBackends"] = %*["directory", "s3"]
    let (code, accepted) = submit(AcmeToken, gradientJpeg(40, 30), spec)
    check code == 202
    let done = waitForJob(accepted["jobId"].getStr(), AcmeToken)
    check done["status"].getStr() == "partial"
    check done["summary"]["failed"].getInt() == 2
    var s3Errors = 0
    for o in done["outputs"]:
      for d in o["destinations"]:
        if d["backend"].getStr() == "s3":
          check d["status"].getStr() == "failed"
          check "not available" in d["error"].getStr()
          inc s3Errors
    check s3Errors == 2
    check "secret" notin $done

  test "an unsupported transformer fails only its outputs":
    var spec = baseSpec()
    spec["transformers"]["watermark"] = %"rotate-90"
    spec["conversionJobs"][1]["transformers"] = %*["watermark"]
    let (_, accepted) = submit(AcmeToken, gradientJpeg(40, 30), spec)
    let done = waitForJob(accepted["jobId"].getStr(), AcmeToken)
    check done["status"].getStr() == "partial"
    for o in done["outputs"]:
      if o["job"].getStr() == "png":
        check o["status"].getStr() == "failed"
        check "watermark" in o["error"].getStr()

  test "an undecodable upload fails and the callback reports it":
    let (code, accepted) = submit(AcmeToken, "definitely not an image", baseSpec(),
                                  "x.bin", "application/octet-stream")
    check code == 202
    let id = accepted["jobId"].getStr()
    let done = waitForJob(id, AcmeToken)
    check done["status"].getStr() == "failed"
    check done["error"].getStr() == "unrecognized image format"
    check waitForCallback(id, AcmeToken)["callback"]["status"].getStr() == "delivered"

  test "a failing callback endpoint is retried and then marked failed":
    var spec = baseSpec()
    spec["callbackUrl"] = %(HookBase & "/fail")
    let (_, accepted) = submit(AcmeToken, gradientJpeg(20, 20), spec)
    let id = accepted["jobId"].getStr()
    let settled = waitForCallback(id, AcmeToken)
    check settled["status"].getStr() == "succeeded"
    check settled["callback"]["status"].getStr() == "failed"
    check settled["callback"]["attempts"].getInt() == 3
    check "500" in settled["callback"]["error"].getStr()

  test "invalid specs are rejected before queueing":
    var missingKey = baseSpec()
    missingKey["backends"]["directory"]["configKey"] = %"no-such-key"
    let (code1, body1) = submit(AcmeToken, gradientJpeg(8, 8), missingKey)
    check code1 == 400
    check "no-such-key" in body1["error"].getStr()

    var badBackend = baseSpec()
    badBackend["conversionJobs"][0]["destinationBackends"] = %*["gcs"]
    let (code2, body2) = submit(AcmeToken, gradientJpeg(8, 8), badBackend)
    check code2 == 400
    check "gcs" in body2["error"].getStr()

    var dupNames = baseSpec()
    dupNames["conversionJobs"].add dupNames["conversionJobs"][0]
    check submit(AcmeToken, gradientJpeg(8, 8), dupNames)[0] == 400

  test "keys and jobs are isolated per tenant":
    # beta has no keys, so acme's key names do not resolve for it
    let (code, body) = submit(BetaToken, gradientJpeg(8, 8), baseSpec())
    check code == 400
    check "dir-config" in body["error"].getStr()
    let (_, accepted) = submit(AcmeToken, gradientJpeg(8, 8), baseSpec())
    let id = accepted["jobId"].getStr()
    discard waitForJob(id, AcmeToken)
    check call(HttpGet, "/v1/jobs/" & id, BetaToken)[0] == 404

apiServer.close()
hookServer.close()
manager.shutdown()
removeDir(dataDir)
