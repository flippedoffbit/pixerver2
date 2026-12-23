# Static OpenSSL for HTTPS. Libraries only; the certificate directory defaults
# to /etc/ssl, where the container image puts its CA bundle. no-dso: nothing
# is ever loaded at run time.
sources="openssl"
prefix="openssl-prefix"

build() {
  mkdir -p "$BUILD/openssl"
  cd "$BUILD/openssl"
  perl "$VENDOR/openssl/Configure" --prefix="$PREFIX" --libdir=lib --openssldir=/etc/ssl \
    no-shared no-dso no-module no-engine no-legacy no-tests no-docs \
    no-comp no-ssl3 no-weak-ssl-ciphers
  make -j"$JOBS" build_libs
  make install_dev
}
