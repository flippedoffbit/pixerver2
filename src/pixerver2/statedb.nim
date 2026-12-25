## Durable state in the vendored SQLite: tenants, their keys, job records (so
## polling survives a restart) and the job queue (so the work does too).
##
## The in-memory `TenantStore` and job table stay the fast path; this is
## the copy they are restored from. Only the server thread uses the
## connection. WAL mode with synchronous=NORMAL: each change is one small
## transaction that writes only the rows it touches.

import std/[json, os, tables, times]
import pixerver2/crypto
when defined(posix):
  import std/posix

const sqlitePrefix {.strdefine: "pixerverSqlitePrefix".} =
  currentSourcePath().parentDir().parentDir().parentDir() / "build" / "vendor" / "sqlite-prefix"
{.passC: "-I" & sqlitePrefix / "include".}
# libsqlite3.a is linked from config.nims.

type
  Sqlite3 {.importc: "sqlite3", header: "<sqlite3.h>", incompleteStruct.} = object
  Stmt {.importc: "sqlite3_stmt", header: "<sqlite3.h>", incompleteStruct.} = object
  Destructor = proc (p: pointer) {.cdecl.}

const
  SQLITE_OK = 0.cint
  SQLITE_ROW = 100.cint
  SQLITE_DONE = 101.cint
  SQLITE_OPEN_READWRITE = 0x02.cint
  SQLITE_OPEN_CREATE = 0x04.cint
  SQLITE_OPEN_NOMUTEX = 0x8000.cint

let SQLITE_TRANSIENT = cast[Destructor](-1)

proc sqlite3_open_v2(name: cstring; db: var ptr Sqlite3; flags: cint; vfs: cstring): cint
  {.importc, header: "<sqlite3.h>".}
proc sqlite3_close_v2(db: ptr Sqlite3): cint {.importc, header: "<sqlite3.h>".}
proc sqlite3_errmsg(db: ptr Sqlite3): cstring {.importc, header: "<sqlite3.h>".}
proc sqlite3_exec(db: ptr Sqlite3; sql: cstring; cb: pointer; arg: pointer;
                  err: ptr cstring): cint {.importc, header: "<sqlite3.h>".}
proc sqlite3_busy_timeout(db: ptr Sqlite3; ms: cint): cint {.importc, header: "<sqlite3.h>".}
proc sqlite3_prepare_v2(db: ptr Sqlite3; sql: cstring; n: cint; stmt: var ptr Stmt;
                        tail: pointer): cint {.importc, header: "<sqlite3.h>".}
proc sqlite3_bind_text(s: ptr Stmt; i: cint; v: cstring; n: cint; d: Destructor): cint
  {.importc, header: "<sqlite3.h>".}
proc sqlite3_bind_blob(s: ptr Stmt; i: cint; v: pointer; n: cint; d: Destructor): cint
  {.importc, header: "<sqlite3.h>".}
proc sqlite3_bind_int64(s: ptr Stmt; i: cint; v: int64): cint {.importc, header: "<sqlite3.h>".}
proc sqlite3_step(s: ptr Stmt): cint {.importc, header: "<sqlite3.h>".}
proc sqlite3_finalize(s: ptr Stmt): cint {.importc, header: "<sqlite3.h>".}
proc sqlite3_column_bytes(s: ptr Stmt; i: cint): cint {.importc, header: "<sqlite3.h>".}
proc sqlite3_column_blob(s: ptr Stmt; i: cint): pointer {.importc, header: "<sqlite3.h>".}
proc sqlite3_column_int64(s: ptr Stmt; i: cint): int64 {.importc, header: "<sqlite3.h>".}
proc sqlite3_libversion(): cstring {.importc, header: "<sqlite3.h>".}

type
  StateDbError* = object of CatchableError

  StateDb* = ref object
    db: ptr Sqlite3
    path*: string

  Value = object
    case isInt: bool
    of true: i: int64
    of false: s: string

proc sqliteVersion*(): string = $sqlite3_libversion()

proc v(s: string): Value = Value(isInt: false, s: s)
proc v(i: int64): Value = Value(isInt: true, i: i)

proc fail(d: StateDb; what: string) {.noreturn.} =
  raise newException(StateDbError, what & ": " & $sqlite3_errmsg(d.db))

