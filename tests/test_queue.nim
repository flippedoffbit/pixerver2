## The job queue across restarts. The state a crash leaves behind is written
## directly; tests/test_daemon.nim kills the real program.

import std/[asyncdispatch, asynchttpserver, asyncnet, json, os, strutils, tables, times]
import unittest

import pixerver2/[api, ids, imagecodecs, jobs, pipeline, rawimage, spec, statedb, tenants]
import fakes

const HookPort = 18795
let dir = getTempDir() / ("pixerver-queue-" & $getCurrentProcessId())
removeDir(dir)
createDir(dir)
let (hookServer, hooks) = startHookServer(HookPort)

let upload = block:
  var image = initRawImage(40, 30)
  image.alphaMode = alphaNone
  let data = encode(codecPng, image)
  var text = newString(data.len)
  copyMem(addr text[0], unsafeAddr data[0], data.len)
  text

proc request(callback = false; store = false): JsonNode =
  result = %*{"backends": {"directory": {"configKey": "dir"}},
              "resolutions": {"small": {"width": 20}},
              "conversionJobs": [{"type": "png", "resolutions": ["small"],
                                  "destinationBackends": ["directory"]}]}
  if store:
    result["backends"]["http"] = %*{"configKey": "store"}
    result["conversionJobs"][0]["destinationBackends"].add %"http"
  if callback:
    result["callbackUrl"] = %("http://127.0.0.1:" & $HookPort & "/done")
    result["callbackCredentialsKey"] = %"cb"

proc start(db: StateDb; withKeys = true; workers = 1): App =
  let manager = newJobManager(workers)
  manager.db = db
  result = newApp(manager, dir / "data", "", allowPrivateNetworks = true)
  result.db = db
  discard result.tenants.upsertTenant("acme", "acme-token-0123456789abcdefgh")
  if withKeys:
    result.tenants.getTenant("acme").setKey("dir", """{"path": "out"}""")
    result.tenants.getTenant("acme").setKey("cb", "hook-secret")
    result.tenants.getTenant("acme").setKey("store", """{"url": "http://127.0.0.1:18796/up/"}""")

proc save(db: StateDb; callback = false; data = upload; store = false; tenant = "acme";
          hook = ""): string =
  ## A job as `submit` saves it, before a worker had it.
  result = newJobId()
  saveUpload(db.uploadPath(result), data)
  var spec = request(callback, store)
  if hook.len > 0: spec["callbackUrl"] = %hook
  db.enqueue(result, tenant, $(%*{"jobId": result, "status": "queued",
    "createdAt": "2026-01-02T03:04:05.678Z"}), $spec, "image/png", data.len)

proc settled(app: App; id: string): JsonNode =
  for _ in 0 ..< 500:
    let job = app.jobs.find("acme", id).toJson()
    if job["status"].getStr() notin ["queued", "running"] and
        job{"callback", "status"}.getStr() != "pending":
      return job
    waitFor sleepAsync(10)
  raise newException(AssertionDefect, "the job did not settle")

proc deliveries(id: string): int =
  for h in hooks.hooks:
    if id in h.body: inc result

proc files(db: StateDb): int =
  for _ in walkDir(db.uploadDir): inc result

