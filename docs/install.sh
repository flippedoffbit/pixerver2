#!/bin/sh
# Installs pixerver2 from its GitHub release, or updates it.
#
#   curl --proto '=https' --tlsv1.2 -sSf https://flippedoffbit.github.io/pixerver2/install.sh | sh
#
# It picks the download for this machine, checks it against the release's
# checksums, puts the program in ~/.local/bin (as root: /usr/local/bin) and
# adds that folder to the PATH in your shell's profile. Run again, it updates.
#
# As root on a Linux machine with systemd it also sets the service up: a user
# "pixerver", /etc/pixerver2.env with a new admin token, the unit that
# "pixerver2 systemd" prints, and it starts it.
#
# Nothing that is there already is replaced, except the program itself.
#
#   ... | sh -s -- --uninstall   remove the program, the PATH line and, as root,
#                                the unit; settings and data stay
#
#   PIXERVER_VERSION=0.2.0       a version other than the latest
#   PIXERVER_PREFIX=/opt/px      where bin/pixerver2 goes
#   PIXERVER_NO_MODIFY_PATH=1    leave the shell profiles alone
#   PIXERVER_NO_SERVICE=1        only the program, also as root
#   PIXERVER_INSTALL_FROM=FILE   a release archive you downloaded yourself
set -eu

repo=https://github.com/flippedoffbit/pixerver2
mark='# added by the pixerver2 installer'
unit_mark='# Installed by the pixerver2 installer'
newline='
'
say() { printf '%s\n' "$*"; }
die() { printf 'install.sh: %s\n' "$*" >&2; exit 1; }

# The shell profiles that put a folder on the PATH, one per line.
profiles() {
  say "$HOME/.profile"
  [ ! -e "$HOME/.bash_profile" ] || say "$HOME/.bash_profile"
  [ ! -e "$HOME/.bashrc" ] || say "$HOME/.bashrc"
  case ${SHELL:-} in
    */zsh) say "${ZDOTDIR:-$HOME}/.zshenv" ;;
    *) [ ! -e "${ZDOTDIR:-$HOME}/.zshenv" ] || say "${ZDOTDIR:-$HOME}/.zshenv" ;;
  esac
}

add_to_path() {
  dir=$1
  case ":$PATH:" in *":$dir:"*) return 0 ;; esac
  if [ -n "${PIXERVER_NO_MODIFY_PATH:-}" ]; then
    [ -n "$old" ] || say "$dir is not on your PATH: add it, or call the program by its full name."
    return 0
  fi
  changed=
  there=
  IFS=$newline; set -f # one profile per line, also with a space in its name
  for profile in $(profiles); do
    if grep -qF "$mark" "$profile" 2>/dev/null; then
      there=yes
      continue
    fi
    # On a line of its own, also after a file that does not end with one.
    if [ -s "$profile" ] && [ -n "$(tail -c 1 "$profile")" ]; then
      echo >> "$profile" 2>/dev/null || continue
    fi
    printf 'export PATH="%s:$PATH" %s\n' "$dir" "$mark" 2>/dev/null >> "$profile" || continue
    changed="$changed $profile"
  done
  set +f; unset IFS
  if [ -d "$HOME/.config/fish" ] && [ ! -e "$HOME/.config/fish/conf.d/pixerver2.fish" ]; then
    mkdir -p "$HOME/.config/fish/conf.d"
    printf 'fish_add_path -g "%s" %s\n' "$dir" "$mark" > "$HOME/.config/fish/conf.d/pixerver2.fish"
    changed="$changed $HOME/.config/fish/conf.d/pixerver2.fish"
  fi
  if [ -n "$changed" ]; then
    say "Added $dir to the PATH in:$changed"
    say "It holds in new terminals. For this one:  export PATH=\"$dir:\$PATH\""
  elif [ -n "$there" ]; then
    say "$dir is on the PATH of new terminals. For this one:  export PATH=\"$dir:\$PATH\""
  else
    say "$dir is not on your PATH, and no profile could be changed: add it yourself."
  fi
}

uninstall() {
  IFS=$newline; set -f
  for profile in $(profiles); do
    grep -qF "$mark" "$profile" 2>/dev/null || continue
    # The rest of the file goes to a private copy first. Only a copy that was
    # written whole replaces the profile; grep says 1 when nothing else is left.
    status=0
    grep -vF "$mark" "$profile" > "$work/profile" || status=$?
    if [ "$status" -gt 1 ] || ! cat "$work/profile" > "$profile"; then
      say "Could not rewrite $profile: remove the line that ends in '$mark' yourself."
      continue
    fi
    say "Removed the PATH line from $profile"
  done
  set +f; unset IFS
  rm -f "$HOME/.config/fish/conf.d/pixerver2.fish"
  unit=/etc/systemd/system/pixerver2.service
  if [ "$root" = yes ] && [ -e "$unit" ]; then
    if grep -qF "$unit_mark" "$unit"; then
      systemctl disable --now pixerver2 >/dev/null 2>&1 || true
      rm -f "$unit"
      systemctl daemon-reload >/dev/null 2>&1 || true
      say "Stopped the service and removed its unit."
    else
      say "$unit was not written by this installer and was left, with its service."
    fi
  fi
  if [ -e "$prefix/bin/pixerver2" ]; then
    rm -f "$prefix/bin/pixerver2"
    say "Removed $prefix/bin/pixerver2"
  else
    say "There is no $prefix/bin/pixerver2."
  fi
  say "Settings and data were left: pixerver2.env files, /etc/pixerver2.env, the data folders."
}

