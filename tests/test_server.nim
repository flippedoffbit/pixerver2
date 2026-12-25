## The HTTP reader, driven with raw sockets: what is read, when, and how
## much of it.

import std/[asyncdispatch, asynchttpserver, asyncnet, json, monotimes, strutils, times]
import unittest

import pixerver2/server

const Port1 = 18735

var handled = 0

let srv = newServer(port = Port1, host = "127.0.0.1", maxBodySize = 1000)
srv.headerTimeoutMs = 600
srv.bodyTimeoutMs = 600
srv.idleTimeoutMs = 3000
let auth: MiddlewareFn = proc(ctx: Context) {.async, gcsafe.} =
  if ctx.header("authorization") != "yes":
    await ctx.json(%*{"error": "no"}, Http401)
    return
  await ctx.next()
srv.router.post("/echo", mws(auth)) do (ctx: Context) {.async.}:
  {.cast(gcsafe).}: inc handled
  await ctx.text(ctx.req.body)
srv.router.get("/hi") do (ctx: Context) {.async.}:
  await ctx.text("hi")
let small: MiddlewareFn = proc(ctx: Context) {.async, gcsafe.} =
  ctx.bodyLimit = 10
  await ctx.next()
srv.router.post("/small", mws(small)) do (ctx: Context) {.async.}:
  await ctx.text(ctx.req.body)
asyncCheck srv.start()

proc connect(): AsyncSocket =
  result = newAsyncSocket()
  waitFor result.connect("127.0.0.1", Port(Port1))

proc readAll(sock: AsyncSocket; ms = 4000): string =
  ## Everything until the server closes the connection.
  while true:
    let part = sock.recv(4096)
    if not waitFor part.withTimeout(ms):
      return result & "<still open>"
    if part.read.len == 0:
      return
    result.add part.read

proc readUntil(sock: AsyncSocket; text: string): string =
  while text notin result:
    let part = sock.recv(1)
    if not waitFor part.withTimeout(4000):
      return result & "<timeout>"
    if part.read.len == 0:
      return result & "<closed>"
    result.add part.read

proc exchange(request: string): string =
  let sock = connect()
  waitFor sock.send(request)
  result = sock.readAll()
  sock.close()

const Head = "POST /echo HTTP/1.1\r\nHost: x\r\nAuthorization: yes\r\n"

