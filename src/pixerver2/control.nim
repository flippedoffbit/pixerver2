## The operator's and a tenant's commands: `pixerver2 status`, `tenant`, `key`,
## `secret`, `jobs` and `check`. Each is one call to the routes in api.nim on
## the service of this machine, with the credential that the route asks for:
## PIXERVER_ADMIN_TOKEN or PIXERVER_TENANT_TOKEN. Nothing here can do what the
## API cannot.

import std/[json, nativesockets, net, os, strutils, uri]
when defined(posix):
  import std/posix

import pixerver2/curl
import pixerver2/fastcgi
import pixerver2/httpout
import pixerver2/netpolicy

const ControlUsage* = """
usage: pixerver2 status                          the service: version, queue, limits
       pixerver2 tenant list
       pixerver2 tenant add NAME [--host PATTERN]...   onboard; prints its tenant token once
       pixerver2 tenant show|suspend|resume|remove NAME
       pixerver2 tenant token NAME               one more tenant token, printed once
       pixerver2 tenant revoke NAME TOKEN_ID
       pixerver2 key list|set NAME VALUE|remove NAME  [--tenant NAME]
       pixerver2 secret set ID [SECRET] | remove ID
       pixerver2 jobs list [--status S] [--prefix P] [--limit N]
       pixerver2 jobs show ID [--wait SECONDS]
       pixerver2 jobs retry|cancel|callback|forget ID
       pixerver2 check REQUEST.json [--upload-id ID] [--write]

They ask the service on this machine, on PIXERVER_SOCKET or PIXERVER_PORT.
'status', 'tenant' and 'key' are the operator's and use PIXERVER_ADMIN_TOKEN;
'secret', 'jobs' and 'check' are a tenant's and use PIXERVER_TENANT_TOKEN.
A VALUE that is JSON, such as '{"path": "images"}', is stored as JSON.
"""

type
  ControlError = object of CatchableError
  Reply = tuple[code: int, body: string]

proc fail(msg: string) {.noreturn.} =
  raise newException(ControlError, msg)

proc where(): string =
  let path = getEnv("PIXERVER_SOCKET").strip()
  if path.len > 0: path else: "127.0.0.1:" & getEnv("PIXERVER_PORT", "8080")

proc call(meth, target, token: string; body = ""; timeoutMs = 10_000): Reply =
  let path = getEnv("PIXERVER_SOCKET").strip()
  var sock: Socket
  try:
    try:
      if path.len > 0:
        when defined(posix):
          sock = newSocket(Domain.AF_UNIX, SockType.SOCK_STREAM, nativesockets.IPPROTO_NONE)
          sock.connectUnix(path)
        else:
          fail("Unix sockets are not available here")
      else:
        var port = 0
        try: port = parseInt(getEnv("PIXERVER_PORT", "8080").strip())
        except ValueError: discard
        if port notin 1 .. 65535:
          fail("PIXERVER_PORT must be between 1 and 65535")
        sock = newSocket()
        sock.connect("127.0.0.1", Port(port), timeout = 3000)
    except OSError, TimeoutError:
      fail("no service answers on " & where() & ". Start it with 'pixerver2', or set " &
        "PIXERVER_PORT or PIXERVER_SOCKET to where it listens (the settings file has them)")
    var headers = @[("Authorization", "Bearer " & token)]
    if body.len > 0:
      headers.add ("Content-Type", "application/json")
    try:
      if getEnv("PIXERVER_PROTOCOL").strip().toLowerAscii() == "fastcgi":
        let reply = sock.fastcgiCall(meth, target, headers, body, timeoutMs = timeoutMs)
        return (reply.code, reply.body)
      var request = meth & " " & target & " HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n"
      for (name, value) in headers:
        request.add name & ": " & value & "\r\n"
      request.add "Content-Length: " & $body.len & "\r\n\r\n" & body
      sock.send(request)
      var answer = ""
      while true:
        let part = sock.recv(65536, timeout = timeoutMs)
        if part.len == 0: break
        answer.add part
      let headEnd = answer.find("\r\n\r\n")
      let status = answer.split(' ', maxsplit = 2)
      if headEnd < 0 or status.len < 2:
        fail("what answers on " & where() & " is not pixerver2 over HTTP; with FastCGI, set PIXERVER_PROTOCOL=fastcgi")
      try: result.code = parseInt(status[1])
      except ValueError: fail("what answers on " & where() & " is not pixerver2 over HTTP")
      result.body = answer[headEnd + 4 .. ^1]
    except OSError, TimeoutError, FastcgiError:
      fail("the service on " & where() & " did not answer: " & getCurrentExceptionMsg())
  finally:
    if sock != nil: sock.close()

