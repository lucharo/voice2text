# how the published 0.9.0's first setup window opens: ways.sh <again|finder|brew>
lim() { perl -e 'alarm shift; exec @ARGV' "$@"; }
[ -n "$GITHUB_ACTIONS" ] || exit 1; out=$RUNNER_TEMP/out; mkdir -p $out; T=$RUNNER_TEMP; app=/Applications/Voice2Text.app; id=com.lucharo.voice2text
xcrun swiftc trial/order.swift -o $T/order; cd $T
shot() { lim 20 screencapture -x $out/$1.png; }
clean() { pkill -x Voice2Text; for i in $(seq 15); do h=$(lsof -t ~/.v2t/run/v2t.lock 2>/dev/null); [ -n "$h" ] && [ $i -gt 4 ] && kill -9 $h; [ -z "$h" ] && ! pgrep -xq Voice2Text && break; sleep 1; done; rm -rf ~/.v2t; defaults delete $id > /dev/null 2>&1; }
place() { lim 20 osascript -e "tell application \"System Events\" to tell process \"$1\"" -e 'set position of window 1 to {200, 40}' -e 'set size of window 1 to {640, 620}' -e 'end tell' > /dev/null 2>&1; }
up() { for i in $(seq 60); do pgrep -xq Voice2Text && break; sleep 1; done; }
letin() { for i in $(seq 12); do lim 20 osascript -e 'tell application "System Events" to tell process "CoreServicesUIAgent" to click button "Open" of window 1' > /dev/null 2>&1 && { echo "SAY $1: macOS asked first, clicked Open"; return; }; pgrep -xq Voice2Text && { echo "SAY $1: opened without asking"; return; }; sleep 2; done; echo "SAY $1: neither asked nor open"; shot $1-stuck; }
typed() { lim 20 osascript -e "tell application \"System Events\" to keystroke \"$1\"" 2>&1; }
if [ $1 = again ]; then
  curl -fsSL https://v2t.luischav.es/install.sh | V2T_INSTALL_NO_OPEN=1 sh > /dev/null 2>&1; echo "SAY app: $(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' $app/Contents/Info.plist)"
  # one Terminal window runs what the installer would, each time it is told to
  printf '#!/bin/sh\ncd %s\nwhile :; do if [ -f go ]; then d=$(cat go); rm go; open %s; [ $d = 0 ] || { while ! pgrep -xq Voice2Text; do sleep 0.2; done; sleep $d; open %s; }; echo opened $d; fi; sleep 0.3; done\n' "$T" $app $app > loop.command; chmod +x loop.command
  open -a Terminal loop.command; sleep 6; place Terminal
  for d in 0 1 1 1 2 2 2 3 3 3; do n=$((n+1)); clean; open -a Terminal; sleep 2; echo $d > go; up; sleep $((d+6)); echo "SAY second open after $d s: $($T/order)"; shot again-$n-$d; done
elif [ $1 = finder ]; then
  uv tool install -q --python 3.13 voice2text; curl -fsSL -o new.dmg https://github.com/lucharo/voice2text/releases/download/v0.9.0/Voice2Text-0.9.0.dmg
  xattr -w com.apple.quarantine "0081;$(printf %x $(date +%s));Safari;" new.dmg; m=$(hdiutil attach new.dmg -nobrowse | grep -o '/Volumes/.*' | tail -1); ditto "$m/Voice2Text.app" $app
  xattr -w com.apple.quarantine "0081;$(printf %x $(date +%s));Safari;" $app; hdiutil detach -quiet "$m"; echo "SAY quarantine: $(xattr -p com.apple.quarantine $app | cut -c1-4)"
  for n in 1 2 3; do clean; lim 30 osascript -e 'tell application "Finder"' -e 'activate' -e 'open folder "Applications" of startup disk' -e 'end tell' > /dev/null 2>&1; sleep 2; place Finder; shot finder-$n-before
    lim 60 osascript -e 'tell application "Finder" to open application file "Voice2Text.app" of folder "Applications" of startup disk' 2>&1 | grep -i error | sed 's/^/SAY finder: /' & sleep 3; letin finder-$n; up; sleep 7; echo "SAY finder $n: $($T/order)"; shot finder-$n; done
else
  brew tap lucharo/voice2text https://github.com/lucharo/voice2text.git > /dev/null 2>&1; brew trust --tap lucharo/voice2text > /dev/null 2>&1; brew trust --cask lucharo/voice2text/voice2text > /dev/null 2>&1
  uv tool install -q --python 3.13 voice2text; brew install -q --cask voice2text 2>&1 | tail -2; echo "SAY quarantine: $(xattr -p com.apple.quarantine $app | cut -c1-4)"; mdutil -s / | tail -1 | sed 's/^/SAY index: /'
  printf '#!/bin/sh\necho brew was typed here; sleep 900\n' > brew.command; chmod +x brew.command; open -a Terminal brew.command; sleep 5; place Terminal
  for n in 1 2 3; do clean; open -a Terminal; sleep 2; if [ $n = 3 ]; then open -a Launchpad; w=launchpad; else lim 20 osascript -e 'tell application "System Events" to keystroke space using command down'; w=spotlight; fi
    sleep 3; typed Voice2Text; sleep 4; shot $w-$n-typed; lim 20 osascript -e 'tell application "System Events" to key code 36'; sleep 3; letin $w-$n; up; sleep 7; echo "SAY $w $n: $($T/order)"; shot $w-$n; done
fi; exit 0
