## HTTP server: accepts connections, parses requests and hands them to the
## router.
##
## The standard library's server reads the whole body before any handler
## runs, applies no size limit to chunked bodies and has no timeouts. This
## one parses the headers, lets the middlewares (authentication) run, and
## only reads the body right before the route handler, never past
## `maxBodySize`. It reuses the standard `Request` type and its responders.
##
## With `fastcgi` set it speaks FastCGI instead of HTTP on the same listener,
## for a web server in front. Requests end up in the same router either way.

import std/[asyncdispatch, asynchttpserver, asyncnet, monotimes, nativesockets,
            parseutils, strutils, times, uri]
import std/json except get
when defined(posix):
  from std/net import connectUnix, newSocket, close
  from std/posix import nil

import logging
import router
import types
import context
import fastcgi

export router, types, context

const
  MaxLine = 16 * 1024 ## an upload token travels in one header
  MaxHeaders = 100
  SliceBytes = 64 * 1024
  LingerMs = 2_000
  MaxParamBytes = 128 * 1024 ## the FastCGI form of a request head

type
  Connection = ref object
    sock: AsyncSocket
    deadline: MonoTime
    limited: bool ## `deadline` applies; false while a handler runs
    served: bool  ## answered a request before: now it may wait for the next
    closed: bool

  Server* = ref object
    router*:      Router
    port*:        Port
    host*:        string
    unixPath*:    string ## listen on this Unix socket instead of host and port
    unixMode*:    int    ## its permissions; 0o600 lets only this user connect
    inheritedFd*: int    ## a listening socket the starting program opened, or -1
    fastcgi*:     bool   ## speak FastCGI instead of HTTP
    allowedPeers*: seq[string] ## addresses that may connect over TCP; empty: all
    localSocket:  bool
    ## Largest request body, declared or chunked (0 = unlimited). Larger
    ## ones get 413. Use parseMultipartForm(maxMemory) for per-route limits.
    maxBodySize*: int
    ## The limit for a request whose route set none of its own (`ctx.bodyLimit`);
    ## 0: maxBodySize. A service whose few upload routes set theirs keeps every
    ## other route, also those without a credential, to this.
    defaultBodyLimit*: int
    bodyLimitNote*: string ## added to "too large" answers for that limit: where it is set
    maxConnections*: int
    headerTimeoutMs*: int ## time to receive a complete request head
    idleTimeoutMs*: int   ## time a kept connection may wait for its next request
    bodyTimeoutMs*: int   ## longest pause while a body arrives
    listener:     AsyncSocket
    connections:  seq[Connection]
    closed:       bool

  BadRequestError = object of CatchableError
  BodyTooLargeError = object of CatchableError
  DisconnectedError = object of CatchableError

proc newServer*(port: int = 8080, host: string = "0.0.0.0",
               maxBodySize: int = 0; unixPath = ""): Server =
  Server(router: newRouter(), port: Port(port), host: host, unixPath: unixPath,
         unixMode: 0o600, inheritedFd: -1,
         maxBodySize: maxBodySize, maxConnections: 1000,
         headerTimeoutMs: 15_000, bodyTimeoutMs: 30_000, idleTimeoutMs: 65_000)

proc use*(s: Server, mw: MiddlewareFn) =
  s.router.use(mw)

# ---------------------------------------------------------------------------
# Connections

proc expect(c: Connection; ms: int) =
  c.deadline = getMonoTime() + initDuration(milliseconds = ms)
  c.limited = true

proc drop(s: Server; c: Connection) =
  if not c.closed:
    c.closed = true
    c.sock.close()
  let at = s.connections.find(c)
  if at >= 0:
    s.connections.del(at)

proc enforceDeadlines(s: Server) {.async.} =
  while not s.closed:
    let now = getMonoTime()
    var late: seq[Connection]
    for c in s.connections:
      if c.limited and c.deadline < now:
        late.add c
    for c in late:
      s.drop(c)
    await sleepAsync(250)

proc linger(c: Connection) {.async.} =
  ## Ends a connection whose request body was not read. Closing right away
  ## would reset it, and the client could lose the response.
  when defined(posix):
    discard posix.shutdown(c.sock.getFd(), posix.SHUT_WR)
  c.expect(LingerMs)
  while (await c.sock.recv(SliceBytes)).len > 0:
    discard

# ---------------------------------------------------------------------------
# Reading

