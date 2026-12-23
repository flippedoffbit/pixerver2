SHELL := /bin/sh

CMAKE ?= cmake
BUILD_TYPE ?= Release
.DEFAULT_GOAL := codecs

ROOT := $(CURDIR)
VENDOR := $(ROOT)/vendor
BUILD := $(ROOT)/build/vendor

.PHONY: codecs webp avif jxl heif jpeg zlib png openssl libssh2 curl sqlite clean-codecs release static image notices

JOBS ?= $(shell getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)
# cmake --build is serial unless told otherwise.
export CMAKE_BUILD_PARALLEL_LEVEL ?= $(JOBS)

# HEIC input uses libheif and libde265 (LGPL, and HEVC is patented in some
# countries). HEIC=0 leaves both out; the container image does so by default.
HEIC ?= 1
WITH_HEIC := $(filter 1 yes on true,$(HEIC))

NIM ?= nim
NIM_LICENSE ?= $(dir $(shell command -v $(NIM)))../copying.txt
DOCKER ?= docker
IMAGE ?= pixerver2:latest
VERSION := $(shell sed -n 's/^version *= *"\(.*\)"/\1/p' pixerver2.nimble)
NIMFLAGS_RELEASE := -d:release --opt:speed --path:src -d:NimblePkgVersion=$(VERSION) \
	$(if $(WITH_HEIC),,-d:pixerverNoHeic)
# Fully static Linux binary (musl). An 8 MiB default thread stack: musl's
# 128 KiB default is too small for codec threads started by the libraries.
NIMFLAGS_STATIC := $(NIMFLAGS_RELEASE) --passL:-static --passL:-s \
	--passL:-Wl,-z,stack-size=8388608

codecs: webp avif jxl $(if $(WITH_HEIC),heif) jpeg png openssl curl sqlite
	@echo "All codec static builds completed."

webp:
	@echo "==> Building libwebp"
	$(CMAKE) -S "$(VENDOR)/libwebp" -B "$(BUILD)/libwebp" \
		-DCMAKE_BUILD_TYPE="$(BUILD_TYPE)" \
		-DBUILD_SHARED_LIBS=OFF \
		-DWEBP_BUILD_ANIM_UTILS=OFF \
		-DWEBP_BUILD_CWEBP=OFF \
		-DWEBP_BUILD_DWEBP=OFF \
		-DWEBP_BUILD_GIF2WEBP=OFF \
		-DWEBP_BUILD_IMG2WEBP=OFF \
		-DWEBP_BUILD_VWEBP=OFF \
		-DWEBP_BUILD_WEBPINFO=OFF \
		-DWEBP_BUILD_WEBPMUX=OFF \
		-DWEBP_BUILD_EXTRAS=OFF
	$(CMAKE) --build "$(BUILD)/libwebp" --config "$(BUILD_TYPE)"

avif:
	@echo "==> Building libavif"
	$(CMAKE) -S "$(VENDOR)/libavif" -B "$(BUILD)/libavif" \
		-DCMAKE_BUILD_TYPE="$(BUILD_TYPE)" \
		-DBUILD_SHARED_LIBS=OFF \
		-DAVIF_BUILD_APPS=OFF \
		-DAVIF_BUILD_TESTS=OFF \
		-DAVIF_BUILD_EXAMPLES=OFF \
		-DAVIF_LIBYUV=LOCAL \
		-DAVIF_CODEC_AOM=LOCAL \
		-DFETCHCONTENT_SOURCE_DIR_LIBAOM="$(VENDOR)/aom" \
		-DFETCHCONTENT_SOURCE_DIR_LIBYUV="$(VENDOR)/libyuv" \
		-DFETCHCONTENT_FULLY_DISCONNECTED=ON
	$(CMAKE) --build "$(BUILD)/libavif" --config "$(BUILD_TYPE)"

