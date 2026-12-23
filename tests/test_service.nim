## End-to-end tests: admin provisioning, upload, async processing, polling,
## directory storage and callbacks, over real HTTP on localhost.

import std/[asyncdispatch, asynchttpserver, asyncnet, base64, httpclient, json, net, os, strutils, tables]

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
import pixerver2/statedb
import pixerver2/tenants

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

# Self-signed certificate for localhost/127.0.0.1, generated for these tests
# only (100-year validity). Never use it for anything else.
const TestCert = """
-----BEGIN CERTIFICATE-----
MIIDBjCCAe6gAwIBAgIUR9S2b0oz+MM5nncu2bn5bWzwb/owDQYJKoZIhvcNAQEL
BQAwFDESMBAGA1UEAwwJbG9jYWxob3N0MCAXDTI2MTIyMzExNTU1NloYDzIxMjYx
MTI5MTE1NTU2WjAUMRIwEAYDVQQDDAlsb2NhbGhvc3QwggEiMA0GCSqGSIb3DQEB
AQUAA4IBDwAwggEKAoIBAQDWw7v78e0lZwj4ekjtnuKS6j2pQkIdk0RBc0BOicaS
/7SIfV/PCAQV3kYm4KCDhkeccGKckqtfH9s3PMO54TID/fqO1YB9ZyyGIRQIk7zf
sGjjBhAvqEs6FQEJDubZ/dJIFvMfq5rIktUvHq34YAAh/1tuHVEPWN99LVbGy5IG
cVqAB+bU+hyCsD8aHUE27RmnX2xctZurmKsqmWZSSlNcj/6dpnoc+AZbcTU0wlot
aCqCSYcgwQ0DcTlAjTge6D5AkBApoHltMzKDiP4hE2M1zF+OfvFDx6ql6vZrab4r
AuZwJ6Ca8rizhxIKQBxqBoqKhOgXMpjLZaAFZD1MVqv7AgMBAAGjTjBMMB0GA1Ud
DgQWBBQOtK2yPVdChTD4WiDWG1McPqtDyTAPBgNVHRMBAf8EBTADAQH/MBoGA1Ud
EQQTMBGCCWxvY2FsaG9zdIcEfwAAATANBgkqhkiG9w0BAQsFAAOCAQEAJlJa92bo
aUq3ipLR3MSwzqcsHi/VUy9E55PLJPlyn14SXBhqEanrbGMmExWzLpup1LBLLYOA
P9fKUbPb64eA8lg3sUVOnS5YAiA4aIctvJogdwpqB7B0SVgaN/1MYSjSmpaqBiUi
TKVY01kOq3Fz6MtfNM4IFxakkhfV4BXXn4Qm02CjpQZoYI9cjyeKjvHXYgiyMpnl
aBIKU9isO4HkskZppbbDZIGSFNdOmM109XTIRKfD2du/ypmEeOC8BMNR6iFZNkoy
1JeT8nEO8R6g3Hj0iSsAvOErvZ7J/YT5+hfXPcWrHdlzyfvVSO1AC1l6i4bnQEfL
PqiBZ0G+BYROOA==
-----END CERTIFICATE-----
"""
const TestKey = """
-----BEGIN PRIVATE KEY-----
MIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQDWw7v78e0lZwj4
ekjtnuKS6j2pQkIdk0RBc0BOicaS/7SIfV/PCAQV3kYm4KCDhkeccGKckqtfH9s3
PMO54TID/fqO1YB9ZyyGIRQIk7zfsGjjBhAvqEs6FQEJDubZ/dJIFvMfq5rIktUv
Hq34YAAh/1tuHVEPWN99LVbGy5IGcVqAB+bU+hyCsD8aHUE27RmnX2xctZurmKsq
mWZSSlNcj/6dpnoc+AZbcTU0wlotaCqCSYcgwQ0DcTlAjTge6D5AkBApoHltMzKD
iP4hE2M1zF+OfvFDx6ql6vZrab4rAuZwJ6Ca8rizhxIKQBxqBoqKhOgXMpjLZaAF
ZD1MVqv7AgMBAAECggEABYCIPWEqUS39ldgULDpI1bi4kbCH3xgZxI9+U0TGWJfC
eUi0/qnW6PSD2ZUhp5z2ErTyYc6EI3C+fgDJhuaVEHMeSzB/FTdidaE9USbvzM9J
MJ/EJGRsYPWOzDucgHM3Qu+LlQEhewf//DAOBvH2ruhK4FxR6lG9kAhsU7V9bTrI
MYsZphUQE8pOvgwy48b/ZyPXhFadqKMLX4qiBKNlnX8Nil5vtRBWtd8ZE+qshTAO
9lKWEVFqlAs0sU1NyNSql0ZR2YF2gemqtRUkj2KcLQVr+ZB9pS0HPLJfJo/yqgum
1lRmeLsrti9/1gU3ok/nJ9iCJHJ4wHJrIf8GW/sxwQKBgQDu65YehsXrIY1izLSB
XUQNEkw6uMS1la/JgQMmX9fCtOfR7WF4S9oYzBBwMGmRxKrU4o+p3rT3prEx2HOw
STAHBz3qXGi/wqV3Zp/J1uxm3bdivXdKuDptjTuM+z86hwrZsKyYLUt5pIwcife0
+OqcIFGK3U7F/2cQZX78h4pFoQKBgQDmHhTl22/I9W6100nOpMUTkzU/Vdrxe4BI
y+Rh6CsrbhK/JklDwscNsxXp6bO96OFLgLDPF70ecMG/DsB5VFrWt+LTCT5ul8Xl
/uWZc0swPZz+MN0UOR1C7qmkJlrQLquG4XIRQGx6Kch80RWvBdbxWaHocIidcbSG
G62y+BjUGwKBgQCshui/oHj5YyAy8TmDlTLX8Zeka9p4eeAXtZbtthYbHwGsASv6
b2PNtkZEjWEehxMJaZVuiEjL8M5R/UkFSsRovt0CCLsHhmpwP2YxnYbWfVK49bJX
/ZMLmwoesyukevHl4wOvXD39WEppLWP3hiv8lAXuLgN9TQJCv9gkSUgbIQKBgEcT
L303Y7V8KO+8DOXoen5rT1z6lZ9Ud/EEGMwsu3i0jNHBb4ugU37lu3T+G+giT8PU
QcgVGvKV/SGX2tceuNftAAASsNfTxOoe6qeUtrp1rVHNodsnMOSFdpwexJnccFo+
s86kSV0KHsR+h+YBNbxh5OI4L9oBTrLFRccrXe/VAoGAI80K4nDBkgYzg0cMTwrI
x2kP2RPF1fBzhu6xP1a7W4r5qNz3ZfcH5SYDCIBeHglKWV1LYUwGRoON8arhPjkX
TzyyORIXdEdatU6APVZQWvFccF/4U4YPPfiVPqZEG7zcCCJnz75z448sr7YW9OWl
Wm6q6rpwCJS7A9wO+HtL6Cg=
-----END PRIVATE KEY-----
"""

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

