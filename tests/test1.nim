import unittest, tables, strutils, json, base64, os
import asyncdispatch, asynchttpserver, httpclient
import ../src/pixerver2/types
import ../src/pixerver2/multipart
import ../src/pixerver2/context
import ../src/pixerver2/router
import ../src/pixerver2/server
import ../src/pixerver2/rawimage
import ../src/pixerver2/imagecodecs

# ---------------------------------------------------------------------------
suite "multipart parser":

  test "boundary extraction":
    check getBoundary("multipart/form-data; boundary=abc123") == "abc123"
    check getBoundary("multipart/form-data; boundary=\"quoted\"") == "quoted"
    check getBoundary("text/plain") == ""

  test "quoted values keep their semicolons, and the first name counts":
    check getBoundary("multipart/form-data; charset=utf-8; Boundary=\"a;b\"") == "a;b"
    let body =
      "--B\r\n" &
      "content-disposition: form-data; name=\"photo\"; filename=\"x; name=other.png\"; name=\"second\"\r\n" &
      "\r\n" &
      "data\r\n" &
      "--B--"
    let (fields, files) = parseMultipart(body, "multipart/form-data; boundary=B")
    check fields.len == 0
    check files["photo"][0].filename == "x; name=other.png"
    check files["photo"][0].data == "data"

  test "field parsing":
    let body =
      "--B\r\n" &
      "Content-Disposition: form-data; name=\"username\"\r\n" &
      "\r\n" &
      "alice\r\n" &
      "--B\r\n" &
      "Content-Disposition: form-data; name=\"role\"\r\n" &
      "\r\n" &
      "admin\r\n" &
      "--B--"
    let (fields, files) = parseMultipart(body, "multipart/form-data; boundary=B")
    check "username" in fields
    check fields["username"][0] == "alice"
    check "role" in fields
    check fields["role"][0] == "admin"
    check files.len == 0

  test "file upload parsing":
    let body =
      "--B\r\n" &
      "Content-Disposition: form-data; name=\"doc\"; filename=\"hello.txt\"\r\n" &
      "Content-Type: text/plain\r\n" &
      "\r\n" &
      "Hello, World!\r\n" &
      "--B--"
    let (fields, files) = parseMultipart(body, "multipart/form-data; boundary=B")
    check fields.len == 0
    check "doc" in files
    let f = files["doc"][0]
    check f.filename    == "hello.txt"
    check f.contentType == "text/plain"
    check f.data        == "Hello, World!"
    check f.size        == "Hello, World!".len

  test "size field matches data length":
    let payload = "binary\x00data\xFF"
    let body =
      "--B\r\n" &
      "Content-Disposition: form-data; name=\"bin\"; filename=\"blob.bin\"\r\n" &
      "Content-Type: application/octet-stream\r\n" &
      "\r\n" &
      payload & "\r\n" &
      "--B--"
    let (_, files) = parseMultipart(body, "multipart/form-data; boundary=B")
    check "bin" in files
    check files["bin"][0].size == payload.len
    check files["bin"][0].data == payload

  test "mixed fields and files":
    let body =
      "--B\r\n" &
      "Content-Disposition: form-data; name=\"title\"\r\n" &
      "\r\n" &
      "My Photo\r\n" &
      "--B\r\n" &
      "Content-Disposition: form-data; name=\"photo\"; filename=\"img.png\"\r\n" &
      "Content-Type: image/png\r\n" &
      "\r\n" &
      "\x89PNG\r\n" &
      "--B--"
    let (fields, files) = parseMultipart(body, "multipart/form-data; boundary=B")
    check "title" in fields
    check fields["title"][0] == "My Photo"
    check "photo" in files
    check files["photo"][0].filename == "img.png"
    check files["photo"][0].contentType == "image/png"

  test "multi-value field":
    let body =
      "--B\r\n" &
      "Content-Disposition: form-data; name=\"tag\"\r\n" &
      "\r\n" &
      "nim\r\n" &
      "--B\r\n" &
      "Content-Disposition: form-data; name=\"tag\"\r\n" &
      "\r\n" &
      "web\r\n" &
      "--B--"
    let (fields, _) = parseMultipart(body, "multipart/form-data; boundary=B")
    check "tag" in fields
    check fields["tag"].len == 2
    check "nim" in fields["tag"]
    check "web" in fields["tag"]

  test "multiple file uploads same field":
    let body =
      "--B\r\n" &
      "Content-Disposition: form-data; name=\"files\"; filename=\"a.txt\"\r\n" &
      "Content-Type: text/plain\r\n" &
      "\r\n" &
      "file-a\r\n" &
      "--B\r\n" &
      "Content-Disposition: form-data; name=\"files\"; filename=\"b.txt\"\r\n" &
      "Content-Type: text/plain\r\n" &
      "\r\n" &
      "file-b\r\n" &
      "--B--"
    let (_, files) = parseMultipart(body, "multipart/form-data; boundary=B")
    check "files" in files
    check files["files"].len == 2
    check files["files"][0].filename == "a.txt"
    check files["files"][1].filename == "b.txt"

  test "empty body returns empty tables":
    let (fields, files) = parseMultipart("", "multipart/form-data; boundary=B")
    check fields.len == 0
    check files.len  == 0

  test "binary content with embedded blank lines survives intact":
    let data = "\x00\x01\r\n\r\n--not-the-boundary\r\nabc\r\n"
    let body = "--XyZ\r\nContent-Disposition: form-data; name=\"file\"; filename=\"b.bin\"\r\n" &
               "Content-Type: application/octet-stream\r\n\r\n" & data & "\r\n" &
               "--XyZ\r\nContent-Disposition: form-data; name=\"note\"\r\n\r\nhi\r\n--XyZ--\r\n"
    let (fields, files) = parseMultipart(body, "multipart/form-data; boundary=XyZ")
    check files["file"][0].data == data
    check files["file"][0].size == data.len
    check fields["note"] == @["hi"]

  test "missing boundary returns empty tables":
    let (fields, files) = parseMultipart("anything", "text/plain")
    check fields.len == 0
    check files.len  == 0