jxl:
	@echo "==> Building libjxl"
	$(CMAKE) -S "$(VENDOR)/libjxl" -B "$(BUILD)/libjxl" \
		-DCMAKE_BUILD_TYPE="$(BUILD_TYPE)" \
		-DBUILD_SHARED_LIBS=OFF \
		-DBUILD_TESTING=OFF \
		-DJPEGXL_ENABLE_TOOLS=OFF \
		-DJPEGXL_ENABLE_MANPAGES=OFF \
		-DJPEGXL_ENABLE_BENCHMARK=OFF \
		-DJPEGXL_ENABLE_EXAMPLES=OFF \
		-DJPEGXL_ENABLE_PLUGINS=OFF \
		-DJPEGXL_ENABLE_DOXYGEN=OFF \
		-DJPEGXL_ENABLE_OPENEXR=OFF
	$(CMAKE) --build "$(BUILD)/libjxl" --config "$(BUILD_TYPE)"

heif:
	@echo "==> Building libde265"
	@test -d "$(VENDOR)/libde265" || \
		(echo "vendor/libde265 is missing; add the vendored HEVC decoder first." && exit 1)
	@test -d "$(VENDOR)/libheif" || \
		(echo "vendor/libheif is missing; add the vendored HEIF library first." && exit 1)
	$(CMAKE) -S "$(VENDOR)/libde265" -B "$(BUILD)/libde265" \
		-DCMAKE_BUILD_TYPE="$(BUILD_TYPE)" \
		-DCMAKE_INSTALL_PREFIX="$(BUILD)/heif-prefix" \
		-DCMAKE_INSTALL_LIBDIR=lib \
		-DBUILD_SHARED_LIBS=OFF \
		-DENABLE_SDL=OFF \
		-DENABLE_DECODER=ON \
		-DENABLE_ENCODER=OFF \
		-DENABLE_SHERLOCK265=OFF \
		-DENABLE_INTERNAL_DEVELOPMENT_TOOLS=OFF \
		-DWITH_FUZZERS=OFF
	$(CMAKE) --build "$(BUILD)/libde265" --config "$(BUILD_TYPE)"
	$(CMAKE) --install "$(BUILD)/libde265" --config "$(BUILD_TYPE)"
	@echo "==> Building libheif"
	$(CMAKE) -S "$(VENDOR)/libheif" -B "$(BUILD)/libheif" \
		-DCMAKE_BUILD_TYPE="$(BUILD_TYPE)" \
		-DCMAKE_INSTALL_PREFIX="$(BUILD)/heif-prefix" \
		-DCMAKE_INSTALL_LIBDIR=lib \
		-DCMAKE_PREFIX_PATH="$(BUILD)/heif-prefix" \
		-DBUILD_SHARED_LIBS=OFF \
		-DENABLE_PLUGIN_LOADING=OFF \
		-DWITH_LIBDE265=ON \
		-DWITH_LIBDE265_PLUGIN=OFF \
		-DWITH_X265=OFF \
		-DWITH_X265_PLUGIN=OFF \
		-DWITH_AOM_DECODER=OFF \
		-DWITH_AOM_DECODER_PLUGIN=OFF \
		-DWITH_AOM_ENCODER=OFF \
		-DWITH_AOM_ENCODER_PLUGIN=OFF \
		-DWITH_DAV1D=OFF \
		-DWITH_DAV1D_PLUGIN=OFF \
		-DWITH_RAV1E=OFF \
		-DWITH_RAV1E_PLUGIN=OFF \
		-DWITH_SvtEnc=OFF \
		-DWITH_SvtEnc_PLUGIN=OFF \
		-DWITH_KVAZAAR=OFF \
		-DWITH_UVG266=OFF \
		-DWITH_VVDEC=OFF \
		-DWITH_VVENC=OFF \
		-DWITH_X264=OFF \
		-DWITH_OpenH264_DECODER=OFF \
		-DWITH_JPEG_DECODER=OFF \
		-DWITH_JPEG_ENCODER=OFF \
		-DWITH_OpenJPEG_DECODER=OFF \
		-DWITH_OpenJPEG_ENCODER=OFF \
		-DWITH_FFMPEG_DECODER=OFF \
		-DWITH_OPENJPH_ENCODER=OFF \
		-DWITH_UNCOMPRESSED_CODEC=OFF \
		-DWITH_LIBSHARPYUV=OFF \
		-DWITH_LIBSHARPYUV_INTERNAL=OFF \
		-DWITH_GDK_PIXBUF=OFF \
		-DWITH_EXAMPLES=OFF \
		-DWITH_EXAMPLE_HEIF_THUMB=OFF \
		-DWITH_EXAMPLE_HEIF_VIEW=OFF \
		-DBUILD_TESTING=OFF \
		-DBUILD_DOCUMENTATION=OFF
	$(CMAKE) --build "$(BUILD)/libheif" --config "$(BUILD_TYPE)"
	$(CMAKE) --install "$(BUILD)/libheif" --config "$(BUILD_TYPE)"

