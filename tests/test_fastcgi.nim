## FastCGI, driven with raw records as a web server would send them: what is
## answered, when, and what happens to a peer that gets it wrong.

import std/[asyncdispatch, asynchttpserver, asyncnet, json, nativesockets, os, strutils, tables]
import unittest

import pixerver2/server
import pixerver2/fastcgi

const
  Port1 = 18770
  Port2 = 18771
  Port3 = 18772

var handled = 0

proc routes(srv: Server) =
  let auth: MiddlewareFn = proc(ctx: Context) {.async, gcsafe.} =
    if ctx.header("authorization") != "yes":
      await ctx.json(%*{"error": "no"}, Http401)
      return
    await ctx.next()
  srv.router.post("/echo", mws(auth)) do (ctx: Context) {.async.}:
    {.cast(gcsafe).}: inc handled
    await ctx.text(ctx.req.body)
  srv.router.get("/hi") do (ctx: Context) {.async.}:
    ctx.responseHeaders = newHttpHeaders({"X-Extra": "1"})
    await ctx.json(%*{"query": ctx.query.getOrDefault("a"), "header": ctx.header("x-test-header"),
                      "type": ctx.header("content-type")})
  srv.router.get("/silent") do (ctx: Context) {.async.}:
    discard
  let small: MiddlewareFn = proc(ctx: Context) {.async, gcsafe.} =
    ctx.bodyLimit = 10
    await ctx.next()
  srv.router.post("/small", mws(small)) do (ctx: Context) {.async.}:
    await ctx.text(ctx.req.body)

let srv = newServer(port = Port1, host = "127.0.0.1", maxBodySize = 300_000)
srv.fastcgi = true
srv.headerTimeoutMs = 800
srv.bodyTimeoutMs = 800
srv.routes()
asyncCheck srv.start()

proc dial(port = Port1): AsyncSocket =
  result = newAsyncSocket()
  waitFor result.connect("127.0.0.1", Port(port))

proc take(sock: AsyncSocket; count: int): string =
  ## Exactly this many bytes; fewer when the connection ended or nothing came.
  if count == 0: return
  let part = sock.recv(count)
  if not waitFor part.withTimeout(4000):
    return "<timeout>"
  part.read

proc nextRecord(sock: AsyncSocket): tuple[kind, id: int; content: string] =
  let raw = sock.take(HeaderLen)
  if raw.len != HeaderLen:
    return (-1, -1, raw) # closed, or silent
  let head = parseHead(raw)
  result = (head.kind, head.id, sock.take(head.length))
  discard sock.take(head.padding)

proc reply(sock: AsyncSocket; id = 1): FastcgiReply =
  ## Code -1: the connection ended first.
  var output = ""
  while true:
    let rec = sock.nextRecord()
    if rec.kind < 0:
      result.code = -1
      return
    if rec.id != id: continue
    if rec.kind == fcgiStdout:
      output.add rec.content
    elif rec.kind == fcgiEndRequest:
      if output.len > 0: result = parseReply(output)
      result.endStatus = ord(rec.content[4])
      return

proc ask(meth, target: string; headers: openArray[(string, string)] = []; body = "";
         port = Port1): FastcgiReply =
  let sock = dial(port)
  waitFor sock.send(requestRecords(1, meth, target, headers, body))
  result = sock.reply()
  sock.close()

proc header(r: FastcgiReply; name: string): string =
  for (key, value) in r.headers:
    if key == name: return value

const Yes = {"Authorization": "yes"}

