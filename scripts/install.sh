#!/bin/sh
# Installs pixerver2 from its GitHub release.
#
#   curl -fsSL https://raw.githubusercontent.com/flippedoffbit/pixerver2/main/scripts/install.sh | sh
#
# As root on a Linux machine with systemd it also sets the service up: a user
# "pixerver", /etc/pixerver2.env with a new admin token, the unit that
# "pixerver2 systemd" prints, and it starts it. Otherwise it only installs the
# program, into ~/.local/bin, and "pixerver2 init" sets a folder up.
#
# Nothing that is there already is replaced, except the program itself.
#
#   PIXERVER_VERSION=0.2.0    a version other than the latest
#   PIXERVER_PREFIX=/opt/px   where bin/pixerver2 goes
#   PIXERVER_NO_SERVICE=1     only the program, also as root
#   PIXERVER_INSTALL_FROM=F   a release archive you downloaded yourself
set -eu

repo=https://github.com/flippedoffbit/pixerver2
say() { printf '%s\n' "$*"; }
die() { printf 'install.sh: %s\n' "$*" >&2; exit 1; }

case $(uname -s) in
  Linux) os=linux ;;
  Darwin) os=macos ;;
  *) die "pixerver2 has downloads for Linux and macOS, not for $(uname -s). Build it: $repo/blob/main/docs/building.md" ;;
esac
case $(uname -m) in
  x86_64|amd64) arch=x64 ;;
  aarch64|arm64) arch=arm64 ;;
  *) die "no download for $(uname -m) processors. Build it: $repo/blob/main/docs/building.md" ;;
esac
[ "$os-$arch" != macos-x64 ] || die "the macOS download is for Apple silicon. Build it on this Mac: $repo/blob/main/docs/building.md"
asset=pixerver2-$os-$arch.tar.gz

root=no
[ "$(id -u)" != 0 ] || root=yes
if [ -n "${PIXERVER_PREFIX:-}" ]; then prefix=$PIXERVER_PREFIX
elif [ "$root" = yes ]; then prefix=/usr/local
else prefix=$HOME/.local
fi

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

if [ -n "${PIXERVER_INSTALL_FROM:-}" ]; then
  [ -f "$PIXERVER_INSTALL_FROM" ] || die "PIXERVER_INSTALL_FROM names no file: $PIXERVER_INSTALL_FROM"
  cp "$PIXERVER_INSTALL_FROM" "$work/$asset"
else
  command -v curl >/dev/null 2>&1 || die "curl is needed to download; or download $asset yourself and set PIXERVER_INSTALL_FROM"
  if [ -n "${PIXERVER_VERSION:-}" ]; then from=$repo/releases/download/v${PIXERVER_VERSION#v}
  else from=$repo/releases/latest/download
  fi
  say "Downloading $from/$asset"
  curl -fsSL -o "$work/$asset" "$from/$asset" || die "could not download $from/$asset"
  curl -fsSL -o "$work/SHA256SUMS" "$from/SHA256SUMS" || die "could not download $from/SHA256SUMS"
  want=$(awk -v name="$asset" '$2 == name || $2 == "*" name { print $1 }' "$work/SHA256SUMS")
  [ -n "$want" ] || die "SHA256SUMS of the release does not list $asset"
  if command -v sha256sum >/dev/null 2>&1; then got=$(sha256sum "$work/$asset" | awk '{ print $1 }')
  elif command -v shasum >/dev/null 2>&1; then got=$(shasum -a 256 "$work/$asset" | awk '{ print $1 }')
  else die "neither sha256sum nor shasum is here to check the download"
  fi
  [ "$got" = "$want" ] || die "the download does not match its checksum; nothing was installed"
fi

tar -xzf "$work/$asset" -C "$work" pixerver2/pixerver2 || die "$asset is not a pixerver2 release archive"
"$work/pixerver2/pixerver2" version >/dev/null 2>&1 || die "the downloaded program does not run on this machine"
mkdir -p "$prefix/bin" || die "could not create $prefix/bin; set PIXERVER_PREFIX to a folder you may write to"
# Over a running program: a new file under the old name, never a write into it.
cp "$work/pixerver2/pixerver2" "$prefix/bin/.pixerver2.new" || die "could not write to $prefix/bin"
chmod 755 "$prefix/bin/.pixerver2.new"
mv -f "$prefix/bin/.pixerver2.new" "$prefix/bin/pixerver2"
bin=$prefix/bin/pixerver2
say "Installed $("$bin" version) as $bin"
case ":$PATH:" in
  *":$prefix/bin:"*) ;;
  *) say "$prefix/bin is not on your PATH: add it, or call the program by that full name." ;;
esac

service=yes
[ "$root" = yes ] && [ "$os" = linux ] && [ -z "${PIXERVER_NO_SERVICE:-}" ] || service=no
[ "$service" = no ] || command -v systemctl >/dev/null 2>&1 || service=no
[ "$service" = no ] || [ -d /run/systemd/system ] || service=no
[ "$service" = no ] || "$bin" systemd --help >/dev/null 2>&1 || {
  say "This version cannot print its systemd unit yet; see $repo/blob/main/docs/deploying.md."
  service=no; }

if [ "$service" = no ]; then
  say ""
  say "Next: set a folder up and start it there."
  say "  mkdir pixerver && cd pixerver && pixerver2 init && pixerver2"
  say "Or just try it:  pixerver2 dev"
  exit 0
fi

id pixerver >/dev/null 2>&1 || useradd --system --user-group --shell /usr/sbin/nologin pixerver
env_file=/etc/pixerver2.env
if [ -e "$env_file" ]; then
  say "$env_file is there already and was left as it is."
else
  token=$(od -An -N24 -tx1 /dev/urandom | tr -d ' \n')
  [ "${#token}" -eq 48 ] || die "could not make a token from /dev/urandom"
  ( umask 077
    cat > "$env_file" <<EOF
# Settings of pixerver2; each is explained in docs/configuration.md.
# Readable by root only: the admin token opens the service.
PIXERVER_HOST=127.0.0.1
PIXERVER_PORT=8080
PIXERVER_DATA_DIR=/var/lib/pixerver2
PIXERVER_ADMIN_TOKEN=$token
EOF
  )
  say "Wrote $env_file with a new admin token."
fi
unit=/etc/systemd/system/pixerver2.service
if [ -e "$unit" ]; then
  say "$unit is there already and was left as it is."
else
  "$bin" systemd --bin "$bin" > "$unit.new"
  mv "$unit.new" "$unit"
  say "Wrote $unit."
fi
systemctl daemon-reload
systemctl enable pixerver2 >/dev/null 2>&1 || true
systemctl restart pixerver2 || die "the service did not start: journalctl -u pixerver2 says why"
sleep 1
say ""
"$bin" doctor || true
say ""
say "It listens on 127.0.0.1:8080; put nginx or Caddy in front: $repo/blob/main/docs/deploying.md"
say "Next, as root: onboard a tenant, which prints its tenant token once."
say "  pixerver2 tenant add NAME"
