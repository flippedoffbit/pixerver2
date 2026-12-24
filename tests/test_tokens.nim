## Upload tokens on their own; tests/test_service.nim sends them to the API.

import std/[base64, json, strutils]
import unittest

import pixerver2/[crypto, uploadtoken]

const Secret = "a-signing-secret-0123456789abcdef"

proc part(text: string): string = base64.encode(text, safe = true).strip(chars = {'='})

proc forge(header, claims: string; secret = Secret): string =
  result = part(header) & "." & part(claims)
  result.add "." & part(toBytesString(hmacSha256(secret, result)))

suite "upload tokens":
  let request = %*{"backends": {"directory": {"configKey": "dir"}},
                   "conversionJobs": [{"type": "png"}]}

  test "the claims are the upload and the request":
    var claims = request.copy()
    claims["jti"] = %"avatar-42"
    claims["exp"] = %2_000_000_000
    claims["nbf"] = %1_900_000_000
    claims["iss"] = %"acme"
    claims["iat"] = %1_900_000_000
    claims["maxBytes"] = %5000
    claims["reference"] = %*{"record": 7}
    let token = parseUploadToken(signUploadToken(Secret, claims, keyId = "2026"))
    check token.signedBy(Secret)
    check not token.signedBy(Secret & "x")
    check not token.signedBy("")
    check (token.id, token.issuer, token.keyId) == ("avatar-42", "acme", "2026")
    check (token.expiresAt, token.notBefore, token.maxBytes) == (2_000_000_000'i64, 1_900_000_000'i64, 5000'i64)
    check token.reference == %*{"record": 7}
    check token.contract == request # nothing of the token's own is left in it

  test "a token without a request has none":
    let token = parseUploadToken(signUploadToken(Secret, %*{"jti": "a", "exp": 5}))
    check token.contract == nil
    check token.reference == nil
    check token.keyId == "" and token.issuer == ""

  test "times":
    let token = parseUploadToken(signUploadToken(Secret, %*{"jti": "a", "exp": 1000, "nbf": 900}))
    token.checkTimes(950, 60)
    token.checkTimes(880, 600) # clocks differ a little
    expect TokenError: token.checkTimes(1000, 60)
    expect TokenError: token.checkTimes(800, 600)
    expect TokenError: token.checkTimes(900, 60) # valid for longer than allowed
    check parseUploadToken(signUploadToken(Secret, %*{"jti": "a", "exp": 1000.9})).expiresAt == 1000

  test "what is not a token is refused, without a crash":
    const Header = """{"alg":"HS256"}"""
    for (header, claims) in [
        (Header, "{}"), (Header, """{"jti":"a"}"""), (Header, """{"exp":5}"""),
        (Header, """{"jti":7,"exp":5}"""), (Header, """{"jti":"","exp":5}"""),
        (Header, """{"jti":"../x","exp":5}"""), (Header, """{"jti":".x","exp":5}"""),
        (Header, """{"jti":"a/b","exp":5}"""), (Header, """{"jti":"a b","exp":5}"""),
        (Header, """{"jti":"a","exp":"5"}"""), (Header, """{"jti":"a","exp":null}"""),
        (Header, """{"jti":"a","exp":-1.5}"""), (Header, """{"jti":"a","exp":1e300}"""),
        (Header, """{"jti":"a","exp":5,"nbf":"1"}"""), (Header, """{"jti":"a","exp":5,"iss":7}"""),
        (Header, """{"jti":"a","exp":5,"maxBytes":0}"""), (Header, """{"jti":"a","exp":5,"maxBytes":"9"}"""),
        (Header, """{"jti":"a","exp":5,"reference":"""" & repeat('x', 3000) & """"}"""),
        (Header, "[]"), (Header, "null"), (Header, "not json"), (Header, ""),
        ("""{"alg":"none"}""", """{"jti":"a","exp":5}"""), ("""{"alg":"hs256"}""", """{"jti":"a","exp":5}"""),
        ("""{"alg":"RS256"}""", """{"jti":"a","exp":5}"""), ("""{}""", """{"jti":"a","exp":5}"""),
        ("""{"alg":"HS256","kid":7}""", """{"jti":"a","exp":5}"""), ("[]", """{"jti":"a","exp":5}"""),
        ("""{"alg":["HS256"]}""", """{"jti":"a","exp":5}""")]:
      checkpoint(header & " " & claims[0 .. min(claims.high, 60)])
      expect TokenError: discard parseUploadToken(forge(header, claims))
    for text in ["", ".", "..", "a.b", "a.b.c.d", "a.b.c", "!!.!!.!!", part(Header) & "." & part("{}") & ".",
                 part(Header) & ". ." & part("x"), repeat("a", 20_000) & ".b.c"]:
      checkpoint(text[0 .. min(text.high, 40)])
      expect TokenError: discard parseUploadToken(text)

  test "upload ids are safe as folder names":
    for good in ["a", "avatar-42", "2026.12.24_a-b", "A1", repeat('a', 128)]:
      check isUploadId(good)
    for bad in ["", ".", "..", ".a", "-a", "_a", "a/b", "a\\b", "a b", "a:b", "é", repeat('a', 129)]:
      check not isUploadId(bad)
