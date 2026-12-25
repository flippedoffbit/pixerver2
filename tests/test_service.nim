## End-to-end tests: admin provisioning, upload, async processing, polling,
## directory storage and callbacks, over real HTTP on localhost.

import std/[asyncdispatch, asynchttpserver, asyncnet, base64, httpclient, json, net, options, os, strutils, tables, times]

proc base64Encode(s: string): string = base64.encode(s)
import unittest

import pixerver2/rawimage
import pixerver2/imagecodecs
import pixerver2/server
import pixerver2/jobs
import pixerver2/api
import pixerver2/ids
import pixerver2/crypto
import pixerver2/backends/[sigv4, azure]
import ./ftpfake
import ./fakes
import pixerver2/statedb
import pixerver2/tenants
import pixerver2/uploadtoken

const
  ApiPort = 18741
  HookPort = 18742
  TlsHookPort = 18743
  UntrustedTlsPort = 18744
  StorePort = 18745
  FtpsPort = 18746
  FtpPort = 18747
  StoreBase = "http://127.0.0.1:" & $StorePort
  AdminToken = "admin-token-0123456789abcdef"
  Base = "http://127.0.0.1:" & $ApiPort
  HookBase = "http://127.0.0.1:" & $HookPort



# A second, unrelated self-signed certificate that the client does not trust.
const UntrustedCert = """
-----BEGIN CERTIFICATE-----
MIIDBjCCAe6gAwIBAgIULx/ZUtZDKSpWymYxDSX9l0gIC2YwDQYJKoZIhvcNAQEL
BQAwFDESMBAGA1UEAwwJbG9jYWxob3N0MCAXDTI2MTIyMzExNTY1OVoYDzIxMjYx
MTI5MTE1NjU5WjAUMRIwEAYDVQQDDAlsb2NhbGhvc3QwggEiMA0GCSqGSIb3DQEB
AQUAA4IBDwAwggEKAoIBAQC8vWH13h9OO5G7PXhL5ZLBb3KvYSQyin3YSvG+7onR
nvYtcdnSqWNl0xbxTmAzv+AYzXMxApNQXYZCM7Qd679QvAPg1UyhLbHbeSYSM3Ek
UTNh8JF90Dm7ZuuxZT4UpuTAUZBHa2mO19VeHg7U9wmpIFGdgsTW4NGyyzuAOIpq
dzDbC4UHJC1PPmoWg6C5namjF5SrgV029fUh19UyYoCOZR1rsu1d8mlE9Rrb9Bxa
Cv0t5TndAAVryLzpSUP8R88RuaXvVl0DcCTCjMU6Ri/XB/zgfa8QwjF/vwQZecsp
A6IVElOQICSTizjceGG5yoNT562FjD651P/9dMIX2YLbAgMBAAGjTjBMMB0GA1Ud
DgQWBBSnSCQ72CbI5oPtKAMqUYqZ156yCTAPBgNVHRMBAf8EBTADAQH/MBoGA1Ud
EQQTMBGCCWxvY2FsaG9zdIcEfwAAATANBgkqhkiG9w0BAQsFAAOCAQEAp4JDns+O
Vs869MqlUTLa56FCDhxLYZuHb6hne4NAql1QcEW/V1RcWGJFNPq8JrN3VTsWof5o
tDYL5IrG+mtV2dOca+9YgwVxvpc7awl8qmQyY6+BVLUEqwSdSc69KWVKfRTLY1fU
36+ojxXjlWo6UbkaMKE3RKCBkZjCjKBAA+TAtKHxsIVYm6DS6101U2Sw8389Nzg7
pg/y6qHFVyNhjEW0X/zSQg/IGuUF/hc9iMy1jNhMHTefF/YkMiQJq/oaLae3628h
ODZa2Tr0/4o0jlSMZJ1hLLajje141tNf7B0PhKTSEPWk1gQ+b7PvxImGcedz5ijY
kBSGvK8Een8GFA==
-----END CERTIFICATE-----
"""
const UntrustedKey = """
-----BEGIN PRIVATE KEY-----
MIIEvAIBADANBgkqhkiG9w0BAQEFAASCBKYwggSiAgEAAoIBAQC8vWH13h9OO5G7
PXhL5ZLBb3KvYSQyin3YSvG+7onRnvYtcdnSqWNl0xbxTmAzv+AYzXMxApNQXYZC
M7Qd679QvAPg1UyhLbHbeSYSM3EkUTNh8JF90Dm7ZuuxZT4UpuTAUZBHa2mO19Ve
Hg7U9wmpIFGdgsTW4NGyyzuAOIpqdzDbC4UHJC1PPmoWg6C5namjF5SrgV029fUh
19UyYoCOZR1rsu1d8mlE9Rrb9BxaCv0t5TndAAVryLzpSUP8R88RuaXvVl0DcCTC
jMU6Ri/XB/zgfa8QwjF/vwQZecspA6IVElOQICSTizjceGG5yoNT562FjD651P/9
dMIX2YLbAgMBAAECggEABIvBMMVVVrKLm4lq/NT+OGeBSSUbVJZOWqfPc8xWCHT+
M/ECkJbg3IJ9knlTStvLv30vUZZgyvY9thl9tJzJgl3M8BzjGBy8JG+iEZ0ok/na
tXiwYGnkAhYEBkVMff3ZE6LDSV0WcUjUjExICiwbEPZE0Pjl2dEXa+mGONvjxZWn
vAmd8e3QSgVBfKmHOcz1ASViTNQOV31ZAUtXq+9YS7ARsdujffQuppOYYtZIETbx
rcKxA9PncYm3BTtRnzN8LgAPeMupMIkAyjHvySeovb0JTpC//Jp/KG1Jmx2XQpYH
TK8zrDB/n19xabdxUomej5YuD2/Dks0PHLRF4cRgCQKBgQDrWGwXzMa21zUlObOi
1sBn2SAp6KNg8qn50JxWmJyPIgJMt2qv0ydQaSCWnjuepjTKEb9Q/WapOrRKcErh
BYGNpKzuFavtiEqJLC1EILHDK68QQcOwa25v8uaqaS89544VXSK9lA5kR8bACpzG
Q14GgXvy130IzaTZWveOlCzHowKBgQDNTduEVMIkBxIwCSqBhb5kuMsmnIj506Hw
BdgAySB7mEcFQxuqWXZsLUkMZs5R1WfvXe7OHFksmfvy2J/cG9CnhSzqT7Xz3l6P
opSzxB7Hv+Ys05Z4D46qc7dXbxAv+VLco2uDmE0jptIMdUbh7sUvBgkudQA1Geay
okOx2HPraQKBgFZnX0AZqXcladih56bIS1mVKK7aP2lvjiIuicdtPkV6ifeae2vU
DSIDhrhlnaPwh38Mpv3YGuHUsK6HraYRvG/BXtAGWtnZaOwVsQTLMBhkqGBClNLn
jmNBfZhhB7wlkE+dowyRF/uPMpP9EXPk9ddToKsWnEwoG/bE5BCPrCUbAoGAdiw5
jcsn0IsNaf7sq48rT1ia/sedhIfPr5P9iD4850d4ocvF8eD67DuIz42hdrMq1zov
Sg5BOg4MWvVb1ttf1/0tJFXresrljTHc/DiIKxwHRogoFUWHLg/bWYWBQMv3aS7b
pOyWgk30m90phsTkVTPZNxd7nhUhmHMUGhtoZfkCgYBaszEHNaAepXsqGTmn9cvo
VAS42jd9uxvjQFR8drTDBV9bWlqF4nu5N/VlAIf1wBSahsqXqyF84JrnySQWSYly
HFFZdDC6qvdzljxK/r+fOHpRtShRpte8JSt7Bbrf843h0u5xx8LUkAaKL5OaPnUu
EYQR7nOX9yLHguK7DCG86w==
-----END PRIVATE KEY-----
"""

proc startTlsHookServer(port: int; certFile, keyFile: string): HookLog =
  ## Minimal HTTPS endpoint that records one request per connection.
  let log = HookLog()
  let ctx = newContext(certFile = certFile, keyFile = keyFile, verifyMode = CVerifyNone)
  let server = newAsyncSocket()
  server.setSockOpt(OptReuseAddr, true)
  server.bindAddr(Port(port), "127.0.0.1")
  server.listen()

  proc serveOne(client: AsyncSocket) {.async.} =
    try:
      wrapConnectedSocket(ctx, client, handshakeAsServer, "localhost")
      let requestParts = (await client.recvLine()).split(' ')
      if requestParts.len < 2:
        return # client gave up, e.g. after rejecting the certificate
      var hook = Hook(path: requestParts[1])
      var contentLength = 0
      while true:
        let line = await client.recvLine()
        if line.len == 0 or line == "\c\L":
          break
        let lower = line.toLowerAscii()
        if lower.startsWith("content-length:"):
          contentLength = parseInt(line.split(':', 1)[1].strip())
        elif lower.startsWith("authorization:"):
          hook.auth = line.split(':', 1)[1].strip()
      hook.body = await client.recv(contentLength)
      log.hooks.add hook
      await client.send("HTTP/1.1 200 OK\c\LContent-Length: 2\c\LConnection: close\c\L\c\Lok")
    except CatchableError:
      discard
    finally:
      client.close()

  proc acceptLoop() {.async.} =
    while true:
      let client = await server.accept()
      asyncCheck serveOne(client)

  asyncCheck acceptLoop()
  log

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

# Tenant tokens are issued by the service, so they are only known at run time.
var AcmeToken, BetaToken, GammaToken: string
var signing = initTable[string, tuple[tenant, secret: string]]() # by tenant token

proc onboard(name: string; hosts: JsonNode = nil): string =
  ## What the operator and then the tenant's backend do. Returns the tenant token.
  let body = if hosts == nil: newJObject() else: %*{"allowedHosts": hosts}
  let (code, created) = call(HttpPut, "/admin/v1/tenants/" & name, AdminToken, $body)
  doAssert code == 201, $created
  result = created["token"].getStr()
  let (secretCode, secret) = call(HttpPut, "/v1/secrets/main", result)
  doAssert secretCode == 201, $secret
  signing[result] = (name, secret["secret"].getStr())

