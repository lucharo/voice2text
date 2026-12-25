# 0.9.1 as people get it, from what is published: updates of a real 0.9.0 from its own panel (Homebrew, the direct
# download, and one whose engine is held at 0.8.2), and the one-line install; each then writes two dictations.
# verify91.sh <cask|direct|held|fresh>
lim() { perl -e 'alarm shift; exec @ARGV' "$@"; }  # lim <s> <command>
new=0.9.1 was=0.9.0; held=0.8.2; out=$RUNNER_TEMP/out; mkdir -p $out; id=com.lucharo.voice2text; app=/Applications/Voice2Text.app; plist=$app/Contents/Info.plist
rel=https://github.com/lucharo/voice2text/releases/download
xcrun swiftc trial/hold.swift -o $RUNNER_TEMP/hold; xcrun swiftc trial/click.swift -o $RUNNER_TEMP/click
brew install -q blackhole-2ch switchaudio-osx > /dev/null 2>&1; sudo killall coreaudiod; sleep 5
for t in input output system; do SwitchAudioSource -t $t -s "BlackHole 2ch"; done
say -o $RUNNER_TEMP/a.wav --data-format=LEI16@48000 "My kite is flying over the blue lake."
defaults write $id onboardingDone -bool true; cd $RUNNER_TEMP
state() { python3 -c "import json;print(json.load(open('$V2T_HOME/run/status.json')).get('state'))" 2>/dev/null || echo none; }
version() { /usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' $plist 2>/dev/null || echo none; }
engine() { $(uv tool dir)/voice2text/bin/python -c "import v2t;print(v2t.__version__)" 2>/dev/null || echo none; }
checks() {
  echo "SAY $1: app $(version), engine $(engine), holds: $(ls $app/Contents/MacOS | tr '\n' ' ')"
  codesign --verify --deep --strict $app; a=$?; xcrun stapler validate -q $app; b=$?; g=$(spctl -a -vv -t exec $app 2>&1 | tr '\n' ' ')
  echo "SAY $1: signature $a, staple $b, Gatekeeper $g"
}
letin() {  # macOS asks before a downloaded app first opens: clicks Open, as a person would
  for i in $(seq 8); do
    if lim 20 osascript -e 'tell application "System Events" to tell process "CoreServicesUIAgent" to click button "Open" of window 1' > /dev/null 2>&1; then echo "SAY $1: macOS asked whether to open it; clicked Open"; return; fi
    pgrep -f "tools/voice2text/bin/python" > /dev/null && { echo "SAY $1: opened without asking"; return; }; sleep 3; done
  lim 20 screencapture -x $out/$1-letin.png; echo "SAY $1: neither asked nor open; $(lim 20 osascript -e 'tell application "System Events" to tell process "CoreServicesUIAgent" to get name of buttons of window 1' 2>&1 | head -1)"
  xattr -dr com.apple.quarantine $app; pkill -x Voice2Text; sleep 2; open $app & sleep 3; }
begin() { [ -n "$GITHUB_ACTIONS" ] || exit 1; export V2T_HOME=$HOME/.v2t; rm -rf $V2T_HOME; mkdir -p $V2T_HOME; printf '[hotkey]\nkey = "cmd_r"\n[cleanup]\nenabled = false\n' > $V2T_HOME/config.toml; }
ready() {
  for i in $(seq 45); do [ "$(state)" = idle ] && break; sleep 2; done; echo "SAY $1: $(state) after $((i*2)) s"; lim 20 screencapture -x $out/$1-ready.png
  tail -5 $V2T_HOME/run/v2t.log 2>&1 | cut -c1-220 | sed "s/^/SAY $1 log: /"; cp $V2T_HOME/run/v2t.log $out/$1-ready.log; }
dictate() {  # started from here it has the keyboard permission this Mac gives its scripts; opened from the Finder it has not
  quit $1-opened; k=$(grep -c "Speech model ready" $V2T_HOME/run/v2t.log); $app/Contents/MacOS/Voice2Text > /dev/null 2>&1 & ready $1-again
  for i in $(seq 100); do [ "$(grep -c "Speech model ready" $V2T_HOME/run/v2t.log)" -gt ${k:-0} ] && break; sleep 2; done; sleep 8; echo "SAY $1 model ready in this start: $(grep -c "Speech model ready" $V2T_HOME/run/v2t.log) > ${k:-0}"
  open -a TextEdit; sleep 3; old=$(sqlite3 $V2T_HOME/history/history.sqlite "select count(*) from transcriptions" 2>/dev/null || echo 0)
  for n in 1 2; do (sleep 0.7; afplay $RUNNER_TEMP/a.wav) & $RUNNER_TEMP/hold 9
    for i in $(seq 40); do [ "$(sqlite3 $V2T_HOME/history/history.sqlite "select count(*) from transcriptions" 2>/dev/null)" = $((old+n)) ] && break; sleep 1; done; sleep 2; done
  sqlite3 $V2T_HOME/history/history.sqlite "select id, clean, app, outcome from transcriptions" | sed "s/^/SAY $1 wrote: /"
}
icon() { $RUNNER_TEMP/click 0.7708 0.0195; sleep 2; }
card() { $RUNNER_TEMP/click 0.77 0.171; sleep 2; }
own() {  # started from here it has the permissions this Mac gives its scripts, so the panel's only card is the one asked for
  quit $1-opened; rm -f $V2T_HOME/run/status.json; $app/Contents/MacOS/Voice2Text > /dev/null 2>&1 & ready $1; }
update() {  # clicks "Version 0.9.1 available" in the running 0.9.0's own panel, and waits for the new one to come up
  own $1-was; sleep 15
  echo "SAY $1 offers: $($(uv tool dir)/voice2text/bin/v2t update --json --app $app --app-version $(version) | python3 -c 'import json,sys;d=json.load(sys.stdin);print(d["latest"],d["app_route"],d["update"],d["restart"])')"
  icon; lim 20 screencapture -x $out/$1-offer.png; card; lim 20 screencapture -x $out/$1-clicked.png
  for i in $(seq 90); do [ "$(version)" = $new ] && { [ -n "$asked" ] || { sleep 4; letin $1; asked=1; }; } && pgrep -x Voice2Text > /dev/null && break; sleep 2; done; sleep 8
  echo "SAY $1: app $(version), engine $(engine), $(pgrep -x Voice2Text | wc -l | tr -d ' ') running after $((i*2)) s"; grep -aiE "updat|relaunch|failed" $V2T_HOME/run/v2t.log | cut -c1-260 | tail -8 | sed "s/^/SAY $1 log: /"
}
repair() {  # the new app beside the engine still held: one click on its card
  own $1-held; icon; lim 20 screencapture -x $out/$1-card.png; card; for i in $(seq 90); do [ "$(engine)" = $new ] && break; sleep 1; done
  sleep 12; echo "SAY $1 repaired: engine $(engine) after $i s, $(grep requirements $(uv tool dir)/voice2text/uv-receipt.toml)"; icon; lim 20 screencapture -x $out/$1-repaired.png; icon
}
quit() { lim 30 osascript -e "tell application id \"$id\" to quit" > /dev/null 2>&1; for i in $(seq 30); do pgrep -x Voice2Text > /dev/null || break; sleep 1; done; sleep 3; cp $V2T_HOME/run/v2t.log $out/$1-v2t.log; }
older() {  # the 0.9.0 engine as most people have it, or one an earlier Homebrew line held at 0.8.2
  if [ "$1" = held ]; then uv tool install -q --python 3.13 voice2text==$held; else
    uv tool install -q --python 3.13 voice2text==$was; sed -i '' "s/, specifier = \"==$was\"//" $(uv tool dir)/voice2text/uv-receipt.toml; fi
  echo "SAY $1 engine as: $(grep requirements $(uv tool dir)/voice2text/uv-receipt.toml)"; }
if [ $1 = cask ]; then
# 1. Homebrew's 0.9.0, updated from its menu
begin cask; brew tap lucharo/voice2text https://github.com/lucharo/voice2text.git > /dev/null 2>&1; tap=$(brew --repo lucharo/voice2text)
brew trust --tap lucharo/voice2text > /dev/null 2>&1; brew trust --cask lucharo/voice2text/voice2text > /dev/null 2>&1
echo "SAY cask on main: $(grep -E '^  (version|sha256)' $tap/Casks/voice2text.rb | tr -s ' ' | tr '\n' ' ')"
curl -fsSL -o new.zip $rel/v$new/Voice2Text-$new.zip; echo "SAY zip: $(shasum -a 256 new.zip | cut -d' ' -f1)"
git -C $tap fetch -q --unshallow 2>/dev/null; c=$(git -C $tap log -1 --format=%H -S"version \"$new\"" -- Casks/voice2text.rb); git -C $tap checkout -q $c~1
HOMEBREW_NO_AUTO_UPDATE=1 brew install -q --cask voice2text 2>&1 | tail -2; git -C $tap checkout -q main 2>/dev/null || git -C $tap checkout -q -
older cask; checks cask-before; (open $app &) ; sleep 3; letin cask-before; ready cask-before; update cask; ready cask; checks cask; dictate cask; icon; screencapture -x $out/cask-after.png; quit cask
HOMEBREW_NO_AUTO_UPDATE=1 brew uninstall -q --cask voice2text 2>&1 | tail -1; uv tool uninstall -q voice2text; rm -rf $app
elif [ $1 = direct ] || [ $1 = held ]; then
# 2. the direct download's 0.9.0, updated from its panel; held is the same with the engine held at 0.8.2
begin $1; curl -fsSL -o old.zip $rel/v$was/Voice2Text-$was.zip; ditto -x -k old.zip /Applications; older $1
checks $1-before; (open $app &) ; sleep 3; letin $1-before; ready $1-before; update $1; ready $1; [ $1 = held ] && [ "$(engine)" = $held ] && repair $1; checks $1; dictate $1; quit $1; rm -rf $app; uv tool uninstall -q voice2text
else
# 3. the site's one line, on a Mac without v2t
begin fresh; curl -fsSL https://v2t.luischav.es/install.sh | sh 2>&1 | tail -3 | sed 's/^/SAY fresh: /'; ready fresh; checks fresh; dictate fresh
$(uv tool dir)/voice2text/bin/v2t --help | head -2 | sed 's/^/SAY help: /'; quit fresh
curl -fsSL -o new.dmg $rel/v$new/Voice2Text-$new.dmg; xcrun stapler validate -q new.dmg; echo "SAY dmg staple $?, $(spctl -a -vv -t open --context context:primary-signature new.dmg 2>&1 | tr '\n' ' ')"
fi; exit 0
