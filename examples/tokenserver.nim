## EXAMPLE: issues short-lived tokens over HTTP on a Unix socket.
##
## There is no port. Only programs running as the same user on this computer
## can open the socket file, so that is the access control.
##
##   export TOKEN_SECRET=$(openssl rand -hex 32)
##   nim c -r examples/tokenserver.nim
##   curl --unix-socket token.sock http://local/tokens -d '{"subject": "alice", "minutes": 10}'
##
## examples/csvcheck.nim accepts these tokens. The image service does not: its
## tenants have fixed tokens, set through the admin API.

import std/[asyncdispatch, asynchttpserver, strutils, times]
import std/json except get
import pixerver2/server
import tokens

const MaxMinutes = 24 * 60

proc newTokenServer*(path, secret: string): Server =
  checkSecret(secret)
  result = newServer(unixPath = path, maxBodySize = 4096)
  result.router.post("/tokens") do (ctx: Context) {.async.}:
    var subject = ""
    var minutes = 0
    try:
      let request = parseJson(ctx.req.body)
      subject = request{"subject"}.getStr()
      minutes = request{"minutes"}.getInt(15)
    except ValueError:
      discard # answered below
    if subject.len notin 1 .. 100 or not subject.allCharsInSet({'a'..'z', 'A'..'Z', '0'..'9', '.', '_', '-', '@'}):
      await ctx.badRequest("subject must be 1 to 100 letters, digits or . _ - @")
      return
    if minutes notin 1 .. MaxMinutes:
      await ctx.badRequest("minutes must be between 1 and " & $MaxMinutes)
      return
    let expiresAt = getTime().toUnix() + minutes * 60
    await ctx.json(%*{"token": makeToken(secret, subject, expiresAt),
                      "expiresAt": fromUnix(expiresAt).utc.format("yyyy-MM-dd'T'HH:mm:ss'Z'")}, Http201)

when isMainModule:
  import std/os
  try:
    waitFor newTokenServer(getEnv("TOKEN_SOCKET", "token.sock"), getEnv("TOKEN_SECRET")).start()
  except TokenError, OSError:
    quit(getCurrentExceptionMsg(), 2)