proc credential(name, forWhat: string): string =
  result = getEnv(name).strip()
  if result.len == 0:
    fail(forWhat & " needs " & name & ": set it in the environment or in the settings file" &
      (if name == "PIXERVER_TENANT_TOKEN": "; 'pixerver2 tenant add NAME' or 'pixerver2 tenant token NAME' prints one"
       else: ", to the value the service was started with"))

proc show(reply: Reply): int =
  ## Prints the answer; 0 for success.
  var node: JsonNode
  try: node = parseJson(reply.body)
  except JsonParsingError, ValueError: node = nil
  if reply.code in 200 .. 299:
    if node != nil: echo node.pretty()
    elif reply.body.strip().len > 0: echo reply.body.strip()
    else: echo "done"
    return 0
  let message =
    if node != nil and node.kind == JObject and node.hasKey("error"): node["error"].getStr()
    else: reply.body.strip()
  stderr.writeLine "pixerver2: " & (if message.len > 0: message else: "the service answered " & $reply.code) &
    (if reply.code == 404 and message == "Not Found":
       " (the admin API is off: the service was started without PIXERVER_ADMIN_TOKEN)" else: "")
  if node != nil and node.kind == JObject and node.len > 1:
    stderr.writeLine node.pretty()
  1

proc seg(text: string): string = encodeUrl(text, usePlus = false)

type Options = object
  words: seq[string]
  named: seq[(string, string)]

proc parse(args: seq[string]; valued: openArray[string]; flags: openArray[string] = []): Options =
  var i = 0
  while i < args.len:
    let arg = args[i]
    inc i
    if arg.startsWith("--") and arg.len > 2:
      let eq = arg.find('=')
      let name = if eq > 0: arg[0 ..< eq] else: arg
      if name in flags:
        result.named.add (name, "true")
      elif name notin valued:
        fail("unknown option " & name)
      elif eq > 0:
        result.named.add (name, arg[eq + 1 .. ^1])
      elif i < args.len:
        result.named.add (name, args[i])
        inc i
      else:
        fail(name & " needs a value")
    else:
      result.words.add arg

proc get(o: Options; name: string; default = ""): string =
  result = default
  for (key, value) in o.named:
    if key == name: result = value

proc all(o: Options; name: string): seq[string] =
  for (key, value) in o.named:
    if key == name: result.add value

proc need(o: Options; count: int; usage: string) =
  if o.words.len != count:
    fail("usage: pixerver2 " & usage)

