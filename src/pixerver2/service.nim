## Service entry point configured from environment variables.
##
##   PIXERVER_HOST                 listen address (default 0.0.0.0)
##   PIXERVER_PORT                 listen port (default 8080)
##   PIXERVER_SOCKET               listen on this Unix socket instead
##   PIXERVER_SOCKET_MODE          its permissions (default 600; 660 lets the
##                                 group of a web server connect)
##   PIXERVER_PROTOCOL             "http" (default) or "fastcgi", for a web
##                                 server in front. Started with a listening
##                                 socket as standard input, as FastCGI process
##                                 managers do, it serves FastCGI on that.
##   FCGI_WEB_SERVER_ADDRS         addresses that may connect with FastCGI over
##                                 TCP, separated by commas (default: any)
##   PIXERVER_DATA_DIR             root for the directory backend (default ./data)
##   PIXERVER_ADMIN_TOKEN          the operator's token; enables the admin API,
##                                 which onboards tenants
##   PIXERVER_WORKERS              processing threads (default: CPU count)
##   PIXERVER_MAX_UPLOAD_MB        largest accepted upload (default 100)
##   PIXERVER_MAX_PENDING_JOBS     queued + running jobs before 503 (default 1000)
##   PIXERVER_MAX_PENDING_PER_TENANT  the same for one tenant (default: half of it)
##   PIXERVER_MAX_IMAGE_MEGAPIXELS    largest image that is decoded (default 128)
##   PIXERVER_JOB_RETENTION_DAYS   days finished jobs stay pollable (default 1)
##   PIXERVER_KEEP_ORIGINALS       "false": keep uploads only when a request asks
##   PIXERVER_JOB_RETRY_MIN        minutes before each retry of failed writes
##                                 (default "1,5,30"; "off" for none)
##   PIXERVER_TENANTS_FILE         JSON file seeding tenants and keys at startup
##                                 (see tenants.loadTenants)
##   PIXERVER_STATE_DB             SQLite file holding tenants, keys and job
##                                 records (default <data dir>/pixerver.db;
##                                 "off" keeps everything in memory). The
##                                 tenants file only seeds an empty database.
##   PIXERVER_ALLOW_PRIVATE_NETWORKS  "true" lets callbacks and network backends
##                                 reach loopback/private addresses (default false)
##   PIXERVER_LOG_FORMAT           "json": one JSON object per log line
##
## All of them can stand in a settings file (see setup.findSettings); the
## environment wins.
##
## Subcommands:
##
##   pixerver2 [serve]       run the service
##   pixerver2 init|dev|systemd|backup|update   set it up (setup.nim)
##   pixerver2 status|tenant|key|secret|jobs|check|doctor
##                           manage the running service (control.nim)
##   pixerver2 convert ...   convert files without a server (see cli.nim)
##   pixerver2 token ...     sign an upload token, as a tenant's backend does
##   pixerver2 formats       list the image formats of this build
##   pixerver2 hardware      try the experimental hardware encoders
##   pixerver2 healthcheck   exit 0 when GET /health answers 200 on PIXERVER_PORT
##                           or PIXERVER_SOCKET, in PIXERVER_PROTOCOL
##                           (for container images without a shell or curl)
##   pixerver2 version       print the version
##   pixerver2 help          list the subcommands

import std/[asyncdispatch, cpuinfo, json, nativesockets, net, os, strutils, times]
when defined(posix):
  import std/posix

const NimblePkgVersion {.strdefine.} = "dev"
const Version* = NimblePkgVersion

import pixerver2/api
import pixerver2/cli
import pixerver2/control
import pixerver2/fastcgi
from pixerver2/imagecodecs/avif import tryHardware
from pixerver2/imagecodecs/common import MaxDecodePixels, decodePixelLimit, decodeLimitNote
from pixerver2/imagecodecs import checkCodecSettings
import pixerver2/imagecodecs/hardware
from pixerver2/imagecodecs/heif import HeicSupported
import pixerver2/jobs
import pixerver2/logging
import pixerver2/server
import pixerver2/setup
import pixerver2/statedb
import pixerver2/tenants
import pixerver2/tokencli

