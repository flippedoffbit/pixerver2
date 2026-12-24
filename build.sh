#!/bin/sh
# Builds pixerver2 and everything it links. Run ./build.sh help.
set -eu
LC_ALL=C # [a-z] means exactly that
export LC_ALL
unset CDPATH MAKEFLAGS MFLAGS MAKELEVEL
ROOT=$(cd "$(dirname "$0")" && pwd)
cd "$ROOT"

usage() {
  cat <<'EOF'
usage: ./build.sh [options] [command]

  (no command)       fetch what is missing, build the libraries and the binary
  doctor             check tools and sources, and say how to fix what is missing
  setup [LIB...]     fetch the vendored sources (git submodules)
  deps [LIB...]      build the native libraries that are not up to date
  release            build build/pixerver2, optimized
  static             the same as one fully static file (Linux with musl)
  image [ARG...]     build the container image; ARGs go to docker build
  test [NAME...]     run all tests, or tests/test_NAME.nim
  new NAME           start a new image format in extensions/NAME
  notices            regenerate THIRD_PARTY_NOTICES.txt
  clean              delete build/vendor (the compiled libraries)

options:
  -j N               parallel compile jobs (default: all cores)
  --heic, --no-heic  include HEIC input or not. Default: yes, except for "image"
  --force            rebuild libraries even when they are up to date
  -v, --verbose      show the full output of library builds

environment: CC, CXX, CMAKE, NIM, DOCKER, IMAGE (default pixerver2:latest),
  BUILD_TYPE (default Release), EXTENSIONS_DIR (default extensions)
EOF
}

say() { printf '%s\n' "$*"; }
warn() { printf '%s\n' "$*" >&2; }
die() { warn "build.sh: $*"; exit 1; }

# ------------------------------------------------------------- configuration

HEIC=${HEIC:-}
JOBS=${JOBS:-}
FORCE=
VERBOSE=
while [ $# -gt 0 ]; do
  case $1 in
    -j) [ $# -ge 2 ] || die "-j needs a number"; JOBS=$2; shift ;;
    -j*) JOBS=${1#-j} ;;
    --heic) HEIC=1 ;;
    --no-heic) HEIC=0 ;;
    --force) FORCE=1 ;;
    -v|--verbose) VERBOSE=1 ;;
    -h|--help) usage; exit 0 ;;
    -*) die "unknown option $1 (see ./build.sh help)" ;;
    *) break ;;
  esac
  shift
done
COMMAND=${1:-all}
[ $# -eq 0 ] || shift

ASKED_JOBS=$JOBS
[ -n "$JOBS" ] || JOBS=$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)
case $JOBS in ''|*[!0-9]*|0) die "the number of jobs must be a positive number, not '$JOBS'" ;; esac
case $HEIC in
  ''|1|yes|on|true) WITH_HEIC=1 ;;
  0|no|off|false) WITH_HEIC= ;;
  *) die "HEIC must be 0 or 1, not '$HEIC'" ;;
esac

VENDOR=$ROOT/vendor
BUILD=$ROOT/build/vendor
CC=${CC:-cc}
CXX=${CXX:-c++}
AR=${AR:-ar}
CMAKE=${CMAKE:-cmake}
NIM=${NIM:-nim}
DOCKER=${DOCKER:-docker}
IMAGE=${IMAGE:-pixerver2:latest}
BUILD_TYPE=${BUILD_TYPE:-Release}
EXTENSIONS_DIR=${EXTENSIONS_DIR:-extensions}
case $EXTENSIONS_DIR in /*) ;; *) EXTENSIONS_DIR=$ROOT/$EXTENSIONS_DIR ;; esac
export CC CXX AR
export CMAKE_BUILD_PARALLEL_LEVEL="$JOBS"

have() { command -v "$1" >/dev/null 2>&1; }

# ------------------------------------------------------------------- recipes
#
# A native library is described by a small file: scripts/deps/NAME.sh for the
# built-in ones, extensions/NAME/build.sh for an extension's. It sets
#
#   sources     directories it is built from, in vendor/ or beside the recipe
#   submodules  submodules of the first source that are needed (optional)
#   needs       recipes that have to be built first (optional)
#   prefix      where it installs, under build/vendor (optional)
#   licenses    license files, relative to the sources (required in extensions)
#
# and defines build(), which can use $VENDOR, $BUILD, $PREFIX, $HERE (the
# recipe's directory), $JOBS, $CC, $CXX, $AR, cmake_build and cmake_install.

recipe_file() {
  case $1 in
    ext-*) printf '%s\n' "$EXTENSIONS_DIR/${1#ext-}/build.sh" ;;
    *) printf '%s\n' "$ROOT/scripts/deps/$1.sh" ;;
  esac
}

load_recipe() {
  NAME=$1
  RECIPE=$(recipe_file "$1")
  [ -f "$RECIPE" ] || die "there is no library '$1' (one of: $(echo $(all_recipes)))"
  HERE=$(dirname "$RECIPE")
  sources=
  submodules=
  needs=
  licenses=
  prefix=
  case $1 in ext-*) prefix=$1 ;; esac
  . "$RECIPE"
  PREFIX=$BUILD/${prefix:-$1-prefix}
}

all_recipes() {
  for file in "$ROOT"/scripts/deps/*.sh; do
    name=$(basename "$file" .sh)
    [ "$name" = heif ] && [ -z "$WITH_HEIC" ] && continue
    printf '%s\n' "$name"
  done
  for file in "$EXTENSIONS_DIR"/[a-z]*/build.sh; do
    [ -f "$file" ] && printf 'ext-%s\n' "$(basename "$(dirname "$file")")"
  done
  return 0
}

