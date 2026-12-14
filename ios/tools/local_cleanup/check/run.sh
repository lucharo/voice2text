#!/bin/bash
# Builds the check app (project.yml) in Release, installs it on a cabled iPhone, copies the model's archive and the
# chunks to clean into its Documents, launches it and waits for its result.json (#343). It never touches the v2t app.
#   ios/tools/local_cleanup/check/run.sh <device UDID> <model archive .aar> <chunks.json> <output folder> [speech model]
# chunks.json: [{"in": <chunk>, "out": <what the phone bench wrote>}]. The speech model is parakeet (default) or
# nemotron, downloaded by the app on the phone the first time. Env: V2T_TEAM (signing team), V2T_CHECK_DERIVED_DATA
# (a build folder to reuse, saving its package checkouts).
set -euo pipefail
udid=${1:?device UDID}; speech=${5:-parakeet}
# the caller's paths, made absolute before this script changes folder
abs() { (cd "$(dirname "$1")" && printf '%s/%s\n' "$(pwd)" "$(basename "$1")"); }
archive=$(abs "${2:?archive}"); chunks=$(abs "${3:?chunks.json}")
mkdir -p "${4:?output folder}"; out=$(cd "$4" && pwd)
here=$(cd "$(dirname "$0")" && pwd)
dd=${V2T_CHECK_DERIVED_DATA:-$here/build}
mkdir -p "$dd"; dd=$(cd "$dd" && pwd)
export V2T_TEAM=${V2T_TEAM:-7V3HZUL435}
app=es.luischav.v2t.cleanupcheck
cd "$here"
xcodegen generate --quiet
# through the machine's build gate where there is one (build-slot), as tools/phone_kb_timing.sh does
$(command -v build-slot || true) xcodebuild -project LocalCleanupCheck.xcodeproj -scheme LocalCleanupCheck -configuration Release \
  -destination "id=$udid" -derivedDataPath "$dd" -allowProvisioningUpdates -quiet build
xcrun devicectl device install app --device "$udid" "$dd/Build/Products/Release-iphoneos/LocalCleanupCheck.app" > /dev/null
put() { xcrun devicectl device copy to --device "$udid" --domain-type appDataContainer --domain-identifier "$app" --source "$1" --destination "Documents/$2" > /dev/null; }
put "$archive" qwen25-0.5b-cleanup-ctx768.aar  # the name the app looks for (LocalCleanupModel.qwen25's archive), whatever the file is called here
put "$chunks" chunks.json
printf '%s\n' "$speech" > "$out/speech.txt"
put "$out/speech.txt" speech.txt
# the app writes this run's id into result.json, so a result left by an earlier run is never taken for this one
run=$(uuidgen)
printf '%s\n' "$run" > "$out/run.txt"
put "$out/run.txt" run.txt
rm -f "$out/result.json"
xcrun devicectl device process launch --device "$udid" --terminate-existing "$app" > /dev/null
# the speech model downloads on the phone the first time; the cleanup model's first load takes ~30 s
for _ in $(seq 1 40); do
  sleep 30
  xcrun devicectl device copy from --device "$udid" --domain-type appDataContainer --domain-identifier "$app" \
    --source Documents/result.json --destination "$out/result.json" > /dev/null 2>&1 || continue
  grep -q "\"run\" : \"$run\"" "$out/result.json" || continue
  if grep -q '"speech_again_mb"\|"error"' "$out/result.json"; then cat "$out/result.json"; exit 0; fi
done
echo "no result from this run after 20 minutes" >&2
exit 1
