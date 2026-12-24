## Shared fakes for the end-to-end tests: a callback receiver, a permissive
## object store, a self-signed certificate and a synthetic test image.

import std/[asyncdispatch, asynchttpserver, json, net, strutils]

import pixerver2/rawimage
import pixerver2/imagecodecs

type
  Hook* = object
    path*, auth*, body*: string
  HookLog* = ref object
    hooks*: seq[Hook]

proc startHookServer*(port: int): (AsyncHttpServer, HookLog) =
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
const TestCert* = """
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
const TestKey* = """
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

proc joined*(headers: HttpHeaders; name, sep: string): string =
  ## httpcore splits incoming header values on commas; rebuild the original.
  seq[string](headers[name]).join(sep)

type
  StoredRequest* = object
    meth*, path*, query*: string
    headers*: HttpHeaders
    body*: string
  StoreLog* = ref object
    requests*: seq[StoredRequest]

proc startStoreServer*(port: int): (AsyncHttpServer, StoreLog) =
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
    if "/archived/" in req.url.path: # as Azure answers for an archived blob
      await req.respond(Http409, "<Error><Code>BlobArchived</Code></Error>")
    else:
      await req.respond(Http200, "")
  asyncCheck srv.serve(Port(port), cb, "127.0.0.1")
  (srv, log)


proc gradientJpeg*(w, h: int; orientation = 0): string =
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

