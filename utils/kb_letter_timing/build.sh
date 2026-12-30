#!/bin/bash
# On the build Mac. Only the device Build/Products tree needs to travel.
set -euo pipefail
cd "$(dirname "$0")"
xcodegen generate --quiet
build() {
  local platform=$1 target=$2
  shift 2
  build-slot xcodebuild -quiet -project LetterTiming.xcodeproj -scheme LetterTiming \
    -configuration Release -destination "generic/platform=$platform" -derivedDataPath "$PWD/build/$target" \
    build-for-testing "$@"
  local products="build/$target/Build/Products"
  set -- "$products"/*.xctestrun
  if [[ $# != 1 || ! -s $1 ]]; then
    echo "Expected one .xctestrun in $products" >&2
    exit 1
  fi
}
build iOS device CODE_SIGNING_ALLOWED=NO
build 'iOS Simulator' simulator
