## Synchronous outbound HTTP for worker threads (storage backends and
## callbacks), on the vendored libcurl.
##
## Every request passes the network policy first and connects only to the
## addresses that were checked. Redirects are never followed and
## environment proxies are ignored. Requests time out and are retried with
## backoff on connection errors, 429 and 5xx.

import std/[httpcore, os, strutils]

import pixerver2/curl
import pixerver2/netpolicy

export httpcore

type
  OutboundError* = object of CatchableError

  OutboundResponse* = object
    code*: int
    body*: string

const MinBytesPerMs = 32
  ## The slowest line on which an upload still gets through: 32 KB a second.

proc snippet(body: string): string =
  result = body.strip()
  if result.len > 300:
    result = result[0 ..< 300] & "..."

proc sendOnce*(pins: seq[string]; meth: HttpMethod; url: string; headers: HttpHeaders;
               body: string; timeoutMs: int): OutboundResponse =
  ## One attempt. Raises `CurlError` for transport failures; any HTTP status
  ## is returned.
  var e: Easy
  try:
    e.init()
    e.setStr(CURLOPT_URL, url)
    e.setStr(CURLOPT_PROTOCOLS_STR, "http,https")
    e.setStr(CURLOPT_REDIR_PROTOCOLS_STR, "http,https")
    # The time allowed grows with the body: a fixed limit would cut every large
    # upload on a slow line, on each try again. A transfer that stops moving is
    # still ended after `timeoutMs`.
    e.setLong(CURLOPT_TIMEOUT_MS, timeoutMs + body.len div MinBytesPerMs)
    e.setLong(CURLOPT_LOW_SPEED_LIMIT, 1024)
    e.setLong(CURLOPT_LOW_SPEED_TIME, max(1, timeoutMs div 1000))
    e.setLong(CURLOPT_CONNECTTIMEOUT_MS, min(timeoutMs, 10_000))
    e.setList(CURLOPT_RESOLVE, pins)
    e.useTrustStore()
    var lines: seq[string]
    if headers != nil:
      for k, v in headers.pairs:
        lines.add k & ": " & v
    lines.add "Expect:" # no 100-continue round trip
    e.setList(CURLOPT_HTTPHEADER, lines)
    e.setStr(CURLOPT_CUSTOMREQUEST, $meth)
    if meth notin {HttpGet, HttpHead, HttpDelete} or body.len > 0:
      e.setBody(body.toOpenArray(0, body.high))
    e.perform()
    OutboundResponse(code: e.responseCode(), body: e.responseBody())
  finally:
    e.close()

proc send*(policy: NetPolicy; meth: HttpMethod; url: string; headers: HttpHeaders;
           body: string; what: string; attempts = 3; timeoutMs = 30_000): OutboundResponse =
  ## Sends the request; returns on 2xx, raises `OutboundError` otherwise
  ## (`NetPolicyError` when the destination is refused).
  let pins = resolvePins(url, resolveDestination(policy, url, what))
  var lastError = ""
  for attempt in 1 .. max(1, attempts):
    if attempt > 1:
      sleep(250 * (attempt - 1) * (attempt - 1))
    try:
      let resp = sendOnce(pins, meth, url, headers, body, timeoutMs)
      if resp.code in 200 .. 299:
        return resp
      lastError = what & " returned HTTP " & $resp.code &
        (if resp.body.len > 0: ": " & snippet(resp.body) else: "")
      if resp.code != 429 and resp.code < 500:
        raise newException(OutboundError, lastError)
    except CurlError as e:
      lastError = what & " request failed: " & e.msg
  raise newException(OutboundError, lastError)