proc bad(msg: string) {.noreturn.} =
  raise newException(BadRequestError, msg)

proc checkTarget(target: string) =
  ## "//host/path" would be read as a host and the path "/path", while the web
  ## server in front matched its rules against "/host/path".
  if target.startsWith("//"):
    bad("malformed request target")

proc readLine(c: Connection): Future[string] {.async.} =
  ## One line without its terminator, which is CRLF or a lone LF. A carriage
  ## return anywhere else is refused: the standard library's recvLine ends the
  ## line there and drops the byte after it, so a web server in front that
  ## passes one on would see other headers than this server.
  var line = ""
  while true:
    let ch = await c.sock.recv(1) # from the socket's buffer
    if ch.len == 0:
      raise newException(DisconnectedError, "disconnected")
    if ch[0] == '\n':
      break
    if line.len > MaxLine:
      bad("header line is too long")
    line.add ch[0]
  if line.len > 0 and line[^1] == '\r':
    line.setLen(line.len - 1)
  if '\r' in line:
    bad("a carriage return inside a line")
  return line

proc parseMethod(name: string): HttpMethod =
  case name
  of "GET": HttpGet
  of "POST": HttpPost
  of "HEAD": HttpHead
  of "PUT": HttpPut
  of "DELETE": HttpDelete
  of "PATCH": HttpPatch
  of "OPTIONS": HttpOptions
  else: bad("unsupported method")

proc readHead(c: Connection; headMs: int): Future[Request] {.async.} =
  var line = await c.readLine()
  c.expect(headMs) # the request began: the rest of its head has this long
  if line.len == 0: # tolerate one empty line before a request (RFC 9112 2.2)
    line = await c.readLine()
  let parts = line.split(' ')
  if parts.len != 3:
    bad("malformed request line")
  var req = Request(client: c.sock, headers: newHttpHeaders(),
                    reqMethod: parseMethod(parts[0]))
  try:
    parseUri(parts[1], req.url)
  except ValueError:
    bad("malformed request target")
  checkTarget(parts[1])
  req.protocol =
    case parts[2]
    of "HTTP/1.1": (parts[2], 1, 1)
    of "HTTP/1.0": (parts[2], 1, 0)
    else: bad("unsupported protocol version")
  var count = 0
  while true:
    line = await c.readLine()
    if line.len == 0:
      break
    inc count
    if count > MaxHeaders:
      bad("too many headers")
    let colon = line.find(':')
    if colon <= 0 or line[0] in {' ', '\t'} or line[colon - 1] in {' ', '\t'}:
      bad("malformed header")
    let key = line[0 ..< colon]
    # Only spaces and tabs surround a value. Other blanks stay, so that a framing
    # header a web server in front did not recognise is not recognised here either.
    let value = line[colon + 1 .. ^1].strip(chars = {' ', '\t'})
    # Two answers to "how long is the body" is a request smuggling vector.
    if key.toLowerAscii() in ["content-length", "transfer-encoding"] and
        req.headers.hasKey(key):
      bad("duplicate " & key)
    req.headers[key] = value
  return req

type BodyFraming = object
  chunked: bool
  length: int

proc bodyFraming(req: Request): BodyFraming =
  let length = seq[string](req.headers.getOrDefault("Content-Length"))
  if req.headers.hasKey("Transfer-Encoding"):
    let coding = seq[string](req.headers["Transfer-Encoding"])
    if length.len > 0 and req.headers.hasKey("Content-Length"):
      bad("both Content-Length and Transfer-Encoding")
    if coding.len != 1 or coding[0].toLowerAscii() != "chunked":
      bad("unsupported Transfer-Encoding")
    result.chunked = true
  elif req.headers.hasKey("Content-Length"):
    if length.len != 1:
      bad("invalid Content-Length")
    let text = length[0]
    if text.len notin 1 .. 18 or not text.allCharsInSet(Digits):
      bad("invalid Content-Length")
    result.length = parseInt(text)

proc framingOf(req: Request; framing: var BodyFraming): string =
  ## What is wrong with how the body is announced, or "".
  try: framing = bodyFraming(req)
  except BadRequestError as e: result = e.msg

# Nim 2.2 never frees an exception that a try/except catches when that
# statement contains an `await`, in the body or in a handler. So the async
# procs here wait with `yield` and look at the future where a failure is
# expected, and catch only in code that does not wait.
# tests/test_asyncleak.nim checks both.

