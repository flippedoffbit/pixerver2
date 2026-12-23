# Project-wide Nim settings (read for src/, tests/ and examples/ builds).
#
# HTTPS: Nim's std/net and libcurl talk to OpenSSL. --dynlibOverride makes it link the
# vendored static OpenSSL (built by `./build.sh deps`) instead of dlopen()ing a
# system libssl at runtime. Override the library directory with
# PIXERVER_OPENSSL_LIB if needed.
import std/os

switch("define", "ssl")
switch("define", "useOpenssl3")
switch("dynlibOverride", "ssl")
switch("dynlibOverride", "crypto")

# libcurl and libssh2 (FTP/FTPS/SFTP and outbound HTTP) come first: they
# depend on OpenSSL and zlib, and single-pass linkers need that order.
let vendorDir = thisDir() / "build" / "vendor"
let curlLib = getEnv("PIXERVER_CURL_LIB", vendorDir / "curl-prefix" / "lib")
switch("passL", curlLib / "libcurl.a")
switch("passL", curlLib / "libssh2.a")

let openSslLib = getEnv("PIXERVER_OPENSSL_LIB", vendorDir / "openssl-prefix" / "lib")
switch("passL", openSslLib / "libssl.a")
switch("passL", openSslLib / "libcrypto.a")
switch("passL", getEnv("PIXERVER_ZLIB_LIB", vendorDir / "png-prefix" / "lib") / "libz.a")
switch("passL", getEnv("PIXERVER_SQLITE_LIB", vendorDir / "sqlite-prefix" / "lib") / "libsqlite3.a")
when defined(macosx):
  switch("passL", "-framework SystemConfiguration -framework CoreFoundation -framework CoreServices")
when defined(posix):
  switch("passL", "-pthread")
