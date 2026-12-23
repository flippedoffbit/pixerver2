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
               "64:ff9b::a00:1", "2001:db8::1"]:
      check not isPublicAddress(parseIpAddress(ip))

  test "ordinary internet addresses are public":
    for ip in ["8.8.8.8", "1.1.1.1", "172.32.0.1", "100.128.0.1", "2606:4700::1111",
               "::ffff:8.8.8.8"]:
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
    expect NetPolicyError:
      checkUrlShape(restricted, "https://evil.test/x", "callbackUrl")
