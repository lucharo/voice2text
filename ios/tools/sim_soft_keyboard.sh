#!/bin/bash
# Make a Simulator show the software keyboard when it runs without Simulator.app (#231). An iPad Simulator that has
# once seen the Mac's keyboard remembers it (HardwareKeyboardLastSeen) and, with AutomaticMinimizationEnabled, keeps
# the software keyboard off screen: v2t's keys then sit below the screen and every UI-test tap on them fails with
# kAXScrollToVisibleAction. This clears both in the device's keyboard preferences, with the device shut down
# (a booted device holds them in memory and writes them back), and boots it again if it was booted.
#   ios/tools/sim_soft_keyboard.sh <udid>
# Checked on iPad Pro 13-inch (M5), iOS 27.2, 30 Nov 2026: PadKeyboardUITests/testThirteenInchFullKeyboard failed on
# a copy of the device as it was and passed after this, and the settings stayed cleared after the run.
set -euo pipefail
udid=${1:?usage: sim_soft_keyboard.sh <udid>}
dir="$HOME/Library/Developer/CoreSimulator/Devices/$udid"
[ -d "$dir" ] || { echo "no Simulator $udid" >&2; exit 1; }
prefs="$dir/data/Library/Preferences/com.apple.keyboard.preferences.plist"
booted=0
# the listing read whole first: grep -q on a pipe can end it early, and pipefail would then read "not booted"
devices=$(xcrun simctl list devices)
if grep -qF "$udid) (Booted)" <<< "$devices"; then booted=1; xcrun simctl shutdown "$udid"; fi
mkdir -p "$(dirname "$prefs")"
[ -f "$prefs" ] || plutil -create xml1 "$prefs"
plutil -replace HardwareKeyboardLastSeen -bool NO "$prefs"
plutil -replace AutomaticMinimizationEnabled -bool NO "$prefs"
plutil -remove KeyboardHardwareKeyboardsSeen "$prefs" 2> /dev/null || true
if [ "$booted" = 1 ]; then
  xcrun simctl boot "$udid" || { echo "cleared, but $udid did not boot again" >&2; exit 1; }
  xcrun simctl bootstatus "$udid" > /dev/null
fi
plutil -p "$prefs" | grep -E 'HardwareKeyboardLastSeen|AutomaticMinimizationEnabled'