source_dir() { # a source by name: beside the recipe, or in vendor/
  if [ -d "$HERE/$1" ]; then printf '%s\n' "$HERE/$1"; else printf '%s\n' "$VENDOR/$1"; fi
}

is_empty() { [ -z "$(ls -A "$1" 2>/dev/null)" ]; }

cmake_build() { # SOURCE [cmake options]
  src=$1
  shift
  # CMake refuses a build directory whose path changed (a moved checkout).
  cache=$BUILD/$(basename "$src")/CMakeCache.txt
  if [ -f "$cache" ] && ! grep -qxF "CMAKE_HOME_DIRECTORY:INTERNAL=$(cd "$(source_dir "$src")" && pwd -P)" "$cache" &&
      ! grep -qxF "CMAKE_HOME_DIRECTORY:INTERNAL=$(source_dir "$src")" "$cache"; then
    rm -rf "${BUILD:?}/$(basename "$src")"
  fi
  "$CMAKE" -S "$(source_dir "$src")" -B "$BUILD/$(basename "$src")" \
    -DCMAKE_BUILD_TYPE="$BUILD_TYPE" -DBUILD_SHARED_LIBS=OFF "$@"
  "$CMAKE" --build "$BUILD/$(basename "$src")" --config "$BUILD_TYPE"
}

cmake_install() { # SOURCE [cmake options]: builds, then installs into $PREFIX
  target=$1
  shift
  cmake_build "$target" -DCMAKE_INSTALL_PREFIX="$PREFIX" -DCMAKE_INSTALL_LIBDIR=lib "$@"
  "$CMAKE" --install "$BUILD/$(basename "$target")" --config "$BUILD_TYPE"
}

source_state() { # identifies the exact sources of the loaded recipe
  for src in $sources; do
    dir=$(source_dir "$src")
    if [ -e "$dir/.git" ] && git -C "$dir" rev-parse HEAD 2>/dev/null; then
      git -C "$dir" status --porcelain --ignore-submodules=all --untracked-files=no
      git -C "$dir" diff HEAD --ignore-submodules=all | cksum
    else
      printf 'plain %s\n' "$src"
    fi
  done
  case $NAME in # an extension's own files
    ext-*) (cd "$HERE" && find . -type f ! -name '*.nim' ! -path './samples/*' ! -path '*/.git/*' \
              -exec cksum {} + | LC_ALL=C sort) ;;
  esac
}

fingerprint() { # changes when a library has to be rebuilt
  (
    load_recipe "$1"
    {
      cksum <"$RECIPE"
      source_state
      say "$BUILD_TYPE" "$(uname -sm)${MACOSX_DEPLOYMENT_TARGET:+ $MACOSX_DEPLOYMENT_TARGET}" "${CFLAGS:-}" "${CXXFLAGS:-}" "${LDFLAGS:-}"
      $CC --version 2>/dev/null | head -n 1
      for need in $needs; do fingerprint "$need"; done
    } | cksum | tr ' ' -
  )
}