jpeg:
	@echo "==> Building libjpeg-turbo"
	$(CMAKE) -S "$(VENDOR)/libjpeg-turbo" -B "$(BUILD)/libjpeg-turbo" \
		-DCMAKE_BUILD_TYPE="$(BUILD_TYPE)" \
		-DCMAKE_INSTALL_PREFIX="$(BUILD)/jpeg-prefix" \
		-DCMAKE_INSTALL_LIBDIR=lib \
		-DENABLE_SHARED=OFF \
		-DENABLE_STATIC=ON \
		-DWITH_TURBOJPEG=ON \
		-DWITH_TOOLS=OFF \
		-DWITH_TESTS=OFF \
		-DWITH_FUZZ=OFF
	$(CMAKE) --build "$(BUILD)/libjpeg-turbo" --config "$(BUILD_TYPE)"
	$(CMAKE) --install "$(BUILD)/libjpeg-turbo" --config "$(BUILD_TYPE)"

zlib:
	@echo "==> Building zlib"
	$(CMAKE) -S "$(VENDOR)/zlib" -B "$(BUILD)/zlib" \
		-DCMAKE_BUILD_TYPE="$(BUILD_TYPE)" \
		-DCMAKE_INSTALL_PREFIX="$(BUILD)/png-prefix" \
		-DCMAKE_INSTALL_LIBDIR=lib \
		-DZLIB_BUILD_SHARED=OFF \
		-DZLIB_BUILD_STATIC=ON \
		-DZLIB_BUILD_TESTING=OFF
	$(CMAKE) --build "$(BUILD)/zlib" --config "$(BUILD_TYPE)"
	$(CMAKE) --install "$(BUILD)/zlib" --config "$(BUILD_TYPE)"

png: zlib
	@echo "==> Building libpng"
	$(CMAKE) -S "$(VENDOR)/libpng" -B "$(BUILD)/libpng" \
		-DCMAKE_BUILD_TYPE="$(BUILD_TYPE)" \
		-DCMAKE_INSTALL_PREFIX="$(BUILD)/png-prefix" \
		-DCMAKE_INSTALL_LIBDIR=lib \
		-DCMAKE_PREFIX_PATH="$(BUILD)/png-prefix" \
		-DZLIB_ROOT="$(BUILD)/png-prefix" \
		-DZLIB_USE_STATIC_LIBS=ON \
		-DPNG_SHARED=OFF \
		-DPNG_STATIC=ON \
		-DPNG_FRAMEWORK=OFF \
		-DPNG_TESTS=OFF \
		-DPNG_TOOLS=OFF
	$(CMAKE) --build "$(BUILD)/libpng" --config "$(BUILD_TYPE)"
	$(CMAKE) --install "$(BUILD)/libpng" --config "$(BUILD_TYPE)"

