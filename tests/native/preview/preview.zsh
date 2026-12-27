#!/bin/zsh
# Renders the Mac app's window and pill offscreen to PNGs at 2x, light and dark, on real data.
#   tests/native/preview/preview.zsh OUT_DIR [--only NAME]
# DATA (default: .preview in the repo, git-ignored) holds a copy, never the original:
#   home/config.toml, home/history/history.sqlite   copied from ~/.v2t
#   config.json   V2T_HOME=DATA/home V2T_CONFIG=DATA/home/config.toml v2t config --json
#   agents.json   v2t agents --json
set -euo pipefail
repo="${0:A:h:h:h:h}"
out="${1:?usage: preview.zsh OUT_DIR [--only NAME]}"; shift
data="${V2T_PREVIEW_DATA:-$repo/.preview}"
build="$(mktemp -d)"
trap '/bin/rm -rf -- "$build"' EXIT
pill_start=$(grep -n "^/// Near the text cursor is the default" "$repo/v2t/native/Voice2Text.swift" | cut -d: -f1)
{
  sed -n '1,4p' "$repo/v2t/native/Voice2Text.swift"
  sed -n "${pill_start},\$p" "$repo/v2t/native/Voice2Text.swift"
} > "$build/PillSlice.swift"
xcrun swiftc -parse-as-library -target "$(uname -m)-apple-macos14.0" \
  "$repo/v2t/native/AppWindow.swift" "$repo/v2t/native/SettingsPages.swift" "$repo/v2t/native/InputAudio.swift" "$repo"/v2t/native/dictionary/*.swift \
  "$build/PillSlice.swift" "${0:A:h}"/*.swift \
  -framework AppKit -framework ApplicationServices -framework CloudKit -framework CoreAudio -framework SwiftUI -lsqlite3 -o "$build/window-preview"
"$build/window-preview" --out "$out" --data "$data" "$@"
