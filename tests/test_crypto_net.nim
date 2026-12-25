import std/net
import unittest

import pixerver2/crypto
import pixerver2/netpolicy

suite "crypto":
  test "SHA-256 matches known vectors":
    check toHex(sha256("")) ==
      "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
    check toHex(sha256("abc")) ==
      "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"

  test "HMAC-SHA256 matches RFC 4231 test case 2":
    check toHex(hmacSha256("Jefe", "what do ya want for nothing?")) ==
      "5bdcc146bf60754e6a042426089575c75a003f089d2739839dec58b964ec3843"

suite "network policy":
  test "private and special addresses are not public":
    for ip in ["127.0.0.1", "10.1.2.3", "172.16.0.1", "172.31.255.255", "192.168.1.1",
               "169.254.169.254", "100.64.0.1", "0.0.0.0", "224.0.0.1", "::1", "::",
               "fe80::1", "fd00::1", "ff02::1", "::ffff:127.0.0.1", "::ffff:10.0.0.1",
               "64:ff9b::a00:1", "2001:db8::1", "fec0::1", "2002:a00:1::1", "2002:7f00:1::",
               "2001:0:4136:e378::1", "64:ff9b:1::808:808"]:
      check not isPublicAddress(parseIpAddress(ip))

  test "ordinary internet addresses are public":
    for ip in ["8.8.8.8", "1.1.1.1", "172.32.0.1", "100.128.0.1", "2606:4700::1111",
               "::ffff:8.8.8.8", "2002:808:808::1", "2001:4860:4860::8888"]:
      check isPublicAddress(parseIpAddress(ip))

  test "host patterns":
    check hostMatches("example.com", "EXAMPLE.com")
    check not hostMatches("example.com", "api.example.com")
    check hostMatches("*.example.com", "api.example.com")
    check not hostMatches("*.example.com", "example.com")
    check not hostMatches("*.example.com", "badexample.com")
    check hostMatches("*", "anything.test")
    check isValidHostPattern("*.example.com")
    check not isValidHostPattern("ex ample.com")
    check isValidHostPattern("*")

  test "destinations are checked for scheme, allowlist and private addresses":
    let open = NetPolicy()
    expect NetPolicyError:
      checkDestination(open, "ftp://example.com/x", "callbackUrl")
    expect NetPolicyError:
      checkDestination(open, "http://127.0.0.1:8080/hook", "callbackUrl")
    expect NetPolicyError:
      checkDestination(open, "http://[::1]/hook", "callbackUrl")
    expect NetPolicyError:
      checkDestination(open, "http://169.254.169.254/latest/meta-data", "callbackUrl")
    expect NetPolicyError:
      checkDestination(open, "http://localhost/hook", "callbackUrl")
    expect NetPolicyError:
      checkDestination(open, "http://user:pw@example.com/", "callbackUrl")
    checkDestination(NetPolicy(allowPrivate: true), "http://127.0.0.1/hook", "callbackUrl")

    let restricted = NetPolicy(allowPrivate: true, allowedHosts: @["*.example.com"])
    checkUrlShape(restricted, "https://hooks.example.com/x", "callbackUrl")
    # The connecting library stops reading at a zero byte: "internal" here.
    for url in ["http://internal\0.example.com/x", "http://hooks.example.com/x\0", "http://a b.example.com/",
                "http://hooks.example.com/\r\nHost: other", "http://hooks.example.com/\x7f"]:
      expect NetPolicyError:
        checkUrlShape(restricted, url, "callbackUrl")
    expect NetPolicyError:
      checkUrlShape(restricted, "https://evil.test/x", "callbackUrl")

suite "address pinning":
  test "pins name the host, port and every checked address":
    let v4 = parseIpAddress("93.184.215.14")
    let v6 = parseIpAddress("2606:2800:21f:cb07:6820:80da:af6b:8b2c")
    check resolvePins("https://example.com/x", [v4, v6]) ==
      @["example.com:443:93.184.215.14,[2606:2800:21f:cb07:6820:80da:af6b:8b2c]"]
    check resolvePins("http://example.com:8080/x", [v4]) == @["example.com:8080:93.184.215.14"]
    check resolvePins("ftp://files.example.com/a", [v4]) == @["files.example.com:21:93.184.215.14"]
    check resolvePins("https://93.184.215.14/x", [v4]).len == 0
    check resolvePins("https://example.com/x", []).len == 0

  test "other schemes can be allowed explicitly":
    expect NetPolicyError:
      checkUrlShape(NetPolicy(), "ftp://example.com/x", "dest")
    checkUrlShape(NetPolicy(), "ftp://example.com/x", "dest", ["ftp", "ftps"])
