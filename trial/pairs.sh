# one dictation with each app and engine that may meet on his Mac: the app there now, then this one, both with this
# checkout's Python engine, then this app with its own Swift engine
out=$RUNNER_TEMP/out; id=com.lucharo.voice2text; here=$PWD
git fetch -q --depth 1 origin $OLD && git worktree add -q --detach $RUNNER_TEMP/oldsrc $OLD
(cd $RUNNER_TEMP/oldsrc && uv run --frozen --python 3.13 v2t menubar build $RUNNER_TEMP/old/Voice2Text.app --identity - --engine $RUNNER_TEMP/prog); echo "SAY old app built $?"
uv tool install -q --python 3.13 .; echo "SAY engine installed $? "
xcrun swiftc trial/hold.swift -o $RUNNER_TEMP/hold
brew install -q blackhole-2ch switchaudio-osx > /dev/null 2>&1; sudo killall coreaudiod; sleep 5
for t in input output system; do SwitchAudioSource -t $t -s "BlackHole 2ch"; done
say -o $RUNNER_TEMP/a.wav --data-format=LEI16@48000 "My kite is flying over the blue lake."
defaults write $id onboardingDone -bool true; cd $RUNNER_TEMP
state() { python3 -c "import json;d=json.load(open('$V2T_HOME/run/status.json'));print(d.get('state'),d.get('stt'),d.get('error') or d.get('warning') or '')" 2>/dev/null || echo none; }
try() {  # try <name> <app> <swift engine?>
  export V2T_HOME=$RUNNER_TEMP/home-$1; mkdir -p $V2T_HOME; printf '[hotkey]\nkey = "cmd_r"\n[cleanup]\nenabled = false\n' > $V2T_HOME/config.toml
  defaults write $id usesSwiftEngine -bool $3
  $2/Contents/MacOS/Voice2Text > $out/$1-app.log 2>&1 & pid=$!
  for i in $(seq 100); do case "$(state)" in idle*) break;; esac; sleep 3; done; echo "SAY $1 after $((i*3)) s: $(state)"
  for i in $(seq 100); do grep -qE "Speech model ready|loaded \(" $V2T_HOME/run/v2t.log && break; sleep 2; done; echo "SAY $1 model there after $((i*2)) s"
  open -a TextEdit; sleep 3
  for n in 1 2; do (sleep 0.7; afplay $RUNNER_TEMP/a.wav) & $RUNNER_TEMP/hold 4
    for i in $(seq 40); do [ "$(sqlite3 $V2T_HOME/history/history.sqlite "select count(*) from transcriptions" 2>/dev/null)" = $n ] && break; sleep 1; done; sleep 2; done
  sqlite3 $V2T_HOME/history/history.sqlite "select id, clean, app, device, outcome from transcriptions" | sed "s/^/SAY $1 wrote: /"
  osascript -e 'tell application "System Events" to tell process "Voice2Text" to click menu bar item 1 of menu bar 1' > /dev/null 2>&1 || osascript -e 'tell application "System Events" to tell process "Voice2Text" to click menu bar item 1 of menu bar 2' > /dev/null 2>&1
  sleep 2; screencapture -x $out/$1-menu.png; osascript -e 'tell application "System Events" to key code 53'
  osascript -e "tell application \"$2\" to quit"; for i in $(seq 20); do kill -0 $pid 2>/dev/null || break; sleep 1; done; sleep 4; echo "SAY $1 after quitting: $(state)"
  cp $V2T_HOME/run/v2t.log $out/$1-v2t.log; grep -iE "error|traceback|warn" $V2T_HOME/run/v2t.log | head -5 | sed "s/^/SAY $1 log: /"
}
try old $RUNNER_TEMP/old/Voice2Text.app false
try new $RUNNER_TEMP/new/Voice2Text.app false
try swift $RUNNER_TEMP/new/Voice2Text.app true
exit 0