suite "fastcgi records":

  test "names and values of any length survive":
    let pairs = @[("A", "b"), ("", ""), ("LONG_" & repeat('n', 300), repeat('v', 70_000)),
                  ("HTTP_X", repeat('y', 127)), ("EXACT", repeat('z', 128))]
    check decodePairs(encodePairs(pairs)) == pairs
    for cut in ["\x05", "\x05\x01ab", "\x80\x00", "\x01\x7fax", "\xff\xff\xff\xff\x01a"]:
      checkpoint(cut.toHex())
      expect FastcgiError: discard decodePairs(cut)

  test "records carry their length and padding":
    let rec = record(fcgiStdin, 513, "hello", padding = 3)
    check rec.len == 16
    check parseHead(rec[0 ..< 8]) == (fcgiStdin, 513, 5, 3)
    check stream(fcgiStdout, 1, repeat('x', MaxContent + 1)).len == MaxContent + 1 + 16
    expect FastcgiError: discard parseHead("\x02" & repeat('\0', 7))

  test "the request is what the parameters say, and nothing more":
    let head = requestHead({"REQUEST_METHOD": "POST", "REQUEST_URI": "/a/b?c=1", "QUERY_STRING": "c=1",
                            "CONTENT_TYPE": "text/plain", "CONTENT_LENGTH": "3", "HTTP_CONTENT_LENGTH": "999",
                            "HTTP_X_PIXERVER_TENANT": "acme", "HTTP_CONNECTION": "close",
                            "REMOTE_USER": "root", "HTTP_": "x"})
    check head.meth == "POST"
    check head.target == "/a/b?c=1"
    check head.headers == @[("content-type", "text/plain"), ("content-length", "3"),
                            ("x-pixerver-tenant", "acme")]
    # A web server cuts a prefix off by setting PATH_INFO.
    check requestHead({"REQUEST_URI": "/uploads/v1/jobs?x=1", "PATH_INFO": "/v1/jobs",
                       "QUERY_STRING": "x=1"}).target == "/v1/jobs?x=1"
    check requestHead({"SCRIPT_NAME": "/health", "QUERY_STRING": ""}).target == "/health"
    # PATH_INFO is decoded: what would end the path is encoded again.
    check requestHead({"PATH_INFO": "/v1/jobs/a?b%41 c#d", "QUERY_STRING": "x=1"}).target ==
      "/v1/jobs/a%3Fb%2541%20c%23d?x=1"