put_in_order() { # sets ORDER to the given recipes and all they need
  ORDER=" "
  ACTIVE=" "
  for name in "$@"; do add_in_order "$name"; done
}

add_in_order() { # appends a recipe to ORDER, after everything it needs
  case $ORDER in *" $1 "*) return 0 ;; esac
  case $ACTIVE in *" $1 "*) die "these libraries need each other:$ACTIVE$1" ;; esac
  ACTIVE="$ACTIVE$1 "
  list=$(load_recipe "$1" && say "$needs") || exit 1
  for need in $list; do add_in_order "$need"; done
  ORDER="$ORDER$1 "
}

build_dep() {
  stamp=$BUILD/.stamps/$1
  log=$BUILD/.logs/$1.log
  want=$(fingerprint "$1")
  if [ -z "$FORCE" ] && [ "$(cat "$stamp" 2>/dev/null)" = "$want" ]; then
    say "  $1: up to date"
    return 0
  fi
  mkdir -p "$BUILD/.stamps" "$BUILD/.logs"
  (
    load_recipe "$1"
    for src in $sources; do
      dir=$(source_dir "$src")
      ! is_empty "$dir" || die "$dir is empty; run ./build.sh setup"
      # Built before from other sources, flags or compiler: start over, since
      # CMake keeps old settings. Without a stamp the last build was
      # interrupted and can continue.
      if [ -f "$stamp" ]; then rm -rf "${BUILD:?}/$(basename "$src")"; fi
    done
  ) || exit 1
  rm -f "$stamp"
  say "  $1: building"
  started=$(date +%s)
  # A plain list, not "if (...)": inside a condition the shell ignores set -e,
  # and a failed step would go unnoticed.
  set +e
  if [ -n "$VERBOSE" ]; then
    (set -e; load_recipe "$1"; build)
    status=$?
  else
    (set -e; load_recipe "$1"; build) >"$log" 2>&1
    status=$?
  fi
  set -e
  if [ "$status" -ne 0 ]; then
    if [ -z "$VERBOSE" ]; then
      warn "---- the end of $log"
      tail -n 40 "$log" >&2
      warn "----"
    fi
    die "$1 failed to build"
  fi
  printf '%s\n' "$want" >"$stamp"
  say "  $1: done in $(($(date +%s) - started)) s"
}

# ------------------------------------------------------------------ commands

PROBLEMS=0
problem() { # WHAT FIX
  PROBLEMS=$((PROBLEMS + 1))
  say "  missing  $1"
  say "           $2"
}

install_hint() {
  if have brew; then say "brew install $1"
  elif have apk; then say "apk add $2"
  elif have apt-get; then say "sudo apt-get install $3"
  elif have dnf; then say "sudo dnf install $4"
  else say "install $1 with your package manager"
  fi
}

check_tools() {
  case $ROOT in *" "*) problem "a path without spaces (the linker flags cannot hold them)" \
    "move $ROOT somewhere else" ;; esac
  have "${CC%% *}" && have "${CXX%% *}" || problem "a C and C++ compiler" \
    "$(install_hint llvm build-base build-essential 'gcc gcc-c++')"
  have make || problem make "$(install_hint make make make make)"
  have perl || problem "perl (to build OpenSSL)" "$(install_hint perl perl perl perl)"
  if have "$CMAKE"; then
    version=$("$CMAKE" --version | sed -n '1s/[^0-9]*\([0-9.]*\).*/\1/p')
    at_least "$version" 3.22 || problem "CMake 3.22 or newer (this is $version)" \
      "$(install_hint cmake cmake cmake cmake)"
  else
    problem CMake "$(install_hint cmake cmake cmake cmake)"
  fi
  case $(uname -m) in
    x86_64|amd64|i?86) have nasm || have yasm ||
      problem "nasm (assembly for the AVIF and JPEG codecs)" "$(install_hint nasm nasm nasm nasm)" ;;
  esac
}

check_nim() {
  want=$(sed -n 's/^requires "nim >= \(.*\)"/\1/p' pixerver2.nimble)
  if have "$NIM"; then
    version=$("$NIM" --version | sed -n '1s/.*Version \([0-9.]*\).*/\1/p')
    at_least "$version" "$want" || problem "Nim $want or newer (this is $version)" \
      "https://nim-lang.org/install.html"
  else
    problem "Nim $want or newer" "https://nim-lang.org/install.html"
  fi
}