proc joined(headers: HttpHeaders; name, sep: string): string =
  ## httpcore splits incoming header values on commas; rebuild the original.
  seq[string](headers[name]).join(sep)

type
  StoredRequest = object
    meth, path, query: string
    headers: HttpHeaders
    body: string
  StoreLog = ref object
    requests: seq[StoredRequest]

proc startStoreServer(port: int): (AsyncHttpServer, StoreLog) =
  ## Accepts any PUT/POST and records it, like a permissive object store.
  let log = StoreLog()
  let srv = newAsyncHttpServer(maxBody = 64 * 1024 * 1024)
  proc cb(req: Request): Future[void] {.async, gcsafe.} =
    # asynchttpserver reuses the headers object per connection: copy it.
    let headers = newHttpHeaders()
    for k, v in req.headers.pairs:
      headers.add(k, v)
    log.requests.add StoredRequest(meth: $req.reqMethod, path: req.url.path,
                                   query: req.url.query, headers: headers,
                                   body: req.body)
    await req.respond(Http200, "")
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
    check call(HttpPut, "/admin/v1/tenants/acme/keys/dead-endpoint", AdminToken,
               $(%*{"value": {"url": "http://127.0.0.1:9/upload/"}}))[0] == 204
    var spec = baseSpec()
    spec["backends"]["http:down"] = %*{"configKey": "dead-endpoint"}
    spec["conversionJobs"][0]["destinationBackends"] = %*["directory", "http:down"]
    let (code, accepted) = submit(AcmeToken, gradientJpeg(40, 30), spec)
    check code == 202
    let done = waitForJob(accepted["jobId"].getStr(), AcmeToken)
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

  test "callbacks are delivered over HTTPS with certificate verification":
    var spec = baseSpec()
    spec["callbackUrl"] = %("https://localhost:" & $TlsHookPort & "/secure-hook")
    let (code, accepted) = submit(AcmeToken, gradientJpeg(20, 20), spec)
    check code == 202
    let id = accepted["jobId"].getStr()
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
    let settled = waitForCallback(accepted["jobId"].getStr(), AcmeToken)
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
    let id = accepted["jobId"].getStr()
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

  test "a tenant host allowlist restricts callbacks and endpoints":
    check call(HttpPut, "/admin/v1/tenants/gamma", AdminToken, $(%*{
      "token": "gamma-token-0123456789abcdefgh",
      "allowedHosts": ["hooks.example.com", "*.blob.core.windows.net"]}))[0] == 201
    let (code, info) = call(HttpGet, "/admin/v1/tenants/gamma", AdminToken)
    check code == 200
    check info["allowedHosts"].len == 2
    check call(HttpPut, "/admin/v1/tenants/gamma", AdminToken, $(%*{
      "token": "gamma-token-0123456789abcdefgh", "allowedHosts": ["bad host"]}))[0] == 400
    for (key, value) in [("dir-config", %*{"path": "out"}), ("cb-token", %"x"),
                         ("rotate-90", %*{"degrees": 90}),
                         ("http-store", %*{"url": "https://evil.test/upload"})]:
      check call(HttpPut, "/admin/v1/tenants/gamma/keys/" & key, AdminToken,
                 $(%*{"value": value}))[0] == 204
    let (code1, body1) = submit("gamma-token-0123456789abcdefgh", gradientJpeg(8, 8), baseSpec())
    check code1 == 400
    check "allowed hosts" in body1["error"].getStr()

    var spec = baseSpec()
    spec["callbackUrl"] = %"https://hooks.example.com/done"
    spec["backends"]["http"] = %*{"configKey": "http-store"}
    spec["conversionJobs"][0]["destinationBackends"] = %*["http"]
    let (code2, body2) = submit("gamma-token-0123456789abcdefgh", gradientJpeg(8, 8), spec)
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
      let id = accepted["jobId"].getStr()
      let settled = waitForCallback(id, AcmeToken)
      checkpoint($settled)
      check settled["status"].getStr() == "partial"
      check settled["callback"]["status"].getStr() == "failed"
      check "non-public" in settled["callback"]["error"].getStr()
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
    let id = accepted["jobId"].getStr()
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
    let id = accepted["jobId"].getStr()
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
    let failed = waitForJob(accepted2["jobId"].getStr(), AcmeToken)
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
    check saved["tenants"]["acme"]["token"].getStr() == AcmeToken
    check call(HttpDelete, "/admin/v1/tenants/acme/keys/persisted-key", AdminToken)[0] == 204
    check not app.db.loadTenantDocument()["tenants"]["acme"]["keys"].hasKey("persisted-key")
    # A fresh store loaded from the database matches what the API serves.
    let reloaded = newTenantStore()
    discard reloaded.loadTenants(app.db.loadTenantDocument())
    check reloaded.authenticate(AcmeToken).keyNames() == app.tenants.getTenant("acme").keyNames()
    # Finished jobs are written with their final view, callback included.
    var spec = baseSpec()
    let (_, accepted) = submit(AcmeToken, gradientJpeg(16, 16), spec)
    let id = accepted["jobId"].getStr()
    discard waitForCallback(id, AcmeToken)
    var found = false
    for j in app.db.jobs():
      if j.id == id:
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
storeServer.close()
manager.shutdown()
removeDir(dataDir)
