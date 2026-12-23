#!/bin/sh
# Packs a built program for a release: build/dist/NAME.tar.gz, holding a
# folder "pixerver2" with the program and the license texts.
#
#   scripts/package.sh PROGRAM NAME
set -eu
[ $# -eq 2 ] || { echo "usage: $0 PROGRAM NAME" >&2; exit 2; }
root=$(cd "$(dirname "$0")/.." && pwd)
dist=$root/build/dist
rm -rf "$dist/pixerver2"
mkdir -p "$dist/pixerver2"
cp "$1" "$dist/pixerver2/pixerver2"
chmod 755 "$dist/pixerver2/pixerver2"
cp "$root/LICENSE" "$root/THIRD_PARTY_NOTICES.txt" "$dist/pixerver2/"
tar -czf "$dist/$2.tar.gz" -C "$dist" pixerver2
rm -rf "$dist/pixerver2"
echo "build/dist/$2.tar.gz"