at_least() { # VERSION MINIMUM
  [ "$(printf '%s\n%s\n' "$1" "$2" | sort -t. -k1,1n -k2,2n -k3,3n | head -n 1)" = "$2" ]
}

missing_sources() { # prints the empty source directories of the given recipes
  for name in "$@"; do
    (
      load_recipe "$name"
      for src in $sources; do
        dir=$(source_dir "$src")
        if is_empty "$dir"; then say "$dir"; fi
      done
      for sub in $submodules; do
        dir=$(source_dir "${sources%% *}")/$sub
        if is_empty "$dir"; then say "$dir"; fi
      done
    ) || exit 1
  done
}

cmd_doctor() {
  say "Tools:"
  check_tools
  check_nim
  [ "$PROBLEMS" -gt 0 ] || say "  all found"
  say "Sources:"
  before=$PROBLEMS
  for dir in $(missing_sources $(all_recipes)); do
    PROBLEMS=$((PROBLEMS + 1))
    say "  missing  ${dir#"$ROOT"/}"
  done
  if [ "$PROBLEMS" -gt "$before" ]; then
    say "           fetch them with ./build.sh setup"
  else
    say "  all present"
  fi
  say "Libraries:"
  for name in $(all_recipes); do
    if [ "$(cat "$BUILD/.stamps/$name" 2>/dev/null)" = "$(fingerprint "$name")" ]; then
      say "  $name: up to date"
    else
      say "  $name: not built yet, or out of date"
    fi
  done
  say "Added formats:"
  found=
  for file in "$EXTENSIONS_DIR"/[a-z]*/codec.nim; do
    [ -f "$file" ] || continue
    found=1
    say "  $(basename "$(dirname "$file")")"
  done
  [ -n "$found" ] || say "  none"
  [ "$PROBLEMS" -eq 0 ] || die "$PROBLEMS problem(s) found"
}