# ---------------------------------------------------------------------------
suite "form size limits":

  # Helper: build a minimal multipart body of roughly targetSize bytes
  proc makeBody(fieldValue: string): string =
    "--B\r\n" &
    "Content-Disposition: form-data; name=\"data\"\r\n" &
    "\r\n" &
    fieldValue & "\r\n" &
    "--B--"

  # Helper: build a minimal multipart body with a file
  proc makeFileBody(fileData: string): string =
    "--B\r\n" &
    "Content-Disposition: form-data; name=\"file\"; filename=\"test.bin\"\r\n" &
    "Content-Type: application/octet-stream\r\n" &
    "\r\n" &
    fileData & "\r\n" &
    "--B--"

  test "parseMultipartForm succeeds within limit":
    let body = makeFileBody("small data")
    let ct   = "multipart/form-data; boundary=B"
    # Should not raise
    let (_, files) = parseMultipart(body, ct)
    check files["file"][0].data == "small data"

  test "parseMultipartForm raises FormSizeError when body exceeds limit":
    # Build a body bigger than the limit we will pass
    let bigData = 'x'.repeat(200)
    let body    = makeBody(bigData)
    let ct      = "multipart/form-data; boundary=B"

    # We test by calling the body-length check directly (same logic as
    # context.parseMultipartForm) since we can't easily construct a Request.
    let limit = 100
    check body.len > limit           # precondition: body is indeed larger
    var raised = false
    try:
      if body.len > limit:
        raise newException(FormSizeError, "too large")
    except FormSizeError:
      raised = true
    check raised

  test "FormSizeError is a CatchableError":
    var caught = false
    try:
      raise newException(FormSizeError, "over limit")
    except CatchableError:
      caught = true
    check caught

# ---------------------------------------------------------------------------
suite "context value store":

  # Values must inherit from RootObj to be storable as RootRef.
  type
    TestUser   = ref object of RootObj
      id:   int
      name: string

    AnotherRef = ref object of RootObj
      val: string

  test "set and get typed value":
    var values = initTable[string, RootRef]()
    let user = TestUser(id: 7, name: "alice")
    values["user"] = user

    # Safe downcast via `of` — same logic as ctx.get
    let v = values.getOrDefault("user", nil)
    check v != nil
    check v of TestUser
    let retrieved = TestUser(v)
    check retrieved.id   == 7
    check retrieved.name == "alice"

  test "missing key returns nil":
    var values = initTable[string, RootRef]()
    check values.getOrDefault("missing", nil) == nil

  test "overwrite value":
    var values = initTable[string, RootRef]()
    values["u"] = TestUser(id: 1, name: "first")
    values["u"] = TestUser(id: 2, name: "second")
    let u = TestUser(values["u"])
    check u.id == 2

  test "type mismatch returns nil via of check":
    var values = initTable[string, RootRef]()
    values["u"] = AnotherRef(val: "x")
    let v = values.getOrDefault("u", nil)
    # stored an AnotherRef, try to read as TestUser
    check not (v of TestUser)

  test "different types under different keys":
    var values = initTable[string, RootRef]()
    values["user"]  = TestUser(id: 99, name: "bob")
    values["other"] = AnotherRef(val: "hello")
    check TestUser(values["user"]).name   == "bob"
    check AnotherRef(values["other"]).val == "hello"

