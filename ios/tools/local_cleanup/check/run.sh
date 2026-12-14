#!/bin/bash
# Builds the check app (project.yml) in Release, installs it on a cabled iPhone, copies the model's archive and the
# chunks to clean into its Documents, launches it and waits for its result.json (#343). It never touches the v2t app.
#   ios/tools/local_cleanup/check/run.sh <device UDID> <model archive .aar> <chunks.json> <output folder> [speech model]
# chunks.json: [{"in": <chunk>, "out": <what the phone bench wrote>}]. The speech model is parakeet (default) or
# nemotron, downloaded by the app on the phone the first time. Env: V2T_TEAM (signing team), V2T_CHECK_DERIVED_DATA.
set -euo pipefail
udid=${1:?device UDID}; archive=${2:?archive}; chunks=${3:?chunks.json}; out=${4:?output folder}; speech=${5:-parakeet}
here=$(cd "$(dirname "$0")" && pwd)
export V2T_TEAM=${V2T_TEAM:-7V3HZUL435}
app=es.luischav.v2t.cleanupcheck
dd=${V2T_CHECK_DERIVED_DATA:-$here/build}  # another build folder can be reused, saving its package checkouts
mkdir -p "$out"
cd "$here"
xcodegen generate --quiet
"$HOME/.local/bin/build-slot" xcodebuild -project LocalCleanupCheck.xcodeproj -scheme LocalCleanupCheck -configuration Release \
  -destination "id=$udid" -derivedDataPath "$dd" -allowProvisioningUpdates -quiet build
xcrun devicectl device install app --device "$udid" "$dd/Build/Products/Release-iphoneos/LocalCleanupCheck.app" > /dev/null
put() { xcrun devicectl device copy to --device "$udid" --domain-type appDataContainer --domain-identifier "$app" --source "$1" --destination "Documents/$2" > /dev/null; }
put "$archive" "$(basename "$archive")"
put "$chunks" chunks.json
printf '%s\n' "$speech" > "$out/speech.txt"
put "$out/speech.txt" speech.txt
xcrun devicectl device process launch --device "$udid" --terminate-existing "$app" > /dev/null
# the speech model downloads on the phone the first time; the cleanup model's first load takes ~30 s
for _ in $(seq 1 40); do
  sleep 30
  xcrun devicectl device copy from --device "$udid" --domain-type appDataContainer --domain-identifier "$app" \
    --source Documents/result.json --destination "$out/result.json" > /dev/null 2>&1 || continue
  if grep -q '"speech_again_mb"\|"error"' "$out/result.json"; then cat "$out/result.json"; exit 0; fi
done
echo "no result after 20 minutes" >&2
exit 1
