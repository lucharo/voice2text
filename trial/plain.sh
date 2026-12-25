# the one-line install typed in a real Terminal window: does the setup window open in front of it?
PLAIN=1
lim() { perl -e 'alarm shift; exec @ARGV' "$@"; }
[ -n "$GITHUB_ACTIONS" ] || exit 1; out=$RUNNER_TEMP/out; mkdir -p $out
[ "$PLAIN" ] && sed -i '' '/orderFrontRegardless()  \/\/ macOS may/d' v2t/native/AppWindow.swift; echo "SAY extra line: $(grep -c 'orderFrontRegardless()  // macOS may' v2t/native/AppWindow.swift)"
uv run --frozen --python 3.13 v2t menubar build $RUNNER_TEMP/new.app --identity - > $out/build.log 2>&1; echo "SAY built: $?"; cd $RUNNER_TEMP
# the site's installer, with the app from this commit in place of the released one
curl -fsSL https://v2t.luischav.es/install.sh | sed "s#^    open \"\$dest\"#    rm -rf \"\$dest\"; cp -R $RUNNER_TEMP/new.app \"\$dest\"; open \"\$dest\"#" > install.sh; echo "SAY swapped: $(grep -c 'new.app' install.sh)"
printf '#!/bin/sh\nsh %s/install.sh\necho done > %s/done\n' "$RUNNER_TEMP" "$RUNNER_TEMP" > install.command; chmod +x install.command
open -a Terminal install.command; sleep 6
lim 20 osascript -e 'tell application "System Events" to tell process "Terminal"' -e 'set position of window 1 to {200, 40}' -e 'set size of window 1 to {640, 560}' -e 'end tell' 2>&1 | sed 's/^/SAY moved: /'
lim 20 screencapture -x $out/term-0.png; for i in $(seq 240); do pgrep -xq Voice2Text && break; sleep 1; done; echo "SAY app up after $i s"
front() { lim 20 osascript -e 'tell application "System Events" to get name of first process whose frontmost is true' 2>&1 | head -1; }
for s in 5 15; do sleep $((s-${p:-0})); p=$s; lim 20 screencapture -x $out/term-$s.png; echo "SAY after $s s: in front is $(front)"; done; ls done | sed 's/^/SAY install finished: /'; exit 0
