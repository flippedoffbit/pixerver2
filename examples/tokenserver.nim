## EXAMPLE: what a tenant's backend does. It issues upload tokens over HTTP on
## a Unix socket.
##
## An upload token is the request itself, signed: which upload, until when,
## and what to make of it and where to store it. This server adds the first
## two to a base token (basetoken.json in this repository is one) and signs
## the result with the tenant's signing secret. The tenant's user then uploads
## one file with it, directly to pixerver2.
##
## There is no port. Only programs running as the same user on this computer
## can open the socket file, so that is the access control.
##
##   export TOKEN_SECRET=...          # a signing secret of the tenant
##   nim c -r examples/tokenserver.nim
##   curl --unix-socket token.sock http://local/tokens -d '{"id": "avatar-42", "minutes": 10}'
##
## examples/csvcheck.nim accepts these tokens too.

import std/[asyncdispatch, asynchttpserver, strutils, times]
import std/json except get
import pixerver2/[ids, server, uploadtoken]

const MaxMinutes = 24 * 60

proc checkSecret*(secret: string) =
  if secret.len < 32:
    raise newException(TokenError, "TOKEN_SECRET must be at least 32 characters")

proc newTokenServer*(path, secret: string; base: JsonNode = newJObject()): Server =
  ## `base` is the job request that every token carries.
  checkSecret(secret)
  if base.kind != JObject:
    raise newException(TokenError, "the base token must be a JSON object")
  result = newServer(unixPath = path, maxBodySize = 4096)
  result.router.post("/tokens") do (ctx: Context) {.async.}:
    var request = newJObject()
    try:
      if ctx.req.body.strip().len > 0:
        request = parseJson(ctx.req.body)
    except ValueError:
      request = nil
    if request == nil or request.kind != JObject:
      await ctx.badRequest("the body must be a JSON object: {\"id\"?, \"minutes\"?, \"reference\"?}")
      return
    # The id names the upload: it works once, stored files start with it and
    # the job can be polled by it. Use the name of your own record.
    let id = if request.hasKey("id"): request["id"].getStr() else: newJobId()
    if not isUploadId(id):
      await ctx.badRequest("id must be 1 to 128 characters of [A-Za-z0-9_.-], starting with a letter or digit")
      return
    let minutes = request{"minutes"}.getInt(15)
    if (request.hasKey("minutes") and request["minutes"].kind != JInt) or minutes notin 1 .. MaxMinutes:
      await ctx.badRequest("minutes must be between 1 and " & $MaxMinutes)
      return
    let expiresAt = getTime().toUnix() + minutes * 60
    var claims = base.copy()
    claims["jti"] = %id
    claims["exp"] = %expiresAt
    if request.hasKey("reference"):
      claims["reference"] = request["reference"]
    await ctx.json(%*{"token": signUploadToken(secret, claims), "uploadId": id,
                      "expiresAt": fromUnix(expiresAt).utc.format("yyyy-MM-dd'T'HH:mm:ss'Z'")}, Http201)

when isMainModule:
  import std/os
  try:
    let basePath = getEnv("BASE_TOKEN")
    let base = if basePath.len > 0: parseFile(basePath) else: newJObject()
    waitFor newTokenServer(getEnv("TOKEN_SOCKET", "token.sock"), getEnv("TOKEN_SECRET"), base).start()
  except TokenError, OSError, IOError, JsonParsingError:
    quit(getCurrentExceptionMsg(), 2)
