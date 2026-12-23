## AWS Signature Version 4 for single requests (S3 and S3-compatible APIs,
## including Google Cloud Storage's XML API with HMAC keys).

import std/[algorithm, strutils]

import pixerver2/crypto

const EmptyPayloadHash* = "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"

type SigV4Request* = object
  meth*: string           ## "PUT", "GET", ...
  host*: string           ## exactly as sent in the Host header
  canonicalUri*: string   ## already URI-encoded path
  canonicalQuery*: string ## already canonical (sorted, encoded); usually ""
  headers*: seq[(string, string)] ## additional headers to sign and send
  payloadHash*: string    ## hex SHA-256 of the body
  region*: string
  service*: string
  accessKey*: string
  secretKey*: string
  sessionToken*: string
  amzDate*: string        ## yyyyMMdd'T'HHmmss'Z'

proc signV4*(r: SigV4Request): seq[(string, string)] =
  ## Returns the headers to send (everything except Host, which the HTTP
  ## client adds itself), including Authorization.
  var signed: seq[(string, string)] = @[
    ("host", r.host),
    ("x-amz-content-sha256", r.payloadHash),
    ("x-amz-date", r.amzDate)]
  if r.sessionToken.len > 0:
    signed.add ("x-amz-security-token", r.sessionToken)
  for (name, value) in r.headers:
    signed.add (name.toLowerAscii(), value.strip().splitWhitespace().join(" "))
  signed.sort(proc (a, b: (string, string)): int = cmp(a[0], b[0]))

  var canonicalHeaders = ""
  var names: seq[string]
  for (name, value) in signed:
    canonicalHeaders.add name & ":" & value & "\n"
    names.add name
  let signedHeaders = names.join(";")
  let canonicalRequest = [r.meth, r.canonicalUri, r.canonicalQuery, canonicalHeaders,
                          signedHeaders, r.payloadHash].join("\n")
  let date = r.amzDate[0 .. 7]
  let scope = date & "/" & r.region & "/" & r.service & "/aws4_request"
  let stringToSign = "AWS4-HMAC-SHA256\n" & r.amzDate & "\n" & scope & "\n" &
                     toHex(sha256(canonicalRequest))
  let kDate = hmacSha256("AWS4" & r.secretKey, date)
  let kRegion = hmacSha256(kDate, r.region)
  let kService = hmacSha256(kRegion, r.service)
  let kSigning = hmacSha256(kService, "aws4_request")
  let signature = toHex(hmacSha256(kSigning, stringToSign))

  for (name, value) in signed:
    if name != "host":
      result.add (name, value)
  result.add ("authorization", "AWS4-HMAC-SHA256 Credential=" & r.accessKey & "/" & scope &
                               ",SignedHeaders=" & signedHeaders & ",Signature=" & signature)
