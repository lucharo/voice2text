# the 0.9.0 app on an engine held at 0.8.2: what its new controls do
lim() { perl -e 'alarm shift; exec @ARGV' "$@"; }
[ -n "$GITHUB_ACTIONS" ] || exit 1; out=$RUNNER_TEMP/out; mkdir -p $out; cd $RUNNER_TEMP; app=/Applications/Voice2Text.app; H=$HOME/.v2t; mkdir -p $H
rel=https://github.com/lucharo/voice2text/releases/download; defaults write com.lucharo.voice2text onboardingDone -bool true
curl -fsSL -o a.zip $rel/v0.9.0/Voice2Text-0.9.0.zip & uv tool install -q --python 3.13 voice2text==0.8.2 & wait; ditto -x -k a.zip /Applications; xattr -dr com.apple.quarantine $app
v=$(uv tool dir)/voice2text/bin/v2t; echo "SAY engine $($(dirname $v)/python -c 'import v2t;print(v2t.__version__)')"
for s in "audio.device BuiltIn" "wake.enabled true" "hotkey.key cmd+u"; do $v config --json -- set $s > o.txt 2>&1; echo "SAY set $s: exit $?, $(tail -1 o.txt | cut -c1-200)"; done
$app/Contents/MacOS/Voice2Text > /dev/null 2>&1 &
for i in $(seq 40); do python3 -c "import json;print(json.load(open('$H/run/status.json')).get('state'))" 2>/dev/null | grep -q idle && break; sleep 2; done; echo "SAY ready after $((i*2)) s"
offer() { $v update --json --app $app --app-version 0.9.0 | python3 -c 'import json,sys;d=json.load(sys.stdin);print(d["update"],d["engine_version"],d["latest"],d["restart"],[c[2:] for c in d["commands"]])'; }
echo "SAY offers: $(offer)"
ui() { lim 60 osascript - "$@" <<'A' 2>&1
on run a
  tell application "System Events" to tell process "Voice2Text"
    set n to 0
    repeat with e in (entire contents of window 1)
      try
        set r to role of e
        set t to ""
        try
          set t to t & "|" & (name of e as text)
        end try
        try
          set t to t & "|" & (description of e as text)
        end try
        if r is not "AXStaticText" then
          try
            set t to t & "|" & (value of e as text)
          end try
        else
          set t to t & "|" & (value of e as text)
        end if
        if item 1 of a is "list" then
          log r & t
        else if r is item 2 of a and (t contains item 3 of a) then
          if item 1 of a is "click" then
            click e
          else
            set value of e to item 4 of a
          end if
          return "did " & r & t
        end if
      end try
    end repeat
    return "end"
  end tell
end run
A
}
open $app; sleep 4; lim 20 screencapture -x $out/1-window.png; ui list > $out/1-list.txt; grep -iE "AXCheckBox|AXPopUp|Microphone|phrase|Shortcut" $out/1-list.txt | cut -c1-160 | head -20 | sed 's/^/SAY sees: /'
echo "SAY phrase: $(ui click AXCheckBox phrase | tail -1)"; sleep 3; lim 20 screencapture -x $out/2-phrase.png
echo "SAY shortcut: $(ui click AXButton 'Custom Shortcut' | tail -1)"; sleep 2; echo "SAY type: $(ui set AXTextField shortcut cmd+u | tail -1)"; sleep 1; echo "SAY save: $(ui click AXButton Save | tail -1)"; sleep 3
lim 20 screencapture -x $out/3-shortcut.png; ui list | grep -i "AXStaticText" | grep -iE "hotkey|choose|invalid" | cut -c1-240 | sed 's/^/SAY says: /'
ui click AXButton Cancel > /dev/null; lim 20 osascript -e 'tell application "System Events" to tell process "Voice2Text" to click menu bar item 1 of menu bar 2' > /dev/null 2>&1; sleep 3; lim 20 screencapture -x $out/4-menu.png
grep -E "refused|updat" $H/run/v2t.log | cut -c1-260 | sed 's/^/SAY log: /'; cp $H/run/v2t.log $out/; cp $H/config.toml $out/ 2>/dev/null; pgrep -x Voice2Text > /dev/null && echo "SAY still running"; exit 0
