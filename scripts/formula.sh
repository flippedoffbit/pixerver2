#!/bin/sh
# Writes Formula/pixerver2.rb for a published release, from its checksums.
# Run it after a release and commit the result: Homebrew reads the formula
# from this repository.
#
#   scripts/formula.sh VERSION        such as 0.2.0; needs curl
set -eu
[ $# -eq 1 ] || { echo "usage: $0 VERSION" >&2; exit 2; }
version=${1#v}
root=$(cd "$(dirname "$0")/.." && pwd)
base=https://github.com/flippedoffbit/pixerver2/releases/download/v$version
sums=$(curl -fsSL "$base/SHA256SUMS") || { echo "no SHA256SUMS in the release v$version" >&2; exit 1; }
sum() {
  found=$(printf '%s\n' "$sums" | awk -v name="$1" '$2 == name { print $1 }')
  [ -n "$found" ] || { echo "SHA256SUMS of v$version does not list $1" >&2; exit 1; }
  printf '%s' "$found"
}
mac=$(sum pixerver2-macos-arm64.tar.gz)
x64=$(sum pixerver2-linux-x64.tar.gz)
arm=$(sum pixerver2-linux-arm64.tar.gz)
mkdir -p "$root/Formula"
cat > "$root/Formula/pixerver2.rb" <<EOF
# Written by scripts/formula.sh $version; run that again in place of editing this.
class Pixerver2 < Formula
  desc "Image upload pipeline that you host yourself, and a converter"
  homepage "https://flippedoffbit.github.io/pixerver2/"
  version "$version"
  license "MIT"

  on_macos do
    on_arm do
      url "$base/pixerver2-macos-arm64.tar.gz"
      sha256 "$mac"
    end
  end
  on_linux do
    on_intel do
      url "$base/pixerver2-linux-x64.tar.gz"
      sha256 "$x64"
    end
    on_arm do
      url "$base/pixerver2-linux-arm64.tar.gz"
      sha256 "$arm"
    end
  end

  def install
    odie "pixerver2 has no download for Intel Macs; build it from source" if OS.mac? && Hardware::CPU.intel?
    bin.install "pixerver2"
    doc.install "LICENSE", "THIRD_PARTY_NOTICES.txt"
  end

  def caveats
    <<~EOS
      Downloads leave out HEIC input. To try the service:
        pixerver2 dev
    EOS
  end

  test do
    assert_match version.to_s, shell_output("#{bin}/pixerver2 version")
    assert_match "webp", shell_output("#{bin}/pixerver2 formats")
  end
end
EOF
echo "Formula/pixerver2.rb for $version"
