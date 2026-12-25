## Outbound network policy for tenant-influenced destinations (callback
## URLs, HTTP/S3/Azure endpoints).
##
## - Destinations must be http(s) URLs.
## - When a tenant has an `allowedHosts` list, the host must match it
##   (`example.com`, `*.example.com`, or `*`).
## - Unless private networks are explicitly allowed, every address the host
##   resolves to must be public: loopback, RFC 1918, link-local (including
##   cloud metadata at 169.254.169.254), CGNAT, multicast, ULA and similar
##   ranges are refused. Redirects are never followed by the clients that use
##   this, so a public host cannot bounce a request inward.
##
## `resolveDestination` returns the addresses it checked so the caller can
## connect to exactly those (libcurl's CURLOPT_RESOLVE), which closes the
## DNS-rebinding gap between checking and connecting.

import std/[nativesockets, net, strutils, uri]

type
  NetPolicyError* = object of CatchableError
  ResolveError* = object of NetPolicyError
    ## The name did not resolve. Unlike a refusal, this can pass.

  NetPolicy* = object
    allowPrivate*: bool
    allowedHosts*: seq[string]

proc isPublicV4(b: openArray[uint8]): bool =
  not (b[0] == 0 or b[0] == 10 or b[0] == 127 or
       (b[0] == 100 and (b[1] and 0xC0) == 64) or # 100.64.0.0/10 CGNAT
       (b[0] == 169 and b[1] == 254) or           # link-local, metadata
       (b[0] == 172 and (b[1] and 0xF0) == 16) or # 172.16.0.0/12
       (b[0] == 192 and b[1] == 168) or
       (b[0] == 192 and b[1] == 0 and b[2] == 0) or
       (b[0] == 192 and b[1] == 0 and b[2] == 2) or     # TEST-NET-1
       (b[0] == 198 and (b[1] and 0xFE) == 18) or       # benchmarking
       (b[0] == 198 and b[1] == 51 and b[2] == 100) or  # TEST-NET-2
       (b[0] == 203 and b[1] == 0 and b[2] == 113) or   # TEST-NET-3
       b[0] >= 224)                                     # multicast, reserved

proc isPublicAddress*(ip: IpAddress): bool =
  case ip.family
  of IpAddressFamily.IPv4:
    isPublicV4(ip.address_v4)
  of IpAddressFamily.IPv6:
    let b = ip.address_v6
    var leadingZero = true
    for i in 0 .. 9:
      if b[i] != 0: leadingZero = false
    if leadingZero and b[10] == 0xFF and b[11] == 0xFF: # ::ffff:a.b.c.d
      return isPublicV4(b.toOpenArray(12, 15))
    if leadingZero and b[10] == 0 and b[11] == 0:        # ::, ::1, ::a.b.c.d
      return false
    if b[0] == 0x00 and b[1] == 0x64 and b[2] == 0xFF and b[3] == 0x9B:
      for i in 4 .. 11:
        if b[i] != 0: return false # 64:ff9b:1::/48, translation inside one network
      return isPublicV4(b.toOpenArray(12, 15)) # 64:ff9b::/96
    if b[0] == 0x20 and b[1] == 0x02:                           # 2002::/16, 6to4
      return isPublicV4(b.toOpenArray(2, 5))
    if b[0] == 0x20 and b[1] == 0x01 and b[2] == 0 and b[3] == 0: return false # 2001::/32 Teredo
    if (b[0] and 0xFE) == 0xFC: return false                    # fc00::/7 ULA
    if b[0] == 0xFE and (b[1] and 0x80) == 0x80: return false   # fe80::/10 and fec0::/10
    if b[0] == 0xFF: return false                               # multicast
    if b[0] == 0x20 and b[1] == 0x01 and b[2] == 0x0D and b[3] == 0xB8: return false
    true

proc isValidHostPattern*(pattern: string): bool =
  if pattern == "*":
    return true
  let body = if pattern.startsWith("*."): pattern[2 .. ^1] else: pattern
  body.len in 1 .. 253 and body.allCharsInSet({'a'..'z', '0'..'9', '-', '.', ':'}) and
    not body.startsWith(".") and not body.endsWith(".")

