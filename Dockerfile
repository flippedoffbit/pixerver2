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
# Check out submodules first: git submodule update --init --recursive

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
COPY Makefile ./
COPY vendor ./vendor
# Limit parallel compiles on shared or small machines with --build-arg JOBS=4.
ARG JOBS=
RUN make codecs BUILD_TYPE=Release ${JOBS:+JOBS=$JOBS}

# ---------------------------------------------------------------- binary
FROM codecs AS build
COPY pixerver2.nimble config.nims ./
COPY src ./src
RUN make static \
 && if readelf -d build/pixerver2 | grep -q NEEDED; then \
      echo "build/pixerver2 is not fully static" >&2; exit 1; fi \
 && ./build/pixerver2 version \
 && (export PIXERVER_PORT=18080 PIXERVER_DATA_DIR=/tmp/smoke; \
     ./build/pixerver2 & pid=$!; \
     sleep 2; ./build/pixerver2 healthcheck; rc=$?; kill $pid; exit $rc) \
 && mkdir -p /out/data && cp build/pixerver2 /out/pixerver2

# ---------------------------------------------------------------- runtime
FROM scratch
COPY --from=build --chown=65532:65532 /out/data /data
COPY --from=build /out/pixerver2 /pixerver2
COPY --from=build /etc/ssl/certs/ca-certificates.crt /etc/ssl/certs/ca-certificates.crt
USER 65532:65532
ENV PIXERVER_HOST=0.0.0.0 \
    PIXERVER_PORT=8080 \
    PIXERVER_DATA_DIR=/data
EXPOSE 8080
VOLUME ["/data"]
HEALTHCHECK --interval=30s --timeout=3s --start-period=5s CMD ["/pixerver2", "healthcheck"]
ENTRYPOINT ["/pixerver2"]