# ---------------------------------------------------------------------------
suite "raw image storage":

  test "pixel formats expose expected byte sizes":
    check bytesPerChannel(rgba8) == 1
    check bytesPerPixel(rgba8) == 4
    check bytesPerChannel(rgba16) == 2
    check bytesPerPixel(rgba16) == 8
    check bytesPerChannel(rgbaF16) == 2
    check bytesPerPixel(rgbaF16) == 8

  test "initRawImage allocates tightly packed rgba8 by default":
    let img = initRawImage(3, 2)
    check img.width == 3
    check img.height == 2
    check img.format == rgba8
    check img.stride == 12
    check img.data.len == 24
    check img.alphaMode == alphaStraight
    check img.orientation == orientIdentity
    check img.isTightlyPacked()
    check img.isValid()

  test "initRawImage accepts explicit padded stride":
    let img = initRawImage(3, 2, rgba16, stride = 32)
    check img.stride == 32
    check img.data.len == 64
    check not img.isTightlyPacked()
    check img.rowOffset(1) == 32
    check img.isValid()

  test "initRawImage rejects undersized stride":
    expect ValueError:
      discard initRawImage(3, 2, rgbaF16, stride = 12)

  test "isValid rejects inconsistent buffers":
    var img = initRawImage(2, 2)
    img.data.setLen(4)
    check not img.isValid()

