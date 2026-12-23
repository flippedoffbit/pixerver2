# zlib, used by libpng, libssh2 and libcurl.
sources="zlib"
prefix="png-prefix"

build() {
  cmake_install zlib \
    -DZLIB_BUILD_SHARED=OFF \
    -DZLIB_BUILD_STATIC=ON \
    -DZLIB_BUILD_TESTING=OFF
}
