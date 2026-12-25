## Asynchronous job management.
##
## Jobs run on a pool of worker threads. The async server thread owns the job
## table: workers receive a self-contained `JobPlan` plus the upload bytes
## over a channel and send progress events back, which the server thread
## drains in a polling loop. Nothing shared is mutated across threads.
##
## With a state database, a job is saved before it is accepted: its request in
## the database and its upload in a file beside it, which is also where the
## worker reads it from. After a restart, `restoreJobs` queues unfinished jobs
## and undelivered callbacks again.
##
## A job with writes that failed is tried again after `retryDelays`, for the
## missing writes only. The upload is kept until the job is done and its
## callback was sent or given up. Callbacks are tried again after the same delays.
##
## Results are kept in memory for `retention` after they finish, for polling.
## When the request named a callback URL, the final result is POSTed there
## (with the tenant's callback bearer token) by a small pool of callback
## threads, retried with backoff.

import std/[algorithm, asyncdispatch, atomics, deques, json, os, strutils, tables, times]

import pixerver2/curl
import pixerver2/httpout
import pixerver2/ids
import pixerver2/logging
import pixerver2/multipart
import pixerver2/netpolicy
import pixerver2/pipeline
import pixerver2/spec
import pixerver2/statedb
import pixerver2/storage
import pixerver2/types

type
  QueueFullError* = object of CatchableError

  JobStatus* = enum
    statusQueued = "queued"
    statusRunning = "running"
    statusSucceeded = "succeeded"
    statusPartial = "partial"
    statusFailed = "failed"

  CallbackStatus* = enum
    callbackNone = "none"
    callbackPending = "pending"
    callbackDelivered = "delivered"
    callbackFailed = "failed"

  JobRecord* = ref object
    id*: string
    tenantId*: string
    uploadId*: string     ## the tenant's own name for the upload, from its token
    reference*: JsonNode  ## the tenant's value from the token, or nil
    status*: JobStatus
    createdAt*, startedAt*, finishedAt*: Time
    report*: JobReport ## while waiting for another attempt: the last one
    attempts*: int     ## how often the job ran to the end
    lastAttemptAt*, nextAttemptAt*: Time
    maxRetries: int
    callback: CallbackPlan
    callbackStatus*: CallbackStatus
    callbackAttempts*: int
    callbackError*: string
    callbackRounds: int ## retries scheduled so far, each with a few quick tries
    callbackBase: int   ## attempts before this round
    callbackNextAt: Time
    stored: JsonNode ## restored from the state database after a restart
    queued: bool     ## has a row in the database's queue
    lastTry: bool    ## runs once more for writes that were put off; no retry follows

  WorkItem = object
    plan: JobPlan
    previous: JobReport ## what an earlier attempt already stored
    mayRetry: bool      ## another attempt can follow this one
    path: string  ## file holding the upload; empty when it is in `data`
    data: pointer ## allocShared buffer owned by the worker once sent
    len: int

  CallbackItem = object
    jobId: string        ## empty: shutdown sentinel
    url, token, body: string
    delaysMs: seq[int]
    timeoutMs: int
    allowPrivate: bool

  FormParts* = object
    fields*: Table[string, seq[string]]
    files*: Table[string, seq[UploadedFile]]

  UploadItem = object
    id: string ## empty: shutdown sentinel
    path: string ## where to save `data`; empty: split `data` as a form instead
    contentType: string
    data: string

  ParsedForm = object
    id: string
    parts: FormParts

  WorkEventKind = enum
    eventSaved
    eventStarted
    eventFinished
    eventCallbackAttempt
    eventCallbackDone

  WorkEvent = object
    kind: WorkEventKind
    jobId: string
    report: JobReport
    delivered: bool
    temporary: bool ## a failed callback may work later
    attempts: int
    error: string

  RebuildProc* = proc(tenantId, jobId, request, hint: string):
    tuple[plan: JobPlan, callback: CallbackPlan] {.closure.}
    ## Turns a saved request into a plan again, with the tenant's current keys.
    ## Raises when that is no longer possible.

  JobManager* = ref object
    jobs: Table[string, JobRecord]
    workers: seq[Thread[void]]
    callbackThreads: seq[Thread[void]]
    uploadThreads: seq[Thread[void]]
    parsing: Table[string, Future[ref FormParts]]
    saving: Table[string, Future[string]] ## uploads being saved; completed with the error
    pending: int
    pendingBy: CountTable[string]             ## the same per tenant
    backlog: Table[string, Deque[WorkItem]]   ## per tenant, not yet given to a worker
    turns: Deque[string]                      ## tenants with a backlog, next one first
    dispatched: int                           ## given to the workers and not finished
    suspects: Deque[WorkItem]
      ## Jobs that were running when the process died. One of them may be what
      ## killed it, so each runs by itself: the next crash then counts against
      ## that job only, and not against whatever ran beside it.
    alone: bool                               ## a suspect is running
    running: bool
    retention*: Duration
    maxPending*: int
    maxPendingPerTenant*: int ## so that one tenant cannot fill the queue
    callbackDelaysMs*: seq[int] ## waits before each retry
    callbackTimeoutMs*: int
    allowPrivateNetworks*: bool ## let callbacks reach private addresses
    retryDelays*: seq[Duration] ## waits before each further attempt
    rebuild: RebuildProc
    waiting: Table[string, Time] ## jobs between attempts
    uploads: Table[string, tuple[jobId: string, expiresAt: int64]]
      ## Upload ids in use, by tenant and id: while their job is known and
      ## until their token expires. An empty job id is an upload in progress.
    callbacksWaiting: Table[string, Time] ## finished jobs whose callback is tried again
    unsaved: seq[string]
      ## Jobs whose record the database did not take; saved again every second.
      ## Their queue entry and upload stay until then.
    callbacksBusy: CountTable[string] ## callbacks that a thread has, per tenant
    callbackOwner: Table[string, string] ## their job and its tenant
    callbackBacklog: Table[string, Deque[CallbackItem]] ## per tenant, not yet given to a thread
    dropped: Table[string, string]
      ## Jobs of a removed tenant that a worker still has, with that tenant.
    db*: StateDb ## when set, job records are saved for polling across restarts
    counts*: CountTable[string]
      ## Since the start, for the metrics: uploads, upload_bytes, jobs_succeeded,
      ## jobs_partial, jobs_failed, attempts_retried, writes_stored,
      ## writes_failed, callbacks_delivered, callbacks_failed.
    startedAt*: Time

