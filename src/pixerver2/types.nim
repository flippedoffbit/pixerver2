import asynchttpserver, asyncdispatch, tables

type
  # ---------------------------------------------------------------------------
  # Errors

  FormSizeError* = object of CatchableError
    ## Raised when a form/upload body exceeds the caller-supplied size limit.

  # ---------------------------------------------------------------------------
  # File uploads

  UploadedFile* = object
    fieldName*:   string
    filename*:    string
    contentType*: string
    size*:        int    # byte length of data
    data*:        string # raw bytes (in-memory)

  FormData* = object
    fields*: Table[string, seq[string]]
    files*:  Table[string, seq[UploadedFile]]

  # ---------------------------------------------------------------------------
  # Context

  # Forward-declare so HandlerFn/MiddlewareFn can reference it.
  Context* = ref ContextObj

  HandlerFn*    = proc(ctx: Context): Future[void] {.gcsafe.}
  MiddlewareFn* = proc(ctx: Context): Future[void] {.gcsafe.}
  BodyReader*   = proc(ctx: Context): Future[bool] {.gcsafe.}
    ## Reads the request body into `ctx.req.body`. Yields false when that
    ## failed and the client has already been answered.
  Responder*    = proc(status: HttpCode; body: string; headers: HttpHeaders): Future[void] {.gcsafe.}
    ## Sends the answer where it is not plain HTTP on `req.client`.

  ContextObj* = object
    req*:          Request
    params*:       Table[string, string]    # path params  :id
    query*:        Table[string, string]    # ?key=val
    extras*:       Table[string, string]    # simple string k/v for middleware
    values*:       Table[string, RootRef]   # typed k/v — Go context.WithValue style
    formData*:     FormData
    responded*:    bool
    responseHeaders*: HttpHeaders ## added to whatever is sent; nil for none
    bodyReader*:   BodyReader               # set while the body is still unread
    bodyLimit*:    int ## a middleware's own limit for this body, below the server's; 0 for none
    responder*:    Responder                # nil: HTTP on the request's socket
    # internal middleware chain
    chain*:        seq[MiddlewareFn]
    chainIdx*:     int
    finalHandler*: HandlerFn

  # ---------------------------------------------------------------------------
  # Routing

  Route* = object
    meth*:        HttpMethod
    pattern*:     string
    handler*:     HandlerFn
    middlewares*: seq[MiddlewareFn]