proc exec*(d: StateDb; sql: string) =
  if sqlite3_exec(d.db, sql.cstring, nil, nil, nil) != SQLITE_OK:
    d.fail("sqlite")

proc prepare(d: StateDb; sql: string; args: openArray[Value]): ptr Stmt =
  if sqlite3_prepare_v2(d.db, sql.cstring, sql.len.cint, result, nil) != SQLITE_OK:
    d.fail("prepare")
  for i, a in args:
    let rc =
      if a.isInt: sqlite3_bind_int64(result, cint(i + 1), a.i)
      else: sqlite3_bind_blob(result, cint(i + 1),
                              (if a.s.len > 0: cast[pointer](unsafeAddr a.s[0])
                               else: cast[pointer](cstring"")),
                              a.s.len.cint, SQLITE_TRANSIENT)
    if rc != SQLITE_OK:
      discard sqlite3_finalize(result)
      d.fail("bind")

proc run(d: StateDb; sql: string; args: varargs[Value]) =
  let s = d.prepare(sql, args)
  let rc = sqlite3_step(s)
  discard sqlite3_finalize(s)
  if rc != SQLITE_DONE and rc != SQLITE_ROW:
    d.fail("sqlite")

proc text(s: ptr Stmt; i: int): string =
  let n = sqlite3_column_bytes(s, i.cint)
  let p = sqlite3_column_blob(s, i.cint)
  result = newString(n)
  if n > 0:
    copyMem(addr result[0], p, n)

iterator rows(d: StateDb; sql: string; args: varargs[Value]): ptr Stmt =
  let s = d.prepare(sql, args)
  try:
    while true:
      let rc = sqlite3_step(s)
      if rc == SQLITE_ROW:
        yield s
      elif rc == SQLITE_DONE:
        break
      else:
        d.fail("sqlite")
  finally:
    discard sqlite3_finalize(s)

template transaction*(d: StateDb; body: untyped) =
  d.exec("BEGIN IMMEDIATE")
  try:
    body
    d.exec("COMMIT")
  except CatchableError as e:
    discard sqlite3_exec(d.db, "ROLLBACK", nil, nil, nil)
    raise e

const SchemaVersion = 5