proc tenantCommand(args: seq[string]): int =
  let o = parse(args, ["--host"])
  if o.words.len == 0: fail("usage: pixerver2 tenant list|add|show|suspend|resume|remove|token|revoke ...")
  let admin = credential("PIXERVER_ADMIN_TOKEN", "'pixerver2 tenant'")
  let base = "/admin/v1/tenants"
  case o.words[0]
  of "list":
    o.need(1, "tenant list")
    show call("GET", base, admin)
  of "add":
    o.need(2, "tenant add NAME [--host PATTERN]...")
    var body = newJObject()
    if o.all("--host").len > 0: body["allowedHosts"] = %o.all("--host")
    let existing = call("GET", base & "/" & seg(o.words[1]), admin)
    if existing.code == 200:
      fail("the tenant '" & o.words[1] & "' exists already; 'pixerver2 tenant token " & o.words[1] &
        "' prints one more token for it")
    show call("PUT", base & "/" & seg(o.words[1]), admin, $body)
  of "show":
    o.need(2, "tenant show NAME")
    show call("GET", base & "/" & seg(o.words[1]), admin)
  of "suspend", "resume":
    o.need(2, "tenant " & o.words[0] & " NAME")
    let existing = call("GET", base & "/" & seg(o.words[1]), admin)
    if existing.code != 200: return show existing
    show call("PUT", base & "/" & seg(o.words[1]), admin, $(%*{"suspended": o.words[0] == "suspend"}))
  of "remove":
    o.need(2, "tenant remove NAME")
    show call("DELETE", base & "/" & seg(o.words[1]), admin)
  of "token":
    o.need(2, "tenant token NAME")
    show call("POST", base & "/" & seg(o.words[1]) & "/tokens", admin)
  of "revoke":
    o.need(3, "tenant revoke NAME TOKEN_ID")
    show call("DELETE", base & "/" & seg(o.words[1]) & "/tokens/" & seg(o.words[2]), admin)
  else:
    fail("unknown: pixerver2 tenant " & o.words[0])

proc keyCommand(args: seq[string]): int =
  let o = parse(args, ["--tenant"])
  if o.words.len == 0: fail("usage: pixerver2 key list|set NAME VALUE|remove NAME [--tenant NAME]")
  let admin = credential("PIXERVER_ADMIN_TOKEN", "'pixerver2 key'")
  let tenant = o.get("--tenant", getEnv("PIXERVER_TENANT").strip())
  if tenant.len == 0:
    fail("which tenant? Add --tenant NAME, or set PIXERVER_TENANT")
  let base = "/admin/v1/tenants/" & seg(tenant) & "/keys"
  case o.words[0]
  of "list":
    o.need(1, "key list [--tenant NAME]")
    show call("GET", base, admin)
  of "set":
    o.need(3, "key set NAME VALUE [--tenant NAME]")
    var value: JsonNode
    try:
      value = parseJson(o.words[2])
      if value.kind notin {JObject, JArray}: value = %o.words[2]
    except JsonParsingError, ValueError:
      if o.words[2].strip().startsWith("{") or o.words[2].strip().startsWith("["):
        fail("the value starts like JSON but is not: " & getCurrentExceptionMsg())
      value = %o.words[2]
    show call("PUT", base & "/" & seg(o.words[1]), admin, $(%*{"value": value}))
  of "remove":
    o.need(2, "key remove NAME [--tenant NAME]")
    show call("DELETE", base & "/" & seg(o.words[1]), admin)
  else:
    fail("unknown: pixerver2 key " & o.words[0])

proc secretCommand(args: seq[string]): int =
  let o = parse(args, [])
  if o.words.len == 0: fail("usage: pixerver2 secret set ID [SECRET] | remove ID")
  let token = credential("PIXERVER_TENANT_TOKEN", "'pixerver2 secret'")
  case o.words[0]
  of "set":
    if o.words.len notin 2 .. 3: fail("usage: pixerver2 secret set ID [SECRET]")
    show call("PUT", "/v1/secrets/" & seg(o.words[1]), token,
              if o.words.len == 3: $(%*{"secret": o.words[2]}) else: "")
  of "remove":
    o.need(2, "secret remove ID")
    show call("DELETE", "/v1/secrets/" & seg(o.words[1]), token)
  else:
    fail("unknown: pixerver2 secret " & o.words[0])

