## Multipart/form-data parser.
## Handles both regular fields and file uploads.

import strutils, tables
import types

proc parameters(header: string): seq[(string, string)] =
  ## The `; name=value` parts of a header value, names in lower case. A `;`
  ## inside quotes belongs to the value, as in `filename="a;b.png"`.
  var parts: seq[string] = @[""]
  var quoted = false
  for ch in header:
    if ch == '"': quoted = not quoted
    if ch == ';' and not quoted: parts.add ""
    else: parts[^1].add ch
  for part in parts:
    let eq = part.find('=')
    if eq <= 0:
      continue
    var value = part[eq + 1 .. ^1].strip()
    if value.len >= 2 and value[0] == '"' and value[^1] == '"':
      value = value[1 ..< value.high]
    result.add (part[0 ..< eq].strip().toLowerAscii(), value)

proc first(params: seq[(string, string)]; name: string): string =
  ## The first one counts: a second `name=` cannot rename the part.
  for (key, value) in params:
    if key == name: return value

proc getBoundary*(contentType: string): string =
  parameters(contentType).first("boundary")

proc parseContentDisposition(header: string): tuple[name, filename: string] =
  let params = parameters(header)
  (params.first("name"), params.first("filename"))

proc parseMultipart*(body, contentType: string): (Table[string, seq[string]], Table[string, seq[UploadedFile]]) =
  ## Parses a multipart/form-data body. Each part's content is copied out of
  ## `body` exactly once (uploads can be large).
  var fields = initTable[string, seq[string]]()
  var files  = initTable[string, seq[UploadedFile]]()

  let boundary = getBoundary(contentType)
  if boundary.len == 0:
    return (fields, files)

  let delimiter = "--" & boundary
  var pos = body.find(delimiter)
  while pos >= 0:
    var start = pos + delimiter.len
    if body.continuesWith("--", start): # closing delimiter
      break
    if body.continuesWith("\r\n", start):
      start += 2
    elif body.continuesWith("\n", start):
      start += 1
    let next = body.find(delimiter, start)
    if next < 0:
      break
    # The line break before a delimiter belongs to the delimiter.
    var stop = next
    if stop - 2 >= start and body[stop - 2] == '\r' and body[stop - 1] == '\n':
      stop -= 2
    elif stop - 1 >= start and body[stop - 1] == '\n':
      stop -= 1

    var sepLen = 4
    var sepIdx = body.find("\r\n\r\n", start, stop - 1)
    if sepIdx < 0:
      sepLen = 2
      sepIdx = body.find("\n\n", start, stop - 1)
    if sepIdx < 0:
      pos = next
      continue

    let headerStr = body[start ..< sepIdx]
    let bodyStart = sepIdx + sepLen
    var partBody = newString(max(0, stop - bodyStart))
    if partBody.len > 0: # much faster than a slice, which copies byte by byte
      copyMem(addr partBody[0], unsafeAddr body[bodyStart], partBody.len)

    var partCT       = "application/octet-stream"
    var partName     = ""
    var partFilename = ""
    for line in headerStr.splitLines():
      if line.len == 0: continue
      let lower = line.toLowerAscii()
      if lower.startsWith("content-disposition:"):
        let (n, f) = parseContentDisposition(line[20 .. ^1].strip())
        partName     = n
        partFilename = f
      elif lower.startsWith("content-type:"):
        partCT = line[13 .. ^1].strip()

    if partName.len > 0:
      if partFilename.len > 0:
        files.mgetOrPut(partName, @[]).add UploadedFile(
          fieldName:   partName,
          filename:    partFilename,
          contentType: partCT,
          size:        partBody.len,
          data:        partBody)
      else:
        fields.mgetOrPut(partName, @[]).add partBody
    pos = next

  return (fields, files)