proc openStateDb*(path: string): StateDb =
  ## Opens (creating if needed) the state database at `path`.
  let dir = parentDir(path)
  if dir.len > 0:
    createDir(dir)
  result = StateDb(path: path)
  if sqlite3_open_v2(path.cstring, result.db,
                     SQLITE_OPEN_READWRITE or SQLITE_OPEN_CREATE or SQLITE_OPEN_NOMUTEX,
                     nil) != SQLITE_OK:
    let msg = if result.db != nil: $sqlite3_errmsg(result.db) else: "out of memory"
    if result.db != nil: discard sqlite3_close_v2(result.db)
    raise newException(StateDbError, "could not open " & path & ": " & msg)
  when defined(posix):
    # Signing secrets and credentials live here.
    try: setFilePermissions(path, {fpUserRead, fpUserWrite})
    except OSError: discard
  discard sqlite3_busy_timeout(result.db, 5000)
  result.exec("PRAGMA journal_mode=WAL")
  result.exec("PRAGMA synchronous=NORMAL")
  result.exec("PRAGMA foreign_keys=ON")
  result.exec("PRAGMA temp_store=MEMORY") # a scratch image has no /tmp
  var version = 0
  for row in result.rows("PRAGMA user_version"):
    version = sqlite3_column_int64(row, 0).int
  if version > SchemaVersion:
    raise newException(StateDbError, path & " was written by a newer pixerver2 (schema " &
                       $version & ")")
  if version < 1:
    result.transaction:
      result.exec("""
        CREATE TABLE IF NOT EXISTS tenants (
          id TEXT PRIMARY KEY,
          token TEXT NOT NULL UNIQUE,
          allowed_hosts TEXT NOT NULL DEFAULT '[]'
        ) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS tenant_keys (
          tenant_id TEXT NOT NULL REFERENCES tenants(id) ON DELETE CASCADE,
          name TEXT NOT NULL,
          value BLOB NOT NULL,
          PRIMARY KEY (tenant_id, name)
        ) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS jobs (
          id TEXT PRIMARY KEY,
          tenant_id TEXT NOT NULL,
          finished_at INTEGER,          -- unix ms; NULL while queued/running
          record TEXT NOT NULL          -- public JSON view
        ) WITHOUT ROWID;
        CREATE INDEX IF NOT EXISTS jobs_finished ON jobs(finished_at);
        PRAGMA user_version = 1;
      """)
  if version < 2:
    result.transaction:
      # What is needed to run a job again or to send its callback. The upload
      # is a file, see `uploadPath`.
      result.exec("""
        CREATE TABLE IF NOT EXISTS queue (
          job_id TEXT PRIMARY KEY,
          request TEXT NOT NULL,        -- the client's JSON; names keys, holds no secrets
          hint TEXT NOT NULL,           -- type of the upload
          bytes INTEGER NOT NULL,       -- size of the upload
          starts INTEGER NOT NULL DEFAULT 0,
          restarts INTEGER NOT NULL DEFAULT 0
        ) WITHOUT ROWID;
        PRAGMA user_version = 2;
      """)
  if version < 3:
    result.transaction:
      result.exec("""
        -- Retries. Times are Unix milliseconds; next_attempt_at is 0 unless
        -- the job is waiting for one.
        ALTER TABLE queue ADD COLUMN attempts INTEGER NOT NULL DEFAULT 0;
        ALTER TABLE queue ADD COLUMN last_attempt_at INTEGER NOT NULL DEFAULT 0;
        ALTER TABLE queue ADD COLUMN next_attempt_at INTEGER NOT NULL DEFAULT 0;
        PRAGMA user_version = 3;
      """)
  if version < 4:
    result.transaction:
      result.exec("""
        -- Tenant tokens, by their SHA-256 only.
        CREATE TABLE IF NOT EXISTS tenant_tokens (
          tenant_id TEXT NOT NULL REFERENCES tenants(id) ON DELETE CASCADE,
          id TEXT NOT NULL,
          hash TEXT NOT NULL UNIQUE,
          PRIMARY KEY (tenant_id, id)
        ) WITHOUT ROWID;
        -- Signing secrets of upload tokens. Checking a signature needs the
        -- secret itself.
        CREATE TABLE IF NOT EXISTS tenant_secrets (
          tenant_id TEXT NOT NULL REFERENCES tenants(id) ON DELETE CASCADE,
          id TEXT NOT NULL,
          secret BLOB NOT NULL,
          PRIMARY KEY (tenant_id, id)
        ) WITHOUT ROWID;
        -- Upload tokens that were used, until they expire (Unix seconds).
        CREATE TABLE IF NOT EXISTS upload_tokens (
          tenant_id TEXT NOT NULL,
          token_id TEXT NOT NULL,
          job_id TEXT NOT NULL,
          expires_at INTEGER NOT NULL,
          PRIMARY KEY (tenant_id, token_id)
        ) WITHOUT ROWID;
        ALTER TABLE tenants ADD COLUMN limits TEXT NOT NULL DEFAULT '{}';
      """)
      # Tokens used to be kept as they are. The column stays, because a column
      # that is UNIQUE cannot be dropped, and holds the tenant's name instead.
      var old: seq[(string, string)]
      for row in result.rows("SELECT id, token FROM tenants WHERE token != id"):
        old.add (row.text(0), row.text(1))
      for (id, token) in old:
        let hash = toHex(sha256(token))
        result.run("INSERT OR IGNORE INTO tenant_tokens(tenant_id, id, hash) VALUES (?1, ?2, ?3)",
                   v(id), v(hash[0 .. 7]), v(hash))
      result.exec("UPDATE tenants SET token = id; PRAGMA user_version = 4;")
  if version < 5:
    result.transaction:
      result.exec("""
        -- Set by the operator: the tenant's users cannot upload.
        ALTER TABLE tenants ADD COLUMN suspended INTEGER NOT NULL DEFAULT 0;
        PRAGMA user_version = 5;
      """)

proc close*(d: StateDb) =
  if d != nil and d.db != nil:
    discard sqlite3_close_v2(d.db)
    d.db = nil

# ---------------------------------------------------------------------------
# Tenants

