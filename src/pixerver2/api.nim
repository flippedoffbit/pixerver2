## HTTP API. Three credentials, each for one purpose:
##
## The operator's admin token (`PIXERVER_ADMIN_TOKEN`) onboards tenants:
##
##   PUT    /admin/v1/tenants/:tenant              {"allowedHosts"?} -> its first tenant token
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
##   GET    /v1/jobs                   ?status=&uploadIdPrefix=&limit=
##   GET    /v1/jobs/:id               by job id or by the tenant's upload id
##
## An upload token, signed by the tenant's backend with one of those secrets
## (see uploadtoken.nim), is what the tenant's user uploads one file with. The
## request names the tenant in `X-Pixerver-Tenant`:
##
##   POST /v1/jobs        multipart: `file` -> 202 {"jobId", "uploadId", "status", "statusUrl"}
##   GET  /v1/jobs/:id    the job of this token only, also after it expired

import std/[asyncdispatch, asynchttpserver, json, os, strutils, tables, times, options]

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
    db.saveTenant(tenant.id, tenant.allowedHosts, $tenant.limits.toJson())
    for id in tenant.tokenIds(): db.saveTenantToken(tenant.id, id, tenant.tokenHashOf(id))
    for id in tenant.secretIds(): db.saveSecret(tenant.id, id, tenant.secretOf(id))
    for name in tenant.keyNames(): db.saveKey(tenant.id, name, tenant.getKey(name).get())

const TenantHeader* = "X-Pixerver-Tenant"

proc view(tenant: Tenant): JsonNode =
  ## Names and numbers only: never a token, a secret or a key's value.
  %*{"tenant": tenant.id, "allowedHosts": tenant.allowedHosts, "limits": tenant.limits.toJson(),
     "tokens": tenant.tokenIds(), "secrets": tenant.secretIds(), "keys": tenant.keyCount(),
     "keyNames": tenant.keyNames()}

