## S3 / S3-compatible / GCS backend (PUT Object with SigV4).
##
## config (JSON, from the backend's configKey):
##   bucket         required
##   region         default "us-east-1" (s3) or "auto" (gcs)
##   endpoint       default https://s3.<region>.amazonaws.com (s3) or
##                  https://storage.googleapis.com (gcs); set for R2, MinIO, ...
##   pathStyle      default false for AWS, true for custom endpoints and gcs
##   prefix         optional key prefix
##   acl            optional x-amz-acl, e.g. "public-read"
##   cacheControl   optional Cache-Control
##   storageClass   optional x-amz-storage-class, in the provider's own words:
##                  "GLACIER_IR" or "DEEP_ARCHIVE" for S3, "NEARLINE" or
##                  "ARCHIVE" for gcs. Not checked for a custom endpoint.
##   publicBaseUrl  optional; reported location becomes <publicBaseUrl>/<key>
##
## credentials (JSON, from credentialsKey):
##   {"accessKeyId": "...", "secretAccessKey": "...", "sessionToken": "..."}

import std/[json, strutils, times, uri]

import pixerver2/crypto
import pixerver2/httpout
import pixerver2/netpolicy
import pixerver2/spec
import pixerver2/backends/[common, sigv4]

const
  S3Classes = ["STANDARD", "STANDARD_IA", "ONEZONE_IA", "INTELLIGENT_TIERING", "GLACIER_IR",
               "GLACIER", "DEEP_ARCHIVE", "REDUCED_REDUNDANCY"]
  GcsClasses = ["STANDARD", "NEARLINE", "COLDLINE", "ARCHIVE"]

type
  S3Config* = object
    bucket*, region*, endpoint*, prefix*: string
    acl*, cacheControl*, storageClass*, publicBaseUrl*: string
    pathStyle*: bool
    accessKey*, secretKey*, sessionToken*: string

proc parseS3*(target: BackendTarget): S3Config =
  let what = "backend '" & target.name & "' config"
  let cfg = parseObject(target.config, what)
  let isGcs = target.kind == backendGcs
  result.bucket = cfg.str("bucket", what, required = true)
  if result.bucket.len notin 3 .. 222 or
      not result.bucket.allCharsInSet({'a'..'z', '0'..'9', '.', '-', '_'}):
    raise newException(StorageError, what & ".bucket is not a valid bucket name")
  result.region = cfg.str("region", what, if isGcs: "auto" else: "us-east-1")
  if not result.region.allCharsInSet({'a'..'z', '0'..'9', '-'}):
    raise newException(StorageError, what & ".region is not valid")
  let customEndpoint = cfg.hasKey("endpoint")
  result.endpoint = baseUrl(cfg.str("endpoint", what,
    if isGcs: "https://storage.googleapis.com"
    else: "https://s3." & result.region & ".amazonaws.com"), what & ".endpoint")
  if parseUri(result.endpoint).path.len > 0:
    raise newException(StorageError, what & ".endpoint must not include a path")
  result.pathStyle = cfg.boolean("pathStyle", what, isGcs or customEndpoint)
  if '.' in result.bucket and result.endpoint.startsWith("https://"):
    result.pathStyle = true # dotted buckets break virtual-host TLS names
  result.prefix = cfg.str("prefix", what)
  discard safeSegments(result.prefix, what & ".prefix")
  result.acl = cfg.str("acl", what)
  result.cacheControl = cfg.str("cacheControl", what)
  result.storageClass = cfg.str("storageClass", what)
  if not customEndpoint:
    if isGcs: oneOf(result.storageClass, GcsClasses, what & ".storageClass")
    else: oneOf(result.storageClass, S3Classes, what & ".storageClass")
  if cfg.hasKey("publicBaseUrl"):
    result.publicBaseUrl = baseUrl(cfg.str("publicBaseUrl", what), what & ".publicBaseUrl")

  let cwhat = "backend '" & target.name & "' credentials"
  let creds = parseObject(target.credentials, cwhat)
  result.accessKey = creds.str("accessKeyId", cwhat, required = true)
  result.secretKey = creds.str("secretAccessKey", cwhat, required = true)
  result.sessionToken = creds.str("sessionToken", cwhat)

proc objectLocation*(cfg: S3Config; key: string): tuple[url, host, canonicalUri: string] =
  let endpoint = parseUri(cfg.endpoint)
  # The host as the HTTP client sends it, which is what the server signs
  # against: without the port that the scheme implies, and an IPv6 address in
  # brackets.
  let implied = (endpoint.scheme == "https" and endpoint.port == "443") or
                (endpoint.scheme == "http" and endpoint.port == "80")
  let port = if endpoint.port.len > 0 and not implied: ":" & endpoint.port else: ""
  let hostname = if ':' in endpoint.hostname: "[" & endpoint.hostname & "]" else: endpoint.hostname
  let encodedKey = uriEncode(key, keepSlash = true)
  if cfg.pathStyle:
    result.host = hostname & port
    result.canonicalUri = "/" & uriEncode(cfg.bucket) & "/" & encodedKey
  else:
    result.host = cfg.bucket & "." & hostname & port
    result.canonicalUri = "/" & encodedKey
  result.url = endpoint.scheme & "://" & result.host & result.canonicalUri

proc endpointUrls*(cfg: S3Config): seq[string] =
  @[objectLocation(cfg, "x").url]

proc putS3*(policy: NetPolicy; target: BackendTarget; key: string;
            data: openArray[uint8]; contentType: string): StoredObject =
  let cfg = parseS3(target)
  let fullKey = objectKey(cfg.prefix, key)
  let loc = objectLocation(cfg, fullKey)
  var extra: seq[(string, string)] = @[("content-type", contentType)]
  if cfg.acl.len > 0: extra.add ("x-amz-acl", cfg.acl)
  if cfg.cacheControl.len > 0: extra.add ("cache-control", cfg.cacheControl)
  if cfg.storageClass.len > 0: extra.add ("x-amz-storage-class", cfg.storageClass)
  let body = toStr(data)
  let headers = signV4(SigV4Request(
    meth: "PUT", host: loc.host, canonicalUri: loc.canonicalUri,
    headers: extra, payloadHash: toHex(sha256(body)),
    region: cfg.region, service: "s3",
    accessKey: cfg.accessKey, secretKey: cfg.secretKey, sessionToken: cfg.sessionToken,
    amzDate: now().utc.format("yyyyMMdd'T'HHmmss'Z'")))
  discard send(policy, HttpPut, loc.url, newHttpHeaders(headers), body,
               "backend '" & target.name & "'")
  StoredObject(location:
    if cfg.publicBaseUrl.len > 0: cfg.publicBaseUrl & "/" & uriEncode(fullKey, keepSlash = true)
    else: loc.url)