const
  CallbackThreads = 4
  CallbacksPerTenant = 2
    ## At once. A tenant whose callback address accepts connections and never
    ## answers would otherwise hold every thread for the whole timeout.
  UploadThreads = 2

var
  workQueue: Channel[WorkItem]
  callbackQueue: Channel[CallbackItem]
  uploadQueue: Channel[UploadItem]
  parsedForms: Channel[ParsedForm]
  workEvents: Channel[WorkEvent]
  stopping: Atomic[bool]
  managerActive = false

proc uploadLoop() {.thread.} =
  ## Splits upload forms and writes uploads to the disk, so that a big one or a
  ## slow disk does not hold up the server thread.
  while true:
    let item = uploadQueue.recv()
    if item.id.len == 0:
      break
    if item.path.len == 0:
      var form = ParsedForm(id: item.id)
      try: (form.parts.fields, form.parts.files) = parseMultipart(item.data, item.contentType)
      except CatchableError: discard # an empty form is refused with a reason
      parsedForms.send(move form)
      continue
    var event = WorkEvent(kind: eventSaved, jobId: item.id)
    try: saveUpload(item.path, item.data)
    except CatchableError as e: event.error = e.msg
    workEvents.send(event)

proc workerLoop() {.thread.} =
  while true:
    let item = workQueue.recv()
    if item.plan.jobId.len == 0: # shutdown sentinel
      break
    workEvents.send(WorkEvent(kind: eventStarted, jobId: item.plan.jobId))
    var report: JobReport
    try:
      if item.path.len > 0:
        let upload = readFile(item.path)
        report = processJob(item.plan, upload.toOpenArrayByte(0, upload.high), item.previous,
                            item.path, skipDown = item.mayRetry)
      elif item.len > 0:
        report = processJob(item.plan,
          toOpenArray(cast[ptr UncheckedArray[uint8]](item.data), 0, item.len - 1))
      else:
        report = processJob(item.plan, newSeq[uint8]())
    except CatchableError as e:
      report = JobReport(outcome: outcomeFailed, error: "internal error: " & e.msg)
    except Defect as e:
      # A bug that one picture or one request sets off: without this the whole
      # service would end, and end again when the job is resumed.
      report = JobReport(outcome: outcomeFailed, error: "internal error: " & e.msg)
    finally:
      if item.data != nil:
        deallocShared(item.data)
    workEvents.send(WorkEvent(kind: eventFinished, jobId: item.plan.jobId, report: report))

# ---------------------------------------------------------------------------
# JSON views

proc isoTime(t: Time): JsonNode =
  if t == Time(): newJNull()
  else: %t.utc.format("yyyy-MM-dd'T'HH:mm:ss'.'fff'Z'")

proc toJson(d: DestinationReport): JsonNode =
  result = %*{"backend": d.backend, "key": d.key,
              "status": (if d.ok: "stored" else: "failed")}
  if d.ok: result["location"] = %d.location
  else:
    result["error"] = %d.error
    result["temporary"] = %d.temporary

proc toJson(o: OutputReport): JsonNode =
  result = %*{"job": o.job, "type": o.codec, "resolution": o.resolution, "mime": o.mime,
              "status": (if o.error.len == 0: "encoded" else: "failed")}
  if o.error.len == 0:
    result["width"] = %o.width
    result["height"] = %o.height
    result["bytes"] = %o.bytes
  else:
    result["error"] = %o.error
  var dests = newJArray()
  for d in o.destinations: dests.add toJson(d)
  result["destinations"] = dests

proc callbackJson(rec: JobRecord): JsonNode =
  result = %*{"status": $rec.callbackStatus, "attempts": rec.callbackAttempts}
  if rec.callbackError.len > 0:
    result["error"] = %rec.callbackError
  if rec.callbackNextAt != Time():
    result["nextAttemptAt"] = isoTime(rec.callbackNextAt)

proc toJson*(rec: JobRecord; includeCallback = true): JsonNode =
  ## Public view of a job. Never includes resolved keys or credentials.
  if rec.stored != nil:
    result = rec.stored.copy()
    if not includeCallback and result.hasKey("callback"):
      result.delete("callback")
    return
  result = %*{
    "jobId": rec.id,
    "uploadId": rec.uploadId,
    "reference": rec.reference,
    "status": $rec.status,
    "createdAt": isoTime(rec.createdAt),
    "startedAt": isoTime(rec.startedAt),
    "finishedAt": isoTime(rec.finishedAt),
  }
  if rec.uploadId.len == 0: result.delete("uploadId")
  if rec.reference == nil: result.delete("reference")
  if rec.attempts > 0:
    result["retry"] = %*{"count": rec.attempts - 1, "max": rec.maxRetries,
                         "lastAttemptAt": isoTime(rec.lastAttemptAt),
                         "nextAttemptAt": isoTime(rec.nextAttemptAt)}
  if rec.status in {statusSucceeded, statusPartial, statusFailed} or rec.report.outputs.len > 0:
    let r = rec.report
    if r.error.len > 0:
      result["error"] = %r.error
    if r.source.codec.len > 0:
      result["source"] = %*{"type": r.source.codec, "mime": r.source.mime,
                            "width": r.source.width, "height": r.source.height,
                            "bytes": r.source.bytes, "orientation": r.source.orientation}
    var original = newJArray()
    for d in r.original: original.add toJson(d)
    result["original"] = original
    var outputs = newJArray()
    for o in r.outputs: outputs.add toJson(o)
    result["outputs"] = outputs
    # The same writes as two flat lists, for programs that only want to know
    # what they have and what is missing.
    var passed, failed = newJArray()
    proc sort(output, resolution: string; d: DestinationReport) =
      var entry = %*{"output": output, "resolution": resolution, "backend": d.backend, "key": d.key}
      if d.ok:
        entry["location"] = %d.location
        passed.add entry
      else:
        entry["error"] = %d.error
        failed.add entry
    for d in r.original:
      if not (d.ok and d.backend == PrivateFolder): sort("original", "", d) # as in the summary
    for o in r.outputs:
      for d in o.destinations: sort(o.job, o.resolution, d)
    result["passed"] = passed
    result["failed"] = failed
    result["summary"] = %*{"succeeded": r.succeeded, "failed": r.failed,
                           "processingMs": r.processingMs}
  if includeCallback and rec.callback.url.len > 0:
    result["callback"] = rec.callbackJson()

