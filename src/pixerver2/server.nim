import asynchttpserver, asyncdispatch
import router
import types
import context

export router, types, context

type
  Server* = ref object
    router*:      Router
    port*:        Port
    host*:        string
    ## Body size gate applied before any handler runs (0 = unlimited).
    ## Requests whose Content-Length exceeds this limit receive 413 before the
    ## body is read. Use parseMultipartForm(maxMemory) for per-route limits.
    maxBodySize*: int
    http:         AsyncHttpServer
    closed:       bool

proc newServer*(port: int = 8080, host: string = "0.0.0.0",
               maxBodySize: int = 0): Server =
  Server(router: newRouter(), port: Port(port), host: host,
         maxBodySize: maxBodySize)

proc use*(s: Server, mw: MiddlewareFn) =
  s.router.use(mw)

proc start*(s: Server) {.async.} =
  # asynchttpserver enforces its own body limit (8 MB by default) while
  # reading the request, so the server-level limit has to be passed through.
  let maxBody = if s.maxBodySize > 0: s.maxBodySize else: high(int)
  s.http = newAsyncHttpServer(maxBody = maxBody)
  let r = s.router
  proc cb(req: Request): Future[void] {.async, gcsafe.} =
    await r.dispatch(req)
  echo "pixerver2 listening on http://", s.host, ":", s.port.int
  try:
    await s.http.serve(s.port, cb, s.host)
  except OSError:
    # close() invalidates the listening socket under the pending accept;
    # that is a normal shutdown, not an error.
    if not s.closed:
      raise

proc close*(s: Server) =
  ## Stops listening. Safe to call before `start`.
  s.closed = true
  if s.http != nil:
    s.http.close()
