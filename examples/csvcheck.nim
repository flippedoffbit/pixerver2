## EXPERIMENTAL EXAMPLE: checks uploaded CSV files. Nothing here is about
## images; it uses the router, uploads and middleware of pixerver2.
##
##   nim c -r examples/csvcheck.nim
##   curl -F file=@people.csv 'http://127.0.0.1:8090/check?require=email,name'
##
## With TOKEN_SECRET set, a token from examples/tokenserver.nim is needed:
##   curl -H "Authorization: Bearer $TOKEN" -F file=@people.csv http://127.0.0.1:8090/check

import std/[asyncdispatch, asynchttpserver, sets, strutils, tables, times, unicode]
import std/json except get
import pixerver2/server
import pixerver2/uploadtoken

const
  MaxUpload = 20 * 1024 * 1024
  MaxProblems = 100
  MaxColumns = 1000

type
  Problem* = tuple[line: int, text: string]
  CsvReport* = object
    delimiter*: char
    columns*: seq[string]
    rows*: int ## without the header
    problems*: seq[Problem]

proc guessDelimiter(data: string): char =
  ## The most frequent candidate in the first line.
  let newline = data.find({'\r', '\n'})
  let first = if newline < 0: data else: data[0 ..< newline]
  result = ','
  for c in [';', '\t', '|']:
    if first.count(c) > first.count(result): result = c

proc checkCsv*(data: string; required: seq[string] = @[]): CsvReport =
  ## RFC 4180 with any common delimiter. Reads the data once and keeps only
  ## one row in memory.
  var report = CsvReport()
  proc problem(line: int; text: string) =
    if report.problems.len < MaxProblems: report.problems.add (line, text)

  let bad = validateUtf8(data)
  if bad >= 0:
    problem(data[0 ..< bad].count('\n') + 1, "is not UTF-8 text")
    return report
  var at = if data.startsWith("\xEF\xBB\xBF"): 3 else: 0
  report.delimiter = guessDelimiter(data[at .. ^1])

  var row: seq[string]
  var line = 1
  var rowLine = 1

  proc finishRow() =
    if row.len == 1 and row[0].len == 0:
      if at < data.len: problem(rowLine, "is empty")
    elif report.columns.len == 0:
      report.columns = row
      var seen: HashSet[string]
      for i, name in row:
        let key = strutils.toLowerAscii(strutils.strip(name))
        if key.len == 0: problem(rowLine, "column " & $(i + 1) & " has no name")
        elif seen.containsOrIncl(key): problem(rowLine, "column \"" & name & "\" appears twice")
      for name in required:
        if strutils.toLowerAscii(name) notin seen: problem(rowLine, "column \"" & name & "\" is missing")
    else:
      inc report.rows
      if row.len != report.columns.len:
        problem(rowLine, "has " & $row.len & " values, expected " & $report.columns.len)
    row.setLen(0)

  while at < data.len:
    rowLine = line
    while true: # one value per turn
      var value = ""
      if at < data.len and data[at] == '"':
        inc at
        var closed = false
        while at < data.len:
          if data[at] == '"':
            if at + 1 < data.len and data[at + 1] == '"':
              inc at # "" is a quote
            else:
              closed = true
              inc at
              break
          elif data[at] == '\n': inc line
          value.add data[at]
          inc at
        if not closed:
          problem(rowLine, "has a quote that is never closed")
          return report
        if at < data.len and data[at] notin {report.delimiter, '\r', '\n'}:
          problem(line, "has text after a closing quote")
      let start = at
      while at < data.len and data[at] notin {report.delimiter, '\r', '\n'}: inc at
      if '"' in data[start ..< at] and value.len == 0:
        problem(line, "has a quote inside an unquoted value")
      value.add data[start ..< at]
      row.add value
      if row.len > MaxColumns:
        problem(rowLine, "has more than " & $MaxColumns & " values")
        return report
      if at < data.len and data[at] == report.delimiter:
        inc at
        continue
      break
    if at < data.len and data[at] == '\r': inc at
    if at < data.len and data[at] == '\n': inc at
    inc line
    finishRow()
  if report.columns.len == 0: problem(1, "there is no header")
  report

proc newCsvServer*(port: int; secret = ""): Server =
  if secret.len > 0 and secret.len < 32:
    raise newException(TokenError, "TOKEN_SECRET must be at least 32 characters")
  let auth: MiddlewareFn = proc(ctx: Context) {.async, gcsafe.} =
    if secret.len > 0:
      # Runs before the upload is read.
      let header = ctx.header("authorization")
      var problem = "a token is required"
      if header.startsWith("Bearer "):
        try:
          let token = parseUploadToken(header[7 .. ^1])
          if not token.signedBy(secret):
            raise newException(TokenError, "wrong signature")
          token.checkTimes(getTime().toUnix(), 24 * 3600)
          problem = ""
        except TokenError as e:
          problem = e.msg
      if problem.len > 0:
        await ctx.json(%*{"error": problem}, Http401)
        return
    await ctx.next()

  result = newServer(port = port, host = "127.0.0.1", maxBodySize = MaxUpload)
  result.router.post("/check", mws(auth)) do (ctx: Context) {.async.}:
    ctx.parseForm(maxMemory = MaxUpload)
    if not ctx.hasFile("file"):
      await ctx.badRequest("send the CSV file in a form field named \"file\"")
      return
    var required: seq[string]
    for name in ctx.query.getOrDefault("require", "").split(','):
      if strutils.strip(name).len > 0: required.add strutils.strip(name)
    let report = checkCsv(ctx.file("file").data, required)
    var problems = newJArray()
    for (line, text) in report.problems:
      problems.add %*{"line": line, "problem": text}
    await ctx.json(%*{"valid": problems.len == 0, "rows": report.rows,
                      "columns": report.columns, "delimiter": $report.delimiter,
                      "problems": problems},
                   if problems.len == 0: Http200 else: Http422)

when isMainModule:
  import std/os
  try:
    waitFor newCsvServer(8090, getEnv("TOKEN_SECRET")).start()
  except TokenError, OSError:
    quit(getCurrentExceptionMsg(), 2)
