# Written by scripts/formula.sh 0.1.3; run that again in place of editing this.
class Pixerver2 < Formula
  desc "Image upload pipeline that you host yourself, and a converter"
  homepage "https://flippedoffbit.github.io/pixerver2/"
  version "0.1.3"
  license "MIT"

  on_macos do
    on_arm do
      url "https://github.com/flippedoffbit/pixerver2/releases/download/v0.1.3/pixerver2-macos-arm64.tar.gz"
      sha256 "4ffafc7e30edd38ac70cfc7473a3fa8ce1e9da490ee6dcc7d5fd3cb075a64e01"
    end
  end
  on_linux do
    on_intel do
      url "https://github.com/flippedoffbit/pixerver2/releases/download/v0.1.3/pixerver2-linux-x64.tar.gz"
      sha256 "61299217f8aabbce0bd3539d1d4e120caabeac655d91616ed9cd4be318e8923c"
    end
    on_arm do
      url "https://github.com/flippedoffbit/pixerver2/releases/download/v0.1.3/pixerver2-linux-arm64.tar.gz"
      sha256 "fd1d62c0693fe3a2aa3579c52da469dc6850bb05aef965294c9b4b6305fc1e7a"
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
