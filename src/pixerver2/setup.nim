## Getting a service going without reading the API first: a settings file,
## `pixerver2 init`, `pixerver2 dev` and `pixerver2 systemd`.

import std/[json, os, osproc, strutils, times]

when defined(posix):
  import std/posix

import pixerver2/ids
import pixerver2/statedb
import pixerver2/tenants
import pixerver2/uploadtoken

const
  SettingsName* = "pixerver2.env"
  SystemSettings* = "/etc/pixerver2.env"

  SampleRequest = """{
  "backends": {"directory": {"configKey": "files"}},
  "resolutions": {
    "thumb": {"width": 256, "height": 256, "fit": "cover"},
    "large": {"width": 1600}
  },
  "conversionJobs": [
    {"type": "webp", "resolutions": ["thumb", "large"],
     "destinationBackends": ["directory"]}
  ]
}
"""

type SetupError* = object of CatchableError

proc fail(msg: string) {.noreturn.} =
  raise newException(SetupError, msg)

# ---------------------------------------------------------------------------
# The settings file

template ownerOnly(body: untyped) =
  ## Files made in `body` are readable by their owner only from the first
  ## byte, not from a chmod after the last.
  when defined(posix):
    let previous = posix.umask(posix.Mode(0o077))
    try: body
    finally: discard posix.umask(previous)
  else:
    body

proc writePrivate(path, content: string) =
  ownerOnly:
    writeFile(path, content)
  setFilePermissions(path, {fpUserRead, fpUserWrite}) # also when it was there before

proc loadSettings*(path: string): int =
  ## Reads NAME=value lines, the format of systemd's EnvironmentFile. A variable
  ## that the environment already has keeps its value. Returns how many were set.
  var text: string
  try:
    text = readFile(path)
  except IOError, OSError:
    fail("could not read the settings file " & path & ": " & getCurrentExceptionMsg())
  var number = 0
  for raw in text.splitLines():
    inc number
    var line = raw.strip()
    if line.len == 0 or line[0] == '#':
      continue
    if line.startsWith("export "):
      line = line[7 .. ^1].strip()
    let eq = line.find('=')
    if eq <= 0 or not line[0 ..< eq].allCharsInSet({'A'..'Z', 'a'..'z', '0'..'9', '_'}):
      fail(path & ", line " & $number & ": expected NAME=value, as in PIXERVER_PORT=8080")
    let name = line[0 ..< eq]
    # Only what the service reads. A file that could set PATH or any other
    # variable would decide which programs this one starts.
    if not (name.startsWith("PIXERVER_") or name in ["SSL_CERT_FILE", "SSL_CERT_DIR", "FCGI_WEB_SERVER_ADDRS"]):
      fail(path & ", line " & $number & ": " & name & " is not a setting of pixerver2; " &
        "the file takes PIXERVER_* names, SSL_CERT_FILE, SSL_CERT_DIR and FCGI_WEB_SERVER_ADDRS")
    var value = line[eq + 1 .. ^1].strip()
    if value.len >= 2 and value[0] in {'"', '\''} and value[^1] == value[0]:
      value = value[1 ..< value.high]
    if not existsEnv(name):
      putEnv(name, value)
      inc result

proc findSettings*(args: var seq[string]): string =
  ## The file to read: `--config FILE` before the command, PIXERVER_CONFIG,
  ## pixerver2.env in the current folder, or /etc/pixerver2.env when this user
  ## can read it. "" when there is none.
  if args.len >= 1 and args[0].startsWith("--config="):
    result = args[0][9 .. ^1]
    args.delete(0)
  elif args.len >= 2 and args[0] == "--config":
    result = args[1]
    args.delete(0)
    args.delete(0)
  elif args.len == 1 and args[0] == "--config":
    fail("--config needs a file")
  if result.len == 0:
    result = getEnv("PIXERVER_CONFIG").strip()
  if result.len > 0:
    return
  if fileExists(SettingsName):
    return absolutePath(SettingsName)
  try:
    if fileExists(SystemSettings):
      discard readFile(SystemSettings)
      return SystemSettings
  except IOError, OSError:
    discard # the service's file, readable by root only

# ---------------------------------------------------------------------------
# init

type
  Initialized* = object
    dir*, settings*, database*, tenant*: string
    adminToken*, tenantToken*, secret*: string
    port*: int

proc sampleClaims*(): JsonNode = parseJson(SampleRequest)

