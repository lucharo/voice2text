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
cat > $RUNNER_TEMP/row.py <<'P'
import datetime
from v2t import config
ts = (datetime.datetime.now(datetime.timezone.utc) - datetime.timedelta(minutes=4)).isoformat(timespec="seconds")
text = "Could we move the review to Thursday? I need one more day with the numbers before I share them."
con = config._history_db()
con.execute("INSERT INTO transcriptions (ts, raw, clean, app, device, audio_s, outcome) VALUES (?,?,?,?,?,?,?)",
            (ts, text, text, "Mail", "MacBook Pro Microphone", 6.0, "pasted"))
con.commit()
P
uv run --frozen --python 3.13 python $RUNNER_TEMP/row.py; echo "SAY row $?"
cat > $RUNNER_TEMP/sharp.swift <<'Q'
import CoreGraphics
let d = CGMainDisplayID(), all = CGDisplayCopyAllDisplayModes(d, [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary) as! [CGDisplayMode]
print("SAY modes", all.map { "\($0.width)x\($0.height)@\($0.pixelWidth / max($0.width, 1))" }.joined(separator: " "))
if let m = all.filter({ $0.pixelWidth == 2 * $0.width && $0.width >= 800 }).min(by: { $0.width < $1.width }) {
    var c: CGDisplayConfigRef?; CGBeginDisplayConfiguration(&c); CGConfigureDisplayWithDisplayMode(c, d, m, nil)
    print("SAY sharp", m.width, CGCompleteDisplayConfiguration(c, .permanently).rawValue)
}
Q
xcrun swift $RUNNER_TEMP/sharp.swift; sleep 3
timeout() { perl -e 'alarm shift; exec @ARGV' "$@"; }
se() { timeout 25 osascript -e 'tell application "System Events" to tell process "Voice2Text"' "$@" -e 'end tell' 2>&1; }
icon() { se -e 'click menu bar item 1 of menu bar 1' > /dev/null; sleep 1.5; }
cat > $RUNNER_TEMP/press.scpt <<'A'
-- Clicks a control of the panel the way a person would: at its middle.
-- Buttons in the panel's order: copy, the four tiles, then History, Dictionary, Settings, More; the switch is the one checkbox.
on run argv
  set wanted to item 1 of argv
  set order to {"Copy the last", "Speech", "Cleanup", "Microphone", "Pill", "History", "Dictionary", "Settings", "More"}
  tell application "System Events" to tell process "Voice2Text"
    if wanted is "Voice2Text" then
      set e to first checkbox of (entire contents of window 1)
    else
      set n to 0
      repeat with i from 1 to count of order
        if item i of order is wanted then set n to i
      end repeat
      if n is 0 then return "SAY found no " & wanted
      set all to (every button of (entire contents of window 1))
      if (count of all) < n then return "SAY found no " & wanted & " among " & (count of all)
      set e to item n of all
    end if
    set {x, y} to position of e
    set {w, h} to size of e
    click at {x + w div 2, y + h div 2}
  end tell
  return "SAY pressed " & wanted & " at " & (x + w div 2) & "," & (y + h div 2)
end run
A
cat > $RUNNER_TEMP/tree.scpt <<'A'
set out to ""
tell application "System Events" to tell process "Voice2Text"
  repeat with e in (get entire contents of window 1)
    try
      set out to out & "SAY ax " & (role of e) & " | " & (value of attribute "AXDescription" of e) & " | " & (position of e as text) & linefeed
    end try
  end repeat
end tell
return out
A
press() { timeout 25 osascript $RUNNER_TEMP/press.scpt "$1" 2>&1; }
shot() { screencapture -x $out/$1.png; }
esc() { osascript -e 'tell application "System Events" to key code 53'; sleep 0.7; }
icon; shot 1-ready; timeout 25 osascript $RUNNER_TEMP/tree.scpt 2>&1 | head -40
esc; se -e 'count windows' | sed "s/^/SAY windows after Esc: /"
for t in Speech Cleanup Pill More; do
  icon; press $t & sleep 7; shot 2-$t; esc; se -e 'count windows' | sed "s/^/SAY windows after closing the menu of $t: /"; esc
done
osascript -e 'tell application "System Events" to tell appearance preferences to set dark mode to true'; sleep 2
icon; shot 3-dark; esc
osascript -e 'tell application "System Events" to tell appearance preferences to set dark mode to false'; sleep 2
icon; press "Copy the last"; shot 4-copied; echo "SAY copied: $(pbpaste)"; esc
icon; press Voice2Text; sleep 6; echo "SAY after the switch: $(phase)"; shot 5-off
echo "ModelError: Parakeet v3's files on this Mac are incomplete" > $V2T_HOME/run/last-error; sleep 3; shot 5-problem; /bin/rm -f $V2T_HOME/run/last-error; press Voice2Text; sleep 8; echo "SAY switched on: $(phase)"; esc
tccutil reset Accessibility $id; tccutil reset Microphone $id; sleep 3; icon; shot 6-notice; esc
icon; press History; sleep 3; shot 7-history
kill -TERM $pid; tail -5 $out/app.log; sips -g pixelWidth $out/1-ready.png | sed 's/^/SAY /'
