## HTTP API. Three credentials, each for one purpose:
##
##   GET    /health                                no credential: 200 while it runs
##
## The operator's admin token (`PIXERVER_ADMIN_TOKEN`) onboards tenants:
##
##   GET    /admin/v1/status                       version, output types, queue, limits
##   GET    /admin/v1/metrics                      the same and counters, for Prometheus
##   GET    /admin/v1/tenants                      every tenant, with its numbers
##   PUT    /admin/v1/tenants/:tenant              {"allowedHosts"?, "suspended"?} -> its first tenant token
##   GET    /admin/v1/tenants/:tenant
##   DELETE /admin/v1/tenants/:tenant
##   POST   /admin/v1/tenants/:tenant/tokens       another tenant token, shown once
##   DELETE /admin/v1/tenants/:tenant/tokens/:id
##   GET, PUT, DELETE /admin/v1/tenants/:tenant/keys[/:key]
##
## A tenant token (`pxt_...`), on the tenant's backend, configures the tenant
## and sees all of its jobs:
##
##   GET    /v1/tenant                 limits, secret ids, key names
##   PUT    /v1/secrets/:id            {"secret"?}: a signing secret; made up when left out
##   DELETE /v1/secrets/:id
##   PUT    /v1/limits                 {"maxUploadBytes"?, "maxTokenSeconds"?}
##   GET    /v1/keys                   names
##   PUT    /v1/keys/:key              {"value": string | JSON}
##   DELETE /v1/keys/:key
##   POST   /v1/requests/check         a request -> what it would write, or what is wrong with it;
##                                     ?write=true stores a test picture through it, as a job
##   GET    /v1/jobs                   ?status=&uploadIdPrefix=&limit=&before=
##   GET    /v1/jobs/:id               by job id or by the tenant's upload id; ?wait=seconds
##   POST   /v1/jobs/:id/cancel        a job that waits for a worker or for its next attempt
##   POST   /v1/jobs/:id/retry         the next attempt now
##   POST   /v1/jobs/:id/callback      the callback once more
##   DELETE /v1/jobs/:id               forget a finished job
##
## An upload token, signed by the tenant's backend with one of those secrets
## (see uploadtoken.nim), is what the tenant's user uploads one file with. The
## request names the tenant in `X-Pixerver-Tenant`:
##
##   GET  /v1/upload-token   what this token allows, without using it
##   POST /v1/jobs           multipart: `file` -> 202 {"jobId", "uploadId", "status", "statusUrl"}
##   GET  /v1/jobs/:id       the job of this token only, also after it expired; ?wait=seconds

import std/[asyncdispatch, asynchttpserver, json, monotimes, os, strutils, tables, times, options]

import pixerver2/context
import pixerver2/imagecodecs
import pixerver2/ids
import pixerver2/logging
import pixerver2/jobs
import pixerver2/router
import pixerver2/server
import pixerver2/netpolicy
import pixerver2/rawimage
import pixerver2/statedb
import pixerver2/spec
import pixerver2/storage
import pixerver2/tenants
import pixerver2/types
import pixerver2/uploadtoken

type
  App* = ref object
    tenants*: TenantStore
    jobs*: JobManager
    adminToken*: string
    dataDir*: string
    maxUploadBytes*: int
    allowPrivateNetworks*: bool
    keepOriginals*: bool ## unless a request says otherwise
    db*: StateDb ## durable copy of tenants and keys; nil keeps them in memory only
    version*: string
    waiters: int ## requests that wait for a job to finish
    waitersBy: CountTable[string] ## the same per tenant

const
  MaxWaitSeconds* = 60
  MaxWaiters = 512 ## beyond that, a request that asks to wait is answered at once
  MaxWaitersPerTenant = 128 ## so that one tenant's users cannot take them all

proc newApp*(jobs: JobManager; dataDir, adminToken: string;
             maxUploadBytes = 100 * 1024 * 1024; allowPrivateNetworks = false): App =
  ## `allowPrivateNetworks` lets callbacks and network backends reach private
  ## and loopback addresses (for local development and tests).
  jobs.allowPrivateNetworks = allowPrivateNetworks
  App(tenants: newTenantStore(), jobs: jobs, adminToken: adminToken,
      dataDir: dataDir, maxUploadBytes: maxUploadBytes,
      allowPrivateNetworks: allowPrivateNetworks, keepOriginals: true, version: "dev")

proc restoreJobs*(app: App): int =
  ## Continues after a restart. The tenants have to be loaded.
  app.jobs.restoreJobs(proc(tenantId, jobId, request, hint: string):
      tuple[plan: JobPlan, callback: CallbackPlan] =
    let tenant = app.tenants.getTenant(tenantId)
    if tenant == nil:
      raise newException(SpecError, "the tenant was removed")
    let rec = app.jobs.find(tenantId, jobId)
    buildPlan(tenant, parseJson(request), jobId, app.dataDir, hint,
              allowHttpsCallbacks = defined(ssl),
              allowPrivateNetworks = app.allowPrivateNetworks,
              keepOriginals = app.keepOriginals,
              keyPrefix = (if rec != nil: rec.uploadId else: "")))

proc persistTenant*(app: App; tenant: Tenant) =
  ## Writes everything about a tenant to the state database.
  if app.db == nil:
    return
  let db = app.db
  db.transaction:
    db.saveTenant(tenant.id, tenant.allowedHosts, $tenant.limits.toJson(), tenant.suspended)
    for id in tenant.tokenIds(): db.saveTenantToken(tenant.id, id, tenant.tokenHashOf(id))
    for id in tenant.secretIds(): db.saveSecret(tenant.id, id, tenant.secretOf(id))
    for name in tenant.keyNames(): db.saveKey(tenant.id, name, tenant.getKey(name).get())

