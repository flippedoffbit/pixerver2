## FTP, FTPS and SFTP backends (libcurl, with libssh2 for SFTP).
##
## ftp config (JSON):
##   host           required
##   port           default 21 (990 for implicit TLS)
##   tls            "explicit" (default: AUTH TLS, encrypted control and data
##                  connections), "implicit" (ftps://) or "none" (plain FTP,
##                  credentials in clear text; must be chosen explicitly)
##   path           directory relative to the login directory; created as needed
##   publicBaseUrl  optional reported location base
##   timeoutSeconds default 120
##
## sftp config (JSON):
##   host, port (default 22), path (relative to the home directory, or
##   absolute when it starts with "/"),
##   publicBaseUrl, timeoutSeconds, and
##   hostKeySha256  required: the server's host key fingerprint as printed by
##                  `ssh-keygen -lf` ("SHA256:..."), so a man in the middle is
##                  refused
##
## credentials: {"username": "...", "password": "..."}; for sftp also
## {"username": "...", "privateKey": "-----BEGIN OPENSSH PRIVATE KEY-----...",
##  "passphrase": "..."} (OpenSSH or PEM; RSA, ECDSA or Ed25519)
##
## Uploads go to a temporary name and are renamed into place, so readers
## never see partial files. Passive mode only; the address in the server's
## PASV reply is ignored (no FTP bounce).

import std/[json, os, strutils]

import pixerver2/curl
import pixerver2/ids
import pixerver2/netpolicy
import pixerver2/secretfile
import pixerver2/spec
import pixerver2/backends/common

type
  FtpTls* = enum
    ftpTlsExplicit = "explicit"
    ftpTlsImplicit = "implicit"
    ftpTlsNone = "none"

  FtpConfig* = object
    sftp*: bool
    host*: string
    port*: int
    tls*: FtpTls
    path*: seq[string]
    absolute*: bool ## sftp: path starts at the filesystem root
    publicBaseUrl*: string
    timeoutMs*: int
    hostKeySha256*: string
    username*, password*: string
    privateKey*, passphrase*: string

proc parseFtp*(target: BackendTarget): FtpConfig =
  let what = "backend '" & target.name & "' config"
  let cfg = parseObject(target.config, what)
  result.sftp = target.kind == backendSftp
  result.host = cfg.str("host", what, required = true).strip().toLowerAscii()
  if result.host.len > 253 or
      not result.host.allCharsInSet({'a'..'z', '0'..'9', '-', '.', ':'}):
    raise newException(StorageError, what & ".host is not a valid host name or address")
  if not result.sftp:
    try:
      result.tls = parseEnum[FtpTls](cfg.str("tls", what, "explicit").toLowerAscii())
    except ValueError:
      raise newException(StorageError, what & ".tls must be explicit, implicit or none")
  let defaultPort =
    if result.sftp: 22
    elif result.tls == ftpTlsImplicit: 990
    else: 21
  result.port = defaultPort
  if cfg.hasKey("port"):
    if cfg["port"].kind != JInt or cfg["port"].getInt() notin 1 .. 65535:
      raise newException(StorageError, what & ".port must be 1-65535")
    result.port = cfg["port"].getInt()
  let rawPath = cfg.str("path", what)
  result.path = safeSegments(rawPath, what & ".path")
  result.absolute = result.sftp and rawPath.startsWith("/")
  if cfg.hasKey("publicBaseUrl"):
    result.publicBaseUrl = baseUrl(cfg.str("publicBaseUrl", what), what & ".publicBaseUrl")
  result.timeoutMs = 120_000
  if cfg.hasKey("timeoutSeconds"):
    if cfg["timeoutSeconds"].kind != JInt or cfg["timeoutSeconds"].getInt() notin 1 .. 3600:
      raise newException(StorageError, what & ".timeoutSeconds must be 1-3600")
    result.timeoutMs = cfg["timeoutSeconds"].getInt() * 1000
  if result.sftp:
    var fp = cfg.str("hostKeySha256", what, required = true).strip()
    if fp.toLowerAscii().startsWith("sha256:"):
      fp = fp[7 .. ^1]
    fp = fp.strip(leading = false, chars = {'='})
    if fp.len != 43 or not fp.allCharsInSet({'A'..'Z', 'a'..'z', '0'..'9', '+', '/'}):
      raise newException(StorageError, what &
        ".hostKeySha256 must be an SSH SHA256 fingerprint like \"SHA256:...\" (ssh-keygen -lf)")
    result.hostKeySha256 = fp

  let cwhat = "backend '" & target.name & "' credentials"
  let creds = parseObject(target.credentials, cwhat)
  result.username = creds.str("username", cwhat, required = true)
  result.password = creds.str("password", cwhat)
  result.privateKey = creds.str("privateKey", cwhat)
  result.passphrase = creds.str("passphrase", cwhat)
  if result.privateKey.len > 0:
    if not result.sftp:
      raise newException(StorageError, cwhat & ".privateKey is only used by sftp backends")
    if "PRIVATE KEY-----" notin result.privateKey or result.privateKey.len > 16384:
      raise newException(StorageError, cwhat & ".privateKey must be a PEM or OpenSSH private key")
    if not result.privateKey.endsWith("\n"):
      result.privateKey.add "\n"