const Usage = """
usage: pixerver2 [--config FILE] COMMAND

Getting started
  init                  set a folder up: settings, a first tenant, a request to start from
  dev                   try it: sets ./pixerver2-dev up, starts, and prints an upload that works
  systemd               print a systemd unit for this program

Running
  serve                 run the service (the default); settings are PIXERVER_* variables,
                        from the environment or a settings file
  healthcheck           exit 0 when the service of this machine is healthy
  doctor                look at this setup and say what is wrong, in words
  backup FILE           copy the state database while the service runs
  update                replace this program with the latest release
  status                version, queue and limits of the running service
  tenant, key           the operator's: onboard tenants, set their storage keys
  secret, jobs, check   a tenant's: signing secrets, its jobs, check a request
                        ('pixerver2 tenant --help' lists all of these)

Without a service
  convert IN OUT...     convert image files (--help lists the options)
  token REQUEST.json    sign an upload token (--help lists the options)
  formats               the image formats this build reads and writes
  hardware              try the experimental hardware encoders
  version

The settings file is --config FILE, else $PIXERVER_CONFIG, else pixerver2.env in
the current folder, else /etc/pixerver2.env. The environment wins over it.
"""

proc envInt(name: string; default: int): int =
  let raw = getEnv(name).strip()
  if raw.len == 0:
    return default
  try:
    parseInt(raw)
  except ValueError:
    quit(name & " must be a whole number, not '" & raw & "'", 2)

proc envIntIn(name: string; default: int; allowed: Slice[int]): int =
  result = envInt(name, default)
  if result notin allowed:
    quit(name & " must be between " & $allowed.a & " and " & $allowed.b, 2)

proc protocolSetting(): string =
  result = getEnv("PIXERVER_PROTOCOL").strip().toLowerAscii()
  if result notin ["", "http", "fastcgi"]:
    quit("PIXERVER_PROTOCOL must be http or fastcgi", 2)

proc healthcheck(): int =
  ## Asks the running service the way a web server or client would.
  let path = getEnv("PIXERVER_SOCKET").strip()
  var sock: Socket
  try:
    if path.len > 0:
      when defined(posix):
        sock = newSocket(Domain.AF_UNIX, SockType.SOCK_STREAM, nativesockets.IPPROTO_NONE)
        sock.connectUnix(path)
      else:
        return 1
    else:
      sock = newSocket()
      sock.connect("127.0.0.1", Port(envIntIn("PIXERVER_PORT", 8080, 1 .. 65535)), timeout = 2000)
    if protocolSetting() == "fastcgi":
      return if sock.fastcgiCall("GET", "/health", timeoutMs = 2000).code == 200: 0 else: 1
    sock.send("GET /health HTTP/1.0\r\nHost: localhost\r\n\r\n")
    let status = sock.recv(12, timeout = 2000)
    return if status.startsWith("HTTP/1.") and status.endsWith(" 200"): 0 else: 1
  except CatchableError:
    return 1
  finally:
    if sock != nil: sock.close()

when defined(posix):
  var stopRequested {.volatile.}: bool

  proc onTerminate(sig: cint) {.noconv.} =
    # As PID 1 in a container, signals without a handler are ignored, so
    # `docker stop` would wait for its timeout and then SIGKILL. Every
    # database change is its own transaction, so ending here loses nothing.
    if stopRequested or sig == SIGALRM:
      exitnow(0)
    stopRequested = true
    discard alarm(3) # in case the event loop does not get to it

  proc stopOnRequest(manager: JobManager) {.async.} =
    while not stopRequested:
      await sleepAsync(50)
    manager.noteCleanStop()
    exitnow(0)

