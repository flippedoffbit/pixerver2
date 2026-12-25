## Upload tokens: the request as a signed contract.
##
## A tenant's backend signs a JWT (HS256) with one of the tenant's signing
## secrets and gives it to its user, who uploads one file with it. The claims
## say which upload (`jti`, the tenant's own unique name for it: usable once,
## the start of every stored file's name, and what the tenant polls by), until
## when (`exp`) and what to do: every other claim is the job request, as in
## basetoken.json. `reference` is any value of the tenant's, returned unchanged
## in the report and the callback, and `maxBytes` limits the upload.
##
## The tenant is named by the request, not by the token: its secret is what
## the signature is checked with. `iss` may repeat it and must then match.
##
## Nothing in a parsed token may be believed before `signedBy` is true.

import std/[base64, json, strutils]
import pixerver2/crypto

const
  MaxTokenBytes* = 15 * 1024      ## it travels in one header line
  MaxReferenceBytes* = 2048
  ClockLeewaySeconds* = 30
  OwnClaims = ["iss", "sub", "aud", "exp", "nbf", "iat", "jti", "reference", "maxBytes"]
    ## Everything else is the job request.

type
  TokenError* = object of CatchableError

  UploadToken* = ref object of RootObj
    issuer*: string       ## `iss`, or empty
    id*: string           ## `jti`, the upload id
    keyId*: string        ## `kid` of the header; empty tries every secret
    expiresAt*: int64     ## `exp`, Unix seconds
    notBefore*: int64     ## `nbf`, or 0
    maxBytes*: int64      ## or 0
    reference*: JsonNode  ## or nil
    contract*: JsonNode   ## the job request; nil when the token has none
    signedPart, signature: string

proc fail(msg: string) {.noreturn.} =
  raise newException(TokenError, msg)

proc toBase64Url(data: string): string =
  encode(data, safe = true).strip(leading = false, chars = {'='})

proc fromBase64Url(text, what: string): string =
  if text.len == 0 or not text.allCharsInSet({'A'..'Z', 'a'..'z', '0'..'9', '-', '_'}):
    fail("the token's " & what & " is not base64url")
  try:
    decode(text & repeat('=', (4 - text.len mod 4) mod 4))
  except ValueError:
    fail("the token's " & what & " is not base64url")

proc isUploadId*(value: string): bool =
  ## Safe as a folder name in every backend.
  value.len in 1 .. 128 and value[0] in {'a'..'z', 'A'..'Z', '0'..'9'} and
    value.allCharsInSet({'a'..'z', 'A'..'Z', '0'..'9', '_', '-', '.'})

proc seconds(node: JsonNode; claim: string): int64 =
  case node.kind
  of JInt: node.getBiggestInt()
  of JFloat:
    if node.getFloat() < 0 or node.getFloat() > 1e15: fail(claim & " is not a time")
    node.getFloat().int64
  else: fail(claim & " must be a number of seconds since 1970")

proc signUploadToken*(secret: string; claims: JsonNode; keyId = ""): string =
  ## What a tenant's backend does. `claims` needs `jti` and `exp`.
  var header = %*{"alg": "HS256", "typ": "JWT"}
  if keyId.len > 0:
    header["kid"] = %keyId
  result = toBase64Url($header) & "." & toBase64Url($claims)
  result.add "." & toBase64Url(toBytesString(hmacSha256(secret, result)))

proc parseUploadToken*(token: string): UploadToken =
  ## Reads a token without checking its signature or its times.
  if token.len > MaxTokenBytes:
    fail("the token is longer than " & $MaxTokenBytes & " bytes")
  let parts = token.split('.')
  if parts.len != 3:
    fail("not a signed token")
  var header, claims: JsonNode
  try:
    header = parseJson(fromBase64Url(parts[0], "header"))
    claims = parseJson(fromBase64Url(parts[1], "claims"))
  except JsonParsingError, ValueError:
    fail("the token is not JSON")
  if header.kind != JObject or claims.kind != JObject:
    fail("the token is not JSON")
  # Only this one: "none" and algorithms with public keys must never pass.
  if header{"alg"}.getStr() != "HS256":
    fail("the token must be signed with HS256")
  result = UploadToken(signedPart: parts[0] & "." & parts[1],
                       signature: fromBase64Url(parts[2], "signature"))
  if header.hasKey("kid"):
    if header["kid"].kind != JString: fail("kid must be a string")
    result.keyId = header["kid"].getStr()
  if claims.hasKey("iss"):
    if claims["iss"].kind != JString: fail("iss must be a string")
    result.issuer = claims["iss"].getStr()
  if not claims.hasKey("jti") or claims["jti"].kind != JString or
      not isUploadId(claims["jti"].getStr()):
    fail("jti must be 1 to 128 characters of [A-Za-z0-9_.-], starting with a letter or digit, " &
         "and different for every upload")
  result.id = claims["jti"].getStr()
  if not claims.hasKey("exp"):
    fail("exp is required")
  result.expiresAt = seconds(claims["exp"], "exp")
  if claims.hasKey("nbf"):
    result.notBefore = seconds(claims["nbf"], "nbf")
  if claims.hasKey("maxBytes"):
    if claims["maxBytes"].kind != JInt or claims["maxBytes"].getBiggestInt() <= 0:
      fail("maxBytes must be a positive number")
    result.maxBytes = claims["maxBytes"].getBiggestInt()
  if claims.hasKey("reference"):
    if len($claims["reference"]) > MaxReferenceBytes:
      fail("reference is longer than " & $MaxReferenceBytes & " bytes")
    result.reference = claims["reference"]
  var contract = newJObject()
  for name, value in claims.pairs:
    if name notin OwnClaims:
      contract[name] = value
  if contract.len > 0:
    result.contract = contract

proc signedBy*(token: UploadToken; secret: string): bool =
  let expected = toBytesString(hmacSha256(secret, token.signedPart))
  var diff = expected.len xor token.signature.len
  for i in 0 ..< min(expected.len, token.signature.len):
    diff = diff or (expected[i].int xor token.signature[i].int)
  diff == 0

proc checkTimes*(token: UploadToken; now: int64; maxSeconds: int) =
  ## For a new upload. A token may not be valid for longer than `maxSeconds`
  ## from now, so that a tenant's limit also holds for tokens without `nbf`.
  if token.expiresAt <= now:
    fail("the token has expired")
  if token.notBefore > now + ClockLeewaySeconds:
    fail("the token is not valid yet")
  if token.expiresAt - now > maxSeconds + ClockLeewaySeconds:
    fail("the token is valid for longer than the " & $maxSeconds & " seconds this tenant allows (limits.maxTokenSeconds, set with PUT /v1/limits)")