proc initialize*(dir, tenant: string; port: int): Initialized =
  ## A folder with settings, a state database with one tenant that stores into
  ## the folder itself, and a request to start from.
  if not isValidTenantId(tenant):
    fail("'" & tenant & "' cannot be a tenant's name: use lower case letters, digits and -")
  if port notin 1 .. 65535:
    fail("--port must be between 1 and 65535")
  result.dir = absolutePath(dir)
  result.settings = result.dir / SettingsName
  result.tenant = tenant
  result.port = port
  let dataDir = result.dir / "data"
  result.database = dataDir / "pixerver.db"
  if fileExists(result.settings):
    fail(result.settings & " is there already: this folder was set up before. Start it with " &
      "'pixerver2' in that folder, or choose another with --dir")
  if fileExists(result.database):
    fail(result.database & " is there already; choose another folder with --dir")
  result.adminToken = randomToken(24)
  result.secret = newSecret()

  let store = newTenantStore()
  discard store.addTenant(tenant)
  let entry = store.getTenant(tenant)
  result.tenantToken = store.issueToken(entry).token
  entry.setSecret("main", result.secret)
  entry.setKey("files", $(%*{"path": "images"}))

  try:
    createDir(dataDir)
    let db = openStateDb(result.database)
    try:
      db.transaction:
        db.saveTenant(entry.id, entry.allowedHosts, $entry.limits.toJson(), entry.suspended)
        for id in entry.tokenIds(): db.saveTenantToken(entry.id, id, entry.tokenHashOf(id))
        db.saveSecret(entry.id, "main", result.secret)
        db.saveKey(entry.id, "files", $(%*{"path": "images"}))
    finally:
      db.close()
    let settings = [
      "# Settings of pixerver2, read when it starts in this folder or with",
      "# --config. Each is explained in docs/configuration.md. Keep this file to",
      "# yourself: the tokens in it open the service.",
      "",
      "PIXERVER_HOST=127.0.0.1",
      "PIXERVER_PORT=" & $port,
      "PIXERVER_DATA_DIR=" & dataDir,
      "",
      "# You, the operator: onboards tenants, and what 'pixerver2 tenant' uses.",
      "PIXERVER_ADMIN_TOKEN=" & result.adminToken,
      "",
      "# The tenant '" & tenant & "' that 'pixerver2 init' made. Its backend needs these",
      "# two; here they let 'pixerver2 token' and 'pixerver2 jobs' work on this machine.",
      "PIXERVER_TENANT=" & tenant,
      "PIXERVER_TENANT_TOKEN=" & result.tenantToken,
      "PIXERVER_SIGNING_SECRET=" & result.secret,
      ""].join("\n")
    writePrivate(result.settings, settings)
    if not fileExists(result.dir / "request.json"):
      writeFile(result.dir / "request.json", SampleRequest)
  except IOError, OSError, StateDbError:
    fail("could not set up " & result.dir & ": " & getCurrentExceptionMsg())

proc uploadLines*(tenant: string; port: int; token, id: string): string =
  let api = "http://127.0.0.1:" & $port
  "  curl " & api & "/v1/jobs -H \"X-Pixerver-Tenant: " & tenant & "\" \\\n" &
  "       -H \"Authorization: Bearer " & token & "\" -F file=@photo.jpg\n" &
  "  pixerver2 jobs show " & id & " --wait 30\n"

const InitUsage* = """
usage: pixerver2 init [--dir DIR] [--tenant NAME] [--port N]

Sets up a folder to run the service from: its settings (pixerver2.env, with a
new admin token), a state database with one tenant that stores into the folder,
a signing secret, and request.json to start from.

  --dir DIR       the folder (default: the current one)
  --tenant NAME   the tenant's name (default: main)
  --port N        the port to listen on (default: 8080)
"""

