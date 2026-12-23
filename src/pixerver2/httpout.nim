## Synchronous outbound HTTP for worker threads (storage backends).
##
## Every request passes the network policy first, never follows redirects,
## times out, and is retried with backoff on connection errors, 429 and 5xx.

import std/[httpclient, net, os, strutils]

import pixerver2/netpolicy

type
  OutboundError* = object of CatchableError

  OutboundResponse* = object
    code*: int
    body*: string
    headers*: HttpHeaders

var threadTls {.threadvar.}: SslContext

proc tlsContext(): SslContext =
  if threadTls == nil:
    threadTls = newContext(verifyMode = CVerifyPeerUseEnvVars)
  threadTls

proc snippet(body: string): string =
  result = body.strip()
  if result.len > 300:
    result = result[0 ..< 300] & "..."

proc send*(policy: NetPolicy; meth: HttpMethod; url: string; headers: HttpHeaders;
           body: string; what: string; attempts = 3; timeoutMs = 30_000): OutboundResponse =
  ## Sends the request; returns on 2xx, raises `OutboundError` otherwise.
  checkDestination(policy, url, what)
  var lastError = ""
  for attempt in 1 .. max(1, attempts):
    if attempt > 1:
      sleep(250 * (attempt - 1) * (attempt - 1))
    var client: HttpClient
    try:
      client = newHttpClient(userAgent = "pixerver2", maxRedirects = 0,
                             sslContext = tlsContext(), timeout = timeoutMs)
      let resp = client.request(url, meth, body, headers)
      let code = resp.code.int
      let text = resp.body
      if code in 200 .. 299:
        return OutboundResponse(code: code, body: text, headers: resp.headers)
      lastError = what & " returned HTTP " & $code &
        (if text.len > 0: ": " & snippet(text) else: "")
      if code != 429 and code < 500:
        raise newException(OutboundError, lastError)
    except OutboundError:
      raise
    except CatchableError as e:
      lastError = what & " request failed: " & e.msg
    finally:
      if client != nil:
        client.close()
  raise newException(OutboundError, lastError)