proc saveTenant*(d: StateDb; id: string; allowedHosts: seq[string]; limits = "{}";
                  suspended = false) =
  d.run("""INSERT INTO tenants(id, token, allowed_hosts, limits, suspended) VALUES (?1, ?1, ?2, ?3, ?4)
           ON CONFLICT(id) DO UPDATE SET allowed_hosts = ?2, limits = ?3, suspended = ?4""",
        v(id), v($(%allowedHosts)), v(limits), v(suspended.int64))

proc saveTenantToken*(d: StateDb; tenantId, tokenId, hash: string) =
  d.run("""INSERT INTO tenant_tokens(tenant_id, id, hash) VALUES (?1, ?2, ?3)
           ON CONFLICT(tenant_id, id) DO UPDATE SET hash = ?3""", v(tenantId), v(tokenId), v(hash))

proc deleteTenantToken*(d: StateDb; tenantId, tokenId: string) =
  d.run("DELETE FROM tenant_tokens WHERE tenant_id = ?1 AND id = ?2", v(tenantId), v(tokenId))

proc saveSecret*(d: StateDb; tenantId, id, secret: string) =
  d.run("""INSERT INTO tenant_secrets(tenant_id, id, secret) VALUES (?1, ?2, ?3)
           ON CONFLICT(tenant_id, id) DO UPDATE SET secret = ?3""", v(tenantId), v(id), v(secret))

proc deleteSecret*(d: StateDb; tenantId, id: string) =
  d.run("DELETE FROM tenant_secrets WHERE tenant_id = ?1 AND id = ?2", v(tenantId), v(id))

proc deleteTenant*(d: StateDb; id: string) =
  ## With its jobs and upload ids: a later tenant of the same name must not
  ## find them. Uploads that still wait are files; the job manager removes them.
  d.transaction:
    d.run("DELETE FROM queue WHERE job_id IN (SELECT id FROM jobs WHERE tenant_id = ?1)", v(id))
    d.run("DELETE FROM jobs WHERE tenant_id = ?1", v(id))
    d.run("DELETE FROM upload_tokens WHERE tenant_id = ?1", v(id))
    d.run("DELETE FROM tenants WHERE id = ?1", v(id))

proc saveKey*(d: StateDb; tenantId, name, value: string) =
  d.run("""INSERT INTO tenant_keys(tenant_id, name, value) VALUES (?1, ?2, ?3)
           ON CONFLICT(tenant_id, name) DO UPDATE SET value = ?3""",
        v(tenantId), v(name), v(value))

proc deleteKey*(d: StateDb; tenantId, name: string) =
  d.run("DELETE FROM tenant_keys WHERE tenant_id = ?1 AND name = ?2", v(tenantId), v(name))

proc tenantCount*(d: StateDb): int =
  for row in d.rows("SELECT count(*) FROM tenants"):
    result = sqlite3_column_int64(row, 0).int

proc loadTenantDocument*(d: StateDb): JsonNode =
  ## Everything, in the shape `tenants.loadTenants` validates and loads.
  var tenants = newJObject()
  for row in d.rows("SELECT id, allowed_hosts, limits, suspended FROM tenants ORDER BY id"):
    var hosts = newJArray()
    var limits = newJObject()
    try:
      hosts = parseJson(row.text(1))
      limits = parseJson(row.text(2))
    except JsonParsingError:
      discard
    tenants[row.text(0)] = %*{"allowedHosts": hosts, "limits": limits, "tokenHashes": {},
                              "secrets": {}, "keys": {},
                              "suspended": sqlite3_column_int64(row, 3) != 0}
  for row in d.rows("SELECT tenant_id, id, hash FROM tenant_tokens ORDER BY tenant_id, id"):
    if tenants.hasKey(row.text(0)):
      tenants[row.text(0)]["tokenHashes"][row.text(1)] = %row.text(2)
  for row in d.rows("SELECT tenant_id, id, secret FROM tenant_secrets ORDER BY tenant_id, id"):
    if tenants.hasKey(row.text(0)):
      tenants[row.text(0)]["secrets"][row.text(1)] = %row.text(2)
  for row in d.rows("SELECT tenant_id, name, value FROM tenant_keys ORDER BY tenant_id, name"):
    let id = row.text(0)
    if tenants.hasKey(id):
      tenants[id]["keys"][row.text(1)] = %row.text(2)
  %*{"tenants": tenants}

# ---------------------------------------------------------------------------
# Jobs

