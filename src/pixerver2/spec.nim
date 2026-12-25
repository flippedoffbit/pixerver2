## Request spec parsing and per-tenant key resolution.
##
## A request spec (the JSON sent with each upload) describes backends,
## transformers, named resolutions, optional keep-original and the conversion
## jobs. Anything sensitive is referenced by key name and resolved here
## against the authenticated tenant's key map. The resolved `JobPlan` holds
## plain values only, so it can be handed to a worker thread.

import std/[json, options, strutils, tables, uri]

import pixerver2/imagecodecs
import pixerver2/imageops
import pixerver2/netpolicy
import pixerver2/tenants

const
  MaxConversionJobs* = 32
  MaxResolutions* = 32
  MaxDestinationWrites* = 1024
  MaxOutputDimension* = 16384

type
  SpecError* = object of CatchableError

  BackendKind* = enum
    backendDirectory = "directory"
    backendHttp = "http"
    backendS3 = "s3"
    backendGcs = "gcs"
    backendAzure = "azure"
    backendFtp = "ftp"
    backendSftp = "sftp"

  BackendTarget* = object
    name*: string        ## e.g. "s3:public"
    kind*: BackendKind
    config*: string      ## resolved value of configKey ("" when not given)
    credentials*: string ## resolved value of credentialsKey; never reported

  ResolutionPlan* = object
    name*: string
    width*, height*: int
    fit*: FitMode
    filter*: ResizeFilter
    enlarge*: bool

  TransformPlan* = object
    name*: string     ## e.g. "crop" or "crop:square"
    kind*: string     ## crop, rotate or watermark
    settings*: string ## resolved JSON text

  OutputPlan* = object
    name*: string
    codec*: ImageCodec
    resolutions*: seq[ResolutionPlan]
    transforms*: seq[TransformPlan]
    destinations*: seq[string]
    settings*: string ## codec settings as JSON text

  JobPlan* = object
    jobId*: string
    keyPrefix*: string ## first part of every stored file's name: the upload id, or the job id
    tenantId*: string
    dataDir*: string
    sourceHint*: string ## upload content type or file extension
    backends*: seq[BackendTarget]
    keepOriginal*: bool
    originalBackends*: seq[string] ## empty: the service's private folder
    outputs*: seq[OutputPlan]
    allowPrivateNetworks*: bool ## outbound policy for network backends
    allowedHosts*: seq[string]  ## tenant host allowlist (empty: any)

  CallbackPlan* = object
    url*: string
    token*: string

proc fail(msg: string) {.noreturn.} =
  raise newException(SpecError, msg)

proc isValidName*(name: string): bool =
  ## Output/resolution names: lowercase so keys are portable across
  ## case-insensitive filesystems and object stores.
  name.len in 1 .. 64 and name[0] in {'a'..'z', '0'..'9'} and
    name.allCharsInSet({'a'..'z', '0'..'9', '_', '-'})

proc isValidQualifiedName(name: string): bool =
  ## "kind" or "kind:qualifier", e.g. "s3:public".
  let parts = name.split(':')
  parts.len in 1 .. 2 and isValidName(parts[0]) and
    (parts.len == 1 or isValidName(parts[1]))

proc field(node: JsonNode; key: string): JsonNode =
  if node != nil and node.kind == JObject and node.hasKey(key): node[key] else: nil

proc intValue(node: JsonNode; path: string; default = 0): int =
  if node == nil or node.kind == JNull:
    return default
  case node.kind
  of JInt: node.getInt()
  of JString:
    try: parseInt(node.getStr().strip())
    except ValueError: fail(path & " must be an integer")
  else: fail(path & " must be an integer")

proc boolValue(node: JsonNode; path: string; default: bool): bool =
  if node == nil or node.kind == JNull:
    return default
  case node.kind
  of JBool: node.getBool()
  of JString:
    case node.getStr().strip().normalize()
    of "true", "1", "yes": true
    of "false", "0", "no": false
    else: fail(path & " must be a boolean")
  else: fail(path & " must be a boolean")

proc stringValue(node: JsonNode; path: string): string =
  if node == nil or node.kind != JString:
    fail(path & " must be a string")
  node.getStr()

proc stringList(node: JsonNode; path: string): seq[string] =
  if node == nil or node.kind == JNull:
    return @[]
  case node.kind
  of JString:
    result = @[node.getStr()]
  of JArray:
    for i, item in node.elems:
      result.add stringValue(item, path & "[" & $i & "]")
  else:
    fail(path & " must be a string or an array of strings")

proc noDuplicates(names: seq[string]; path: string) =
  ## The same file would be planned, counted and reported twice.
  for i, name in names:
    if name in names[0 ..< i]:
      fail(path & ": '" & name & "' is listed twice")

const KnownMembers = ["callbackUrl", "callbackCredentialsKey", "backends", "transformers",
                      "resolutions", "keepOriginal", "keepOrginal", "conversionJobs"]

