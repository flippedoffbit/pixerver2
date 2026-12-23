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

import std/[asyncdispatch, asynchttpserver, json, os, strutils, tables]

import pixerver2/context
import pixerver2/ids
import pixerver2/jobs
import pixerver2/router
import pixerver2/server
import pixerver2/spec
import pixerver2/tenants
import pixerver2/types

type
  App* = ref object
    tenants*: TenantStore
    jobs*: JobManager
    adminToken*: string
    dataDir*: string
    maxUploadBytes*: int

proc newApp*(jobs: JobManager; dataDir, adminToken: string;
             maxUploadBytes = 100 * 1024 * 1024): App =
  App(tenants: newTenantStore(), jobs: jobs, adminToken: adminToken,
      dataDir: dataDir, maxUploadBytes: maxUploadBytes)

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
    try:
      ctx.parseMultipartForm(maxMemory = app.maxUploadBytes + 1024 * 1024)
    except FormSizeError as e:
      await ctx.fail(Http413, e.msg)
      return
    if not ctx.hasFile("file"):
      await ctx.fail(Http400, "multipart field 'file' with the image is required")
      return
    let upload = ctx.file("file")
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
                                   allowHttpsCallbacks = defined(ssl))
    except SpecError as e:
      await ctx.fail(Http400, e.msg)
      return
    try:
      discard app.jobs.submit(plan, callback, upload.data)
    except QueueFullError as e:
      await ctx.fail(Http503, e.msg)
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

  let admin = s.router.group("/admin/v1", mws(adminAuth))

  admin.put("/tenants/:tenant") do (ctx: Context) {.async.}:
    let body = ctx.bodyObject()
    if body == nil or not body.hasKey("token") or body["token"].kind != JString:
      await ctx.fail(Http400, "body must be {\"token\": \"...\"}")
      return
    try:
      let created = app.tenants.upsertTenant(ctx.params.getOrDefault("tenant"),
                                             body["token"].getStr())
      await ctx.json(%*{"tenant": ctx.params.getOrDefault("tenant"), "created": created},
                     if created: Http201 else: Http200)
    except TenantError as e:
      await ctx.fail(Http400, e.msg)

  admin.delete("/tenants/:tenant") do (ctx: Context) {.async.}:
    if app.tenants.removeTenant(ctx.params.getOrDefault("tenant")):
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
      tenant.setKey(ctx.params.getOrDefault("key"),
                    if value.kind == JString: value.getStr() else: $value)
      await ctx.send(Http204, "")
    except TenantError as e:
      await ctx.fail(Http400, e.msg)

  admin.delete("/tenants/:tenant/keys/:key") do (ctx: Context) {.async.}:
    let tenant = app.tenants.getTenant(ctx.params.getOrDefault("tenant"))
    if tenant == nil:
      await ctx.fail(Http404, "tenant not found")
      return
    if tenant.deleteKey(ctx.params.getOrDefault("key")):
      await ctx.send(Http204, "")
    else:
      await ctx.fail(Http404, "key not found")