proc saveJob*(d: StateDb; id, tenantId: string; finishedAtMs: int64; record: string) =
  ## `finishedAtMs` 0 means still queued or running.
  # In one statement: a stop between two would leave a waiting job that looks
  # finished long ago, and the next start would delete it as old.
  d.run("""INSERT INTO jobs(id, tenant_id, finished_at, record) VALUES (?1, ?2, NULLIF(?3, 0), ?4)
           ON CONFLICT(id) DO UPDATE SET finished_at = NULLIF(?3, 0), record = ?4""",
        v(id), v(tenantId), v(finishedAtMs), v(record))

proc deleteJob*(d: StateDb; id: string) =
  d.run("DELETE FROM jobs WHERE id = ?1", v(id))

proc pruneJobs*(d: StateDb; finishedBeforeMs: int64) =
  d.run("DELETE FROM jobs WHERE finished_at IS NOT NULL AND finished_at < ?1",
        v(finishedBeforeMs))

iterator jobs*(d: StateDb): tuple[id, tenantId: string; finishedAtMs: int64; record: string] =
  var found: seq[tuple[id, tenantId: string; finishedAtMs: int64; record: string]]
  for row in d.rows("SELECT id, tenant_id, coalesce(finished_at, 0), record FROM jobs ORDER BY id"):
    found.add (row.text(0), row.text(1), sqlite3_column_int64(row, 2), row.text(3))
  for j in found:
    yield j

# ---------------------------------------------------------------------------
# Queue

type QueuedJob* = object
  request*, hint*: string
  bytes*: int
  attempts*: int ## how often it ran to the end; once finished: rounds of callbacks
  lastAttemptAt*, nextAttemptAt*: int64
  starts*: int   ## how often a worker began since then
  restarts*: int ## how often it was found again after a restart

proc uploadDir*(d: StateDb): string = d.path & ".uploads"
proc uploadPath*(d: StateDb; jobId: string): string = d.uploadDir / jobId

proc syncToDisk(path: string) =
  ## Returns when the content would survive a power cut.
  when defined(posix):
    let fd = posix.open(cstring(path), O_RDONLY or O_CLOEXEC)
    if fd < 0: raiseOSError(osLastError(), path)
    let failed = fsync(fd) != 0 and errno != EINVAL # EINVAL: not supported here
    let error = osLastError()
    discard posix.close(fd)
    if failed: raiseOSError(error, path)

proc saveUpload*(path, data: string) =
  ## Returns when the upload is on the disk, which takes a while for a big one:
  ## not for the server thread. Uses no database connection.
  let dir = parentDir(path)
  try:
    if not dirExists(dir):
      createDir(dir)
      setFilePermissions(dir, {fpUserRead, fpUserWrite, fpUserExec})
    writeFile(path, data)
    syncToDisk(path)
    syncToDisk(dir) # the file's name
  except OSError, IOError:
    discard tryRemoveFile(path)
    raise newException(StateDbError, "could not save the upload: " & getCurrentExceptionMsg())

proc deleteUpload*(d: StateDb; jobId: string) =
  discard tryRemoveFile(d.uploadPath(jobId))

proc useUploadToken*(d: StateDb; tenantId, tokenId, jobId: string; expiresAt: int64) =
  ## Raises when the token was used before. An id is free again once its token
  ## has expired and its job is no longer known, as in the job manager.
  d.run("""DELETE FROM upload_tokens WHERE tenant_id = ?1 AND token_id = ?2 AND expires_at <= ?3
           AND job_id NOT IN (SELECT id FROM jobs)""",
        v(tenantId), v(tokenId), v(getTime().toUnix()))
  d.run("INSERT INTO upload_tokens(tenant_id, token_id, job_id, expires_at) VALUES (?1, ?2, ?3, ?4)",
        v(tenantId), v(tokenId), v(jobId), v(expiresAt))

proc usedUploadTokens*(d: StateDb; now: int64): seq[tuple[tenantId, tokenId, jobId: string;
                                                             expiresAt: int64]] =
  ## Those that could still be used again; older ones are deleted.
  d.run("DELETE FROM upload_tokens WHERE expires_at < ?1", v(now))
  for row in d.rows("SELECT tenant_id, token_id, job_id, expires_at FROM upload_tokens"):
    result.add (row.text(0), row.text(1), row.text(2), sqlite3_column_int64(row, 3))

