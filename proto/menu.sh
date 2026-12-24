out=$RUNNER_TEMP/out; mkdir -p $out; app=$RUNNER_TEMP/Voice2Text.app; id=com.lucharo.voice2text
case $1 in
check) xcrun swiftc -typecheck -parse-as-library -target arm64-apple-macos13.0 v2t/native/*.swift v2t/native/dictionary/*.swift > $out/check.log 2>&1; code=$?; grep -E 'error|warning' -A3 $out/check.log | head -80; exit $code;;
breaks) bash proto/breaks.sh $out; exit 0;;
tests) zsh tests/native/run.zsh > $out/tests.log 2>&1; code=$?; grep -E 'FAIL|error:|passed' $out/tests.log; tail -3 $out/tests.log; exit $code;;
esac
bash proto/breaks.sh $out & breaks=$!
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
saved() { echo "SAY $1: $(grep -A3 '\[audio\]' $V2T_HOME/config.toml | tr '\n' ' ')"; }
key 53; saved before; icon; shot 1-tiles; click Microphone; shot 2-Microphone; key 125; key 125; key 36; sleep 3; saved "picked the second row"
shot 2-after-pick; icon; shot 3-reopened; click Microphone; shot 3-Microphone; key 125; key 36; sleep 3; saved "back to the default"
printf '[hotkey]\nkey = "cmd_r"\n[cleanup]\nenabled = false\n[audio]\ndevice = "Desk Mic"\n' > $V2T_HOME/config.toml; sleep 4
key 53; icon; shot 4-missing; click Microphone; shot 4-missing-menu; key 53; key 53
kill -TERM $pid; tail -5 $out/app.log; tail -5 $V2T_HOME/run/v2t.log | sed 's/^/SAY log /'

wait $breaks