proc runInit*(args: seq[string]): int =
  var dir = "."
  var tenant = "main"
  var port = 8080
  var i = 0
  while i < args.len:
    let arg = args[i]
    inc i
    if arg in ["--help", "-h"]:
      stdout.write InitUsage
      return 0
    var name = arg
    var value = ""
    let eq = arg.find('=')
    if arg.startsWith("--") and eq > 0:
      name = arg[0 ..< eq]
      value = arg[eq + 1 .. ^1]
    elif name in ["--dir", "--tenant", "--port"]:
      if i >= args.len:
        stderr.writeLine name & " needs a value"
        return 2
      value = args[i]
      inc i
    case name
    of "--dir": dir = value
    of "--tenant": tenant = value
    of "--port":
      try: port = parseInt(value)
      except ValueError: port = 0
    else:
      stderr.writeLine "unknown option " & arg & "\n" & InitUsage
      return 2
  var made: Initialized
  try:
    made = initialize(dir, tenant, port)
  except SetupError as e:
    stderr.writeLine "pixerver2 init: " & e.msg
    return 2
  let inDir = if absolutePath(dir) == getCurrentDir(): "" else: "cd " & quoteShell(made.dir) & " && "
  echo "Set up ", made.dir
  echo "  ", SettingsName, "    settings, with the admin token; readable by you only"
  echo "  data/            the state database, and what the tenant '", made.tenant, "' stores"
  echo "  request.json     what to make of an upload: change it to your needs"
  echo ""
  echo "For the backend of '", made.tenant, "', also kept in ", SettingsName, ":"
  echo "  tenant token     ", made.tenantToken
  echo "  signing secret   ", made.secret
  echo ""
  echo "Start it:"
  echo "  ", inDir, "pixerver2"
  echo "Then, in another terminal in that folder, upload a picture:"
  echo "  TOKEN=$(pixerver2 token --id first-upload request.json)"
  stdout.write uploadLines(made.tenant, made.port, "$TOKEN", "first-upload")
  echo "The files appear in data/tenants/", made.tenant, "/images/first-upload/."
  echo "As a service that starts with the machine: pixerver2 systemd --help"
  0

# ---------------------------------------------------------------------------
# dev

const DevDir* = "pixerver2-dev"

proc prepareDev*(): string =
  ## Makes sure ./pixerver2-dev is set up, reads its settings and returns what
  ## to print once the service listens: an upload that works as it is.
  let dir = absolutePath(DevDir)
  if not fileExists(dir / SettingsName):
    discard initialize(dir, "dev", 8080)
  # This folder's settings, also over what the environment says: it is a try-out.
  for name in ["PIXERVER_HOST", "PIXERVER_PORT", "PIXERVER_DATA_DIR", "PIXERVER_ADMIN_TOKEN",
               "PIXERVER_TENANT", "PIXERVER_TENANT_TOKEN", "PIXERVER_SIGNING_SECRET",
               "PIXERVER_SOCKET", "PIXERVER_PROTOCOL", "PIXERVER_STATE_DB", "PIXERVER_TENANTS_FILE"]:
    delEnv(name)
  discard loadSettings(dir / SettingsName)
  putEnv("PIXERVER_CONFIG", dir / SettingsName)
  let tenant = getEnv("PIXERVER_TENANT")
  let id = "try-" & randomToken(4)
  var claims = sampleClaims()
  claims["jti"] = %id
  claims["exp"] = %(getTime().toUnix() + 3600)
  let token = signUploadToken(getEnv("PIXERVER_SIGNING_SECRET"), claims)
  var port = 8080
  try: port = parseInt(getEnv("PIXERVER_PORT", "8080"))
  except ValueError: discard
  "\nTry it: everything is in " & dir & ", remove the folder to start over.\n" &
  "Upload a picture of yours from another terminal (this token works once, for an hour):\n\n" &
  uploadLines(tenant, port, token, id).replace("pixerver2 jobs show",
    "pixerver2 --config " & quoteShell(dir / SettingsName) & " jobs show") &
  "\nThe files appear in " & dir / "data" / "tenants" / tenant / "images" / id & "/.\n" &
  "Another token: cd " & quoteShell(dir) & " && pixerver2 token request.json\n"

# ---------------------------------------------------------------------------
# update

const
  Installer = staticRead("../../docs/install.sh")
  UpdateUsage* = """
usage: pixerver2 update [--version X.Y.Z] [--from ARCHIVE]

Replaces this program with the latest release: downloads it for this machine,
checks it against the release's checksums and puts it where this one is. It
runs the installer that this program carries, so it needs sh, curl and tar.
A service that runs keeps the old program until it is restarted.

  --version X.Y.Z   that release, not the latest
  --from ARCHIVE    a release archive that is on this machine already
"""

