## Asynchronous job management.
##
## Jobs run on a pool of worker threads. The async server thread owns the job
## table: workers receive a self-contained `JobPlan` plus the upload bytes
## over a channel and send progress events back, which the server thread
## drains in a polling loop. Nothing shared is mutated across threads.
##
## Results are kept in memory for `retention` after they finish, for polling.
## When the request named a callback URL, the final result is POSTed there
## (with the tenant's callback bearer token) and retried with backoff.

import std/[asyncdispatch, httpclient, json, tables, times]
when defined(ssl):
  import std/net

import pixerver2/netpolicy
import pixerver2/pipeline
import pixerver2/spec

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
    status*: JobStatus
    createdAt*, startedAt*, finishedAt*: Time
    report*: JobReport
    callback: CallbackPlan
    callbackStatus*: CallbackStatus
    callbackAttempts*: int
    callbackError*: string

  WorkItem = object
    plan: JobPlan
    data: pointer ## allocShared buffer owned by the worker once sent
    len: int

  WorkEventKind = enum
    eventStarted
    eventFinished

  WorkEvent = object
    kind: WorkEventKind
    jobId: string
    report: JobReport

  JobManager* = ref object
    jobs: Table[string, JobRecord]
    workers: seq[Thread[void]]
    pending: int
    running: bool
    retention*: Duration
    maxPending*: int
    callbackDelaysMs*: seq[int] ## waits before each retry
    callbackTimeoutMs*: int
    allowPrivateNetworks*: bool ## let callbacks reach private addresses
    when defined(ssl):
      sslContext: SslContext

var
  workQueue: Channel[WorkItem]
  workEvents: Channel[WorkEvent]
  managerActive = false

proc workerLoop() {.thread.} =
  while true:
    let item = workQueue.recv()
    if item.plan.jobId.len == 0: # shutdown sentinel
      break
    workEvents.send(WorkEvent(kind: eventStarted, jobId: item.plan.jobId))
    var report: JobReport
    try:
      if item.len > 0:
        report = processJob(item.plan,
          toOpenArray(cast[ptr UncheckedArray[uint8]](item.data), 0, item.len - 1))
      else:
        report = processJob(item.plan, newSeq[uint8]())
    except CatchableError as e:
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
  else: result["error"] = %d.error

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

proc toJson*(rec: JobRecord; includeCallback = true): JsonNode =
  ## Public view of a job. Never includes resolved keys or credentials.
  result = %*{
    "jobId": rec.id,
    "status": $rec.status,
    "createdAt": isoTime(rec.createdAt),
    "startedAt": isoTime(rec.startedAt),
    "finishedAt": isoTime(rec.finishedAt),
  }
  if rec.status in {statusSucceeded, statusPartial, statusFailed}:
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
    result["summary"] = %*{"succeeded": r.succeeded, "failed": r.failed,
                           "processingMs": r.processingMs}
  if includeCallback and rec.callback.url.len > 0:
    result["callback"] = %*{"status": $rec.callbackStatus,
                            "attempts": rec.callbackAttempts}
    if rec.callbackError.len > 0:
      result["callback"]["error"] = %rec.callbackError

# ---------------------------------------------------------------------------
# Callbacks

proc newCallbackClient(m: JobManager): AsyncHttpClient =
  when defined(ssl):
    # Created on first use: verifies peers against SSL_CERT_FILE/SSL_CERT_DIR
    # when set, otherwise the usual system CA bundle locations.
    if m.sslContext == nil:
      m.sslContext = newContext(verifyMode = CVerifyPeerUseEnvVars)
    newAsyncHttpClient(userAgent = "pixerver2", sslContext = m.sslContext)
  else:
    newAsyncHttpClient(userAgent = "pixerver2")