const
  MinBodyBytesPerMs = 8 ## a body slower than 8 KB a second overall is given up
  ReserveBytes = 4 * 1024 * 1024 ## most that is set aside before the bytes are there

proc bodyDeadline(s: Server; bytes: int): MonoTime =
  ## When a body of up to `bytes` has to be complete. The pause between two
  ## reads has its own limit; this one stops a body that arrives a byte at a time.
  getMonoTime() + initDuration(milliseconds = s.bodyTimeoutMs + min(bytes, high(int32).int) div MinBodyBytesPerMs)

proc expectBody(s: Server; c: Connection; deadline: MonoTime) =
  let left = (deadline - getMonoTime()).inMilliseconds.int
  c.expect(max(1, min(s.bodyTimeoutMs, left)))

proc fill(s: Server; c: Connection; body: ref string; count: int; deadline: MonoTime) {.async.} =
  ## Appends exactly `count` bytes, growing only as data arrives.
  var left = count
  while left > 0:
    let want = min(left, SliceBytes)
    let at = body[].len
    body[].setLen(at + want)
    s.expectBody(c, deadline)
    let got = await c.sock.recvInto(addr body[][at], want)
    if got <= 0:
      raise newException(DisconnectedError, "disconnected")
    body[].setLen(at + got)
    left -= got

proc bodyLimit(s: Server; ctx: Context): int =
  ## The server's limit, or a smaller one that a middleware set for this request.
  result = if s.maxBodySize > 0: s.maxBodySize else: high(int)
  if ctx.bodyLimit > 0:
    result = min(result, ctx.bodyLimit)
  elif s.defaultBodyLimit > 0:
    result = min(result, s.defaultBodyLimit)

proc readBody(s: Server; c: Connection; framing: BodyFraming;
              limit: int): Future[ref string] {.async.} =
  let body = new(string)
  template tooLarge() =
    raise newException(BodyTooLargeError, "request body exceeds " & $limit & " bytes" &
      (if limit >= s.maxBodySize: s.bodyLimitNote else: ""))
  if not framing.chunked:
    if framing.length > limit:
      tooLarge()
    body[] = newStringOfCap(min(framing.length, ReserveBytes))
    await s.fill(c, body, framing.length, s.bodyDeadline(framing.length))
    return body
  let deadline = s.bodyDeadline(limit)
  while true:
    s.expectBody(c, deadline)
    let line = await c.readLine()
    let digits = line.split(';', maxsplit = 1)[0].strip(chars = {' ', '\t'})
    var size = 0
    if digits.len notin 1 .. 15 or not digits.allCharsInSet(HexDigits) or
        parseHex(digits, size) != digits.len:
      bad("malformed chunk size")
    if size == 0:
      break
    if size > limit - body[].len:
      tooLarge()
    await s.fill(c, body, size, deadline)
    if (await c.readLine()).len != 0:
      bad("malformed chunk")
  for _ in 0 .. MaxHeaders: # trailers are ignored
    if (await c.readLine()).len == 0:
      return body
  bad("too many trailers")

# ---------------------------------------------------------------------------
# Serving

proc refuse(req: Request; code: HttpCode; msg: string) {.async.} =
  await req.respond(code, $(%*{"error": msg}), newHttpHeaders({
    "Content-Type": "application/json", "Connection": "close"}))

proc wantsKeepAlive(req: Request): bool =
  let connection = req.headers.getOrDefault("Connection").toLowerAscii()
  if req.protocol.minor == 1: connection != "close"
  else: connection == "keep-alive"