# Static OpenSSL for HTTPS (callbacks, cloud backends). Libraries only; the
# certificate directory defaults to /etc/ssl, where the container image puts
# its CA bundle. no-dso: nothing is ever dlopen()ed.
openssl:
	@echo "==> Building OpenSSL"
	mkdir -p "$(BUILD)/openssl"
	cd "$(BUILD)/openssl" && perl "$(VENDOR)/openssl/Configure" \
		--prefix="$(BUILD)/openssl-prefix" \
		--libdir=lib \
		--openssldir=/etc/ssl \
		no-shared no-dso no-module no-engine no-legacy no-tests no-docs \
		no-comp no-ssl3 no-weak-ssl-ciphers
	$(MAKE) -C "$(BUILD)/openssl" -j$(JOBS) build_libs
	$(MAKE) -C "$(BUILD)/openssl" install_dev

# libssh2 (SFTP) and libcurl (FTP/FTPS/SFTP and outbound HTTP), both on the
# vendored OpenSSL and zlib. Only the protocols the service uses are built.
libssh2: openssl png
	@echo "==> Building libssh2"
	$(CMAKE) -S "$(VENDOR)/libssh2" -B "$(BUILD)/libssh2" \
		-DCMAKE_BUILD_TYPE="$(BUILD_TYPE)" \
		-DCMAKE_INSTALL_PREFIX="$(BUILD)/curl-prefix" \
		-DCMAKE_INSTALL_LIBDIR=lib \
		-DCMAKE_PREFIX_PATH="$(BUILD)/openssl-prefix;$(BUILD)/png-prefix" \
		-DOPENSSL_ROOT_DIR="$(BUILD)/openssl-prefix" \
		-DOPENSSL_USE_STATIC_LIBS=ON \
		-DZLIB_ROOT="$(BUILD)/png-prefix" \
		-DZLIB_USE_STATIC_LIBS=ON \
		-DCRYPTO_BACKEND=OpenSSL \
		-DENABLE_ZLIB_COMPRESSION=ON \
		-DBUILD_SHARED_LIBS=OFF \
		-DBUILD_STATIC_LIBS=ON \
		-DBUILD_EXAMPLES=OFF \
		-DBUILD_TESTING=OFF
	$(CMAKE) --build "$(BUILD)/libssh2" --config "$(BUILD_TYPE)"
	$(CMAKE) --install "$(BUILD)/libssh2" --config "$(BUILD_TYPE)"

curl: libssh2
	@echo "==> Building libcurl"
	$(CMAKE) -S "$(VENDOR)/curl" -B "$(BUILD)/curl" \
		-DCMAKE_BUILD_TYPE="$(BUILD_TYPE)" \
		-DCMAKE_INSTALL_PREFIX="$(BUILD)/curl-prefix" \
		-DCMAKE_INSTALL_LIBDIR=lib \
		-DCMAKE_PREFIX_PATH="$(BUILD)/curl-prefix;$(BUILD)/openssl-prefix;$(BUILD)/png-prefix" \
		-DOPENSSL_ROOT_DIR="$(BUILD)/openssl-prefix" \
		-DOPENSSL_USE_STATIC_LIBS=ON \
		-DZLIB_ROOT="$(BUILD)/png-prefix" \
		-DZLIB_USE_STATIC_LIBS=ON \
		-DBUILD_SHARED_LIBS=OFF \
		-DBUILD_STATIC_LIBS=ON \
		-DBUILD_CURL_EXE=OFF \
		-DBUILD_TESTING=OFF \
		-DBUILD_EXAMPLES=OFF \
		-DBUILD_LIBCURL_DOCS=OFF \
		-DBUILD_MISC_DOCS=OFF \
		-DENABLE_CURL_MANUAL=OFF \
		-DCURL_USE_OPENSSL=ON \
		-DCURL_USE_LIBSSH2=ON \
		-DCURL_USE_LIBSSH=OFF \
		-DCURL_USE_LIBPSL=OFF \
		-DCURL_USE_GSSAPI=OFF \
		-DCURL_ZLIB=ON \
		-DCURL_BROTLI=OFF \
		-DCURL_ZSTD=OFF \
		-DUSE_NGHTTP2=OFF \
		-DUSE_NGTCP2=OFF \
		-DUSE_LIBIDN2=OFF \
		-DUSE_APPLE_IDN=OFF \
		-DUSE_APPLE_SECTRUST=OFF \
		-DENABLE_ARES=OFF \
		-DENABLE_THREADED_RESOLVER=ON \
		-DCURL_CA_BUNDLE=none \
		-DCURL_CA_PATH=none \
		-DCURL_CA_FALLBACK=OFF \
		-DCURL_DISABLE_LDAP=ON \
		-DCURL_DISABLE_LDAPS=ON \
		-DCURL_DISABLE_DICT=ON \
		-DCURL_DISABLE_FILE=ON \
		-DCURL_DISABLE_GOPHER=ON \
		-DCURL_DISABLE_IMAP=ON \
		-DCURL_DISABLE_MQTT=ON \
		-DCURL_DISABLE_POP3=ON \
		-DCURL_DISABLE_RTSP=ON \
		-DCURL_DISABLE_SMB=ON \
		-DCURL_DISABLE_SMTP=ON \
		-DCURL_DISABLE_TELNET=ON \
		-DCURL_DISABLE_TFTP=ON \
		-DCURL_DISABLE_IPFS=ON \
		-DCURL_DISABLE_WEBSOCKETS=ON \
		-DCURL_DISABLE_NETRC=ON \
		-DCURL_DISABLE_ALTSVC=ON \
		-DCURL_DISABLE_HSTS=ON \
		-DCURL_DISABLE_COOKIES=ON
	$(CMAKE) --build "$(BUILD)/curl" --config "$(BUILD_TYPE)"
	$(CMAKE) --install "$(BUILD)/curl" --config "$(BUILD_TYPE)"

