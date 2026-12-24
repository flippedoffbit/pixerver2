## HTTP API.
##
## Tenant API (`Authorization: Bearer <tenant token>`):
##
##   POST /v1/jobs        multipart: `file` (image) + `request` (JSON spec)
##                        -> 202 {"jobId", "status", "statusUrl"}
##   GET  /v1/jobs/:id    job status and per-output results
##
## Admin API (`Authorization: Bearer <admin token>`, disabled when no admin
## token is configured):
##
##   PUT    /admin/v1/tenants/:tenant              {"token": "..."}
##   DELETE /admin/v1/tenants/:tenant
##   GET    /admin/v1/tenants/:tenant/keys         -> {"keys": [names]}
##   PUT    /admin/v1/tenants/:tenant/keys/:key    {"value": string | JSON}
##   DELETE /admin/v1/tenants/:tenant/keys/:key

import std/[asyncdispatch, asynchttpserver, json, os, strutils, tables, options]

import pixerver2/context
import pixerver2/ids
import pixerver2/jobs
import pixerver2/router
import pixerver2/server
import pixerver2/netpolicy
import pixerver2/statedb
import pixerver2/spec
import pixerver2/storage
import pixerver2/tenants
import pixerver2/types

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

proc newApp*(jobs: JobManager; dataDir, adminToken: string;
             maxUploadBytes = 100 * 1024 * 1024; allowPrivateNetworks = false): App =
  ## `allowPrivateNetworks` lets callbacks and network backends reach private
  ## and loopback addresses (for local development and tests).
  jobs.allowPrivateNetworks = allowPrivateNetworks
  App(tenants: newTenantStore(), jobs: jobs, adminToken: adminToken,
      dataDir: dataDir, maxUploadBytes: maxUploadBytes,
      allowPrivateNetworks: allowPrivateNetworks, keepOriginals: true)

proc restoreJobs*(app: App): int =
  ## Continues after a restart. The tenants have to be loaded.
  app.jobs.restoreJobs(proc(tenantId, jobId, request, hint: string):
      tuple[plan: JobPlan, callback: CallbackPlan] =
    let tenant = app.tenants.getTenant(tenantId)
    if tenant == nil:
      raise newException(SpecError, "the tenant was removed")
    buildPlan(tenant, parseJson(request), jobId, app.dataDir, hint,
              allowHttpsCallbacks = defined(ssl),
              allowPrivateNetworks = app.allowPrivateNetworks,
              keepOriginals = app.keepOriginals))

proc bearerToken(ctx: Context): string =
  let value = ctx.header("authorization").strip()
  if value.len > 7 and value[0 .. 6].toLowerAscii() == "bearer ":
    value[7 .. ^1].strip()
  else:
    ""

proc fail(ctx: Context; code: HttpCode; msg: string) {.async.} =
  await ctx.json(%*{"error": msg}, code)

proc bodyObject(ctx: Context): JsonNode =
  try:
    result = parseJson(ctx.req.body)
  except JsonParsingError, ValueError:
    return nil
  if result.kind != JObject:
    return nil

