# is a key-up lost by the test's own tool, which exits right after it, or by v2t? A listener beside v2t's writes what arrives
out=$RUNNER_TEMP/out; mkdir -p $out; id=com.lucharo.voice2text; app=$RUNNER_TEMP/old/Voice2Text.app
uv tool install -q --python 3.13 .; mkdir $RUNNER_TEMP/old; curl -fsSL -o $RUNNER_TEMP/old.zip https://github.com/lucharo/voice2text/releases/download/v0.8.2/Voice2Text-0.8.2.zip; ditto -x -k $RUNNER_TEMP/old.zip $RUNNER_TEMP/old
xcrun swiftc trial/watch.swift -o $RUNNER_TEMP/watch
xcrun swiftc trial/hold.swift -o $RUNNER_TEMP/hold
brew install -q blackhole-2ch switchaudio-osx > /dev/null 2>&1; sudo killall coreaudiod; sleep 5
for t in input output system; do SwitchAudioSource -t $t -s "BlackHole 2ch"; done
say -o $RUNNER_TEMP/a.wav --data-format=LEI16@48000 "My kite is flying over the blue lake."
defaults write $id onboardingDone -bool true; cd $RUNNER_TEMP
state() { python3 -c "import json;print(json.load(open('$V2T_HOME/run/status.json')).get('state'))" 2>/dev/null || echo none; }

$RUNNER_TEMP/watch > $out/keys.log & sleep 2; cat $out/keys.log
load() { for i in $(seq 12); do yes > /dev/null & echo $!; done > $RUNNER_TEMP/load; }; calm() { kill $(cat $RUNNER_TEMP/load) 2>/dev/null; }
count() { a=$(wc -l < $out/keys.log); for i in $(seq 80); do $RUNNER_TEMP/hold 0.05 $2; done; sleep 2; tail -n +$((a+1)) $out/keys.log > $RUNNER_TEMP/part; echo "SAY $1: 80 presses, $(grep -c down $RUNNER_TEMP/part) downs and $(grep -c up $RUNNER_TEMP/part) ups arrived"; }
count "exits at once"; count "stays 0.3 s" 0.3; load; sleep 3; count "exits at once, busy"; count "stays 0.3 s, busy" 0.3; calm
export V2T_HOME=$RUNNER_TEMP/home; mkdir -p $V2T_HOME; printf '[hotkey]\nkey = "cmd_r"\n[cleanup]\nenabled = false\n' > $V2T_HOME/config.toml
$app/Contents/MacOS/Voice2Text > $out/app.log 2>&1 & 
for i in $(seq 100); do [ "$(state)" = idle ] && break; sleep 3; done; for i in $(seq 100); do grep -q "Speech model ready" $V2T_HOME/run/v2t.log && break; sleep 2; done; echo "SAY $(state), engine $($(uv tool dir)/voice2text/bin/python -c "import v2t;print(v2t.__version__)")"
open -a TextEdit; sleep 3; h=$V2T_HOME/history/history.sqlite
for n in $(seq 10); do [ $n = 6 ] && load; [ $n = 1 ] || [ $n -ge 6 ] && k=busy || k=calm
  a=$(wc -l < $out/keys.log); (sleep 0.7; afplay $RUNNER_TEMP/a.wav) & $RUNNER_TEMP/hold 4 0.3
  for i in $(seq 30); do [ "$(sqlite3 $h "select count(*) from transcriptions" 2>/dev/null)" = $n ] && break; sleep 1; done; sleep 1
  echo "SAY hold $n: arrived $(tail -n +$((a+1)) $out/keys.log | awk '{print $2}' | tr '\n' ' '), rows $(sqlite3 $h "select count(*) from transcriptions"), state $(state): $(sqlite3 $h "select clean from transcriptions order by id desc limit 1")"
done; calm; cp $V2T_HOME/run/v2t.log $out/; grep -iE "warn|error" $V2T_HOME/run/v2t.log | cut -c1-200 | head -5 | sed 's/^/SAY log: /'
osascript -e "tell application id \"$id\" to quit"; exit 0