proc mint(token: string; spec: JsonNode; id = ""; seconds = 300; extra: JsonNode = nil;
          keyId = ""): string =
  ## What the tenant's backend does for each upload of one of its users.
  var claims = spec.copy()
  claims["jti"] = %(if id.len > 0: id else: newJobId())
  claims["exp"] = %(getTime().toUnix() + seconds)
  if extra != nil:
    for name, value in extra.pairs: claims[name] = value
  signUploadToken(signing[token].secret, claims, keyId)

proc upload(tenant, uploadToken, image: string; filename = "photo.jpg";
            contentType = "image/jpeg"): (int, JsonNode) =
  ## What the tenant's user does.
  let client = newAsyncHttpClient()
  try:
    client.headers = newHttpHeaders({"Authorization": "Bearer " & uploadToken,
                                     "X-Pixerver-Tenant": tenant})
    var form = newMultipartData()
    form.add("file", image, filename, contentType, useStream = false)
    let resp = waitFor client.post(Base & "/v1/jobs", multipart = form)
    let text = waitFor resp.body
    (resp.code.int, parseJson(text))
  finally:
    client.close()

proc submit(token: string; image: string; spec: JsonNode;
            filename = "photo.jpg"; contentType = "image/jpeg"): (int, JsonNode) =
  upload(signing[token].tenant, mint(token, spec), image, filename, contentType)

proc oldSubmit(token: string; image: string; spec: JsonNode;
            filename = "photo.jpg"; contentType = "image/jpeg"): (int, JsonNode) =
  ## The request as a form field, as it was before upload tokens.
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
createDir(dataDir)
writeFile(dataDir / "test-cert.pem", TestCert)
writeFile(dataDir / "test-key.pem", TestKey)
# The callback client trusts SSL_CERT_FILE, so the test CA is the only one.
putEnv("SSL_CERT_FILE", dataDir / "test-cert.pem")
let tlsHookLog = startTlsHookServer(TlsHookPort, dataDir / "test-cert.pem",
                                    dataDir / "test-key.pem")
writeFile(dataDir / "untrusted-cert.pem", UntrustedCert)
writeFile(dataDir / "untrusted-key.pem", UntrustedKey)
let untrustedHookLog = startTlsHookServer(UntrustedTlsPort, dataDir / "untrusted-cert.pem",
                                          dataDir / "untrusted-key.pem")
let manager = newJobManager(2)
manager.callbackDelaysMs = @[50, 50]
manager.callbackTimeoutMs = 2000
let app = newApp(manager, dataDir, AdminToken, allowPrivateNetworks = true)
removeFile(dataDir / "state.db")
app.db = openStateDb(dataDir / "state.db")
manager.db = app.db
let apiServer = newServer(port = ApiPort, host = "127.0.0.1",
                          maxBodySize = 16 * 1024 * 1024)
mountApi(apiServer, app)
asyncCheck apiServer.start()
let (hookServer, hookLog) = startHookServer(HookPort)
let (storeServer, storeLog) = startStoreServer(StorePort)