cmd_setup() {
  [ $# -gt 0 ] || set -- $(all_recipes)
  put_in_order "$@"
  set -- $ORDER
  missing=$(missing_sources "$@") || exit 1
  if [ -z "$missing" ]; then
    say "All sources are present."
    return 0
  fi
  have git || die "git is needed to fetch the sources"
  [ -e .git ] || die "this is not a git checkout; clone the repository instead of downloading a zip"
  for name in "$@"; do
    (
      load_recipe "$name"
      for src in $sources; do
        dir=$(source_dir "$src")
        if is_empty "$dir"; then fetch_submodule "$ROOT" "${dir#"$ROOT"/}"; fi
      done
      # Only what is needed: "--recursive" would fetch about a dozen unused
      # repositories.
      for sub in $submodules; do
        dir=$(source_dir "${sources%% *}")
        if is_empty "$dir/$sub"; then fetch_submodule "$dir" "$sub"; fi
      done
    ) || exit 1
  done
}

fetch_submodule() { # REPOSITORY PATH
  say "  fetching $2"
  # Without history where the server allows it.
  git -C "$1" submodule --quiet update --init --depth 1 -- "$2" ||
    git -C "$1" submodule --quiet update --init -- "$2" ||
    die "could not fetch $2"
}

cmd_deps() {
  check_tools
  [ "$PROBLEMS" -eq 0 ] || die "install the missing tools first"
  [ $# -gt 0 ] || set -- $(all_recipes)
  say "Libraries:"
  put_in_order "$@"
  for name in $ORDER; do build_dep "$name"; done
}

nim_flags() {
  version=$(sed -n 's/^version *= *"\(.*\)"/\1/p' pixerver2.nimble)
  printf '%s\n' "-d:release --opt:speed --path:src -d:NimblePkgVersion=$version"
  [ -n "$WITH_HEIC" ] || say "-d:pixerverNoHeic"
}

build_binary() { # extra Nim flags
  check_nim
  [ "$PROBLEMS" -eq 0 ] || die "install Nim first"
  [ -f "$BUILD/curl-prefix/lib/libcurl.a" ] || die "the libraries are not built; run ./build.sh deps"
  # Unquoted on purpose: one word per flag.
  "$NIM" c $(nim_flags) -d:pixerverExtensionsDir:"$EXTENSIONS_DIR" --hints:off "$@" \
    -o:build/pixerver2 src/pixerver2.nim
  say "Built build/pixerver2 ($(($(wc -c <build/pixerver2) / 1000000)) MB). Formats:"
  ./build/pixerver2 formats
}

cmd_static() {
  [ "$(uname -s)" = Linux ] || die "static binaries can only be built on Linux; try ./build.sh image"
  # An 8 MiB default thread stack: musl's 128 KiB is too small for the threads
  # that codec libraries start.
  build_binary --passL:-static --passL:-s --passL:-Wl,-z,stack-size=8388608
}

cmd_image() {
  have "$DOCKER" || die "docker is not installed"
  missing=$(missing_sources $(all_recipes)) || exit 1
  [ -z "$missing" ] || die "sources are missing; run ./build.sh setup"
  heic=0
  if [ -n "$HEIC" ] && [ -n "$WITH_HEIC" ]; then heic=1; fi
  "$DOCKER" build --build-arg HEIC="$heic" --build-arg JOBS="$ASKED_JOBS" -t "$IMAGE" "$@" .
}

cmd_test() {
  if [ $# -eq 0 ]; then
    set -- tests/test*.nim
    for file in "$EXTENSIONS_DIR"/[a-z]*/test*.nim; do
      if [ -f "$file" ]; then set -- "$@" "$file"; fi
    done
  else
    for name in "$@"; do
      shift
      [ -f "tests/test_$name.nim" ] || die "there is no tests/test_$name.nim"
      set -- "$@" "tests/test_$name.nim"
    done
  fi
  failed=
  for file in "$@"; do
    say "== ${file#"$ROOT"/}"
    run_test "$file" || failed="$failed $(basename "$file")"
  done
  [ -z "$failed" ] || die "failed:$failed"
  say "All tests passed."
}

format_names() {
  for file in "$EXTENSIONS_DIR"/[a-z]*/codec.nim; do
    if [ -f "$file" ]; then printf '%s ' "$(basename "$(dirname "$file")")"; fi
  done
}

run_test() {
  # "nim c -r" does not recompile while the files it knows are unchanged, and
  # would miss a new format. The list of names makes it notice.
  "$NIM" c -r -d:pixerverFormats:"$(format_names)" --hints:off --path:src $([ -n "$WITH_HEIC" ] || say "-d:pixerverNoHeic") \
    -d:pixerverExtensionsDir:"$EXTENSIONS_DIR" -o:"build/tests/$(basename "$1" .nim)" "$1"
}

cmd_new() {
  [ $# -eq 1 ] || die "usage: ./build.sh new NAME"
  case $1 in
    [a-z]*) ;;
    *) die "the name must start with a lowercase letter" ;;
  esac
  case $1 in *[!a-z0-9]*) die "use only lowercase letters and digits in the name" ;; esac
  dir=$EXTENSIONS_DIR/$1
  [ ! -e "$dir" ] || die "$dir already exists"
  mkdir -p "$dir"
  sed "s/__NAME__/$1/g" "$ROOT/extensions/_template/codec.nim" >"$dir/codec.nim"
  say "Created ${dir#"$ROOT"/}/codec.nim, a small format that already works."
  say "Next:"
  say "  ./build.sh test codecs    checks it against the rules for every format"
  say "  docs/adding-a-format.md   explains each part, and how to use a C library"
}

cmd_notices() {
  license=${NIM_LICENSE:-}
  if [ -z "$license" ]; then
    have "$NIM" || die "Nim is needed for its license text, or set NIM_LICENSE"
    license=$(dirname "$(command -v "$NIM")")/../copying.txt
  fi
  mkdir -p build
  NIM_LICENSE=$license EXTENSIONS_DIR=$EXTENSIONS_DIR sh scripts/third-party-notices.sh >build/notices.tmp
  mv build/notices.tmp THIRD_PARTY_NOTICES.txt
  say "Wrote THIRD_PARTY_NOTICES.txt"
}

case $COMMAND in
  all)
    cmd_setup
    cmd_deps
    build_binary
    ;;
  doctor) cmd_doctor ;;
  setup) cmd_setup "$@" ;;
  deps) cmd_deps "$@" ;;
  release) build_binary ;;
  static) cmd_static ;;
  image) cmd_image "$@" ;;
  test) cmd_test "$@" ;;
  new) cmd_new "$@" ;;
  notices) cmd_notices ;;
  clean) rm -rf "${BUILD:?}"; say "Deleted build/vendor" ;;
  help) usage ;;
  *) die "unknown command '$COMMAND' (see ./build.sh help)" ;;
esac
