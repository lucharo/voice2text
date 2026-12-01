#!/bin/zsh
# Builds and runs the Mac app's iCloud dictionary sync tests (DictionarySyncTests.swift) as a plain executable:
# the sync, the dictionary code the iPhone app shares, and an in-memory iCloud. No app bundle, no iCloud account.
set -euo pipefail
repo="${0:A:h:h:h}"
out="$(mktemp -d)"
trap '/bin/rm -rf -- "$out"' EXIT
xcrun swiftc -parse-as-library -target "$(uname -m)-apple-macos13.0" \
  "$repo/v2t/native/DictionarySync.swift" "$repo"/v2t/native/dictionary/*.swift \
  "$repo/tests/native/DictionarySyncTests.swift" \
  -framework AppKit -framework CloudKit -framework Security -o "$out/dictionary-sync-tests"
"$out/dictionary-sync-tests"