proc savedReport(view: JsonNode): JobReport =
  ## The report in a saved record, so that a retry after a restart still knows
  ## what is stored.
  proc destinations(list: JsonNode): seq[DestinationReport] =
    for d in list.getElems():
      result.add DestinationReport(backend: d{"backend"}.getStr(), key: d{"key"}.getStr(),
        ok: d{"status"}.getStr() == "stored", location: d{"location"}.getStr(),
        error: d{"error"}.getStr(), temporary: d{"temporary"}.getBool())
  let s = view{"source"}
  result.source = SourceReport(codec: s{"type"}.getStr(), mime: s{"mime"}.getStr(),
    width: s{"width"}.getInt(), height: s{"height"}.getInt(), bytes: s{"bytes"}.getInt(),
    orientation: s{"orientation"}.getInt())
  result.original = destinations(view{"original"})
  for o in view{"outputs"}.getElems():
    result.outputs.add OutputReport(job: o{"job"}.getStr(), codec: o{"type"}.getStr(),
      resolution: o{"resolution"}.getStr(), mime: o{"mime"}.getStr(),
      width: o{"width"}.getInt(), height: o{"height"}.getInt(), bytes: o{"bytes"}.getInt(),
      error: o{"error"}.getStr(), destinations: destinations(o{"destinations"}))
  result.succeeded = view{"summary", "succeeded"}.getInt()
  result.failed = view{"summary", "failed"}.getInt()
  result.outcome = if result.succeeded > 0: outcomePartial else: outcomeFailed

# ---------------------------------------------------------------------------
# Callbacks

proc pausable(ms: int): bool =
  ## Sleeps up to `ms`; returns false when the manager is shutting down.
  var left = ms
  while left > 0:
    if stopping.load():
      return false
    let step = min(left, 50)
    sleep(step)
    left -= step
  not stopping.load()

proc deliver(item: CallbackItem): WorkEvent =
  result = WorkEvent(kind: eventCallbackDone, jobId: item.jobId)
  var pins: seq[string]
  try:
    pins = resolvePins(item.url,
      resolveDestination(NetPolicy(allowPrivate: item.allowPrivate), item.url, "callbackUrl"))
  except NetPolicyError as e:
    result.error = e.msg
    result.temporary = e of ResolveError # a refusal will not change on retry
    return
  result.temporary = true
  let headers = newHttpHeaders({"Content-Type": "application/json",
                                "X-Pixerver-Job": item.jobId})
  if item.token.len > 0:
    headers["Authorization"] = "Bearer " & item.token
  for attempt in 0 .. item.delaysMs.len:
    if attempt > 0 and not pausable(item.delaysMs[attempt - 1]):
      result.error &= " (shutting down)"
      return
    inc result.attempts
    workEvents.send(WorkEvent(kind: eventCallbackAttempt, jobId: item.jobId,
                              attempts: result.attempts, error: result.error))
    try:
      let resp = sendOnce(pins, HttpPost, item.url, headers, item.body, item.timeoutMs)
      if resp.code in 200 .. 299:
        result.delivered = true
        result.error = ""
        return
      result.error = "callback endpoint returned HTTP " & $resp.code
    except CurlError as e:
      result.error = "callback failed: " & e.msg

proc callbackLoop() {.thread.} =
  while true:
    let item = callbackQueue.recv()
    if item.jobId.len == 0:
      break
    var event: WorkEvent
    try:
      event = deliver(item)
    except CatchableError as e:
      event = WorkEvent(kind: eventCallbackDone, jobId: item.jobId, temporary: true,
                        error: "callback failed: " & e.msg)
    workEvents.send(event)

proc queueCallback(m: JobManager; rec: JobRecord) =
  rec.callbackStatus = callbackPending
  rec.callbackNextAt = Time()
  rec.callbackBase = rec.callbackAttempts
  var delays = m.callbackDelaysMs
  if rec.queued and m.rebuild != nil and m.retryDelays.len > 0 and delays.len > 2:
    delays.setLen(2) # the retry queue takes over from there and blocks no thread
  let item = CallbackItem(
    jobId: rec.id, url: rec.callback.url, token: rec.callback.token,
    body: $rec.toJson(includeCallback = false), delaysMs: delays,
    timeoutMs: m.callbackTimeoutMs, allowPrivate: m.allowPrivateNetworks)
  if m.callbacksBusy[rec.tenantId] >= CallbacksPerTenant:
    m.callbackBacklog.mgetOrPut(rec.tenantId, initDeque[CallbackItem]()).addLast(item)
  else:
    m.callbacksBusy.inc(rec.tenantId)
    m.callbackOwner[rec.id] = rec.tenantId
    callbackQueue.send(item)

proc callbackEnded(m: JobManager; jobId: string) =
  ## Gives the tenant's place to its next callback.
  var tenant: string
  if not m.callbackOwner.pop(jobId, tenant):
    return
  m.callbacksBusy.inc(tenant, -1)
  if m.callbacksBusy[tenant] <= 0:
    m.callbacksBusy.del(tenant)
  if tenant in m.callbackBacklog:
    let item = m.callbackBacklog[tenant].popFirst()
    if m.callbackBacklog[tenant].len == 0:
      m.callbackBacklog.del(tenant)
    m.callbacksBusy.inc(tenant)
    m.callbackOwner[item.jobId] = tenant
    callbackQueue.send(item)

# ---------------------------------------------------------------------------
# Upload ids

proc uploadKey(tenantId, uploadId: string): string =
  ## Without regard to case: the id starts the names of the stored files, and
  ## many file systems take "Photo" and "photo" for the same folder.
  tenantId & "/" & uploadId.toLowerAscii()

proc uploadInUse*(m: JobManager; tenantId, uploadId: string): tuple[used: bool, jobId: string] =
  ## Whether a token with this id was used: its job is still known, or the
  ## token could otherwise be used again.
  let key = uploadKey(tenantId, uploadId)
  if key in m.uploads:
    let entry = m.uploads[key]
    if entry.jobId.len == 0 or entry.jobId in m.jobs or entry.expiresAt > getTime().toUnix():
      return (true, entry.jobId)
    m.uploads.del(key)

proc reserveUpload*(m: JobManager; tenantId, uploadId: string; expiresAt: int64): bool =
  ## Takes the id for an upload that is being received. False when it is taken.
  if m.uploadInUse(tenantId, uploadId).used:
    return false
  m.uploads[uploadKey(tenantId, uploadId)] = ("", expiresAt)
  true

