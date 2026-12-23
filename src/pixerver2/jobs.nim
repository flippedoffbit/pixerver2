## Asynchronous job management.
##
## Jobs run on a pool of worker threads. The async server thread owns the job
## table: workers receive a self-contained `JobPlan` plus the upload bytes
## over a channel and send progress events back, which the server thread
## drains in a polling loop. Nothing shared is mutated across threads.
##
## Results are kept in memory for `retention` after they finish, for polling.
## When the request named a callback URL, the final result is POSTed there
## (with the tenant's callback bearer token) by a small pool of callback
## threads, retried with backoff.

import std/[asyncdispatch, atomics, json, os, strutils, tables, times]

import pixerver2/curl
import pixerver2/httpout
import pixerver2/netpolicy
import pixerver2/pipeline
import pixerver2/spec
import pixerver2/statedb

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
    stored: JsonNode ## restored from the state database after a restart

  WorkItem = object
    plan: JobPlan
    data: pointer ## allocShared buffer owned by the worker once sent
    len: int

  CallbackItem = object
    jobId: string        ## empty: shutdown sentinel
    url, token, body: string
    delaysMs: seq[int]
    timeoutMs: int
    allowPrivate: bool

  WorkEventKind = enum
    eventStarted
    eventFinished
    eventCallbackAttempt
    eventCallbackDone

  WorkEvent = object
    kind: WorkEventKind
    jobId: string
    report: JobReport
    delivered: bool
    attempts: int
    error: string

  JobManager* = ref object
    jobs: Table[string, JobRecord]
    workers: seq[Thread[void]]
    callbackThreads: seq[Thread[void]]
    pending: int
    running: bool
    retention*: Duration
    maxPending*: int
    callbackDelaysMs*: seq[int] ## waits before each retry
    callbackTimeoutMs*: int
    allowPrivateNetworks*: bool ## let callbacks reach private addresses
    db*: StateDb ## when set, job records are saved for polling across restarts

const CallbackThreads = 4

var
  workQueue: Channel[WorkItem]
  callbackQueue: Channel[CallbackItem]
  workEvents: Channel[WorkEvent]
  stopping: Atomic[bool]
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
  if rec.stored != nil:
    result = rec.stored.copy()
    if not includeCallback and result.hasKey("callback"):
      result.delete("callback")
    return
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
    result.error = e.msg # a refusal will not change on retry
    return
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
      event = WorkEvent(kind: eventCallbackDone, jobId: item.jobId,
                        error: "callback failed: " & e.msg)
    workEvents.send(event)

proc queueCallback(m: JobManager; rec: JobRecord) =
  rec.callbackStatus = callbackPending
  callbackQueue.send(CallbackItem(
    jobId: rec.id, url: rec.callback.url, token: rec.callback.token,
    body: $rec.toJson(includeCallback = false), delaysMs: m.callbackDelaysMs,
    timeoutMs: m.callbackTimeoutMs, allowPrivate: m.allowPrivateNetworks))

# ---------------------------------------------------------------------------
# Persistence

proc toUnixMs(t: Time): int64 =
  if t == Time(): 0'i64 else: t.toUnix() * 1000 + t.nanosecond div 1_000_000

proc persist(m: JobManager; rec: JobRecord) =
  if m.db == nil:
    return
  try:
    m.db.saveJob(rec.id, rec.tenantId, rec.finishedAt.toUnixMs(), $rec.toJson())
  except StateDbError as e:
    echo "pixerver2: could not save job ", rec.id, ": ", e.msg

proc restoreJobs*(m: JobManager): int =
  ## Loads saved job records so they can still be polled. Jobs that were
  ## queued or running when the service stopped are marked failed, and
  ## callbacks still pending are marked failed too (they are not resent).
  if m.db == nil:
    return
  let cutoff = (getTime() - m.retention).toUnixMs()
  m.db.pruneJobs(cutoff)
  for (id, tenantId, finishedAtMs, record) in m.db.jobs():
    var view: JsonNode
    try:
      view = parseJson(record)
    except JsonParsingError:
      continue
    var finished = finishedAtMs
    var changed = false
    if finished == 0:
      finished = getTime().toUnixMs()
      view["status"] = %"failed"
      view["error"] = %"the service restarted before this job finished; submit it again"
      view["finishedAt"] = %getTime().utc.format("yyyy-MM-dd'T'HH:mm:ss'.'fff'Z'")
      changed = true
    if view.hasKey("callback") and view["callback"]{"status"}.getStr() == "pending":
      view["callback"]["status"] = %"failed"
      view["callback"]["error"] = %"the service restarted before the callback was delivered"
      changed = true
    var status = statusFailed
    try: status = parseEnum[JobStatus](view{"status"}.getStr())
    except ValueError: discard
    let rec = JobRecord(id: id, tenantId: tenantId, stored: view, status: status,
                        finishedAt: fromUnix(finished div 1000) +
                                    initDuration(milliseconds = finished mod 1000),
                        callbackStatus: callbackNone)
    m.jobs[id] = rec
    if changed:
      try: m.db.saveJob(id, tenantId, finished, $view)
      except StateDbError: discard
    inc result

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
      m.queueCallback(rec)
    m.persist(rec)
  of eventCallbackAttempt:
    rec.callbackAttempts = event.attempts
  of eventCallbackDone:
    rec.callbackAttempts = event.attempts
    rec.callbackError = event.error
    rec.callbackStatus = if event.delivered: callbackDelivered else: callbackFailed
    m.persist(rec)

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
  if m.db != nil and expired.len > 0:
    try: m.db.pruneJobs(cutoff.toUnixMs())
    except StateDbError as e: echo "pixerver2: could not prune jobs: ", e.msg

proc newJobManager*(workers: int; retention = initDuration(hours = 24);
                    maxPending = 1000): JobManager =
  ## Starts `workers` processing threads. Only one manager may be active per
  ## process because the work channels are process-wide.
  if managerActive:
    raise newException(ValueError, "a JobManager is already running in this process")
  managerActive = true
  stopping.store(false)
  workQueue.open()
  callbackQueue.open()
  workEvents.open()
  result = JobManager(jobs: initTable[string, JobRecord](), retention: retention,
                      maxPending: maxPending, running: true,
                      callbackDelaysMs: @[1_000, 5_000, 30_000],
                      callbackTimeoutMs: 10_000)
  result.workers.setLen(max(1, workers))
  for i in 0 ..< result.workers.len:
    createThread(result.workers[i], workerLoop)
  result.callbackThreads.setLen(CallbackThreads)
  for i in 0 ..< CallbackThreads:
    createThread(result.callbackThreads[i], callbackLoop)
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
  m.persist(result)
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
  stopping.store(true) # pending callback retries give up
  for _ in 0 ..< m.callbackThreads.len:
    callbackQueue.send(CallbackItem())
  joinThreads(m.callbackThreads)
  workQueue.close()
  callbackQueue.close()
  workEvents.close()
  managerActive = false