proc enqueue*(d: StateDb; id, tenantId, record, request, hint: string; bytes: int;
              tokenId = ""; tokenExpiresAt = 0'i64) =
  ## Adds a job whose upload was saved with `saveUpload`, and returns when that is
  ## on the disk: the client is then told that we have it. Raises
  ## `StateDbError`, leaving nothing, not even the upload.
  try:
    d.exec("PRAGMA synchronous = FULL")
    defer: d.exec("PRAGMA synchronous = NORMAL")
    d.transaction:
      d.saveJob(id, tenantId, 0, record)
      if tokenId.len > 0: # in the same step, so that a crash cannot free the token
        d.useUploadToken(tenantId, tokenId, id, tokenExpiresAt)
      d.run("INSERT INTO queue(job_id, request, hint, bytes) VALUES (?1, ?2, ?3, ?4)",
            v(id), v(request), v(hint), v(bytes.int64))
  except StateDbError:
    d.deleteUpload(id)
    raise

proc countStart*(d: StateDb; id: string) =
  d.run("UPDATE queue SET starts = starts + 1, next_attempt_at = 0 WHERE job_id = ?1", v(id))

proc scheduleRetry*(d: StateDb; id: string; attempts: int; lastAt, nextAt: int64) =
  d.run("""UPDATE queue SET attempts = ?2, last_attempt_at = ?3, next_attempt_at = ?4,
           starts = 0, restarts = 0 WHERE job_id = ?1""",
        v(id), v(attempts.int64), v(lastAt), v(nextAt))

proc countRestart*(d: StateDb) =
  d.run("UPDATE queue SET restarts = restarts + 1 WHERE next_attempt_at = 0")

proc noteCleanStop*(d: StateDb; running: openArray[string]) =
  ## An ordinary stop says nothing about the jobs, so it must not count towards
  ## the limits that are meant for crashes.
  d.transaction:
    for id in running:
      d.run("UPDATE queue SET starts = max(starts - 1, 0) WHERE job_id = ?1", v(id))
    d.run("UPDATE queue SET restarts = restarts - 1 WHERE next_attempt_at = 0")

proc dequeue*(d: StateDb; id: string) =
  ## Returns when the removal, and with it everything saved before, is on the
  ## disk: the caller deletes the upload next, and a power cut must not bring
  ## back a queued job whose upload is gone.
  d.exec("PRAGMA synchronous = FULL")
  defer: d.exec("PRAGMA synchronous = NORMAL")
  d.run("DELETE FROM queue WHERE job_id = ?1", v(id))

proc queuedJobs*(d: StateDb): Table[string, QueuedJob] =
  for row in d.rows("""SELECT job_id, request, hint, bytes, starts, restarts, attempts,
                         last_attempt_at, next_attempt_at FROM queue"""):
    result[row.text(0)] = QueuedJob(request: row.text(1), hint: row.text(2),
      bytes: sqlite3_column_int64(row, 3).int, starts: sqlite3_column_int64(row, 4).int,
      restarts: sqlite3_column_int64(row, 5).int, attempts: sqlite3_column_int64(row, 6).int,
      lastAttemptAt: sqlite3_column_int64(row, 7), nextAttemptAt: sqlite3_column_int64(row, 8))

proc lockQueue*(d: StateDb; waitMs = 5_000): bool =
  ## False when another process still works on this queue after `waitMs`; both
  ## would run the same jobs. Held until the process ends.
  when defined(posix):
    let fd = posix.open(cstring(d.path & ".lock"), O_RDWR or O_CREAT or O_CLOEXEC, 0o600)
    if fd < 0:
      raise newException(StateDbError, "could not open " & d.path & ".lock: " & $strerror(errno))
    var waited = 0
    while true:
      var lock = Tflock(l_type: F_WRLCK.cshort, l_whence: SEEK_SET.cshort)
      if fcntl(fd, F_SETLK, addr lock) == 0:
        return true
      if errno notin [EACCES, EAGAIN, EINTR]:
        return true # a file system without locks
      if waited >= waitMs:
        discard posix.close(fd)
        return false
      sleep(100)
      waited += 100
  else:
    true
