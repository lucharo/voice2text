out=$RUNNER_TEMP/out; mkdir -p $out; app=$RUNNER_TEMP/Voice2Text.app; id=com.lucharo.voice2text
case $1 in
check) xcrun swiftc -typecheck -parse-as-library -target arm64-apple-macos13.0 v2t/native/*.swift v2t/native/dictionary/*.swift > $out/check.log 2>&1; code=$?; grep -E 'error|warning' -A3 $out/check.log | head -80; exit $code;;
breaks) bash proto/breaks.sh $out; exit 0;;
tests) zsh tests/native/run.zsh > $out/tests.log 2>&1; code=$?; grep -E 'FAIL|error:|passed' $out/tests.log; tail -3 $out/tests.log; exit $code;;
esac
# v2t itself with a stand-in for the engine alone, which needs Apple silicon; where `uv tool` would put it
tool=$HOME/.local/share/uv/tools/voice2text; py=$tool/bin/python
uv venv -q --python 3.13 $tool && uv pip install -q --python $py --no-deps . loguru "numpy<2.4"; echo "SAY engine $?"
cp proto/stand/app.py $(echo $tool/lib/python3.13/site-packages/v2t)/app.py
xcrun swiftc proto/stand/click.swift -o $RUNNER_TEMP/click; echo "SAY clicker $?"
cd $RUNNER_TEMP  # not the checkout, whose v2t would be imported instead
export V2T_HOME=$RUNNER_TEMP/v2t; mkdir -p $V2T_HOME/run; printf '[hotkey]\nkey = "cmd_r"\n[cleanup]\nenabled = false\n' > $V2T_HOME/config.toml
$py -m v2t menubar build $app --identity -; echo "SAY build $?"
defaults write $id onboardingDone -bool true
phase() { python3 -c "import json;d=json.load(open('$V2T_HOME/run/status.json'));print(d.get('state'),d.get('stt'))" 2>/dev/null || echo none; }
$app/Contents/MacOS/Voice2Text > $out/app.log 2>&1 & pid=$!
for i in $(seq 40); do case "$(phase)" in idle*) break;; esac; sleep 2; done; echo "SAY after $((i*2)) s: $(phase)"
$py - <<'P'
import datetime
from v2t import config
ts = (datetime.datetime.now(datetime.timezone.utc) - datetime.timedelta(minutes=4)).isoformat(timespec="seconds")
text = "Could we move the review to Thursday? I need one more day with the numbers before I share them."
con = config._history_db()
con.execute("INSERT INTO transcriptions (ts, raw, clean, app, device, audio_s, outcome) VALUES (?,?,?,?,?,?,?)",
            (ts, text, text, "Mail", "MacBook Pro Microphone", 6.0, "pasted"))
con.commit()
print("SAY row")
P
key() { osascript -e "tell application \"System Events\" to key code $1"; sleep 0.8; }
icon() { osascript -e 'tell application "System Events" to tell process "Voice2Text" to click menu bar item 1 of menu bar 1' > /dev/null 2>$out/icon.log || head -2 $out/icon.log | sed 's/^/SAY icon /'; sleep 1.5; }
click() { $RUNNER_TEMP/click "$1"; sleep ${2:-1.5}; }
shot() { screencapture -x $out/$1.png; }
stand() { printf '%s' "$1" > $V2T_HOME/run/stand.json; sleep 2.5; }
screencapture -x $out/0-desktop.png
icon; shot 1-ready
sample $pid 3 -file $out/sample.txt > /dev/null 2>&1; echo "SAY sampled $?"
if ! $RUNNER_TEMP/click Copy; then
  pgrep -P $pid | while read c; do ps -o pid=,etime=,comm= -p $c | sed 's/^/SAY child /'; done
  sleep 45; shot 1-after-a-minute; sample $pid 2 -file $out/sample2.txt > /dev/null 2>&1; echo "SAY still frozen? $($RUNNER_TEMP/click Copy)"
  exit 0
fi
key 53; icon
for t in Speech Cleanup Pill More; do click $t; shot 2-$t; key 53; key 53; icon; done
click Copy 0.6; shot 4-copied; echo "SAY copied: $(pbpaste)"; key 53
osascript -e 'tell application "System Events" to tell appearance preferences to set dark mode to true'; sleep 2
icon; shot 3-dark; click Speech; shot 3-dark-Speech; key 53; key 53
osascript -e 'tell application "System Events" to tell appearance preferences to set dark mode to false'; sleep 2
stand '{"state":"recording"}'; icon; shot 5-recording; key 53
stand '{"state":"error","error":"The speech model did not load: its files on this Mac are incomplete"}'; icon; shot 5-problem; key 53
stand '{"state":"transcribing"}'; icon; click Speech; shot 5-transcribing-Speech; key 53; key 53
stand '{"warning":"The microphone gave almost no sound"}'; icon; shot 6-notice; key 53
stand '{}'; icon; click Switch 5; echo "SAY switched off: $(phase)"; shot 5-off
echo "Parakeet v3's files on this Mac are incomplete" > $V2T_HOME/run/last-error; sleep 3; shot 5-could-not-start; rm -f $V2T_HOME/run/last-error; sleep 2
click Switch 6; echo "SAY switched on: $(phase)"; shot 5-on-again
click History 3; shot 7-history
kill -TERM $pid; tail -5 $out/app.log; tail -5 $V2T_HOME/run/v2t.log | sed 's/^/SAY log /'