const TenantHeader* = "X-Pixerver-Tenant"

proc view(tenant: Tenant): JsonNode =
  ## Names and numbers only: never a token, a secret or a key's value.
  %*{"tenant": tenant.id, "suspended": tenant.suspended,
     "allowedHosts": tenant.allowedHosts, "limits": tenant.limits.toJson(),
     "tokens": tenant.tokenIds(), "secrets": tenant.secretIds(), "keys": tenant.keyCount(),
     "keyNames": tenant.keyNames()}

proc uploadLimit*(app: App; tenant: Tenant; token: UploadToken): int =
  ## The smallest of the service's, the tenant's and the token's limit.
  result = app.maxUploadBytes
  if tenant.limits.maxUploadBytes > 0:
    result = min(result, tenant.limits.maxUploadBytes)
  if token != nil and token.maxBytes > 0 and token.maxBytes < result:
    result = token.maxBytes.int

proc testPicture(): string =
  ## A small picture in the first format this build writes, for a check that
  ## really stores something.
  var image = initRawImage(64, 48, rgba8)
  image.alphaMode = alphaNone
  for y in 0 ..< image.height:
    let row = image.rowOffset(y)
    for x in 0 ..< image.width:
      image.data[row + x * 4] = uint8(x * 4)
      image.data[row + x * 4 + 1] = uint8(y * 5)
      image.data[row + x * 4 + 2] = 120
      image.data[row + x * 4 + 3] = 255
  for codec in allCodecs():
    if canEncode(codec):
      let data = encode(codec, image)
      result = newString(data.len)
      copyMem(addr result[0], unsafeAddr data[0], data.len)
      return
  raise newException(ValueError, "this build writes no image format")

proc tooLargeMessage(app: App; tenant: Tenant; token: UploadToken): string =
  ## Names the limit that was the smallest, and so where to raise it.
  let limit = app.uploadLimit(tenant, token)
  let source =
    if token != nil and token.maxBytes > 0 and token.maxBytes.int == limit and
        limit < app.maxUploadBytes and
        (tenant.limits.maxUploadBytes <= 0 or limit < tenant.limits.maxUploadBytes):
      "this upload token (its maxBytes claim)"
    elif tenant.limits.maxUploadBytes > 0 and tenant.limits.maxUploadBytes == limit and
        limit < app.maxUploadBytes:
      "this tenant (limits.maxUploadBytes, set with PUT /v1/limits)"
    else:
      "the service (PIXERVER_MAX_UPLOAD_MB)"
  "the upload is larger than the " & $limit & " bytes allowed by " & source

proc bearerToken(ctx: Context): string =
  let value = ctx.header("authorization").strip()
  if value.len > 7 and value[0 .. 6].toLowerAscii() == "bearer ":
    value[7 .. ^1].strip()
  else:
    ""

proc fail(ctx: Context; code: HttpCode; msg: string) {.async.} =
  await ctx.json(%*{"error": msg}, code)

template note(problem: var string; e: ref Exception) =
  ## Keeps what was caught for the answer that follows the try statement. The
  ## answer cannot be sent from inside it: Nim 2.2 never frees an exception
  ## caught by a try/except that contains an `await` (see server.nim).
  problem = if e.msg.len > 0: e.msg else: $e.name

proc bodyObject(ctx: Context): JsonNode =
  try:
    result = parseJson(ctx.req.body)
  except JsonParsingError, ValueError:
    return nil
  if result.kind != JObject:
    return nil

proc forUser(view: JsonNode): JsonNode =
  ## What an upload token reads of its job: whether each file was stored and
  ## where, without what belongs to the tenant: a query in the address of a
  ## storage, what a storage answered, and how the callback went wrong.
  result = view.copy()
  proc tidy(entry: JsonNode) =
    if entry.kind != JObject:
      return
    if entry.hasKey("location"):
      entry["location"] = %entry["location"].getStr().split('?', 1)[0]
    if entry.hasKey("error"):
      entry["error"] = %"could not be stored"
  for name in ["original", "passed", "failed"]:
    for entry in result{name}.getElems(): tidy(entry)
  for output in result{"outputs"}.getElems():
    for entry in output{"destinations"}.getElems(): tidy(entry)
  if result{"callback"} != nil and result["callback"].kind == JObject and
      result["callback"].hasKey("error"):
    result["callback"].delete("error")

