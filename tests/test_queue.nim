## The job queue across restarts. The state a crash leaves behind is written
## directly; tests/test_daemon.nim kills the real program.

import std/[asyncdispatch, asynchttpserver, json, os, strutils, tables, times]
import unittest

import pixerver2/[api, ids, imagecodecs, jobs, rawimage, spec, statedb, tenants]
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

proc request(callback = false): JsonNode =
  result = %*{"backends": {"directory": {"configKey": "dir"}},
              "resolutions": {"small": {"width": 20}},
              "conversionJobs": [{"type": "png", "resolutions": ["small"],
                                  "destinationBackends": ["directory"]}]}
  if callback:
    result["callbackUrl"] = %("http://127.0.0.1:" & $HookPort & "/done")
    result["callbackCredentialsKey"] = %"cb"

proc start(db: StateDb; withKeys = true): App =
  let manager = newJobManager(1)
  manager.db = db
  result = newApp(manager, dir / "data", "", allowPrivateNetworks = true)
  result.db = db
  discard result.tenants.upsertTenant("acme", "acme-token-0123456789abcdefgh")
  if withKeys:
    result.tenants.getTenant("acme").setKey("dir", """{"path": "out"}""")
    result.tenants.getTenant("acme").setKey("cb", "hook-secret")

proc save(db: StateDb; callback = false; data = upload): string =
  ## A job as `submit` saves it, before a worker had it.
  result = newJobId()
  db.enqueue(result, "acme", $(%*{"jobId": result, "status": "queued",
    "createdAt": "2026-01-02T03:04:05.678Z"}), $request(callback), "image/png", data)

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
    discard app.jobs.submit(plan, callback, upload, $request(true))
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
    check job["callback"] == %*{"status": "delivered", "attempts": 1}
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
      discard app.jobs.submit(plan, callback, upload, $request())
    check app.jobs.find("acme", id) == nil
    check app.jobs.pendingJobs == before
    check db.queuedJobs().len == 0
    removeFile(db.uploadDir)
    app.jobs.shutdown()

  db.close()

hookServer.close()
removeDir(dir)
