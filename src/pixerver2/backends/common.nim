## Shared helpers for storage backends.

import std/[json, strutils]

type
  StorageError* = object of CatchableError

  StoredObject* = object
    location*: string ## where the object can be found; safe to show the tenant

const SegmentChars* = {'a'..'z', 'A'..'Z', '0'..'9', '_', '-', '.'}

proc safeSegments*(path, what: string): seq[string] =
  ## Splits a relative path, refusing empty-traversal and odd characters.
  for segment in path.split('/'):
    if segment.len == 0:
      continue
    if segment == "." or segment == ".." or not segment.allCharsInSet(SegmentChars) or
        segment.len > 128:
      raise newException(StorageError, what & " contains an invalid path segment: '" &
        segment & "'")
    result.add segment

proc uriEncode*(s: string; keepSlash = false): string =
  ## RFC 3986 percent-encoding (unreserved characters kept), as required by
  ## S3 SigV4 and Azure canonicalization.
  const Hex = "0123456789ABCDEF"
  for c in s:
    if c in {'A'..'Z', 'a'..'z', '0'..'9', '-', '_', '.', '~'} or (keepSlash and c == '/'):
      result.add c
    else:
      result.add '%'
      result.add Hex[ord(c) shr 4]
      result.add Hex[ord(c) and 15]

proc objectKey*(prefix, key: string): string =
  ## `prefix/key` with the prefix validated segment by segment.
  let parts = safeSegments(prefix, "prefix") & safeSegments(key, "object key")
  if parts.len == 0:
    raise newException(StorageError, "object key is empty")
  parts.join("/")

proc parseObject*(text, what: string; required = true): JsonNode =
  if text.strip().len == 0:
    if required:
      raise newException(StorageError, what & " is required")
    return newJObject()
  try:
    result = parseJson(text)
  except JsonParsingError, ValueError:
    raise newException(StorageError, what & " is not valid JSON")
  if result.kind != JObject:
    raise newException(StorageError, what & " must be a JSON object")

proc str*(node: JsonNode; key, what: string; default = ""; required = false): string =
  if node.hasKey(key):
    if node[key].kind != JString:
      raise newException(StorageError, what & "." & key & " must be a string")
    result = node[key].getStr()
  else:
    result = default
  if required and result.len == 0:
    raise newException(StorageError, what & "." & key & " is required")

proc oneOf*(value: string; allowed: openArray[string]; what: string) =
  ## Checks an optional setting against the provider's own values.
  if value.len > 0 and value notin allowed:
    raise newException(StorageError, what & " must be one of " & allowed.join(", "))

proc boolean*(node: JsonNode; key, what: string; default: bool): bool =
  if not node.hasKey(key):
    return default
  if node[key].kind != JBool:
    raise newException(StorageError, what & "." & key & " must be true or false")
  node[key].getBool()

proc baseUrl*(url, what: string): string =
  ## Normalizes an endpoint/base URL: http(s), no query, trailing slash removed.
  result = url.strip()
  if not (result.startsWith("https://") or result.startsWith("http://")):
    raise newException(StorageError, what & " must start with https:// or http://")
  if '?' in result or '#' in result:
    raise newException(StorageError, what & " must not contain a query or fragment")
  while result.endsWith("/"):
    result.setLen(result.len - 1)

proc toStr*(data: openArray[uint8]): string =
  result = newString(data.len)
  if data.len > 0:
    copyMem(addr result[0], unsafeAddr data[0], data.len)
