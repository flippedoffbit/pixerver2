## SHA-256 and HMAC-SHA256 from the statically linked OpenSSL libcrypto,
## for request signing (S3 SigV4, Azure Shared Key).

import std/openssl

proc EVP_Digest(data: pointer; count: csize_t; md: ptr uint8; size: ptr cuint;
                typ: EVP_MD; impl: pointer): cint {.importc, cdecl.}

type Digest32* = array[32, uint8]

proc sha256*(data: openArray[uint8]): Digest32 =
  var size: cuint
  let p = if data.len == 0: nil else: unsafeAddr data[0]
  if EVP_Digest(p, data.len.csize_t, addr result[0], addr size, EVP_sha256(), nil) != 1:
    raise newException(ValueError, "SHA-256 failed")

proc sha256*(data: string): Digest32 =
  sha256(data.toOpenArrayByte(0, data.high))

proc hmacSha256*(key: openArray[uint8]; data: string): Digest32 =
  var size: cuint
  let keyPtr = if key.len == 0: nil else: unsafeAddr key[0]
  let dataPtr = if data.len == 0: cstring(nil) else: cast[cstring](unsafeAddr data[0])
  if HMAC(EVP_sha256(), keyPtr, key.len.cint, dataPtr, data.len.csize_t,
          cast[cstring](addr result[0]), addr size) == nil:
    raise newException(ValueError, "HMAC-SHA256 failed")

proc hmacSha256*(key, data: string): Digest32 =
  hmacSha256(key.toOpenArrayByte(0, key.high), data)

proc toHex*(digest: openArray[uint8]): string =
  const Hex = "0123456789abcdef"
  result = newStringOfCap(digest.len * 2)
  for b in digest:
    result.add Hex[b.int shr 4]
    result.add Hex[b.int and 15]

proc toBytesString*(digest: openArray[uint8]): string =
  result = newString(digest.len)
  for i, b in digest:
    result[i] = char(b)
