## Storage dispatch.
##
## Backends:
##   directory  local disk under <dataDir>/tenants/<tenant>/<config.path>;
##              config.publicBaseUrl is the address a web server gives that
##              tenant folder, so that reports name each file's URL
##   http       PUT/POST to a tenant endpoint        (backends/http.nim)
##   s3, gcs    S3 API with SigV4                    (backends/s3.nim)
##   azure      Azure Blob Put Blob                  (backends/azure.nim)
##   ftp, sftp  FTP / FTPS / SFTP via libcurl         (backends/ftp.nim)
##
## Network backends go through the outbound network policy and never follow
## redirects. The directory backend validates every path segment so a
## tenant can never write outside its own directory.

import std/[json, os, strutils]
when defined(posix):
  import std/posix

import pixerver2/ids
import pixerver2/netpolicy
import pixerver2/spec
import pixerver2/backends/[common, http, s3, azure, ftp]

export common

proc directorySubPath(target: BackendTarget): seq[string] =
  let cfg = parseObject(target.config, "directory backend config", required = false)
  if cfg.hasKey("path"):
    if cfg["path"].kind != JString:
      raise newException(StorageError, "directory backend config.path must be a string")
    return safeSegments(cfg["path"].getStr(), "directory backend path")

proc directoryPublicBase(target: BackendTarget): string =
  let cfg = parseObject(target.config, "directory backend config", required = false)
  if cfg.hasKey("publicBaseUrl"):
    if cfg["publicBaseUrl"].kind != JString:
      raise newException(StorageError, "directory backend config.publicBaseUrl must be a string")
    return baseUrl(cfg["publicBaseUrl"].getStr(), "directory backend config.publicBaseUrl")

proc reason(): string =
  ## Why a file could not be written, without the path on this server: the
  ## message goes into the tenant's report.
  let e = getCurrentException()
  if e of OSError: osErrorMsg(OSErrorCode((ref OSError)(e).errorCode))
  else: "the file could not be written"

proc flush(path: string) =
  ## Returns when the file or directory would survive a power cut. The job is
  ## reported as stored right after, and its upload is deleted.
  when defined(posix):
    let fd = posix.open(cstring(path), O_RDONLY or O_CLOEXEC)
    if fd < 0: raiseOSError(osLastError())
    let failed = fsync(fd) != 0 and errno != EINVAL # EINVAL: not supported here
    let error = osLastError()
    discard posix.close(fd)
    if failed: raiseOSError(error)

proc storeDirectory(plan: JobPlan; target: BackendTarget; key: string;
                    data: openArray[uint8]): StoredObject =
  let sub = directorySubPath(target)
  let keyParts = safeSegments(key, "object key")
  if keyParts.len == 0:
    raise newException(StorageError, "object key is empty")
  var path = plan.dataDir / "tenants" / plan.tenantId
  for part in sub & keyParts:
    path = path / part
  let dir = parentDir(path)
  # Write to a temporary sibling, then rename: readers never see a partial
  # file and no second copy of the data is written.
  let tmp = dir / ("." & extractFilename(path) & ".tmp-" & randomToken(8))
  try:
    createDir(dir)
    writeFile(tmp, data)
    flush(tmp)
    moveFile(tmp, path)
    flush(dir)
  except OSError, IOError:
    let msg = reason()
    try: removeFile(tmp)
    except OSError: discard
    raise newException(StorageError, "directory write failed: " & msg)
  let relative = (sub & keyParts).join("/")
  let base = directoryPublicBase(target)
  StoredObject(location: if base.len > 0: base & "/" & uriEncode(relative, keepSlash = true)
                         else: relative)

const PrivateFolder* = "private"
  ## Reported as the backend of originals the service keeps itself. They are
  ## never put next to the outputs unasked: whoever sees the address of an
  ## output could guess the original's, and photos often contain a location.

proc originalsDir(dataDir, tenantId: string): string = dataDir / "originals" / tenantId

proc keepOriginal*(plan: JobPlan; data: openArray[uint8]; uploadPath, extension: string): StoredObject =
  ## Keeps the upload in the private folder. A saved upload only gets a second
  ## name there, so nothing is written twice.
  let dir = originalsDir(plan.dataDir, plan.tenantId)
  let path = dir / (plan.jobId & "." & extension)
  try:
    createDir(dir)
    setFilePermissions(plan.dataDir / "originals", {fpUserRead, fpUserWrite, fpUserExec})
    if not fileExists(path): # else kept before a restart
      var linked = false
      if uploadPath.len > 0:
        try:
          createHardlink(uploadPath, path)
          linked = true
        except OSError: discard # another volume, or no links there
      if not linked:
        let tmp = dir / (".tmp-" & randomToken(8))
        try:
          writeFile(tmp, data)
          flush(tmp)
          moveFile(tmp, path)
        except OSError, IOError:
          discard tryRemoveFile(tmp)
          raise
      flush(dir)
  except OSError, IOError:
    raise newException(StorageError, "could not keep the original: " & reason())
  StoredObject(location: "originals/" & plan.tenantId & "/" & extractFilename(path))

proc policyFor*(plan: JobPlan): NetPolicy =
  NetPolicy(allowPrivate: plan.allowPrivateNetworks, allowedHosts: plan.allowedHosts)

proc findBackend*(plan: JobPlan; name: string): BackendTarget =
  for target in plan.backends:
    if target.name == name:
      return target
  raise newException(StorageError, "backend '" & name & "' is not defined")

proc validateBackends*(plan: JobPlan) =
  ## Parses every backend's config and credentials and checks endpoint URLs
  ## against the tenant's host allowlist, so mistakes are reported when the
  ## job is submitted rather than when it runs. Raises `StorageError` or
  ## `NetPolicyError`.
  let policy = policyFor(plan)
  for target in plan.backends:
    let what = "backend '" & target.name & "'"
    case target.kind
    of backendDirectory:
      discard directorySubPath(target)
      discard directoryPublicBase(target)
    of backendHttp:
      let cfg = parseHttpBackend(target)
      checkUrlShape(policy, objectUrl(cfg, "x"), what & " url")
    of backendS3, backendGcs:
      for url in endpointUrls(parseS3(target)):
        checkUrlShape(policy, url, what & " endpoint")
    of backendAzure:
      checkUrlShape(policy, parseAzure(target).endpoint, what & " endpoint")
    of backendFtp, backendSftp:
      checkUrlShape(policy, serverUrl(parseFtp(target)), what & " host",
                    ["ftp", "ftps", "sftp"])

proc store*(plan: JobPlan; backendName, key: string; data: openArray[uint8];
            contentType: string): StoredObject =
  ## Writes `data` to the named backend under `key`.
  let target = findBackend(plan, backendName)
  case target.kind
  of backendDirectory:
    storeDirectory(plan, target, key, data)
  of backendHttp:
    putHttp(policyFor(plan), target, key, data, contentType)
  of backendS3, backendGcs:
    putS3(policyFor(plan), target, key, data, contentType)
  of backendAzure:
    putAzure(policyFor(plan), target, key, data, contentType)
  of backendFtp, backendSftp:
    putFtp(policyFor(plan), target, key, data)
