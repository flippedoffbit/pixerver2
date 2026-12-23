## In-memory tenant registry with per-tenant key maps.
##
## Each tenant owns a bearer token and an isolated key/value map. Request specs
## reference keys by name (`configKey`, `credentialsKey`,
## `callbackCredentialsKey`, transformer keys) so secrets and endpoints never
## travel in the request itself. Lookups only ever consult the authenticated
## tenant's own map.
##
## The store is owned by the async server thread and is not thread-safe.
## Contents do not survive a restart; tenants are provisioned through the
## admin API.

import std/[options, strutils, tables, algorithm]

import pixerver2/netpolicy

const
  MinTokenLength* = 24
  MaxKeyValueBytes* = 1024 * 1024 ## room for watermark images
  MaxKeysPerTenant* = 1024

type
  TenantError* = object of CatchableError

  Tenant* = ref object of RootObj
    id*: string
    token: string
    allowedHosts*: seq[string] ## outbound host allowlist; empty allows any public host
    keys: Table[string, string]

  TenantStore* = ref object
    tenants: Table[string, Tenant]
    byToken: Table[string, string]

proc newTenantStore*(): TenantStore =
  TenantStore(tenants: initTable[string, Tenant](), byToken: initTable[string, string]())

proc constantTimeEquals*(a, b: string): bool =
  ## Compares secrets without an early exit on the first differing byte.
  var diff = a.len xor b.len
  for i in 0 ..< max(a.len, b.len):
    let x = if i < a.len: a[i].int else: 0
    let y = if i < b.len: b[i].int else: 0
    diff = diff or (x xor y)
  diff == 0

proc isValidTenantId*(id: string): bool =
  id.len in 1 .. 64 and id[0] in {'a'..'z', '0'..'9'} and
    id.allCharsInSet({'a'..'z', '0'..'9', '_', '-'})

proc isValidKeyName*(name: string): bool =
  name.len in 1 .. 128 and
    name.allCharsInSet({'a'..'z', 'A'..'Z', '0'..'9', '_', '-', '.', ':'})

proc isValidToken(token: string): bool =
  token.len in MinTokenLength .. 512 and token.allCharsInSet({'!'..'~'})

proc setAllowedHosts*(tenant: Tenant; hosts: seq[string]) =
  var cleaned: seq[string]
  for h in hosts:
    let pattern = h.strip().toLowerAscii()
    if not isValidHostPattern(pattern):
      raise newException(TenantError, "invalid allowed host pattern: '" & h & "'")
    cleaned.add pattern
  if cleaned.len > 256:
    raise newException(TenantError, "at most 256 allowed host patterns")
  tenant.allowedHosts = cleaned

proc upsertTenant*(store: TenantStore; id, token: string): bool =
  ## Creates the tenant or replaces its token; returns true when created.
  ## Existing keys are kept when only the token changes.
  if not isValidTenantId(id):
    raise newException(TenantError, "tenant id must match [a-z0-9][a-z0-9_-]{0,63}")
  if not isValidToken(token):
    raise newException(TenantError, "token must be " & $MinTokenLength &
      "-512 printable ASCII characters without spaces")
  if token in store.byToken and store.byToken[token] != id:
    raise newException(TenantError, "token is already used by another tenant")
  if id in store.tenants:
    let tenant = store.tenants[id]
    store.byToken.del(tenant.token)
    tenant.token = token
    store.byToken[token] = id
    false
  else:
    store.tenants[id] = Tenant(id: id, token: token, keys: initTable[string, string]())
    store.byToken[token] = id
    true

proc removeTenant*(store: TenantStore; id: string): bool =
  if id notin store.tenants:
    return false
  store.byToken.del(store.tenants[id].token)
  store.tenants.del(id)
  true

proc getTenant*(store: TenantStore; id: string): Tenant =
  store.tenants.getOrDefault(id)

proc authenticate*(store: TenantStore; token: string): Tenant =
  ## Returns the tenant owning `token`, or nil.
  if token.len == 0:
    return nil
  let id = store.byToken.getOrDefault(token)
  if id.len == 0:
    return nil
  let tenant = store.tenants.getOrDefault(id)
  if tenant != nil and constantTimeEquals(tenant.token, token): tenant else: nil

proc setKey*(tenant: Tenant; name, value: string) =
  if not isValidKeyName(name):
    raise newException(TenantError, "key name must be 1-128 characters of [A-Za-z0-9_.:-]")
  if value.len > MaxKeyValueBytes:
    raise newException(TenantError, "key value exceeds " & $MaxKeyValueBytes & " bytes")
  if name notin tenant.keys and tenant.keys.len >= MaxKeysPerTenant:
    raise newException(TenantError, "tenant already has " & $MaxKeysPerTenant & " keys")
  tenant.keys[name] = value

proc deleteKey*(tenant: Tenant; name: string): bool =
  if name notin tenant.keys:
    return false
  tenant.keys.del(name)
  true

proc getKey*(tenant: Tenant; name: string): Option[string] =
  if name in tenant.keys: some(tenant.keys[name]) else: none(string)

proc keyCount*(tenant: Tenant): int =
  tenant.keys.len

proc keyNames*(tenant: Tenant): seq[string] =
  for name in tenant.keys.keys:
    result.add name
  result.sort()
