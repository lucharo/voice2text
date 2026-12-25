# the site's one-line install on a Mac that never had v2t: what a new person sees
lim() { perl -e 'alarm shift; exec @ARGV' "$@"; }
[ -n "$GITHUB_ACTIONS" ] || exit 1; out=$RUNNER_TEMP/out; mkdir -p $out; ls -d ~/.v2t /Applications/Voice2Text.app 2>&1 | sed 's/^/SAY before: /'; cd $RUNNER_TEMP
curl -fsSL https://v2t.luischav.es/install.sh | sh 2>&1 | grep -v '^ ' | tail -8 | sed 's/^/SAY install: /'
for s in 5 20 40; do sleep $((s-${p:-0})); p=$s; lim 20 screencapture -x $out/setup-$s.png
  echo "SAY after $s s: $(pgrep -x Voice2Text | wc -l | tr -d ' ') app(s), windows: $(lim 20 osascript -e 'tell application "System Events" to tell process "Voice2Text" to get name of windows' 2>&1 | head -1)"; done
lim 20 osascript -e 'tell application "System Events" to tell process "Voice2Text" to get value of static texts of window 1' 2>&1 | head -5 | sed 's/^/SAY text: /'; exit 0
