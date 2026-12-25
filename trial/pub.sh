# the published 0.9.1's first open on a clean Mac: its disk image as a browser leaves it, copied and opened in the Finder;
# or the site's one line typed in Terminal. pub.sh <finder|term>
lim() { perl -e 'alarm shift; exec @ARGV' "$@"; }
[ -n "$GITHUB_ACTIONS" ] || exit 1; out=$RUNNER_TEMP/out; mkdir -p $out; T=$RUNNER_TEMP; app=/Applications/Voice2Text.app; id=com.lucharo.voice2text
xcrun swiftc trial/order.swift -o $T/order; cd $T
v=${2:-0.9.1}; curl -fsSL -o $T/new.dmg https://github.com/lucharo/voice2text/releases/download/v$v/Voice2Text-$v.dmg; echo "SAY dmg: $?"
shot() { lim 20 screencapture -x $out/$1.png; }
clean() { pkill -x Voice2Text; for i in $(seq 15); do h=$(lsof -t ~/.v2t/run/v2t.lock 2>/dev/null); [ -n "$h" ] && [ $i -gt 4 ] && kill -9 $h; [ -z "$h" ] && ! pgrep -xq Voice2Text && break; sleep 1; done; rm -rf ~/.v2t; defaults delete $id > /dev/null 2>&1; }
place() { lim 20 osascript -e "tell application \"System Events\" to tell process \"$1\"" -e 'set position of window 1 to {200, 40}' -e 'set size of window 1 to {640, 620}' -e 'end tell' > /dev/null 2>&1; }
up() { for i in $(seq 60); do pgrep -xq Voice2Text && break; sleep 1; done; }
letin() { sleep 2; shot $1-asks; echo "SAY $1 asks: $(lim 20 osascript -e 'tell application "System Events" to tell process "CoreServicesUIAgent" to get {value of static texts, name of buttons} of window 1' 2>&1 | head -1)"; for i in $(seq 12); do lim 20 osascript -e 'tell application "System Events" to tell process "CoreServicesUIAgent" to click button "Open" of window 1' > /dev/null 2>&1 && { echo "SAY $1: macOS asked first, clicked Open"; return; }; pgrep -xq Voice2Text && { echo "SAY $1: opened without asking"; return; }; sleep 2; done; echo "SAY $1: neither asked nor open"; shot $1-stuck; }
typed() { lim 20 osascript -e "tell application \"System Events\" to keystroke \"$1\"" 2>&1; }
if [ $1 = finder ]; then
  echo "SAY $(spctl --status 2>&1)"
  for n in 1 2 3; do clean; rm -rf $app; xattr -w com.apple.quarantine "0083;$(printf %x $(date +%s));Safari;$(uuidgen)" $T/new.dmg
    hdiutil attach -quiet $T/new.dmg; sleep 3; V=$(ls -d /Volumes/*oice2* /Volumes/*v2t* 2>/dev/null | head -1); echo "SAY finder $n: mounted $V, $(ls "$V" | tr '\n' ' ')"; shot finder-$n-dmg
    lim 60 osascript -e "tell application \"Finder\" to duplicate item \"Voice2Text.app\" of disk \"$(basename "$V")\" to folder \"Applications\" of startup disk with replacing" 2>&1 | grep -i error | sed 's/^/SAY copy: /'
    # where this Mac lets no script drag it: copied and marked as the Finder would
    [ -d $app ] || { ditto "$V/Voice2Text.app" $app; xattr -w com.apple.quarantine "0083;$(printf %x $(date +%s));Safari;$(uuidgen)" $app; echo "SAY finder $n: copied and marked by the script"; }
    hdiutil detach -quiet "$V"; echo "SAY finder $n: mark $(xattr -p com.apple.quarantine $app 2>&1 | cut -c1-20)"
    lim 30 osascript -e 'tell application "Finder"' -e 'activate' -e 'open folder "Applications" of startup disk' -e 'end tell' > /dev/null 2>&1; sleep 2; place Finder; shot finder-$n-before
    lim 60 osascript -e 'tell application "Finder" to open application file "Voice2Text.app" of folder "Applications" of startup disk' 2>&1 | grep -i error | sed 's/^/SAY finder: /' & sleep 3; letin finder-$n; up; sleep 7; echo "SAY finder $n: $($T/order)"; shot finder-$n; done
else
  printf '#!/bin/sh\ncurl -fsSL https://v2t.luischav.es/install.sh | sh\necho done > %s/done\n' "$T" > install.command; chmod +x install.command
  open -a Terminal install.command; sleep 6; place Terminal; shot term-0; up; up; up; echo "SAY app: $(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' $app/Contents/Info.plist), engine $($(uv tool dir)/voice2text/bin/python -c 'import v2t;print(v2t.__version__)')"
  for s in 5 15; do sleep $((s-${p:-0})); p=$s; shot term-$s; echo "SAY after $s s: $($T/order)"; done; ls done | sed 's/^/SAY install finished: /'
fi; exit 0