main() {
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

  # It is written into shell profiles between double quotes.
  case $prefix in
    *[\"\$\`\\]* | *"$newline"*) die "the folder $prefix has a quote, a dollar sign, a backtick or a backslash in its name; set PIXERVER_PREFIX to another" ;;
  esac

  work=$(umask 077 && mktemp -d)
  trap 'rm -rf "$work"' EXIT

  case ${1:-} in
    "") ;;
    --uninstall) uninstall; exit 0 ;;
    *) die "unknown option $1; the only one is --uninstall" ;;
  esac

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

  tar -xzf "$work/$asset" -C "$work" pixerver2/pixerver2 2>/dev/null || die "$asset is not a pixerver2 release archive"
  new=$("$work/pixerver2/pixerver2" version 2>/dev/null) || die "the downloaded program does not run on this machine"
  bin=$prefix/bin/pixerver2
  old=
  [ ! -x "$bin" ] || old=$("$bin" version 2>/dev/null || true)
  mkdir -p "$prefix/bin" || die "could not create $prefix/bin; set PIXERVER_PREFIX to a folder you may write to"
  # Over a running program: a new file under the old name, never a write into it.
  cp "$work/pixerver2/pixerver2" "$prefix/bin/.pixerver2.new" || die "could not write to $prefix/bin"
  chmod 755 "$prefix/bin/.pixerver2.new"
  mv -f "$prefix/bin/.pixerver2.new" "$bin"
  if [ -z "$old" ]; then say "Installed $new as $bin"
  elif [ "$old" = "$new" ]; then say "$new is installed again as $bin"
  else say "Updated $bin from $old to $new"
  fi
  add_to_path "$prefix/bin"

  service=yes
  [ "$root" = yes ] && [ "$os" = linux ] && [ -z "${PIXERVER_NO_SERVICE:-}" ] || service=no
  [ "$service" = no ] || command -v systemctl >/dev/null 2>&1 || service=no
  [ "$service" = no ] || [ -d /run/systemd/system ] || service=no
  [ "$service" = no ] || "$bin" systemd --help >/dev/null 2>&1 || {
    say "This version cannot print its systemd unit yet; see $repo/blob/main/docs/deploying.md."
    service=no; }

  if [ "$service" = no ]; then
    if [ -n "$old" ]; then
      say "A service that runs the old program keeps it until it is restarted."
    elif "$bin" init --help >/dev/null 2>&1; then
      say ""
      say "Try it:        pixerver2 dev"
      say "Set it up:     mkdir pixerver && cd pixerver && pixerver2 init && pixerver2"
      say "Convert:       pixerver2 convert photo.jpg photo.avif"
      say "Update later:  pixerver2 update"
    else
      say ""
      say "Convert:       pixerver2 convert photo.jpg photo.avif"
      say "As a service:  $repo/blob/main/docs/examples.md#as-a-service"
    fi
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
    # Whether it starts with the machine, and whether it runs now, stays as
    # its administrator left it: only a running service gets the new program.
    systemctl try-restart pixerver2 || die "the service did not start again: journalctl -u pixerver2 says why"
    systemctl is-active --quiet pixerver2 || {
      say "The service is not running and was left so: systemctl start pixerver2"
      exit 0; }
  else
    { say "$unit_mark; its --uninstall removes this file."
      "$bin" systemd --bin "$bin"; } > "$unit.new"
    mv "$unit.new" "$unit"
    say "Wrote $unit."
    systemctl daemon-reload
    systemctl enable pixerver2 >/dev/null 2>&1 || true
    systemctl restart pixerver2 || die "the service did not start: journalctl -u pixerver2 says why"
  fi
  sleep 1
  say ""
  "$bin" doctor || true
  say ""
  say "It listens on 127.0.0.1:8080; put nginx or Caddy in front: $repo/blob/main/docs/deploying.md"
  [ -n "$old" ] || {
    say "Next, as root: onboard a tenant, which prints its tenant token once."
    say "  pixerver2 tenant add NAME"; }
}

# Everything above only defines; a download that was cut off runs nothing.
main "$@"
