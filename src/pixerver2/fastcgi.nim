## FastCGI: the records a web server such as nginx sends to a program that keeps
## running, instead of HTTP. This is the wire format only, with a small client
## for the health check and the tests; `server.nim` serves with it.
##
## Only the responder role is supported, with one request at a time on a
## connection, which is what nginx, Apache, Caddy and lighttpd use.

import std/[net, strutils]

const
  HeaderLen* = 8
  MaxContent* = 65528 ## a multiple of 8, so that no padding is needed

  fcgiBeginRequest* = 1
  fcgiAbortRequest* = 2
  fcgiEndRequest* = 3
  fcgiParams* = 4
  fcgiStdin* = 5
  fcgiStdout* = 6
  fcgiStderr* = 7
  fcgiGetValues* = 9
  fcgiGetValuesResult* = 10
  fcgiUnknownType* = 11

  roleResponder* = 1
  flagKeepConnection* = 1

  statusComplete* = 0
  statusCannotMultiplex* = 1
  statusUnknownRole* = 3

type
  RecordHead* = tuple[kind, id, length, padding: int]
  FastcgiError* = object of CatchableError
  RequestHead* = object
    meth*, target*: string
    headers*: seq[(string, string)]
  FastcgiReply* = object
    code*: int
    headers*: seq[(string, string)] ## names in lower case
    body*: string
    endStatus*: int ## the protocol status of END_REQUEST

proc pair16(n: int): string = chr((n shr 8) and 0xff) & chr(n and 0xff)

proc record*(kind, id: int; content: string; padding = 0): string =
  doAssert content.len <= 65535 and padding in 0 .. 255
  "\x01" & chr(kind) & pair16(id) & pair16(content.len) & chr(padding) & "\x00" &
    content & repeat('\0', padding)

proc stream*(kind, id: int; content: string): string =
  ## `content` as records, without the empty one that ends a stream.
  var at = 0
  while at < content.len:
    let size = min(MaxContent, content.len - at)
    result.add record(kind, id, content[at ..< at + size])
    at += size

proc parseHead*(head: string): RecordHead =
  if head.len != HeaderLen or head[0] != '\x01':
    raise newException(FastcgiError, "not a FastCGI record")
  (ord(head[1]), (ord(head[2]) shl 8) or ord(head[3]),
   (ord(head[4]) shl 8) or ord(head[5]), ord(head[6]))

proc beginBody*(role: int; keepConnection: bool): string =
  pair16(role) & chr(if keepConnection: flagKeepConnection else: 0) & repeat('\0', 5)

proc endBody*(appStatus, protocolStatus: int): string =
  pair16(appStatus shr 16) & pair16(appStatus) & chr(protocolStatus) & repeat('\0', 3)

proc lengthField(n: int): string =
  if n < 128: $chr(n)
  else: chr(((n shr 24) and 0x7f) or 0x80) & chr((n shr 16) and 0xff) & pair16(n)

proc encodePairs*(pairs: openArray[(string, string)]): string =
  for (name, value) in pairs:
    result.add lengthField(name.len) & lengthField(value.len) & name & value

proc decodePairs*(data: string): seq[(string, string)] =
  ## Raises `FastcgiError` when a length points past the end.
  var at = 0
  proc length(): int =
    if at >= data.len:
      raise newException(FastcgiError, "truncated FastCGI parameters")
    if ord(data[at]) < 128:
      result = ord(data[at])
      at += 1
    else:
      if at + 4 > data.len:
        raise newException(FastcgiError, "truncated FastCGI parameters")
      result = ((ord(data[at]) and 0x7f) shl 24) or (ord(data[at + 1]) shl 16) or
               (ord(data[at + 2]) shl 8) or ord(data[at + 3])
      at += 4
  while at < data.len:
    let nameLen = length()
    let valueLen = length()
    if nameLen > data.len - at or valueLen > data.len - at - nameLen:
      raise newException(FastcgiError, "truncated FastCGI parameters")
    result.add (data[at ..< at + nameLen], data[at + nameLen ..< at + nameLen + valueLen])
    at += nameLen + valueLen

proc encodedPath(path: string): string =
  ## PATH_INFO arrives decoded. What would end or change the path when it is
  ## read as a request target is encoded again, so that a name with "?" or
  ## "%41" in it is the same name as over HTTP.
  const Hex = "0123456789ABCDEF"
  for ch in path:
    if ch in {'%', '?', '#'} or ch <= ' ' or ch >= '\x7f':
      result.add '%'
      result.add Hex[ord(ch) shr 4]
      result.add Hex[ord(ch) and 15]
    else:
      result.add ch