proc mountApi*(s: Server; app: App) =
  ## Registers the tenant and admin routes on `s`.

  let tenantAuth: MiddlewareFn = proc(ctx: Context) {.async, gcsafe.} =
    let tenant = app.tenants.authenticate(ctx.bearerToken())
    if tenant == nil:
      await ctx.fail(Http401, "missing or invalid tenant token")
      return
    ctx.set("tenant", tenant)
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

  let v1 = s.router.group("/v1", mws(tenantAuth))

  v1.post("/jobs") do (ctx: Context) {.async.}:
    let tenant = ctx.get("tenant", Tenant)
    if ctx.req.body.len > app.maxUploadBytes + 1024 * 1024:
      await ctx.fail(Http413, "the request is larger than allowed")
      return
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
    if upload.data.len > app.maxUploadBytes:
      await ctx.fail(Http413, "uploaded file exceeds " & $app.maxUploadBytes & " bytes")
      return
    let specText =
      if ctx.hasFile("request"): ctx.file("request").data
      else: ctx.field("request")
    if specText.strip().len == 0:
      await ctx.fail(Http400, "multipart field 'request' with the JSON spec is required")
      return
    var specJson: JsonNode
    try:
      specJson = parseJson(specText)
    except JsonParsingError, ValueError:
      await ctx.fail(Http400, "request is not valid JSON")
      return

    let hint =
      if upload.contentType.len > 0 and upload.contentType != "application/octet-stream":
        upload.contentType
      else:
        splitFile(upload.filename).ext
    let jobId = newJobId()
    var plan: JobPlan
    var callback: CallbackPlan
    try:
      (plan, callback) = buildPlan(tenant, specJson, jobId, app.dataDir, hint,
                                   allowHttpsCallbacks = defined(ssl),
                                   allowPrivateNetworks = app.allowPrivateNetworks,
                                   keepOriginals = app.keepOriginals)
      validateBackends(plan)
    except SpecError, StorageError, NetPolicyError:
      await ctx.fail(Http400, getCurrentExceptionMsg())
      return
    try:
      discard await app.jobs.submit(plan, callback, move upload.data, specText)
    except QueueFullError as e:
      await ctx.fail(Http503, e.msg)
      return
    except StateDbError as e:
      echo "pixerver2: could not queue a job: ", e.msg
      await ctx.fail(Http503, "the job could not be saved; retry later")
      return
    await ctx.json(%*{"jobId": jobId, "status": "queued",
                      "statusUrl": "/v1/jobs/" & jobId}, Http202)

  v1.get("/jobs/:id") do (ctx: Context) {.async.}:
    let tenant = ctx.get("tenant", Tenant)
    let id = ctx.params.getOrDefault("id")
    let rec = if isJobId(id): app.jobs.find(tenant.id, id) else: nil
    if rec == nil:
      await ctx.fail(Http404, "job not found")
      return
    await ctx.json(rec.toJson())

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
        echo "pixerver2: could not save tenant state: ", e.msg
        saved = false
    if not saved:
      await ctx.fail(Http500, "the change could not be saved; retry it")
    saved

  let admin = s.router.group("/admin/v1", mws(adminAuth))

  admin.put("/tenants/:tenant") do (ctx: Context) {.async.}:
    let body = ctx.bodyObject()
    if body == nil or not body.hasKey("token") or body["token"].kind != JString:
      await ctx.fail(Http400, "body must be {\"token\": \"...\", \"allowedHosts\": [...]}")
      return
    let id = ctx.params.getOrDefault("tenant")
    let existing = app.tenants.getTenant(id)
    # Rotating a token must not silently lift the tenant's restrictions.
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
    try:
      # Validate the allowlist before touching the store.
      Tenant(id: id).setAllowedHosts(hosts)
      let created = app.tenants.upsertTenant(id, body["token"].getStr())
      app.tenants.getTenant(id).setAllowedHosts(hosts)
      if not persisted(ctx, db.saveTenant(id, body["token"].getStr(), hosts)):
        return
      await ctx.json(%*{"tenant": id, "created": created, "allowedHosts": hosts},
                     if created: Http201 else: Http200)
    except TenantError as e:
      await ctx.fail(Http400, e.msg)

  admin.get("/tenants/:tenant") do (ctx: Context) {.async.}:
    let tenant = app.tenants.getTenant(ctx.params.getOrDefault("tenant"))
    if tenant == nil:
      await ctx.fail(Http404, "tenant not found")
      return
    await ctx.json(%*{"tenant": tenant.id, "allowedHosts": tenant.allowedHosts,
                      "keys": tenant.keyCount()})

  admin.delete("/tenants/:tenant") do (ctx: Context) {.async.}:
    let id = ctx.params.getOrDefault("tenant")
    if app.tenants.getTenant(id) == nil:
      await ctx.fail(Http404, "tenant not found")
      return
    if not persisted(ctx, db.deleteTenant(id)):
      return
    if app.tenants.removeTenant(id):
      await ctx.send(Http204, "")
    else:
      await ctx.fail(Http404, "tenant not found")

  admin.get("/tenants/:tenant/keys") do (ctx: Context) {.async.}:
    let tenant = app.tenants.getTenant(ctx.params.getOrDefault("tenant"))
    if tenant == nil:
      await ctx.fail(Http404, "tenant not found")
      return
    await ctx.json(%*{"keys": tenant.keyNames()})

  admin.put("/tenants/:tenant/keys/:key") do (ctx: Context) {.async.}:
    let tenant = app.tenants.getTenant(ctx.params.getOrDefault("tenant"))
    if tenant == nil:
      await ctx.fail(Http404, "tenant not found")
      return
    let body = ctx.bodyObject()
    if body == nil or not body.hasKey("value"):
      await ctx.fail(Http400, "body must be {\"value\": ...}")
      return
    let value = body["value"]
    try:
      let name = ctx.params.getOrDefault("key")
      let text = if value.kind == JString: value.getStr() else: $value
      tenant.setKey(name, text)
      if not persisted(ctx, db.saveKey(tenant.id, name, text)):
        return
      await ctx.send(Http204, "")
    except TenantError as e:
      await ctx.fail(Http400, e.msg)

  admin.delete("/tenants/:tenant/keys/:key") do (ctx: Context) {.async.}:
    let tenant = app.tenants.getTenant(ctx.params.getOrDefault("tenant"))
    if tenant == nil:
      await ctx.fail(Http404, "tenant not found")
      return
    let name = ctx.params.getOrDefault("key")
    if tenant.getKey(name).isNone:
      await ctx.fail(Http404, "key not found")
      return
    if not persisted(ctx, db.deleteKey(tenant.id, name)):
      return
    if tenant.deleteKey(name):
      await ctx.send(Http204, "")
    else:
      await ctx.fail(Http404, "key not found")