proc uploadLimit*(app: App; tenant: Tenant; token: UploadToken): int =
  ## The smallest of the service's, the tenant's and the token's limit.
  result = app.maxUploadBytes
  if tenant.limits.maxUploadBytes > 0:
    result = min(result, tenant.limits.maxUploadBytes)
  if token != nil and token.maxBytes > 0 and token.maxBytes < result:
    result = token.maxBytes.int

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
    ## The tenant's own backend, with a tenant token.
    let tenant = app.tenants.authenticate(ctx.bearerToken())
    if tenant == nil:
      await ctx.fail(Http401, "missing or invalid tenant token")
      return
    ctx.set("tenant", tenant)
    await ctx.next()

  let jobAuth: MiddlewareFn = proc(ctx: Context) {.async, gcsafe.} =
    ## A tenant token, or an upload token signed with a secret of the tenant
    ## that the request names. Runs before any of the upload is read.
    let bearer = ctx.bearerToken()
    if '.' notin bearer:
      let tenant = app.tenants.authenticate(bearer)
      if tenant == nil:
        await ctx.fail(Http401, "missing or invalid token")
        return
      ctx.set("tenant", tenant)
      await ctx.next()
      return
    var token: UploadToken
    try:
      token = parseUploadToken(bearer)
    except TokenError as e:
      await ctx.fail(Http401, e.msg)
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

  for path in ["/v1/jobs", "/v1/jobs/:id"]:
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
    try:
      token.checkTimes(getTime().toUnix(), tenant.limits.maxTokenSeconds)
    except TokenError as e:
      await ctx.fail(Http401, e.msg)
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
      await ctx.fail(Http413, "the upload is larger than the " & $app.uploadLimit(tenant, token) &
                     " bytes allowed")
      return
    await ctx.next())) do (ctx: Context) {.async.}:
    let tenant = ctx.get("tenant", Tenant)
    let token = ctx.get("uploadToken", UploadToken)
    let limit = app.uploadLimit(tenant, token)
    if ctx.req.body.len > limit + 1024 * 1024:
      await ctx.fail(Http413, "the upload is larger than the " & $limit & " bytes allowed")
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
        await ctx.fail(Http413, "the upload is larger than the " & $limit & " bytes allowed")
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
        (plan, callback) = buildPlan(tenant, token.contract, jobId, app.dataDir, hint,
                                     allowHttpsCallbacks = defined(ssl),
                                     allowPrivateNetworks = app.allowPrivateNetworks,
                                     keepOriginals = app.keepOriginals, keyPrefix = token.id)
        validateBackends(plan)
      except SpecError, StorageError, NetPolicyError:
        await ctx.fail(Http400, getCurrentExceptionMsg())
        return
      try:
        discard await app.jobs.submit(plan, callback, move upload.data, $token.contract,
                                      token.id, token.expiresAt, token.reference)
        accepted = true
      except QueueFullError as e:
        await ctx.fail(Http503, e.msg)
        return
      except StateDbError as e:
        echo "pixerver2: could not queue a job: ", e.msg
        await ctx.fail(Http503, "the job could not be saved; retry later")
        return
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
    var list = newJArray()
    for rec in app.jobs.list(tenant.id, status, ctx.query.getOrDefault("uploadIdPrefix"), limit):
      list.add rec.toJson()
    await ctx.json(%*{"jobs": list})

  jobs.get("/:id") do (ctx: Context) {.async.}:
    let tenant = ctx.get("tenant", Tenant)
    let id = ctx.params.getOrDefault("id")
    var rec = if isJobId(id): app.jobs.find(tenant.id, id) else: nil
    if ctx.has("uploadToken"):
      # Its own job only; that it was used or has expired does not matter.
      let own = ctx.get("uploadToken", UploadToken).id
      if rec == nil and id == own:
        rec = app.jobs.findUpload(tenant.id, id)
      if rec != nil and rec.uploadId != own:
        rec = nil
    elif rec == nil:
      rec = app.jobs.findUpload(tenant.id, id)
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
    ## Creates the tenant and issues its first token, or changes its hosts.
    var body = ctx.bodyObject()
    if body == nil:
      if ctx.req.body.strip().len > 0:
        await ctx.fail(Http400, "body must be {\"allowedHosts\": [...]} or empty")
        return
      body = newJObject()
    if body.hasKey("token"):
      await ctx.fail(Http400, "tenant tokens are issued by the service; leave out \"token\"")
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
    try:
      # Validate the allowlist before touching the store.
      Tenant(id: id).setAllowedHosts(hosts)
      let created = app.tenants.addTenant(id)
      let tenant = app.tenants.getTenant(id)
      tenant.setAllowedHosts(hosts)
      var answer = %*{"tenant": id, "created": created, "allowedHosts": hosts}
      if created:
        let issued = app.tenants.issueToken(tenant)
        answer["token"] = %issued.token
        answer["tokenId"] = %issued.id
      if not persisted(ctx, app.persistTenant(tenant)):
        if created: discard app.tenants.removeTenant(id)
        return
      await ctx.json(answer, if created: Http201 else: Http200)
    except TenantError as e:
      await ctx.fail(Http400, e.msg)

  admin.post("/tenants/:tenant/tokens") do (ctx: Context) {.async.}:
    ## Another tenant token. The earlier one keeps working until it is revoked.
    let tenant = app.tenants.getTenant(ctx.params.getOrDefault("tenant"))
    if tenant == nil:
      await ctx.fail(Http404, "tenant not found")
      return
    try:
      let issued = app.tenants.issueToken(tenant)
      if not persisted(ctx, db.saveTenantToken(tenant.id, issued.id, tenant.tokenHashOf(issued.id))):
        discard app.tenants.revokeToken(tenant, issued.id)
        return
      await ctx.json(%*{"tenant": tenant.id, "token": issued.token, "tokenId": issued.id}, Http201)
    except TenantError as e:
      await ctx.fail(Http409, e.msg)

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
    try:
      let name = ctx.params.getOrDefault("key")
      let text = if value.kind == JString: value.getStr() else: $value
      tenant.setKey(name, text)
      if not persisted(ctx, db.saveKey(tenant.id, name, text)):
        return
      await ctx.send(Http204, "")
    except TenantError as e:
      await ctx.fail(Http400, e.msg)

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
    try:
      tenant.setSecret(id, secret)
    except TenantError as e:
      await ctx.fail(Http400, e.msg)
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
    try:
      limits = parseLimits(ctx.bodyObject(), tenant.limits)
    except TenantError as e:
      await ctx.fail(Http400, e.msg)
      return
    if not persisted(ctx, db.saveTenant(tenant.id, tenant.allowedHosts, $limits.toJson())):
      return
    tenant.limits = limits
    await ctx.json(limits.toJson())