proc unknownMembers*(spec: JsonNode): seq[string] =
  ## Members of a request that nothing reads. A token may carry claims of the
  ## tenant's own, so they are not an error; the request check lists them.
  if spec != nil and spec.kind == JObject:
    for name in spec.keys:
      if name notin KnownMembers: result.add name

proc resolveKey(tenant: Tenant; keyNode: JsonNode; path: string): string =
  let key = stringValue(keyNode, path)
  let value = tenant.getKey(key)
  if value.isNone:
    fail(path & ": key '" & key & "' is not set for this tenant")
  value.get()

proc parseBackends(tenant: Tenant; node: JsonNode): seq[BackendTarget] =
  if node == nil or node.kind != JObject or node.len == 0:
    fail("backends must be a non-empty object")
  for name, entry in node.pairs:
    let path = "backends." & name
    if not isValidQualifiedName(name):
      fail(path & ": backend names must look like 'kind' or 'kind:label' using [a-z0-9_-]")
    if entry.kind != JObject:
      fail(path & " must be an object")
    var target = BackendTarget(name: name)
    let kindName = name.split(':')[0]
    try:
      target.kind = parseEnum[BackendKind](kindName)
    except ValueError:
      fail(path & ": unknown backend type '" & kindName & "'")
    if entry.field("configKey") != nil:
      target.config = resolveKey(tenant, entry.field("configKey"), path & ".configKey")
    if entry.field("credentialsKey") != nil:
      target.credentials = resolveKey(tenant, entry.field("credentialsKey"),
                                      path & ".credentialsKey")
    result.add target

proc parseTransformers(tenant: Tenant; node: JsonNode): Table[string, TransformPlan] =
  result = initTable[string, TransformPlan]()
  if node == nil or node.kind == JNull:
    return
  if node.kind != JObject:
    fail("transformers must be an object")
  for name, keyNode in node.pairs:
    let path = "transformers." & name
    if not isValidQualifiedName(name):
      fail(path & ": transformer names must look like 'kind' or 'kind:label'")
    let kind = name.split(':')[0]
    if kind notin ["crop", "rotate", "watermark"]:
      fail(path & ": unknown transformer type '" & kind & "'")
    result[name] = TransformPlan(name: name, kind: kind,
                                 settings: resolveKey(tenant, keyNode, path))

proc parseResolutions(node: JsonNode): Table[string, ResolutionPlan] =
  result = initTable[string, ResolutionPlan]()
  if node == nil or node.kind != JObject or node.len == 0:
    fail("resolutions must be a non-empty object")
  if node.len > MaxResolutions:
    fail("at most " & $MaxResolutions & " resolutions are allowed")
  for name, entry in node.pairs:
    let path = "resolutions." & name
    if not isValidName(name):
      fail(path & ": resolution names must match [a-z0-9][a-z0-9_-]{0,63}")
    if entry.kind != JObject:
      fail(path & " must be an object")
    var plan = ResolutionPlan(name: name)
    plan.width = intValue(entry.field("width"), path & ".width")
    plan.height = intValue(entry.field("height"), path & ".height")
    for (value, label) in [(plan.width, "width"), (plan.height, "height")]:
      if value < 0 or value > MaxOutputDimension:
        fail(path & "." & label & " must be between 0 and " & $MaxOutputDimension)
    try:
      plan.fit = parseFitMode(if entry.field("fit") == nil: "inside"
                              else: stringValue(entry.field("fit"), path & ".fit"))
      plan.filter = parseResizeFilter(if entry.field("filter") == nil: "lanczos3"
                                      else: stringValue(entry.field("filter"), path & ".filter"))
    except ValueError as e:
      fail(path & ": " & e.msg)
    plan.enlarge = boolValue(entry.field("enlarge"), path & ".enlarge", false)
    result[name] = plan

proc parseCallback(tenant: Tenant; spec: JsonNode; allowHttps: bool;
                   policy: NetPolicy): CallbackPlan =
  let urlNode = spec.field("callbackUrl")
  if urlNode == nil or urlNode.kind == JNull:
    if spec.field("callbackCredentialsKey") != nil:
      fail("callbackCredentialsKey requires callbackUrl")
    return
  result.url = stringValue(urlNode, "callbackUrl").strip()
  if result.url.len == 0:
    return
  try:
    checkUrlShape(policy, result.url, "callbackUrl")
  except NetPolicyError as e:
    fail(e.msg)
  if parseUri(result.url).scheme.toLowerAscii() == "https" and not allowHttps:
    fail("callbackUrl: https callbacks need a TLS-enabled build")
  if spec.field("callbackCredentialsKey") != nil:
    result.token = resolveKey(tenant, spec.field("callbackCredentialsKey"),
                              "callbackCredentialsKey")

