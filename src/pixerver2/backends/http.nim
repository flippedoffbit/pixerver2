## Generic HTTP upload backend: sends each object to a tenant endpoint.
##
## config (JSON):
##   url       required base URL; the object key is appended
##             (https://uploads.example.com/images/ + <key>), or put "{key}"
##             where it belongs: https://example.com/put?name={key}
##   method    "PUT" (default) or "POST"
##   headers   optional object of extra static headers
##
## credentials (optional): a plain string is sent as a bearer token; JSON can
## be {"bearer": "..."}, {"basic": {"username": "...", "password": "..."}},
## or {"header": "X-Api-Key", "value": "..."}.

import std/[base64, httpclient, json, strutils]

import pixerver2/httpout
import pixerver2/netpolicy
import pixerver2/spec
import pixerver2/backends/common

type
  HttpConfig* = object
    url*: string
    meth*: HttpMethod
    headers*: seq[(string, string)]
    authHeader*: (string, string)

proc parseHttpBackend*(target: BackendTarget): HttpConfig =
  let what = "backend '" & target.name & "' config"
  let cfg = parseObject(target.config, what)
  let url = cfg.str("url", what, required = true).strip()
  if not (url.startsWith("https://") or url.startsWith("http://")):
    raise newException(StorageError, what & ".url must start with https:// or http://")
  result.url = url
  case cfg.str("method", what, "PUT").toUpperAscii()
  of "PUT": result.meth = HttpPut
  of "POST": result.meth = HttpPost
  else: raise newException(StorageError, what & ".method must be PUT or POST")
  if cfg.hasKey("headers"):
    if cfg["headers"].kind != JObject:
      raise newException(StorageError, what & ".headers must be an object")
    for name, value in cfg["headers"].pairs:
      if value.kind != JString or name.len == 0 or
          not name.allCharsInSet({'A'..'Z', 'a'..'z', '0'..'9', '-'}) or
          '\r' in value.getStr() or '\n' in value.getStr():
        raise newException(StorageError, what & ".headers." & name & " is not a valid header")
      if name.toLowerAscii() in ["host", "content-length", "transfer-encoding", "connection"]:
        raise newException(StorageError, what & ".headers may not set " & name)
      result.headers.add (name, value.getStr())

  let creds = target.credentials.strip()
  if creds.len == 0:
    return
  if not creds.startsWith("{"):
    result.authHeader = ("Authorization", "Bearer " & creds)
    return
  let cwhat = "backend '" & target.name & "' credentials"
  let c = parseObject(creds, cwhat)
  if c.hasKey("bearer"):
    result.authHeader = ("Authorization", "Bearer " & c.str("bearer", cwhat, required = true))
  elif c.hasKey("basic"):
    let b = c["basic"]
    if b.kind != JObject:
      raise newException(StorageError, cwhat & ".basic must be an object")
    result.authHeader = ("Authorization", "Basic " & base64.encode(
      b.str("username", cwhat & ".basic", required = true) & ":" &
      b.str("password", cwhat & ".basic")))
  elif c.hasKey("header"):
    let name = c.str("header", cwhat, required = true)
    if not name.allCharsInSet({'A'..'Z', 'a'..'z', '0'..'9', '-'}):
      raise newException(StorageError, cwhat & ".header is not a valid header name")
    result.authHeader = (name, c.str("value", cwhat, required = true))
  else:
    raise newException(StorageError, cwhat & " must contain bearer, basic or header")

proc objectUrl*(cfg: HttpConfig; key: string): string =
  let encoded = uriEncode(key, keepSlash = true)
  if "{key}" in cfg.url:
    cfg.url.replace("{key}", encoded)
  elif cfg.url.endsWith("/"):
    cfg.url & encoded
  else:
    cfg.url & "/" & encoded

proc putHttp*(policy: NetPolicy; target: BackendTarget; key: string;
              data: openArray[uint8]; contentType: string): StoredObject =
  let cfg = parseHttpBackend(target)
  let url = objectUrl(cfg, objectKey("", key))
  var headers = newHttpHeaders(cfg.headers)
  headers["Content-Type"] = contentType
  if cfg.authHeader[0].len > 0:
    headers[cfg.authHeader[0]] = cfg.authHeader[1]
  discard send(policy, cfg.meth, url, headers, toStr(data), "backend '" & target.name & "'")
  StoredObject(location: url)
