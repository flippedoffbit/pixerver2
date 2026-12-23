# libpng.
needs="zlib"
sources="libpng"
prefix="png-prefix"

build() {
  cmake_install libpng \
    -DCMAKE_PREFIX_PATH="$BUILD/png-prefix" \
    -DZLIB_ROOT="$BUILD/png-prefix" \
    -DZLIB_USE_STATIC_LIBS=ON \
    -DPNG_SHARED=OFF \
    -DPNG_STATIC=ON \
    -DPNG_FRAMEWORK=OFF \
    -DPNG_TESTS=OFF \
    -DPNG_TOOLS=OFF
}