proc buildPlan*(tenant: Tenant; spec: JsonNode; jobId, dataDir, sourceHint: string;
                allowHttpsCallbacks = false;
                allowPrivateNetworks = false;
                keepOriginals = true; keyPrefix = ""): tuple[plan: JobPlan, callback: CallbackPlan] =
  ## Validates `spec` and resolves every key reference for `tenant`.
  ## Raises `SpecError` with a message safe to return to the client.
  if spec == nil or spec.kind != JObject:
    fail("request must be a JSON object")
  var plan = JobPlan(jobId: jobId, keyPrefix: (if keyPrefix.len > 0: keyPrefix else: jobId),
                     tenantId: tenant.id, dataDir: dataDir,
                     sourceHint: sourceHint, allowPrivateNetworks: allowPrivateNetworks,
                     allowedHosts: tenant.allowedHosts)
  let policy = NetPolicy(allowPrivate: allowPrivateNetworks, allowedHosts: tenant.allowedHosts)
  plan.backends = parseBackends(tenant, spec.field("backends"))
  var backendNames: seq[string]
  for b in plan.backends:
    backendNames.add b.name

  let transformers = parseTransformers(tenant, spec.field("transformers"))
  let resolutions = parseResolutions(spec.field("resolutions"))

  var keep = spec.field("keepOriginal")
  if keep == nil:
    keep = spec.field("keepOrginal") # accepted spelling from early configs
  plan.keepOriginal = keepOriginals
  if keep != nil and keep.kind in {JBool, JString}:
    plan.keepOriginal = boolValue(keep, "keepOriginal", true)
  elif keep != nil and keep.kind != JNull:
    if keep.kind != JObject:
      fail("keepOriginal must be true, false or an object")
    plan.keepOriginal = boolValue(keep.field("keep"), "keepOriginal.keep", true)
    if plan.keepOriginal:
      var dest = keep.field("destinationBackends")
      if dest == nil:
        dest = keep.field("destinationBackend")
      plan.originalBackends = stringList(dest, "keepOriginal.destinationBackend")
      noDuplicates(plan.originalBackends, "keepOriginal.destinationBackend")
      for name in plan.originalBackends:
        if name notin backendNames:
          fail("keepOriginal.destinationBackend: '" & name & "' is not in backends")

  let jobs = spec.field("conversionJobs")
  if jobs == nil or jobs.kind != JArray or jobs.len == 0:
    fail("conversionJobs must be a non-empty array")
  if jobs.len > MaxConversionJobs:
    fail("at most " & $MaxConversionJobs & " conversion jobs are allowed")

  var seen: seq[string]
  var writes = plan.originalBackends.len
  for i, job in jobs.elems:
    let path = "conversionJobs[" & $i & "]"
    if job.kind != JObject:
      fail(path & " must be an object")
    let typeName = stringValue(job.field("type"), path & ".type")
    var output = OutputPlan()
    try:
      output.codec = parseCodec(typeName)
    except ValueError:
      fail(path & ".type: unknown output type '" & typeName & "'; use one of: " & outputNames())
    if not canEncode(output.codec):
      fail(path & ".type: " & typeName & " output is not supported; use one of: " & outputNames())

    output.name =
      if job.field("name") != nil: stringValue(job.field("name"), path & ".name")
      else: codecName(output.codec)
    if not isValidName(output.name):
      fail(path & ".name must match [a-z0-9][a-z0-9_-]{0,63}")
    if output.name in seen:
      fail(path & ": output name '" & output.name &
        "' is used twice; give one of the jobs a distinct \"name\"")
    seen.add output.name

    let resNames = stringList(job.field("resolutions"), path & ".resolutions")
    if resNames.len == 0:
      fail(path & ".resolutions must list at least one resolution")
    noDuplicates(resNames, path & ".resolutions")
    for name in resNames:
      if name notin resolutions:
        fail(path & ".resolutions: '" & name & "' is not defined in resolutions")
      output.resolutions.add resolutions[name]

    for name in stringList(job.field("transformers"), path & ".transformers"):
      if name notin transformers:
        fail(path & ".transformers: '" & name & "' is not defined in transformers")
      output.transforms.add transformers[name]

    output.destinations = stringList(job.field("destinationBackends"),
                                     path & ".destinationBackends")
    if output.destinations.len == 0:
      fail(path & ".destinationBackends must list at least one backend")
    noDuplicates(output.destinations, path & ".destinationBackends")
    for name in output.destinations:
      if name notin backendNames:
        fail(path & ".destinationBackends: '" & name & "' is not in backends")

    let settings = job.field("settings")
    if settings != nil and settings.kind notin {JObject, JNull}:
      fail(path & ".settings must be an object")
    output.settings = if settings == nil or settings.kind == JNull: "{}" else: $settings

    writes += output.resolutions.len * output.destinations.len
    plan.outputs.add output

  if writes > MaxDestinationWrites:
    fail("request would write " & $writes & " objects; the limit is " &
      $MaxDestinationWrites)

  (plan, parseCallback(tenant, spec, allowHttpsCallbacks, policy))
