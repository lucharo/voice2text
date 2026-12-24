#!/bin/zsh
# Builds and runs the Swift tests that need no app bundle, iCloud account or Simulator, each as a plain executable:
#   DictionarySyncTests.swift    the Mac app's iCloud dictionary sync, against an in-memory iCloud
#   ExternalEngineTests.swift    orphaned/ended-session lock detection and takeover
#   InputAudioTests.swift        near-silent warning formatting and input device lookup
#   SpelledAcronymsTests.swift   the iPhone's port of the Mac engine's spelled-acronym joining
#   PillAccessibilityTests.swift the Mac pill's Electron/browser accessibility switch lifecycle
#   PillSpaceTests.swift         the Mac pill's Space recovery, panel renewal and hide/show lifecycle
#   MenuAppModeTests.swift       what the Mac menu's per-app modes write (#233)
#   MenuPanelTests.swift         the Mac menu's panel: its words, and how it opens, grows and closes
#   PillTimerTests.swift         the Mac pill's recording elapsed-time counter
#   RecentDictationsTests.swift  the Mac Recent dictations menu (#225)
#   AppleCleanupTests.swift      the Apple Intelligence cleanup's picker rows and helper protocol (#129)
#   EngineInstallTests.swift     the Mac app's in-app engine installer, which engine it runs, reopening after an update, and Start at login state
#   OnboardingTests.swift        the 3-step Mac onboarding flow and dynamic per-app cleanup picker
#   WindowPagesTests.swift       the window's History cards, model menu, settings actions and dictionary page
set -euo pipefail
repo="${0:A:h:h:h}"
out="$(mktemp -d)"
trap '/bin/rm -rf -- "$out"' EXIT
target="$(uname -m)-apple-macos13.0"
dictionary=("$repo"/v2t/native/dictionary/*.swift)
pill_start=$(grep -n "^/// Near the text cursor is the default" "$repo/v2t/native/Voice2Text.swift" | cut -d: -f1)
[ -n "$pill_start" ] || { echo "Pill section marker not found in Voice2Text.swift" >&2; exit 1; }
{
  sed -n '1,4p' "$repo/v2t/native/Voice2Text.swift"
  sed -n "${pill_start},\$p" "$repo/v2t/native/Voice2Text.swift"
} > "$out/PillSlice.swift"
xcrun swiftc -parse-as-library -target "$target" \
  "$repo/v2t/native/DictionarySync.swift" "${dictionary[@]}" "$repo/tests/native/DictionarySyncTests.swift" \
  -framework AppKit -framework CloudKit -framework Security -o "$out/dictionary-sync-tests"
xcrun swiftc -parse-as-library -target "$target" \
  "$repo/v2t/native/ExternalEngine.swift" "$repo/tests/native/ExternalEngineTests.swift" \
  -o "$out/external-engine-tests"
xcrun swiftc -parse-as-library -target "$target" \
  "$repo/v2t/native/InputAudio.swift" "$repo/v2t/native/ModelMenu.swift" "$repo/tests/native/InputAudioTests.swift" \
  -framework AppKit -framework CoreAudio -lsqlite3 -o "$out/input-audio-tests"
xcrun swiftc -parse-as-library -target "$target" \
  "${dictionary[@]}" "$repo/tests/native/SpelledAcronymsTests.swift" \
  -framework CloudKit -o "$out/spelled-acronyms-tests"
xcrun swiftc -parse-as-library -target "$target" \
  "$out/PillSlice.swift" "$repo/tests/native/PillAccessibilityTests.swift" \
  -framework AppKit -framework ApplicationServices -o "$out/pill-accessibility-tests"
xcrun swiftc -parse-as-library -target "$target" \
  "$out/PillSlice.swift" "$repo/tests/native/PillSpaceTests.swift" \
  -framework AppKit -framework ApplicationServices -o "$out/pill-space-tests"
xcrun swiftc -parse-as-library -target "$target" \
  "$repo/v2t/native/MenuViews.swift" "$repo/tests/native/MenuAppModeTests.swift" \
  -framework AppKit -o "$out/menu-app-mode-tests"
xcrun swiftc -parse-as-library -target "$target" \
  "$repo/v2t/native/MenuPanel.swift" "$repo/tests/native/MenuPanelTests.swift" \
  -framework AppKit -framework SwiftUI -o "$out/menu-panel-tests"
xcrun swiftc -parse-as-library -target "$target" \
  "$out/PillSlice.swift" "$repo/tests/native/PillTimerTests.swift" \
  -framework AppKit -framework ApplicationServices -o "$out/pill-timer-tests"
xcrun swiftc -parse-as-library -target "$target" \
  "$out/PillSlice.swift" "$repo/v2t/native/RecentDictationsMenu.swift" "$repo/tests/native/RecentDictationsTests.swift" \
  -framework AppKit -framework ApplicationServices -framework Carbon -lsqlite3 -o "$out/recent-dictations-tests"
xcrun swiftc -parse-as-library -target "$target" \
  "$repo/v2t/native/AppleCleanup.swift" "$repo/v2t/native/ModelMenu.swift" "$repo/tests/native/AppleCleanupTests.swift" \
  -framework AppKit -o "$out/apple-cleanup-tests"
xcrun swiftc -parse-as-library -target "$target" \
  "$repo/v2t/native/EngineInstall.swift" "$repo/v2t/native/EngineProgram.swift" "$repo/v2t/native/Relaunch.swift" "$repo/tests/native/EngineInstallTests.swift" \
  -framework ServiceManagement -o "$out/engine-install-tests"
xcrun swiftc -parse-as-library -target "$target" \
  "$repo/v2t/native/AppWindow.swift" "$repo/v2t/native/SettingsPages.swift" "$repo/v2t/native/InputAudio.swift" "${dictionary[@]}" \
  "$repo/tests/native/OnboardingTests.swift" \
  -framework AppKit -framework CloudKit -framework CoreAudio -framework SwiftUI -lsqlite3 -o "$out/onboarding-tests"
xcrun swiftc -parse-as-library -target "$target" \
  "$repo/v2t/native/AppWindow.swift" "$repo/v2t/native/SettingsPages.swift" "$repo/v2t/native/InputAudio.swift" "${dictionary[@]}" \
  "$repo/tests/native/WindowPagesTests.swift" \
  -framework AppKit -framework CloudKit -framework CoreAudio -framework SwiftUI -lsqlite3 -o "$out/window-pages-tests"
"$out/dictionary-sync-tests"
"$out/external-engine-tests"
"$out/input-audio-tests"
"$out/spelled-acronyms-tests"
"$out/pill-accessibility-tests"
"$out/pill-space-tests" -pillPlacement bottom
"$out/menu-app-mode-tests"
"$out/menu-panel-tests"
"$out/pill-timer-tests"
"$out/recent-dictations-tests"
"$out/apple-cleanup-tests"
"$out/engine-install-tests"
"$out/onboarding-tests"
"$out/window-pages-tests"
