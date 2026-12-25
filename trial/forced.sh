# a release that comes while the engine's key listener is off (the engine stands still for 5 s, so macOS turns it off), and
# holds that must not be cut short, on each engine
out=$RUNNER_TEMP/out; mkdir -p $out; id=com.lucharo.voice2text; app=$RUNNER_TEMP/old/Voice2Text.app
mkdir $RUNNER_TEMP/old; curl -fsSL -o $RUNNER_TEMP/old.zip https://github.com/lucharo/voice2text/releases/download/v0.8.2/Voice2Text-0.8.2.zip; ditto -x -k $RUNNER_TEMP/old.zip $RUNNER_TEMP/old
xcrun swiftc trial/keys.swift -o $RUNNER_TEMP/keys; brew install -q blackhole-2ch switchaudio-osx > /dev/null 2>&1; sudo killall coreaudiod; sleep 5
for t in input output system; do SwitchAudioSource -t $t -s "BlackHole 2ch"; done
defaults write $id onboardingDone -bool true
state() { python3 -c "import json;print(json.load(open('$V2T_HOME/run/status.json')).get('state'))" 2>/dev/null || echo none; }
stops() { grep -c "Stopped (" $V2T_HOME/run/v2t.log; }
last() { grep "Stopped (" $V2T_HOME/run/v2t.log | tail -1 | grep -oE "Stopped \([0-9.]+s\)"; }
rest() { for i in $(seq 30); do case "$(state)" in idle|error) break;; esac; sleep 1; done; sleep 1; }
for e in guard main 0.8.2; do
  case $e in guard) from=.;; main) from=git+https://github.com/lucharo/voice2text@8cc4e45febd82fee021489bf8b996f56d0bad901;; *) from=voice2text==0.8.2;; esac
  uv tool install -q --force --reinstall --python 3.13 "$from" || { echo "SAY $e did not install"; continue; }
  for key in fn cmd_r alt_r; do
    export V2T_HOME=$RUNNER_TEMP/$e-$key; mkdir -p $V2T_HOME; printf '[hotkey]\nkey = "%s"\n[cleanup]\nenabled = false\n' $key > $V2T_HOME/config.toml
    $app/Contents/MacOS/Voice2Text > /dev/null 2>&1 & pid=$!
    for i in $(seq 200); do grep -q "coreml ready (" $V2T_HOME/run/v2t.log 2>/dev/null && break; sleep 1; done; sleep 8
    engine=$(pgrep -f "tools/voice2text/bin/python.*v2t" | head -1); open -a TextEdit; sleep 2
    if [ $e != 0.8.2 ]; then
      $RUNNER_TEMP/keys $key hold 8 beside; sleep 1; echo "SAY $e $key: held 8 s with typing beside it: $(last)"; rest
      $RUNNER_TEMP/keys $key hold 8; sleep 1; echo "SAY $e $key: held 8 s: $(last)"; rest
      n=$(stops); $RUNNER_TEMP/keys $key double; sleep 6; echo "SAY $e $key: hands-free after 6 s: $(state), $(($(stops)-n)) stops"; $RUNNER_TEMP/keys $key tap; sleep 1; echo "SAY $e $key: tapped again: $(last)"; rest
    fi
    for n in 1 2 3; do a=$(stops); $RUNNER_TEMP/keys $key hold 4 & sleep 2.5; kill -STOP $engine; sleep 5; kill -CONT $engine; sleep 2.5
      echo "SAY $e $key: release while it stood still, 2.5 s after it went on: $(state), $(($(stops)-a)) stops, $(last)"
      [ $(stops) = $a ] && { $RUNNER_TEMP/keys $key hold 1; sleep 1; }; rest; done
    grep -iE "listener|did not tell" $V2T_HOME/run/v2t.log | sed 's/.*| *//' | sort | uniq -c | cut -c1-170 | sed "s/^/SAY $e $key log: /"
    cp $V2T_HOME/run/v2t.log $out/$e-$key.log; kill $pid; sleep 4; pkill -f uv/tools/voice2text; sleep 1
  done
done; exit 0
