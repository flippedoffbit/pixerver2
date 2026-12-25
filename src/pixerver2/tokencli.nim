## `pixerver2 token`: signs an upload token, as a tenant's backend would.
## For trying the service out and for scripts; see uploadtoken.nim.

import std/[json, os, parseutils, strutils, times]
import pixerver2/[ids, uploadtoken]

const TokenUsage* = """
usage: pixerver2 token [options] REQUEST.json     ("-" reads standard input)

Prints an upload token for one file. REQUEST.json is the job request: what to
make of the upload and where to store it (see basetoken.json).

  --id ID            your own unique name for this upload: it can be used once,
                     stored files start with it and you can poll by it
                     (made up when left out, and printed to standard error)
  --minutes N        how long the token can be used (default 10)
  --reference TEXT   returned unchanged in the report and the callback
  --max-bytes N      largest upload this token allows
  --key-id ID        which of the tenant's signing secrets this is (kid)
  --secret-file FILE the signing secret; otherwise $PIXERVER_SIGNING_SECRET

Upload with:
  curl HOST/v1/jobs -H "X-Pixerver-Tenant: TENANT" -H "Authorization: Bearer TOKEN" -F file=@photo.jpg
"""

proc whole(text: string; most: int): int =
  ## A number from 1 to `most`, or 0 for anything else.
  try:
    let n = parseInt(text)
    if n in 1 .. most: n else: 0
  except ValueError:
    0

proc runToken*(args: seq[string]): int =
  ## Exit code: 0 done, 2 for bad arguments.
  if args.len == 0 or "--help" in args or "-h" in args:
    stdout.write TokenUsage
    return if args.len == 0: 2 else: 0
  var id, reference, keyId, secretFile, input: string
  var minutes = 10
  var maxBytes = 0
  proc bad(msg: string): int =
    stderr.writeLine "pixerver2 token: ", msg
    2
  var i = 0
  while i < args.len:
    let arg = args[i]
    inc i
    if arg in ["--id", "--minutes", "--reference", "--max-bytes", "--key-id", "--secret-file"]:
      if i >= args.len: return bad(arg & " needs a value")
      let value = args[i]
      inc i
      case arg
      of "--id": id = value
      of "--reference": reference = value
      of "--key-id": keyId = value
      of "--secret-file": secretFile = value
      of "--minutes":
        minutes = whole(value, 525_600) # a year
        if minutes < 1: return bad("--minutes must be between 1 and 525600")
      else:
        maxBytes = whole(value, high(int) div 2)
        if maxBytes < 1: return bad("--max-bytes must be a positive number")
    elif arg.len > 1 and arg[0] == '-':
      return bad("unknown option " & arg)
    elif input.len > 0:
      return bad("only one request file")
    else:
      input = arg
  if input.len == 0: return bad("the request file is missing")
  var secret = getEnv("PIXERVER_SIGNING_SECRET")
  var claims: JsonNode
  try:
    if secretFile.len > 0: secret = readFile(secretFile).strip()
    claims = parseJson(if input == "-": stdin.readAll() else: readFile(input))
  except IOError, OSError, JsonParsingError, ValueError:
    return bad(getCurrentExceptionMsg())
  if secret.len == 0: return bad("set PIXERVER_SIGNING_SECRET or use --secret-file")
  if claims.kind != JObject: return bad("the request must be a JSON object")
  if id.len == 0:
    id = newJobId()
    stderr.writeLine "upload id: ", id
  if not isUploadId(id):
    return bad("--id must be 1 to 128 characters of [A-Za-z0-9_.-], starting with a letter or digit")
  claims["jti"] = %id
  claims["exp"] = %(getTime().toUnix() + minutes * 60)
  if reference.len > 0: claims["reference"] = %reference
  if maxBytes > 0: claims["maxBytes"] = %maxBytes
  echo signUploadToken(secret, claims, keyId)
