# syntax=docker/dockerfile:1
#
# Builds pixerver2 as one fully static musl binary and ships it in an empty
# (scratch) image: no shell, no libc, no package manager. Every native
# dependency comes from vendor/ (git submodules), including OpenSSL for
# HTTPS; the only downloads are the Nim compiler tarball (pinned by SHA-256)
# and Alpine packages for the build stage. The runtime image also carries the
# Mozilla CA bundle from Alpine's ca-certificates package.
#
#   docker build -t pixerver2 .
#   docker run -p 8080:8080 -e PIXERVER_ADMIN_TOKEN=... -v pixerver-data:/data pixerver2
#
# HEIC input is left out by default, which keeps the LGPL libraries libheif and
# libde265 out of the image; add --build-arg HEIC=1 to include it. License
# texts are in /licenses. ./build.sh image does all of this for you.
#
# Fetch the submodules first: ./build.sh setup

ARG ALPINE_VERSION=3.21

# ---------------------------------------------------------------- toolchain
FROM alpine:${ALPINE_VERSION} AS toolchain
RUN apk add --no-cache build-base cmake perl nasm linux-headers curl xz binutils \
    ca-certificates
ARG NIM_VERSION=2.2.10
ARG NIM_SHA256=7957b7ed004206bcf10bcc4f3b4744153878e62f2431552a9a8e9d3f40e8d5d5
RUN curl -fsSLo /tmp/nim.tar.xz https://nim-lang.org/download/nim-${NIM_VERSION}.tar.xz \
 && echo "${NIM_SHA256}  /tmp/nim.tar.xz" | sha256sum -c - \
 && mkdir -p /opt && tar -xJf /tmp/nim.tar.xz -C /opt \
 && mv /opt/nim-${NIM_VERSION} /opt/nim \
 && cd /opt/nim && sh build.sh \
 && rm -rf /tmp/nim.tar.xz /opt/nim/c_code
ENV PATH=/opt/nim/bin:$PATH

# ---------------------------------------------------------------- codecs
# Separate stage so editing Nim sources does not rebuild the C/C++ libraries.
FROM toolchain AS codecs
WORKDIR /src
COPY build.sh ./
COPY scripts/deps ./scripts/deps
COPY vendor ./vendor
# Limit parallel compiles on shared or small machines with --build-arg JOBS=4.
ARG JOBS=
ARG HEIC=0
RUN HEIC=$HEIC JOBS=$JOBS ./build.sh deps

# ---------------------------------------------------------------- binary
FROM codecs AS build
ARG HEIC=0
ARG JOBS=
COPY pixerver2.nimble config.nims ./
COPY src ./src
# the installer, which the program carries for "pixerver2 update"
COPY docs/install.sh ./docs/install.sh
COPY extensions ./extensions
# deps: only what extensions add; the rest is up to date.
RUN export HEIC JOBS && ./build.sh deps && ./build.sh static \
 && if readelf -d build/pixerver2 | grep -q NEEDED; then \
      echo "build/pixerver2 is not fully static" >&2; exit 1; fi \
 && ./build/pixerver2 version \
 && (export PIXERVER_PORT=18080 PIXERVER_DATA_DIR=/tmp/smoke; \
     ./build/pixerver2 & pid=$!; \
     sleep 2; ./build/pixerver2 healthcheck; rc=$?; kill $pid; exit $rc) \
 && mkdir -p /out/data && cp build/pixerver2 /out/pixerver2

# ---------------------------------------------------------------- runtime
FROM scratch
LABEL org.opencontainers.image.source="https://github.com/flippedoffbit/pixerver2"
COPY --from=build --chown=65532:65532 /out/data /data
COPY --from=build /out/pixerver2 /pixerver2
COPY --from=build /etc/ssl/certs/ca-certificates.crt /etc/ssl/certs/ca-certificates.crt
COPY LICENSE THIRD_PARTY_NOTICES.txt /licenses/
USER 65532:65532
ENV PIXERVER_HOST=0.0.0.0 \
    PIXERVER_PORT=8080 \
    PIXERVER_DATA_DIR=/data
EXPOSE 8080
VOLUME ["/data"]
HEALTHCHECK --interval=30s --timeout=3s --start-period=5s CMD ["/pixerver2", "healthcheck"]
ENTRYPOINT ["/pixerver2"]