proc jobsCommand(args: seq[string]): int =
  let o = parse(args, ["--status", "--prefix", "--limit", "--wait"])
  if o.words.len == 0: fail("usage: pixerver2 jobs list|show|retry|cancel|callback|forget ...")
  let token = credential("PIXERVER_TENANT_TOKEN", "'pixerver2 jobs'")
  case o.words[0]
  of "list":
    o.need(1, "jobs list [--status S] [--prefix P] [--limit N]")
    var query: seq[string]
    for (option, name) in [("--status", "status"), ("--prefix", "uploadIdPrefix"), ("--limit", "limit")]:
      if o.get(option).len > 0: query.add name & "=" & seg(o.get(option))
    show call("GET", "/v1/jobs" & (if query.len > 0: "?" & query.join("&") else: ""), token)
  of "show":
    o.need(2, "jobs show ID [--wait SECONDS]")
    var wait = 0
    if o.get("--wait").len > 0:
      try: wait = parseInt(o.get("--wait"))
      except ValueError: fail("--wait must be a number of seconds")
      if wait notin 0 .. 60: fail("--wait must be between 0 and 60")
    show call("GET", "/v1/jobs/" & seg(o.words[1]) & (if wait > 0: "?wait=" & $wait else: ""), token,
              timeoutMs = (wait + 10) * 1000)
  of "retry", "cancel", "callback":
    o.need(2, "jobs " & o.words[0] & " ID")
    show call("POST", "/v1/jobs/" & seg(o.words[1]) & "/" & o.words[0], token)
  of "forget":
    o.need(2, "jobs forget ID")
    show call("DELETE", "/v1/jobs/" & seg(o.words[1]), token)
  else:
    fail("unknown: pixerver2 jobs " & o.words[0])

proc checkCommand(args: seq[string]): int =
  let o = parse(args, ["--upload-id"], ["--write"])
  o.need(1, "check REQUEST.json [--upload-id ID] [--write]")
  let token = credential("PIXERVER_TENANT_TOKEN", "'pixerver2 check'")
  var request: string
  try:
    request = if o.words[0] == "-": stdin.readAll() else: readFile(o.words[0])
  except IOError, OSError:
    fail("could not read " & o.words[0] & ": " & getCurrentExceptionMsg())
  var query: seq[string]
  if o.get("--upload-id").len > 0: query.add "uploadId=" & seg(o.get("--upload-id"))
  if o.get("--write") == "true": query.add "write=true"
  let reply = call("POST", "/v1/requests/check" & (if query.len > 0: "?" & query.join("&") else: ""),
                   token, request)
  if reply.code != 202:
    return show reply
  # A test picture is on its way through every backend: wait for its report.
  var jobId = ""
  try: jobId = parseJson(reply.body)["jobId"].getStr()
  except JsonParsingError, KeyError, ValueError: return show reply
  var report = call("GET", "/v1/jobs/" & jobId & "?wait=60", token, timeoutMs = 70_000)
  for _ in 1 .. 4: # still trying: storage that answers slowly
    var status = ""
    try: status = parseJson(report.body){"status"}.getStr()
    except JsonParsingError, ValueError: discard
    if report.code != 200 or status in ["succeeded", "partial", "failed"]: break
    report = call("GET", "/v1/jobs/" & jobId & "?wait=60", token, timeoutMs = 70_000)
  result = show report
  if result == 0:
    var status = ""
    try: status = parseJson(report.body){"status"}.getStr()
    except JsonParsingError, ValueError: discard
    if status == "succeeded":
      stderr.writeLine "pixerver2: every write worked. The test files stay in your storage; remove them yourself."
    else:
      stderr.writeLine "pixerver2: not every write worked: see \"failed\" above" &
        (if status notin ["partial", "failed"]: " (the job is still being tried: pixerver2 jobs show " & jobId & ")" else: "")
      result = 1

# ---------------------------------------------------------------------------
# doctor

