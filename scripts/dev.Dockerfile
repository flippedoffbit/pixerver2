# The tools for scripts/dev.sh, without any source. glibc, unlike the release
# image, so that both C libraries are covered.
FROM ubuntu:26.04
RUN apt-get update && apt-get install -y --no-install-recommends \
      g++ make cmake nasm perl python3 git curl ca-certificates xz-utils \
      openssh-server openssh-client openssl gdb \
  && rm -rf /var/lib/apt/lists/*
RUN curl -fsSLo /tmp/nim.tar.xz https://nim-lang.org/download/nim-2.2.10-linux_x64.tar.xz \
  && echo "0a3a38752e97e9d44aa479b3a7b37336dfe0176daf22ee5b5218ad0991ecd211  /tmp/nim.tar.xz" | sha256sum -c - \
  && tar -xJf /tmp/nim.tar.xz -C /opt && mv /opt/nim-2.2.10 /opt/nim && rm /tmp/nim.tar.xz
ENV PATH=/opt/nim/bin:$PATH
# sshd, which the SFTP tests start, wants a real account and this folder.
ARG UID=1000
ARG GID=1000
RUN mkdir -p /run/sshd \
  && (getent passwd "$UID" >/dev/null && userdel -f "$(getent passwd "$UID" | cut -d: -f1)" || true) \
  && (getent group "$GID" >/dev/null || groupadd -g "$GID" dev) \
  && useradd -u "$UID" -g "$GID" -d /work/build/home -s /bin/sh dev \
  && git config --system --add safe.directory '*'
ENV USER=dev LOGNAME=dev
USER dev