suite "job queue":
  let db = openStateDb(dir / "state.db")

  test "a submitted job is saved, and removed when it is done":
    let app = start(db)
    let id = newJobId()
    let tenant = app.tenants.getTenant("acme")
    let (plan, callback) = buildPlan(tenant, request(true), id, app.dataDir, "image/png",
                                     allowPrivateNetworks = true)
    discard waitFor app.jobs.submit(plan, callback, upload, $request(true))
    check db.queuedJobs()[id].bytes == upload.len
    check readFile(db.uploadPath(id)) == upload
    check getFilePermissions(db.uploadDir) == {fpUserRead, fpUserWrite, fpUserExec}
    check "hook-secret" notin db.queuedJobs()[id].request
    check app.settled(id)["status"].getStr() == "succeeded"
    check db.queuedJobs().len == 0
    check db.files() == 0
    app.jobs.shutdown()

  test "unfinished jobs run after a restart, under the same id":
    let first = db.save(callback = true)
    let second = db.save()
    db.countStart(second) # it was running
    let app = start(db)
    check app.restoreJobs() >= 2
    check app.jobs.pendingJobs == 2
    for id in [first, second]:
      let job = app.settled(id)
      checkpoint($job)
      check job["status"].getStr() == "succeeded"
      check job["createdAt"].getStr() == "2026-01-02T03:04:05.678Z"
      check fileExists(dir / "data" / "tenants" / "acme" / "out" / id / "png" / "small.png")
    check deliveries(first) == 1
    check db.queuedJobs().len == 0
    check db.files() == 0
    app.jobs.shutdown()

  test "a callback that was not delivered is sent again":
    let id = db.save(callback = true)
    db.saveJob(id, "acme", getTime().toUnix() * 1000,
               $(%*{"jobId": id, "status": "partial", "callback": {"status": "pending", "attempts": 2}}))
    let app = start(db)
    discard app.restoreJobs()
    let job = app.settled(id)
    check job["status"].getStr() == "partial"
    check job["callback"] == %*{"status": "delivered", "attempts": 3} # 2 before the restart
    check deliveries(id) == 1
    check db.queuedJobs().len == 0
    check db.files() == 0
    app.jobs.shutdown()

  test "a job that keeps stopping the service is given up, with a callback":
    let id = db.save(callback = true)
    for _ in 1 .. 3: db.countStart(id)
    let early = db.save()
    for _ in 1 .. 10: db.countRestart()
    let app = start(db)
    discard app.restoreJobs()
    check app.jobs.pendingJobs == 0
    check "stopped 3 times" in app.settled(id)["error"].getStr()
    check "restarted 10 times" in app.settled(early)["error"].getStr()
    check deliveries(id) == 1
    check db.queuedJobs().len == 0
    check db.files() == 0
    app.jobs.shutdown()

  test "what was running when the service died runs again, apart from the rest":
    let first = db.save()
    let second = db.save()
    let bystander = db.save()
    db.countStart(first)
    db.countStart(second)
    let app = start(db, workers = 4) # room for all three at once
    discard app.restoreJobs()
    check app.jobs.pendingJobs == 3
    for id in [first, second, bystander]:
      check app.settled(id)["status"].getStr() == "succeeded"
    # Each of the two that had started ran while nothing else did, so that a
    # crash would have counted against it alone.
    proc at(id, member: string): string = app.jobs.find("acme", id).toJson()[member].getStr()
    for suspect in [first, second]:
      for other in [first, second, bystander]:
        if other != suspect:
          checkpoint(suspect & " and " & other)
          check at(suspect, "finishedAt") <= at(other, "startedAt") or
                at(other, "finishedAt") <= at(suspect, "startedAt")
    check app.jobs.pendingJobs == 0
    app.jobs.shutdown()

  test "one of them can be cancelled while it waits its turn":
    let running = db.save()
    let waiting = db.save()
    db.countStart(running)
    db.countStart(waiting)
    let app = start(db)
    discard app.restoreJobs()
    discard app.jobs.cancel(app.jobs.find("acme", waiting))
    check app.settled(running)["status"].getStr() == "succeeded"
    let ended = app.settled(waiting)
    # Cancelled, unless a worker had it already.
    check ended["status"].getStr() == "succeeded" or ended["error"].getStr() == "cancelled"
    check app.jobs.pendingJobs == 0
    check db.queuedJobs().len == 0
    app.jobs.shutdown()

  test "an ordinary stop does not count as a crash":
    let running = db.save()
    let queued = db.save()
    for _ in 1 .. 12:
      db.countRestart()
      db.countStart(running)
      db.noteCleanStop([running])
    for id in [running, queued]:
      check db.queuedJobs()[id].starts == 0
      check db.queuedJobs()[id].restarts == 0
    let app = start(db)
    discard app.restoreJobs()
    for id in [running, queued]:
      check app.settled(id)["status"].getStr() == "succeeded"
    app.jobs.shutdown()

  test "tenants take turns, and one cannot fill the queue":
    var many: seq[string]
    for _ in 1 .. 12: many.add db.save()
    sleep(5) # ids sort by the millisecond
    let single = db.save(tenant = "globex")
    var order: seq[string]
    for (id, _, _, _) in db.jobs():
      if id == single or id in many: order.add id
    check order[^1] == single # it is last in line
    let app = start(db)
    discard app.tenants.upsertTenant("globex", "globex-token-0123456789abcdef")
    app.tenants.getTenant("globex").setKey("dir", """{"path": "out"}""")
    discard app.restoreJobs()
    for id in many: discard app.settled(id)
    let other = app.jobs.find("globex", single)
    check other.status == statusSucceeded
    var before = 0
    for id in many:
      if app.jobs.find("acme", id).finishedAt < other.finishedAt: inc before
    checkpoint($before & " jobs of the other tenant went first")
    check before <= 3

    app.jobs.maxPendingPerTenant = 2
    proc submit(tenant: string): Future[JobRecord] =
      let id = newJobId()
      let (plan, callback) = buildPlan(app.tenants.getTenant(tenant), request(), id, app.dataDir, "")
      app.jobs.submit(plan, callback, upload, $request())
    let accepted = @[submit("acme"), submit("acme")]
    let refused = submit("acme")
    let others = submit("globex")
    expect QueueFullError:
      discard waitFor refused
    for f in accepted: discard app.settled((waitFor f).id)
    discard waitFor others
    while app.jobs.pendingJobs > 0: waitFor sleepAsync(10)
    discard app.settled((waitFor submit("acme")).id) # there is room again
    app.jobs.shutdown()
    check db.queuedJobs().len == 0

  test "an undelivered callback waits in the retry queue, also across a restart":
    let id = db.save(hook = "http://127.0.0.1:18797/done")
    proc begin(): App =
      result = start(db)
      result.jobs.callbackDelaysMs = @[10, 10, 10]
      result.jobs.retryDelays = @[initDuration(seconds = 3)]
      discard result.restoreJobs()
    var app = begin()
    while app.jobs.find("acme", id).toJson(){"callback", "nextAttemptAt"} == nil:
      waitFor sleepAsync(10)
    let before = app.jobs.find("acme", id).toJson()
    checkpoint($before)
    check before["status"].getStr() == "succeeded" # the result does not wait for it
    check before["callback"]["status"].getStr() == "pending"
    check before["callback"]["attempts"].getInt() == 3
    check before["callback"]["error"].getStr().len > 0
    app.jobs.shutdown()

    app = begin()
    let after = app.jobs.find("acme", id).toJson()
    check after["callback"]["nextAttemptAt"] == before["callback"]["nextAttemptAt"]
    check app.jobs.pendingJobs == 0 # the job itself does not run again
    let (_, late) = startHookServer(18797)
    let done = app.settled(id)
    check done["callback"] == %*{"status": "delivered", "attempts": 4}
    check late.hooks.len == 1
    check db.queuedJobs().len == 0
    check db.files() == 0
    app.jobs.shutdown()

  test "a callback that waits for its next try is sent when asked":
    let id = db.save(hook = "http://127.0.0.1:18798/done")
    let app = start(db)
    app.jobs.callbackDelaysMs = @[10]
    app.jobs.retryDelays = @[initDuration(hours = 1)]
    discard app.restoreJobs()
    let rec = app.jobs.find("acme", id)
    while rec.toJson(){"callback", "nextAttemptAt"} == nil: waitFor sleepAsync(10)
    check not app.jobs.remove(rec) # not while its callback is owed
    let (_, late) = startHookServer(18798)
    check app.jobs.resendCallback(rec) # an hour early
    let done = app.settled(id)
    checkpoint($done)
    check done["callback"]["status"].getStr() == "delivered"
    check not done["callback"].hasKey("nextAttemptAt")
    check late.hooks.len == 1
    check db.queuedJobs().len == 0
    check db.files() == 0
    check app.jobs.resendCallback(rec) # and once more after it was delivered
    while late.hooks.len < 2: waitFor sleepAsync(10)
    check app.settled(id)["callback"]["status"].getStr() == "delivered"
    check app.jobs.remove(rec)
    app.jobs.shutdown()

  test "callbacks are given up after the last retry":
    let id = db.save(hook = "http://127.0.0.1:" & $HookPort & "/fail")
    let app = start(db)
    app.jobs.callbackDelaysMs = @[10]
    app.jobs.retryDelays = @[initDuration(), initDuration()]
    discard app.restoreJobs()
    let done = app.settled(id)
    check done["status"].getStr() == "succeeded"
    check done["callback"]["status"].getStr() == "failed"
    check done["callback"]["attempts"].getInt() == 6
    check "HTTP 500" in done["callback"]["error"].getStr()
    check not done["callback"].hasKey("nextAttemptAt")
    check db.queuedJobs().len == 0
    check db.files() == 0
    app.jobs.shutdown()

  test "a resumed upload keeps the tenant's name for it, and its token stays used":
    let id = newJobId()
    saveUpload(db.uploadPath(id), upload)
    db.enqueue(id, "acme", $(%*{"jobId": id, "uploadId": "avatar-42", "reference": {"record": 7},
                                "status": "queued", "createdAt": "2026-01-02T03:04:05.678Z"}),
               $request(), "image/png", upload.len, "avatar-42", getTime().toUnix() + 600)
    var app = start(db)
    discard app.restoreJobs()
    check app.jobs.uploadInUse("acme", "avatar-42") == (true, id)
    check not app.jobs.reserveUpload("acme", "avatar-42", 0)
    check app.jobs.reserveUpload("globex", "avatar-42", 0) # names are per tenant
    let done = app.settled(id)
    check done["status"].getStr() == "succeeded"
    check done["uploadId"].getStr() == "avatar-42"
    check done["reference"] == %*{"record": 7}
    check app.jobs.findUpload("acme", "avatar-42").id == id
    check app.jobs.findUpload("globex", "avatar-42") == nil
    check fileExists(dir / "data" / "tenants" / "acme" / "out" / "avatar-42" / "png" / "small.png")
    check not dirExists(dir / "data" / "tenants" / "acme" / "out" / id)
    app.jobs.shutdown()

    app = start(db) # finished now, and still known
    discard app.restoreJobs()
    check app.jobs.uploadInUse("acme", "avatar-42") == (true, id)
    check app.jobs.findUpload("acme", "avatar-42").toJson()["reference"] == %*{"record": 7}
    # An upload that was refused gives its name back; one in progress holds it.
    check app.jobs.reserveUpload("acme", "avatar-43", 0)
    check app.jobs.uploadInUse("acme", "avatar-43") == (true, "")
    app.jobs.releaseUpload("acme", "avatar-43")
    check not app.jobs.uploadInUse("acme", "avatar-43").used
    app.jobs.releaseUpload("acme", "avatar-42") # not that of a job
    check app.jobs.uploadInUse("acme", "avatar-42").used
    app.jobs.shutdown()

  test "what cannot be resumed fails with the reason":
    let lost = db.save()
    removeFile(db.uploadPath(lost))
    let cut = db.save()
    writeFile(db.uploadPath(cut), upload[0 .. 20])
    var app = start(db)
    discard app.restoreJobs()
    for id in [lost, cut]:
      check app.settled(id)["status"].getStr() == "failed"
      check "upload was lost" in app.settled(id)["error"].getStr()
    app.jobs.shutdown()

    let keyless = db.save()
    app = start(db, withKeys = false)
    discard app.restoreJobs()
    check "could not be resumed" in app.settled(keyless)["error"].getStr()
    app.jobs.shutdown()
    check db.queuedJobs().len == 0
    check db.files() == 0

  test "the original is kept privately, without a second copy, unless told not to":
    let app = start(db)
    let tenant = app.tenants.getTenant("acme")
    proc run(change: proc(spec: JsonNode)): (string, JsonNode) =
      let id = newJobId()
      var spec = request()
      change(spec)
      let (plan, callback) = buildPlan(tenant, spec, id, app.dataDir, "")
      discard waitFor app.jobs.submit(plan, callback, upload, $spec)
      (id, app.settled(id))

    let (id, done) = run(proc(spec: JsonNode) = discard)
    check done["original"][0]["backend"].getStr() == "private"
    check done["original"][0]["location"].getStr() == "originals/acme/" & id & ".png"
    check done["summary"]["succeeded"].getInt() == 1 # only the output counts
    proc kept(id: string): string = app.dataDir / "originals" / "acme" / id & ".png"
    check readFile(kept(id)) == upload
    check getFilePermissions(app.dataDir / "originals") == {fpUserRead, fpUserWrite, fpUserExec}
    check db.files() == 0

    for off in [%false, %*{"keep": false}]:
      let (id, done) = run(proc(spec: JsonNode) = spec["keepOriginal"] = off)
      check done["original"].len == 0
      check not fileExists(kept(id))
    let (named, there) = run(proc(spec: JsonNode) =
      spec["keepOriginal"] = %*{"destinationBackend": "directory"})
    check there["original"][0]["backend"].getStr() == "directory"
    check not fileExists(kept(named))
    check not buildPlan(tenant, request(), id, app.dataDir, "", keepOriginals = false).plan.keepOriginal
    app.jobs.shutdown()

  test "a failed write is tried again, alone, and the upload is kept until then":
    let id = db.save(callback = true, store = true)
    let app = start(db)
    app.jobs.retryDelays = @[initDuration(seconds = 1), initDuration(seconds = 1)]
    discard app.restoreJobs()
    let rec = app.jobs.find("acme", id)
    while rec.attempts == 0: waitFor sleepAsync(10)
    let waiting = rec.toJson()
    checkpoint($waiting)
    check waiting["status"].getStr() == "queued"
    check waiting["retry"]["count"].getInt() == 0
    check waiting["retry"]["max"].getInt() == 2
    check waiting["retry"]["lastAttemptAt"].getStr().len > 0
    check waiting["retry"]["nextAttemptAt"].getStr() > waiting["retry"]["lastAttemptAt"].getStr()
    check waiting["passed"].len == waiting["summary"]["succeeded"].getInt()
    check waiting["passed"][0]["backend"].getStr() == "directory"
    check waiting["failed"].len == 1
    check waiting["failed"][0]["backend"].getStr() == "http"
    check db.queuedJobs()[id].nextAttemptAt > db.queuedJobs()[id].lastAttemptAt
    check waiting["outputs"][0]["destinations"][0]["status"].getStr() == "stored"
    check waiting["outputs"][0]["destinations"][1]["status"].getStr() == "failed"
    check deliveries(id) == 0
    check fileExists(db.uploadPath(id))
    check db.queuedJobs()[id].starts == 0
    for (saved, _, finishedAt, record) in db.jobs(): # what a poll after a restart is built from
      if saved == id:
        check finishedAt == 0
        check "nextAttemptAt" in record

    # The stored output must not be written again.
    let stored = dir / "data" / "tenants" / "acme" / "out" / id / "png" / "small.png"
    removeFile(stored)
    let (storeServer, store) = startStoreServer(18796)
    let done = app.settled(id)
    checkpoint($done)
    check done["status"].getStr() == "succeeded"
    check done["retry"]["count"].getInt() == 1
    check done["retry"]["nextAttemptAt"].kind == JNull
    check done["failed"].len == 0
    check store.requests.len == 1
    check not fileExists(stored)
    check deliveries(id) == 1
    check db.queuedJobs().len == 0
    check db.files() == 0
    app.jobs.shutdown()

  test "a waiting job is tried again at once, or cancelled":
    let again = db.save(callback = true, store = true)
    let dropped = db.save(callback = true, store = true)
    let app = start(db)
    app.tenants.getTenant("acme").setKey("store", """{"url": "http://127.0.0.1:9/"}""")
    app.jobs.retryDelays = @[initDuration(hours = 1)]
    discard app.restoreJobs()
    let first = app.jobs.find("acme", again)
    let second = app.jobs.find("acme", dropped)
    check not app.jobs.retryNow(first) # it does not wait yet
    while first.attempts == 0 or second.attempts == 0: waitFor sleepAsync(10)
    check app.jobs.waitingJobs == 2
    check not first.finished
    check not app.jobs.remove(first)
    check not app.jobs.resendCallback(first)

    check app.jobs.retryNow(first)
    check db.queuedJobs()[again].nextAttemptAt <= getTime().toUnix() * 1000 + 999 # also after a restart
    let done = app.settled(again) # an hour early
    checkpoint($done)
    check done["status"].getStr() == "partial"
    check done["retry"]["count"].getInt() == 1
    check deliveries(again) == 1
    check not app.jobs.retryNow(first)
    check not app.jobs.cancel(first)

    check app.jobs.cancel(second)
    let gone = app.settled(dropped)
    checkpoint($gone)
    check gone["status"].getStr() == "partial" # what was stored stays stored
    check gone["error"].getStr() == "cancelled"
    check gone["retry"]["nextAttemptAt"].kind == JNull
    check gone["passed"].len == 1
    check deliveries(dropped) == 1
    check app.jobs.waitingJobs == 0
    check not app.jobs.cancel(second)
    check db.queuedJobs().len == 0
    check db.files() == 0
    app.jobs.shutdown()

  test "a job that waits for a worker is cancelled, others are not":
    var ids: seq[string]
    for _ in 1 .. 5:
      ids.add db.save()
      sleep(2)
    let app = start(db)
    discard app.restoreJobs() # one worker: two are given out, three wait
    let last = app.jobs.find("acme", ids[^1])
    check app.jobs.cancel(last)
    check app.jobs.pendingJobs == 4
    let gone = app.settled(ids[^1])
    check gone["status"].getStr() == "failed"
    check gone["error"].getStr() == "cancelled"
    check not app.jobs.cancel(last)
    for id in ids[0 .. ^2]:
      check app.settled(id)["status"].getStr() == "succeeded"
    while app.jobs.pendingJobs > 0: waitFor sleepAsync(10)
    check not fileExists(dir / "data" / "tenants" / "acme" / "out" / ids[^1] / "png" / "small.png")
    check fileExists(dir / "data" / "tenants" / "acme" / "out" / ids[0] / "png" / "small.png")
    # A finished job is forgotten when asked, and only then.
    check app.jobs.remove(last)
    check app.jobs.find("acme", ids[^1]) == nil
    for (id, _, _, _) in db.jobs(): check id != ids[^1]
    check db.queuedJobs().len == 0
    check db.files() == 0
    app.jobs.shutdown()

  test "retries end, also across restarts, and permanent errors have none":
    let id = db.save(callback = true, store = true)
    db.scheduleRetry(id, 1, 1_000, 0) # stopped during its first retry
    let bad = db.save(data = "not an image")
    let app = start(db)
    app.tenants.getTenant("acme").setKey("store", """{"url": "http://127.0.0.1:9/"}""")
    app.jobs.retryDelays = @[initDuration(seconds = 1)]
    discard app.restoreJobs()
    let done = app.settled(id)
    check done["status"].getStr() == "partial"
    check done["retry"]["count"].getInt() == 1
    check deliveries(id) == 1
    check app.settled(bad)["retry"]["count"].getInt() == 0
    check db.queuedJobs().len == 0
    check db.files() == 0
    app.jobs.shutdown()

  test "the retry queue and what is stored survive a restart":
    let id = db.save(store = true)
    var app = start(db)
    app.tenants.getTenant("acme").setKey("store", """{"url": "http://127.0.0.1:9/"}""")
    app.jobs.retryDelays = @[initDuration(seconds = 3)]
    discard app.restoreJobs()
    while app.jobs.waitingJobs == 0: waitFor sleepAsync(10)
    let before = app.jobs.find("acme", id).toJson()
    app.jobs.shutdown()
    let stored = dir / "data" / "tenants" / "acme" / "out" / id / "png" / "small.png"
    removeFile(stored)

    app = start(db)
    app.tenants.getTenant("acme").setKey("store", """{"url": "http://127.0.0.1:9/"}""")
    app.jobs.retryDelays = @[initDuration(seconds = 3)]
    discard app.restoreJobs()
    check app.jobs.pendingJobs == 0 # it is not its turn yet
    check app.jobs.waitingJobs == 1
    let after = app.jobs.find("acme", id).toJson()
    for part in ["status", "retry", "outputs", "original", "passed", "failed", "source"]:
      checkpoint(part)
      check after[part] == before[part]
    let done = app.settled(id)
    check done["status"].getStr() == "partial"
    check done["retry"]["count"].getInt() == 1
    check not fileExists(stored) # not written again
    check db.files() == 0
    app.jobs.shutdown()

  test "a failed backend gets no more writes until the retry":
    let app = start(db)
    var spec = request(store = true)
    spec["resolutions"]["tiny"] = %*{"width": 10}
    spec["conversionJobs"][0]["resolutions"].add %"tiny"
    app.tenants.getTenant("acme").setKey("store", """{"url": "http://127.0.0.1:9/"}""")
    let (plan, _) = buildPlan(app.tenants.getTenant("acme"), spec, newJobId(), app.dataDir, "",
                              allowPrivateNetworks = true)
    for skip in [true, false]:
      let report = processJob(plan, upload.toOpenArrayByte(0, upload.high), skipDown = skip)
      check report.succeeded == 2
      check report.failed == 2
      check report.canRetry()
      check ("not tried" in report.outputs[1].destinations[1].error) == skip
    app.jobs.shutdown()

  test "writes that were only put off are tried before the job is final":
    # No retry can follow (no room in the retry queue), so nothing may be
    # reported as "not tried".
    let id = newJobId()
    saveUpload(db.uploadPath(id), upload)
    var spec = request(store = true)
    spec["resolutions"]["tiny"] = %*{"width": 10}
    spec["conversionJobs"][0]["resolutions"].add %"tiny"
    db.enqueue(id, "acme", $(%*{"jobId": id, "status": "queued",
      "createdAt": "2026-01-02T03:04:05.678Z"}), $spec, "image/png", upload.len)
    let app = start(db)
    app.tenants.getTenant("acme").setKey("store", """{"url": "http://127.0.0.1:9/"}""")
    app.jobs.retryDelays = @[initDuration(hours = 1)]
    app.jobs.maxPendingPerTenant = 0
    discard app.restoreJobs()
    let done = app.settled(id)
    checkpoint($done)
    check done["status"].getStr() == "partial"
    check done["failed"].len == 2
    check "not tried" notin $done
    check done["retry"]["count"].getInt() == 1 # the second run was the one for what was put off
    check db.files() == 0
    app.jobs.shutdown()

  test "a result that could not be saved keeps its queue entry until it is":
    db.exec("""CREATE TRIGGER refuse_results BEFORE UPDATE ON jobs WHEN NEW.finished_at IS NOT NULL
               BEGIN SELECT RAISE(ABORT, 'the disk is full'); END""")
    let id = db.save()
    let app = start(db)
    discard app.restoreJobs()
    check app.settled(id)["status"].getStr() == "succeeded"
    # In memory it is done; on the disk it still is a job to run again.
    check id in db.queuedJobs()
    check db.files() == 1
    for j in db.jobs():
      if j.id == id: check j.finishedAtMs == 0
    db.exec("DROP TRIGGER refuse_results")
    for _ in 0 ..< 300:
      if id notin db.queuedJobs(): break
      waitFor sleepAsync(10)
    check id notin db.queuedJobs()
    check db.files() == 0
    for j in db.jobs():
      if j.id == id: check j.finishedAtMs > 0
    app.jobs.shutdown()

  test "a job that waits across a restart still sends its callback when cancelled":
    let id = db.save(callback = true, store = true)
    var app = start(db)
    app.tenants.getTenant("acme").setKey("store", """{"url": "http://127.0.0.1:9/"}""")
    app.jobs.retryDelays = @[initDuration(hours = 1)]
    discard app.restoreJobs()
    while app.jobs.waitingJobs == 0: waitFor sleepAsync(10)
    app.jobs.shutdown()

    app = start(db)
    app.jobs.retryDelays = @[initDuration(hours = 1)]
    discard app.restoreJobs()
    let rec = app.jobs.find("acme", id)
    check rec.toJson().hasKey("callback")
    check app.jobs.cancel(rec)
    let done = app.settled(id)
    check done["error"].getStr() == "cancelled"
    check done["callback"]["status"].getStr() == "delivered"
    check deliveries(id) == 1
    app.jobs.shutdown()

  test "one tenant's callback address that never answers does not hold up another's":
    let silent = newAsyncSocket()
    silent.setSockOpt(OptReuseAddr, true)
    silent.bindAddr(Port(HookPort + 4), "127.0.0.1")
    silent.listen()
    var held: seq[AsyncSocket]
    proc hold() {.async.} =
      while true:
        held.add await silent.accept()
    let holding = hold()
    let app = start(db)
    discard app.tenants.upsertTenant("slow", "slow-token-0123456789abcdefghi")
    app.tenants.getTenant("slow").setKey("dir", """{"path": "out"}""")
    app.tenants.getTenant("slow").setKey("cb", "hook-secret")
    app.jobs.callbackTimeoutMs = 4000
    app.jobs.callbackDelaysMs = @[]
    app.jobs.retryDelays = @[]
    var slow: seq[string]
    for _ in 0 ..< 6:
      slow.add db.save(callback = true, tenant = "slow",
                       hook = "http://127.0.0.1:" & $(HookPort + 4) & "/never")
    discard app.restoreJobs()
    while app.jobs.find("slow", slow[^1]).toJson()["status"].getStr() != "succeeded":
      waitFor sleepAsync(10)
    let (plan, callback) = buildPlan(app.tenants.getTenant("acme"), request(callback = true), newJobId(),
                                     app.dataDir, "", allowPrivateNetworks = true)
    let mine = plan.jobId
    discard waitFor app.jobs.submit(plan, callback, upload, $request(callback = true))
    let started = epochTime()
    check app.settled(mine)["callback"]["status"].getStr() == "delivered"
    check epochTime() - started < 3.0 # the others each take 4 seconds to give up
    check app.jobs.find("slow", slow[^1]).toJson()["callback"]["status"].getStr() == "pending"
    for id in slow:
      while app.jobs.find("slow", id).toJson()["callback"]["status"].getStr() == "pending":
        waitFor sleepAsync(20)
    app.jobs.shutdown()
    silent.close()
    for s in held: s.close()
    discard holding

  test "files without a job are deleted, others are left alone":
    writeFile(db.uploadPath(newJobId()), "orphan")
    writeFile(db.uploadDir / "notes.txt", "mine")
    let app = start(db)
    discard app.restoreJobs()
    check db.files() == 1
    check fileExists(db.uploadDir / "notes.txt")
    removeFile(db.uploadDir / "notes.txt")
    app.jobs.shutdown()

  test "a job that cannot be saved is refused, leaving nothing":
    let app = start(db)
    let before = app.jobs.pendingJobs
    removeDir(db.uploadDir)
    writeFile(db.uploadDir, "in the way")
    let id = newJobId()
    let (plan, callback) = buildPlan(app.tenants.getTenant("acme"), request(), id, app.dataDir, "")
    expect StateDbError:
      discard waitFor app.jobs.submit(plan, callback, upload, $request())
    check app.jobs.find("acme", id) == nil
    check app.jobs.pendingJobs == before
    check db.queuedJobs().len == 0
    removeFile(db.uploadDir)
    app.jobs.shutdown()

  db.close()

hookServer.close()
removeDir(dir)
