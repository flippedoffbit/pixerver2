# libjpeg-turbo with the TurboJPEG API.
sources="libjpeg-turbo"
prefix="jpeg-prefix"

build() {
  cmake_install libjpeg-turbo \
    -DENABLE_SHARED=OFF \
    -DENABLE_STATIC=ON \
    -DWITH_TURBOJPEG=ON \
    -DWITH_TOOLS=OFF \
    -DWITH_TESTS=OFF \
    -DWITH_FUZZ=OFF
}
