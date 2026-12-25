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
xcrun swiftc trial/click.swift -o $RUNNER_TEMP/click 2>/dev/null || xcrun swiftc $GITHUB_WORKSPACE/trial/click.swift -o $RUNNER_TEMP/click; c() { $RUNNER_TEMP/click $1 $2; }
shot() { sleep 2; lim 20 screencapture -x $out/$1.png; }
keys() { lim 20 osascript -e "tell application \"System Events\" to $1"; }
open $app; sleep 4; shot 1-window; c 0.8046 0.4964; shot 2-phrase
c 0.7546 0.2441; shot 3-shortcut; keys 'keystroke "cmd+u"'; shot 4-typed; keys 'key code 36'; shot 5-saved; keys 'key code 53'; sleep 1
c 0.7708 0.0195; shot 6-menu
grep -E "refused|updat" $H/run/v2t.log | cut -c1-260 | sed 's/^/SAY log: /'; cp $H/run/v2t.log $out/; cp $H/config.toml $out/ 2>/dev/null; pgrep -x Voice2Text > /dev/null && echo "SAY still running"; exit 0
