## Short-lived signed tokens (JWT, HS256), shared by tokenserver.nim, which
## makes them, and csvcheck.nim, which checks them. Nothing is stored: whoever
## knows the secret can do both.

import std/[base64, json, strutils]
import pixerver2/[crypto, tenants]

const Header = """{"alg":"HS256","typ":"JWT"}"""

type TokenError* = object of CatchableError

proc part(data: string): string =
  encode(data, safe = true).strip(leading = false, chars = {'='})

proc checkSecret*(secret: string) =
  if secret.len < 32:
    raise newException(TokenError, "TOKEN_SECRET must be at least 32 characters")

proc makeToken*(secret, subject: string; expiresAt: int64): string =
  checkSecret(secret)
  result = part(Header) & "." & part($(%*{"sub": subject, "exp": expiresAt}))
  result.add "." & part(toBytesString(hmacSha256(secret, result)))

proc readToken*(secret, token: string; now: int64): string =
  ## The subject of a valid token. The signature is checked before anything
  ## in the token is believed, and only our own header is accepted.
  checkSecret(secret)
  let parts = token.split('.')
  if parts.len != 3 or parts[0] != part(Header):
    raise newException(TokenError, "not a token of this service")
  let signature = part(toBytesString(hmacSha256(secret, parts[0] & "." & parts[1])))
  if not constantTimeEquals(signature, parts[2]):
    raise newException(TokenError, "wrong signature")
  let claims = parseJson(decode(parts[1]))
  if claims["exp"].getBiggestInt() <= now:
    raise newException(TokenError, "the token has expired")
  claims["sub"].getStr()