proc runUpdate*(args: seq[string]): int =
  var version, archive: string
  var i = 0
  while i < args.len:
    if args[i] in ["--version", "--from"] and i + 1 < args.len:
      if args[i] == "--version": version = args[i + 1] else: archive = args[i + 1]
      inc i, 2
    else:
      stdout.write UpdateUsage
      return if args[i] in ["--help", "-h"]: 0 else: 2
  let program = getAppFilename()
  let (dir, _, _) = splitFile(program)
  if lastPathPart(dir) != "bin" or extractFilename(program) != "pixerver2":
    stderr.writeLine "pixerver2 update: this program is " & program & ", not in a folder named bin " &
      "under the name pixerver2, so it was not installed by the installer. Replace it the way you got it."
    return 2
  let shell = findExe("sh")
  if shell.len == 0:
    stderr.writeLine "pixerver2 update: there is no sh on this machine; download the release yourself: " &
      "https://github.com/flippedoffbit/pixerver2/releases/latest"
    return 2
  putEnv("PIXERVER_PREFIX", parentDir(dir))
  putEnv("PIXERVER_NO_SERVICE", "1")
  putEnv("PIXERVER_NO_MODIFY_PATH", "1")
  if version.len > 0: putEnv("PIXERVER_VERSION", version)
  if archive.len > 0: putEnv("PIXERVER_INSTALL_FROM", absolutePath(archive))
  # The script travels as an argument, so the terminal stays the installer's.
  let p = startProcess(shell, args = ["-c", Installer, "pixerver2-update"], options = {poParentStreams})
  result = p.waitForExit()
  p.close()

# ---------------------------------------------------------------------------
# backup

const BackupUsage* = """
usage: pixerver2 backup FILE

Writes a copy of the state database to FILE while the service runs: tenants,
their tokens, signing secrets and storage keys, job reports and the queue. The
copy is one consistent moment. Uploads that wait for their job are not in it.

To restore, stop the service and put the file in place of the state database
(pixerver.db in the data folder, or PIXERVER_STATE_DB).
"""

proc runBackup*(args: seq[string]): int =
  if args.len != 1 or args[0].startsWith("-"):
    stdout.write BackupUsage
    return if args == @["--help"] or args == @["-h"]: 0 else: 2
  let target = absolutePath(args[0])
  let setting = getEnv("PIXERVER_STATE_DB").strip()
  if setting.toLowerAscii() in ["off", "none", "memory"]:
    stderr.writeLine "pixerver2 backup: PIXERVER_STATE_DB is off, so there is no database to copy"
    return 2
  let source = if setting.len > 0: setting
               else: absolutePath(getEnv("PIXERVER_DATA_DIR", "data")) / "pixerver.db"
  if not fileExists(source):
    stderr.writeLine "pixerver2 backup: there is no state database at " & source &
      "; set PIXERVER_DATA_DIR or PIXERVER_STATE_DB as the service has them, or use --config"
    return 2
  if fileExists(target) or dirExists(target):
    stderr.writeLine "pixerver2 backup: " & target & " is there already; name a new file"
    return 2
  try:
    let db = openStateDb(source)
    try:
      ownerOnly:
        db.exec("VACUUM INTO '" & target.replace("'", "''") & "'")
    finally:
      db.close()
    setFilePermissions(target, {fpUserRead, fpUserWrite})
    echo "Copied ", source, " to ", target, " (", formatSize(getFileSize(target)),
      ", readable by you only: it holds signing secrets and storage credentials)."
    0
  except StateDbError, IOError, OSError:
    discard tryRemoveFile(target)
    stderr.writeLine "pixerver2 backup: " & getCurrentExceptionMsg()
    1

# ---------------------------------------------------------------------------
# systemd

const SystemdUsage* = """
usage: pixerver2 systemd [options] > /etc/systemd/system/pixerver2.service

Prints a systemd unit for this program. The steps to install it are in the
comment at its top.

  --bin PATH      the program to start (default: this one)
  --user NAME     the user and group it runs as (default: pixerver)
  --env FILE      the settings file, readable by root only (default: /etc/pixerver2.env)
  --socket        listen on /run/pixerver2/pixerver2.sock, mode 660, and not on a port
  --fastcgi       speak FastCGI to the web server
"""

