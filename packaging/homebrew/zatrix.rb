# Not published yet. After a release: set version and both checksums, see docs/release.md.
cask "zatrix" do
  arch arm: "arm64", intel: "amd64"

  version "0.1.0"
  # Of no file, so that an install without the checksums of a release fails.
  sha256 arm:   "0000000000000000000000000000000000000000000000000000000000000000",
         intel: "0000000000000000000000000000000000000000000000000000000000000000"

  url "https://github.com/akiidjk/zatrix/releases/download/v#{version}/zatrix_#{version}_darwin_#{arch}.tar.gz"
  name "Zatrix"
  desc "Client for the Matrix network"
  homepage "https://github.com/akiidjk/zatrix"

  depends_on macos: :sequoia

  app "zatrix_#{version}_darwin_#{arch}/Zatrix.app"
  binary "#{appdir}/Zatrix.app/Contents/MacOS/zatrix"

  # Without the messages and keys in ~/.local/share/zatrix: they may be the only copy.
  zap trash: "~/Library/Saved Application State/org.zatrix.Zatrix.savedState"

  caveats <<~EOS
    Zatrix is not signed with an Apple certificate, so macOS blocks the first start.
    Open it once, then choose "Open Anyway" in System Settings > Privacy & Security.
  EOS
end