proc serveOne(s: Server; c: Connection): Future[bool] {.async.} =
  ## Handles one request; true when the connection can take another.
  var req = Request(client: c.sock)
  var problem = ""
  var framing: BodyFraming
  # A web server in front keeps connections for its next request, usually for
  # a minute, and reports an error when one was closed just as it sends.
  c.expect(if c.served: s.idleTimeoutMs else: s.headerTimeoutMs)
  let head = c.readHead(s.headerTimeoutMs)
  yield head
  c.served = true
  if head.failed:
    if not (head.error of BadRequestError):
      raise head.error # disconnected, reset or timed out
    problem = head.error.msg
  else:
    req = head.read()
    problem = framingOf(req, framing)
  if problem.len > 0:
    await req.refuse(Http400, problem)
    await c.linger()
    return false

  var unread = framing.chunked or framing.length > 0
  var broken = false
  var reader: BodyReader = nil
  if unread:
    reader = proc(ctx: Context): Future[bool] {.async, gcsafe.} =
      var code = Http400
      var msg = ""
      var failure: ref Exception = nil
      let limit = s.bodyLimit(ctx)
      if framing.length <= limit:
        if "100-continue" in ctx.header("expect").toLowerAscii():
          let sent = c.sock.send("HTTP/1.1 100 Continue\r\n\r\n")
          yield sent
          failure = sent.error
      if failure == nil:
        let got = s.readBody(c, framing, limit)
        yield got
        if got.failed:
          failure = got.error
        else:
          let body = got.read()
          ctx.req.body = move body[]
          unread = false
      if failure != nil:
        if failure of BadRequestError:
          msg = failure.msg
        elif failure of BodyTooLargeError:
          code = Http413
          msg = failure.msg
        elif failure of DisconnectedError or failure of OSError: # gone, reset or timed out
          broken = true
          ctx.responded = true
          return false
        else:
          raise failure
      c.limited = false
      if msg.len > 0:
        ctx.responded = true
        await ctx.req.refuse(code, msg)
        return false
      return true

  c.limited = false
  await s.router.dispatch(req, reader)
  if broken:
    return false
  if unread:
    await c.linger()
    return false
  return req.wantsKeepAlive()

# ---------------------------------------------------------------------------
# FastCGI

type FcgiRecord = tuple[kind, id: int; content: string]

proc readExact(c: Connection; count: int): Future[string] {.async.} =
  let data = new(string)
  data[] = newString(count)
  var at = 0
  while at < count:
    let got = await c.sock.recvInto(addr data[][at], count - at)
    if got <= 0:
      raise newException(DisconnectedError, "disconnected")
    at += got
  return move data[]

proc readRecord(c: Connection): Future[FcgiRecord] {.async.} =
  let raw = await c.readExact(HeaderLen)
  var head: RecordHead
  try:
    head = parseHead(raw)
  except FastcgiError as e:
    bad(e.msg)
  let content = await c.readExact(head.length)
  if head.padding > 0:
    discard await c.readExact(head.padding)
  return (head.kind, head.id, content)

proc endRequest(c: Connection; id, protocolStatus: int) {.async.} =
  await c.sock.send(record(fcgiEndRequest, id, endBody(0, protocolStatus)))