const DoctorUsage* = """
usage: pixerver2 doctor [--url https://uploads.example.com]

Looks at the setup of this machine and says what is wrong in words: the
settings, the data folder and its free space, the state database, whether the
service answers, and the certificates for outbound HTTPS.

  --url URL   also ask through the public address, as a user would: that
              /health answers, that a header as long as an upload token gets
              through the web server, and that /admin/ is closed
"""

proc publicChecks(url: string; note: proc(level, text: string)) =
  let base = url.strip(chars = {'/'}, leading = false)
  proc ask(path: string; headers: HttpHeaders = nil): tuple[code: int, problem: string] =
    try:
      let policy = NetPolicy(allowPrivate: true) # the operator's own address, wherever it is
      let target = base & path
      let pins = resolvePins(target, resolveDestination(policy, target, "--url"))
      result.code = sendOnce(pins, HttpGet, target, headers, "", 10_000).code
    except CatchableError:
      result.problem = getCurrentExceptionMsg()
  let health = ask("/health")
  if health.problem.len > 0:
    note("FAIL", base & "/health could not be asked: " & health.problem)
    return
  if health.code == 200: note("ok", base & "/health answers")
  else: note("FAIL", base & "/health answers " & $health.code & ": the web server does not pass requests on to the service")
  # An upload token is one header of up to 15 KB.
  let long = ask("/v1/upload-token", newHttpHeaders({"Authorization": "Bearer " & repeat('x', 12_000),
                                                     "X-Pixerver-Tenant": "doctor"}))
  if long.problem.len > 0: note("FAIL", "a request with a long header failed: " & long.problem)
  elif long.code == 401: note("ok", "a header of 12 KB gets through, as upload tokens need")
  else: note("FAIL", "a header of 12 KB is answered with " & $long.code &
    ": the web server refuses large upload tokens. nginx: large_client_header_buffers 4 32k;")
  let admin = ask("/admin/v1/status")
  if admin.problem.len > 0: note("warn", "/admin/ could not be asked: " & admin.problem)
  elif admin.code in [403, 404]: note("ok", "/admin/ is closed from here (" & $admin.code & ")")
  else: note("warn", "/admin/v1/status answers " & $admin.code & " through " & base &
    ": if this machine is not one you allowed, keep /admin/ away from the internet (see deploy/)")

