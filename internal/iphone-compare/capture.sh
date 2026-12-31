#!/bin/bash
# Disposable snapshot only. Run each stage via temp-home + timeout in the foreground.
# stage /absolute/new-folder      copy the sources, apply the overlay; no Xcode or simulator
# build /absolute/new-folder      under build-slot, after agreement
# shoot /absolute/new-folder      under sim-slot with SIM_UDID set, once per phone
# Use the same staged folder throughout. No installation on real devices or keyed-in UDIDs.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
[[ -f "$HOME/.temp-home" && ${2:-} == /* ]] || { echo 'Use temp-home and an absolute workspace path.' >&2; exit 2; }
work=$2
case ${1:-} in
stage)
  mkdir "$work"
  cd "$work"
  if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    echo 'Stage outside a Git checkout.' >&2; exit 2
  fi
  mkdir -p ios/build/lexicons v2t/native
  cp -R "$root"/ios/{App,Shared,Keyboard,NoteActivity,Packages,Tests,UITests,project.yml} ios/
  cp -R "$root/v2t/native/dictionary" v2t/native/
  git apply --check "$here/views.patch"
  git apply "$here/views.patch"
  cp "$here/AppComparison.swift" ios/App/
  cp "$here/AppComparisonUITests.swift" ios/UITests/
  # Keep data, bundle IDs, entitlements, notifications and URL handling out of v2t's namespace.
  # No lexicons or audio needed; only the app views are exercised.
  perl -pi -e 's/es\.luischav\.v2t/es.luischav.comparev2t/g; s/CFBundleURLSchemes: \[v2t\]/CFBundleURLSchemes: [comparev2t]/' ios/project.yml ios/{App,Shared,NoteActivity,Keyboard}/*.swift v2t/native/dictionary/*.swift
  grep -F 'PRODUCT_BUNDLE_IDENTIFIER: es.luischav.comparev2t' ios/project.yml
  grep -F 'static let group = "group.es.luischav.comparev2t"' ios/Shared/Settings.swift
  for page in V2TApp HomeScreen Onboarding; do
    grep -m 1 -F 'AppComparison.shared' "ios/App/$page.swift"
  done
  touch .comparison-staged
  ;;
build|shoot)
  [[ -f "$work/.comparison-staged" && ${V2T_COMPARE_WINDOW:-} == agreed ]] || { echo 'No staged comparison or capture window.' >&2; exit 2; }
  cd "$work/ios"
  args=(-project V2T.xcodeproj -scheme V2T -configuration Debug -derivedDataPath "$work/dd" -only-testing:V2TUITests/AppComparisonUITests/testPairs -quiet)
  if [[ $1 == build ]]; then
    [[ ! -e "$work/.comparison-built" ]]
    V2T_TEAM='' xcodegen generate --quiet
    xcodebuild "${args[@]}" -destination 'generic/platform=iOS Simulator' build-for-testing
    test -x "$work/dd/Build/Products/Debug-iphonesimulator/V2T.app/V2T"
    touch "$work/.comparison-built"
    exit 0
  fi
  [[ -f "$work/.comparison-built" && ${SIM_UDID:-} =~ ^[0-9A-Fa-f-]{36}$ ]]
  out=$(mktemp -d "$work/shots.XXXXXX")
  echo "Captures: $out"
  TEST_RUNNER_V2T_SHOTS="$out" xcodebuild "${args[@]}" -destination "platform=iOS Simulator,id=$SIM_UDID" -parallel-testing-enabled NO -resultBundlePath "$out/run.xcresult" test-without-building
  for view in setup try settings-top settings-bottom; do
    suffix=${view#*-}
    if [[ $suffix == "$view" ]]; then suffix=''; else suffix="-$suffix"; fi
    base="$out/${view%%-*}"
    a="$base-A$suffix.png"; b="$base-B$suffix.png"
    test -s "$a" && test -s "$b" || exit 1
    dims_a=$(sips -g pixelWidth -g pixelHeight "$a" | tail -n 2)
    dims_b=$(sips -g pixelWidth -g pixelHeight "$b" | tail -n 2)
    [[ $dims_a == "$dims_b" && $dims_a == *pixelWidth* && $dims_a == *pixelHeight* ]]
    echo "$view: $dims_a"
    if cmp -s "$a" "$b"; then echo "Identical pair: $view" >&2; exit 1; fi
  done
  ;;
*) echo 'Expected stage, build or shoot.' >&2; exit 2 ;;
esac
