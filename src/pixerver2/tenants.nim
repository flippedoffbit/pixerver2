## In-memory tenant registry.
##
## A tenant has three things, each for one purpose:
##
## - tenant tokens, issued by the operator. The tenant's backend configures
##   the rest with one. Only their SHA-256 is kept.
## - signing secrets, set by the tenant. Its upload tokens are signed with one
##   (see uploadtoken.nim), so these have to be kept as they are.
## - keys: an isolated key/value map. Requests name keys (`configKey`,
##   `credentialsKey`, `callbackCredentialsKey`, transformer keys), so secrets
##   and endpoints never travel in a request. Lookups only ever consult the
##   authenticated tenant's own map.
##
## The store is owned by the async server thread and is not thread-safe. The
## state database (statedb.nim) keeps a copy across restarts.

import std/[json, options, strutils, tables, algorithm]

import pixerver2/crypto
import pixerver2/ids
import pixerver2/netpolicy

const
  MinTokenLength* = 24
  MaxKeyValueBytes* = 1024 * 1024 ## room for watermark images
  MaxKeysPerTenant* = 1024
  MaxTokensPerTenant* = 2  ## the old and the new one while a client changes over
  MaxSecretsPerTenant* = 4
  MinSecretLength* = 32
  TokenPrefix* = "pxt_"
  SecretPrefix* = "pxs_"
  DefaultTokenSeconds* = 3600
  MaxTokenSeconds* = 24 * 3600

type
  TenantError* = object of CatchableError

  TenantLimits* = object
    ## What the tenant allows its upload tokens. The service's own limits hold
    ## as well.
    maxUploadBytes*: int   ## 0: the service's limit
    maxTokenSeconds*: int  ## how far ahead a token may expire

  Tenant* = ref object of RootObj
    id*: string
    tokens: OrderedTable[string, string]  ## id -> SHA-256 of the token, in hex
    secrets: OrderedTable[string, string] ## id (`kid`) -> signing secret
    limits*: TenantLimits
    allowedHosts*: seq[string] ## outbound host allowlist; empty allows any public host
    suspended*: bool ## set by the operator: no uploads, everything else as before
    keys: Table[string, string]

  TenantStore* = ref object
    tenants: Table[string, Tenant]
    byHash: Table[string, string] ## token hash -> tenant id

proc newTenantStore*(): TenantStore =
  TenantStore(tenants: initTable[string, Tenant](), byHash: initTable[string, string]())

proc newTenant(id: string): Tenant =
  Tenant(id: id, keys: initTable[string, string](),
         limits: TenantLimits(maxTokenSeconds: DefaultTokenSeconds))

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

proc tokenHash*(token: string): string = toHex(sha256(token))

proc isTokenHash(hash: string): bool =
  hash.len == 64 and hash.allCharsInSet({'0'..'9', 'a'..'f'})

proc addTenant*(store: TenantStore; id: string): bool =
  ## True when the tenant is new.
  if not isValidTenantId(id):
    raise newException(TenantError, "tenant id must match [a-z0-9][a-z0-9_-]{0,63}")
  if id in store.tenants:
    return false
  store.tenants[id] = newTenant(id)
  true

proc getTenant*(store: TenantStore; id: string): Tenant =
  store.tenants.getOrDefault(id)

proc addTokenHash*(store: TenantStore; tenant: Tenant; tokenId, hash: string) =
  ## A token that was issued before, as the state database keeps it.
  if not isValidKeyName(tokenId) or not isTokenHash(hash):
    raise newException(TenantError, "not a saved tenant token")
  if hash in store.byHash and (store.byHash[hash] != tenant.id or tokenId notin tenant.tokens):
    raise newException(TenantError, "token is already used by another tenant")
  if tokenId notin tenant.tokens and tenant.tokens.len >= MaxTokensPerTenant:
    raise newException(TenantError, "a tenant has at most " & $MaxTokensPerTenant &
      " tokens; revoke one first")
  if tokenId in tenant.tokens:
    store.byHash.del(tenant.tokens[tokenId])
  tenant.tokens[tokenId] = hash
  store.byHash[hash] = tenant.id

