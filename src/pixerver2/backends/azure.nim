## Azure Blob Storage backend (Put Blob, block blobs).
##
## config (JSON):
##   account        required storage account name
##   container      required
##   endpoint       default https://<account>.blob.core.windows.net
##   prefix         optional key prefix
##   cacheControl   optional x-ms-blob-cache-control
##   accessTier     optional x-ms-access-tier: "Hot", "Cool", "Cold" or "Archive"
##   publicBaseUrl  optional reported location base
##
## credentials: {"accountKey": "<base64>"} for Shared Key signing, or
## {"sasToken": "sv=...&sig=..."} for a SAS with write permission.

import std/[algorithm, base64, json, strutils, times, uri]

import pixerver2/crypto
import pixerver2/httpout
import pixerver2/netpolicy
import pixerver2/spec
import pixerver2/backends/common

const
  AzureApiVersion* = "2023-11-03"
  AccessTiers = ["Hot", "Cool", "Cold", "Archive"]

type
  AzureConfig* = object
    account*, container*, endpoint*, prefix*, cacheControl*, accessTier*, publicBaseUrl*: string
    accountKey*: string ## decoded key bytes
    sasToken*: string

proc parseAzure*(target: BackendTarget): AzureConfig =
  let what = "backend '" & target.name & "' config"
  let cfg = parseObject(target.config, what)
  result.account = cfg.str("account", what, required = true)
  if result.account.len notin 3 .. 24 or not result.account.allCharsInSet({'a'..'z', '0'..'9'}):
    raise newException(StorageError, what & ".account is not a valid storage account name")
  result.container = cfg.str("container", what, required = true)
  if result.container.len notin 3 .. 63 or
      not result.container.allCharsInSet({'a'..'z', '0'..'9', '-'}):
    raise newException(StorageError, what & ".container is not a valid container name")
  result.endpoint = baseUrl(cfg.str("endpoint", what,
    "https://" & result.account & ".blob.core.windows.net"), what & ".endpoint")
  result.prefix = cfg.str("prefix", what)
  discard safeSegments(result.prefix, what & ".prefix")
  result.cacheControl = cfg.str("cacheControl", what)
  result.accessTier = cfg.str("accessTier", what)
  oneOf(result.accessTier, AccessTiers, what & ".accessTier")
  if cfg.hasKey("publicBaseUrl"):
    result.publicBaseUrl = baseUrl(cfg.str("publicBaseUrl", what), what & ".publicBaseUrl")

  let cwhat = "backend '" & target.name & "' credentials"
  let creds = parseObject(target.credentials, cwhat)
  let key = creds.str("accountKey", cwhat)
  result.sasToken = creds.str("sasToken", cwhat).strip(chars = {'?', ' '})
  if key.len == 0 and result.sasToken.len == 0:
    raise newException(StorageError, cwhat & " needs accountKey or sasToken")
  if key.len > 0:
    try:
      result.accountKey = base64.decode(key)
    except ValueError:
      raise newException(StorageError, cwhat & ".accountKey is not valid base64")

proc blobPath*(cfg: AzureConfig; key: string): string =
  ## Encoded path including the container, e.g. "/images/a/b.webp".
  let endpointPath = parseUri(cfg.endpoint).path
  endpointPath & "/" & cfg.container & "/" & uriEncode(key, keepSlash = true)

proc sharedKeyAuthorization*(account: string; key: string; meth: string;
                             contentLength: int; contentType: string;
                             msHeaders: seq[(string, string)];
                             resourcePath: string): string =
  ## Shared Key signature (service version 2015-02-21 and later).
  var headers = msHeaders
  for h in headers.mitems:
    h[0] = h[0].toLowerAscii()
  headers.sort(proc (a, b: (string, string)): int = cmp(a[0], b[0]))
  var canonicalHeaders = ""
  for (name, value) in headers:
    canonicalHeaders.add name & ":" & value.strip() & "\n"
  let stringToSign = [
    meth,
    "",                                         # Content-Encoding
    "",                                         # Content-Language
    (if contentLength > 0: $contentLength else: ""),
    "",                                         # Content-MD5
    contentType,
    "",                                         # Date (x-ms-date is used)
    "", "", "", "",                             # If-* headers
    "",                                         # Range
  ].join("\n") & "\n" & canonicalHeaders & "/" & account & resourcePath
  "SharedKey " & account & ":" & base64.encode(toBytesString(hmacSha256(key, stringToSign)))

proc putAzure*(policy: NetPolicy; target: BackendTarget; key: string;
               data: openArray[uint8]; contentType: string): StoredObject =
  let cfg = parseAzure(target)
  let fullKey = objectKey(cfg.prefix, key)
  let endpoint = parseUri(cfg.endpoint)
  let path = blobPath(cfg, fullKey)
  let base = endpoint.scheme & "://" &
             (if ':' in endpoint.hostname: "[" & endpoint.hostname & "]" else: endpoint.hostname) &
             (if endpoint.port.len > 0: ":" & endpoint.port else: "") & path
  var msHeaders: seq[(string, string)] = @[
    ("x-ms-blob-type", "BlockBlob"),
    ("x-ms-date", now().utc.format("ddd, dd MMM yyyy HH:mm:ss 'GMT'")),
    ("x-ms-version", AzureApiVersion)]
  if cfg.cacheControl.len > 0:
    msHeaders.add ("x-ms-blob-cache-control", cfg.cacheControl)
  if cfg.accessTier.len > 0:
    msHeaders.add ("x-ms-access-tier", cfg.accessTier)
  var headers = newHttpHeaders(msHeaders)
  headers["Content-Type"] = contentType
  var url = base
  if cfg.sasToken.len > 0:
    url = base & "?" & cfg.sasToken
  else:
    headers["Authorization"] = sharedKeyAuthorization(cfg.account, cfg.accountKey, "PUT",
      data.len, contentType, msHeaders, path)
  try:
    discard send(policy, HttpPut, url, headers, toStr(data), "backend '" & target.name & "'")
  except OutboundError as e:
    # Archived blobs cannot be overwritten. Keys start with the id of the
    # upload, which is used once, so this one was stored by an attempt that
    # was interrupted before it was recorded.
    if not ("returned HTTP 409" in e.msg and "<Code>BlobArchived</Code>" in e.msg):
      raise
  StoredObject(location:
    if cfg.publicBaseUrl.len > 0: cfg.publicBaseUrl & "/" & uriEncode(fullKey, keepSlash = true)
    else: base)
