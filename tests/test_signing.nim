import std/[base64, strutils]
import unittest

import pixerver2/crypto
import pixerver2/backends/[sigv4, azure, common, s3]

suite "S3 endpoints":
  test "the signed host is what the client sends":
    proc host(endpoint: string; pathStyle = true): string =
      objectLocation(S3Config(bucket: "media", endpoint: endpoint, pathStyle: pathStyle), "a/b.png").host
    check host("https://minio.example.com") == "minio.example.com"
    check host("https://minio.example.com:443") == "minio.example.com" # left out by the client too
    check host("http://minio.example.com:80") == "minio.example.com"
    check host("https://minio.example.com:9000") == "minio.example.com:9000"
    check host("http://minio.example.com:443") == "minio.example.com:443"
    check host("https://s3.example.com", pathStyle = false) == "media.s3.example.com"
    check host("http://[fd00::5]:9000") == "[fd00::5]:9000"
    check objectLocation(S3Config(bucket: "media", endpoint: "http://[fd00::5]:9000", pathStyle: true),
                         "a/b.png").url == "http://[fd00::5]:9000/media/a/b.png"

suite "AWS SigV4":
  # Test vectors from the AWS S3 documentation, "Signature Calculations for
  # the Authorization Header: Transferring Payload in a Single Chunk".
  const
    AccessKey = "AKIAIOSFODNN7EXAMPLE"
    SecretKey = "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY"

  proc authOf(headers: seq[(string, string)]): string =
    for (k, v) in headers:
      if k == "authorization": return v

  test "GET object with Range matches the documented signature":
    let headers = signV4(SigV4Request(
      meth: "GET", host: "examplebucket.s3.amazonaws.com", canonicalUri: "/test.txt",
      headers: @[("Range", "bytes=0-9")], payloadHash: EmptyPayloadHash,
      region: "us-east-1", service: "s3", accessKey: AccessKey, secretKey: SecretKey,
      amzDate: "20130524T000000Z"))
    check authOf(headers) == "AWS4-HMAC-SHA256 Credential=AKIAIOSFODNN7EXAMPLE/20130524/" &
      "us-east-1/s3/aws4_request,SignedHeaders=host;range;x-amz-content-sha256;x-amz-date," &
      "Signature=f0e8bdb87c964420e857bd35b5d6ed310bd44f0170aba48dd91039c6036bdb41"

  test "PUT object matches the documented signature":
    let body = "Welcome to Amazon S3."
    check toHex(sha256(body)) ==
      "44ce7dd67c959e0d3524ffac1771dfbba87d2b6b4b4e99e42034a8b803f8b072"
    let headers = signV4(SigV4Request(
      meth: "PUT", host: "examplebucket.s3.amazonaws.com",
      canonicalUri: "/" & uriEncode("test$file.text"),
      headers: @[("Date", "Fri, 24 May 2013 00:00:00 GMT"),
                 ("x-amz-storage-class", "REDUCED_REDUNDANCY")],
      payloadHash: toHex(sha256(body)),
      region: "us-east-1", service: "s3", accessKey: AccessKey, secretKey: SecretKey,
      amzDate: "20130524T000000Z"))
    check authOf(headers) == "AWS4-HMAC-SHA256 Credential=AKIAIOSFODNN7EXAMPLE/20130524/" &
      "us-east-1/s3/aws4_request,SignedHeaders=date;host;x-amz-content-sha256;x-amz-date;" &
      "x-amz-storage-class,Signature=98ad721746da40c64f1a55b78f14c238d841ea1380cd77a1b5971af0ece108bd"

  test "session tokens are signed and sent":
    let headers = signV4(SigV4Request(
      meth: "PUT", host: "h", canonicalUri: "/k", payloadHash: EmptyPayloadHash,
      region: "us-east-1", service: "s3", accessKey: "a", secretKey: "s",
      sessionToken: "tok", amzDate: "20260101T000000Z"))
    var sawToken = false
    for (k, v) in headers:
      if k == "x-amz-security-token":
        sawToken = v == "tok"
    check sawToken
    check "x-amz-security-token" in authOf(headers)

suite "Azure Shared Key":
  test "signature matches an independent implementation":
    # Reference value computed with Python's hmac/hashlib from the documented
    # string-to-sign layout (service version 2015-02-21+).
    let key = base64.decode(base64.encode("azure-test-account-key-0123456789"))
    let auth = sharedKeyAuthorization("acmestore", key, "PUT", 21, "image/webp",
      @[("x-ms-version", "2023-11-03"), ("x-ms-blob-type", "BlockBlob"),
        ("x-ms-date", "Wed, 23 Dec 2026 12:00:00 GMT")],
      "/images/" & uriEncode("a b") & "/c.webp")
    check auth == "SharedKey acmestore:bcuf0JiHdaOuU6VgDw+dibPJctAYwQeu7dk1WUYiS78="

suite "URI encoding":
  test "RFC 3986 unreserved characters are kept":
    check uriEncode("a-b_c.d~e") == "a-b_c.d~e"
    check uriEncode("a b/c+d$") == "a%20b%2Fc%2Bd%24"
    check uriEncode("a b/c", keepSlash = true) == "a%20b/c"