proc runDoctor*(args: seq[string]; settings: string): int =
  var o: Options
  try:
    o = parse(args, ["--url"], ["--help"])
  except ControlError as e:
    stderr.writeLine "pixerver2: " & e.msg & "\n" & DoctorUsage
    return 2
  if o.get("--help") == "true" or o.words.len > 0:
    stdout.write DoctorUsage
    return if o.words.len > 0: 2 else: 0
  var failures = 0
  let note = proc(level, text: string) =
    if level == "FAIL": inc failures
    echo alignLeft(level, 5), text

  note("ok", if settings.len > 0: "settings from " & settings
             else: "no settings file; settings come from the environment and the defaults")
  let dataDir = absolutePath(getEnv("PIXERVER_DATA_DIR", "data"))
  if not dirExists(dataDir):
    note("warn", "the data folder " & dataDir & " does not exist yet; the service creates it (PIXERVER_DATA_DIR)")
  else:
    let probe = dataDir / (".doctor-" & $getCurrentProcessId())
    try:
      writeFile(probe, "x")
      removeFile(probe)
      note("ok", "the data folder " & dataDir & " can be written to")
    except IOError, OSError:
      note("FAIL", "this user cannot write to the data folder " & dataDir &
        ": run doctor as the service's user, or fix its owner (PIXERVER_DATA_DIR)")
    when defined(posix):
      var info: Statvfs
      if statvfs(dataDir.cstring, info) == 0:
        let free = info.f_bavail.int64 * info.f_frsize.int64
        let text = formatSize(free) & " free in the data folder"
        if free < 1024 * 1024 * 1024:
          note("warn", "only " & text & ": waiting uploads, kept originals and stored files all go there")
        else:
          note("ok", text)
  let admin = getEnv("PIXERVER_ADMIN_TOKEN").strip()
  if admin.len == 0:
    note("warn", "PIXERVER_ADMIN_TOKEN is not set: no tenant can be onboarded over the API")
  elif admin.len < 24:
    note("FAIL", "PIXERVER_ADMIN_TOKEN has " & $admin.len & " characters; the service wants 24 or more")
  else:
    note("ok", "PIXERVER_ADMIN_TOKEN is set")
  let dbSetting = getEnv("PIXERVER_STATE_DB").strip()
  if dbSetting.toLowerAscii() in ["off", "none", "memory"]:
    note("warn", "PIXERVER_STATE_DB is off: tenants and waiting jobs are lost with every restart")
  else:
    let db = if dbSetting.len > 0: dbSetting else: dataDir / "pixerver.db"
    if fileExists(db):
      if getFilePermissions(db) * {fpGroupRead, fpGroupWrite, fpOthersRead, fpOthersWrite} != {}:
        note("FAIL", "the state database " & db & " can be read by other users; it holds signing " &
          "secrets and storage credentials: chmod 600 it")
      else:
        note("ok", "the state database " & db & " is there, readable by its owner only")
    else:
      note("warn", "no state database at " & db & " yet; the first start creates it")
  let (trustFile, trustDir) = trustStoreLocation()
  if trustFile.len > 0 or trustDir.len > 0:
    note("ok", "certificates for outbound HTTPS: " & (if trustFile.len > 0: trustFile else: trustDir))
  else:
    note("FAIL", "no certificate authorities were found: S3, Azure and https callbacks will fail. " &
      "Set SSL_CERT_FILE to a CA bundle")

  var running = false
  try:
    let health = call("GET", "/health", "", timeoutMs = 3000)
    running = health.code == 200
    if running: note("ok", "the service answers on " & where())
    else: note("FAIL", "what listens on " & where() & " answers /health with " & $health.code)
  except ControlError as e:
    note("FAIL", e.msg)
  if running and admin.len > 0:
    try:
      let status = call("GET", "/admin/v1/status", admin)
      if status.code == 200:
        let s = parseJson(status.body)
        note("ok", "version " & s{"version"}.getStr() & ", " & $s{"tenants"}.getInt() & " tenants, " &
          $s{"jobs", "pending"}.getInt() & " jobs pending of " & $s{"limits", "maxPendingJobs"}.getInt() &
          ", " & $s{"jobs", "waitingForRetry"}.getInt() & " waiting for a retry")
        if s{"tenants"}.getInt() == 0:
          note("warn", "no tenant yet: 'pixerver2 tenant add NAME' onboards one")
      elif status.code == 401:
        note("FAIL", "the running service has another PIXERVER_ADMIN_TOKEN than this terminal")
      else:
        note("warn", "/admin/v1/status answers " & $status.code)
    except ControlError, JsonParsingError, ValueError:
      note("warn", "the status could not be read: " & getCurrentExceptionMsg())
  if o.get("--url").len > 0:
    publicChecks(o.get("--url"), note)
  echo (if failures == 0: "\nNothing is wrong that doctor can see." else: "\n" & $failures & " to fix.")
  if failures == 0: 0 else: 1

proc runControl*(command: string; args: seq[string]): int =
  if "--help" in args or "-h" in args:
    stdout.write ControlUsage
    return 0
  try:
    case command
    of "status":
      if args.len > 0: fail("usage: pixerver2 status")
      show call("GET", "/admin/v1/status", credential("PIXERVER_ADMIN_TOKEN", "'pixerver2 status'"))
    of "tenant": tenantCommand(args)
    of "key": keyCommand(args)
    of "secret": secretCommand(args)
    of "jobs": jobsCommand(args)
    of "check": checkCommand(args)
    else: fail("unknown command " & command)
  except ControlError as e:
    stderr.writeLine "pixerver2: " & e.msg
    2