# SQLite (tenant and job state). The amalgamation is generated from the
# canonical sources with SQLite's bundled jimsh, so no Tcl is needed.
SQLITE_CFLAGS := -O2 -DSQLITE_THREADSAFE=1 -DSQLITE_DQS=0 -DSQLITE_OMIT_LOAD_EXTENSION \
	-DSQLITE_OMIT_DEPRECATED -DSQLITE_OMIT_SHARED_CACHE -DSQLITE_DEFAULT_FOREIGN_KEYS=1 \
	-DSQLITE_DEFAULT_WAL_SYNCHRONOUS=1 -DSQLITE_LIKE_DOESNT_MATCH_BLOBS \
	-DSQLITE_USE_ALLOCA -DHAVE_USLEEP=1

sqlite:
	@echo "==> Building SQLite"
	mkdir -p "$(BUILD)/sqlite" "$(BUILD)/sqlite-prefix/include" "$(BUILD)/sqlite-prefix/lib"
	cd "$(BUILD)/sqlite" && "$(VENDOR)/sqlite/configure" --disable-tcl --disable-shared >/dev/null
	$(MAKE) -C "$(BUILD)/sqlite" sqlite3.c
	$(CC) $(SQLITE_CFLAGS) -c "$(BUILD)/sqlite/sqlite3.c" -o "$(BUILD)/sqlite/sqlite3.o"
	$(AR) rcs "$(BUILD)/sqlite-prefix/lib/libsqlite3.a" "$(BUILD)/sqlite/sqlite3.o"
	cp "$(BUILD)/sqlite/sqlite3.h" "$(BUILD)/sqlite-prefix/include/"

release:
	$(NIM) c $(NIMFLAGS_RELEASE) -o:build/pixerver2 src/pixerver2.nim

static:
	$(NIM) c $(NIMFLAGS_STATIC) -o:build/pixerver2 src/pixerver2.nim

image:
	$(DOCKER) build $(if $(filter-out file,$(origin HEIC)),--build-arg HEIC=$(HEIC)) -t "$(IMAGE)" .

# Regenerate after changing anything in vendor/.
notices:
	mkdir -p "$(ROOT)/build"
	NIM_LICENSE="$(NIM_LICENSE)" sh scripts/third-party-notices.sh > "$(ROOT)/build/notices.tmp"
	mv "$(ROOT)/build/notices.tmp" "$(ROOT)/THIRD_PARTY_NOTICES.txt"

clean-codecs:
	rm -rf "$(BUILD)"