proc deliverCallback(m: JobManager; rec: JobRecord) {.async.} =
  let body = $rec.toJson(includeCallback = false)
  try:
    checkDestination(NetPolicy(allowPrivate: m.allowPrivateNetworks), rec.callback.url,
                     "callbackUrl")
  except NetPolicyError as e:
    # A policy refusal will not change on retry.
    rec.callbackAttempts = 0
    rec.callbackError = e.msg
    rec.callbackStatus = callbackFailed
    return
  for attempt in 0 .. m.callbackDelaysMs.len:
    if attempt > 0:
      await sleepAsync(m.callbackDelaysMs[attempt - 1])
    inc rec.callbackAttempts
    var client: AsyncHttpClient
    try:
      client = m.newCallbackClient()
      client.headers = newHttpHeaders({"Content-Type": "application/json",
                                       "X-Pixerver-Job": rec.id})
      if rec.callback.token.len > 0:
        client.headers["Authorization"] = "Bearer " & rec.callback.token
      let fut = client.request(rec.callback.url, HttpPost, body)
      if await withTimeout(fut, m.callbackTimeoutMs):
        let code = fut.read().code.int
        if code in 200 .. 299:
          rec.callbackStatus = callbackDelivered
          rec.callbackError = ""
          return
        rec.callbackError = "callback endpoint returned HTTP " & $code
      else:
        rec.callbackError = "callback timed out after " & $m.callbackTimeoutMs & " ms"
    except CatchableError as e:
      rec.callbackError = "callback failed: " & e.msg
    finally:
      if client != nil:
        client.close()
  rec.callbackStatus = callbackFailed

# ---------------------------------------------------------------------------
# Manager

proc handle(m: JobManager; event: WorkEvent) =
  let rec = m.jobs.getOrDefault(event.jobId)
  if rec == nil:
    return
  case event.kind
  of eventStarted:
    rec.status = statusRunning
    rec.startedAt = getTime()
  of eventFinished:
    dec m.pending
    rec.report = event.report
    rec.finishedAt = getTime()
    rec.status =
      case event.report.outcome
      of outcomeSucceeded: statusSucceeded
      of outcomePartial: statusPartial
      of outcomeFailed: statusFailed
    if rec.callback.url.len > 0:
      rec.callbackStatus = callbackPending
      asyncCheck m.deliverCallback(rec)

proc pump(m: JobManager) {.async.} =
  while m.running:
    while true:
      let (ok, event) = workEvents.tryRecv()
      if not ok:
        break
      m.handle(event)
    await sleepAsync(10)

proc prune(m: JobManager) =
  let cutoff = getTime() - m.retention
  var expired: seq[string]
  for id, rec in m.jobs:
    if rec.finishedAt != Time() and rec.finishedAt < cutoff and
        rec.callbackStatus != callbackPending:
      expired.add id
  for id in expired:
    m.jobs.del(id)

proc newJobManager*(workers: int; retention = initDuration(hours = 24);
                    maxPending = 1000): JobManager =
  ## Starts `workers` processing threads. Only one manager may be active per
  ## process because the work channels are process-wide.
  if managerActive:
    raise newException(ValueError, "a JobManager is already running in this process")
  managerActive = true
  workQueue.open()
  workEvents.open()
  result = JobManager(jobs: initTable[string, JobRecord](), retention: retention,
                      maxPending: maxPending, running: true,
                      callbackDelaysMs: @[1_000, 5_000, 30_000],
                      callbackTimeoutMs: 10_000)
  result.workers.setLen(max(1, workers))
  for i in 0 ..< result.workers.len:
    createThread(result.workers[i], workerLoop)
  asyncCheck result.pump()

proc submit*(m: JobManager; plan: JobPlan; callback: CallbackPlan;
             data: string): JobRecord =
  ## Queues a job. Raises `QueueFullError` when too many jobs are waiting.
  m.prune()
  if m.pending >= m.maxPending:
    raise newException(QueueFullError, "too many jobs are queued; retry later")
  result = JobRecord(id: plan.jobId, tenantId: plan.tenantId, status: statusQueued,
                     createdAt: getTime(), callback: callback)
  # One copy into shared memory; the channel then only carries the pointer
  # (sending the string itself would copy it twice more).
  var buffer: pointer = nil
  if data.len > 0:
    buffer = allocShared(data.len)
    copyMem(buffer, unsafeAddr data[0], data.len)
  m.jobs[result.id] = result
  inc m.pending
  workQueue.send(WorkItem(plan: plan, data: buffer, len: data.len))

proc find*(m: JobManager; tenantId, jobId: string): JobRecord =
  ## Returns the job only when it belongs to `tenantId`.
  let rec = m.jobs.getOrDefault(jobId)
  if rec != nil and rec.tenantId == tenantId: rec else: nil

proc shutdown*(m: JobManager) =
  ## Stops accepting work, lets workers finish their current job and joins them.
  if not m.running:
    return
  m.running = false
  for _ in 0 ..< m.workers.len:
    workQueue.send(WorkItem())
  joinThreads(m.workers)
  workQueue.close()
  workEvents.close()
  managerActive = false
