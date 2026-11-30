#!/bin/zsh
# Builds and runs the Swift tests that need no app bundle, iCloud account or Simulator, each as a plain executable:
#   DictionarySyncTests.swift   the Mac app's iCloud dictionary sync, against an in-memory iCloud
#   SpelledAcronymsTests.swift  the iPhone's port of the Mac engine's spelled-acronym joining
set -euo pipefail
repo="${0:A:h:h:h}"
out="$(mktemp -d)"
trap '/bin/rm -rf -- "$out"' EXIT
target="$(uname -m)-apple-macos13.0"
dictionary=("$repo"/v2t/native/dictionary/*.swift)
xcrun swiftc -parse-as-library -target "$target" \
  "$repo/v2t/native/DictionarySync.swift" "${dictionary[@]}" "$repo/tests/native/DictionarySyncTests.swift" \
  -framework AppKit -framework CloudKit -framework Security -o "$out/dictionary-sync-tests"
xcrun swiftc -parse-as-library -target "$target" \
  "${dictionary[@]}" "$repo/tests/native/SpelledAcronymsTests.swift" \
  -framework CloudKit -o "$out/spelled-acronyms-tests"
"$out/dictionary-sync-tests"
"$out/spelled-acronyms-tests"
