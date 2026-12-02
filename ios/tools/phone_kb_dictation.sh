#!/bin/bash
# Times dictation inside the v2t keyboard (#243) on a connected iPhone: installs a Release build of this checkout,
# runs PhoneDictationUITests (four dictations with no warm session, a spoken clip played from the phone's speaker;
# resets nothing on the phone), fetches the keyboard debug log and prints each dictation's `local-dictation` line
# (mic key to first audio, Done to text, the model's load, memory) and what was typed.
#   ios/tools/phone_kb_dictation.sh <udid> <label>
# Builds into ios/build/dd-device, keeping only the products; results in ~/.v2t/eval/kb-dictation/<label>-<time>/.
# The phone must be unlocked. A development build replaces a TestFlight install of v2t (its data stays); open
# TestFlight and tap Install on v2t to go back.
set -euo pipefail
udid=${1:?usage: phone_kb_dictation.sh <udid> <label>}
label=${2:?usage: phone_kb_dictation.sh <udid> <label>}
cd "$(dirname "$0")/.."
export V2T_TEAM=${V2T_TEAM:-7V3HZUL435}
dd=build/dd-device
# Swift packages cloned once per machine (V2T_SPM to move it), shared with other checkouts' builds
spm=${V2T_SPM:-$HOME/.cache/v2t-spm}
out="$HOME/.v2t/eval/kb-dictation/$label-$(date +%Y%m%d-%H%M%S)"
mkdir -p "$out"
git rev-parse HEAD > "$out/commit"
# a dirty tree is named by a hash of its changes (tracked edits and untracked files), so two different dirty trees
# on one commit never read as the same build
if ! git diff --quiet HEAD -- . || [ -n "$(git ls-files --others --exclude-standard -- .)" ]; then
  { git diff HEAD -- .; git ls-files --others --exclude-standard -z -- . | xargs -0 shasum 2> /dev/null; } | shasum | sed 's/ .*//; s/^/dirty /' >> "$out/commit"
fi

xcodegen generate --quiet
if [ "${SKIP_BUILD:-}" != 1 ]; then
  # through the machine's build gate where there is one (build-slot), so it waits its turn behind other builds
  rm -f "$dd/built-commit"
  $(command -v build-slot || true) xcodebuild -project V2T.xcodeproj -scheme V2TPhoneTiming -configuration Release -destination "id=$udid" -derivedDataPath "$dd" \
    -clonedSourcePackagesDirPath "$spm" -allowProvisioningUpdates -skipMacroValidation -skipPackagePluginValidation -jobs 4 build-for-testing > "$out/build.log" 2>&1 \
    || { echo "build failed: $out/build.log" >&2; exit 1; }
  cp "$out/commit" "$dd/built-commit"  # what SKIP_BUILD=1 reuses, so a later run can check it is still this code
elif ! cmp -s "$out/commit" "$dd/built-commit"; then
  # the products would be another commit's (or a dirty tree's) while the result names this one
  echo "SKIP_BUILD=1, but $dd holds a build of $(tr '\n' ' ' < "$dd/built-commit" 2> /dev/null || echo 'an unknown commit'), not of $(tr '\n' ' ' < "$out/commit"): build again" >&2
  exit 1
fi
# the products stay for test-without-building; the intermediates (hundreds of MB) go
rm -rf "$dd/Build/Intermediates.noindex" "$dd/Index.noindex" "$dd/ModuleCache.noindex" "$dd/SDKExplicitPrecompiledModules"
started=$(date -u +%Y-%m-%dT%H:%M:%SZ)
echo "$started" > "$out/started"
rc=0
TEST_RUNNER_V2T_KB_DICTATION_RUN=1 tools/phone_test_watchdog.sh "$out/test.log" 1200 xcodebuild -project V2T.xcodeproj -scheme V2TPhoneTiming -configuration Release -destination "id=$udid" \
  -derivedDataPath "$dd" -clonedSourcePackagesDirPath "$spm" -skipMacroValidation -skipPackagePluginValidation -resultBundlePath "$out/test.xcresult" \
  -only-testing:V2TUITests/PhoneDictationUITests test-without-building || rc=$?
# if this run's exercise turned the debug log on (it was off), off again, whether or not the run passed; its files
# stay for the fetch
xcrun devicectl device process launch --device "$udid" --terminate-existing \
  --environment-variables '{"V2T_EXERCISE_LOG_OFF": "1"}' es.luischav.v2t > /dev/null 2>&1 || true
grep "PHONE KB DICTATION" "$out/test.log" | sort -u > "$out/typed.txt" || true
[ "$rc" = 0 ] || echo "dictation run failed: $out/test.log (result bundle kept); fetching the log anyway" >&2
# the folder is the first line; sed reads to the end, so the script's later output never meets a closed pipe
log=$(V2T_FETCH_RELAUNCH=1 tools/fetch_kb_log.sh "$udid" | sed -n 1p)
cp "$log"/*.jsonl "$out"/
python3 tools/kb_local_dictation.py "$out" "$started" > "$out/local-dictation.jsonl" || true  # this run's lines only
# the screenshots out of the result bundle, then the bundle (tens of MB) goes
# (kept when the export fails, so no screenshot is lost)
if xcrun xcresulttool export attachments --path "$out/test.xcresult" --output-path "$out/attachments" > /dev/null 2>&1; then
  rm -rf "$out/test.xcresult"
else
  echo "screenshots not exported; result bundle kept: $out/test.xcresult" >&2
fi
echo "$out"
cat "$out/local-dictation.jsonl" "$out/typed.txt"
exit "$rc"
