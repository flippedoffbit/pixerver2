# Project-wide Nim settings (read for src/, tests/ and examples/ builds).
#
# HTTPS: Nim's std/net talks to OpenSSL. --dynlibOverride makes it link the
# vendored static OpenSSL (built by `make openssl`) instead of dlopen()ing a
# system libssl at runtime. Override the library directory with
# PIXERVER_OPENSSL_LIB if needed.
import std/os

switch("define", "ssl")
switch("define", "useOpenssl3")
switch("dynlibOverride", "ssl")
switch("dynlibOverride", "crypto")

let openSslLib = getEnv("PIXERVER_OPENSSL_LIB",
                        thisDir() / "build" / "vendor" / "openssl-prefix" / "lib")
switch("passL", openSslLib / "libssl.a")
switch("passL", openSslLib / "libcrypto.a")
when defined(posix):
  switch("passL", "-pthread")