proc releaseUpload*(m: JobManager; tenantId, uploadId: string) =
  ## Gives back an id whose upload was refused.
  let key = uploadKey(tenantId, uploadId)
  if key in m.uploads and m.uploads[key].jobId.len == 0:
    m.uploads.del(key)

# ---------------------------------------------------------------------------
# Persistence

proc toUnixMs(t: Time): int64 =
  if t == Time(): 0'i64 else: t.toUnix() * 1000 + t.nanosecond div 1_000_000

proc fromUnixMs(ms: int64): Time =
  if ms == 0: Time() else: fromUnix(ms div 1000) + initDuration(milliseconds = ms mod 1000)

proc persist(m: JobManager; rec: JobRecord): bool {.discardable.} =
  ## False when the database did not take the record.
  if m.db == nil:
    return true
  try:
    m.db.saveJob(rec.id, rec.tenantId, rec.finishedAt.toUnixMs(), $rec.toJson())
    true
  except StateDbError as e:
    logError("could not save job ", rec.id, ": ", e.msg)
    false

proc dequeue(m: JobManager; rec: JobRecord) =
  if rec.queued:
    try:
      m.db.dequeue(rec.id)
      rec.queued = false
      m.db.deleteUpload(rec.id)
    except StateDbError as e:
      logError("could not remove job ", rec.id, " from the queue: ", e.msg)
      if rec.id notin m.unsaved: # tried again with the next round of saving
        m.unsaved.add rec.id

proc release(m: JobManager; rec: JobRecord) =
  ## Saves a job that needs nothing more, and only then gives up its queue
  ## entry and its upload. Dropping them first would let a restart find a job
  ## that looks unfinished with nothing left to run it from.
  if m.persist(rec):
    m.dequeue(rec)
  elif rec.id notin m.unsaved:
    m.unsaved.add rec.id

proc settle(m: JobManager; rec: JobRecord; report: JobReport) =
  ## Records the final result. The queue entry and the upload stay until the
  ## callback is delivered or given up.
  rec.report = report
  rec.finishedAt = getTime()
  rec.status =
    case report.outcome
    of outcomeSucceeded: statusSucceeded
    of outcomePartial: statusPartial
    of outcomeFailed: statusFailed
  m.counts.inc(case report.outcome
               of outcomeSucceeded: "jobs_succeeded"
               of outcomePartial: "jobs_partial"
               of outcomeFailed: "jobs_failed")
  for d in report.original:
    m.counts.inc(if d.ok: "writes_stored" else: "writes_failed")
  for o in report.outputs:
    for d in o.destinations:
      m.counts.inc(if d.ok: "writes_stored" else: "writes_failed")
  if rec.callback.url.len > 0:
    m.queueCallback(rec)
    if not m.persist(rec) and rec.id notin m.unsaved:
      m.unsaved.add rec.id
    if rec.queued:
      # From here on, the entry counts the rounds of callbacks.
      try: m.db.scheduleRetry(rec.id, 0, 0, 0)
      except StateDbError as e: logError("could not save job ", rec.id, ": ", e.msg)
  else:
    m.release(rec)

proc dispatch(m: JobManager) =
  ## Gives work to the workers, one job per tenant in turn. Only a little more
  ## than they can take at once, so that a tenant with one photo does not wait
  ## for another one's thousand.
  if m.alone:
    return
  if m.suspects.len > 0:
    # Nothing new until they are through; what runs now finishes first.
    if m.dispatched == 0:
      m.alone = true
      inc m.dispatched
      workQueue.send(m.suspects.popFirst())
    return
  while m.turns.len > 0 and m.dispatched < 2 * m.workers.len:
    let tenant = m.turns.popFirst()
    workQueue.send(m.backlog[tenant].popFirst())
    inc m.dispatched
    if m.backlog[tenant].len > 0:
      m.turns.addLast(tenant)
    else:
      m.backlog.del(tenant)

proc takeSuspects(m: JobManager; jobId = ""; tenantId = ""): seq[WorkItem] =
  ## Takes that job, or the jobs of that tenant, out of those that wait to run
  ## by themselves.
  var rest: Deque[WorkItem]
  while m.suspects.len > 0:
    let item = m.suspects.popFirst()
    if item.plan.jobId == jobId or item.plan.tenantId == tenantId: result.add item
    else: rest.addLast(item)
  m.suspects = rest

proc addWork(m: JobManager; item: sink WorkItem) =
  let tenant = item.plan.tenantId
  if tenant notin m.backlog:
    m.backlog[tenant] = initDeque[WorkItem]()
    m.turns.addLast(tenant)
  m.backlog[tenant].addLast(item)
  m.dispatch()

proc countPending(m: JobManager; tenantId: string; change: int) =
  m.pending += change
  m.pendingBy.inc(tenantId, change)
  if m.pendingBy[tenantId] <= 0:
    m.pendingBy.del(tenantId)

const
  MaxStarts = 3
    ## An image that brings the whole process down must not do so forever.
  MaxRestarts = 10
    ## The same for a crash so early that the start was not recorded.

proc resume(m: JobManager; rec: JobRecord; saved: QueuedJob; rebuild: RebuildProc) =
  ## Queues an unfinished job again, or fails it with a reason.
  var plan: JobPlan
  var problem = ""
  try:
    (plan, rec.callback) = rebuild(rec.tenantId, rec.id, saved.request, saved.hint)
  except CatchableError as e:
    problem = "the job could not be resumed: " & e.msg
  if problem.len == 0:
    if saved.starts >= MaxStarts:
      problem = "the service stopped " & $saved.starts & " times while this job was running"
    elif saved.restarts >= MaxRestarts:
      problem = "the service restarted " & $saved.restarts & " times before this job finished"
    else:
      let path = m.db.uploadPath(rec.id)
      var size = -1'i64
      try: size = getFileSize(path)
      except OSError: discard
      if size == saved.bytes:
        m.countPending(rec.tenantId, 1)
        let item = WorkItem(plan: plan, previous: rec.report, path: path,
                            mayRetry: not rec.lastTry and rec.attempts < m.retryDelays.len)
        if saved.starts > 0: # it was running when the process died
          m.suspects.addLast(item)
          m.dispatch()
        else:
          m.addWork(item)
        return
      problem = "the upload was lost; submit it again"
  var report = rec.report # keeps what an earlier attempt stored
  report.error = problem
  if report.succeeded == 0:
    report.outcome = outcomeFailed
  m.settle(rec, report)

