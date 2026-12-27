# Homebrew cask for the notarised Voice2Text menu-bar app. The repository is
# public, so the zip is a plain GitHub Release download. Homebrew 6 loads no
# third-party tap it has not been told to trust, hence the first line:
#   brew trust --tap lucharo/voice2text && brew trust --cask lucharo/voice2text/voice2text
#   brew tap lucharo/voice2text https://github.com/lucharo/voice2text.git
#   brew install --cask voice2text
# `scripts/release-macos.sh --publish` rewrites version and sha256 on every
# release.
cask "voice2text" do
  version "0.9.1"
  sha256 "33ddc37ee6ddb0f6c8ab38b65d4cd6d3048b34cb9accdb8b89ff9a6766ae8592"

  url "https://github.com/lucharo/voice2text/releases/download/v#{version}/Voice2Text-#{version}.zip"
  name "Voice2Text"
  desc "Menu-bar app for v2t, local push-to-talk voice-to-text"
  homepage "https://github.com/lucharo/voice2text"

  depends_on macos: :sonoma
  depends_on arch: :arm64

  app "Voice2Text.app"
  binary "#{appdir}/Voice2Text.app/Contents/MacOS/v2t"

  caveats <<~EOS
    Open Voice2Text and grant Microphone and Accessibility.
  EOS
end
