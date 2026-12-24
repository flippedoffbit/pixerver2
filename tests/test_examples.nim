## The examples: token server on a Unix socket, and the CSV checker.

import std/[asyncdispatch, asynchttpserver, asyncnet, httpclient, json, nativesockets, os,
            strutils, times]
import unittest

import pixerver2/server
import pixerver2/uploadtoken
import ../examples/[tokenserver, csvcheck]

const
  Secret = "an-example-secret-of-32-characters"
  CsvPort = 18791
let socketPath = getTempDir() / "pixerver2-" & $getCurrentProcessId() & ".sock"

proc request(body: string): Future[string] {.async.} =
  let sock = newAsyncSocket(AF_UNIX, SOCK_STREAM, IPPROTO_NONE)
  await sock.connectUnix(socketPath)
  await sock.send("POST /tokens HTTP/1.1\r\nHost: local\r\nConnection: close\r\nContent-Length: " &
    $body.len & "\r\n\r\n" & body)
  while true:
    let data = await sock.recv(4096)
    if data.len == 0: break
    result.add data
  sock.close()

suite "Unix sockets and tokens":
  let base = %*{"backends": {"directory": {"configKey": "dir"}},
                "conversionJobs": [{"type": "png", "destinationBackends": ["directory"]}]}
  let server = newTokenServer(socketPath, Secret, base)
  asyncCheck server.start()

  test "a token is issued over the socket, which only this user can open":
    let answer = waitFor request("""{"id": "avatar-42", "minutes": 5, "reference": {"user": 7}}""")
    check answer.startsWith("HTTP/1.1 201")
    let issued = parseJson(answer.split("\r\n\r\n", 1)[1])
    check issued["uploadId"].getStr() == "avatar-42"
    # It is the base token plus this upload, signed.
    let token = parseUploadToken(issued["token"].getStr())
    check token.signedBy(Secret)
    check token.id == "avatar-42"
    check token.contract == base
    check token.reference == %*{"user": 7}
    token.checkTimes(getTime().toUnix(), 300)
    expect TokenError: token.checkTimes(getTime().toUnix() + 301, 300)
    # Without a name, each upload gets one.
    let unnamed = parseJson((waitFor request("")).split("\r\n\r\n", 1)[1])
    check isUploadId(unnamed["uploadId"].getStr())
    check unnamed["uploadId"].getStr() != parseJson((waitFor request("{}")).split("\r\n\r\n", 1)[1])["uploadId"].getStr()
    check getFilePermissions(socketPath) == {fpUserRead, fpUserWrite}

  test "bad requests are refused":
    for body in ["{", "[]", """{"id": "a b"}""", """{"id": "../a"}""", """{"id": "a", "minutes": 0}""",
                 """{"id": "a", "minutes": 100000}"""]:
      checkpoint(body)
      check (waitFor request(body)).startsWith("HTTP/1.1 400")

  test "a second server does not take over a socket in use":
    expect OSError:
      waitFor newTokenServer(socketPath, Secret).start()
    check (waitFor request("""{"id": "bob"}""")).startsWith("HTTP/1.1 201")

  test "the socket disappears with the server; a leftover one is replaced":
    server.close()
    check not fileExists(socketPath) and not symlinkExists(socketPath)
    let leftover = newAsyncSocket(AF_UNIX, SOCK_STREAM, IPPROTO_NONE)
    leftover.bindUnix(socketPath)
    leftover.close()
    let next = newTokenServer(socketPath, Secret)
    asyncCheck next.start()
    check (waitFor request("""{"id": "bob"}""")).startsWith("HTTP/1.1 201")
    next.close()

  test "an ordinary file is not deleted":
    writeFile(socketPath, "keep")
    expect OSError:
      waitFor newTokenServer(socketPath, Secret).start()
    check readFile(socketPath) == "keep"
    removeFile(socketPath)

  test "a short secret or a base token that is no object is refused":
    expect TokenError: discard newTokenServer(socketPath, "short")
    expect TokenError: discard newTokenServer(socketPath, Secret, %*[])

suite "CSV checker":
  proc problems(data: string; required: seq[string] = @[]): string =
    for (line, text) in checkCsv(data, required).problems: result.add $line & " " & text & "\n"

  test "good files":
    let report = checkCsv("\xEF\xBB\xBFname;note\r\n\"Li; \"\"X\"\"\";\"two\r\nlines\"\r\nBo;\r\n")
    check report.problems.len == 0
    check (report.delimiter, report.columns, report.rows) == (';', @["name", "note"], 2)
    check problems("a,b\n1,2") == ""
    check problems("a\n1\n") == ""

  test "problems name the line":
    check problems("a,b\n1,2\n1\n1,2,3\n") == "3 has 1 values, expected 2\n4 has 3 values, expected 2\n"
    check problems("a,b\n\"x\ny\",2\n1\n") == "4 has 1 values, expected 2\n"
    check problems("a,A\n") == "1 column \"A\" appears twice\n"
    check problems("a,\n") == "1 column 2 has no name\n"
    check problems("a,b\n", @["Email"]) == "1 column \"Email\" is missing\n"
    check problems("a,b\n1,\"2\n") == "2 has a quote that is never closed\n"
    check problems("a,b\n1,\"2\"3\n") == "2 has text after a closing quote\n"
    check problems("a,b\n1,2\"3\n") == "2 has a quote inside an unquoted value\n"
    check problems("a,b\n\n1,2\n") == "2 is empty\n"
    check problems("a,b\n1,\xFF\n") == "2 is not UTF-8 text\n"
    check problems("") == "1 there is no header\n"

  test "uploads need a token when there is a secret":
    let server = newCsvServer(CsvPort, Secret)
    asyncCheck server.start()
    proc upload(token, csv: string): tuple[code: int, body: JsonNode] =
      let client = newAsyncHttpClient()
      client.headers["Authorization"] = "Bearer " & token
      let form = newMultipartData()
      form.add("file", csv, "people.csv", "text/csv", useStream = false)
      let answer = waitFor client.post("http://127.0.0.1:" & $CsvPort & "/check?require=b", multipart = form)
      result = (answer.code.int, parseJson(waitFor answer.body))
      client.close()
    let token = signUploadToken(Secret, %*{"jti": "people", "exp": getTime().toUnix() + 60})
    check upload(signUploadToken("another-secret-of-32-characters!!",
                                 %*{"jti": "people", "exp": getTime().toUnix() + 60}), "a,b\n1,2\n").code == 401
    check upload(signUploadToken(Secret, %*{"jti": "people", "exp": getTime().toUnix() - 1}), "a,b\n1,2\n").code == 401
    check upload("wrong", "a,b\n1,2\n").code == 401
    let good = upload(token, "a,b\n1,2\n")
    check good.code == 200
    check good.body["valid"].getBool() and good.body["rows"].getInt() == 1
    let bad = upload(token, "a,c\n1\n")
    check bad.code == 422
    check bad.body["problems"].len == 2
    server.close()
