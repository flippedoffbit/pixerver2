## HTTP server: accepts connections, parses requests and hands them to the
## router.
##
## The standard library's server reads the whole body before any handler
## runs, applies no size limit to chunked bodies and has no timeouts. This
## one parses the headers, lets the middlewares (authentication) run, and
## only reads the body right before the route handler, never past
## `maxBodySize`. It reuses the standard `Request` type and its responders.

import std/[asyncdispatch, asynchttpserver, asyncnet, monotimes, nativesockets,
            parseutils, strutils, times, uri]
import std/json except get
when defined(posix):
  from std/net import connectUnix, newSocket, close
  from std/posix import nil

import router
import types
import context

export router, types, context

const
  MaxLine = 16 * 1024 ## an upload token travels in one header
  MaxHeaders = 100
  SliceBytes = 64 * 1024
  LingerMs = 2_000

type
  Connection = ref object
    sock: AsyncSocket
    deadline: MonoTime
    limited: bool ## `deadline` applies; false while a handler runs
    closed: bool

  Server* = ref object
    router*:      Router
    port*:        Port
    host*:        string
    unixPath*:    string ## listen on this Unix socket instead of host and port
    ## Largest request body, declared or chunked (0 = unlimited). Larger
    ## ones get 413. Use parseMultipartForm(maxMemory) for per-route limits.
    maxBodySize*: int
    maxConnections*: int
    headerTimeoutMs*: int ## time to receive a complete request head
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
         maxBodySize: maxBodySize, maxConnections: 1000,
         headerTimeoutMs: 15_000, bodyTimeoutMs: 30_000)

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

proc readLine(c: Connection): Future[string] {.async.} =
  ## One line without its terminator.
  let line = await c.sock.recvLine(maxLength = MaxLine)
  if line.len == 0:
    raise newException(DisconnectedError, "disconnected")
  if line.len > MaxLine:
    bad("header line is too long")
  return if line == "\r\n": "" else: line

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

proc readHead(c: Connection): Future[Request] {.async.} =
  var line = await c.readLine()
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
    let value = line[colon + 1 .. ^1].strip()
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
    if coding.len != 1 or coding[0].strip().toLowerAscii() != "chunked":
      bad("unsupported Transfer-Encoding")
    result.chunked = true
  elif req.headers.hasKey("Content-Length"):
    if length.len != 1:
      bad("invalid Content-Length")
    let text = length[0].strip()
    if text.len notin 1 .. 18 or not text.allCharsInSet(Digits):
      bad("invalid Content-Length")
    result.length = parseInt(text)

proc fill(s: Server; c: Connection; body: ref string; count: int) {.async.} =
  ## Appends exactly `count` bytes, growing only as data arrives.
  var left = count
  while left > 0:
    let want = min(left, SliceBytes)
    let at = body[].len
    body[].setLen(at + want)
    c.expect(s.bodyTimeoutMs)
    let got = await c.sock.recvInto(addr body[][at], want)
    if got <= 0:
      raise newException(DisconnectedError, "disconnected")
    body[].setLen(at + got)
    left -= got

proc readBody(s: Server; c: Connection; framing: BodyFraming): Future[ref string] {.async.} =
  let limit = if s.maxBodySize > 0: s.maxBodySize else: high(int)
  let body = new(string)
  template tooLarge() =
    raise newException(BodyTooLargeError, "request body exceeds " & $limit & " bytes")
  if not framing.chunked:
    if framing.length > limit:
      tooLarge()
    body[] = newStringOfCap(framing.length)
    await s.fill(c, body, framing.length)
    return body
  while true:
    c.expect(s.bodyTimeoutMs)
    let line = await c.readLine()
    let digits = line.split(';', maxsplit = 1)[0].strip()
    var size = 0
    if digits.len notin 1 .. 15 or parseHex(digits, size) != digits.len:
      bad("malformed chunk size")
    if size == 0:
      break
    if size > limit - body[].len:
      tooLarge()
    await s.fill(c, body, size)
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
  c.expect(s.headerTimeoutMs)
  try:
    req = await c.readHead()
    framing = bodyFraming(req)
  except BadRequestError as e:
    problem = e.msg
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
      try:
        if framing.length <= s.maxBodySize or s.maxBodySize <= 0:
          if "100-continue" in ctx.header("expect").toLowerAscii():
            await c.sock.send("HTTP/1.1 100 Continue\r\n\r\n")
        let body = await s.readBody(c, framing)
        ctx.req.body = move body[]
        unread = false
      except BadRequestError as e:
        msg = e.msg
      except BodyTooLargeError as e:
        code = Http413
        msg = e.msg
      except DisconnectedError, OSError: # gone, reset or timed out
        broken = true
        ctx.responded = true
        return false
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

proc serveConnection(s: Server; c: Connection) {.async.} =
  try:
    while not c.closed and not s.closed:
      if not await s.serveOne(c):
        break
  except CatchableError:
    discard # disconnected, timed out or reset
  s.drop(c)

when defined(posix):
  proc listenUnix(s: Server) =
    ## Only the user running the server can connect: the file has mode 0600.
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
    let previous = posix.umask(0o177)
    try:
      s.listener.bindUnix(s.unixPath)
    finally:
      discard posix.umask(previous)

proc start*(s: Server) {.async.} =
  if s.unixPath.len > 0:
    when defined(posix):
      s.listenUnix()
    else:
      raise newException(OSError, "Unix sockets are not available here")
  else:
    s.listener = newAsyncSocket()
    s.listener.setSockOpt(OptReuseAddr, true)
    s.listener.bindAddr(s.port, s.host)
  s.listener.listen()
  echo "pixerver2 listening on ",
    (if s.unixPath.len > 0: "unix:" & s.unixPath else: "http://" & s.host & ":" & $s.port.int)
  asyncCheck s.enforceDeadlines()
  while not s.closed:
    if s.connections.len >= s.maxConnections:
      await sleepAsync(10)
      continue
    var sock: AsyncSocket
    try:
      sock = await s.listener.accept()
    except OSError as e:
      if s.closed:
        break
      # Out of file descriptors, or the client left already: keep serving.
      echo "pixerver2: accept failed: ", e.msg
      await sleepAsync(100)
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
      if s.unixPath.len > 0:
        discard posix.unlink(s.unixPath.cstring)