proc issueToken*(store: TenantStore; tenant: Tenant): tuple[id, token: string] =
  ## A new tenant token. It cannot be shown again: only its hash is kept.
  result.token = TokenPrefix & randomToken(32)
  let hash = tokenHash(result.token)
  result.id = hash[0 .. 7]
  store.addTokenHash(tenant, result.id, hash)

proc revokeToken*(store: TenantStore; tenant: Tenant; tokenId: string): bool =
  if tokenId notin tenant.tokens:
    return false
  store.byHash.del(tenant.tokens[tokenId])
  tenant.tokens.del(tokenId)
  true

proc tokenIds*(tenant: Tenant): seq[string] =
  for id in tenant.tokens.keys: result.add id

proc tokenHashOf*(tenant: Tenant; tokenId: string): string =
  tenant.tokens.getOrDefault(tokenId)

proc upsertTenant*(store: TenantStore; id, token: string): bool =
  ## Creates the tenant, or replaces its tokens, with a token chosen by the
  ## caller: for a tenants file and for tests. Returns true when created.
  if not isValidToken(token):
    raise newException(TenantError, "token must be " & $MinTokenLength &
      "-512 printable ASCII characters without spaces")
  let hash = tokenHash(token)
  if hash in store.byHash and store.byHash[hash] != id:
    raise newException(TenantError, "token is already used by another tenant")
  result = store.addTenant(id)
  let tenant = store.tenants[id]
  for tokenId in tenant.tokenIds():
    discard store.revokeToken(tenant, tokenId)
  store.addTokenHash(tenant, hash[0 .. 7], hash)

proc removeTenant*(store: TenantStore; id: string): bool =
  if id notin store.tenants:
    return false
  for hash in store.tenants[id].tokens.values:
    store.byHash.del(hash)
  store.tenants.del(id)
  true

proc authenticate*(store: TenantStore; token: string): Tenant =
  ## Returns the tenant owning the tenant token `token`, or nil.
  if token.len == 0 or token.len > 512:
    return nil
  let hash = tokenHash(token)
  let id = store.byHash.getOrDefault(hash)
  if id.len == 0:
    return nil
  let tenant = store.tenants.getOrDefault(id)
  if tenant == nil:
    return nil
  for known in tenant.tokens.values:
    if constantTimeEquals(known, hash): return tenant
  nil

proc setSecret*(tenant: Tenant; id, secret: string) =
  ## Adds or replaces a signing secret. `id` is the `kid` of upload tokens.
  if not isValidKeyName(id) or id.len > 64:
    raise newException(TenantError, "secret id must be 1-64 characters of [A-Za-z0-9_.:-]")
  if secret.len notin MinSecretLength .. 512 or not secret.allCharsInSet({'!'..'~'}):
    raise newException(TenantError, "a signing secret must be " & $MinSecretLength &
      "-512 printable ASCII characters without spaces")
  if id notin tenant.secrets and tenant.secrets.len >= MaxSecretsPerTenant:
    raise newException(TenantError, "a tenant has at most " & $MaxSecretsPerTenant &
      " signing secrets; delete one first")
  tenant.secrets[id] = secret

proc newSecret*(): string =
  SecretPrefix & randomToken(32)

proc deleteSecret*(tenant: Tenant; id: string): bool =
  if id notin tenant.secrets:
    return false
  tenant.secrets.del(id)
  true

proc secretIds*(tenant: Tenant): seq[string] =
  for id in tenant.secrets.keys: result.add id

proc secretsFor*(tenant: Tenant; keyId: string): seq[string] =
  ## The secrets a token with this `kid` may be signed with.
  if keyId.len == 0:
    for secret in tenant.secrets.values: result.add secret
  elif keyId in tenant.secrets:
    result.add tenant.secrets[keyId]

proc secretOf*(tenant: Tenant; id: string): string =
  ## For saving only.
  tenant.secrets.getOrDefault(id)

proc toJson*(limits: TenantLimits): JsonNode =
  %*{"maxUploadBytes": limits.maxUploadBytes, "maxTokenSeconds": limits.maxTokenSeconds}

