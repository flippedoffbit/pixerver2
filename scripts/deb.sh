#!/bin/sh
# Packs a built Linux program as a Debian package: build/dist/pixerver2_VERSION_ARCH.deb
#
#   scripts/deb.sh PROGRAM VERSION ARCH        ARCH is amd64 or arm64
#
# The package holds the program, its license texts and the systemd unit that
# the program itself prints. Installing it creates the user "pixerver" and
# /etc/pixerver2.env with a new admin token, and starts the service where
# systemd runs. Removing it leaves the settings and the data.
# Needs dpkg-deb. PROGRAM must run on this machine.
set -eu
[ $# -eq 3 ] || { echo "usage: $0 PROGRAM VERSION ARCH" >&2; exit 2; }
case $3 in amd64|arm64) ;; *) echo "ARCH must be amd64 or arm64" >&2; exit 2 ;; esac
command -v dpkg-deb >/dev/null 2>&1 || { echo "dpkg-deb is needed" >&2; exit 2; }
root=$(cd "$(dirname "$0")/.." && pwd)
dist=$root/build/dist
tree=$dist/deb
rm -rf "$tree"
mkdir -p "$tree/DEBIAN" "$tree/usr/bin" "$tree/lib/systemd/system" "$tree/usr/share/doc/pixerver2"
cp "$1" "$tree/usr/bin/pixerver2"
chmod 755 "$tree/usr/bin/pixerver2"
"$1" systemd --bin /usr/bin/pixerver2 > "$tree/lib/systemd/system/pixerver2.service"
cp "$root/LICENSE" "$tree/usr/share/doc/pixerver2/copyright"
cp "$root/THIRD_PARTY_NOTICES.txt" "$tree/usr/share/doc/pixerver2/"

cat > "$tree/DEBIAN/control" <<EOF
Package: pixerver2
Version: $2
Architecture: $3
Maintainer: pixerver2 contributors <noreply@github.com>
Section: web
Priority: optional
Depends: adduser | passwd
Homepage: https://flippedoffbit.github.io/pixerver2/
Description: image upload pipeline that you host yourself
 Users upload straight to it with a token that your backend signed; it
 converts, writes to your storage and reports. One static program.
EOF

cat > "$tree/DEBIAN/postinst" <<'EOF'
#!/bin/sh
set -e
if [ "$1" = configure ]; then
  id pixerver >/dev/null 2>&1 || useradd --system --user-group --shell /usr/sbin/nologin pixerver
  if [ ! -e /etc/pixerver2.env ]; then
    token=$(od -An -N24 -tx1 /dev/urandom | tr -d ' \n')
    [ "${#token}" -eq 48 ] || { echo "could not make a token from /dev/urandom" >&2; exit 1; }
    ( umask 077
      cat > /etc/pixerver2.env <<ENV
# Settings of pixerver2; each is explained in
# https://flippedoffbit.github.io/pixerver2/configuration.html
# Readable by root only: the admin token opens the service.
PIXERVER_HOST=127.0.0.1
PIXERVER_PORT=8080
PIXERVER_DATA_DIR=/var/lib/pixerver2
PIXERVER_ADMIN_TOKEN=$token
ENV
    )
  fi
  if [ -d /run/systemd/system ]; then
    systemctl daemon-reload || true
    if [ -n "$2" ]; then
      # An upgrade: whether it is enabled and whether it runs stay as they are.
      systemctl try-restart pixerver2 || echo "pixerver2 did not start again: journalctl -u pixerver2 says why"
    else
      systemctl enable pixerver2 >/dev/null 2>&1 || true
      systemctl restart pixerver2 || echo "pixerver2 did not start: journalctl -u pixerver2 says why"
      echo "pixerver2 listens on 127.0.0.1:8080. Next, as root: pixerver2 tenant add NAME"
    fi
  else
    echo "pixerver2 is installed. Without systemd, start it yourself: pixerver2 --config /etc/pixerver2.env"
  fi
fi
EOF

cat > "$tree/DEBIAN/prerm" <<'EOF'
#!/bin/sh
set -e
if [ "$1" = remove ] && [ -d /run/systemd/system ]; then
  systemctl disable --now pixerver2 >/dev/null 2>&1 || true
fi
EOF
chmod 755 "$tree/DEBIAN/postinst" "$tree/DEBIAN/prerm"

out=$dist/pixerver2_$2_$3.deb
dpkg-deb --build --root-owner-group "$tree" "$out" >/dev/null
rm -rf "$tree"
echo "build/dist/pixerver2_$2_$3.deb"
