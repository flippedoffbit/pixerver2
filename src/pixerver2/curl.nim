## Minimal bindings to the vendored static libcurl (built by `./build.sh deps`,
## with libssh2, OpenSSL and zlib), plus a small blocking request helper
## for worker threads.
##
## Paths can be overridden with -d:pixerverCurlPrefix=/path/to/prefix.

import std/[os, strutils]

const
  curlPrefix {.strdefine: "pixerverCurlPrefix".} =
    currentSourcePath().parentDir().parentDir().parentDir() / "build" / "vendor" / "curl-prefix"

{.passC: "-I" & curlPrefix / "include" & " -DCURL_STATICLIB -DCURL_DISABLE_TYPECHECK".}
# The archives are linked from config.nims, ahead of OpenSSL and zlib, so
# single-pass linkers (GNU ld, for the static musl build) resolve them.

type
  CurlHandle* = distinct pointer
  CurlCode* = cint
  CurlOption* = cint
  CurlInfo* = cint
  CurlSlist* {.importc: "struct curl_slist", header: "<curl/curl.h>", incompleteStruct.} = object
  CurlOff* = int64

const
  CURLE_OK* = 0.CurlCode
  CURL_GLOBAL_DEFAULT = 3.clong
  CURL_ERROR_SIZE = 256
  CURLUSESSL_ALL* = 3.clong
  CURLFTPAUTH_TLS* = 2.clong
  CURLFTP_CREATE_DIR_RETRY* = 2.clong
  CURLSSH_AUTH_PUBLICKEY* = 1.clong
  CURLSSH_AUTH_PASSWORD* = 2.clong
  CURLSSH_AUTH_KEYBOARD* = 8.clong

var
  CURLOPT_URL* {.importc, header: "<curl/curl.h>".}: CurlOption
  CURLOPT_NOBODY* {.importc, header: "<curl/curl.h>".}: CurlOption
  CURLOPT_LOW_SPEED_LIMIT* {.importc, header: "<curl/curl.h>".}: CurlOption
  CURLOPT_LOW_SPEED_TIME* {.importc, header: "<curl/curl.h>".}: CurlOption
  CURLOPT_ERRORBUFFER* {.importc, header: "<curl/curl.h>".}: CurlOption
  CURLOPT_WRITEFUNCTION* {.importc, header: "<curl/curl.h>".}: CurlOption
  CURLOPT_WRITEDATA* {.importc, header: "<curl/curl.h>".}: CurlOption
  CURLOPT_READFUNCTION* {.importc, header: "<curl/curl.h>".}: CurlOption
  CURLOPT_READDATA* {.importc, header: "<curl/curl.h>".}: CurlOption
  CURLOPT_UPLOAD* {.importc, header: "<curl/curl.h>".}: CurlOption
  CURLOPT_INFILESIZE_LARGE* {.importc, header: "<curl/curl.h>".}: CurlOption
  CURLOPT_POSTFIELDS* {.importc, header: "<curl/curl.h>".}: CurlOption
  CURLOPT_POSTFIELDSIZE_LARGE* {.importc, header: "<curl/curl.h>".}: CurlOption
  CURLOPT_CUSTOMREQUEST* {.importc, header: "<curl/curl.h>".}: CurlOption
  CURLOPT_HTTPHEADER* {.importc, header: "<curl/curl.h>".}: CurlOption
  CURLOPT_TIMEOUT_MS* {.importc, header: "<curl/curl.h>".}: CurlOption
  CURLOPT_CONNECTTIMEOUT_MS* {.importc, header: "<curl/curl.h>".}: CurlOption
  CURLOPT_NOSIGNAL* {.importc, header: "<curl/curl.h>".}: CurlOption
  CURLOPT_FOLLOWLOCATION* {.importc, header: "<curl/curl.h>".}: CurlOption
  CURLOPT_PROTOCOLS_STR* {.importc, header: "<curl/curl.h>".}: CurlOption
  CURLOPT_REDIR_PROTOCOLS_STR* {.importc, header: "<curl/curl.h>".}: CurlOption
  CURLOPT_RESOLVE* {.importc, header: "<curl/curl.h>".}: CurlOption
  CURLOPT_PROXY* {.importc, header: "<curl/curl.h>".}: CurlOption
  CURLOPT_USERAGENT* {.importc, header: "<curl/curl.h>".}: CurlOption
  CURLOPT_CAINFO* {.importc, header: "<curl/curl.h>".}: CurlOption
  CURLOPT_CAPATH* {.importc, header: "<curl/curl.h>".}: CurlOption
  CURLOPT_USERNAME* {.importc, header: "<curl/curl.h>".}: CurlOption
  CURLOPT_PASSWORD* {.importc, header: "<curl/curl.h>".}: CurlOption
  CURLOPT_USE_SSL* {.importc, header: "<curl/curl.h>".}: CurlOption
  CURLOPT_FTPSSLAUTH* {.importc, header: "<curl/curl.h>".}: CurlOption
  CURLOPT_FTP_CREATE_MISSING_DIRS* {.importc, header: "<curl/curl.h>".}: CurlOption
  CURLOPT_POSTQUOTE* {.importc, header: "<curl/curl.h>".}: CurlOption
  CURLOPT_FTP_USE_EPSV* {.importc, header: "<curl/curl.h>".}: CurlOption
  CURLOPT_FTP_SKIP_PASV_IP* {.importc, header: "<curl/curl.h>".}: CurlOption
  CURLOPT_SSH_HOST_PUBLIC_KEY_SHA256* {.importc, header: "<curl/curl.h>".}: CurlOption
  CURLOPT_SSH_AUTH_TYPES* {.importc, header: "<curl/curl.h>".}: CurlOption
  CURLOPT_SSH_PRIVATE_KEYFILE* {.importc, header: "<curl/curl.h>".}: CurlOption
  CURLOPT_SSH_PUBLIC_KEYFILE* {.importc, header: "<curl/curl.h>".}: CurlOption
  CURLOPT_KEYPASSWD* {.importc, header: "<curl/curl.h>".}: CurlOption
  CURLINFO_RESPONSE_CODE* {.importc, header: "<curl/curl.h>".}: CurlInfo