proc retryLater(m: JobManager; rec: JobRecord; report: JobReport): bool =
  ## Schedules another attempt if one may help. At most `maxPending` jobs wait,
  ## so that a broken destination cannot fill the disk.
  if not rec.queued or m.rebuild == nil or not report.canRetry() or rec.lastTry or
      rec.attempts > m.retryDelays.len or m.waiting.len >= m.maxPending:
    return false
  var sameTenant = 0
  for id in m.waiting.keys:
    if m.jobs[id].tenantId == rec.tenantId: inc sameTenant
  if sameTenant >= m.maxPendingPerTenant:
    return false
  rec.report = report
  rec.status = statusQueued
  rec.nextAttemptAt = getTime() + m.retryDelays[rec.attempts - 1]
  m.waiting[rec.id] = rec.nextAttemptAt
  m.counts.inc("attempts_retried")
  try:
    m.db.scheduleRetry(rec.id, rec.attempts, rec.lastAttemptAt.toUnixMs(),
                       rec.nextAttemptAt.toUnixMs())
  except StateDbError as e:
    logError("could not save job ", rec.id, ": ", e.msg)
  m.persist(rec)
  true

proc callbackLater(m: JobManager; rec: JobRecord): bool =
  ## Schedules another round for a callback that was not delivered.
  if not rec.queued or m.rebuild == nil or rec.callbackRounds >= m.retryDelays.len:
    return false
  let now = getTime()
  rec.callbackNextAt = now + m.retryDelays[rec.callbackRounds]
  inc rec.callbackRounds
  m.callbacksWaiting[rec.id] = rec.callbackNextAt
  try:
    m.db.scheduleRetry(rec.id, rec.callbackRounds, now.toUnixMs(), rec.callbackNextAt.toUnixMs())
  except StateDbError as e:
    logError("could not save job ", rec.id, ": ", e.msg)
  true

proc putOff(report: JobReport): bool =
  ## Some write was not tried because an earlier one to its backend failed.
  for d in report.original:
    if not d.ok and d.error.startsWith(NotTried): return true
  for o in report.outputs:
    for d in o.destinations:
      if not d.ok and d.error.startsWith(NotTried): return true

proc oneMoreTry(m: JobManager; rec: JobRecord; report: JobReport): bool =
  ## When no later attempt can follow, the writes that the attempt only put
  ## off are tried now. Otherwise they would be reported as failed without
  ## ever having been tried.
  if not rec.queued or m.rebuild == nil or rec.lastTry or not report.putOff():
    return false
  rec.lastTry = true
  rec.report = report
  rec.status = statusQueued
  rec.nextAttemptAt = getTime()
  m.waiting[rec.id] = rec.nextAttemptAt
  try:
    m.db.scheduleRetry(rec.id, rec.attempts, rec.lastAttemptAt.toUnixMs(),
                       rec.nextAttemptAt.toUnixMs())
  except StateDbError as e:
    logError("could not save job ", rec.id, ": ", e.msg)
  m.persist(rec)
  true

proc retryDue(m: JobManager) =
  let now = getTime()
  if m.unsaved.len > 0:
    var still: seq[string]
    for id in m.unsaved:
      let rec = m.jobs.getOrDefault(id)
      if rec == nil:
        continue
      if not m.persist(rec):
        still.add id
      elif rec.finishedAt != Time() and rec.callbackStatus != callbackPending:
        m.dequeue(rec)
    m.unsaved = still
  var due: seq[string]
  for id, at in m.callbacksWaiting:
    if at <= now: due.add id
  for id in due:
    m.callbacksWaiting.del(id)
    let rec = m.jobs.getOrDefault(id)
    if rec != nil:
      m.queueCallback(rec)
  due.setLen(0)
  for id, at in m.waiting:
    if at <= now: due.add id
  if due.len == 0:
    return
  let queue = try: m.db.queuedJobs()
              except StateDbError: return # tried again in a second
  for id in due:
    m.waiting.del(id)
    let rec = m.jobs.getOrDefault(id)
    if rec != nil:
      rec.nextAttemptAt = Time()
      m.resume(rec, queue.getOrDefault(id), m.rebuild)