proc serveFastcgiOne(s: Server; c: Connection): Future[bool] {.async.} =
  ## Handles one FastCGI request; true when the web server keeps the connection.
  ## A peer that does not speak FastCGI is disconnected: there is no way to tell
  ## it why.
  c.expect(s.headerTimeoutMs)
  var id = 0
  var keep = false
  while true:
    let rec = await c.readRecord()
    if rec.id == 0: # about the program, not a request
      if rec.kind == fcgiGetValues:
        await c.sock.send(record(fcgiGetValuesResult, 0, encodePairs({
          "FCGI_MAX_CONNS": $s.maxConnections, "FCGI_MAX_REQS": $s.maxConnections,
          "FCGI_MPXS_CONNS": "0"})))
      else:
        await c.sock.send(record(fcgiUnknownType, 0, chr(rec.kind) & repeat('\0', 7)))
    elif rec.kind == fcgiBeginRequest:
      if rec.content.len < 8:
        bad("malformed FastCGI request")
      if ((ord(rec.content[0]) shl 8) or ord(rec.content[1])) != roleResponder:
        await c.endRequest(rec.id, statusUnknownRole)
      else:
        id = rec.id
        keep = (ord(rec.content[2]) and flagKeepConnection) != 0
        break
    # else: the rest of a request that was answered early

  var raw = ""
  var problem = ""
  while true:
    let rec = await c.readRecord()
    if rec.id != id:
      if rec.kind == fcgiBeginRequest: # one request at a time
        await c.endRequest(rec.id, statusCannotMultiplex)
      continue
    if rec.kind == fcgiAbortRequest:
      await c.endRequest(id, statusComplete)
      return keep
    if rec.kind != fcgiParams:
      bad("unexpected FastCGI record")
    if rec.content.len == 0:
      break
    if raw.len + rec.content.len > MaxParamBytes:
      problem = "the request head is too large"
    else:
      raw.add rec.content

  var req = Request(client: c.sock, headers: newHttpHeaders(), protocol: ("HTTP/1.1", 1, 1))
  var framing: BodyFraming
  if problem.len == 0:
    try:
      let head = requestHead(decodePairs(raw))
      if head.headers.len > MaxHeaders:
        bad("too many headers")
      for (name, value) in head.headers:
        if value.len > MaxLine:
          bad("header line is too long")
        req.headers[name] = value
      req.reqMethod = parseMethod(head.meth)
      parseUri(head.target, req.url)
      checkTarget(head.target)
      framing = bodyFraming(req)
    except BadRequestError, FastcgiError, ValueError:
      problem = getCurrentExceptionMsg()

  var answered = false
  let respond: Responder = proc(status: HttpCode; body: string;
                                headers: HttpHeaders) {.async, gcsafe.} =
    if answered:
      return
    answered = true
    var text = "Status: " & $status & "\r\n"
    if headers != nil:
      for name, value in headers.pairs:
        # These are between the web server and its client.
        if name.toLowerAscii() notin ["connection", "keep-alive", "transfer-encoding",
                                      "content-length"]:
          text.add name & ": " & value & "\r\n"
    text.add "Content-Length: " & $body.len & "\r\n\r\n" & body
    await c.sock.send(stream(fcgiStdout, id, text) & record(fcgiStdout, id, "") &
                      record(fcgiEndRequest, id, endBody(0, statusComplete)))
  let jsonHeader = newHttpHeaders({"Content-Type": "application/json"})

  var bodyEnded = false
  var broken = false
  # The web server always ends the body, also an empty one, so there is always
  # something left to read here.
  let reader: BodyReader = proc(ctx: Context): Future[bool] {.async, gcsafe.} =
    let limit = s.bodyLimit(ctx)
    var tooLarge = framing.length > limit
    if not tooLarge:
      let body = new(string)
      body[] = newStringOfCap(min(framing.length, ReserveBytes))
      let deadline = s.bodyDeadline(if framing.length > 0: framing.length else: limit)
      while true:
        s.expectBody(c, deadline)
        let next = c.readRecord()
        yield next
        if next.failed: # gone, timed out or not FastCGI any more
          broken = true
          break
        let rec = next.read()
        if rec.id != id:
          continue
        if rec.kind == fcgiAbortRequest:
          broken = true
          break
        if rec.kind != fcgiStdin:
          continue
        if rec.content.len == 0:
          bodyEnded = true
          break
        if rec.content.len > limit - body[].len:
          tooLarge = true
          break
        body[].add rec.content
      if broken:
        ctx.responded = true
        return false
      if not tooLarge:
        ctx.req.body = move body[]
    c.limited = false
    if tooLarge:
      ctx.responded = true
      await respond(Http413, $(%*{"error": "request body exceeds " & $limit & " bytes" &
                                   (if limit >= s.maxBodySize: s.bodyLimitNote else: "")}),
                    jsonHeader)
      return false
    return true

  c.limited = false
  if problem.len > 0:
    await respond(Http400, $(%*{"error": problem}), jsonHeader)
  else:
    await s.router.dispatch(req, reader, respond)
  if broken:
    return false
  if not answered:
    await c.endRequest(id, statusComplete)
  if not bodyEnded:
    # Answered without reading the upload: take what is already on its way.
    c.expect(LingerMs)
    while true:
      let rec = await c.readRecord()
      if rec.id == id and rec.kind == fcgiStdin and rec.content.len == 0:
        break
  return keep

proc serveConnection(s: Server; c: Connection) {.async.} =
  while not c.closed and not s.closed:
    let one = if s.fastcgi: s.serveFastcgiOne(c) else: s.serveOne(c)
    yield one
    if one.failed or not one.read(): # failed: disconnected, timed out or reset
      break
  s.drop(c)

when defined(posix):
  proc listenUnix(s: Server) =
    ## With mode 0600 only the user running the server can connect; a web
    ## server of another user needs 0660 and a shared group.
    var info: posix.Stat
    if posix.lstat(s.unixPath.cstring, info) == 0:
      # Left behind by a server that was killed, unless something answers.
      if not posix.S_ISSOCK(info.st_mode):
        raise newException(OSError, s.unixPath & " exists and is not a socket")
      let probe = newSocket(AF_UNIX, SOCK_STREAM, IPPROTO_NONE)
      var answered = true
      try:
        probe.connectUnix(s.unixPath)
      except OSError:
        answered = false
      finally:
        probe.close()
      if answered:
        raise newException(OSError, "another server is listening on " & s.unixPath)
      discard posix.unlink(s.unixPath.cstring)
    s.listener = newAsyncSocket(AF_UNIX, SOCK_STREAM, IPPROTO_NONE)
    let previous = posix.umask(posix.Mode(0o777 and not s.unixMode))
    try:
      s.listener.bindUnix(s.unixPath)
    finally:
      discard posix.umask(previous)