proc requestHead*(params: openArray[(string, string)]): RequestHead =
  ## The request that CGI parameters describe. The path is PATH_INFO when the
  ## web server sets it, which is how a prefix is cut off, and else REQUEST_URI.
  ## Nothing else is believed: REMOTE_USER and the like are ignored.
  var pathInfo, requestUri, scriptName, query: string
  for (name, value) in params:
    case name
    of "REQUEST_METHOD": result.meth = value
    of "PATH_INFO": pathInfo = value
    of "REQUEST_URI": requestUri = value
    of "SCRIPT_NAME": scriptName = value
    of "QUERY_STRING": query = value
    of "CONTENT_TYPE":
      if value.len > 0: result.headers.add ("content-type", value)
    of "CONTENT_LENGTH":
      if value.len > 0: result.headers.add ("content-length", value)
    of "HTTP_CONTENT_TYPE", "HTTP_CONTENT_LENGTH", "HTTP_TRANSFER_ENCODING",
       "HTTP_CONNECTION", "HTTP_EXPECT", "HTTP_KEEP_ALIVE":
      discard # said by the two above, or between the client and the web server
    elif name.startsWith("HTTP_") and name.len > 5:
      result.headers.add (name[5 .. ^1].toLowerAscii().replace('_', '-'), value)
  result.target =
    if pathInfo.len > 0: encodedPath(pathInfo) & (if query.len > 0: "?" & query else: "")
    elif requestUri.len > 0: requestUri
    else: scriptName & (if query.len > 0: "?" & query else: "")

proc requestParams*(meth, target: string; headers: openArray[(string, string)];
                    bodyLen: int): seq[(string, string)] =
  ## What nginx sends with its usual `fastcgi_params`.
  let parts = target.split('?', maxsplit = 1)
  result = @[("REQUEST_METHOD", meth), ("REQUEST_URI", target), ("SCRIPT_NAME", parts[0]),
             ("QUERY_STRING", if parts.len > 1: parts[1] else: ""),
             ("SERVER_PROTOCOL", "HTTP/1.1"), ("GATEWAY_INTERFACE", "CGI/1.1")]
  if bodyLen > 0:
    result.add ("CONTENT_LENGTH", $bodyLen)
  for (name, value) in headers:
    if name.toLowerAscii() == "content-type": result.add ("CONTENT_TYPE", value)
    else: result.add ("HTTP_" & name.toUpperAscii().replace('-', '_'), value)

proc requestRecords*(id: int; meth, target: string;
                     headers: openArray[(string, string)] = [];
                     body = ""; keepConnection = false): string =
  let params = encodePairs(requestParams(meth, target, headers, body.len))
  record(fcgiBeginRequest, id, beginBody(roleResponder, keepConnection)) &
    stream(fcgiParams, id, params) & record(fcgiParams, id, "") &
    stream(fcgiStdin, id, body) & record(fcgiStdin, id, "")

proc parseReply*(output: string): FastcgiReply =
  ## What a responder writes: headers, of which `Status` is the answer's code,
  ## an empty line and the body.
  result.code = 200
  let split = output.find("\r\n\r\n")
  if split < 0:
    raise newException(FastcgiError, "the reply has no end of headers")
  for line in output[0 ..< split].split("\r\n"):
    let colon = line.find(':')
    if colon <= 0:
      raise newException(FastcgiError, "malformed reply header")
    let name = line[0 ..< colon].toLowerAscii()
    let value = line[colon + 1 .. ^1].strip()
    if name == "status":
      try: result.code = parseInt(value.split(' ')[0])
      except ValueError: raise newException(FastcgiError, "malformed Status")
    else:
      result.headers.add (name, value)
  result.body = output[split + 4 .. ^1]

proc readRecord*(sock: Socket; timeoutMs = 5000): tuple[kind, id: int; content: string] =
  proc exactly(count: int): string =
    if count > 0:
      result = sock.recv(count, timeoutMs)
      if result.len != count:
        raise newException(FastcgiError, "the connection was closed")
  let head = parseHead(exactly(HeaderLen))
  result = (head.kind, head.id, exactly(head.length))
  discard exactly(head.padding)

proc readReply*(sock: Socket; id: int; timeoutMs = 5000): FastcgiReply =
  ## Reads until the request with this id has ended.
  var output = ""
  while true:
    let rec = sock.readRecord(timeoutMs)
    if rec.id != id:
      continue
    if rec.kind == fcgiStdout:
      output.add rec.content
    elif rec.kind == fcgiEndRequest:
      if rec.content.len < 5:
        raise newException(FastcgiError, "malformed end of request")
      if output.len > 0:
        result = parseReply(output)
      result.endStatus = ord(rec.content[4])
      return

proc fastcgiCall*(sock: Socket; meth, target: string;
                  headers: openArray[(string, string)] = []; body = "";
                  keepConnection = false; id = 1; timeoutMs = 5000): FastcgiReply =
  ## One request as a web server would send it.
  sock.send(requestRecords(id, meth, target, headers, body, keepConnection))
  sock.readReply(id, timeoutMs)
