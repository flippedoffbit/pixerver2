# libssh2, the SFTP part of libcurl.
needs="openssl zlib"
sources="libssh2"
prefix="curl-prefix"

build() {
  cmake_install libssh2 \
    -DCMAKE_PREFIX_PATH="$BUILD/openssl-prefix;$BUILD/png-prefix" \
    -DOPENSSL_ROOT_DIR="$BUILD/openssl-prefix" \
    -DOPENSSL_USE_STATIC_LIBS=ON \
    -DZLIB_ROOT="$BUILD/png-prefix" \
    -DZLIB_USE_STATIC_LIBS=ON \
    -DCRYPTO_BACKEND=OpenSSL \
    -DENABLE_ZLIB_COMPRESSION=ON \
    -DBUILD_STATIC_LIBS=ON \
    -DBUILD_EXAMPLES=OFF \
    -DBUILD_TESTING=OFF
}
