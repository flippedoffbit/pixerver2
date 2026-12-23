## Storage backends.
##
## Only the `directory` backend is implemented so far. Other backend kinds
## are accepted by the spec parser but fail at write time with a clear
## message, which surfaces as a partial failure in the job result.
##
## Directory layout: `<dataDir>/tenants/<tenantId>/<config.path>/<key>`.
## The tenant-supplied `path` and object keys are validated segment by
## segment so a tenant can never write outside its own directory.

import std/[json, os, strutils]

import pixerver2/ids
import pixerver2/spec

type
  StorageError* = object of CatchableError

  StoredObject* = object
    location*: string ## backend-relative location, safe to show to the tenant

const SegmentChars = {'a'..'z', 'A'..'Z', '0'..'9', '_', '-', '.'}

proc safeSegments(path, what: string): seq[string] =
  for segment in path.split('/'):
    if segment.len == 0:
      continue
    if segment == "." or segment == ".." or not segment.allCharsInSet(SegmentChars) or
        segment.len > 128:
      raise newException(StorageError, what & " contains an invalid path segment: '" &
        segment & "'")
    result.add segment

proc directorySubPath(target: BackendTarget): seq[string] =
  if target.config.strip().len == 0:
    return @[]
  var cfg: JsonNode
  try:
    cfg = parseJson(target.config)
  except JsonParsingError, ValueError:
    raise newException(StorageError, "directory backend config is not valid JSON")
  if cfg.kind != JObject:
    raise newException(StorageError, "directory backend config must be a JSON object")
  if cfg.hasKey("path"):
    if cfg["path"].kind != JString:
      raise newException(StorageError, "directory backend config.path must be a string")
    return safeSegments(cfg["path"].getStr(), "directory backend path")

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
    moveFile(tmp, path)
  except OSError, IOError:
    let msg = getCurrentExceptionMsg()
    try: removeFile(tmp)
    except OSError: discard
    raise newException(StorageError, "directory write failed: " & msg)
  StoredObject(location: (sub & keyParts).join("/"))

proc findBackend*(plan: JobPlan; name: string): BackendTarget =
  for target in plan.backends:
    if target.name == name:
      return target
  raise newException(StorageError, "backend '" & name & "' is not defined")

proc store*(plan: JobPlan; backendName, key: string; data: openArray[uint8]): StoredObject =
  ## Writes `data` to the named backend under `key`.
  let target = findBackend(plan, backendName)
  case target.kind
  of backendDirectory:
    storeDirectory(plan, target, key, data)
  of backendHttp, backendS3, backendGcs, backendAzure, backendFtp:
    raise newException(StorageError, "backend type '" & $target.kind &
      "' is not available in this build yet")
