# libavif with the AOM codec and libyuv, all from vendor/.
sources="libavif aom libyuv"

build() {
  cmake_build libavif \
    -DAVIF_BUILD_APPS=OFF \
    -DAVIF_BUILD_TESTS=OFF \
    -DAVIF_BUILD_EXAMPLES=OFF \
    -DAVIF_LIBYUV=LOCAL \
    -DAVIF_CODEC_AOM=LOCAL \
    -DFETCHCONTENT_SOURCE_DIR_LIBAOM="$VENDOR/aom" \
    -DFETCHCONTENT_SOURCE_DIR_LIBYUV="$VENDOR/libyuv" \
    -DFETCHCONTENT_FULLY_DISCONNECTED=ON
}