proc systemdUnit*(bin, user, envFile: string; socket, fastcgi: bool): string =
  let listen =
    if socket: @["Environment=PIXERVER_SOCKET=/run/pixerver2/pixerver2.sock",
                 "Environment=PIXERVER_SOCKET_MODE=660"]
    else: @["Environment=PIXERVER_HOST=127.0.0.1",
            "# For a Unix socket in place of the port: pixerver2 systemd --socket"]
  let protocol =
    if fastcgi: @["Environment=PIXERVER_PROTOCOL=fastcgi"]
    else: @["# For FastCGI in place of HTTP: pixerver2 systemd --fastcgi"]
  # The same settings belong in the settings file: the service gets them either
  # way, but 'pixerver2 tenant add', 'doctor' and the other commands read only
  # that file, and would look for the service on the default port otherwise.
  var inFile = @["#     PIXERVER_ADMIN_TOKEN=...     24 characters or more: openssl rand -hex 24",
                 "#     PIXERVER_DATA_DIR=/var/lib/pixerver2"]
  for line in listen & protocol:
    if line.startsWith("Environment="):
      inFile.add "#     " & line["Environment=".len .. ^1]
  let lines = @[
    "# pixerver2 as a systemd service, for a web server on the same machine.",
    "# Written by 'pixerver2 systemd'; run that again in place of editing this.",
    "#",
    "#   install -m 755 pixerver2 " & bin,
    "#   useradd --system --user-group --shell /usr/sbin/nologin " & user,
    "#   install -m 600 /dev/null " & envFile & "     # and put into it:"] & inFile & @[
    "#   " & bin & " systemd > /etc/systemd/system/pixerver2.service",
    "#   systemctl daemon-reload && systemctl enable --now pixerver2",
    "#",
    "# Checked with systemd-analyze verify; see docs/deploying.md for what was run.",
    "",
    "[Unit]",
    "Description=pixerver2 image upload pipeline",
    "Documentation=https://flippedoffbit.github.io/pixerver2/deploying.html",
    "After=network-online.target",
    "Wants=network-online.target",
    "",
    "[Service]",
    "User=" & user,
    "Group=" & user,
    "# PIXERVER_ADMIN_TOKEN and other settings that are secret, readable by root only.",
    "EnvironmentFile=" & envFile,
    "Environment=PIXERVER_DATA_DIR=/var/lib/pixerver2"] & listen & protocol & @[
    "ExecStart=" & bin,
    "Restart=on-failure",
    "RestartSec=2",
    "# /var/lib/pixerver2 and /run/pixerver2, owned by the service's user.",
    "StateDirectory=pixerver2",
    "RuntimeDirectory=pixerver2",
    "# Stored files are readable by the web server; the database and kept",
    "# originals get stricter permissions from the service itself.",
    "UMask=0022",
    "LimitNOFILE=65536",
    "",
    "NoNewPrivileges=true",
    "ProtectSystem=strict",
    "ProtectHome=true",
    "PrivateTmp=true",
    "ProtectKernelTunables=true",
    "ProtectKernelModules=true",
    "ProtectControlGroups=true",
    "RestrictSUIDSGID=true",
    "LockPersonality=true",
    "CapabilityBoundingSet=",
    "AmbientCapabilities=",
    "",
    "[Install]",
    "WantedBy=multi-user.target"]
  lines.join("\n") & "\n"

proc runSystemd*(args: seq[string]): int =
  var bin = getAppFilename()
  var user = "pixerver"
  var envFile = SystemSettings
  var socket, fastcgi = false
  var i = 0
  while i < args.len:
    let arg = args[i]
    inc i
    var name = arg
    var value = ""
    let eq = arg.find('=')
    if arg.startsWith("--") and eq > 0:
      name = arg[0 ..< eq]
      value = arg[eq + 1 .. ^1]
    elif name in ["--bin", "--user", "--env"]:
      if i >= args.len:
        stderr.writeLine name & " needs a value"
        return 2
      value = args[i]
      inc i
    case name
    of "--help", "-h":
      stdout.write SystemdUsage
      return 0
    of "--bin": bin = value
    of "--user": user = value
    of "--env": envFile = value
    of "--socket": socket = true
    of "--fastcgi": fastcgi = true
    else:
      stderr.writeLine "unknown option " & arg & "\n" & SystemdUsage
      return 2
  # A unit file takes these as they are: no spaces, no line breaks.
  for (what, value) in [("--bin", bin), ("--env", envFile)]:
    if not value.startsWith("/") or not value.allCharsInSet({'!'..'~'} - {'"', '\'', '\\', '%', '$'}):
      stderr.writeLine what & " must be an absolute path without spaces or quotes, not '" & value & "'"
      return 2
  if user.len notin 1 .. 32 or not user.allCharsInSet({'a'..'z', '0'..'9', '_', '-'}):
    stderr.writeLine "--user must be a user name of lower case letters, digits, _ and -"
    return 2
  stdout.write systemdUnit(bin, user, envFile, socket, fastcgi)
  0