proc curl_global_init(flags: clong): CurlCode {.importc, header: "<curl/curl.h>".}
proc curl_easy_init(): CurlHandle {.importc, header: "<curl/curl.h>".}
proc curl_easy_cleanup(h: CurlHandle) {.importc, header: "<curl/curl.h>".}
proc curl_easy_perform(h: CurlHandle): CurlCode {.importc, header: "<curl/curl.h>".}
proc curl_easy_setopt(h: CurlHandle; opt: CurlOption): CurlCode
  {.importc, header: "<curl/curl.h>", varargs.}
proc curl_easy_getinfo(h: CurlHandle; info: CurlInfo): CurlCode
  {.importc, header: "<curl/curl.h>", varargs.}
proc curl_easy_strerror(code: CurlCode): cstring {.importc, header: "<curl/curl.h>".}
proc curl_slist_append(list: ptr CurlSlist; s: cstring): ptr CurlSlist
  {.importc, header: "<curl/curl.h>".}
proc curl_slist_free_all(list: ptr CurlSlist) {.importc, header: "<curl/curl.h>".}
proc c_curl_version(): cstring {.importc: "curl_version", header: "<curl/curl.h>".}

# Initialized once on the main thread at program start, before any worker
# thread exists (curl_global_init is not required to be thread-safe).
discard curl_global_init(CURL_GLOBAL_DEFAULT)

proc libcurlVersion*(): string = $c_curl_version()

type
  CurlError* = object of CatchableError
    code*: int

  ## Collects a response body, keeping at most `limit` bytes.
  Sink = object
    data: string
    limit: int

  Source = object
    data: ptr UncheckedArray[char]
    len, pos: int

  Easy* = object
    ## One configured transfer. Strings and lists handed to curl are kept
    ## alive here until `close`.
    h: CurlHandle
    errBuf: array[CURL_ERROR_SIZE, char]
    lists: seq[ptr CurlSlist]
    keep: seq[string]
    sink: Sink
    source: Source

proc writeCb(p: ptr UncheckedArray[char]; size, n: csize_t; user: pointer): csize_t {.cdecl.} =
  let s = cast[ptr Sink](user)
  let total = int(size * n)
  let room = max(0, s.limit - s.data.len)
  let take = min(room, total)
  if take > 0:
    let start = s.data.len
    s.data.setLen(start + take)
    copyMem(addr s.data[start], p, take)
  csize_t(total) # accept (and drop) the rest

proc readCb(p: ptr UncheckedArray[char]; size, n: csize_t; user: pointer): csize_t {.cdecl.} =
  let s = cast[ptr Source](user)
  let take = min(int(size * n), s.len - s.pos)
  if take > 0:
    copyMem(p, addr s.data[s.pos], take)
    s.pos += take
  csize_t(take)

proc check(e: var Easy; code: CurlCode; what: string) =
  if code != CURLE_OK:
    raise newException(CurlError, what & ": " & $curl_easy_strerror(code))

proc init*(e: var Easy; responseLimit = 1 shl 20) =
  e.h = curl_easy_init()
  if pointer(e.h) == nil:
    raise newException(CurlError, "curl_easy_init failed")
  e.sink.limit = responseLimit
  e.check(curl_easy_setopt(e.h, CURLOPT_ERRORBUFFER, addr e.errBuf[0]), "errorbuffer")
  e.check(curl_easy_setopt(e.h, CURLOPT_NOSIGNAL, 1.clong), "nosignal")
  e.check(curl_easy_setopt(e.h, CURLOPT_FOLLOWLOCATION, 0.clong), "followlocation")
  # Never pick up http_proxy/https_proxy/all_proxy from the environment: a
  # proxy would defeat address pinning.
  e.check(curl_easy_setopt(e.h, CURLOPT_PROXY, cstring""), "proxy")
  e.check(curl_easy_setopt(e.h, CURLOPT_USERAGENT, cstring"pixerver2"), "useragent")
  e.check(curl_easy_setopt(e.h, CURLOPT_WRITEFUNCTION, writeCb), "writefunction")
  e.check(curl_easy_setopt(e.h, CURLOPT_WRITEDATA, addr e.sink), "writedata")

