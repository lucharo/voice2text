#!/bin/sh
# One-line Mac installer for voice2text, the signed Voice2Text app.
#
#   curl -fsSL https://v2t.luischav.es/install.sh | sh
#
# Downloads and verifies the notarised Voice2Text.app release (Team ID 7V3HZUL435),
# installs it into /Applications (or ~/Applications if /Applications is not writable),
# and opens Voice2Text to walk through permissions and the speech model.
set -eu

REPO="lucharo/voice2text"
TEAM_ID="7V3HZUL435"
BUNDLE_ID="com.lucharo.voice2text"
APP_NAME="Voice2Text.app"
RELEASE_BASE="${V2T_RELEASE_BASE:-https://github.com/${REPO}/releases/download}"
LATEST_URL_TARGET="${V2T_LATEST_URL:-https://github.com/${REPO}/releases/latest}"

say() {
  printf '==> %s\n' "$1"
}

die() {
  printf 'voice2text install: %s\n' "$1" >&2
  exit 1
}

check_platform() {
  os_name="$(uname -s)"
  arch_name="$(uname -m)"
  if [ "$os_name" != "Darwin" ]; then
    die "this installer is for macOS (detected: $os_name)"
  fi
  if [ "$arch_name" != "arm64" ]; then
    die "voice2text needs an Apple Silicon Mac (detected: $arch_name)"
  fi
  macos="$(sw_vers -productVersion)"
  if [ "${macos%%.*}" -lt 14 ]; then
    die "voice2text needs macOS 14 or later (detected: $macos). For macOS 13: https://v2t.luischav.es/faq/#macos-13"
  fi
}

# Up to 0.9.1 the engine was a Python tool of uv's, and `v2t` in Terminal is still that one: bring it to this version too.
update_uv_tool() {
  uv_bin="$(PATH="$PATH:${V2T_UV_SEARCH_DIRS:-$HOME/.local/bin:$HOME/.cargo/bin:/opt/homebrew/bin:/usr/local/bin}"; command -v uv)" || return 0
  "$uv_bin" tool list 2>/dev/null | grep -q '^voice2text v0\.[0-9]\.' || return 0
  say "Updating v2t for Terminal..."
  UV_SYSTEM_CERTS=true UV_NATIVE_TLS=true "$uv_bin" tool install --upgrade voice2text \
    || say "Could not update it. Run: uv tool install --upgrade voice2text"
}

resolve_version() {
  if [ -n "${V2T_INSTALL_VERSION:-}" ]; then
    ver="${V2T_INSTALL_VERSION#v}"
  else
    final_url="$(curl -fsSLI -o /dev/null -w '%{url_effective}' "$LATEST_URL_TARGET")" \
      || die "could not resolve latest release from $LATEST_URL_TARGET"
    case "$final_url" in
      */tag/v*) ver="${final_url##*/tag/v}" ;;
      */tag/*)  ver="${final_url##*/tag/}" ;;
      *) die "unexpected release URL: $final_url" ;;
    esac
  fi
  # Accept only dotted numeric versions like 0.8.1 (no slashes, spaces, double dots or traversal).
  case "$ver" in
    ''|*[!0-9.]*|.*|*.|*..*) die "invalid release version: '$ver'" ;;
  esac
  printf '%s\n' "$ver"
}

choose_app_dir() {
  if [ -n "${V2T_INSTALL_APP_DIR:-}" ]; then
    mkdir -p "$V2T_INSTALL_APP_DIR"
    printf '%s\n' "$V2T_INSTALL_APP_DIR"
    return 0
  fi
  if [ -d "/Applications" ] && [ -w "/Applications" ]; then
    printf '%s\n' "/Applications"
    return 0
  fi
  mkdir -p "$HOME/Applications"
  printf '%s\n' "$HOME/Applications"
}

app_runs() {
  command -v pgrep >/dev/null 2>&1 && pgrep -x Voice2Text >/dev/null 2>&1
}

# Whether the app will open its setup window, by the app's own rule (OnboardingFlow.shouldBegin)
needs_setup() {
  if [ "$(defaults read "$BUNDLE_ID" onboardingDone 2>/dev/null)" = "1" ]; then return 1; fi
  if [ "$(defaults read "$BUNDLE_ID" onboardingStarted 2>/dev/null)" = "1" ]; then return 0; fi
  data="${V2T_HOME:-$HOME/.v2t}"
  [ ! -e "$data/config.toml" ] && [ ! -e "$data/history/history.sqlite" ] && [ ! -e "$data/history/transcriptions.jsonl" ]
}

quit_running_app() {
  if [ "${V2T_INSTALL_NO_QUIT:-0}" = "1" ]; then
    return 0
  fi
  if app_runs; then
    say "Stopping running Voice2Text before updating..."
    if command -v osascript >/dev/null 2>&1; then
      osascript -e "tell application id \"$BUNDLE_ID\" to quit" >/dev/null 2>&1 || true
    fi
    i=0
    while app_runs && [ "$i" -lt 10 ]; do
      sleep 0.5
      i=$((i + 1))
    done
  fi
}