proc parseLimits*(node: JsonNode; current: TenantLimits): TenantLimits =
  ## Members that are left out keep their value.
  if node == nil or node.kind != JObject:
    raise newException(TenantError, "limits must be an object")
  result = current
  for name, value in node.pairs:
    if value.kind != JInt:
      raise newException(TenantError, "limits." & name & " must be a whole number")
    let number = value.getBiggestInt()
    case name
    of "maxUploadBytes":
      if number < 0 or number > high(int32).int64 * 1024:
        raise newException(TenantError, "limits.maxUploadBytes must be 0 (the service's limit) or more")
      result.maxUploadBytes = number.int
    of "maxTokenSeconds":
      if number notin 1 .. MaxTokenSeconds:
        raise newException(TenantError, "limits.maxTokenSeconds must be between 1 and " &
          $MaxTokenSeconds)
      result.maxTokenSeconds = number.int
    else:
      raise newException(TenantError, "unknown limit '" & name &
        "'; there are maxUploadBytes and maxTokenSeconds")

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

proc loadTenants*(store: TenantStore; doc: JsonNode): int =
  ## Seeds the store from a JSON document and returns the number of tenants:
  ##
  ##   {"tenants": {"acme": {"token": "...", "allowedHosts": ["*.acme.com"],
  ##                         "secrets": {"2026": "..."},
  ##                         "limits": {"maxTokenSeconds": 600},
  ##                         "keys": {"dir-config": {"path": "out"},
  ##                                  "cb-token": "secret"}}}}
  ##
  ## Everything but the name is optional. `tokenHashes` ({id: hash}) is how the
  ## state database hands back tokens it no longer knows. Object/array key
  ## values are stored as JSON text, strings as-is. The whole document is
  ## validated before anything is added.
  if doc == nil or doc.kind != JObject or not doc.hasKey("tenants") or
      doc["tenants"].kind != JObject:
    raise newException(TenantError, "tenants file must be {\"tenants\": {...}}")
  let staged = newTenantStore()
  for id, entry in doc["tenants"].pairs:
    if entry.kind != JObject:
      raise newException(TenantError, "tenant '" & id & "' must be an object")
    discard staged.addTenant(id)
    let tenant = staged.getTenant(id)
    if entry.hasKey("token"):
      if entry["token"].kind != JString:
        raise newException(TenantError, "tenant '" & id & "' token must be a string")
      discard staged.upsertTenant(id, entry["token"].getStr())
    for part in ["tokenHashes", "secrets"]:
      if entry.hasKey(part):
        if entry[part].kind != JObject:
          raise newException(TenantError, "tenant '" & id & "' " & part & " must be an object")
        for name, value in entry[part].pairs:
          if value.kind != JString:
            raise newException(TenantError, "tenant '" & id & "' " & part & " must hold strings")
          if part == "secrets": tenant.setSecret(name, value.getStr())
          else: staged.addTokenHash(tenant, name, value.getStr())
    if entry.hasKey("limits"):
      tenant.limits = parseLimits(entry["limits"], tenant.limits)
    if entry.hasKey("suspended"):
      if entry["suspended"].kind != JBool:
        raise newException(TenantError, "tenant '" & id & "' suspended must be true or false")
      tenant.suspended = entry["suspended"].getBool()
    if entry.hasKey("allowedHosts"):
      if entry["allowedHosts"].kind != JArray:
        raise newException(TenantError, "tenant '" & id & "' allowedHosts must be an array")
      var hosts: seq[string]
      for h in entry["allowedHosts"]:
        if h.kind != JString:
          raise newException(TenantError, "tenant '" & id & "' allowedHosts must be strings")
        hosts.add h.getStr()
      tenant.setAllowedHosts(hosts)
    if entry.hasKey("keys"):
      if entry["keys"].kind != JObject:
        raise newException(TenantError, "tenant '" & id & "' keys must be an object")
      for name, value in entry["keys"].pairs:
        tenant.setKey(name, if value.kind == JString: value.getStr() else: $value)
  for id, tenant in staged.tenants:
    if id in store.tenants:
      raise newException(TenantError, "tenant '" & id & "' already exists")
    for hash in tenant.tokens.values:
      if hash in store.byHash:
        raise newException(TenantError, "token is already used by another tenant")
  for id, tenant in staged.tenants:
    store.tenants[id] = tenant
    for hash in tenant.tokens.values:
      store.byHash[hash] = id
    inc result

proc tenantIds*(store: TenantStore): seq[string] =
  for id in store.tenants.keys: result.add id
  result.sort()