proc close*(e: var Easy) =
  if pointer(e.h) != nil:
    curl_easy_cleanup(e.h)
    e.h = CurlHandle(nil)
  for l in e.lists:
    curl_slist_free_all(l)
  e.lists.setLen(0)
  e.keep.setLen(0)

proc setStr*(e: var Easy; opt: CurlOption; value: string) =
  ## curl copies string options (CURLOPT_POSTFIELDS excepted).
  if '\0' in value: # curl would see only what comes before it
    raise newException(CurlError, "setopt: a zero byte in a text option")
  e.check(curl_easy_setopt(e.h, opt, value.cstring), "setopt")

proc setLong*(e: var Easy; opt: CurlOption; value: int) =
  e.check(curl_easy_setopt(e.h, opt, value.clong), "setopt")

proc setList*(e: var Easy; opt: CurlOption; items: openArray[string]) =
  if items.len == 0:
    return
  var list: ptr CurlSlist = nil
  for item in items:
    let next = curl_slist_append(list, item.cstring)
    if next == nil:
      curl_slist_free_all(list)
      raise newException(CurlError, "out of memory")
    list = next
  e.lists.add list
  e.check(curl_easy_setopt(e.h, opt, list), "setopt")

proc setBody*(e: var Easy; data: openArray[char]) =
  ## Request body for HTTP (sent as-is, Content-Length set). `data` must stay
  ## alive until `perform` returns.
  e.check(curl_easy_setopt(e.h, CURLOPT_POSTFIELDSIZE_LARGE, CurlOff(data.len)), "bodysize")
  e.check(curl_easy_setopt(e.h, CURLOPT_POSTFIELDS,
    if data.len > 0: cast[pointer](unsafeAddr data[0]) else: cast[pointer](cstring"")), "body")

proc setUpload*(e: var Easy; data: openArray[char]) =
  ## Upload body for FTP/SFTP. `data` must stay alive until `perform` returns.
  e.source = Source(data: if data.len > 0: cast[ptr UncheckedArray[char]](unsafeAddr data[0])
                          else: nil,
                    len: data.len)
  e.check(curl_easy_setopt(e.h, CURLOPT_UPLOAD, 1.clong), "upload")
  e.check(curl_easy_setopt(e.h, CURLOPT_READFUNCTION, readCb), "readfunction")
  e.check(curl_easy_setopt(e.h, CURLOPT_READDATA, addr e.source), "readdata")
  e.check(curl_easy_setopt(e.h, CURLOPT_INFILESIZE_LARGE, CurlOff(data.len)), "infilesize")

var trustStore {.threadvar.}: tuple[done: bool, file, dir: string]

proc findTrustStore(): tuple[done: bool, file, dir: string] =
  ## SSL_CERT_FILE / SSL_CERT_DIR when set, otherwise the first CA bundle
  ## found in the usual places (the container image ships
  ## /etc/ssl/certs/ca-certificates.crt).
  result.done = true
  result.file = getEnv("SSL_CERT_FILE")
  result.dir = getEnv("SSL_CERT_DIR")
  if result.file.len > 0 or result.dir.len > 0:
    return
  for candidate in ["/etc/ssl/certs/ca-certificates.crt", "/etc/pki/tls/certs/ca-bundle.crt",
                    "/etc/ssl/ca-bundle.pem", "/etc/ssl/cert.pem",
                    "/etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem",
                    "/opt/homebrew/etc/ca-certificates/cert.pem",
                    "/usr/local/etc/ca-certificates/cert.pem"]:
    if fileExists(candidate):
      result.file = candidate
      return
  if dirExists("/etc/ssl/certs"):
    result.dir = "/etc/ssl/certs"

proc trustStoreLocation*(): tuple[file, dir: string] =
  ## Where the certificate authorities for outbound TLS come from; both empty
  ## when none were found.
  let found = findTrustStore()
  (found.file, found.dir)

proc useTrustStore*(e: var Easy) =
  if not trustStore.done:
    trustStore = findTrustStore()
  if trustStore.file.len > 0:
    e.setStr(CURLOPT_CAINFO, trustStore.file)
  if trustStore.dir.len > 0:
    e.setStr(CURLOPT_CAPATH, trustStore.dir)

proc perform*(e: var Easy) =
  ## Runs the transfer; raises `CurlError` with curl's detailed message.
  let code = curl_easy_perform(e.h)
  if code != CURLE_OK:
    let detail = $cast[cstring](addr e.errBuf[0])
    var err = newException(CurlError,
      if detail.len > 0: detail.strip() else: $curl_easy_strerror(code))
    err.code = code.int
    raise err

proc responseCode*(e: var Easy): int =
  var code: clong
  e.check(curl_easy_getinfo(e.h, CURLINFO_RESPONSE_CODE, addr code), "getinfo")
  code.int

proc responseBody*(e: Easy): string = e.sink.data
