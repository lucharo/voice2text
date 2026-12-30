#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
if [[ $# != 2 || ! $2 =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]*$ || -z $1 ]]; then
  echo 'usage: run.sh <udid> <new-label>' >&2
  exit 2
fi
udid=$1
out="$HOME/.v2t/eval/letter-timing/$2"
app=es.luischav.v2t.lettertiming
products=build/device/Build/Products
set -- "$products"/*.xctestrun
if [[ $# != 1 || ! -s $1 ]]; then
  echo 'Expected one device .xctestrun; build first' >&2
  exit 1
fi
for name in LetterTiming LetterTimingTests-Runner; do
  codesign --verify --deep --strict "$products/Release-iphoneos/$name.app"
done
umask 077
mkdir -p "${out%/*}"
mkdir "$out"  # never combine separate runs
work=$(mktemp -d)
cleanup() {
  local rc=$?
  for bundle in "$app.tests.xctrunner" "$app"; do
    if ! xcrun devicectl device uninstall app --device "$udid" "$bundle" >/dev/null 2>&1; then
      echo "Could not confirm removal of $bundle" >&2
      if [[ $rc == 0 ]]; then rc=1; fi
    fi
  done
  rm -rf "$work"
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
rc=0
bash ../../ios/tools/phone_test_watchdog.sh "$work/test.log" 1800 xcodebuild test-without-building \
  -xctestrun "$PWD/$1" -destination "id=$udid" -parallel-testing-enabled NO \
  -only-testing:LetterTimingTests/LetterTimingTests/testLetterTiming \
  -resultBundlePath "$work/test.xcresult" || rc=$?
if [[ $rc != 0 ]]; then
  echo "Letter timing failed (exit $rc); not comparing" >&2
  # Keep only the runner's own diagnostics, not the device and signing details in Xcode's log.
  grep -Eo 'keyboardUnavailable|noMode|offScreen|invalidOutput|noPairedTouches|Could not restore the starting keyboard' "$work/test.log" >&2 || true
  exit "$rc"
fi
xcrun devicectl device copy from --device "$udid" --domain-type appDataContainer \
  --domain-identifier "$app" --source Documents/timing.jsonl --destination "$out/timing.jsonl" > /dev/null
python3 report.py "$out/timing.jsonl" | tee "$out/report.txt"
