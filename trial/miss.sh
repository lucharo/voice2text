# the first dictation after a cold start, again and again: does the engine ever miss the hotkey's release?
out=$RUNNER_TEMP/out; mkdir -p $out; id=com.lucharo.voice2text; app=$RUNNER_TEMP/old/Voice2Text.app
if [ $1 = new ]; then uv tool install -q --python 3.13 .; else uv tool install -q --python 3.13 voice2text==0.8.2; fi; mkdir $RUNNER_TEMP/old; curl -fsSL -o $RUNNER_TEMP/old.zip https://github.com/lucharo/voice2text/releases/download/v0.8.2/Voice2Text-0.8.2.zip; ditto -x -k $RUNNER_TEMP/old.zip $RUNNER_TEMP/old
xcrun swiftc trial/watch.swift -o $RUNNER_TEMP/watch
xcrun swiftc trial/hold.swift -o $RUNNER_TEMP/hold; xcrun swiftc trial/count.swift -o $RUNNER_TEMP/count
brew install -q blackhole-2ch switchaudio-osx > /dev/null 2>&1; sudo killall coreaudiod; sleep 5
for t in input output system; do SwitchAudioSource -t $t -s "BlackHole 2ch"; done
say -o $RUNNER_TEMP/a.wav --data-format=LEI16@48000 "My kite is flying over the blue lake."
defaults write $id onboardingDone -bool true; cd $RUNNER_TEMP
state() { python3 -c "import json;print(json.load(open('$V2T_HOME/run/status.json')).get('state'))" 2>/dev/null || echo none; }

$RUNNER_TEMP/watch > $out/keys.log & sleep 2; cat $out/keys.log

echo "SAY engine $($(uv tool dir)/voice2text/bin/python -c "import v2t;print(v2t.__version__)")"; missed=0; tried=0
for n in $(seq 18); do
  export V2T_HOME=$RUNNER_TEMP/home$n; mkdir -p $V2T_HOME; printf '[hotkey]\nkey = "cmd_r"\n[cleanup]\nenabled = false\n' > $V2T_HOME/config.toml
  find ~/Library/Caches $(getconf DARWIN_USER_CACHE_DIR) -maxdepth 3 -name 'com.apple.e5rt*' -exec rm -rf {} + 2>/dev/null  # Core ML prepares it all again
  $app/Contents/MacOS/Voice2Text > /dev/null 2>&1 & pid=$!
  for i in $(seq 100); do [ "$(state)" = idle ] && break; sleep 1; done; for i in $(seq 200); do grep -qE "Speech model ready|parakeet-coreml ready" $V2T_HOME/run/v2t.log && break; sleep 0.5; done
  open -a TextEdit; sleep 3; a=$(wc -l < $out/keys.log); before=$($RUNNER_TEMP/count); (sleep 0.7; afplay $RUNNER_TEMP/a.wav) & $RUNNER_TEMP/hold 4; sleep 2; tried=$((tried+1))
  grep -q "did not tell" $V2T_HOME/run/v2t.log && { saved=$((saved+1)); echo "SAY $n the guard ended it: before [$before], now [$($RUNNER_TEMP/count)], witness $(tail -n +$((a+1)) $out/keys.log | tr '\n' ' '), $(grep "Stopped (" $V2T_HOME/run/v2t.log | grep -oE "Stopped.*")"; cp $V2T_HOME/run/v2t.log $out/saved-$n.log; }
  if ! grep -q "Stopped (" $V2T_HOME/run/v2t.log; then missed=$((missed+1)); echo "SAY $n MISSED: before [$before], now [$($RUNNER_TEMP/count)], witness $(tail -n +$((a+1)) $out/keys.log | tr '\n' ' '), state $(state)"; sleep 3; echo "SAY $n 3 s later: $(state)"; cp $V2T_HOME/run/v2t.log $out/missed-$n.log; fi
  kill $pid; for i in $(seq 20); do kill -0 $pid 2>/dev/null || break; sleep 0.5; done; pkill -f uv/tools/voice2text; osascript -e 'tell application "TextEdit" to quit saving no' > /dev/null 2>&1; sleep 1
  [ $n = 1 ] && cp $V2T_HOME/run/v2t.log $out/first.log
  grep -qc "instead of reading its cache" $V2T_HOME/run/v2t.log && cold=$((cold+1))
done
echo "SAY $1: $missed of $tried first dictations missed the release; the guard ended ${saved:-0}; $cold were cold"; exit 0