suite "fastcgi server":

  test "a request reaches its route with query and headers":
    let r = ask("GET", "/hi?a=b%20c", {"X-Test-Header": "v", "Content-Type": "text/x"})
    check r.code == 200
    check r.endStatus == statusComplete
    check parseJson(r.body) == %*{"query": "b c", "header": "v", "type": "text/x"}
    check r.header("content-type") == "application/json"
    check r.header("x-extra") == "1"
    check r.header("content-length") == $r.body.len
    check r.header("connection") == "" # that is the web server's business
    check ask("GET", "/nothing").code == 404
    check ask("BREW", "/hi").code == 400
    check ask("GET", "//x/hi").code == 400 # a host and "/hi" to the parser

  test "a body arrives in any number of records":
    let body = repeat("0123456789", 20_000) # more than three records
    let big = ask("POST", "/echo", Yes, body)
    check big.code == 200
    check big.body == body
    let sock = dial()
    waitFor sock.send(record(fcgiBeginRequest, 7, beginBody(roleResponder, false)) &
      record(fcgiParams, 7, encodePairs({"REQUEST_METHOD": "POST", "REQUEST_URI": "/echo",
                                         "HTTP_AUTHORIZATION": "yes"}), padding = 5) &
      record(fcgiParams, 7, "") & record(fcgiStdin, 7, "he", padding = 6) &
      record(fcgiStdin, 7, "llo") & record(fcgiStdin, 7, ""))
    let small = sock.reply(7)
    check small.code == 200
    check small.body == "hello"
    check sock.take(1) == "" # closed: the web server did not ask to keep it
    sock.close()

  test "a request is refused before its body is sent":
    let before = handled
    let sock = dial()
    waitFor sock.send(record(fcgiBeginRequest, 1, beginBody(roleResponder, false)) &
      record(fcgiParams, 1, encodePairs({"REQUEST_METHOD": "POST", "REQUEST_URI": "/echo",
                                         "CONTENT_LENGTH": "100000"})) &
      record(fcgiParams, 1, ""))
    check sock.reply().code == 401
    sock.close()
    check handled == before

  test "an answer before the body still arrives when the body follows":
    # Closing with the upload unread would reset the connection, and the web
    # server could lose the answer.
    let sock = dial()
    waitFor sock.send(requestRecords(1, "POST", "/echo", [], repeat('x', 600_000)))
    check sock.reply().code == 401
    check sock.take(1) == ""
    sock.close()

  test "a body that is too large is refused, declared or not":
    let sock = dial()
    waitFor sock.send(record(fcgiBeginRequest, 1, beginBody(roleResponder, false)) &
      record(fcgiParams, 1, encodePairs({"REQUEST_METHOD": "POST", "REQUEST_URI": "/echo",
                                         "HTTP_AUTHORIZATION": "yes", "CONTENT_LENGTH": "300001"})) &
      record(fcgiParams, 1, ""))
    let declared = sock.reply()
    check declared.code == 413
    check "300000" in declared.body
    sock.close()
    let undeclared = dial()
    waitFor undeclared.send(record(fcgiBeginRequest, 1, beginBody(roleResponder, false)) &
      record(fcgiParams, 1, encodePairs({"REQUEST_METHOD": "POST", "REQUEST_URI": "/echo",
                                         "HTTP_AUTHORIZATION": "yes"})) &
      record(fcgiParams, 1, "") & stream(fcgiStdin, 1, repeat('x', 300_001)) & record(fcgiStdin, 1, ""))
    check undeclared.reply().code == 413
    undeclared.close()
    check ask("POST", "/echo", Yes, repeat('x', 300_000)).code == 200
    # A route's own, smaller limit.
    check ask("POST", "/small", body = "hello").body == "hello"
    let over = ask("POST", "/small", body = "hello world")
    check over.code == 413
    check "exceeds 10 bytes" in over.body
    let unsaid = dial()
    waitFor unsaid.send(record(fcgiBeginRequest, 1, beginBody(roleResponder, false)) &
      record(fcgiParams, 1, encodePairs({"REQUEST_METHOD": "POST", "REQUEST_URI": "/small"})) &
      record(fcgiParams, 1, "") & stream(fcgiStdin, 1, "hello world") & record(fcgiStdin, 1, ""))
    check unsaid.reply().code == 413
    unsaid.close()

  test "a kept connection takes more requests, also after an early answer":
    let sock = dial()
    for id in [1, 2]:
      waitFor sock.send(requestRecords(id, "POST", "/echo", Yes, "n" & $id, keepConnection = true))
      let r = sock.reply(id)
      check r.code == 200
      check r.body == "n" & $id
    # Refused without reading the body: what was on its way is skipped.
    waitFor sock.send(requestRecords(3, "POST", "/echo", [], repeat('x', 100_000), keepConnection = true))
    check sock.reply(3).code == 401
    waitFor sock.send(requestRecords(4, "GET", "/hi", [], keepConnection = true))
    check sock.reply(4).code == 200
    sock.close()

  test "questions about the program, other roles and a second request at once":
    let sock = dial()
    waitFor sock.send(record(fcgiGetValues, 0, encodePairs({"FCGI_MPXS_CONNS": "", "FCGI_MAX_CONNS": ""})))
    let values = sock.nextRecord()
    check values.kind == fcgiGetValuesResult
    check ("FCGI_MPXS_CONNS", "0") in decodePairs(values.content)
    waitFor sock.send(record(42, 0, "?"))
    let unknown = sock.nextRecord()
    check unknown.kind == fcgiUnknownType
    check ord(unknown.content[0]) == 42
    waitFor sock.send(record(fcgiBeginRequest, 5, beginBody(2, true))) # an authorizer
    check sock.reply(5).endStatus == statusUnknownRole
    waitFor sock.send(record(fcgiBeginRequest, 6, beginBody(roleResponder, true)) &
                      record(fcgiBeginRequest, 9, beginBody(roleResponder, true)))
    check sock.reply(9).endStatus == statusCannotMultiplex
    waitFor sock.send(record(fcgiParams, 6, encodePairs({"REQUEST_METHOD": "GET", "REQUEST_URI": "/hi"})) &
                      record(fcgiParams, 6, "") & record(fcgiStdin, 6, ""))
    check sock.reply(6).code == 200
    sock.close()

  test "an aborted request ends, and a handler that says nothing still does":
    let sock = dial()
    waitFor sock.send(record(fcgiBeginRequest, 1, beginBody(roleResponder, true)) &
                      record(fcgiAbortRequest, 1, ""))
    let aborted = sock.reply()
    check aborted.endStatus == statusComplete
    check aborted.code == 0 # nothing was written
    waitFor sock.send(requestRecords(2, "GET", "/silent", [], keepConnection = true))
    check sock.reply(2).endStatus == statusComplete
    sock.close()

  test "what is not FastCGI is disconnected, and broken parameters are refused":
    for garbage in ["GET /hi HTTP/1.1\r\nHost: x\r\n\r\n", "\x01", repeat('\xff', 64),
                    record(fcgiStdin, 1, "no request began") & "\x00"]:
      let sock = dial()
      waitFor sock.send(garbage)
      check sock.reply().code == -1
      sock.close()
    let sock = dial()
    waitFor sock.send(record(fcgiBeginRequest, 1, beginBody(roleResponder, false)) &
                      record(fcgiParams, 1, "\x05\x05abc") & record(fcgiParams, 1, "") &
                      record(fcgiStdin, 1, ""))
    check sock.reply().code == 400
    sock.close()
    let long = dial()
    waitFor long.send(record(fcgiBeginRequest, 1, beginBody(roleResponder, false)) &
                      stream(fcgiParams, 1, encodePairs({"REQUEST_METHOD": "GET", "REQUEST_URI": "/hi",
                                                         "HTTP_X": repeat('x', 200_000)})) &
                      record(fcgiParams, 1, "") & record(fcgiStdin, 1, ""))
    check long.reply().code == 400
    long.close()
    check ask("GET", "/hi").code == 200 # still serving

  test "a peer that stops in the middle is dropped":
    let sock = dial()
    waitFor sock.send(record(fcgiBeginRequest, 1, beginBody(roleResponder, false)) &
      record(fcgiParams, 1, encodePairs({"REQUEST_METHOD": "POST", "REQUEST_URI": "/echo",
                                         "HTTP_AUTHORIZATION": "yes"})) &
      record(fcgiParams, 1, "") & record(fcgiStdin, 1, "half"))
    check sock.reply().code == -1 # closed after the body timeout, without an answer
    sock.close()

  test "only the named web servers may connect over TCP":
    let strict = newServer(port = Port2, host = "127.0.0.1")
    strict.fastcgi = true
    strict.allowedPeers = @["10.9.9.9"]
    strict.routes()
    asyncCheck strict.start()
    check ask("GET", "/hi", port = Port2).code == -1
    strict.close()
    let open = newServer(port = Port3, host = "127.0.0.1")
    open.fastcgi = true
    open.allowedPeers = @["10.9.9.9", "127.0.0.1"]
    open.routes()
    asyncCheck open.start()
    check ask("GET", "/hi", port = Port3).code == 200
    open.close()

  when defined(posix):
    test "a Unix socket, with permissions for the web server's group":
      let path = getTempDir() / ("pixerver-fcgi-" & $getCurrentProcessId() & ".sock")
      let local = newServer(unixPath = path)
      local.fastcgi = true
      local.unixMode = 0o660
      local.routes()
      asyncCheck local.start()
      check getFilePermissions(path) == {fpUserRead, fpUserWrite, fpGroupRead, fpGroupWrite}
      let sock = newAsyncSocket(AF_UNIX, SOCK_STREAM, IPPROTO_NONE)
      waitFor sock.connectUnix(path)
      waitFor sock.send(requestRecords(1, "GET", "/hi?a=1"))
      check sock.reply().code == 200
      sock.close()
      local.close()
      check not fileExists(path)