proc runService*() =
  var args = commandLineParams()
  var settings = ""
  var afterStart = ""
  try:
    settings = findSettings(args)
    let command = if args.len > 0: args[0] else: "serve"
    let rest = if args.len > 1: args[1 .. ^1] else: @[]
    # These explain or set things up: they must work before any settings do.
    case command
    of "help", "--help", "-h":
      stdout.write Usage
      quit(0)
    of "version", "--version":
      echo "pixerver2 ", Version
      quit(0)
    of "init":
      quit(runInit(rest))
    of "systemd":
      quit(runSystemd(rest))
    of "dev":
      if rest.len > 0: quit("usage: pixerver2 dev", 2)
      afterStart = prepareDev()
      settings = getEnv("PIXERVER_CONFIG")
    of "convert", "formats", "hardware", "update":
      # They neither run nor talk to a service. A settings file that happens to
      # lie in the folder where someone converts a picture has no say in them.
      settings = ""
    else:
      if settings.len > 0:
        discard loadSettings(settings)
    case command
    of "healthcheck":
      quit(healthcheck())
    of "convert":
      quit(runConvert(rest))
    of "token":
      quit(runToken(rest))
    of "formats":
      printFormats()
      quit(0)
    of "hardware":
      quit(if tryHardware(): 0 else: 1)
    of "status", "tenant", "key", "secret", "jobs", "check":
      quit(runControl(command, rest))
    of "doctor":
      quit(runDoctor(rest, settings))
    of "backup":
      quit(runBackup(rest))
    of "update":
      quit(runUpdate(rest))
    of "serve", "dev":
      if command == "serve" and rest.len > 0:
        quit("pixerver2 serve takes no arguments; settings are PIXERVER_* variables\n" & Usage, 2)
    else:
      quit("unknown command: " & command & "\n" & Usage, 2)
  except SetupError as e:
    quit("pixerver2: " & e.msg, 2)
  try:
    setLogFormat(getEnv("PIXERVER_LOG_FORMAT"))
  except ValueError as e:
    quit(e.msg, 2)
  if settings.len > 0:
    logInfo("settings from ", settings)

  when defined(posix):
    discard signal(SIGTERM, onTerminate)
    discard signal(SIGINT, onTerminate)
    discard signal(SIGALRM, onTerminate)

  let host = getEnv("PIXERVER_HOST", "0.0.0.0")
  let port = envIntIn("PIXERVER_PORT", 8080, 1 .. 65535)
  let dataDir = absolutePath(getEnv("PIXERVER_DATA_DIR", "data"))
  let adminToken = getEnv("PIXERVER_ADMIN_TOKEN").strip()
  let workers = envIntIn("PIXERVER_WORKERS", max(1, countProcessors()), 1 .. 1024)
  let maxUpload = envIntIn("PIXERVER_MAX_UPLOAD_MB", 100, 1 .. 65_536) * 1024 * 1024
  let maxPending = envIntIn("PIXERVER_MAX_PENDING_JOBS", 1000, 1 .. 10_000_000)
  # The setting in minutes is older and still works.
  let retention = initDuration(minutes = envIntIn("PIXERVER_JOB_RETENTION_MIN",
    envIntIn("PIXERVER_JOB_RETENTION_DAYS", 1, 0 .. 36_500) * 1440, 0 .. 36_500 * 1440))
  let retries = getEnv("PIXERVER_JOB_RETRY_MIN", "1,5,30").strip()
  var retryDelays: seq[Duration]
  if retries.toLowerAscii() notin ["", "off", "none", "0"]:
    for part in retries.split(','):
      try:
        let minutes = parseInt(part.strip())
        if minutes notin 0 .. 10_080: raise newException(ValueError, "")
        retryDelays.add initDuration(minutes = minutes)
      except ValueError:
        quit("PIXERVER_JOB_RETRY_MIN must be minutes separated by commas, such as 1,5,30, or off", 2)
  let allowPrivate = getEnv("PIXERVER_ALLOW_PRIVATE_NETWORKS").strip().toLowerAscii() in
    ["1", "true", "yes"]

  if adminToken.len == 0:
    logWarning("PIXERVER_ADMIN_TOKEN is not set; the admin API is disabled")
  elif adminToken.len < 24:
    quit("PIXERVER_ADMIN_TOKEN must be at least 24 characters", 2)

  try:
    checkCodecSettings()
    if hardwareEncoder() != hwNone:
      logInfo("hardware encoder ", hardwareEncoder(), " (experimental, untested)")
  except ValueError as e:
    quit(e.msg, 2)

  createDir(dataDir)
  let megapixels = envInt("PIXERVER_MAX_IMAGE_MEGAPIXELS", 128)
  if megapixels notin 1 .. MaxDecodePixels div 1_000_000:
    quit("PIXERVER_MAX_IMAGE_MEGAPIXELS must be between 1 and " & $(MaxDecodePixels div 1_000_000), 2)
  decodePixelLimit = megapixels * 1_000_000
  decodeLimitNote = "; the operator can set PIXERVER_MAX_IMAGE_MEGAPIXELS, up to " &
    $(MaxDecodePixels div 1_000_000)
  let manager = newJobManager(workers, retention, maxPending)
  manager.maxPendingPerTenant = envIntIn("PIXERVER_MAX_PENDING_PER_TENANT",
    max(1, manager.maxPendingPerTenant), 1 .. 10_000_000)
  manager.retryDelays = retryDelays
  let app = newApp(manager, dataDir, adminToken, maxUpload, allowPrivate)
  app.version = Version
  app.keepOriginals = getEnv("PIXERVER_KEEP_ORIGINALS").strip().toLowerAscii() notin
    ["0", "false", "no", "off"]
  if allowPrivate:
    logWarning("outbound requests may reach private networks (PIXERVER_ALLOW_PRIVATE_NETWORKS)")
  let tenantsFile = getEnv("PIXERVER_TENANTS_FILE").strip()
  let dbSetting = getEnv("PIXERVER_STATE_DB").strip()
  if dbSetting.toLowerAscii() notin ["off", "none", "memory"]:
    let path = if dbSetting.len > 0: dbSetting else: dataDir / "pixerver.db"
    try:
      app.db = openStateDb(path)
      if not app.db.lockQueue():
        quit("another pixerver2 is using " & path & "; run one service per state database", 2)
      manager.db = app.db
      if app.db.tenantCount() > 0:
        let count = app.tenants.loadTenants(app.db.loadTenantDocument())
        logInfo("restored ", count, " tenants from ", path)
      elif tenantsFile.len > 0:
        let doc = parseFile(tenantsFile)
        let count = app.tenants.loadTenants(doc)
        for id in app.tenants.tenantIds():
          app.persistTenant(app.tenants.getTenant(id))
        logInfo("seeded ", count, " tenants from ", tenantsFile, " into ", path)
      let jobs = app.restoreJobs()
      if jobs > 0:
        logInfo("restored ", jobs, " job records, ", manager.pendingJobs, " to run now, ", manager.waitingJobs, " waiting for a retry")
    except CatchableError as e:
      quit("could not use the state database " & path & ": " & e.msg, 2)
  elif tenantsFile.len > 0:
    try:
      let count = app.tenants.loadTenants(parseFile(tenantsFile))
      logInfo("loaded ", count, " tenants from ", tenantsFile)
    except CatchableError as e:
      quit("could not load PIXERVER_TENANTS_FILE: " & e.msg, 2)
  # Leave room for multipart framing and the JSON spec on top of the file.
  let s = newServer(port = port, host = host, maxBodySize = maxUpload + 2 * 1024 * 1024,
                    unixPath = getEnv("PIXERVER_SOCKET").strip())
  s.bodyLimitNote = " (PIXERVER_MAX_UPLOAD_MB)"
  # Only an upload is large, and its route sets its own limit once the token is
  # checked. Every other request, with or without a credential, is small.
  s.defaultBodyLimit = 1024 * 1024
  let protocol = protocolSetting()
  s.fastcgi = protocol == "fastcgi"
  if listeningSocket(0):
    # A FastCGI process manager, such as spawn-fcgi, opened the socket.
    s.inheritedFd = 0
    s.fastcgi = protocol != "http"
  let mode = getEnv("PIXERVER_SOCKET_MODE", "600").strip()
  try:
    s.unixMode = fromOct[int](mode)
    if mode.len notin 3 .. 4 or s.unixMode notin 0o600 .. 0o777 or (s.unixMode and 0o111) != 0:
      raise newException(ValueError, "")
  except ValueError:
    quit("PIXERVER_SOCKET_MODE must be permissions such as 600 or 660", 2)
  if s.fastcgi:
    for address in getEnv("FCGI_WEB_SERVER_ADDRS").split(','):
      if address.strip().len > 0:
        s.allowedPeers.add address.strip()
  mountApi(s, app)
  logInfo(workers, " workers, data in ", dataDir,
    (if HeicSupported: "" else: ", built without HEIC input"))
  if afterStart.len > 0:
    echo afterStart
  when defined(posix):
    asyncCheck stopOnRequest(manager)
  try:
    waitFor s.start()
  except OSError as e:
    quit("pixerver2: " & e.msg, 1)
