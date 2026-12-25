# the trial app on its Swift engine: a release that comes while the engine stands still, and holds that must not be cut short
id=com.lucharo.voice2text; app=$RUNNER_TEMP/new/Voice2Text.app; xcrun swiftc trial/keys.swift -o $RUNNER_TEMP/keys
defaults write $id usesSwiftEngine -bool true
state() { python3 -c "import json;print(json.load(open('$V2T_HOME/run/status.json')).get('state'))" 2>/dev/null || echo none; }
rest() { for i in $(seq 30); do case "$(state)" in idle|error) break;; esac; sleep 1; done; sleep 1; }
for key in fn cmd_r; do
  export V2T_HOME=$RUNNER_TEMP/lost-$key; mkdir -p $V2T_HOME; printf '[hotkey]\nkey = "%s"\n[cleanup]\nenabled = false\n' $key > $V2T_HOME/config.toml
  $app/Contents/MacOS/Voice2Text > /dev/null 2>&1 & pid=$!
  for i in $(seq 200); do grep -q "loaded (" $V2T_HOME/run/v2t.log 2>/dev/null && break; sleep 1; done; sleep 3
  engine=$(pgrep -f "Voice2Text.app/Contents/MacOS/v2t" | head -1); open -a TextEdit; sleep 2; echo "SAY $key: Swift engine running: ${engine:+yes}"
  $RUNNER_TEMP/keys $key hold 6 beside & sleep 5.3; a=$(state); wait $!; sleep 1.2; echo "SAY $key held 6 s, typing beside it: at 5.3 s $a, after it $(state)"; rest
  $RUNNER_TEMP/keys $key hold 6 & sleep 5.3; a=$(state); wait $!; sleep 1.2; echo "SAY $key held 6 s: at 5.3 s $a, after it $(state)"; rest
  $RUNNER_TEMP/keys $key double; sleep 4; a=$(state); $RUNNER_TEMP/keys $key tap; sleep 1.2; echo "SAY $key hands-free: after 4 s $a, tapped again $(state)"; rest
  for n in 1 2 3; do $RUNNER_TEMP/keys $key hold 4 & sleep 2.5; a=$(state); kill -STOP $engine; sleep 5; kill -CONT $engine; sleep 2
    echo "SAY $key released while it stood still: before $a, 2 s after it went on $(state)"; [ "$(state)" = recording ] && { $RUNNER_TEMP/keys $key hold 1; sleep 1; }; rest; done
  cp $V2T_HOME/run/v2t.log $RUNNER_TEMP/out/lost-$key.log; kill $pid; sleep 4; pkill -f "Voice2Text.app/Contents/MacOS"; sleep 1
done; exit 0