suite "service end to end":

  test "admin API requires the admin token":
    check call(HttpPut, "/admin/v1/tenants/acme", "")[0] == 401
    check call(HttpPut, "/admin/v1/tenants/acme", "pxt_" & randomToken(32))[0] == 401
    check app.tenants.getTenant("acme") == nil

  test "tenants and keys are provisioned through the admin API":
    AcmeToken = onboard("acme")
    BetaToken = onboard("beta")
    check AcmeToken.startsWith("pxt_") and AcmeToken != BetaToken
    # A tenant token is the service's to make up, and no admin token.
    check call(HttpPut, "/admin/v1/tenants/bad", AdminToken, $(%*{"token": "a-token-of-my-own-0123456789"}))[0] == 400
    check app.tenants.getTenant("bad") == nil
    check call(HttpPut, "/admin/v1/tenants/Bad Name", AdminToken)[0] in [400, 404]
    check call(HttpPut, "/admin/v1/tenants/other", AcmeToken)[0] == 401
    check call(HttpGet, "/admin/v1/tenants/acme", AcmeToken)[0] == 401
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

  test "changing a tenant keeps its token and its host allowlist unless one is given":
    const Path = "/admin/v1/tenants/rotating"
    proc hosts(): seq[string] =
      for h in call(HttpGet, Path, AdminToken)[1]["allowedHosts"]: result.add h.getStr()
    let (code, created) = call(HttpPut, Path, AdminToken, $(%*{"allowedHosts": ["*.acme.com"]}))
    check code == 201
    let token = created["token"].getStr()
    let (again, changed) = call(HttpPut, Path, AdminToken)
    check again == 200
    check not changed.hasKey("token") # it is shown once
    check hosts() == @["*.acme.com"]
    check app.db.loadTenantDocument()["tenants"]["rotating"]["allowedHosts"] == %*["*.acme.com"]
    check call(HttpPut, Path, AdminToken, $(%*{"allowedHosts": []}))[0] == 200
    check hosts().len == 0
    check call(HttpGet, "/v1/tenant", token)[0] == 200

  test "a tenant token is replaced without a gap, and only its hash is kept":
    const Path = "/admin/v1/tenants/rotating"
    let first = call(HttpGet, Path, AdminToken)[1]["tokens"][0].getStr()
    let (code, issued) = call(HttpPost, Path & "/tokens", AdminToken)
    check code == 201
    let second = issued["token"].getStr()
    check call(HttpPost, Path & "/tokens", AdminToken)[0] == 409 # two at most
    # Both work until the old one is revoked.
    check call(HttpGet, "/v1/tenant", second)[1]["tokens"].len == 2
    check second notin $app.db.loadTenantDocument()
    check tokenHash(second) in $app.db.loadTenantDocument()
    check call(HttpDelete, Path & "/tokens/" & first, AdminToken)[0] == 204
    check call(HttpDelete, Path & "/tokens/" & first, AdminToken)[0] == 404
    check call(HttpGet, "/v1/tenant", second)[1]["tokens"] == %*[issued["tokenId"].getStr()]
    # After a restart it is still the second one that works.
    let reloaded = newTenantStore()
    discard reloaded.loadTenants(app.db.loadTenantDocument())
    check reloaded.authenticate(second).id == "rotating"
    check call(HttpDelete, Path, AdminToken)[0] == 204
    check call(HttpGet, "/v1/tenant", second)[0] == 401
    check not app.db.loadTenantDocument()["tenants"].hasKey("rotating")

  test "a tenant configures its own secrets, limits and keys, and nobody else's":
    let token = onboard("selfserve")
    let (code, state) = call(HttpGet, "/v1/tenant", token)
    check code == 200
    check state["tenant"].getStr() == "selfserve"
    check state["secrets"] == %*["main"]
    check state["limits"] == %*{"maxUploadBytes": 0, "maxTokenSeconds": 3600}
    check signing[token].secret notin $state

    # A secret of its own choosing, next to the first one.
    let own = "a-secret-of-my-own-0123456789abcdef"
    let (putCode, put) = call(HttpPut, "/v1/secrets/2027", token, $(%*{"secret": own}))
    check putCode == 201
    check not put.hasKey("secret") # it knows it already
    check call(HttpPut, "/v1/secrets/2027", token, $(%*{"secret": own}))[0] == 200
    check call(HttpPut, "/v1/secrets/short", token, $(%*{"secret": "too short"}))[0] == 400
    check call(HttpPut, "/v1/secrets/bad id", token)[0] in [400, 404]
    check call(HttpGet, "/v1/tenant", token)[1]["secrets"] == %*["main", "2027"]
    check app.db.loadTenantDocument()["tenants"]["selfserve"]["secrets"]["2027"].getStr() == own

    check call(HttpPut, "/v1/limits", token, $(%*{"maxTokenSeconds": 120}))[1] ==
      %*{"maxUploadBytes": 0, "maxTokenSeconds": 120}
    check call(HttpPut, "/v1/limits", token, $(%*{"maxUploadBytes": 5000}))[1] ==
      %*{"maxUploadBytes": 5000, "maxTokenSeconds": 120}
    for bad in [%*{"maxTokenSeconds": 0}, %*{"maxTokenSeconds": 90000}, %*{"maxUploadBytes": -1},
                %*{"maxUploads": 1}, %*{"maxTokenSeconds": "60"}, %*[]]:
      checkpoint($bad)
      check call(HttpPut, "/v1/limits", token, $bad)[0] == 400
    check app.db.loadTenantDocument()["tenants"]["selfserve"]["limits"]["maxTokenSeconds"].getInt() == 120

    check call(HttpPut, "/v1/keys/dir-config", token, $(%*{"value": {"path": "mine"}}))[0] == 204
    check call(HttpGet, "/v1/keys", token)[1] == %*{"keys": ["dir-config"]}
    check app.tenants.getTenant("acme").getKey("dir-config").get() != """{"path":"mine"}"""
    check call(HttpDelete, "/v1/keys/dir-config", token)[0] == 204
    check call(HttpDelete, "/v1/keys/dir-config", token)[0] == 404

    # Without a secret nothing can be signed for it.
    check call(HttpDelete, "/v1/secrets/2027", token)[0] == 204
    check call(HttpDelete, "/v1/secrets/2027", token)[0] == 404
    for path in ["/v1/tenant", "/v1/keys", "/v1/jobs"]:
      check call(HttpGet, path, "")[0] == 401
      check call(HttpGet, path, AdminToken)[0] == 401 # the admin token is no tenant token

  test "tenant endpoints reject missing or unknown tokens":
    check call(HttpGet, "/v1/jobs/" & newJobId(), "")[0] == 401
    check call(HttpGet, "/v1/jobs/" & newJobId(), "nope-nope-nope-nope-nope-nope")[0] == 401

  test "a full job succeeds, stores files and delivers the callback":
    # EXIF orientation 6: the 64x48 source displays as 48x64.
    let (code, accepted) = submit(AcmeToken, gradientJpeg(64, 48, orientation = 6), baseSpec())
    check code == 202
    let id = accepted["uploadId"].getStr()
    check isJobId(accepted["jobId"].getStr())
    check accepted["jobId"].getStr() != id
    check accepted["statusUrl"].getStr() == "/v1/jobs/" & accepted["jobId"].getStr()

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
    check call(HttpPut, "/admin/v1/tenants/acme/keys/dead-endpoint", AdminToken,
               $(%*{"value": {"url": "http://127.0.0.1:9/upload/"}}))[0] == 204
    var spec = baseSpec()
    spec["backends"]["http:down"] = %*{"configKey": "dead-endpoint"}
    spec["conversionJobs"][0]["destinationBackends"] = %*["directory", "http:down"]
    let (code, accepted) = submit(AcmeToken, gradientJpeg(40, 30), spec)
    check code == 202
    let done = waitForJob(accepted["uploadId"].getStr(), AcmeToken)
    check done["status"].getStr() == "partial"
    check done["summary"]["failed"].getInt() == 2
    var s3Errors = 0
    for o in done["outputs"]:
      for d in o["destinations"]:
        if d["backend"].getStr() == "http:down":
          check d["status"].getStr() == "failed"
          check "request failed" in d["error"].getStr()
          inc s3Errors
    check s3Errors == 2
    check "secret" notin $done

  test "a misconfigured transformer fails only its outputs":
    var spec = baseSpec()
    spec["transformers"]["watermark"] = %"rotate-90"
    spec["conversionJobs"][1]["transformers"] = %*["watermark"]
    let (_, accepted) = submit(AcmeToken, gradientJpeg(40, 30), spec)
    let done = waitForJob(accepted["uploadId"].getStr(), AcmeToken)
    check done["status"].getStr() == "partial"
    for o in done["outputs"]:
      if o["job"].getStr() == "png":
        check o["status"].getStr() == "failed"
        check "watermark" in o["error"].getStr()

  test "an undecodable upload fails and the callback reports it":
    let (code, accepted) = submit(AcmeToken, "definitely not an image", baseSpec(),
                                  "x.bin", "application/octet-stream")
    check code == 202
    let id = accepted["uploadId"].getStr()
    let done = waitForJob(id, AcmeToken)
    check done["status"].getStr() == "failed"
    check done["error"].getStr() == "unrecognized image format"
    check waitForCallback(id, AcmeToken)["callback"]["status"].getStr() == "delivered"

  test "a failing callback endpoint is retried and then marked failed":
    var spec = baseSpec()
    spec["callbackUrl"] = %(HookBase & "/fail")
    let (_, accepted) = submit(AcmeToken, gradientJpeg(20, 20), spec)
    let id = accepted["uploadId"].getStr()
    let settled = waitForCallback(id, AcmeToken)
    check settled["status"].getStr() == "succeeded"
    check settled["callback"]["status"].getStr() == "failed"
    check settled["callback"]["attempts"].getInt() == 3
    check "500" in settled["callback"]["error"].getStr()

  test "callbacks are delivered over HTTPS with certificate verification":
    var spec = baseSpec()
    spec["callbackUrl"] = %("https://localhost:" & $TlsHookPort & "/secure-hook")
    let (code, accepted) = submit(AcmeToken, gradientJpeg(20, 20), spec)
    check code == 202
    let id = accepted["uploadId"].getStr()
    let settled = waitForCallback(id, AcmeToken)
    checkpoint($settled)
    check settled["callback"]["status"].getStr() == "delivered"
    var found = false
    for hook in tlsHookLog.hooks:
      if hook.path == "/secure-hook" and id in hook.body:
        found = true
        check hook.auth == "Bearer cb-secret-123"
    check found

  test "an HTTPS callback to an untrusted certificate is not delivered":
    var spec = baseSpec()
    spec["callbackUrl"] = %("https://localhost:" & $UntrustedTlsPort & "/x")
    let (_, accepted) = submit(AcmeToken, gradientJpeg(20, 20), spec)
    let settled = waitForCallback(accepted["uploadId"].getStr(), AcmeToken)
    checkpoint($settled)
    check settled["callback"]["status"].getStr() == "failed"
    check "certificate" in settled["callback"]["error"].getStr().toLowerAscii()
    check untrustedHookLog.hooks.len == 0

  test "objects are uploaded to S3, Azure and HTTP backends with valid signatures":
    let azureKey = "azure-test-account-key-0123456789"
    for (key, value) in [
        ("s3-store", %*{"bucket": "media", "endpoint": StoreBase, "region": "eu-west-1",
                        "prefix": "acme", "acl": "public-read"}),
        ("s3-secret", %*{"accessKeyId": "AKIDEXAMPLE", "secretAccessKey": "s3-secret-key"}),
        ("azure-store", %*{"account": "acmestore", "container": "images",
                           "endpoint": StoreBase & "/acmestore"}),
        ("azure-secret", %*{"accountKey": base64Encode(azureKey)}),
        ("http-store", %*{"url": StoreBase & "/upload/", "headers": {"X-Tenant": "acme"}}),
        ("http-secret", %"http-bearer-xyz")]:
      check call(HttpPut, "/admin/v1/tenants/acme/keys/" & key, AdminToken,
                 $(%*{"value": value}))[0] == 204
    var spec = baseSpec()
    spec["backends"]["s3"] = %*{"configKey": "s3-store", "credentialsKey": "s3-secret"}
    spec["backends"]["azure"] = %*{"configKey": "azure-store", "credentialsKey": "azure-secret"}
    spec["backends"]["http"] = %*{"configKey": "http-store", "credentialsKey": "http-secret"}
    spec["conversionJobs"] = %*[{"type": "webp", "resolutions": ["small"],
                                 "destinationBackends": ["s3", "azure", "http"]}]
    spec.delete("keepOrginal")
    let before = storeLog.requests.len
    let (code, accepted) = submit(AcmeToken, gradientJpeg(40, 30), spec)
    check code == 202
    let id = accepted["uploadId"].getStr()
    let done = waitForJob(id, AcmeToken)
    checkpoint($done)
    check done["status"].getStr() == "succeeded"
    check storeLog.requests.len - before == 3

    var locations: seq[string]
    for d in done["outputs"][0]["destinations"]:
      locations.add d["location"].getStr()
    check (StoreBase & "/media/acme/" & id & "/webp/small.webp") in locations
    check (StoreBase & "/acmestore/images/" & id & "/webp/small.webp") in locations
    check (StoreBase & "/upload/" & id & "/webp/small.webp") in locations

    for r in storeLog.requests[before .. ^1]:
      check r.meth == "PUT"
      check r.headers["content-type"] == "image/webp"
      check r.body.len == done["outputs"][0]["bytes"].getInt()
      let decoded = decode(codecWebp, r.body.toOpenArrayByte(0, r.body.high))
      check decoded.width == 32
      if r.path.startsWith("/media/"):
        # Recompute SigV4 from what actually arrived.
        check r.headers["x-amz-content-sha256"] == toHex(sha256(r.body))
        check r.headers["x-amz-acl"] == "public-read"
        let expected = signV4(SigV4Request(
          meth: "PUT", host: "127.0.0.1:" & $StorePort, canonicalUri: r.path,
          headers: @[("content-type", "image/webp"), ("x-amz-acl", "public-read")],
          payloadHash: toHex(sha256(r.body)), region: "eu-west-1", service: "s3",
          accessKey: "AKIDEXAMPLE", secretKey: "s3-secret-key",
          amzDate: r.headers["x-amz-date"]))
        for (k, v) in expected:
          if k == "authorization":
            check r.headers.joined("authorization", ",") == v
      elif r.path.startsWith("/acmestore/"):
        check r.headers["x-ms-blob-type"] == "BlockBlob"
        let expected = sharedKeyAuthorization("acmestore", azureKey, "PUT", r.body.len,
          "image/webp",
          @[("x-ms-blob-type", "BlockBlob"), ("x-ms-date", r.headers.joined("x-ms-date", ", ")),
            ("x-ms-version", AzureApiVersion)], r.path)
        check r.headers["authorization"] == expected
      else:
        check r.path == "/upload/" & id & "/webp/small.webp"
        check r.headers["authorization"] == "Bearer http-bearer-xyz"
        check r.headers["x-tenant"] == "acme"
    check "s3-secret-key" notin $done
    check "http-bearer-xyz" notin $done

  test "backend configuration errors are reported at submission":
    check call(HttpPut, "/admin/v1/tenants/acme/keys/bad-s3", AdminToken,
               $(%*{"value": {"endpoint": StoreBase}}))[0] == 204
    var spec = baseSpec()
    spec["backends"]["s3"] = %*{"configKey": "bad-s3", "credentialsKey": "s3-secret"}
    spec["conversionJobs"][0]["destinationBackends"] = %*["s3"]
    let (code, body) = submit(AcmeToken, gradientJpeg(8, 8), spec)
    check code == 400
    check "bucket" in body["error"].getStr()

  test "storage tiers use each provider's own names":
    let azureKey = "azure-test-account-key-0123456789"
    for (key, value) in [
        ("cold-azure", %*{"account": "acmestore", "container": "images", "accessTier": "Archive",
                          "endpoint": StoreBase & "/acmestore"}),
        ("again-azure", %*{"account": "acmestore", "container": "archived", "accessTier": "Archive",
                           "endpoint": StoreBase & "/acmestore"}),
        ("cold-s3", %*{"bucket": "media", "endpoint": StoreBase, "storageClass": "DEEP_ARCHIVE"})]:
      check call(HttpPut, "/admin/v1/tenants/acme/keys/" & key, AdminToken,
                 $(%*{"value": value}))[0] == 204
    var spec = baseSpec()
    spec.delete("keepOrginal")
    spec["backends"] = %*{"azure": {"configKey": "cold-azure", "credentialsKey": "azure-secret"},
                          "azure:again": {"configKey": "again-azure", "credentialsKey": "azure-secret"},
                          "s3": {"configKey": "cold-s3", "credentialsKey": "s3-secret"}}
    spec["conversionJobs"] = %*[{"type": "webp", "resolutions": ["small"],
                                 "destinationBackends": ["azure", "azure:again", "s3"]}]
    let before = storeLog.requests.len
    let (code, accepted) = submit(AcmeToken, gradientJpeg(40, 30), spec)
    check code == 202
    let done = waitForJob(accepted["uploadId"].getStr(), AcmeToken)
    checkpoint($done)
    check done["status"].getStr() == "succeeded" # also where it was archived already
    for r in storeLog.requests[before .. ^1]:
      if r.path.startsWith("/acmestore/"):
        check r.headers["x-ms-access-tier"] == "Archive"
        check r.headers["authorization"] == sharedKeyAuthorization("acmestore", azureKey, "PUT",
          r.body.len, "image/webp",
          @[("x-ms-blob-type", "BlockBlob"), ("x-ms-date", r.headers.joined("x-ms-date", ", ")),
            ("x-ms-version", AzureApiVersion), ("x-ms-access-tier", "Archive")], r.path)
      else:
        check r.headers["x-amz-storage-class"] == "DEEP_ARCHIVE"
        check "x-amz-storage-class" in r.headers.joined("authorization", ",")

    for (backend, config, answer) in [
        ("azure", %*{"account": "acmestore", "container": "images", "accessTier": "archive"},
         "Hot, Cool, Cold, Archive"),
        ("gcs", %*{"bucket": "media", "storageClass": "GLACIER"}, "NEARLINE"),
        ("s3", %*{"bucket": "media", "storageClass": "GLACIAL"}, "DEEP_ARCHIVE")]:
      check call(HttpPut, "/admin/v1/tenants/acme/keys/wrong", AdminToken,
                 $(%*{"value": config}))[0] == 204
      var bad = baseSpec()
      bad["backends"][backend] = %*{"configKey": "wrong",
        "credentialsKey": (if backend == "azure": "azure-secret" else: "s3-secret")}
      let (badCode, body) = submit(AcmeToken, gradientJpeg(8, 8), bad)
      checkpoint($body)
      check badCode == 400
      check answer in body["error"].getStr()

  test "a tenant host allowlist restricts callbacks and endpoints":
    GammaToken = onboard("gamma", %*["hooks.example.com", "*.blob.core.windows.net"])
    let (code, info) = call(HttpGet, "/admin/v1/tenants/gamma", AdminToken)
    check code == 200
    check info["allowedHosts"].len == 2
    check call(HttpPut, "/admin/v1/tenants/gamma", AdminToken, $(%*{"allowedHosts": ["bad host"]}))[0] == 400
    for (key, value) in [("dir-config", %*{"path": "out"}), ("cb-token", %"x"),
                         ("rotate-90", %*{"degrees": 90}),
                         ("http-store", %*{"url": "https://evil.test/upload"})]:
      check call(HttpPut, "/admin/v1/tenants/gamma/keys/" & key, AdminToken,
                 $(%*{"value": value}))[0] == 204
    let (code1, body1) = submit(GammaToken, gradientJpeg(8, 8), baseSpec())
    check code1 == 400
    check "allowed hosts" in body1["error"].getStr()
    check "PUT /admin/v1/tenants/:id" in body1["error"].getStr()

    var spec = baseSpec()
    spec["callbackUrl"] = %"https://hooks.example.com/done"
    spec["backends"]["http"] = %*{"configKey": "http-store"}
    spec["conversionJobs"][0]["destinationBackends"] = %*["http"]
    let (code2, body2) = submit(GammaToken, gradientJpeg(8, 8), spec)
    check code2 == 400
    check "evil.test" in body2["error"].getStr()

  test "private network destinations are refused unless allowed":
    app.allowPrivateNetworks = false
    manager.allowPrivateNetworks = false
    try:
      var spec = baseSpec()
      spec["backends"]["http"] = %*{"configKey": "http-store", "credentialsKey": "http-secret"}
      spec["conversionJobs"] = %*[{"type": "png", "resolutions": ["thumbnail"],
                                   "destinationBackends": ["directory", "http"]}]
      let (_, accepted) = submit(AcmeToken, gradientJpeg(20, 20), spec)
      let id = accepted["uploadId"].getStr()
      let settled = waitForCallback(id, AcmeToken)
      checkpoint($settled)
      check settled["status"].getStr() == "partial"
      check settled["callback"]["status"].getStr() == "failed"
      check "non-public" in settled["callback"]["error"].getStr()
      check "PIXERVER_ALLOW_PRIVATE_NETWORKS" in settled["callback"]["error"].getStr()
      for d in settled["outputs"][0]["destinations"]:
        if d["backend"].getStr() == "http":
          check "non-public" in d["error"].getStr()
    finally:
      app.allowPrivateNetworks = true
      manager.allowPrivateNetworks = true

  test "the watermark transformer composites the tenant's logo":
    var logo = initRawImage(8, 8, rgba8)
    logo.alphaMode = alphaStraight
    for i in 0 ..< 64:
      logo.data[i * 4] = 255
      logo.data[i * 4 + 3] = 255
    let logoPng = encode(codecPng, logo, nil)
    var logoStr = newString(logoPng.len)
    for i, b in logoPng: logoStr[i] = char(b)
    check call(HttpPut, "/admin/v1/tenants/acme/keys/logo", AdminToken, $(%*{"value": {
      "image": base64Encode(logoStr), "position": "bottom-right", "opacity": 1.0,
      "width": 0.25, "margin": 0}}))[0] == 204
    var spec = baseSpec()
    spec["transformers"]["watermark:logo"] = %"logo"
    spec["resolutions"]["full"] = newJObject()
    spec["conversionJobs"] = %*[{"type": "png", "resolutions": ["full"],
                                 "transformers": ["watermark:logo"],
                                 "destinationBackends": ["directory"]}]
    let (_, accepted) = submit(AcmeToken, gradientJpeg(40, 32), spec)
    let id = accepted["uploadId"].getStr()
    let done = waitForJob(id, AcmeToken)
    checkpoint($done)
    check done["status"].getStr() == "succeeded"
    let path = dataDir / "tenants" / "acme" / "out" / id / "png" / "full.png"
    let bytes = readFile(path)
    let img = decode(codecPng, bytes.toOpenArrayByte(0, bytes.high))
    check img.width == 40
    proc at(x, y: int): (int, int, int) =
      let o = img.rowOffset(y) + x * 4
      (img.data[o].int, img.data[o + 1].int, img.data[o + 2].int)
    check at(38, 30) == (255, 0, 0) # inside the 10x10 logo at the corner
    check at(5, 5) != (255, 0, 0)

  test "outputs are uploaded over FTPS and plain FTP":
    let tlsCtx = newContext(certFile = dataDir / "test-cert.pem",
                            keyFile = dataDir / "test-key.pem", verifyMode = CVerifyNone)
    let ftps = newFakeFtp("acme", "ftp-pass-123", tlsCtx, requireTls = true)
    asyncCheck ftps.serve(FtpsPort)
    let plain = newFakeFtp("acme", "ftp-pass-456")
    asyncCheck plain.serve(FtpPort)
    for (key, value) in [
        ("ftps-store", %*{"host": "127.0.0.1", "port": FtpsPort, "path": "media/in",
                          "publicBaseUrl": "https://cdn.acme.test/media"}),
        ("ftps-secret", %*{"username": "acme", "password": "ftp-pass-123"}),
        ("ftp-store", %*{"host": "127.0.0.1", "port": FtpPort, "tls": "none"}),
        ("ftp-secret", %*{"username": "acme", "password": "ftp-pass-456"}),
        ("ftp-default", %*{"host": "127.0.0.1", "port": FtpPort})]:
      check call(HttpPut, "/admin/v1/tenants/acme/keys/" & key, AdminToken,
                 $(%*{"value": value}))[0] == 204
    var spec = baseSpec()
    spec["backends"]["ftp:secure"] = %*{"configKey": "ftps-store", "credentialsKey": "ftps-secret"}
    spec["backends"]["ftp:plain"] = %*{"configKey": "ftp-store", "credentialsKey": "ftp-secret"}
    spec["conversionJobs"] = %*[{"type": "png", "resolutions": ["thumbnail", "small"],
                                 "destinationBackends": ["ftp:secure", "ftp:plain"]}]
    spec.delete("keepOrginal")
    let (code, accepted) = submit(AcmeToken, gradientJpeg(40, 30), spec)
    check code == 202
    let id = accepted["uploadId"].getStr()
    let done = waitForJob(id, AcmeToken)
    checkpoint($done)
    checkpoint($ftps.commands)
    check done["status"].getStr() == "succeeded"
    check ("/media/in/" & id & "/png/small.png") in ftps.files
    check ("/" & id & "/png/thumbnail.png") in plain.files
    check ftps.files.len == 2
    check plain.files.len == 2
    let stored = ftps.files["/media/in/" & id & "/png/small.png"]
    check decode(codecPng, stored.toOpenArrayByte(0, stored.high)).width == 32
    for path in ftps.files.keys:
      check ".part-" notin path
    # Explicit TLS: AUTH before credentials, encrypted data channel.
    check ftps.commands[0] == "AUTH TLS"
    check "PROT P" in ftps.commands
    check "AUTH TLS" notin plain.commands
    var locations: seq[string]
    for o in done["outputs"]:
      for d in o["destinations"]:
        locations.add d["location"].getStr()
    check ("https://cdn.acme.test/media/" & id & "/png/small.png") in locations
    check ("ftp://127.0.0.1:" & $FtpPort & "/" & id & "/png/small.png") in locations
    check "ftp-pass" notin $done

    # Without "tls": "none" the backend insists on TLS and the plain server
    # (which has no AUTH TLS) is refused instead of receiving a password.
    var spec2 = baseSpec()
    spec2["backends"]["ftp"] = %*{"configKey": "ftp-default", "credentialsKey": "ftp-secret"}
    spec2["conversionJobs"] = %*[{"type": "png", "resolutions": ["thumbnail"],
                                  "destinationBackends": ["ftp"]}]
    spec2.delete("keepOrginal")
    let before = plain.commands.len
    let (_, accepted2) = submit(AcmeToken, gradientJpeg(20, 20), spec2)
    let failed = waitForJob(accepted2["uploadId"].getStr(), AcmeToken)
    checkpoint($failed)
    check failed["status"].getStr() == "failed"
    for c in plain.commands[before .. ^1]:
      check not c.startsWith("PASS")

  test "sftp backends require a host key fingerprint":
    check call(HttpPut, "/admin/v1/tenants/acme/keys/sftp-nokey", AdminToken,
               $(%*{"value": {"host": "sftp.example.com"}}))[0] == 204
    var spec = baseSpec()
    spec["backends"]["sftp"] = %*{"configKey": "sftp-nokey", "credentialsKey": "ftp-secret"}
    spec["conversionJobs"][0]["destinationBackends"] = %*["sftp"]
    let (code, body) = submit(AcmeToken, gradientJpeg(8, 8), spec)
    check code == 400
    check "hostKeySha256" in body["error"].getStr()

  test "admin changes and job records are saved to the state database":
    check call(HttpPut, "/admin/v1/tenants/acme/keys/persisted-key", AdminToken,
               $(%*{"value": "kept"}))[0] == 204
    var saved = app.db.loadTenantDocument()
    check saved["tenants"]["acme"]["keys"]["persisted-key"].getStr() == "kept"
    check saved["tenants"]["acme"]["tokenHashes"].len == 1
    check AcmeToken notin $saved # only its hash
    check saved["tenants"]["acme"]["secrets"]["main"].getStr() == signing[AcmeToken].secret
    check call(HttpDelete, "/admin/v1/tenants/acme/keys/persisted-key", AdminToken)[0] == 204
    check not app.db.loadTenantDocument()["tenants"]["acme"]["keys"].hasKey("persisted-key")
    # A fresh store loaded from the database matches what the API serves.
    let reloaded = newTenantStore()
    discard reloaded.loadTenants(app.db.loadTenantDocument())
    check reloaded.authenticate(AcmeToken).keyNames() == app.tenants.getTenant("acme").keyNames()
    # Finished jobs are written with their final view, callback included.
    var spec = baseSpec()
    let (_, accepted) = submit(AcmeToken, gradientJpeg(16, 16), spec)
    let id = accepted["uploadId"].getStr()
    discard waitForCallback(id, AcmeToken)
    var found = false
    for j in app.db.jobs():
      if id in j.record:
        found = true
        check j.finishedAtMs > 0
        let view = parseJson(j.record)
        check view["status"].getStr() == "succeeded"
        check view["callback"]["status"].getStr() == "delivered"
        check "cb-secret" notin j.record
    check found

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

  test "an upload token works once, and names the job and its files":
    let id = "avatar-" & randomToken(4)
    let token = mint(AcmeToken, baseSpec(), id = id,
                     extra = %*{"reference": {"user": 7, "record": "r-1"}})
    let (code, accepted) = upload("acme", token, gradientJpeg(40, 30))
    checkpoint($accepted)
    check code == 202
    check accepted["uploadId"].getStr() == id
    let jobId = accepted["jobId"].getStr()

    # Not a second time, neither at once nor later, nor with another token of that name.
    let (again, refused) = upload("acme", token, gradientJpeg(40, 30))
    check again == 409
    check refused["jobId"].getStr() == jobId
    let done = waitForJob(id, AcmeToken) # the tenant asks by its own name
    check upload("acme", token, gradientJpeg(40, 30))[0] == 409
    check upload("acme", mint(AcmeToken, baseSpec(), id = id), gradientJpeg(40, 30))[0] == 409

    checkpoint($done)
    check done["status"].getStr() == "succeeded"
    check done["jobId"].getStr() == jobId
    check done["uploadId"].getStr() == id
    check done["reference"] == %*{"user": 7, "record": "r-1"}
    check call(HttpGet, "/v1/jobs/" & jobId, AcmeToken)[1]["uploadId"].getStr() == id
    # The tenant knew these names before the upload.
    for name in ["original.jpg", "webp/small.webp", "png/thumbnail.png"]:
      check fileExists(dataDir / "tenants" / "acme" / "out" / id / name)
    check not dirExists(dataDir / "tenants" / "acme" / "out" / jobId)
    discard waitForCallback(id, AcmeToken)
    var told = 0
    for hook in hookLog.hooks:
      if id in hook.body:
        inc told
        check parseJson(hook.body)["reference"]["record"].getStr() == "r-1"
        check parseJson(hook.body)["uploadId"].getStr() == id
    check told == 1
    check token notin $done and signing[AcmeToken].secret notin $done

  proc ask(tenant, uploadToken, path: string; meth = HttpGet): (int, JsonNode) =
    ## What the tenant's user can do after its upload.
    let client = newAsyncHttpClient()
    try:
      client.headers = newHttpHeaders({"Authorization": "Bearer " & uploadToken})
      if tenant.len > 0: client.headers["X-Pixerver-Tenant"] = tenant
      let resp = waitFor client.request(Base & path, meth)
      let text = waitFor resp.body
      (resp.code.int, (if text.len > 0: parseJson(text) else: newJNull()))
    finally:
      client.close()

  test "the user reads its own job with the upload token, also once that has expired":
    let other = submit(AcmeToken, gradientJpeg(8, 8), baseSpec())[1]["jobId"].getStr()
    let id = "doc-" & randomToken(4)
    let token = mint(AcmeToken, baseSpec(), id = id, seconds = 2)
    let (code, accepted) = upload("acme", token, gradientJpeg(8, 8))
    check code == 202
    let jobId = accepted["jobId"].getStr()
    check ask("acme", token, "/v1/jobs/" & jobId)[1]["uploadId"].getStr() == id
    check ask("acme", token, "/v1/jobs/" & id)[1]["jobId"].getStr() == jobId
    # Nothing else: not another job, not the list, not the tenant's settings.
    check ask("acme", token, "/v1/jobs/" & other)[0] == 404
    check ask("acme", token, "/v1/jobs")[0] == 403
    check ask("acme", token, "/v1/tenant")[0] == 401
    check ask("acme", token, "/v1/keys")[0] == 401
    # The signature is checked against the tenant that the request names.
    check ask("beta", token, "/v1/jobs/" & jobId)[0] == 401
    check ask("nobody", token, "/v1/jobs/" & jobId)[0] == 401
    check ask("", token, "/v1/jobs/" & jobId)[0] == 401
    discard waitForJob(id, AcmeToken)
    waitFor sleepAsync(2100)
    check ask("acme", token, "/v1/jobs/" & jobId)[1]["status"].getStr() == "succeeded"
    let (late, answer) = upload("acme", mint(AcmeToken, baseSpec(), seconds = -1), gradientJpeg(8, 8))
    check late == 401
    check "expired" in answer["error"].getStr()

  proc forge(header, claims: JsonNode; secret: string): string =
    proc part(text: string): string = base64.encode(text, safe = true).strip(chars = {'='})
    result = part($header) & "." & part($claims)
    result.add "." & part(toBytesString(hmacSha256(secret, result)))

  test "upload tokens that prove nothing are refused before the upload is read":
    let secret = signing[AcmeToken].secret
    let hs256 = %*{"alg": "HS256", "typ": "JWT"}
    proc claims(change: proc(c: JsonNode) = nil): JsonNode =
      result = baseSpec()
      result["jti"] = %newJobId()
      result["exp"] = %(getTime().toUnix() + 60)
      if change != nil: change(result)
    proc refusal(token: string; tenant = "acme"): (int, string) =
      let (code, body) = upload(tenant, token, gradientJpeg(8, 8))
      (code, body["error"].getStr())
    let before = app.jobs.list("acme", limit = 500).len

    check refusal(forge(hs256, claims(), "another-secret-0123456789abcdefgh"))[0] == 401
    check refusal(forge(hs256, claims(), signing[BetaToken].secret))[0] == 401
    check refusal(forge(hs256, claims(), secret), tenant = "beta")[0] == 401
    check refusal(forge(%*{"alg": "none"}, claims(), secret)) == (401, "the token must be signed with HS256")
    check refusal(forge(%*{"alg": "none"}, claims(), secret).rsplit('.', 1)[0] & ".")[0] == 401
    check refusal(forge(%*{"alg": "HS512"}, claims(), secret))[0] == 401
    check refusal(forge(%*{"alg": "HS256", "kid": "nope"}, claims(), secret))[0] == 401
    check refusal(forge(hs256, claims(proc(c: JsonNode) = c["iss"] = %"beta"), secret))[0] == 401
    let good = forge(hs256, claims(), secret).split('.')
    check refusal(good[0] & "." & forge(hs256, claims(), "x").split('.')[1] & "." & good[2])[0] == 401
    check refusal("pxt_" & randomToken(32))[0] == 401
    check refusal(AcmeToken) == (403, "an upload needs an upload token, signed with one of the tenant's secrets")
    check refusal("a.b.c")[0] == 401

    # Signed, but not acceptable.
    check "valid for longer" in refusal(forge(hs256, claims(proc(c: JsonNode) =
      c["exp"] = %(getTime().toUnix() + 4000)), secret))[1]
    check "not valid yet" in refusal(forge(hs256, claims(proc(c: JsonNode) =
      c["nbf"] = %(getTime().toUnix() + 300)), secret))[1]
    for (member, value) in [("jti", %"../etc"), ("jti", %".hidden"), ("jti", %""), ("jti", %7),
                            ("exp", %"soon"), ("maxBytes", %0), ("reference", %repeat('x', 3000))]:
      checkpoint(member & " " & ($value)[0 .. min(20, len($value) - 1)])
      check refusal(forge(hs256, claims(proc(c: JsonNode) = c[member] = value), secret))[0] == 401
    check refusal(forge(hs256, claims(proc(c: JsonNode) = c.delete("jti")), secret))[0] == 401
    check refusal(forge(hs256, claims(proc(c: JsonNode) = c.delete("exp")), secret))[0] == 401
    let (bare, why) = refusal(forge(hs256, %*{"jti": newJobId(), "exp": getTime().toUnix() + 60}, secret))
    check bare == 400
    check "no request" in why
    check app.jobs.list("acme", limit = 500).len == before

    # What is fine: naming the tenant and the secret, and times as other libraries write them.
    check upload("acme", forge(%*{"alg": "HS256", "kid": "main"}, claims(proc(c: JsonNode) =
      c["iss"] = %"acme"
      c["exp"] = %(getTime().toUnix().float + 60.5)), secret), gradientJpeg(8, 8))[0] == 202

  test "a refused upload does not use up its token":
    let token = mint(AcmeToken, baseSpec())
    check upload("acme", token, "")[0] == 400
    var wrong = baseSpec()
    wrong["backends"]["directory"]["configKey"] = %"no-such-key"
    let unknown = mint(AcmeToken, wrong)
    check upload("acme", unknown, gradientJpeg(8, 8))[0] == 400
    check upload("acme", token, gradientJpeg(8, 8))[0] == 202
    check upload("acme", token, gradientJpeg(8, 8))[0] == 409

  test "the token's, the tenant's and the service's size limits all hold":
    let image = gradientJpeg(64, 64)
    let (code, body) = upload("acme", mint(AcmeToken, baseSpec(), extra = %*{"maxBytes": 200}), image)
    check code == 413
    check "200 bytes allowed by this upload token (its maxBytes claim)" in body["error"].getStr()
    check call(HttpPut, "/v1/limits", AcmeToken, $(%*{"maxUploadBytes": 300, "maxTokenSeconds": 60}))[0] == 200
    check "300 bytes allowed by this tenant (limits.maxUploadBytes" in
      upload("acme", mint(AcmeToken, baseSpec(), seconds = 30), image)[1]["error"].getStr()
    check "300 bytes" in upload("acme", mint(AcmeToken, baseSpec(), seconds = 30,
                                              extra = %*{"maxBytes": 1_000_000}), image)[1]["error"].getStr()
    let long = upload("acme", mint(AcmeToken, baseSpec(), seconds = 300), image)[1]["error"].getStr()
    check "valid for longer" in long and "limits.maxTokenSeconds" in long
    check call(HttpPut, "/v1/limits", AcmeToken, $(%*{"maxUploadBytes": 0, "maxTokenSeconds": 3600}))[0] == 200
    check upload("acme", mint(AcmeToken, baseSpec(), extra = %*{"maxBytes": image.len}), image)[0] == 202

  test "a long request fits into a token, up to a limit":
    let image = gradientJpeg(8, 8)
    proc sized(padding: int): (int, JsonNode) =
      upload("acme", mint(AcmeToken, baseSpec(), extra = %*{"comment": repeat('x', padding)}), image)
    check sized(9_000)[0] == 202 # about 13 KB as a token
    let (code, body) = sized(11_000)
    check code == 401
    check "longer than" in body["error"].getStr()
    check sized(20_000)[0] == 400 # not even read as a header

  test "a signing secret is replaced without a gap":
    let old = signing[AcmeToken].secret
    let (code, added) = call(HttpPut, "/v1/secrets/next", AcmeToken)
    check code == 201
    let image = gradientJpeg(8, 8)
    check upload("acme", mint(AcmeToken, baseSpec()), image)[0] == 202 # the old one still signs
    signing[AcmeToken] = ("acme", added["secret"].getStr())
    check upload("acme", mint(AcmeToken, baseSpec()), image)[0] == 202
    check upload("acme", mint(AcmeToken, baseSpec(), keyId = "next"), image)[0] == 202
    check upload("acme", mint(AcmeToken, baseSpec(), keyId = "main"), image)[0] == 401
    check call(HttpDelete, "/v1/secrets/main", AcmeToken)[0] == 204
    signing[AcmeToken] = ("acme", old)
    check upload("acme", mint(AcmeToken, baseSpec()), image)[0] == 401
    signing[AcmeToken] = ("acme", added["secret"].getStr())

  test "the tenant lists its jobs, also by the start of their names":
    let prefix = "batch" & randomToken(3) & "-"
    for n in 1 .. 3:
      check upload("acme", mint(AcmeToken, baseSpec(), id = prefix & $n), gradientJpeg(8, 8))[0] == 202
    for n in 1 .. 3: discard waitForJob(prefix & $n, AcmeToken)
    proc names(query: string): seq[string] =
      let (code, body) = call(HttpGet, "/v1/jobs?" & query, AcmeToken)
      doAssert code == 200, $body
      for job in body["jobs"]: result.add job["uploadId"].getStr()
    check names("uploadIdPrefix=" & prefix) == @[prefix & "3", prefix & "2", prefix & "1"] # newest first
    check names("uploadIdPrefix=" & prefix & "&limit=1") == @[prefix & "3"]
    check names("uploadIdPrefix=" & prefix & "&status=succeeded").len == 3
    check names("uploadIdPrefix=" & prefix & "&status=failed").len == 0
    check names("limit=500").len > 3
    check call(HttpGet, "/v1/jobs?status=done", AcmeToken)[0] == 400
    check call(HttpGet, "/v1/jobs?limit=0", AcmeToken)[0] == 400
    check call(HttpGet, "/v1/jobs?uploadIdPrefix=" & prefix, BetaToken)[1]["jobs"].len == 0
    check call(HttpGet, "/v1/jobs/" & prefix & "1", BetaToken)[0] == 404

  test "browsers of other sites may upload and ask":
    let client = newAsyncHttpClient()
    let preflight = waitFor client.request(Base & "/v1/jobs", HttpOptions)
    check preflight.code == Http204
    check preflight.headers["Access-Control-Allow-Origin"] == "*"
    check "X-Pixerver-Tenant" in $preflight.headers["Access-Control-Allow-Headers"]
    check "Authorization" in $preflight.headers["Access-Control-Allow-Headers"]
    let refused = waitFor client.get(Base & "/v1/jobs/" & newJobId())
    check refused.code == Http401
    check refused.headers["Access-Control-Allow-Origin"] == "*" # or the page cannot see why
    let settings = waitFor client.get(Base & "/v1/tenant")
    check not settings.headers.hasKey("Access-Control-Allow-Origin") # never from a browser
    client.close()

  test "the request as a form field no longer works":
    let (code, body) = oldSubmit(AcmeToken, gradientJpeg(8, 8), baseSpec())
    check code == 403
    check "upload token" in body["error"].getStr()

  test "a check that writes stores a test picture through every backend of the request":
    for (key, value) in [("store-dead", %*{"url": "http://127.0.0.1:9/upload/"})]:
      check call(HttpPut, "/admin/v1/tenants/acme/keys/" & key, AdminToken, $(%*{"value": value}))[0] == 204
    var spec = baseSpec()
    spec["backends"]["http:down"] = %*{"configKey": "store-dead"}
    spec["conversionJobs"][0]["destinationBackends"] = %*["directory", "http:down"]
    let (code, answer) = call(HttpPost, "/v1/requests/check?write=true", AcmeToken, $spec)
    checkpoint($answer)
    check code == 202
    let id = answer["uploadId"].getStr()
    check id.startsWith("pixerver-check-")
    check answer["writes"][0]["key"].getStr().startsWith(id & "/")
    var report = call(HttpGet, "/v1/jobs/" & id & "?wait=20", AcmeToken)[1]
    checkpoint($report)
    # The storage that is not there is named; the others have their file.
    var stored, refused = 0
    for o in report["outputs"]:
      for d in o["destinations"]:
        if d["backend"].getStr() == "http:down": inc refused
        elif d["status"].getStr() == "stored": inc stored
    check stored > 0 and refused > 0
    check report["reference"] == %*{"check": true}
    check not report.hasKey("callback") or report["callback"].kind != JObject or
      not report["callback"].hasKey("url")
    # With a name of the tenant's own, which then counts as used.
    var good = baseSpec()
    good.delete("callbackUrl")
    good.delete("callbackCredentialsKey")
    check call(HttpPost, "/v1/requests/check?write=true&uploadId=probe-1", AcmeToken, $good)[0] == 202
    check waitForJob("probe-1", AcmeToken)["status"].getStr() == "succeeded"
    check call(HttpPost, "/v1/requests/check?write=true&uploadId=probe-1", AcmeToken, $good)[0] == 409
    # A request that is wrong is refused before anything is written.
    good["conversionJobs"][0]["type"] = %"nothing"
    check call(HttpPost, "/v1/requests/check?write=true", AcmeToken, $good)[0] == 400

  test "a request is checked without an upload":
    let (code, answer) = call(HttpPost, "/v1/requests/check?uploadId=shoe-1", AcmeToken, $baseSpec())
    checkpoint($answer)
    check code == 200
    check answer["ok"].getBool()
    check answer["writes"].len == 3
    check answer["writes"][0] == %*{"output": "webp", "resolution": "small", "backend": "directory",
                                    "key": "shoe-1/webp/small.webp"}
    check answer["original"] == %*{"kept": true, "backends": ["directory"], "key": "shoe-1/original.{ext}"}
    check answer["callback"].getBool()
    check call(HttpGet, "/v1/jobs/shoe-1", AcmeToken)[0] == 404 # it made no job
    # Without a name, the place of the name is shown.
    var plain = baseSpec()
    plain.delete("keepOrginal")
    plain.delete("callbackUrl")
    plain.delete("callbackCredentialsKey")
    let (_, unnamed) = call(HttpPost, "/v1/requests/check", AcmeToken, $plain)
    check unnamed["writes"][2]["key"].getStr() == "{uploadId}/png/thumbnail.png"
    check unnamed["original"]["backends"] == %["private"]
    check not unnamed["callback"].getBool()
    check not unnamed["original"].hasKey("key") # the private folder names it by job
    check not unnamed.hasKey("ignored")
    # Members that nothing reads are named, and a list with the same name twice is refused.
    var odd = plain.copy()
    odd["callbackURL"] = %"http://example.com/"
    odd["keepOriginl"] = %false
    check call(HttpPost, "/v1/requests/check", AcmeToken, $odd)[1]["ignored"] == %["callbackURL", "keepOriginl"]
    for member in ["resolutions", "destinationBackends"]:
      var twice = plain.copy()
      twice["conversionJobs"][0][member] = %[twice["conversionJobs"][0][member][0], twice["conversionJobs"][0][member][0]]
      let (dup, dupWhy) = call(HttpPost, "/v1/requests/check", AcmeToken, $twice)
      check dup == 400
      check "listed twice" in dupWhy["error"].getStr()
    var text = plain.copy()
    text["keepOriginal"] = %"false"
    check call(HttpPost, "/v1/requests/check", AcmeToken, $text)[1]["original"] == %*{"kept": false}
    # The same answers as an upload would get.
    var wrong = baseSpec()
    wrong["backends"]["directory"]["configKey"] = %"no-such-key"
    let (bad, why) = call(HttpPost, "/v1/requests/check", AcmeToken, $wrong)
    check bad == 400
    check not why["ok"].getBool()
    check "no-such-key" in why["error"].getStr()
    check call(HttpPost, "/v1/requests/check", BetaToken, $baseSpec())[0] == 400 # its own keys
    check call(HttpPost, "/v1/requests/check", AcmeToken, "[]")[0] == 400
    check call(HttpPost, "/v1/requests/check?uploadId=..%2Fx", AcmeToken, $baseSpec())[0] == 400
    check call(HttpPost, "/v1/requests/check", "", $baseSpec())[0] == 401
    check ask("acme", mint(AcmeToken, baseSpec()), "/v1/requests/check", HttpPost)[0] == 401 # not a user's

  test "an upload token says what it allows, without being used up":
    let id = "ask-" & randomToken(4)
    let token = mint(AcmeToken, baseSpec(), id = id, extra = %*{"maxBytes": 5000})
    for _ in 1 .. 2:
      let (code, info) = ask("acme", token, "/v1/upload-token")
      checkpoint($info)
      check code == 200
      check info["uploadId"].getStr() == id
      check info["tenant"].getStr() == "acme"
      check info["maxBytes"].getInt() == 5000
      check not info["used"].getBool()
      check info["expiresAt"].getStr().endsWith("Z")
    let (code, accepted) = upload("acme", token, gradientJpeg(8, 8))
    check code == 202
    let (_, after) = ask("acme", token, "/v1/upload-token")
    check after["used"].getBool()
    check after["jobId"] == accepted["jobId"]
    check after["statusUrl"].getStr() == "/v1/jobs/" & accepted["jobId"].getStr()
    # Refused as an upload with it would be.
    check ask("beta", token, "/v1/upload-token")[0] == 401
    check ask("acme", mint(AcmeToken, baseSpec(), seconds = -1), "/v1/upload-token")[0] == 401
    var wrong = baseSpec()
    wrong["conversionJobs"][0]["type"] = %"tga"
    let (bad, why) = ask("acme", mint(AcmeToken, wrong), "/v1/upload-token")
    check bad == 400
    check "tga" in why["error"].getStr()
    check call(HttpGet, "/v1/upload-token", AcmeToken)[0] == 403
    check call(HttpGet, "/v1/upload-token", "")[0] == 401
    discard waitForJob(id, AcmeToken)

  test "a poll can wait for the result":
    var id, token: string
    var caughtEarly = false
    let big = gradientJpeg(2400, 1800)
    for _ in 1 .. 5: # until a poll is quicker than the job
      id = "wait-" & randomToken(4)
      token = mint(AcmeToken, baseSpec(), id = id)
      check upload("acme", token, big)[0] == 202
      if ask("acme", token, "/v1/jobs/" & id)[1]["status"].getStr() notin ["queued", "running"]:
        continue
      caughtEarly = true
      let started = epochTime()
      # The user, in one request. A slow machine takes a while over this picture,
      # so the wait is long; the answer must come when the job ends, not after it.
      let (code, job) = ask("acme", token, "/v1/jobs/" & id & "?wait=60")
      check code == 200
      check job["status"].getStr() == "succeeded"
      check epochTime() - started < 50
      break
    check caughtEarly
    let again = epochTime()
    check call(HttpGet, "/v1/jobs/" & id & "?wait=20", AcmeToken)[1]["status"].getStr() == "succeeded"
    check epochTime() - again < 2 # nothing to wait for
    check call(HttpGet, "/v1/jobs/" & id & "?wait=61", AcmeToken)[0] == 400
    check call(HttpGet, "/v1/jobs/" & id & "?wait=soon", AcmeToken)[0] == 400
    check call(HttpGet, "/v1/jobs/" & id & "?wait=0", AcmeToken)[0] == 200

  test "the tenant pages through its jobs":
    let prefix = "page" & randomToken(3) & "-"
    for n in 1 .. 3:
      check upload("acme", mint(AcmeToken, baseSpec(), id = prefix & $n), gradientJpeg(8, 8))[0] == 202
      waitFor sleepAsync(3) # ids sort by the millisecond
    for n in 1 .. 3: discard waitForJob(prefix & $n, AcmeToken)
    let (_, first) = call(HttpGet, "/v1/jobs?uploadIdPrefix=" & prefix & "&limit=2", AcmeToken)
    check first["jobs"].len == 2
    check first["jobs"][0]["uploadId"].getStr() == prefix & "3"
    check first["next"] == first["jobs"][1]["jobId"]
    let (_, second) = call(HttpGet, "/v1/jobs?uploadIdPrefix=" & prefix & "&limit=2&before=" &
                           first["next"].getStr(), AcmeToken)
    check second["jobs"].len == 1
    check second["jobs"][0]["uploadId"].getStr() == prefix & "1"
    check not second.hasKey("next")
    check not call(HttpGet, "/v1/jobs?uploadIdPrefix=" & prefix & "&limit=3", AcmeToken)[1].hasKey("next")
    check call(HttpGet, "/v1/jobs?before=nonsense", AcmeToken)[0] == 400

  test "a callback is sent again, and a finished job is forgotten when asked":
    let id = "redo-" & randomToken(4)
    let token = mint(AcmeToken, baseSpec(), id = id)
    check upload("acme", token, gradientJpeg(8, 8))[0] == 202
    discard waitForCallback(id, AcmeToken)
    proc deliveries(): int =
      for hook in hookLog.hooks:
        if id in hook.body: inc result
    check deliveries() == 1
    # Only the tenant, and only its own job.
    for (meth, path) in [(HttpPost, "/callback"), (HttpPost, "/cancel"), (HttpPost, "/retry"), (HttpDelete, "")]:
      check ask("acme", token, "/v1/jobs/" & id & path, meth)[0] == 403 # the user may only read
    check call(HttpPost, "/v1/jobs/" & id & "/callback", BetaToken)[0] == 404
    check call(HttpDelete, "/v1/jobs/" & id, BetaToken)[0] == 404
    let (code, answer) = call(HttpPost, "/v1/jobs/" & id & "/callback", AcmeToken)
    checkpoint($answer)
    check code == 202
    let settled = waitForCallback(id, AcmeToken)
    check settled["callback"]["status"].getStr() == "delivered"
    check settled["callback"]["attempts"].getInt() == 2
    check deliveries() == 2
    # It is finished: nothing to cancel or to try again.
    let (cancelled, why) = call(HttpPost, "/v1/jobs/" & id & "/cancel", AcmeToken)
    check cancelled == 409
    check "finished" in why["error"].getStr()
    check call(HttpPost, "/v1/jobs/" & id & "/retry", AcmeToken)[0] == 409
    check call(HttpPost, "/v1/jobs/no-such-upload/retry", AcmeToken)[0] == 404
    # A job without a callback has none to send.
    var quiet = baseSpec()
    quiet.delete("callbackUrl")
    quiet.delete("callbackCredentialsKey")
    let silent = submit(AcmeToken, gradientJpeg(8, 8), quiet)[1]["uploadId"].getStr()
    discard waitForJob(silent, AcmeToken)
    check call(HttpPost, "/v1/jobs/" & silent & "/callback", AcmeToken)[0] == 409
    # Forgotten: the report is gone, here and in the database; the files stay.
    let jobId = settled["jobId"].getStr()
    let stored = dataDir / "tenants" / "acme" / "out" / id / "webp" / "small.webp"
    check fileExists(stored)
    check call(HttpDelete, "/v1/jobs/" & id, AcmeToken)[0] == 204
    check call(HttpGet, "/v1/jobs/" & id, AcmeToken)[0] == 404
    check call(HttpGet, "/v1/jobs/" & jobId, AcmeToken)[0] == 404
    check call(HttpDelete, "/v1/jobs/" & id, AcmeToken)[0] == 404
    for j in app.db.jobs(): check j.id != jobId
    check fileExists(stored)
    check upload("acme", token, gradientJpeg(8, 8))[0] == 409 # the name stays taken while the token lives

  test "a removed tenant leaves nothing for a later tenant of the same name":
    let first = onboard("reborn")
    check call(HttpPut, "/v1/keys/dir-config", first, $(%*{"value": {"path": "r"}}))[0] == 204
    let spec = %*{"backends": {"directory": {"configKey": "dir-config"}},
                  "resolutions": {"small": {"width": 8}},
                  "conversionJobs": [{"type": "webp", "resolutions": ["small"],
                                      "destinationBackends": ["directory"]}]}
    let (code, accepted) = upload("reborn", mint(first, spec, id = "their-file"), gradientJpeg(16, 16))
    check code == 202
    check waitForJob("their-file", first)["status"].getStr() == "succeeded"
    check call(HttpDelete, "/admin/v1/tenants/reborn", AdminToken)[0] == 204
    for j in app.db.jobs(): check j.tenantId != "reborn"
    for used in app.db.usedUploadTokens(0): check used.tenantId != "reborn"

    let second = onboard("reborn")
    check call(HttpGet, "/v1/jobs", second)[1]["jobs"].len == 0
    check call(HttpGet, "/v1/jobs/their-file", second)[0] == 404
    check call(HttpGet, "/v1/jobs/" & accepted["jobId"].getStr(), second)[0] == 404
    check call(HttpGet, "/v1/jobs/their-file", first)[0] == 401
    # The name of the upload is free again, in memory and in the database.
    check call(HttpPut, "/v1/keys/dir-config", second, $(%*{"value": {"path": "r2"}}))[0] == 204
    check upload("reborn", mint(second, spec, id = "their-file"), gradientJpeg(16, 16))[0] == 202
    check waitForJob("their-file", second)["status"].getStr() == "succeeded"
    check call(HttpGet, "/v1/jobs", second)[1]["jobs"].len == 1

  test "crop settings of any size fail their output, not the service":
    for (key, value) in [("crop-far", %*{"x": high(int), "y": 0, "width": 1, "height": 1}),
                         ("crop-nan", %*{"aspectRatio": "nan:1"}),
                         ("crop-inf", %*{"aspectRatio": "inf:inf"})]:
      check call(HttpPut, "/admin/v1/tenants/acme/keys/" & key, AdminToken, $(%*{"value": value}))[0] == 204
      var spec = baseSpec()
      spec["transformers"]["crop"] = %key
      spec["conversionJobs"][1]["transformers"] = %*["crop"]
      let (_, accepted) = submit(AcmeToken, gradientJpeg(40, 30), spec)
      let done = waitForJob(accepted["uploadId"].getStr(), AcmeToken)
      checkpoint(key & ": " & $done)
      check done["status"].getStr() == "partial"
      for o in done["outputs"]:
        if o["job"].getStr() == "png":
          check o["status"].getStr() == "failed"
          check "crop" in o["error"].getStr()

  test "a token's size limit also holds for a body that does not say its length":
    let token = mint(AcmeToken, baseSpec(), extra = %*{"maxBytes": 200})
    let big = repeat('x', 2 * 1024 * 1024)
    let sock = newAsyncSocket()
    waitFor sock.connect("127.0.0.1", Port(ApiPort))
    # The service answers before the body is through; the rest of the send then
    # fails, which is expected (macOS, with its smaller buffers, shows it).
    let sending = sock.send("POST /v1/jobs HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer " & token &
      "\r\nX-Pixerver-Tenant: acme\r\nContent-Type: multipart/form-data; boundary=b\r\n" &
      "Transfer-Encoding: chunked\r\n\r\n" & toHex(big.len, 6) & "\r\n" & big & "\r\n0\r\n\r\n")
    let answer = waitFor sock.recv(4096)
    sock.close()
    try: waitFor sending
    except CatchableError: discard
    check answer.startsWith("HTTP/1.1 413")
    # Refused by the reader while the body arrived, at the limit plus the form around the file.
    check "exceeds " & $(200 + 1024 * 1024) & " bytes" in answer

  test "a tenant token with a dot, upload ids in another case, and one that looks like a job id":
    check app.tenants.upsertTenant("dotted", "dotted.token.0123456789abcdefgh")
    check call(HttpGet, "/v1/jobs", "dotted.token.0123456789abcdefgh")[0] == 200
    check call(HttpGet, "/v1/jobs", "dotted.token.0123456789abcdefgX")[0] == 401
    discard app.tenants.removeTenant("dotted")

    let spec = %*{"backends": {"directory": {"configKey": "dir-config"}}, "keepOriginal": false,
                  "resolutions": {"small": {"width": 8}},
                  "conversionJobs": [{"type": "webp", "resolutions": ["small"],
                                      "destinationBackends": ["directory"]}]}
    # "Case-1" and "case-1" would share a folder on many file systems.
    check upload("acme", mint(AcmeToken, spec, id = "Case-1"), gradientJpeg(8, 8))[0] == 202
    check upload("acme", mint(AcmeToken, spec, id = "case-1"), gradientJpeg(8, 8))[0] == 409
    let first = waitForJob("Case-1", AcmeToken)
    check call(HttpGet, "/v1/jobs/case-1", AcmeToken)[1]["jobId"] == first["jobId"]

    # A token named like the job id of another job still reads its own job.
    let other = first["jobId"].getStr()
    let token = mint(AcmeToken, spec, id = other)
    check upload("acme", token, gradientJpeg(8, 8))[0] == 202
    let (code, mine) = ask("acme", token, "/v1/jobs/" & other)
    check code == 200
    check mine["uploadId"].getStr() == other
    check mine["jobId"].getStr() != other

  test "an upload token reads its report without what belongs to the tenant":
    for (key, value) in [("store-query", %*{"url": StoreBase & "/upload/{key}?signature=tenant-only"}),
                         ("store-dead", %*{"url": "http://127.0.0.1:9/upload/"})]:
      check call(HttpPut, "/admin/v1/tenants/acme/keys/" & key, AdminToken, $(%*{"value": value}))[0] == 204
    let spec = %*{"backends": {"http:ok": {"configKey": "store-query"}, "http:down": {"configKey": "store-dead"}},
                  "keepOriginal": false, "resolutions": {"small": {"width": 8}},
                  "callbackUrl": HookBase & "/fail",
                  "conversionJobs": [{"type": "webp", "resolutions": ["small"],
                                      "destinationBackends": ["http:ok", "http:down"]}]}
    let token = mint(AcmeToken, spec, id = "viewed-1")
    check upload("acme", token, gradientJpeg(16, 16))[0] == 202
    let whole = waitForCallback("viewed-1", AcmeToken)
    check "signature=tenant-only" in $whole
    check "127.0.0.1:9" in $whole or "request failed" in $whole
    check whole["callback"].hasKey("error")
    let (code, mine) = ask("acme", token, "/v1/jobs/viewed-1")
    check code == 200
    checkpoint($mine)
    check mine["status"] == whole["status"]
    check mine["passed"].len == 1 and mine["failed"].len == 1
    check mine["passed"][0]["location"].getStr().endsWith("/upload/viewed-1/webp/small.webp")
    check mine["failed"][0]["error"].getStr() == "could not be stored"
    check "signature" notin $mine
    check "request failed" notin $mine
    check not mine["callback"].hasKey("error")
    check mine["callback"]["status"] == whole["callback"]["status"]

  test "the operator lists and suspends tenants, and sees the state of the service":
    let token = onboard("paused")
    check call(HttpPut, "/v1/keys/dir-config", token, $(%*{"value": {"path": "p"}}))[0] == 204
    check call(HttpPut, "/v1/keys/cb-token", token, $(%*{"value": "s"}))[0] == 204
    check call(HttpPut, "/v1/keys/rotate-90", token, $(%*{"value": {"degrees": 90}}))[0] == 204
    let (code, all) = call(HttpGet, "/admin/v1/tenants", AdminToken)
    check code == 200
    var mine: JsonNode
    for t in all["tenants"]:
      if t["tenant"].getStr() == "paused": mine = t
    check mine == %*{"tenant": "paused", "suspended": false, "tokens": 1, "secrets": 1, "keys": 3,
                     "pendingJobs": 0}
    check all["tenants"].len >= 3
    check AcmeToken notin $all
    check call(HttpGet, "/admin/v1/tenants", token)[0] == 401
    check call(HttpGet, "/admin/v1/tenants", "")[0] == 401

    check call(HttpPut, "/admin/v1/tenants/paused", AdminToken, """{"suspended": "yes"}""")[0] == 400
    let (changed, now) = call(HttpPut, "/admin/v1/tenants/paused", AdminToken, """{"suspended": true}""")
    check changed == 200
    check now["suspended"].getBool()
    check not now.hasKey("token")
    let userToken = mint(token, baseSpec())
    let (refused, why) = upload("paused", userToken, gradientJpeg(8, 8))
    check refused == 403
    check "suspended" in why["error"].getStr()
    check ask("paused", userToken, "/v1/upload-token")[0] == 403
    # Everything else goes on: its settings, its jobs.
    check call(HttpGet, "/v1/tenant", token)[1]["suspended"].getBool()
    check call(HttpGet, "/v1/jobs", token)[0] == 200
    check call(HttpPut, "/v1/keys/more", token, $(%*{"value": "x"}))[0] == 204
    check app.db.loadTenantDocument()["tenants"]["paused"]["suspended"].getBool()
    let reloaded = newTenantStore()
    discard reloaded.loadTenants(app.db.loadTenantDocument())
    check reloaded.getTenant("paused").suspended
    check not reloaded.getTenant("acme").suspended
    # Other changes leave it as it is; its own limits too.
    check call(HttpPut, "/admin/v1/tenants/paused", AdminToken, """{"allowedHosts": []}""")[1]["suspended"].getBool()
    check call(HttpPut, "/v1/limits", token, """{"maxTokenSeconds": 900}""")[0] == 200
    check app.db.loadTenantDocument()["tenants"]["paused"]["suspended"].getBool()
    check call(HttpPut, "/admin/v1/tenants/paused", AdminToken, """{"suspended": false}""")[0] == 200
    check upload("paused", userToken, gradientJpeg(8, 8))[0] == 202 # the refusal did not use it up

    let (ok, status) = call(HttpGet, "/admin/v1/status", AdminToken)
    checkpoint($status)
    check ok == 200
    check status["version"].getStr() == "dev"
    check %"png" in status["outputTypes"].elems
    check status["workers"].getInt() == 2
    check status["tenants"].getInt() == all["tenants"].len
    check status["jobs"]["known"].getInt() > 0
    check status["limits"]["maxUploadBytes"].getInt() == 100 * 1024 * 1024
    check status["stateDatabase"].getBool()
    check call(HttpGet, "/admin/v1/status", token)[0] == 401

  test "metrics are the operator's, in the format Prometheus reads":
    proc metrics(bearer: string; tenant = ""): (int, string) =
      let client = newAsyncHttpClient()
      try:
        client.headers = newHttpHeaders({"Authorization": "Bearer " & bearer})
        if tenant.len > 0: client.headers["X-Pixerver-Tenant"] = tenant
        let resp = waitFor client.get(Base & "/admin/v1/metrics")
        (resp.code.int, waitFor resp.body)
      finally:
        client.close()
    let before = metrics(AdminToken)
    check before[0] == 200
    proc value(text, name: string): int =
      for line in text.splitLines():
        if line.startsWith(name & " "): return parseInt(line.split(' ')[^1])
      -1
    check "# TYPE pixerver2_jobs_total counter" in before[1]
    check value(before[1], "pixerver2_workers") == 2
    check value(before[1], "pixerver2_uploads_total") > 0
    check value(before[1], "pixerver2_jobs_total{status=\"succeeded\"}") > 0
    check value(before[1], "pixerver2_writes_total{result=\"failed\"}") > 0
    let (code, accepted) = submit(AcmeToken, gradientJpeg(16, 16), baseSpec())
    check code == 202
    discard waitForCallback(accepted["uploadId"].getStr(), AcmeToken)
    let after = metrics(AdminToken)[1]
    for name in ["pixerver2_uploads_total", "pixerver2_jobs_total{status=\"succeeded\"}",
                 "pixerver2_callbacks_total{result=\"delivered\"}"]:
      checkpoint(name)
      check value(after, name) > value(before[1], name) # at least this one; an earlier job may end too
    check value(after, "pixerver2_upload_bytes_total") > value(before[1], "pixerver2_upload_bytes_total")
    # The other two credentials are refused.
    check metrics(AcmeToken)[0] == 401
    check metrics(mint(AcmeToken, baseSpec()), tenant = "acme")[0] == 401

  test "keys and jobs are isolated per tenant":
    # beta has no keys, so acme's key names do not resolve for it
    let (code, body) = submit(BetaToken, gradientJpeg(8, 8), baseSpec())
    check code == 400
    check "dir-config" in body["error"].getStr()
    let (_, accepted) = submit(AcmeToken, gradientJpeg(8, 8), baseSpec())
    let id = accepted["uploadId"].getStr()
    discard waitForJob(id, AcmeToken)
    check call(HttpGet, "/v1/jobs/" & id, BetaToken)[0] == 404

apiServer.close()
hookServer.close()
storeServer.close()
manager.shutdown()
removeDir(dataDir)
