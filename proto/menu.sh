out=$RUNNER_TEMP/out; mkdir -p $out; app=$RUNNER_TEMP/Voice2Text.app; id=com.lucharo.voice2text
case $1 in
check) xcrun swiftc -typecheck -parse-as-library -target arm64-apple-macos13.0 v2t/native/*.swift v2t/native/dictionary/*.swift > $out/check.log 2>&1; code=$?; grep -E 'error|warning' -A3 $out/check.log | head -80; exit $code;;
tests) zsh tests/native/run.zsh > $out/tests.log 2>&1; code=$?; grep -E 'FAIL|error:|passed' $out/tests.log; tail -3 $out/tests.log; exit $code;;
esac
uv run --frozen --python 3.13 v2t menubar build $app --identity -; echo "SAY build $?"
export V2T_HOME=$RUNNER_TEMP/v2t; mkdir -p $V2T_HOME; printf '[hotkey]\nkey = "cmd_r"\n[cleanup]\nenabled = false\n' > $V2T_HOME/config.toml
uv tool install -q --python 3.13 .; echo "SAY engine $?"
defaults write $id onboardingDone -bool true
phase() { python3 -c "import json;d=json.load(open('$V2T_HOME/run/status.json'));print(d.get('state'),d.get('stt'))" 2>/dev/null || echo none; }
$app/Contents/MacOS/Voice2Text > $out/app.log 2>&1 & pid=$!
for i in $(seq 60); do case "$(phase)" in idle*) break;; esac; sleep 3; done; echo "SAY after $((i*3)) s: $(phase)"
python3 - <<'P'
import datetime, os, sqlite3
con = sqlite3.connect(os.environ["V2T_HOME"] + "/history/history.sqlite")
ts = (datetime.datetime.now() - datetime.timedelta(minutes=2)).isoformat(timespec="seconds")
text = "Could we move the review to Thursday? I need one more day with the numbers before I share them."
names = {row[1] for row in con.execute("PRAGMA table_info(transcriptions)")}
row = {k: v for k, v in dict(ts=ts, raw=text, clean=text, app="Mail", model="parakeet", duration=6.0).items() if k in names}
con.execute(f"INSERT INTO transcriptions ({','.join(row)}) VALUES ({','.join('?' * len(row))})", list(row.values())); con.commit()
P
se() { timeout 20 osascript -e 'tell application "System Events" to tell process "Voice2Text"' "$@" -e 'end tell' 2>&1; }
timeout() { perl -e 'alarm shift; exec @ARGV' "$@"; }
icon() { se -e 'click menu bar item 1 of menu bar 1' > /dev/null; sleep 1.5; }
press() { se -e 'set found to missing value' -e 'repeat with e in (entire contents of window 1)' -e 'try' -e "if (description of e) starts with \"$1\" or (name of e) starts with \"$1\" then set found to contents of e" -e 'end try' -e 'end repeat' -e 'if found is missing value then return "no '"$1"'"' -e 'perform action "AXPress" of found' -e 'return "pressed '"$1"'"'; }
shot() { screencapture -x $out/$1.png; }
esc() { osascript -e 'tell application "System Events" to key code 53'; sleep 0.7; }
icon; shot 1-ready; se -e 'get {role, description, name} of entire contents of window 1' | head -c 3000; echo
for t in Speech Cleanup Pill More; do press $t & sleep 6; shot 2-$t; esc; se -e 'count windows' | sed "s/^/SAY windows after closing $t's menu: /"; done
esc; se -e 'count windows' | sed "s/^/SAY windows after Esc: /"
osascript -e 'tell application "System Events" to tell appearance preferences to set dark mode to true'; sleep 2
icon; shot 3-dark; esc
osascript -e 'tell application "System Events" to tell appearance preferences to set dark mode to false'; sleep 2
icon; se -e 'click checkbox 1 of window 1' ; sleep 6; echo "SAY after the switch: $(phase)"; shot 4-off; esc
icon; press History; sleep 3; shot 5-history
kill -TERM $pid; tail -5 $out/app.log; sips -g pixelWidth $out/1-ready.png