suite "http reader":

  test "chunked bodies are decoded":
    let reply = exchange(Head & "Connection: close\r\nTransfer-Encoding: chunked\r\n\r\n" &
                         "5\r\nhello\r\n6;ext=1\r\n world\r\n0\r\nTrailer: 1\r\n\r\n")
    check reply.startsWith("HTTP/1.1 200")
    check reply.endsWith("hello world")

  test "chunked bodies obey the size limit":
    let before = handled
    let chunk = "190\r\n" & repeat('a', 400) & "\r\n"
    let reply = exchange(Head & "Transfer-Encoding: chunked\r\n\r\n" & chunk & chunk & chunk)
    check reply.startsWith("HTTP/1.1 413")
    let huge = exchange(Head & "Transfer-Encoding: chunked\r\n\r\n7fffffffffffff\r\n")
    check huge.startsWith("HTTP/1.1 413")
    let overflow = exchange(Head & "Transfer-Encoding: chunked\r\n\r\nffffffffffffffffff\r\n")
    check overflow.startsWith("HTTP/1.1 400")
    check handled == before

  test "declared bodies obey the size limit":
    check exchange(Head & "Content-Length: 1001\r\n\r\n").startsWith("HTTP/1.1 413")
    check exchange(Head & "Connection: close\r\nContent-Length: 1000\r\n\r\n" &
                   repeat('b', 1000)).startsWith("HTTP/1.1 200")

  test "authentication is answered before the body is read":
    # The body is never sent, so a server that waited for it would time out.
    let started = getMonoTime()
    let sock = connect()
    waitFor sock.send("POST /echo HTTP/1.1\r\nHost: x\r\nContent-Length: 900\r\n\r\n")
    let head = sock.readUntil("\r\n\r\n")
    check head.startsWith("HTTP/1.1 401")
    check "connection: close" in head.toLowerAscii()
    check (getMonoTime() - started).inMilliseconds < 400
    sock.close()

  test "100 Continue is only sent once the request is accepted":
    let sock = connect()
    waitFor sock.send(Head & "Connection: close\r\nExpect: 100-continue\r\nContent-Length: 2\r\n\r\n")
    check sock.readUntil("\r\n\r\n").startsWith("HTTP/1.1 100")
    waitFor sock.send("ok")
    check sock.readAll().endsWith("ok")
    sock.close()
    let refused = exchange("POST /echo HTTP/1.1\r\nExpect: 100-continue\r\nContent-Length: 2\r\n\r\n")
    check refused.startsWith("HTTP/1.1 401")
    let large = exchange(Head & "Expect: 100-continue\r\nContent-Length: 5000\r\n\r\n")
    check large.startsWith("HTTP/1.1 413")

  test "ambiguous or malformed requests are refused":
    for headers in ["Content-Length: 2\r\nContent-Length: 3\r\n",
                    "Content-Length: 2\r\nTransfer-Encoding: chunked\r\n",
                    "Transfer-Encoding: gzip, chunked\r\n",
                    "Content-Length: -1\r\n", "Content-Length: +2\r\n",
                    "Content-Length: 2, 2\r\n", "Content-Length: \r\n",
                    "Content-Length : 2\r\n", "no colon\r\n",
                    "A: b\r\n folded\r\n", "X: " & repeat('x', 17_000) & "\r\n",
                    repeat("A: b\r\n", 200)]:
      checkpoint(headers[0 ..< min(60, headers.len)])
      check exchange(Head & headers & "\r\nhi").startsWith("HTTP/1.1 400")
    check exchange("NONSENSE\r\n\r\n").startsWith("HTTP/1.1 400")

  test "a route's own body limit holds, declared or chunked":
    const Small = "POST /small HTTP/1.1\r\nHost: x\r\nConnection: close\r\n"
    check exchange(Small & "Content-Length: 5\r\n\r\nhello").endsWith("hello")
    check exchange(Small & "Transfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n0\r\n\r\n").endsWith("hello")
    let declared = exchange(Small & "Content-Length: 11\r\n\r\nhello world")
    check declared.startsWith("HTTP/1.1 413")
    check "exceeds 10 bytes" in declared
    check exchange(Small & "Transfer-Encoding: chunked\r\n\r\nb\r\nhello world\r\n0\r\n\r\n").startsWith("HTTP/1.1 413")
    check exchange(Small & "Transfer-Encoding: chunked\r\n\r\n6\r\nhello \r\n5\r\nworld\r\n0\r\n\r\n").startsWith("HTTP/1.1 413")

  test "a path that starts with two slashes is refused":
    # It would be read as a host and "/hi", past what a web server in front checked.
    check exchange("GET //x/hi HTTP/1.1\r\nHost: x\r\n\r\n").startsWith("HTTP/1.1 400")
    check exchange("GET //hi HTTP/1.1\r\nHost: x\r\n\r\n").startsWith("HTTP/1.1 400")

  test "HEAD is answered without a body, and the connection stays usable":
    let sock = connect()
    waitFor sock.send("HEAD /nothing HTTP/1.1\r\nHost: x\r\n\r\nGET /hi HTTP/1.1\r\nConnection: close\r\n\r\n")
    let both = sock.readAll()
    sock.close()
    check both.startsWith("HTTP/1.1 404")
    check both.count("HTTP/1.1 ") == 2
    check "content-length: 9" in both.toLowerAscii()
    check "\r\n\r\nHTTP/1.1 200" in both # nothing between the two answers
    check both.endsWith("hi")

  test "connections are reused, also after a body":
    let sock = connect()
    for body in ["one", "three"]:
      waitFor sock.send(Head & "Content-Length: " & $body.len & "\r\n\r\n" & body)
      check sock.readUntil(body).startsWith("HTTP/1.1 200")
    waitFor sock.send("GET /hi HTTP/1.1\r\nConnection: close\r\n\r\n")
    check sock.readAll().endsWith("hi")
    sock.close()

  test "a carriage return ends a line only together with a line feed":
    # The standard library's reader would end the line at the lone CR and drop
    # the Z, and so see a second header that a web server in front did not.
    check exchange(Head & "X: a\rZTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n" &
                   "5\r\nhello\r\n0\r\n\r\n").startsWith("HTTP/1.1 400")
    check exchange(Head & "Connection: close\r\rZ\r\n\r\n").startsWith("HTTP/1.1 400")
    # A lone line feed is a line end, as the standard allows.
    check exchange("GET /hi HTTP/1.1\nHost: x\nConnection: close\n\n").startsWith("HTTP/1.1 200")

  test "only spaces and tabs are trimmed from a header that frames the body":
    check exchange(Head & "Connection: close\r\nTransfer-Encoding: \x0bchunked\r\n\r\n" &
                   "5\r\nhello\r\n0\r\n\r\n").startsWith("HTTP/1.1 400")
    check exchange(Head & "Connection: close\r\nContent-Length: \x0c5\r\n\r\nhello").startsWith("HTTP/1.1 400")
    check exchange(Head & "Connection: close\r\nContent-Length: \t 5 \r\n\r\nhello").startsWith("HTTP/1.1 200")

  test "a chunk size is hexadecimal digits and nothing else":
    for size in ["0x5", "#5", "0_5", "+5", ""]:
      checkpoint(size)
      check exchange(Head & "Connection: close\r\nTransfer-Encoding: chunked\r\n\r\n" & size &
                     "\r\nhello\r\n0\r\n\r\n").startsWith("HTTP/1.1 400")

  test "a kept connection may wait for its next request, which then has to arrive":
    let sock = connect()
    waitFor sock.send("GET /hi HTTP/1.1\r\nHost: x\r\n\r\n")
    check sock.readUntil("hi").startsWith("HTTP/1.1 200")
    waitFor sleepAsync(1300) # longer than a request head may take
    waitFor sock.send("GET /hi HTTP/1.1\r\nHost: x\r\n\r\n")
    check sock.readUntil("hi").startsWith("HTTP/1.1 200")
    let started = getMonoTime()
    waitFor sock.send("GET /hi HTTP/1.1\r\n") # begun, never finished
    check sock.readAll() == ""
    check (getMonoTime() - started).inMilliseconds < 2400
    sock.close()

  test "stalled requests are disconnected":
    check exchange("GET /hi HTTP/1.1\r\nHost: x\r\n") == ""
    check exchange(Head & "Content-Length: 100\r\n\r\npartial") == ""

srv.close()