proc restoreJobs*(m: JobManager; rebuild: RebuildProc = nil): int =
  ## Loads saved job records so they can still be polled, and continues where
  ## the service stopped: unfinished jobs run again from the start under the
  ## same id, and pending callbacks are sent again.
  m.rebuild = rebuild
  if m.db == nil:
    return
  let cutoff = (getTime() - m.retention).toUnixMs()
  m.db.pruneJobs(cutoff)
  let queue = if rebuild == nil: initTable[string, QueuedJob]() else: m.db.queuedJobs()
  for used in m.db.usedUploadTokens(getTime().toUnix()):
    m.uploads[uploadKey(used.tenantId, used.tokenId)] = (used.jobId, used.expiresAt)
  if queue.len > 0:
    m.db.countRestart()
  var known: seq[string]
  for (id, tenantId, finishedAtMs, record) in m.db.jobs():
    var view: JsonNode
    try:
      view = parseJson(record)
    except JsonParsingError:
      continue
    known.add id
    if finishedAtMs == 0 and id in queue:
      let rec = JobRecord(id: id, tenantId: tenantId, status: statusQueued, queued: true,
                          uploadId: view{"uploadId"}.getStr(), reference: view{"reference"},
                          attempts: queue[id].attempts, maxRetries: m.retryDelays.len,
                          lastAttemptAt: fromUnixMs(queue[id].lastAttemptAt))
      try: rec.createdAt = parse(view{"createdAt"}.getStr(), "yyyy-MM-dd'T'HH:mm:ss'.'fff'Z'", utc()).toTime()
      except TimeParseError: rec.createdAt = getTime()
      if rec.attempts > 0:
        rec.report = savedReport(view)
      m.jobs[id] = rec
      if queue[id].nextAttemptAt > 0: # keeps its place in the retry queue
        rec.nextAttemptAt = fromUnixMs(queue[id].nextAttemptAt)
        m.waiting[id] = rec.nextAttemptAt
        # Its callback is known from now on, for a cancel before the retry.
        try: rec.callback = rebuild(tenantId, id, queue[id].request, queue[id].hint).callback
        except CatchableError: discard # the retry reports why
      else:
        m.resume(rec, queue[id], rebuild)
      inc result
      continue
    var finished = finishedAtMs
    var changed = false
    if finished == 0:
      finished = getTime().toUnixMs()
      view["status"] = %"failed"
      view["error"] = %"the service restarted before this job finished; submit it again"
      view["finishedAt"] = %getTime().utc.format("yyyy-MM-dd'T'HH:mm:ss'.'fff'Z'")
      changed = true
    var callback: CallbackPlan
    if view.hasKey("callback") and view["callback"]{"status"}.getStr() == "pending" and id in queue:
      try: callback = rebuild(tenantId, id, queue[id].request, queue[id].hint).callback
      except CatchableError: discard # reported below
    if view.hasKey("callback") and view["callback"]{"status"}.getStr() == "pending" and
        callback.url.len == 0:
      view["callback"]["status"] = %"failed"
      view["callback"]["error"] = %"the service restarted before the callback was delivered"
      changed = true
    var status = statusFailed
    try: status = parseEnum[JobStatus](view{"status"}.getStr())
    except ValueError: discard
    let rec = JobRecord(id: id, tenantId: tenantId, stored: view, status: status,
                        uploadId: view{"uploadId"}.getStr(), reference: view{"reference"},
                        finishedAt: fromUnix(finished div 1000) +
                                    initDuration(milliseconds = finished mod 1000),
                        callback: callback, callbackStatus: callbackNone, queued: id in queue)
    m.jobs[id] = rec
    if callback.url.len > 0:
      rec.callbackStatus = callbackPending
      rec.callbackAttempts = view["callback"]{"attempts"}.getInt()
      rec.callbackRounds = queue[id].attempts
      if queue[id].nextAttemptAt > 0:
        rec.callbackNextAt = fromUnixMs(queue[id].nextAttemptAt)
        m.callbacksWaiting[id] = rec.callbackNextAt
      else:
        m.queueCallback(rec)
    else:
      m.dequeue(rec)
    if changed:
      try: m.db.saveJob(id, tenantId, finished, $view)
      except StateDbError: discard
    inc result
  for id, rec in m.jobs:
    if rec.uploadId.len > 0 and uploadKey(rec.tenantId, rec.uploadId) notin m.uploads:
      m.uploads[uploadKey(rec.tenantId, rec.uploadId)] = (id, 0'i64)
  if rebuild != nil:
    # Left by a crash between saving an upload and its job, or the reverse.
    for id in queue.keys:
      if id notin known: m.db.dequeue(id)
    for kind, path in walkDir(m.db.uploadDir):
      let id = extractFilename(path)
      if kind == pcFile and isJobId(id) and not m.jobs.getOrDefault(id, JobRecord()).queued:
        discard tryRemoveFile(path)

# ---------------------------------------------------------------------------
# Manager

proc handle(m: JobManager; event: WorkEvent) =
  if event.kind == eventSaved:
    var saved: Future[string]
    if m.saving.pop(event.jobId, saved):
      saved.complete(event.error)
    return
  if event.kind == eventCallbackDone:
    m.callbackEnded(event.jobId)
  var owner: string
  if event.kind == eventFinished and m.dropped.pop(event.jobId, owner):
    m.countPending(owner, -1)
    dec m.dispatched
    m.alone = false
    m.dispatch()
    return
  let rec = m.jobs.getOrDefault(event.jobId)
  if rec == nil:
    return
  case event.kind
  of eventSaved: discard # above
  of eventStarted:
    rec.status = statusRunning
    rec.startedAt = getTime()
    if rec.queued:
      try: m.db.countStart(rec.id)
      except StateDbError as e: logError("could not save job ", rec.id, ": ", e.msg)
  of eventFinished:
    m.countPending(rec.tenantId, -1)
    dec m.dispatched
    m.alone = false
    m.dispatch()
    inc rec.attempts
    rec.lastAttemptAt = getTime()
    if not m.retryLater(rec, event.report) and not m.oneMoreTry(rec, event.report):
      m.settle(rec, event.report)
  of eventCallbackAttempt:
    rec.callbackAttempts = rec.callbackBase + event.attempts
  of eventCallbackDone:
    rec.callbackAttempts = rec.callbackBase + event.attempts
    rec.callbackError = event.error
    let again = not event.delivered and event.temporary and m.callbackLater(rec)
    if not again:
      rec.callbackStatus = if event.delivered: callbackDelivered else: callbackFailed
      m.counts.inc(if event.delivered: "callbacks_delivered" else: "callbacks_failed")
    if rec.stored != nil: # finished before a restart
      rec.stored["callback"] = rec.callbackJson()
    if again:
      m.persist(rec)
    else:
      m.release(rec)

proc prune(m: JobManager) =
  let cutoff = getTime() - m.retention
  var expired: seq[string]
  for id, rec in m.jobs:
    if rec.finishedAt != Time() and rec.finishedAt < cutoff and
        rec.callbackStatus != callbackPending:
      expired.add id
  for id in expired:
    m.jobs.del(id)
  if expired.len > 0:
    let now = getTime().toUnix()
    var free: seq[string]
    for key, entry in m.uploads:
      if entry.jobId.len > 0 and entry.jobId notin m.jobs and entry.expiresAt <= now:
        free.add key
    for key in free: m.uploads.del(key)
  if m.db != nil and expired.len > 0:
    try: m.db.pruneJobs(cutoff.toUnixMs())
    except StateDbError as e: logError("could not prune jobs: ", e.msg)

proc pump(m: JobManager) {.async.} =
  var ticks = 0
  while m.running:
    while true:
      let (ok, event) = workEvents.tryRecv()
      if not ok:
        break
      m.handle(event)
    while true:
      var (ok, form) = parsedForms.tryRecv()
      if not ok:
        break
      var waiting: Future[ref FormParts]
      if m.parsing.pop(form.id, waiting):
        let parts = new FormParts
        parts[] = move form.parts
        waiting.complete(parts)
    inc ticks
    if ticks mod 100 == 0: # about once a second
      m.retryDue()
    if ticks mod 100_000 == 0: # also without new jobs
      m.prune()
    await sleepAsync(10)

proc newJobManager*(workers: int; retention = initDuration(hours = 24);
                    maxPending = 1000): JobManager =
  ## Starts `workers` processing threads. Only one manager may be active per
  ## process because the work channels are process-wide.
  if managerActive:
    raise newException(ValueError, "a JobManager is already running in this process")
  managerActive = true
  stopping.store(false)
  # Nim's `close` leaves a pointer to the freed buffer behind, which a reopened
  # channel would free again. Matters only when a process starts a second
  # manager, as the tests do.
  zeroMem(addr workQueue, sizeof(workQueue))
  zeroMem(addr callbackQueue, sizeof(callbackQueue))
  zeroMem(addr workEvents, sizeof(workEvents))
  zeroMem(addr uploadQueue, sizeof(uploadQueue))
  zeroMem(addr parsedForms, sizeof(parsedForms))
  workQueue.open()
  callbackQueue.open()
  workEvents.open()
  uploadQueue.open()
  parsedForms.open()
  result = JobManager(jobs: initTable[string, JobRecord](), retention: retention, startedAt: getTime(),
                      maxPending: maxPending, maxPendingPerTenant: max(1, maxPending div 2),
                      running: true,
                      callbackDelaysMs: @[1_000, 5_000, 30_000],
                      callbackTimeoutMs: 10_000,
                      retryDelays: @[initDuration(minutes = 1), initDuration(minutes = 5),
                                     initDuration(minutes = 30)])
  result.workers.setLen(max(1, workers))
  for i in 0 ..< result.workers.len:
    createThread(result.workers[i], workerLoop)
  result.callbackThreads.setLen(CallbackThreads)
  for i in 0 ..< CallbackThreads:
    createThread(result.callbackThreads[i], callbackLoop)
  result.uploadThreads.setLen(UploadThreads)
  for i in 0 ..< UploadThreads:
    createThread(result.uploadThreads[i], uploadLoop)
  asyncCheck result.pump()

proc parseUpload*(m: JobManager; body: sink string; contentType: string): Future[ref FormParts] =
  ## Splits a multipart form without holding up the server thread.
  let id = randomToken(8)
  result = newFuture[ref FormParts]("parseUpload")
  m.parsing[id] = result
  uploadQueue.send(UploadItem(id: id, contentType: contentType, data: body))

proc submitUpload(m: JobManager; plan: JobPlan; callback: CallbackPlan;
                  upload: ref string; request, uploadId: string; tokenExpiresAt: int64;
                  reference: JsonNode): Future[JobRecord] {.async.} =
  m.prune()
  if m.pending >= m.maxPending:
    raise newException(QueueFullError, "too many jobs are queued (PIXERVER_MAX_PENDING_JOBS is " &
      $m.maxPending & "); retry later")
  if m.pendingBy[plan.tenantId] >= m.maxPendingPerTenant:
    raise newException(QueueFullError, "this tenant has too many jobs queued (PIXERVER_MAX_PENDING_PER_TENANT is " &
      $m.maxPendingPerTenant & "); retry later")
  result = JobRecord(id: plan.jobId, tenantId: plan.tenantId, status: statusQueued,
                     uploadId: uploadId, reference: reference,
                     createdAt: getTime(), callback: callback)
  m.counts.inc("uploads")
  m.counts.inc("upload_bytes", upload[].len)
  if m.db != nil and request.len > 0:
    let bytes = upload[].len
    m.countPending(plan.tenantId, 1) # also while it is being saved
    let saved = newFuture[string]("saveUpload")
    m.saving[result.id] = saved
    uploadQueue.send(UploadItem(id: result.id, path: m.db.uploadPath(result.id),
                                data: move upload[]))
    var problem = await saved # completed with the error, never failed
    if problem.len == 0:
      # No await in here: a try/except around one never frees what it catches.
      try:
        m.db.enqueue(result.id, result.tenantId, $result.toJson(), request, plan.sourceHint,
                     bytes, uploadId, tokenExpiresAt)
      except StateDbError as e:
        problem = if e.msg.len > 0: e.msg else: "the job could not be saved"
    if problem.len > 0:
      m.countPending(plan.tenantId, -1)
      raise newException(StateDbError, problem)
    result.queued = true
    result.maxRetries = m.retryDelays.len
    m.jobs[result.id] = result
    if uploadId.len > 0:
      m.uploads[uploadKey(result.tenantId, uploadId)] = (result.id, tokenExpiresAt)
    m.addWork(WorkItem(plan: plan, path: m.db.uploadPath(result.id),
                       mayRetry: m.rebuild != nil and m.retryDelays.len > 0))
    return
  # One copy into shared memory; the channel then only carries the pointer
  # (sending the string itself would copy it twice more).
  var buffer: pointer = nil
  let len = upload[].len
  if len > 0:
    buffer = allocShared(len)
    copyMem(buffer, addr upload[][0], len)
  m.jobs[result.id] = result
  if uploadId.len > 0:
    m.uploads[uploadKey(result.tenantId, uploadId)] = (result.id, tokenExpiresAt)
  m.persist(result)
  m.countPending(plan.tenantId, 1)
  m.addWork(WorkItem(plan: plan, data: buffer, len: len))

proc submit*(m: JobManager; plan: JobPlan; callback: CallbackPlan;
             data: sink string; request = ""; uploadId = ""; tokenExpiresAt = 0'i64;
             reference: JsonNode = nil): Future[JobRecord] =
  ## Queues a job. Fails with `QueueFullError` when too many jobs are waiting.
  ## With a state database and the client's `request`, the job is saved first
  ## and survives a restart; fails with `StateDbError` when that is impossible.
  let upload = new string
  upload[] = data
  m.submitUpload(plan, callback, upload, request, uploadId, tokenExpiresAt, reference)

proc pendingJobs*(m: JobManager): int = m.pending
proc waitingJobs*(m: JobManager): int = m.waiting.len

proc find*(m: JobManager; tenantId, jobId: string): JobRecord =
  ## Returns the job only when it belongs to `tenantId`.
  let rec = m.jobs.getOrDefault(jobId)
  if rec != nil and rec.tenantId == tenantId: rec else: nil

proc findUpload*(m: JobManager; tenantId, uploadId: string): JobRecord =
  ## The job of the upload that the tenant named `uploadId`.
  let entry = m.uploads.getOrDefault(uploadKey(tenantId, uploadId))
  if entry.jobId.len > 0: m.find(tenantId, entry.jobId) else: nil

proc list*(m: JobManager; tenantId: string; status = ""; uploadIdPrefix = "";
           limit = 50; before = ""): seq[JobRecord] =
  ## A tenant's jobs, newest first; with `before`, those older than that job.
  var ids: seq[string]
  for id, rec in m.jobs:
    if rec.tenantId == tenantId and rec.uploadId.startsWith(uploadIdPrefix) and
        (before.len == 0 or id < before) and
        (status.len == 0 or (if rec.stored != nil: rec.stored{"status"}.getStr() else: $rec.status) == status):
      ids.add id
  ids.sort(order = SortOrder.Descending) # ids start with the time
  for id in ids[0 ..< min(ids.len, limit)]:
    result.add m.jobs[id]

proc workerCount*(m: JobManager): int = m.workers.len
proc knownJobs*(m: JobManager): int = m.jobs.len
proc pendingJobs*(m: JobManager; tenantId: string): int = m.pendingBy[tenantId]

proc finished*(rec: JobRecord): bool =
  ## Its result is final. A job that waits for another attempt is not.
  rec.finishedAt != Time()

proc stop(m: JobManager; rec: JobRecord; why: string) =
  var report = rec.report # keeps what an earlier attempt stored
  report.error = why
  report.outcome = if report.succeeded == 0: outcomeFailed else: outcomePartial
  m.settle(rec, report)

proc cancel*(m: JobManager; rec: JobRecord): bool =
  ## Ends a job that waits for a worker or for its next attempt: it fails with
  ## "cancelled", keeping what was stored, and its callback is sent. False for
  ## a job that a worker has or that is finished.
  if rec.finished:
    return false
  if rec.id in m.waiting:
    m.waiting.del(rec.id)
    rec.nextAttemptAt = Time()
    m.stop(rec, "cancelled")
    return true
  let tenant = rec.tenantId
  for item in m.takeSuspects(jobId = rec.id):
    m.countPending(tenant, -1)
    m.stop(rec, "cancelled")
    return true
  if tenant notin m.backlog:
    return false
  var rest = initDeque[WorkItem]()
  var found = false
  while m.backlog[tenant].len > 0:
    var item = m.backlog[tenant].popFirst()
    if not found and item.plan.jobId == rec.id:
      found = true
      if item.data != nil: deallocShared(item.data)
    else:
      rest.addLast(item)
  if rest.len > 0:
    m.backlog[tenant] = rest
  else:
    m.backlog.del(tenant)
    var turns = initDeque[string]()
    for other in m.turns:
      if other != tenant: turns.addLast(other)
    m.turns = turns
  if found:
    m.countPending(tenant, -1)
    m.stop(rec, "cancelled")
  found

proc retryNow*(m: JobManager; rec: JobRecord): bool =
  ## Makes the next attempt of a waiting job due. False when it does not wait.
  if rec.id notin m.waiting:
    return false
  rec.nextAttemptAt = getTime()
  m.waiting[rec.id] = rec.nextAttemptAt
  try:
    m.db.scheduleRetry(rec.id, rec.attempts, rec.lastAttemptAt.toUnixMs(),
                       rec.nextAttemptAt.toUnixMs())
  except StateDbError as e:
    logError("could not save job ", rec.id, ": ", e.msg)
  m.persist(rec)
  true

proc resendCallback*(m: JobManager; rec: JobRecord): bool =
  ## Sends the callback of a finished job again, or now when it waits for its
  ## next round. False without a callback, and while one is being sent.
  if not rec.finished or rec.callback.url.len == 0:
    return false
  if rec.id in m.callbacksWaiting:
    m.callbacksWaiting.del(rec.id)
  elif rec.callbackStatus == callbackPending:
    return false
  m.queueCallback(rec)
  if rec.stored != nil:
    rec.stored["callback"] = rec.callbackJson()
  m.persist(rec)
  true

proc remove*(m: JobManager; rec: JobRecord): bool =
  ## Forgets a finished job. False while it runs, waits or sends its callback.
  ## Raises `StateDbError` when the database cannot be changed.
  if not rec.finished or rec.callbackStatus == callbackPending:
    return false
  if m.db != nil:
    m.db.deleteJob(rec.id)
  m.dequeue(rec)
  m.jobs.del(rec.id)
  true

proc dropTenant*(m: JobManager; tenantId: string) =
  ## Forgets every job and upload id of a tenant that was removed, so that a
  ## later tenant of the same name starts with nothing. No callbacks are sent.
  ## A job that a worker has runs to its end and is then forgotten too. The
  ## rows in the database go with the tenant (`deleteTenant`).
  var waitingForWorker: seq[string]
  for item in m.takeSuspects(tenantId = tenantId):
    waitingForWorker.add item.plan.jobId
    m.countPending(tenantId, -1)
  if tenantId in m.backlog:
    for item in m.backlog[tenantId]:
      waitingForWorker.add item.plan.jobId
      if item.data != nil: deallocShared(item.data)
      m.countPending(tenantId, -1)
    m.backlog.del(tenantId)
    var turns = initDeque[string]()
    for other in m.turns:
      if other != tenantId: turns.addLast(other)
    m.turns = turns
  var gone: seq[string]
  for id, rec in m.jobs:
    if rec.tenantId == tenantId: gone.add id
  for id in gone:
    let rec = m.jobs[id]
    if not rec.finished and id notin m.waiting and id notin waitingForWorker:
      m.dropped[id] = tenantId # with a worker, or on its way to one
    m.waiting.del(id)
    m.callbacksWaiting.del(id)
    m.jobs.del(id)
    if m.db != nil:
      m.db.deleteUpload(id)
  m.callbackBacklog.del(tenantId)
  var names: seq[string]
  for key in m.uploads.keys:
    if key.startsWith(tenantId & "/"): names.add key
  for key in names: m.uploads.del(key)

proc noteCleanStop*(m: JobManager) =
  ## To be called right before the process ends on request. Running jobs start
  ## again with the next one.
  if m.db == nil:
    return
  var running: seq[string]
  for id, rec in m.jobs:
    if rec.queued and rec.status == statusRunning: running.add id
  try: m.db.noteCleanStop(running)
  except StateDbError as e: logError("could not note the stop: ", e.msg)

proc shutdown*(m: JobManager) =
  ## Stops accepting work, lets workers finish what they were given and joins
  ## them. Work they were not given yet is only kept by the database.
  if not m.running:
    return
  m.running = false
  for _ in 0 ..< m.workers.len:
    workQueue.send(WorkItem())
  joinThreads(m.workers)
  for items in m.backlog.mvalues:
    for item in items:
      if item.data != nil: deallocShared(item.data)
  stopping.store(true) # pending callback retries give up
  for _ in 0 ..< m.callbackThreads.len:
    callbackQueue.send(CallbackItem())
  joinThreads(m.callbackThreads)
  for _ in 0 ..< m.uploadThreads.len:
    uploadQueue.send(UploadItem())
  joinThreads(m.uploadThreads)
  workQueue.close()
  callbackQueue.close()
  uploadQueue.close()
  parsedForms.close()
  workEvents.close()
  managerActive = false