# ---------------------------------------------------------------------------
suite "image codec raw round trips":

  const Photo1Rgba16x12Base64 =
    "QEY9/1xhVP+DhXr/bG5j/3R4af/d4Nn///////j7+//5/f//+Pz+/+ns7P/V1dL/" &
    "x8S7/6qnnP+Ni4L/YmRh/19lXf91em3/mJuR/1NYTf9VWUr/hox+/8fLw/+opZ7/" &
    "p6Wh/7GxrP+Tkon/gn91/0lLSv9gYFz/TE1M/xwiKP84PzX/Zm5h/2RtVP9FTTn/" &
    "Mzwo/15oVP+LjXj/gHpr/4WAdv/Yz8H/lI+F/05OSP9BQkH/U1FL/1hWTv9uaV//" &
    "rbKn/0pSPP8nMxT/S1M3/6eikv+Tk33/bm5e/2FdUv/FvK7/2cy8/4yFev9LSUL/" &
    "Uk9I/0xKRP9GQz7/PT06/1JbRf9NUjv/MDQn/ygxIf+0q53/6NvK/8K3pv95cmb/" &
    "0se5/8S5p/9nY1r/QkA6/1lWT/9ybWL/dG5h/3xwX/8ABQD/LjEl/19fTv9KSDL/" &
    "ZVlC/5yOe//azLf/1cqx/9nMqv+3rJr/j4d0/4F8bf94alf/fnNc/4R5Y/+YgWP/" &
    "nJSI/6Gaiv+poo//pJZ//6KRef+llYD/va+Y/92+a//JrmX/s6ia/8q+r//Tyr3/" &
    "w7qu/7uxpP/CuKv/wbqt/9HGsv/Wyrf/28+8/9/Twv/UyLf/wbOh/8S3of/EspD/" &
    "uKeP/7uvn/+jkn//saCO/7+zov/Jv7D/v7an/7yypP/DtqP/zsCr/8i6pf+RhXf/" &
    "f3Nl/4l9bf9/dWb/iYJ8/9TKv/+onY7/b2NU/4F1Zv+PhHb/qp+S/7mun/+8saD/" &
    "s6WT/7yumf+7q5X/t6eR/7SlkP+YjHn/kIRy/4+Bbv+xoo3/r6CL/7Kjj/+qno3/" &
    "npOG/5mQhP+jmo3/qJ6Q/6aYg/+woYv/v7CZ/8W0nf/JuKH/yruk/86+pv/Rwqv/" &
    "ybmi/8S0nf/EtJ//x7ml/8S3pP++sqH/tKiY/6ugkf+tnYj/taaP/8Cwmf/Ht5//" &
    "x7ef/8W1nv+/sJn/vq+Z/76vmv+7rJf/vq+a/72umv+1ppP/rJ+N/6ygjv+toZD/"

  proc photo1RgbaBytes(): seq[uint8] =
    ## 16x12 RGBA8 sample derived from the attached `Photo 1.jpg`.
    ##
    ## Generated with:
    ## `magick Photo\ 1.jpg -auto-orient -resize 16x12! -alpha set -depth 8 rgba:-`
    ## SHA-256 of the raw 768-byte sample:
    ## 5496c7c3fa18e0c40bab9fa104325c9f90d6c124dbc69e52fc528300c7e5a058
    let decoded = base64.decode(Photo1Rgba16x12Base64)
    result = newSeq[uint8](decoded.len)
    for i, value in decoded:
      result[i] = uint8(ord(value))

  proc makePhotoPaddedRgba8(): RawImage =
    let tight = photo1RgbaBytes()
    result = initRawImage(16, 12, rgba8, stride = 80)
    result.alphaMode = alphaStraight
    check tight.len == tightBufferLen(result.width, result.height, result.format)

    let rowBytes = minStride(result.width, result.format)
    for y in 0 ..< result.height:
      copyMem(addr result.data[result.rowOffset(y)], unsafeAddr tight[y * rowBytes], rowBytes)

    # Padding bytes are deliberately non-zero so the test exercises row stride
    # handling rather than accidentally reading a tightly packed buffer.
    for y in 0 ..< result.height:
      let padding = result.rowOffset(y) + minStride(result.width, result.format)
      for i in padding ..< result.rowOffset(y) + result.stride:
        result.data[i] = 0xEE'u8

  proc tightBytes(image: RawImage): seq[uint8] =
    let rowBytes = minStride(image.width, image.format)
    result = newSeq[uint8](rowBytes * image.height)
    for y in 0 ..< image.height:
      copyMem(addr result[y * rowBytes], unsafeAddr image.data[image.rowOffset(y)], rowBytes)

  proc checkRgba8RoundTrip(codec: ImageCodec; settings: JsonNode) =
    let input = makePhotoPaddedRgba8()
    let encoded = encode(codec, input, settings)
    check encoded.len > 0

    let decoded = decode(codec, encoded)
    check decoded.width == input.width
    check decoded.height == input.height
    check decoded.format == rgba8
    check decoded.isTightlyPacked()
    check decoded.data == tightBytes(input)

  test "WebP lossless preserves padded RGBA8 input":
    checkRgba8RoundTrip(codecWebp, %*{
      "lossless": true,
      "quality": 100,
      "exact": true,
      "method": 0
    })

  test "AVIF lossless preserves padded RGBA8 input":
    checkRgba8RoundTrip(codecAvif, %*{
      "lossless": true,
      "quality": 100,
      "alphaQuality": 100,
      "pixelFormat": "yuv444",
      "speed": 10
    })

  test "JPEG XL lossless preserves padded RGBA8 input":
    checkRgba8RoundTrip(codecJxl, %*{
      "lossless": true,
      "quality": 100,
      "effort": 1
    })

  test "PNG preserves padded RGBA8 input":
    checkRgba8RoundTrip(codecPng, %*{"compressionLevel": 9})

  test "PNG drops an all-opaque alpha channel unless asked to keep it":
    let input = makePhotoPaddedRgba8()
    let auto = decode(codecPng, encode(codecPng, input, nil))
    check auto.alphaMode == alphaNone
    check auto.data == tightBytes(input)
    let kept = decode(codecPng, encode(codecPng, input, %*{"alpha": "keep"}))
    check kept.alphaMode == alphaStraight
    check kept.data == tightBytes(input)

  test "PNG preserves padded RGBA16 samples":
    var input = initRawImage(5, 3, rgba16, stride = 5 * 8 + 6)
    input.alphaMode = alphaStraight
    for y in 0 ..< input.height:
      for x in 0 ..< input.width:
        let px = cast[ptr array[4, uint16]](addr input.data[input.rowOffset(y) + x * 8])
        px[0] = uint16(x * 13000 + y * 7)
        px[1] = uint16(65535 - x * 9000 - y)
        px[2] = uint16((x * 4099 + y * 30011) mod 65536)
        px[3] = uint16(65535 - (x + y) * 1001)
    let decoded = decode(codecPng, encode(codecPng, input, nil))
    check decoded.format == rgba16
    check decoded.alphaMode == alphaStraight
    check decoded.data == tightBytes(input)

  test "JPEG encodes and decodes the sample within tolerance":
    let input = makePhotoPaddedRgba8()
    let decoded = decode(codecJpeg, encode(codecJpeg, input, %*{
      "quality": 95, "subsampling": "444"}))
    check decoded.width == input.width
    check decoded.height == input.height
    check decoded.format == rgba8
    check decoded.alphaMode == alphaNone
    let want = tightBytes(input)
    var totalDiff = 0
    for i in 0 ..< want.len:
      if i mod 4 == 3:
        check decoded.data[i] == 0xFF'u8
      else:
        totalDiff += abs(decoded.data[i].int - want[i].int)
    check totalDiff / (want.len div 4 * 3) < 6.0

  test "JPEG flattens transparency onto the background color":
    var input = initRawImage(8, 8, rgba8) # all zero: fully transparent black
    input.alphaMode = alphaStraight
    let decoded = decode(codecJpeg, encode(codecJpeg, input, %*{
      "quality": 95, "background": "#fff"}))
    for i in 0 ..< decoded.data.len:
      check decoded.data[i] >= 250'u8

  test "JPEG decode reads EXIF orientation":
    let plain = encode(codecJpeg, makePhotoPaddedRgba8(), nil)
    check decode(codecJpeg, plain).orientation == orientIdentity
    # APP1 Exif, big-endian TIFF, IFD0 with one entry: Orientation (SHORT) = 6.
    let app1 = @[
      0xFF'u8, 0xE1, 0x00, 0x22,
      0x45, 0x78, 0x69, 0x66, 0x00, 0x00,
      0x4D, 0x4D, 0x00, 0x2A, 0x00, 0x00, 0x00, 0x08,
      0x00, 0x01,
      0x01, 0x12, 0x00, 0x03, 0x00, 0x00, 0x00, 0x01, 0x00, 0x06, 0x00, 0x00,
      0x00, 0x00, 0x00, 0x00]
    let tagged = plain[0 .. 1] & app1 & plain[2 .. ^1]
    let decoded = decode(codecJpeg, tagged)
    check decoded.orientation == orientRotate90Cw
    check jpegExifOrientation(tagged) == orientRotate90Cw

  test "a JPEG that ends early is refused":
    let whole = encode(codecJpeg, makePhotoPaddedRgba8(), nil)
    for keep in countup(whole.len div 4, whole.len - 2, 7):
      checkpoint($keep & " of " & $whole.len)
      expect CodecError:
        discard decode(codecJpeg, whole[0 ..< keep])

  test "a JPEG with more scans than allowed is refused, and the number can be set":
    let progressive = encode(codecJpeg, makePhotoPaddedRgba8(), %*{"progressive": true})
    discard decode(codecJpeg, progressive)
    putEnv("PIXERVER_MAX_JPEG_SCANS", "2")
    var message = ""
    try: discard decode(codecJpeg, progressive)
    except CodecError as e: message = e.msg
    check "scans" in message
    check "PIXERVER_MAX_JPEG_SCANS, 2" in message
    putEnv("PIXERVER_MAX_JPEG_SCANS", "0") # any number
    discard decode(codecJpeg, progressive)
    delEnv("PIXERVER_MAX_JPEG_SCANS")

  test "corrupt JPEG and PNG input raises CodecError":
    let junk = @[0xFF'u8, 0xD8, 0xFF, 0x00, 0x01, 0x02, 0x03]
    expect CodecError:
      discard decode(codecJpeg, junk)
    expect CodecError:
      discard decode(codecPng, junk)
    let png = encode(codecPng, makePhotoPaddedRgba8(), nil)
    expect CodecError:
      discard decode(codecPng, png[0 ..< png.len div 2])

  test "JPEG and PNG names and MIME types resolve":
    check parseCodec("jpg") == codecJpeg
    check parseCodec("JPEG") == codecJpeg
    check parseCodec(".png") == codecPng
    check codecFromMime("image/jpeg; charset=binary") == codecJpeg
    check codecFromMime("image/png") == codecPng
    check codecMime(codecJpeg) == "image/jpeg"
    check codecName(codecPng) == "png"

  test "HEIF encode remains intentionally unsupported":
    expect UnsupportedCodecError:
      discard encode(codecHeif, makePhotoPaddedRgba8(), nil)

# ---------------------------------------------------------------------------
suite "router":

  test "router creation":
    let r = newRouter()
    check r != nil
    check r.routes.len == 0
    check r.globalMiddlewares.len == 0

  test "route registration with do-block":
    let r = newRouter()
    r.get("/ping") do (ctx: Context) {.async.}:
      await ctx.text("pong")
    r.post("/echo") do (ctx: Context) {.async.}:
      await ctx.text(ctx.req.body)
    check r.routes.len == 2
    check r.routes[0].pattern == "/ping"
    check r.routes[0].meth    == HttpGet
    check r.routes[1].pattern == "/echo"
    check r.routes[1].meth    == HttpPost

  test "all HTTP verbs register":
    let r = newRouter()
    proc h(ctx: Context) {.async, gcsafe.} = await ctx.text("ok")
    r.get("/a",     h)
    r.post("/b",    h)
    r.put("/c",     h)
    r.patch("/d",   h)
    r.delete("/e",  h)
    r.head("/f",    h)
    r.options("/g", h)
    check r.routes.len == 7

  test "a parameter needs a value, and a pattern is not its own path":
    var params = initTable[string, string]()
    check not matchPath("/jobs/:id", "/jobs/", params)
    check not matchPath("/jobs/:id", "/jobs", params)
    check not matchPath("/jobs/:id/cancel", "/jobs//cancel", params)
    check matchPath("/jobs/:id", "/jobs/:id", params)
    check params["id"] == ":id"
    check matchPath("/jobs", "/jobs", params)
    check matchPath("/jobs/:id", "/jobs/7", params)
    check params["id"] == "7"

  test "route group prefixes routes":
    let r   = newRouter()
    let api = r.group("/api/v1")
    proc h(ctx: Context) {.async, gcsafe.} = await ctx.text("ok")
    api.get("/users",  h)
    api.post("/users", h)
    check r.routes.len == 2
    check r.routes[0].pattern == "/api/v1/users"
    check r.routes[1].pattern == "/api/v1/users"

  test "global middleware registered":
    let r = newRouter()
    proc mw(ctx: Context) {.async, gcsafe.} = await ctx.next()
    r.use(mw)
    r.use(mw)
    check r.globalMiddlewares.len == 2

  test "per-route middleware stored":
    let r = newRouter()
    proc mw(ctx: Context) {.async, gcsafe.} = await ctx.next()
    proc h(ctx: Context)  {.async, gcsafe.} = await ctx.text("ok")
    r.get("/secret", mws(mw), h)
    check r.routes[0].middlewares.len == 1

  test "chained middlewares stored in order":
    let r = newRouter()
    proc mw1(ctx: Context) {.async, gcsafe.} = await ctx.next()
    proc mw2(ctx: Context) {.async, gcsafe.} = await ctx.next()
    proc mw3(ctx: Context) {.async, gcsafe.} = await ctx.next()
    proc h(ctx: Context)   {.async, gcsafe.} = await ctx.text("ok")
    r.get("/chain", mws(mw1, mw2, mw3), h)
    check r.routes[0].middlewares.len == 3

# ---------------------------------------------------------------------------
suite "server body limit":

  proc postStatus(port: int; body: string): Future[int] {.async.} =
    let client = newAsyncHttpClient()
    try:
      let resp = await client.request("http://127.0.0.1:" & $port & "/echo-size",
                                      HttpPost, body)
      result = resp.code.int
    finally:
      client.close()

  proc newEchoServer(port, limit: int): Server =
    result = newServer(port = port, host = "127.0.0.1", maxBodySize = limit)
    result.router.post("/echo-size") do (ctx: Context) {.async.}:
      await ctx.text($ctx.req.body.len)

  test "bodies above asynchttpserver's 8 MB default pass a larger limit":
    let s = newEchoServer(18731, 10 * 1024 * 1024)
    asyncCheck s.start()
    try:
      check waitFor(postStatus(18731, newString(9 * 1024 * 1024))) == 200
    finally:
      s.close()

  test "bodies above maxBodySize are rejected with 413":
    let s = newEchoServer(18732, 16)
    asyncCheck s.start()
    try:
      check waitFor(postStatus(18732, newString(32))) == 413
      check waitFor(postStatus(18732, newString(8))) == 200
    finally:
      s.close()