proc hostMatches*(pattern, host: string): bool =
  let h = host.toLowerAscii()
  let p = pattern.toLowerAscii()
  if p == "*":
    true
  elif p.startsWith("*."):
    h.endsWith(p[1 .. ^1]) and h.len > p.len - 1
  else:
    h == p

proc urlHost*(url: string): string =
  result = parseUri(url).hostname
  if result.startsWith("[") and result.endsWith("]"):
    result = result[1 .. ^2]

proc checkUrlShape*(policy: NetPolicy; url, what: string;
                    schemes: openArray[string] = ["http", "https"]) =
  ## Static checks (scheme, host, allowlist) that need no DNS.
  for ch in url:
    # A zero byte ends the text for the C library that connects, so the host
    # checked here would not be the host it reaches.
    if ch <= ' ' or ch == '\x7f':
      raise newException(NetPolicyError, what & " must not contain spaces or control characters")
  let parsed = parseUri(url)
  if parsed.scheme.toLowerAscii() notin schemes:
    raise newException(NetPolicyError, what & " must be a " & schemes.join("/") & " URL")
  let host = urlHost(url)
  if host.len == 0:
    raise newException(NetPolicyError, what & " must include a host")
  if parsed.username.len > 0 or parsed.password.len > 0:
    raise newException(NetPolicyError, what & " must not embed credentials")
  if policy.allowedHosts.len > 0:
    var ok = false
    for pattern in policy.allowedHosts:
      if hostMatches(pattern, host):
        ok = true
        break
    if not ok:
      raise newException(NetPolicyError, what & " host '" & host &
        "' is not in this tenant's allowed hosts (allowedHosts, which the operator sets with " &
        "PUT /admin/v1/tenants/:id)")

proc resolveAll(host: string): seq[IpAddress] =
  if isIpAddress(host):
    return @[parseIpAddress(host)]
  let info = getAddrInfo(host, Port(0), AF_UNSPEC, SOCK_STREAM, IPPROTO_TCP)
  try:
    var cur = info
    while cur != nil:
      if cur.ai_addr != nil:
        try:
          result.add parseIpAddress(getAddrString(cur.ai_addr))
        except ValueError:
          discard
      cur = cur.ai_next
  finally:
    freeAddrInfo(info)

proc resolveDestination*(policy: NetPolicy; url, what: string;
                         schemes: openArray[string] = ["http", "https"]): seq[IpAddress] =
  ## Static checks plus resolution: refuses hosts with any non-public address
  ## unless private networks are allowed. Returns the checked addresses
  ## (empty when private networks are allowed and nothing needs pinning).
  checkUrlShape(policy, url, what, schemes)
  if policy.allowPrivate:
    return
  let host = urlHost(url)
  var addrs: seq[IpAddress]
  try:
    addrs = resolveAll(host)
  except OSError as e:
    raise newException(ResolveError, what & " host '" & host & "' does not resolve: " & e.msg)
  if addrs.len == 0:
    raise newException(ResolveError, what & " host '" & host & "' does not resolve")
  for ip in addrs:
    if not isPublicAddress(ip):
      raise newException(NetPolicyError, what & " host '" & host &
        "' resolves to a non-public address (" & $ip & "); the operator can allow private " &
        "networks with PIXERVER_ALLOW_PRIVATE_NETWORKS=true")
  addrs

proc checkDestination*(policy: NetPolicy; url, what: string;
                       schemes: openArray[string] = ["http", "https"]) =
  discard resolveDestination(policy, url, what, schemes)

proc defaultPort*(scheme: string): int =
  case scheme.toLowerAscii()
  of "https": 443
  of "http": 80
  of "ftp": 21
  of "ftps": 990
  of "sftp", "scp": 22
  else: 0

proc resolvePins*(url: string; addrs: openArray[IpAddress]): seq[string] =
  ## CURLOPT_RESOLVE entries ("host:port:addr,addr") pinning `url`'s host.
  if addrs.len == 0:
    return
  let parsed = parseUri(url)
  let host = urlHost(url)
  if isIpAddress(host):
    return
  let port = if parsed.port.len > 0: parsed.port else: $defaultPort(parsed.scheme)
  var list: seq[string]
  for ip in addrs:
    list.add(if ip.family == IpAddressFamily.IPv6: "[" & $ip & "]" else: $ip)
  @[host & ":" & port & ":" & list.join(",")]
