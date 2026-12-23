## Service entry point configured from environment variables.
##
##   PIXERVER_HOST                 listen address (default 0.0.0.0)
##   PIXERVER_PORT                 listen port (default 8080)
##   PIXERVER_DATA_DIR             root for the directory backend (default ./data)
##   PIXERVER_ADMIN_TOKEN          enables the admin API when set
##   PIXERVER_WORKERS              processing threads (default: CPU count)
##   PIXERVER_MAX_UPLOAD_MB        largest accepted upload (default 100)
##   PIXERVER_MAX_PENDING_JOBS     queued + running jobs before 503 (default 1000)
##   PIXERVER_JOB_RETENTION_MIN    minutes finished jobs stay pollable (default 1440)

import std/[asyncdispatch, cpuinfo, os, strutils, times]

import pixerver2/api
import pixerver2/jobs
import pixerver2/server

proc envInt(name: string; default: int): int =
  let raw = getEnv(name).strip()
  if raw.len == 0:
    return default
  try:
    parseInt(raw)
  except ValueError:
    quit("invalid integer in " & name & ": " & raw, 2)

proc runService*() =
  let host = getEnv("PIXERVER_HOST", "0.0.0.0")
  let port = envInt("PIXERVER_PORT", 8080)
  let dataDir = absolutePath(getEnv("PIXERVER_DATA_DIR", "data"))
  let adminToken = getEnv("PIXERVER_ADMIN_TOKEN").strip()
  let workers = envInt("PIXERVER_WORKERS", max(1, countProcessors()))
  let maxUpload = envInt("PIXERVER_MAX_UPLOAD_MB", 100) * 1024 * 1024
  let maxPending = envInt("PIXERVER_MAX_PENDING_JOBS", 1000)
  let retention = initDuration(minutes = envInt("PIXERVER_JOB_RETENTION_MIN", 1440))

  if adminToken.len == 0:
    echo "warning: PIXERVER_ADMIN_TOKEN is not set; the admin API is disabled"
  elif adminToken.len < 24:
    quit("PIXERVER_ADMIN_TOKEN must be at least 24 characters", 2)

  createDir(dataDir)
  let manager = newJobManager(workers, retention, maxPending)
  let app = newApp(manager, dataDir, adminToken, maxUpload)
  # Leave room for multipart framing and the JSON spec on top of the file.
  let s = newServer(port = port, host = host, maxBodySize = maxUpload + 2 * 1024 * 1024)
  mountApi(s, app)
  echo "pixerver2: ", workers, " workers, data in ", dataDir
  waitFor s.start()