verify_bundle() {
  bundle="$1"
  [ -d "$bundle" ] || die "downloaded archive did not contain $APP_NAME"
  codesign --verify --deep --strict "$bundle" >/dev/null 2>&1 \
    || die "signature verification failed for $APP_NAME"
  sign_info="$(codesign -dvv "$bundle" 2>&1 || true)"
  printf '%s\n' "$sign_info" | grep -qx "TeamIdentifier=${TEAM_ID}" \
    || die "unexpected signing team on $APP_NAME (expected $TEAM_ID)"
}

# Releases through 0.9.1 have no bundled engine. For later releases use Homebrew's
# app launch allowance (cask/ci/zap_check.rb, LAUNCH_TIMEOUT). Fork before exec:
# the Mac may hold the child before it can run even its first instruction.
check_engine() {
  case "$version" in 0.[0-9].*) return 0 ;; esac
  /usr/bin/perl -e '
    use POSIX qw(WNOHANG);
    use Time::HiRes qw(clock_gettime CLOCK_MONOTONIC sleep);
    my ($engine, $version) = @ARGV;
    my $pid = open(my $out, "-|") // die $!;
    if (!$pid) { exec $engine, "--version"; die $! }
    my $end = clock_gettime(CLOCK_MONOTONIC) + 15;
    while (waitpid($pid, WNOHANG) == 0) {
      if (clock_gettime(CLOCK_MONOTONIC) >= $end) { kill "KILL", $pid; waitpid($pid, 0); exit 1 }
      sleep 0.1;
    }
    exit($? == 0 && <$out> eq "v2t $version\n" ? 0 : 1);
  ' "$1/Contents/MacOS/v2t" "$version" || die "The new v2t did not confirm its version in 15 seconds. Nothing was replaced. Try again or ask IT to allow Voice2Text and v2t (Team ID $TEAM_ID). https://v2t.luischav.es/faq/#managed-mac"
}

install_bundle_atomically() {
  src_bundle="$1"
  app_dir="$2"
  dest="$app_dir/$APP_NAME"
  staged="$app_dir/.${APP_NAME}.new.$$"
  backup="$app_dir/.${APP_NAME}.old.$$"

  command rm -rf "$staged" "$backup"
  ditto "$src_bundle" "$staged"

  moved_old=0
  if [ -e "$dest" ]; then
    mv "$dest" "$backup"
    moved_old=1
  fi
  if mv "$staged" "$dest"; then
    if [ "$moved_old" = "1" ]; then
      command rm -rf "$backup"
    fi
  else
    command rm -rf "$staged"
    if [ "$moved_old" = "1" ] && [ -e "$backup" ]; then
      mv "$backup" "$dest" || true
    fi
    die "could not replace $dest"
  fi
}

main() {
  check_platform
  version="$(resolve_version)"
  zip_url="${RELEASE_BASE}/v${version}/Voice2Text-${version}.zip"
  work_dir="$(mktemp -d)"
  trap 'command rm -rf "$work_dir"' EXIT INT TERM

  say "Downloading Voice2Text ${version}..."
  curl -fsSL "$zip_url" -o "$work_dir/Voice2Text.zip" \
    || die "could not download $zip_url"

  mkdir -p "$work_dir/unpacked"
  ditto -x -k "$work_dir/Voice2Text.zip" "$work_dir/unpacked"
  verify_bundle "$work_dir/unpacked/$APP_NAME"
  check_engine "$work_dir/unpacked/$APP_NAME"

  app_dir="$(choose_app_dir)"
  dest="$app_dir/$APP_NAME"
  quit_running_app
  say "Installing Voice2Text into $app_dir..."
  install_bundle_atomically "$work_dir/unpacked/$APP_NAME" "$app_dir"
  update_uv_tool

  setup=0
  if needs_setup; then setup=1; fi
  # macOS can lose the request to quit, and opening the app then only shows the old one
  old_runs=0
  if [ "${V2T_INSTALL_NO_QUIT:-0}" != "1" ] && app_runs; then old_runs=1; fi
  if [ "$old_runs" = "0" ] && [ "${V2T_INSTALL_NO_OPEN:-0}" != "1" ]; then
    say "Opening Voice2Text..."
    open "$dest"
    if [ "$setup" = "1" ]; then
      sleep 3  # up to 0.9.0 the setup window opens behind Terminal; opening the app again brings it forward
      open "$dest"
    fi
  fi

  printf '\nVoice2Text %s is installed at %s.\n' "$version" "$dest"
  if [ "$old_runs" = "1" ]; then
    printf 'The old version is still running. Quit it from its menu-bar icon, then open Voice2Text again.\n'
    return 0
  fi
  printf 'Follow the setup window for Microphone, Accessibility and the speech model.\n'
  if [ "$setup" = "1" ]; then
    printf 'If you do not see it, move this window aside: it may be behind.\n'
  fi
}

main "$@"