when defined(posix):
  proc listeningSocket*(fd: int): bool =
    ## Whether this descriptor is a socket that waits for connections, as a
    ## FastCGI process manager passes one on descriptor 0.
    var info: posix.Stat
    if posix.fstat(fd.cint, info) != 0 or not posix.S_ISSOCK(info.st_mode):
      return false
    var address: posix.Sockaddr_storage
    var size = posix.SockLen(sizeof(address))
    posix.getpeername(posix.SocketHandle(fd), cast[ptr posix.SockAddr](addr address), addr size) != 0 and
      posix.errno == posix.ENOTCONN

  proc adopt(s: Server) =
    var address: posix.Sockaddr_storage
    var size = posix.SockLen(sizeof(address))
    if posix.getsockname(posix.SocketHandle(s.inheritedFd), cast[ptr posix.SockAddr](addr address),
                         addr size) != 0:
      raise newException(OSError, "descriptor " & $s.inheritedFd & " is not a socket")
    let family = address.ss_family.cint
    s.localSocket = family == posix.AF_UNIX
    let fd = AsyncFD(s.inheritedFd)
    register(fd)
    s.listener = newAsyncSocket(fd,
      (if s.localSocket: Domain.AF_UNIX elif family == posix.AF_INET6: Domain.AF_INET6
       else: Domain.AF_INET),
      SOCK_STREAM, (if s.localSocket: IPPROTO_NONE else: IPPROTO_TCP))
else:
  proc listeningSocket*(fd: int): bool = false

proc start*(s: Server) {.async.} =
  if s.inheritedFd >= 0:
    when defined(posix):
      s.adopt()
    else:
      raise newException(OSError, "inherited sockets are not available here")
  elif s.unixPath.len > 0:
    when defined(posix):
      s.listenUnix()
      s.localSocket = true
      s.listener.listen()
    else:
      raise newException(OSError, "Unix sockets are not available here")
  else:
    s.listener = newAsyncSocket()
    s.listener.setSockOpt(OptReuseAddr, true)
    try:
      s.listener.bindAddr(s.port, s.host)
      s.listener.listen()
    except OSError as e:
      s.listener.close()
      raise newException(OSError, "could not listen on " & s.host & ":" & $s.port.int & ": " &
        e.msg.splitLines()[0] & ". Another program may have the port; stop it or set PIXERVER_PORT")
  let where =
    if s.inheritedFd >= 0: "the socket on descriptor " & $s.inheritedFd
    elif s.unixPath.len > 0: "unix:" & s.unixPath
    else: (if s.fastcgi: "fastcgi://" else: "http://") & s.host & ":" & $s.port.int
  logInfo("listening on ", where,
    (if s.fastcgi and not where.startsWith("fastcgi"): " (FastCGI)" else: ""))
  asyncCheck s.enforceDeadlines()
  while not s.closed:
    if s.connections.len >= s.maxConnections:
      await sleepAsync(10)
      continue
    let accepted = s.listener.accept()
    yield accepted
    if accepted.failed:
      if not (accepted.error of OSError):
        raise accepted.error
      if s.closed:
        break
      # Out of file descriptors, or the client left already: keep serving.
      logError("accept failed: ", accepted.error.msg)
      await sleepAsync(100)
      continue
    let sock = accepted.read()
    if s.allowedPeers.len > 0 and not s.localSocket:
      var peer = ""
      try: peer = sock.getPeerAddr()[0]
      except CatchableError: discard
      if peer notin s.allowedPeers:
        sock.close()
        continue
    let c = Connection(sock: sock)
    s.connections.add c
    asyncCheck s.serveConnection(c)

proc close*(s: Server) =
  ## Stops listening. Safe to call before `start`.
  if s.closed:
    return
  s.closed = true
  if s.listener != nil:
    s.listener.close()
    when defined(posix):
      if s.unixPath.len > 0 and s.inheritedFd < 0:
        discard posix.unlink(s.unixPath.cstring)