proc mountApi*(s: Server; app: App) =
  ## Registers the tenant and admin routes on `s`.

  let tenantAuth: MiddlewareFn = proc(ctx: Context) {.async, gcsafe.} =
    ## The tenant's own backend, with a tenant token.
    let tenant = app.tenants.authenticate(ctx.bearerToken())
    if tenant == nil:
      await ctx.fail(Http401, "missing or invalid tenant token")
      return
    # A body can be made to arrive slowly. What the token may do is decided once
    # it is all here: by then the token may be revoked or the tenant removed.
    if not await ctx.loadBody():
      return
    if app.tenants.authenticate(ctx.bearerToken()) != tenant:
      await ctx.fail(Http401, "missing or invalid tenant token")
      return
    ctx.set("tenant", tenant)
    await ctx.next()

  let jobAuth: MiddlewareFn = proc(ctx: Context) {.async, gcsafe.} =
    ## A tenant token, or an upload token signed with a secret of the tenant
    ## that the request names. Runs before any of the upload is read.
    let bearer = ctx.bearerToken()
    # A tenant token first: one of the caller's choosing may contain a dot.
    let known = app.tenants.authenticate(bearer)
    if known != nil or '.' notin bearer:
      let tenant = known
      if tenant == nil:
        await ctx.fail(Http401, "missing or invalid token")
        return
      # As in tenantAuth: decided when the body is here. No route takes an
      # upload with a tenant token, so this reads little.
      if not await ctx.loadBody():
        return
      if app.tenants.authenticate(bearer) != tenant:
        await ctx.fail(Http401, "missing or invalid token")
        return
      ctx.set("tenant", tenant)
      await ctx.next()
      return
    var token: UploadToken
    var problem = ""
    try: token = parseUploadToken(bearer)
    except TokenError as e: problem.note e
    if problem.len > 0:
      await ctx.fail(Http401, problem)
      return
    let name = ctx.header(TenantHeader).strip()
    if name.len == 0:
      await ctx.fail(Http401, "the " & TenantHeader & " header must name the tenant")
      return
    # One answer for an unknown tenant and a wrong signature.
    let tenant = app.tenants.getTenant(name)
    var signed = false
    if tenant != nil:
      for secret in tenant.secretsFor(token.keyId):
        if token.signedBy(secret): signed = true
    if not signed or (token.issuer.len > 0 and token.issuer != name):
      await ctx.fail(Http401, "the upload token is not signed with a secret of this tenant")
      return
    ctx.set("tenant", tenant)
    ctx.set("uploadToken", token)
    await ctx.next()

  let cors: MiddlewareFn = proc(ctx: Context) {.async, gcsafe.} =
    ## Browsers of any site may upload: what counts is the token, and the
    ## service uses no cookies.
    ctx.responseHeaders = newHttpHeaders({"Access-Control-Allow-Origin": "*"})
    await ctx.next()

  let adminAuth: MiddlewareFn = proc(ctx: Context) {.async, gcsafe.} =
    if app.adminToken.len == 0:
      await ctx.fail(Http404, "Not Found")
      return
    if not constantTimeEquals(ctx.bearerToken(), app.adminToken):
      await ctx.fail(Http401, "missing or invalid admin token")
      return
    await ctx.next()

  s.router.get("/health") do (ctx: Context) {.async.}:
    await ctx.json(%*{"status": "ok"})

  # ---- tenant API -----------------------------------------------------------

  let jobs = s.router.group("/v1/jobs", mws(cors, jobAuth))

  for path in ["/v1/jobs", "/v1/jobs/:id", "/v1/upload-token"]:
    s.router.options(path) do (ctx: Context) {.async.}:
      await ctx.send(Http204, "", newHttpHeaders({
        "Access-Control-Allow-Origin": "*",
        "Access-Control-Allow-Methods": "GET, POST",
        "Access-Control-Allow-Headers": "Authorization, Content-Type, " & TenantHeader,
        "Access-Control-Max-Age": "86400"}))

  jobs.post("", mws(proc(ctx: Context) {.async, gcsafe.} =
    # Still before the upload is read.
    let tenant = ctx.get("tenant", Tenant)
    if not ctx.has("uploadToken"):
      await ctx.fail(Http403, "an upload needs an upload token, signed with one of the tenant's secrets")
      return
    let token = ctx.get("uploadToken", UploadToken)
    var problem = ""
    try: token.checkTimes(getTime().toUnix(), tenant.limits.maxTokenSeconds)
    except TokenError as e: problem.note e
    if problem.len > 0:
      await ctx.fail(Http401, problem)
      return
    if tenant.suspended:
      await ctx.fail(Http403, "uploads of this tenant are suspended")
      return
    if token.contract == nil:
      await ctx.fail(Http400, "the upload token has no request: add conversionJobs and the rest to its claims")
      return
    let (used, jobId) = app.jobs.uploadInUse(tenant.id, token.id)
    if used:
      var answer = %*{"error": "this upload token was already used"}
      if jobId.len > 0:
        answer["jobId"] = %jobId
        answer["statusUrl"] = %("/v1/jobs/" & jobId)
      await ctx.json(answer, Http409)
      return
    if ctx.contentLength() > app.uploadLimit(tenant, token) + 1024 * 1024:
      await ctx.fail(Http413, app.tooLargeMessage(tenant, token))
      return
    # Also for a body that does not say its length.
    ctx.bodyLimit = app.uploadLimit(tenant, token) + 1024 * 1024
    await ctx.next())) do (ctx: Context) {.async.}:
    let tenant = ctx.get("tenant", Tenant)
    let token = ctx.get("uploadToken", UploadToken)
    let limit = app.uploadLimit(tenant, token)
    if ctx.req.body.len > limit + 1024 * 1024:
      await ctx.fail(Http413, app.tooLargeMessage(tenant, token))
      return
    # From here on the id is taken, also against a second request that arrives
    # while this one is being saved.
    if not app.jobs.reserveUpload(tenant.id, token.id, token.expiresAt):
      await ctx.fail(Http409, "this upload token was already used")
      return
    var accepted = false
    try:
      let form = await app.jobs.parseUpload(move ctx.req.body, ctx.contentType())
      ctx.formData.fields = move form.fields
      ctx.formData.files = move form.files
      if not ctx.hasFile("file"):
        await ctx.fail(Http400, "multipart field 'file' with the image is required")
        return
      var upload = move ctx.formData.files["file"][0]
      if upload.data.len == 0:
        await ctx.fail(Http400, "uploaded file is empty")
        return
      if upload.data.len > limit:
        await ctx.fail(Http413, app.tooLargeMessage(tenant, token))
        return
      let hint =
        if upload.contentType.len > 0 and upload.contentType != "application/octet-stream":
          upload.contentType
        else:
          splitFile(upload.filename).ext
      let jobId = newJobId()
      var plan: JobPlan
      var callback: CallbackPlan
      var problem = ""
      try:
        (plan, callback) = buildPlan(tenant, token.contract, jobId, app.dataDir, hint,
                                     allowHttpsCallbacks = defined(ssl),
                                     allowPrivateNetworks = app.allowPrivateNetworks,
                                     keepOriginals = app.keepOriginals, keyPrefix = token.id)
        validateBackends(plan)
      except SpecError, StorageError, NetPolicyError:
        problem.note getCurrentException()
      if problem.len > 0:
        await ctx.fail(Http400, problem)
        return
      if app.tenants.getTenant(tenant.id) != tenant: # removed while this was read
        await ctx.fail(Http401, "missing or invalid token")
        return
      let queued = app.jobs.submit(plan, callback, move upload.data, $token.contract,
                                   token.id, token.expiresAt, token.reference)
      yield queued
      if queued.failed:
        let e = queued.error
        if e of QueueFullError:
          await ctx.fail(Http503, e.msg)
        elif e of StateDbError:
          logError("could not queue a job: ", e.msg)
          await ctx.fail(Http503, "the service could not save the upload (its disk or database refused it); retry later")
        else:
          raise e
        return
      accepted = true
      await ctx.json(%*{"jobId": jobId, "uploadId": token.id, "status": "queued",
                        "statusUrl": "/v1/jobs/" & jobId}, Http202)
    finally:
      if not accepted: # the token can be used again
        app.jobs.releaseUpload(tenant.id, token.id)

  jobs.get("") do (ctx: Context) {.async.}:
    let tenant = ctx.get("tenant", Tenant)
    if ctx.has("uploadToken"):
      await ctx.fail(Http403, "listing jobs needs the tenant token")
      return
    ctx.parseQuery()
    let status = ctx.query.getOrDefault("status")
    if status notin ["", "queued", "running", "succeeded", "partial", "failed"]:
      await ctx.fail(Http400, "status must be queued, running, succeeded, partial or failed")
      return
    var limit = 50
    if ctx.query.getOrDefault("limit").len > 0:
      try: limit = parseInt(ctx.query["limit"])
      except ValueError: limit = 0
      if limit notin 1 .. 500:
        await ctx.fail(Http400, "limit must be between 1 and 500")
        return
    let before = ctx.query.getOrDefault("before")
    if before.len > 0 and not isJobId(before):
      await ctx.fail(Http400, "before must be the \"next\" of an earlier answer")
      return
    # One more than asked for, to know whether there are more.
    let found = app.jobs.list(tenant.id, status, ctx.query.getOrDefault("uploadIdPrefix"),
                              limit + 1, before)
    var list = newJArray()
    for rec in found[0 ..< min(found.len, limit)]:
      list.add rec.toJson()
    var answer = %*{"jobs": list}
    if found.len > limit:
      answer["next"] = %found[limit - 1].id
    await ctx.json(answer)

  jobs.get("/:id") do (ctx: Context) {.async.}:
    let tenant = ctx.get("tenant", Tenant)
    let id = ctx.params.getOrDefault("id")
    var rec = if isJobId(id): app.jobs.find(tenant.id, id) else: nil
    if ctx.has("uploadToken"):
      # Its own job only; that it was used or has expired does not matter.
      let own = ctx.get("uploadToken", UploadToken).id
      if rec != nil and rec.uploadId != own:
        rec = nil # an upload id can look like the job id of another job
      if rec == nil and id == own:
        rec = app.jobs.findUpload(tenant.id, id)
    elif rec == nil:
      rec = app.jobs.findUpload(tenant.id, id)
    if rec == nil:
      await ctx.fail(Http404, "job not found")
      return
    ctx.parseQuery()
    if ctx.query.getOrDefault("wait").len > 0:
      var seconds = -1
      try: seconds = parseInt(ctx.query["wait"])
      except ValueError: discard
      if seconds notin 0 .. MaxWaitSeconds:
        await ctx.fail(Http400, "wait must be between 0 and " & $MaxWaitSeconds & " seconds")
        return
      if app.waiters < MaxWaiters and app.waitersBy[tenant.id] < MaxWaitersPerTenant:
        # Answers as soon as the result is final, else with what there is.
        let until = getMonoTime() + initDuration(seconds = seconds)
        inc app.waiters
        app.waitersBy.inc(tenant.id)
        try:
          while not rec.finished and getMonoTime() < until:
            await sleepAsync(50)
        finally:
          dec app.waiters
          app.waitersBy.inc(tenant.id, -1)
          if app.waitersBy[tenant.id] <= 0: app.waitersBy.del(tenant.id)
      elif not rec.finished and seconds > 0:
        # Too many are waiting: answered at once, with a hint not to ask again
        # right away.
        if ctx.responseHeaders == nil: ctx.responseHeaders = newHttpHeaders()
        ctx.responseHeaders["Retry-After"] = "1"
    await ctx.json(if ctx.has("uploadToken"): rec.toJson().forUser() else: rec.toJson())

  proc ownJob(ctx: Context): Future[JobRecord] {.async.} =
    ## The job that a tenant token names, by job id or upload id. Answers
    ## itself and returns nil when there is none or the token is a user's.
    if ctx.has("uploadToken"):
      await ctx.fail(Http403, "changing a job needs the tenant token")
      return nil
    let tenant = ctx.get("tenant", Tenant)
    let id = ctx.params.getOrDefault("id")
    result = if isJobId(id): app.jobs.find(tenant.id, id) else: nil
    if result == nil:
      result = app.jobs.findUpload(tenant.id, id)
    if result == nil:
      await ctx.fail(Http404, "job not found")

  jobs.post("/:id/cancel") do (ctx: Context) {.async.}:
    let rec = await ctx.ownJob()
    if rec == nil: return
    if not app.jobs.cancel(rec):
      await ctx.fail(Http409, if rec.finished: "the job is finished"
                              else: "a worker has the job; only one that waits can be cancelled")
      return
    await ctx.json(rec.toJson())

  jobs.post("/:id/retry") do (ctx: Context) {.async.}:
    let rec = await ctx.ownJob()
    if rec == nil: return
    if not app.jobs.retryNow(rec):
      await ctx.fail(Http409, "the job is not waiting for another attempt")
      return
    await ctx.json(rec.toJson(), Http202)

  jobs.post("/:id/callback") do (ctx: Context) {.async.}:
    let rec = await ctx.ownJob()
    if rec == nil: return
    if not app.jobs.resendCallback(rec):
      await ctx.fail(Http409,
        if not rec.finished: "the job is not finished; its callback follows by itself"
        elif rec.toJson(){"callback", "status"}.getStr() == "pending": "the callback is being sent"
        else: "the service no longer knows where to send it: the request had no callbackUrl, " &
              "or the service was restarted since the callback was settled")
      return
    await ctx.json(rec.toJson(), Http202)

  jobs.delete("/:id") do (ctx: Context) {.async.}:
    let rec = await ctx.ownJob()
    if rec == nil: return
    var removed = false
    var problem = ""
    try: removed = app.jobs.remove(rec)
    except StateDbError as e: problem.note e
    if problem.len > 0:
      logError("could not delete job ", rec.id, ": ", problem)
      await ctx.fail(Http500, "the change could not be saved; retry it")
      return
    if not removed:
      await ctx.fail(Http409, if rec.finished: "the callback is still being sent"
                              else: "the job is not finished; cancel it first")
      return
    await ctx.send(Http204, "")

  # What an upload token allows, for an app that wants to know before it sends
  # a large file. Uses nothing up.
  let tokenInfo = s.router.group("/v1/upload-token", mws(cors, jobAuth))

  tokenInfo.get("") do (ctx: Context) {.async.}:
    let tenant = ctx.get("tenant", Tenant)
    if not ctx.has("uploadToken"):
      await ctx.fail(Http403, "this describes an upload token; send one, with " & TenantHeader)
      return
    let token = ctx.get("uploadToken", UploadToken)
    var problem = ""
    try: token.checkTimes(getTime().toUnix(), tenant.limits.maxTokenSeconds)
    except TokenError as e: problem.note e
    if problem.len > 0:
      await ctx.fail(Http401, problem)
      return
    if tenant.suspended:
      await ctx.fail(Http403, "uploads of this tenant are suspended")
      return
    if token.contract == nil:
      await ctx.fail(Http400, "the upload token has no request: add conversionJobs and the rest to its claims")
      return
    let (used, jobId) = app.jobs.uploadInUse(tenant.id, token.id)
    if not used:
      try:
        validateBackends(buildPlan(tenant, token.contract, newJobId(), app.dataDir, "",
                                   allowHttpsCallbacks = defined(ssl),
                                   allowPrivateNetworks = app.allowPrivateNetworks,
                                   keepOriginals = app.keepOriginals, keyPrefix = token.id).plan)
      except SpecError, StorageError, NetPolicyError:
        problem.note getCurrentException()
      if problem.len > 0:
        await ctx.fail(Http400, problem)
        return
    var answer = %*{"tenant": tenant.id, "uploadId": token.id, "used": used,
                    "expiresAt": fromUnix(token.expiresAt).utc.format("yyyy-MM-dd'T'HH:mm:ss'Z'"),
                    "maxBytes": app.uploadLimit(tenant, token)}
    if jobId.len > 0:
      answer["jobId"] = %jobId
      answer["statusUrl"] = %("/v1/jobs/" & jobId)
    await ctx.json(answer)

  # ---- admin API ------------------------------------------------------------

  template persisted(ctx: Context; op: untyped): bool =
    ## Runs `op` (with `db` bound) against the state database; answers 500
    ## and yields false when that fails. PUTs are retried safely; deletes
    ## are saved before the in-memory change is made.
    var saved = true
    if app.db != nil:
      try:
        let db {.inject.} = app.db
        op
      except StateDbError as e:
        logError("could not save tenant state: ", e.msg)
        saved = false
    if not saved:
      await ctx.fail(Http500, "the change could not be saved; retry it")
    saved

  let admin = s.router.group("/admin/v1", mws(adminAuth))

  admin.get("/status") do (ctx: Context) {.async.}:
    await ctx.json(%*{
      "version": app.version,
      "outputTypes": outputNames().split(", "),
      "workers": app.jobs.workerCount,
      "tenants": app.tenants.tenantIds().len,
      "jobs": {"pending": app.jobs.pendingJobs, "waitingForRetry": app.jobs.waitingJobs,
               "known": app.jobs.knownJobs},
      "limits": {"maxUploadBytes": app.maxUploadBytes, "maxPendingJobs": app.jobs.maxPending,
                 "maxPendingPerTenant": app.jobs.maxPendingPerTenant,
                 "jobRetentionSeconds": app.jobs.retention.inSeconds},
      "stateDatabase": app.db != nil})

  admin.get("/metrics") do (ctx: Context) {.async.}:
    ## The numbers of the status and the counters since the start, in the text
    ## format that Prometheus reads.
    var text = ""
    proc metric(name, kind, help: string; values: openArray[(string, int)]) =
      text.add "# HELP pixerver2_" & name & " " & help & "\n# TYPE pixerver2_" & name & " " & kind & "\n"
      for (labels, value) in values:
        text.add "pixerver2_" & name & labels & " " & $value & "\n"
    let c = app.jobs.counts
    metric("build_info", "gauge", "The version that runs.",
           [("{version=\"" & app.version.multiReplace(("\\", ""), ("\"", "")) & "\"}", 1)])
    metric("start_time_seconds", "gauge", "When the service started, in seconds since 1970.",
           [("", app.jobs.startedAt.toUnix().int)])
    metric("workers", "gauge", "Threads that convert images.", [("", app.jobs.workerCount)])
    metric("tenants", "gauge", "Tenants that are set up.", [("", app.tenants.tenantIds().len)])
    metric("jobs_pending", "gauge", "Jobs that wait for a worker or run.", [("", app.jobs.pendingJobs)])
    metric("jobs_waiting_for_retry", "gauge", "Jobs between two attempts.", [("", app.jobs.waitingJobs)])
    metric("jobs_pending_limit", "gauge", "PIXERVER_MAX_PENDING_JOBS: beyond it, uploads get 503.",
           [("", app.jobs.maxPending)])
    metric("uploads_total", "counter", "Uploads that were accepted.", [("", c["uploads"])])
    metric("upload_bytes_total", "counter", "Bytes of the accepted uploads.", [("", c["upload_bytes"])])
    metric("jobs_total", "counter", "Jobs that ended, by result.",
           [("{status=\"succeeded\"}", c["jobs_succeeded"]), ("{status=\"partial\"}", c["jobs_partial"]),
            ("{status=\"failed\"}", c["jobs_failed"])])
    metric("job_retries_total", "counter", "Further attempts that were scheduled after a failed write.",
           [("", c["attempts_retried"])])
    metric("writes_total", "counter", "Files of ended jobs, by whether they were stored.",
           [("{result=\"stored\"}", c["writes_stored"]), ("{result=\"failed\"}", c["writes_failed"])])
    metric("callbacks_total", "counter", "Callbacks that were delivered or given up.",
           [("{result=\"delivered\"}", c["callbacks_delivered"]), ("{result=\"failed\"}", c["callbacks_failed"])])
    await ctx.send(Http200, text, newHttpHeaders({"Content-Type": "text/plain; version=0.0.4; charset=utf-8"}))

  admin.get("/tenants") do (ctx: Context) {.async.}:
    var list = newJArray()
    for id in app.tenants.tenantIds():
      let tenant = app.tenants.getTenant(id)
      list.add %*{"tenant": id, "suspended": tenant.suspended, "tokens": tenant.tokenIds().len,
                  "secrets": tenant.secretIds().len, "keys": tenant.keyCount(),
                  "pendingJobs": app.jobs.pendingJobs(id)}
    await ctx.json(%*{"tenants": list})

  admin.put("/tenants/:tenant") do (ctx: Context) {.async.}:
    ## Creates the tenant and issues its first token, or changes its hosts or
    ## whether its users may upload.
    var body = ctx.bodyObject()
    if body == nil:
      if ctx.req.body.strip().len > 0:
        await ctx.fail(Http400, "body must be {\"allowedHosts\": [...], \"suspended\": true|false} or empty")
        return
      body = newJObject()
    if body.hasKey("token"):
      await ctx.fail(Http400, "tenant tokens are issued by the service; leave out \"token\"")
      return
    if body.hasKey("suspended") and body["suspended"].kind != JBool:
      await ctx.fail(Http400, "suspended must be true or false")
      return
    let id = ctx.params.getOrDefault("tenant")
    let existing = app.tenants.getTenant(id)
    var hosts = if existing != nil: existing.allowedHosts else: @[]
    if body.hasKey("allowedHosts"):
      hosts = @[]
      if body["allowedHosts"].kind != JArray:
        await ctx.fail(Http400, "allowedHosts must be an array of host patterns")
        return
      for h in body["allowedHosts"]:
        if h.kind != JString:
          await ctx.fail(Http400, "allowedHosts must be an array of host patterns")
          return
        hosts.add h.getStr()
    var problem = ""
    var created, wasSuspended = false
    let earlierHosts = if existing != nil: existing.allowedHosts else: @[]
    var tenant: Tenant
    var answer: JsonNode
    try:
      # Validate the allowlist before touching the store.
      Tenant(id: id).setAllowedHosts(hosts)
      created = app.tenants.addTenant(id)
      tenant = app.tenants.getTenant(id)
      tenant.setAllowedHosts(hosts)
      wasSuspended = tenant.suspended
      if body.hasKey("suspended"):
        tenant.suspended = body["suspended"].getBool()
      answer = %*{"tenant": id, "created": created, "allowedHosts": hosts,
                  "suspended": tenant.suspended}
      if created:
        let issued = app.tenants.issueToken(tenant)
        answer["token"] = %issued.token
        answer["tokenId"] = %issued.id
    except TenantError as e:
      problem.note e
    if problem.len > 0:
      await ctx.fail(Http400, problem)
      return
    if not persisted(ctx, app.persistTenant(tenant)):
      tenant.suspended = wasSuspended
      if created: discard app.tenants.removeTenant(id)
      else: tenant.setAllowedHosts(earlierHosts) # they were valid before
      return
    await ctx.json(answer, if created: Http201 else: Http200)

  admin.post("/tenants/:tenant/tokens") do (ctx: Context) {.async.}:
    ## Another tenant token. The earlier one keeps working until it is revoked.
    let tenant = app.tenants.getTenant(ctx.params.getOrDefault("tenant"))
    if tenant == nil:
      await ctx.fail(Http404, "tenant not found")
      return
    var problem = ""
    var issued: typeof(app.tenants.issueToken(tenant))
    try: issued = app.tenants.issueToken(tenant)
    except TenantError as e: problem.note e
    if problem.len > 0:
      await ctx.fail(Http409, problem)
      return
    if not persisted(ctx, db.saveTenantToken(tenant.id, issued.id, tenant.tokenHashOf(issued.id))):
      discard app.tenants.revokeToken(tenant, issued.id)
      return
    await ctx.json(%*{"tenant": tenant.id, "token": issued.token, "tokenId": issued.id}, Http201)

  admin.delete("/tenants/:tenant/tokens/:id") do (ctx: Context) {.async.}:
    let tenant = app.tenants.getTenant(ctx.params.getOrDefault("tenant"))
    let id = ctx.params.getOrDefault("id")
    if tenant == nil or id notin tenant.tokenIds():
      await ctx.fail(Http404, "token not found")
      return
    if not persisted(ctx, db.deleteTenantToken(tenant.id, id)):
      return
    discard app.tenants.revokeToken(tenant, id)
    await ctx.send(Http204, "")

  admin.get("/tenants/:tenant") do (ctx: Context) {.async.}:
    let tenant = app.tenants.getTenant(ctx.params.getOrDefault("tenant"))
    if tenant == nil:
      await ctx.fail(Http404, "tenant not found")
      return
    await ctx.json(tenant.view())

  admin.delete("/tenants/:tenant") do (ctx: Context) {.async.}:
    let id = ctx.params.getOrDefault("tenant")
    if app.tenants.getTenant(id) == nil:
      await ctx.fail(Http404, "tenant not found")
      return
    if not persisted(ctx, db.deleteTenant(id)):
      return
    if app.tenants.removeTenant(id):
      app.jobs.dropTenant(id)
      await ctx.send(Http204, "")
    else:
      await ctx.fail(Http404, "tenant not found")

  # Keys: the operator for any tenant, a tenant for itself.

  proc listKeys(ctx: Context; tenant: Tenant) {.async.} =
    await ctx.json(%*{"keys": tenant.keyNames()})

  proc putKey(ctx: Context; tenant: Tenant) {.async.} =
    let body = ctx.bodyObject()
    if body == nil or not body.hasKey("value"):
      await ctx.fail(Http400, "body must be {\"value\": ...}")
      return
    let value = body["value"]
    let name = ctx.params.getOrDefault("key")
    let text = if value.kind == JString: value.getStr() else: $value
    var problem = ""
    let before = tenant.getKey(name)
    try: tenant.setKey(name, text)
    except TenantError as e: problem.note e
    if problem.len > 0:
      await ctx.fail(Http400, problem)
      return
    if not persisted(ctx, db.saveKey(tenant.id, name, text)):
      # Not saved: jobs must not use a value that a restart would take back.
      if before.isSome: tenant.setKey(name, before.get())
      else: discard tenant.deleteKey(name)
      return
    await ctx.send(Http204, "")

  proc deleteKey(ctx: Context; tenant: Tenant) {.async.} =
    let name = ctx.params.getOrDefault("key")
    if tenant.getKey(name).isNone:
      await ctx.fail(Http404, "key not found")
      return
    if not persisted(ctx, db.deleteKey(tenant.id, name)):
      return
    discard tenant.deleteKey(name)
    await ctx.send(Http204, "")

  template forTenant(handler: untyped): HandlerFn =
    (proc(ctx: Context) {.async, gcsafe.} =
      let tenant = app.tenants.getTenant(ctx.params.getOrDefault("tenant"))
      if tenant == nil:
        await ctx.fail(Http404, "tenant not found")
      else:
        await handler(ctx, tenant))

  admin.get("/tenants/:tenant/keys", forTenant(listKeys))
  admin.put("/tenants/:tenant/keys/:key", forTenant(putKey))
  admin.delete("/tenants/:tenant/keys/:key", forTenant(deleteKey))

  # ---- the tenant's own configuration ----------------------------------------

  let own = s.router.group("/v1", mws(tenantAuth))

  template mine(handler: untyped): HandlerFn =
    (proc(ctx: Context) {.async, gcsafe.} =
      await handler(ctx, ctx.get("tenant", Tenant)))

  own.get("/tenant") do (ctx: Context) {.async.}:
    await ctx.json(ctx.get("tenant", Tenant).view())

  own.post("/requests/check") do (ctx: Context) {.async.}:
    ## What a request would write, with the tenant's current keys. Nothing is
    ## read, written or connected to, unless ?write=true asks for a test picture
    ## to be stored through it as a job.
    let tenant = ctx.get("tenant", Tenant)
    let spec = ctx.bodyObject()
    if spec == nil:
      await ctx.fail(Http400, "the body must be the request, a JSON object")
      return
    ctx.parseQuery()
    var uploadId = ctx.query.getOrDefault("uploadId")
    let write = ctx.query.getOrDefault("write").toLowerAscii() in ["true", "1", "yes"]
    if write and tenant.suspended:
      # It converts and writes like an upload, which is what suspending stops.
      await ctx.fail(Http403, "uploads of this tenant are suspended, and a check that writes is one")
      return
    if uploadId.len == 0:
      # Written files need a real name; one that says what they are.
      uploadId = if write: "pixerver-check-" & randomToken(4) else: "{uploadId}"
    elif not isUploadId(uploadId):
      await ctx.fail(Http400, "uploadId is not a name that an upload token can have: 1 to 128 characters of " &
                     "A-Z a-z 0-9 _ . -, starting with a letter or digit")
      return
    var plan: JobPlan
    var callback: CallbackPlan
    var problem = ""
    try:
      (plan, callback) = buildPlan(tenant, spec, newJobId(), app.dataDir, "",
                                   allowHttpsCallbacks = defined(ssl),
                                   allowPrivateNetworks = app.allowPrivateNetworks,
                                   keepOriginals = app.keepOriginals, keyPrefix = uploadId)
      validateBackends(plan)
    except SpecError, StorageError, NetPolicyError:
      problem.note getCurrentException()
    if problem.len > 0:
      await ctx.json(%*{"ok": false, "error": problem}, Http400)
      return
    var writes = newJArray()
    for output in plan.outputs:
      for res in output.resolutions:
        for backend in output.destinations:
          writes.add %*{"output": output.name, "resolution": res.name, "backend": backend,
                        "key": uploadId & "/" & output.name & "/" & res.name & "." &
                               extensionFor(output.codec)}
    var original = %*{"kept": plan.keepOriginal}
    if plan.keepOriginal:
      original["backends"] = if plan.originalBackends.len > 0: %plan.originalBackends
                             else: %[PrivateFolder]
      if plan.originalBackends.len > 0: # the private folder has names of its own
        original["key"] = %(uploadId & "/original.{ext}")
    var answer = %*{"ok": true, "writes": writes, "original": original,
                    "callback": callback.url.len > 0}
    let ignored = unknownMembers(spec)
    if ignored.len > 0: # a misspelled member would otherwise go unnoticed
      answer["ignored"] = %ignored
    if not write:
      await ctx.json(answer)
      return
    # The real thing: a small picture of the service's own goes through the
    # request as an upload would, so every backend is written to once. The
    # callback is left out: the tenant's endpoint knows nothing of this upload.
    let expiresAt = getTime().toUnix() + 3600
    if not app.jobs.reserveUpload(tenant.id, uploadId, expiresAt):
      await ctx.fail(Http409, "the upload id '" & uploadId & "' was used before; choose another, or leave it out")
      return
    if plan.originalBackends.len == 0:
      plan.keepOriginal = false # the private folder needs no trying
    var picture = ""
    try:
      picture = testPicture()
    except CatchableError:
      problem = "the service could not make its test picture: " & getCurrentExceptionMsg()
    if problem.len > 0:
      app.jobs.releaseUpload(tenant.id, uploadId)
      await ctx.fail(Http500, problem)
      return
    # What a restart would run again: the same, also without the callback.
    var saved = spec.copy()
    if saved.hasKey("callbackUrl"): saved.delete("callbackUrl")
    if not plan.keepOriginal: saved["keepOriginal"] = %false
    let queued = app.jobs.submit(plan, CallbackPlan(), move picture, $saved, uploadId, expiresAt,
                                 %*{"check": true})
    yield queued
    if queued.failed:
      app.jobs.releaseUpload(tenant.id, uploadId)
      let e = queued.error
      if e of QueueFullError:
        await ctx.fail(Http503, e.msg)
      elif e of StateDbError:
        logError("could not queue a check: ", e.msg)
        await ctx.fail(Http503, "the service could not save the check (its disk or database refused it); retry later")
      else:
        raise e
      return
    answer["jobId"] = %plan.jobId
    answer["uploadId"] = %uploadId
    answer["statusUrl"] = %("/v1/jobs/" & plan.jobId)
    answer["note"] = %("a test picture is being stored under '" & uploadId &
      "/' in every backend of the request; the job's report says which writes worked. " &
      "The service never deletes stored files: remove these yourself")
    await ctx.json(answer, Http202)

  own.get("/keys", mine(listKeys))
  own.put("/keys/:key", mine(putKey))
  own.delete("/keys/:key", mine(deleteKey))

  own.put("/secrets/:id") do (ctx: Context) {.async.}:
    ## Sets a signing secret, or makes one up. Uploads signed with the others
    ## keep working, so a new one can be rolled out before the old one goes.
    let tenant = ctx.get("tenant", Tenant)
    let id = ctx.params.getOrDefault("id")
    var body = ctx.bodyObject()
    if body == nil:
      if ctx.req.body.strip().len > 0:
        await ctx.fail(Http400, "body must be {\"secret\": \"...\"} or empty")
        return
      body = newJObject()
    if body.hasKey("secret") and body["secret"].kind != JString:
      await ctx.fail(Http400, "secret must be a string")
      return
    let generated = not body.hasKey("secret")
    let secret = if generated: newSecret() else: body["secret"].getStr()
    let before = tenant.secretOf(id)
    var problem = ""
    try: tenant.setSecret(id, secret)
    except TenantError as e: problem.note e
    if problem.len > 0:
      await ctx.fail(Http400, problem)
      return
    if not persisted(ctx, db.saveSecret(tenant.id, id, secret)):
      if before.len > 0: tenant.setSecret(id, before) else: discard tenant.deleteSecret(id)
      return
    var answer = %*{"id": id, "created": before.len == 0}
    if generated:
      answer["secret"] = %secret # shown this once
    await ctx.json(answer, if before.len == 0: Http201 else: Http200)

  own.delete("/secrets/:id") do (ctx: Context) {.async.}:
    let tenant = ctx.get("tenant", Tenant)
    let id = ctx.params.getOrDefault("id")
    if id notin tenant.secretIds():
      await ctx.fail(Http404, "secret not found")
      return
    if not persisted(ctx, db.deleteSecret(tenant.id, id)):
      return
    discard tenant.deleteSecret(id)
    await ctx.send(Http204, "")

  own.put("/limits") do (ctx: Context) {.async.}:
    let tenant = ctx.get("tenant", Tenant)
    var limits: TenantLimits
    var problem = ""
    try: limits = parseLimits(ctx.bodyObject(), tenant.limits)
    except TenantError as e: problem.note e
    if problem.len > 0:
      await ctx.fail(Http400, problem)
      return
    if not persisted(ctx, db.saveTenant(tenant.id, tenant.allowedHosts, $limits.toJson(),
                                        tenant.suspended)):
      return
    tenant.limits = limits
    await ctx.json(limits.toJson())
