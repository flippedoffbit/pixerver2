## Nim 2.2 never frees an exception that a try/except catches when that
## statement contains an `await`, in its body or in a handler. A server that
## did so lost a few hundred bytes with every client that hung up.
##
## Wait with `yield` and look at the future, or catch in code that does not
## wait and answer after the try statement:
##
##   var problem = ""
##   try: check(input)
##   except ValueError as e: problem = e.msg
##   if problem.len > 0:
##     await ctx.badRequest(problem)
##     return

import std/[asyncdispatch, asyncnet, os, strutils]
import unittest

import pixerver2/server

const
  Root = currentSourcePath().parentDir().parentDir()
  Port1 = 18769

proc offenders(path: string): seq[string] =
  ## try/except statements with an `await` inside, as "file:line".
  let lines = readFile(path).splitLines()
  proc indent(line: string): int = line.len - line.strip(trailing = false).len
  for i, line in lines:
    let text = line.strip()
    if not (text == "try:" or text.startsWith("try: ")):
      continue
    let depth = indent(line)
    var waits = "await " in text
    var catches = false
    for j in i + 1 ..< lines.len:
      let next = lines[j]
      if next.strip().len == 0:
        continue
      if indent(next) < depth:
        break
      if indent(next) == depth:
        if next.strip().startsWith("except"): catches = true
        elif not next.strip().startsWith("finally"): break
      if "await " in next or "await(" in next:
        waits = true
    if waits and catches:
      result.add path.relativePath(Root) & ":" & $(i + 1)

suite "exceptions and await":
  test "no try/except in src/ or examples/ contains an await":
    var found: seq[string]
    for dir in ["src", "examples"]:
      for path in walkDirRec(Root / dir):
        if path.endsWith(".nim"):
          found.add offenders(path)
    checkpoint found.join("\n")
    check found.len == 0

  test "the check finds one":
    let path = getTempDir() / "pixerver2-asyncleak-sample.nim"
    writeFile(path, "proc a() {.async.} =\n  try:\n    await b()\n  except ValueError:\n    discard\n" &
                    "proc c() {.async.} =\n  try: d()\n  except ValueError as e:\n    await f(e.msg)\n" &
                    "proc g() {.async.} =\n  try:\n    await b()\n  finally:\n    h()\n")
    let found = offenders(path)
    removeFile(path)
    check found.len == 2

  test "clients that hang up or send nonsense cost no memory":
    let srv = newServer(port = Port1, host = "127.0.0.1", maxBodySize = 1000)
    srv.router.get("/hi") do (ctx: Context) {.async.}:
      await ctx.text("hi")
    asyncCheck srv.start()

    proc visit(request: string; hangUp: bool) =
      let sock = newAsyncSocket()
      waitFor sock.connect("127.0.0.1", Port(Port1))
      if request.len > 0:
        waitFor sock.send(request)
        if hangUp:
          discard waitFor sock.recv(1) # the answer has begun; the connection stays open
        else:
          while (waitFor sock.recv(4096)).len > 0: discard
      sock.close()

    proc round(count: int) =
      for _ in 1 .. count:
        visit("GET /hi HTTP/1.1\r\nHost: x\r\n\r\n", hangUp = true)
        visit("", hangUp = true)
        visit("BLAH\r\n\r\n", hangUp = false)
        visit("POST /hi HTTP/1.1\r\nHost: x\r\nContent-Length: abc\r\n\r\n", hangUp = false)
        visit("POST /hi HTTP/1.1\r\nHost: x\r\nContent-Length: 5000\r\n\r\n", hangUp = false)
      waitFor sleepAsync(300) # the server notices the last ones
      GC_fullCollect()

    round(200)
    let before = getOccupiedMem()
    round(1000)
    let grown = getOccupiedMem() - before
    checkpoint "grew by " & $grown & " bytes over 5000 connections"
    check grown < 100_000 # the leak was over 100 bytes for each
    srv.close()
