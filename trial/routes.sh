# routes.sh <fresh|direct|cask|uv>: how a Mac gets to 0.10.0, from what is published of 0.9.1 and the build job's files
[ -n "$GITHUB_ACTIONS" ] || exit 1
lim() { perl -e 'alarm shift; exec @ARGV' "$@"; }
new=0.10.0 was=0.9.1; out=$RUNNER_TEMP/out; mkdir -p $out; id=com.lucharo.voice2text; app=/Applications/Voice2Text.app; base=http://127.0.0.1:8099
rel=https://github.com/lucharo/voice2text/releases/download; repo=$PWD; H=$HOME/.v2t; L=$HOME/.local/bin
xcrun swiftc trial/hold.swift -o $RUNNER_TEMP/hold; xcrun swiftc trial/click.swift -o $RUNNER_TEMP/click
brew install -q blackhole-2ch switchaudio-osx > /dev/null 2>&1; sudo killall coreaudiod; sleep 5
for t in input output system; do SwitchAudioSource -t $t -s "BlackHole 2ch"; done
say -o $RUNNER_TEMP/a.wav --data-format=LEI16@48000 "My kite is flying over the blue lake."
defaults write $id onboardingDone -bool true
# the releases to come, on this Mac: GitHub's file, GitHub's and PyPI's word for the newest, and PyPI's package
S=$RUNNER_TEMP/site; gh run download ${APP_RUN:-$GITHUB_RUN_ID} -n app -D $RUNNER_TEMP/a; mkdir -p $S/download/v$new $S/simple/voice2text $S/pypi/voice2text
cp $RUNNER_TEMP/a/*.zip $S/download/v$new/; cp $RUNNER_TEMP/a/*.whl $S/simple/voice2text/; w=$(basename $S/simple/voice2text/*.whl)
echo "<a href=\"$w\">$w</a>" > $S/simple/voice2text/index.html; echo "{\"tag_name\":\"v$new\"}" > $S/latest.json; echo "{\"info\":{\"version\":\"$new\"}}" > $S/pypi/voice2text/json
python3 -m http.server 8099 --bind 127.0.0.1 -d $S > $out/server.log 2>&1 &
cd $RUNNER_TEMP
version() { /usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' $app/Contents/Info.plist 2>/dev/null || echo none; }
state() { python3 -c "import json;print(json.load(open('$H/run/status.json')).get('state'))" 2>/dev/null || echo none; }
says() { echo "SAY $1: app $(version), v2t in Terminal: $($L/v2t --version 2>&1 | head -1) ($(readlink $L/v2t || echo no link)), uv: $(uv tool list 2>/dev/null | grep voice2text), holds: $(ls $app/Contents/MacOS 2>/dev/null | tr '\n' ' ')"; }
shot() { lim 20 screencapture -x $out/$1.png; }
quit() { lim 30 osascript -e "tell application id \"$id\" to quit" > /dev/null 2>&1; for i in $(seq 30); do pgrep -x Voice2Text > /dev/null || break; sleep 1; done; sleep 3; cp $H/run/v2t.log $out/$1-v2t.log; }
begin() { rm -rf $H; mkdir -p $H; printf '[hotkey]\nkey = "cmd_r"\n[cleanup]\nenabled = false\n' > $H/config.toml; }
launch() {  # started from here it has the permissions this Mac gives its scripts
  n=$(grep -c "Speech model ready\|loaded (" $H/run/v2t.log 2>/dev/null); rm -f $H/run/status.json; $app/Contents/MacOS/Voice2Text > /dev/null 2>&1 &
  for i in $(seq 120); do [ "$(state)" = idle ] && [ "$(grep -c "Speech model ready\|loaded (" $H/run/v2t.log 2>/dev/null)" -gt ${n:-0} ] && break; sleep 2; done; sleep 4
  echo "SAY $1: $(state) after $((i*2)) s, run by $(ps -o comm= -p $(lsof -t $H/run/v2t.lock 2>/dev/null | head -1) 2>/dev/null)"; shot $1; }
rows() { sqlite3 $H/history/history.sqlite "select count(*) from transcriptions" 2>/dev/null || echo 0; }
dictate() {
  open -a TextEdit; sleep 3; old=$(rows); (sleep 0.7; afplay $RUNNER_TEMP/a.wav) & $RUNNER_TEMP/hold 6
  for i in $(seq 40); do [ "$(rows)" -gt $old ] && break; sleep 1; done; sleep 2
  sqlite3 $H/history/history.sqlite "select id, clean, app, outcome from transcriptions order by id desc limit 1" | sed "s/^/SAY $1 wrote: /"; }
keep() {  # what an update must leave as it was
  python3 - $H <<'P'
import hashlib,sqlite3,sys,pathlib
h=pathlib.Path(sys.argv[1]); sha=lambda p: hashlib.sha256(p.read_bytes()).hexdigest()[:10] if p.exists() else "none"
rows=[list(r) for r in sqlite3.connect(h/"history/history.sqlite").execute("select id,ts,raw,clean from transcriptions where id<=2 order by id")]
print("config",sha(h/"config.toml"),"dictionary",sha(h/"dictionary.txt"),"first dictations",hashlib.sha256(repr(rows).encode()).hexdigest()[:10],len(rows),
  "speech model files",sum(1 for p in (pathlib.Path.home()/"Library/Application Support/FluidAudio").rglob("*") if p.is_file()),"in hub",sum(1 for p in (pathlib.Path.home()/".cache/huggingface/hub").rglob("*") if p.is_symlink()))
P
}
old() {  # 0.9.1's engine as people have it, its app from $1, two dictations, a dictionary, and then the news of 0.10.0
  env -u UV_INDEX uv tool install -q --python 3.13 voice2text; py=$(uv tool dir)/voice2text; says before
  launch $1-was; dictate $1-was; dictate $1-was; $L/v2t dictionary add "Fluide" > /dev/null; keep > keep1; quit $1-was
  sed -i '' "s|https://pypi.org/pypi/voice2text/json|$base/pypi/voice2text/json|" $py/lib/python3.13/site-packages/v2t/update.py; rm -f $H/run/update-check.*; rm -rf $py/lib/python3.13/site-packages/v2t/__pycache__
  export UV_INDEX=$base/simple; launchctl setenv UV_INDEX $UV_INDEX; }
click() { $RUNNER_TEMP/click $1 $2; sleep 2; }
update() {  # clicks "Version 0.10.0 available" in the running 0.9.1's own menu, and waits for the new app
  launch $1-news; sleep 15; click 0.7708 0.0195; shot $1-offer; click 0.77 0.171; sleep 1; shot $1-clicked
  for i in $(seq 120); do [ "$(version)" = $new ] && pgrep -x Voice2Text > /dev/null && break; sleep 2; done; sleep 12
  echo "SAY $1: $(pgrep -x Voice2Text | wc -l | tr -d ' ') running after $((i*2)) s"; shot $1-after; says $1
  grep -aiE "updat|relaunch|failed|v2t $new" $H/run/v2t.log | cut -c1-300 | tail -12 | sed "s/^/SAY $1 log: /"
  keep > keep2; cmp -s keep1 keep2 && echo "SAY $1: kept: $(cat keep2)" || { echo "SAY $1 CHANGED: $(cat keep1)"; echo "SAY $1 TO: $(cat keep2)"; }
  quit $1; }
after() { launch $1-new; dictate $1-new; $L/v2t dictionary show | sed "s/^/SAY $1 dictionary: /"; $L/v2t status 2>&1 | head -4 | sed "s/^/SAY $1 status: /"; quit $1-new; }
back() {  # to 0.9.1 by the docs' steps
  unset UV_INDEX; launchctl unsetenv UV_INDEX; rm -rf $app; curl -fsSL -o old.zip $rel/v$was/Voice2Text-$was.zip; ditto -x -k old.zip /Applications; uv tool install -q --force --python 3.13 voice2text==$was
  says $1-back; keep > keep3; launch $1-back; dictate $1-back; echo "SAY $1-back: kept: $(cat keep3)"; quit $1-back; }
case $1 in
fresh)
  begin; sed "s|https://github.com/\${REPO}/releases/download|$base/download|; s|^TEAM_ID=.*|TEAM_ID=\"not set\"|" $repo/docs/public/install.sh > install.sh
  V2T_INSTALL_VERSION=$new V2T_INSTALL_NO_OPEN=1 sh install.sh 2>&1 | tail -6 | sed 's/^/SAY fresh: /'; mv $L/v2t $L/v2t.was 2>/dev/null
  launch fresh; says fresh; dictate fresh; afconvert -f WAVE -d LEI16@16000 -c 1 a.wav b.wav
  echo "SAY fresh transcribe through the link: $($L/v2t transcribe b.wav 2>/dev/null | tail -1)"; $L/v2t agents 2>&1 | head -3 | sed 's/^/SAY agents: /'
  sudo ln -s $app/Contents/MacOS/v2t /opt/homebrew/bin/v2t-linked; echo "SAY second link: $(/opt/homebrew/bin/v2t-linked --version)"; quit fresh ;;
direct)
  begin; curl -fsSL -o old.zip $rel/v$was/Voice2Text-$was.zip; ditto -x -k old.zip /Applications; old direct; update direct; after direct; back direct ;;
cask)
  begin; brew tap lucharo/voice2text https://github.com/lucharo/voice2text.git > /dev/null 2>&1; tap=$(brew --repo lucharo/voice2text)
  brew trust --tap lucharo/voice2text > /dev/null 2>&1; brew trust --cask lucharo/voice2text/voice2text > /dev/null 2>&1; export HOMEBREW_NO_AUTO_UPDATE=1
  brew install -q --cask voice2text 2>&1 | tail -2; old cask
  sha=$(shasum -a 256 $S/download/v$new/*.zip | cut -d' ' -f1)
  sed "s|version \".*\"|version \"$new\"|; s|sha256 \".*\"|sha256 \"$sha\"|; s|https://github.com/lucharo/voice2text/releases|$base|" $repo/Casks/voice2text.rb > $tap/Casks/voice2text.rb; grep -E "url|version|binary" $tap/Casks/voice2text.rb | sed 's/^/SAY cask: /'
  launchctl setenv HOMEBREW_NO_AUTO_UPDATE 1; update cask; ls -l /opt/homebrew/bin/v2t | sed 's/^/SAY brew link: /'; echo "SAY brew link says $(/opt/homebrew/bin/v2t --version)"; after cask
  echo "SAY brew uninstall: $(brew uninstall --cask voice2text 2>&1 | tail -1); left: $(ls $app 2>&1 | head -1)" ;;
uv)
  # without the app: 0.9.1 to 0.10.0, then new; and a Mac that has only the package
  begin; env -u UV_INDEX uv tool install -q --python 3.13 voice2text; says uv-was; export UV_INDEX=$base/simple; uv tool upgrade voice2text 2>&1 | tail -3 | sed 's/^/SAY uv upgrade: /'; says uv
  afconvert -f WAVE -d LEI16@16000 -c 1 a.wav b.wav; echo "SAY uv transcribe: $($L/v2t transcribe b.wav 2>$out/uv-err.log | tail -1)"; $L/v2t --help | head -40 > $out/help.txt; $L/v2t update 2>&1 | sed 's/^/SAY uv update: /'
  $L/v2t > $out/uv-engine.log 2>&1 & for i in $(seq 60); do [ "$(state)" = idle ] && break; sleep 2; done; echo "SAY uv engine without an app: $(state) after $((i*2)) s"; $L/v2t stop 2>&1 | sed 's/^/SAY uv stop: /'
  uv tool uninstall -q voice2text; uv tool install voice2text 2>&1 | tail -2 | sed 's/^/SAY uv install: /'; says uv-new
  # an engine held at 0.9.1 by the version it was installed at stays, and says so
  unset UV_INDEX; uv tool install -q --force --python 3.13 voice2text==$was; export UV_INDEX=$base/simple; uv tool upgrade voice2text 2>&1 | tail -2 | sed 's/^/SAY uv held: /'; uv tool install --upgrade voice2text 2>&1 | tail -1 | sed 's/^/SAY uv held, installed again: /'; says uv-held ;;
esac; exit 0
