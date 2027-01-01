# Homebrew cask for the notarised Voice2Text menu-bar app. The repository is
# public, so the zip is a plain GitHub Release download. Homebrew 6 loads no
# third-party tap it has not been told to trust, hence the first line:
#   brew trust --tap lucharo/voice2text && brew trust --cask lucharo/voice2text/voice2text
#   brew tap lucharo/voice2text https://github.com/lucharo/voice2text.git
#   brew install --cask voice2text
# `scripts/release-macos.sh --publish` rewrites version and sha256 on every
# release.
cask "voice2text" do
  version "0.10.2"
  sha256 "65bf000760c9a2921807e6b39a8d9fdff7739a43bfeed6aa728af229f3181343"

  url "https://github.com/lucharo/voice2text/releases/download/v#{version}/Voice2Text-#{version}.zip"
  name "Voice2Text"
  desc "Menu-bar app for v2t, local push-to-talk voice-to-text"
  homepage "https://github.com/lucharo/voice2text"

  depends_on macos: :sonoma
  depends_on arch: :arm64

  # Homebrew has backed up the previous app and restores it if preflight fails.
  # As in install.sh, allow Homebrew's LAUNCH_TIMEOUT (cask/ci/zap_check.rb).
  release = version.to_s
  probe = <<~'PERL'
      use POSIX qw(WNOHANG);
      use Time::HiRes qw(clock_gettime CLOCK_MONOTONIC sleep);
      my $pid = open(my $out, "-|") // die $!;
      if (!$pid) { exec "./v2t", "--version"; die $! }
      my $end = clock_gettime(CLOCK_MONOTONIC) + 15;
      while (waitpid($pid, WNOHANG) == 0) {
        if (clock_gettime(CLOCK_MONOTONIC) >= $end) { kill "KILL", $pid; waitpid($pid, 0); last }
        sleep 0.1;
      }
      exit 0 if $? == 0 && <$out> eq "v2t $ARGV[0]\n";
      die "The new v2t did not confirm its version in 15 seconds. Try again or ask IT to allow Voice2Text and v2t (Team ID 7V3HZUL435). https://v2t.luischav.es/faq/#managed-mac\n";
  PERL
  preflight_steps do
    # Rollback replays the OLD cask's preflight too. Homebrew restores its entire
    # versioned staging folder; never make restoring that app depend on a second probe.
    unless_path_exists ".v2t-checked" do
      run "/usr/bin/perl", chdir: "Voice2Text.app/Contents/MacOS", args: ["-e", probe, release]
      touch ".v2t-checked"
    end
  end

  app "Voice2Text.app"
  binary "#{appdir}/Voice2Text.app/Contents/MacOS/v2t"

  caveats <<~EOS
    Open Voice2Text and grant Microphone and Accessibility.
  EOS
end
