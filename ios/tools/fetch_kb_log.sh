#!/bin/bash
# Copy the v2t keyboard debug log (#162) off an iPhone, or a Simulator, into ~/.v2t/eval/kb-logs/<device>-<time>/.
#
#   ios/tools/fetch_kb_log.sh                 # the one paired iPhone that is connected
#   ios/tools/fetch_kb_log.sh "iPhone L"      # a device by name, UDID or identifier (xcrun devicectl list devices)
#   ios/tools/fetch_kb_log.sh --sim <udid>    # a Simulator (booted or not)
#
# Then: uv run ios/tools/kb_log_report.py ~/.v2t/eval/kb-logs/<folder>
# Where devicectl refuses the App Group (an iPhone on iOS 26.5) the fetch has to relaunch v2t, which would end a
# dictation still recording or transcribing. It does so only with V2T_FETCH_RELAUNCH=1 (phone_kb_timing.sh sets it,
# since its run owns the app); without it the script stops and says so.
# The log lives in the App Group container (group.es.luischav.v2t) under KeyboardLog/: keyboard.jsonl and, once
# that passed 4 MB, keyboard.1.jsonl with the older events. devicectl read the App Group of a TestFlight build on
# 8 Nov 2026; on iOS 26.5 (29 Nov 2026) it refuses it on a phone, and the script falls back to a copy the app makes
# in its own Documents, which needs a build with that hook and development signing (devicectl reads the app's own
# container only then).
set -euo pipefail
group=group.es.luischav.v2t
stamp=$(date +%Y%m%d-%H%M%S)
root="$HOME/.v2t/eval/kb-logs"

if [ "${1:-}" = "--sim" ]; then
  udid=${2:?usage: fetch_kb_log.sh --sim <udid>}
  # get_app_container needs a booted Simulator; a shut-down one keeps its group containers on disk
  base="$HOME/Library/Developer/CoreSimulator/Devices/$udid/data/Containers/Shared/AppGroup"
  src=$(grep -l "$group" "$base"/*/.com.apple.mobile_container_manager.metadata.plist 2>/dev/null | head -1 | xargs -I{} dirname {})
  [ -n "$src" ] && [ -d "$src/KeyboardLog" ] || { echo "no keyboard log in Simulator $udid" >&2; exit 1; }
  dest="$root/sim-$udid-$stamp"
  mkdir -p "$dest"
  cp "$src"/KeyboardLog/*.jsonl "$dest"/
else
  device=${1:-}
  if [ -z "$device" ]; then
    # the first connected physical device
    device=$(xcrun devicectl list devices 2>/dev/null | awk '/physical/ && /available/ {for (i=1;i<=NF;i++) if ($i ~ /^[0-9A-F]{8}-[0-9A-F]{16}$|^[0-9A-F-]{36}$/) {print $i; exit}}')
    [ -n "$device" ] || { echo "no connected iPhone: pass its name or UDID (xcrun devicectl list devices)" >&2; exit 1; }
  fi
  dest="$root/$(echo "$device" | tr -c 'A-Za-z0-9-' '_')-$stamp"
  mkdir -p "$dest"
  # devicectl may not read the App Group on a phone, only the app's own container: the app copies the log into its
  # Documents when launched with V2T_COPY_KEYBOARD_LOG (a build with that hook), then the copy comes off
  if ! xcrun devicectl device copy from --device "$device" --domain-type appGroupDataContainer \
    --domain-identifier "$group" --source KeyboardLog --destination "$dest" --quiet 2> /dev/null; then
    [ "${V2T_FETCH_RELAUNCH:-}" = 1 ] || { rmdir "$dest" 2> /dev/null
      echo "devicectl cannot read the App Group on this phone: the fetch must relaunch v2t, which ends a dictation in" >&2
      echo "progress. Once nothing is recording, run again with V2T_FETCH_RELAUNCH=1." >&2; exit 1; }
    # the app writes this token to the copy's `copied` file last: a copy without it is an old one, or unfinished
    token="fetch-$stamp-$$"
    xcrun devicectl device process launch --device "$device" --terminate-existing \
      --environment-variables "{\"V2T_COPY_KEYBOARD_LOG\": \"$token\"}" es.luischav.v2t > /dev/null
    # a copy counts only when the transfer itself succeeded and the token matches
    got=0
    for try in 1 2 3 4 5; do
      sleep 3
      rm -f "$dest"/*
      if xcrun devicectl device copy from --device "$device" --domain-type appDataContainer \
        --domain-identifier es.luischav.v2t --source Documents/KeyboardLog --destination "$dest" --quiet 2> /dev/null \
        && [ "$(cat "$dest/copied" 2> /dev/null)" = "$token" ]; then got=1; break; fi
    done
    # the copy holds typed text: a plain launch deletes it from the phone
    xcrun devicectl device process launch --device "$device" --terminate-existing es.luischav.v2t > /dev/null 2>&1 || true
    [ "$got" = 1 ] || { rm -f "$dest"/*; echo "no whole copy of the log came off (a build without V2T_COPY_KEYBOARD_LOG?)" >&2; exit 1; }
    rm -f "$dest/copied"
  fi
fi
echo "$dest"
ls -l "$dest"
