#!/bin/sh
# Builds and tests on a Linux machine over SSH, from your own checkout:
#
#   scripts/dev.sh setup            once: folder, container image, sources, libraries
#   scripts/dev.sh test             copy your changes there and run every test
#   scripts/dev.sh test queue       any arguments of build.sh work
#   scripts/dev.sh sh 'COMMAND'     run a command in the container
#   scripts/dev.sh vendor           copy vendor/ too, after changing a library there
#   scripts/dev.sh stop             stop what is running
#
# Name the machine once; it needs SSH, git, rsync and Docker:
#
#   git config pixerver.devhost USER@HOST     (or PIXERVER_DEV_HOST)
#   git config pixerver.devdir dev/pixerver2  (or PIXERVER_DEV_DIR), from the home folder
#
# The machine may be shared: everything runs in one container without network
# access, so the tests' ports cannot meet real services, with limited CPU and
# memory (PIXERVER_DEV_CPUS, PIXERVER_DEV_MEMORY).

set -eu
cd "$(dirname "$0")/.."

setting() { # ENVIRONMENT-VALUE GIT-KEY DEFAULT
  if [ -n "$1" ]; then printf %s "$1"; else git config --get "$2" || printf %s "$3"; fi
}
HOST=$(setting "${PIXERVER_DEV_HOST:-}" pixerver.devhost "")
DIR=$(setting "${PIXERVER_DEV_DIR:-}" pixerver.devdir dev/pixerver2)
CPUS=${PIXERVER_DEV_CPUS:-4}
MEMORY=${PIXERVER_DEV_MEMORY:-6g}
NAME=pixerver2-dev

die() { echo "dev.sh: $*" >&2; exit 1; }
quote() { printf "'%s' " "$(printf %s "$1" | sed "s/'/'\\\\''/g")"; }
remote() { ssh -o BatchMode=yes "$HOST" "$@"; }

[ -n "$HOST" ] || die "name the machine first: git config pixerver.devhost USER@HOST"
case $HOST in -*) die "not a host: $HOST" ;; esac
case $DIR in
  */*pixerver*) ;;
  *) die "the folder must be below another one and have pixerver in its name, not '$DIR'" ;;
esac
case $DIR in /*|*..*|*[!A-Za-z0-9._/-]*) die "not a plain path below the home folder: $DIR" ;; esac
case $CPUS$MEMORY in *[!A-Za-z0-9.]*) die "bad CPU or memory limit" ;; esac

sync() {
  # What lives only there is left alone: its git data, vendor/ and build/.
  rsync -rlptz --delete --exclude=/.git --exclude=/vendor --exclude=/build --exclude=/data \
    --exclude=.DS_Store --exclude='.env*' ./ "$HOST:$DIR/"
}

run() { # COMMAND, already quoted for a shell
  remote "cd '$DIR' && mkdir -p build/home && exec docker run --rm -i --init --name $NAME --network none \
    --cpus $CPUS --cpu-shares 256 --memory $MEMORY --memory-swap $MEMORY --pids-limit 4000 \
    --cap-drop ALL --security-opt no-new-privileges --tmpfs /tmp:exec,size=2g \
    -v \"\$PWD:/work\" -w /work -e HOME=/work/build/home -e JOBS=${CPUS%%.*} $NAME $1"
}

case ${1:-help} in
  setup)
    url=$(git config --get remote.origin.url | sed -e 's|^git@github.com:|https://github.com/|')
    remote "set -e; [ -d '$DIR/.git' ] || git clone --quiet --depth 1 '$url' '$DIR'"
    sync
    remote "docker build -q -t $NAME --build-arg UID=\$(id -u) --build-arg GID=\$(id -g) - >/dev/null" < scripts/dev.Dockerfile
    remote "cd '$DIR' && ./build.sh setup"
    run "./build.sh deps"
    ;;
  vendor)
    rsync -rlptz --delete --exclude=.git ./vendor/ "$HOST:$DIR/vendor/"
    ;;
  stop)
    remote "docker stop -t 5 $NAME"
    ;;
  sh)
    [ $# -eq 2 ] || die "usage: scripts/dev.sh sh 'COMMAND'"
    sync
    run "sh -c $(quote "$2")"
    ;;
  help|-h|--help)
    sed -n '2,/^$/s/^# \{0,1\}//p' "$0"
    ;;
  *)
    args=
    for arg in "$@"; do args="$args$(quote "$arg")"; done
    sync
    run "./build.sh $args"
    ;;
esac