proc scheme(cfg: FtpConfig): string =
  if cfg.sftp: "sftp"
  elif cfg.tls == ftpTlsImplicit: "ftps"
  else: "ftp"

proc hostPart(cfg: FtpConfig): string =
  (if ':' in cfg.host: "[" & cfg.host & "]" else: cfg.host) & ":" & $cfg.port

proc serverUrl*(cfg: FtpConfig): string =
  ## Base URL used for policy checks (no path).
  cfg.scheme() & "://" & cfg.hostPart() & "/"

proc remoteParts(cfg: FtpConfig; key: string): seq[string] =
  result = cfg.path & safeSegments(key, "object key")
  if result.len == cfg.path.len:
    raise newException(StorageError, "object key is empty")

proc encodePath(parts: openArray[string]): string =
  var encoded: seq[string]
  for p in parts:
    encoded.add uriEncode(p)
  encoded.join("/")

proc putFtp*(policy: NetPolicy; target: BackendTarget; key: string;
             data: openArray[uint8]): StoredObject =
  let cfg = parseFtp(target)
  let what = "backend '" & target.name & "'"
  let parts = remoteParts(cfg, key)
  let dirParts = parts[0 ..< ^1]
  let name = parts[^1]
  let base = serverUrl(cfg)
  let pins = resolvePins(base, resolveDestination(policy, base, what,
                                                  ["ftp", "ftps", "sftp"]))
  var lastError = ""
  for attempt in 1 .. 3:
    if attempt > 1:
      sleep(500 * (attempt - 1) * (attempt - 1))
    let tmpName = "." & name & ".part-" & randomToken(6)
    # FTP paths are relative to the login directory; SFTP's "/~/" is the
    # home directory. Quote commands run after the upload, in the target
    # directory for FTP and relative to the home directory for SFTP.
    let dirUrl =
      if cfg.sftp and not cfg.absolute: "/~/" & encodePath(dirParts)
      else: "/" & encodePath(dirParts)
    let url = cfg.scheme() & "://" & cfg.hostPart() & dirUrl &
              (if dirParts.len > 0: "/" else: "") & uriEncode(tmpName)
    let rename =
      if cfg.sftp:
        let dir = (if cfg.absolute: "/" else: "") &
                  (if dirParts.len > 0: dirParts.join("/") & "/" else: "")
        # Most servers refuse to rename onto a file that is there, as after an
        # attempt whose answer was lost or a job that runs again: it goes first.
        @["*rm \"" & dir & name & "\"",
          "rename \"" & dir & tmpName & "\" \"" & dir & name & "\""]
      else:
        @["RNFR " & tmpName, "RNTO " & name]
    let removeTmp =
      if cfg.sftp:
        let dir = (if cfg.absolute: "/" else: "") &
                  (if dirParts.len > 0: dirParts.join("/") & "/" else: "")
        "*rm \"" & dir & tmpName & "\""
      else:
        "*DELE " & tmpName
    proc transfer(url: string; quote: seq[string]; bytes: pointer; len: int; upload: bool) =
      var e: Easy
      proc run(e: var Easy; keyPath: string) =
        if keyPath.len > 0:
          e.setStr(CURLOPT_SSH_PRIVATE_KEYFILE, keyPath)
          e.setStr(CURLOPT_SSH_PUBLIC_KEYFILE, "") # derive it from the private key
          if cfg.passphrase.len > 0:
            e.setStr(CURLOPT_KEYPASSWD, cfg.passphrase)
        e.perform()
      try:
        e.init()
        e.setStr(CURLOPT_URL, url)
        e.setStr(CURLOPT_PROTOCOLS_STR, cfg.scheme())
        e.setList(CURLOPT_RESOLVE, pins)
        e.setLong(CURLOPT_TIMEOUT_MS, cfg.timeoutMs)
        e.setLong(CURLOPT_CONNECTTIMEOUT_MS, min(cfg.timeoutMs, 15_000))
        e.setStr(CURLOPT_USERNAME, cfg.username)
        e.setStr(CURLOPT_PASSWORD, cfg.password)
        e.setLong(CURLOPT_FTP_CREATE_MISSING_DIRS, CURLFTP_CREATE_DIR_RETRY.int)
        if cfg.sftp:
          e.setStr(CURLOPT_SSH_HOST_PUBLIC_KEY_SHA256, cfg.hostKeySha256)
          e.setLong(CURLOPT_SSH_AUTH_TYPES,
            if cfg.privateKey.len > 0: CURLSSH_AUTH_PUBLICKEY.int
            else: int(CURLSSH_AUTH_PASSWORD or CURLSSH_AUTH_KEYBOARD))
        else:
          e.setLong(CURLOPT_FTP_SKIP_PASV_IP, 1)
          if cfg.tls != ftpTlsNone:
            e.useTrustStore()
            if cfg.tls == ftpTlsExplicit:
              e.setLong(CURLOPT_USE_SSL, CURLUSESSL_ALL.int)
              e.setLong(CURLOPT_FTPSSLAUTH, CURLFTPAUTH_TLS.int) # RFC 4217 "AUTH TLS"
        e.setList(CURLOPT_POSTQUOTE, quote)
        if not upload:
          e.setLong(CURLOPT_NOBODY, 1)
        elif len > 0:
          e.setUpload(cast[ptr UncheckedArray[char]](bytes).toOpenArray(0, len - 1))
        else:
          e.setUpload(newString(0).toOpenArray(0, -1))
        if cfg.privateKey.len > 0:
          withSecretFile(cfg.privateKey, keyPath):
            e.run(keyPath)
        else:
          e.run("")
      finally:
        e.close()
    try:
      transfer(url, rename, (if data.len > 0: unsafeAddr data[0] else: nil), data.len, true)
      let location =
        if cfg.publicBaseUrl.len > 0:
          cfg.publicBaseUrl & "/" & encodePath(parts[cfg.path.len .. ^1])
        else:
          cfg.scheme() & "://" & cfg.hostPart() &
            (if cfg.sftp and not cfg.absolute: "/~/" else: "/") & encodePath(parts)
      return StoredObject(location: location)
    except CurlError as err:
      lastError = what & " upload failed: " & err.msg
      # Login, TLS and host key failures will not fix themselves.
      let hopeless = err.code in [9, 35, 51, 60, 64, 67]
      if not hopeless and err.code notin [6, 7]: # the server was reached
        # What arrived under the temporary name is of no use to anyone.
        try: transfer(cfg.scheme() & "://" & cfg.hostPart() & dirUrl & "/", @[removeTmp], nil, 0, false)
        except CurlError: discard
      if hopeless:
        break
  raise newException(StorageError, lastError)
