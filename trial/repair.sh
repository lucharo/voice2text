# the app from this commit on an engine held at 0.8.2: without uv, with a uv that fails, as a source checkout, then for real
lim() { perl -e 'alarm shift; exec @ARGV' "$@"; }
[ -n "$GITHUB_ACTIONS" ] || exit 1; out=$RUNNER_TEMP/out; mkdir -p $out; app=/Applications/Voice2Text.app; H=$HOME/.v2t; mkdir -p $H; printf '[hotkey]\nkey = "cmd_r"\n' > $H/config.toml
defaults write com.lucharo.voice2text onboardingDone -bool true; xcrun swiftc trial/click.swift -o $RUNNER_TEMP/click
uv tool install -q --python 3.13 voice2text==0.8.2 & uv run --frozen --python 3.13 v2t menubar build $app --identity - > $out/build.log 2>&1; echo "SAY built: $?"; wait
cd $RUNNER_TEMP  # out of the checkout, whose v2t folder Python would load instead
R=$(uv tool dir)/voice2text/uv-receipt.toml; cp $R $RUNNER_TEMP/held.toml; echo "SAY held: $(grep requirements $R)"; echo "SAY engine at first: $($(uv tool dir)/voice2text/bin/python -c "import v2t;print(v2t.__version__, v2t.__file__)")"; ls ~/.local/bin/uv /opt/homebrew/bin/uv /usr/local/bin/uv ~/.cargo/bin/uv 2>/dev/null | sed 's/^/SAY uv also at /'
engine() { $(uv tool dir)/voice2text/bin/python -c 'import v2t;print(v2t.__version__)'; }
state() { python3 -c "import json;print(json.load(open('$H/run/status.json')).get('state'))" 2>/dev/null; }
c() { $RUNNER_TEMP/click $1 $2; sleep 2; }
shot() { lim 20 screencapture -x $out/$1.png; }
begin() { rm -f $H/run/status.json; env PATH=$2 $app/Contents/MacOS/Voice2Text > /dev/null 2>&1 & for i in $(seq 40); do [ "$(state)" = idle ] && break; sleep 1; done; sleep 4; c 0.7708 0.0195; shot $1-1; }
end() { pkill -x Voice2Text; for i in $(seq 20); do h=$(lsof -t $H/run/v2t.lock 2>/dev/null); [ -z "$h" ] && ! pgrep -xq Voice2Text && break; [ $i -gt 5 ] && [ -n "$h" ] && kill -9 $h; sleep 1; done; echo "SAY $1 ended after $i s, lock held by: $(lsof -t $H/run/v2t.lock 2>/dev/null | wc -l | tr -d " ")"; grep -aE "updating|update |Nothing to|restart req" $H/run/v2t.log | cut -c1-330 | sed "s/^/SAY $1 log: /"; : > $H/run/v2t.log; }
sys=/usr/bin:/bin:/usr/sbin:/sbin; bad=$RUNNER_TEMP/bad; mkdir -p $bad; printf '#!/bin/sh\necho no network; exit 2\n' > $bad/uv; chmod +x $bad/uv
begin nouv $sys; echo x | pbcopy; c 0.77 0.171; shot nouv-2; echo "SAY nouv copied: $(pbpaste)"; end nouv
begin fails $bad:$sys; c 0.77 0.171; sleep 6; c 0.7708 0.0195; shot fails-2; echo x | pbcopy; c 0.77 0.171; shot fails-3; echo "SAY fails copied: $(pbpaste)"; end fails
sed -i '' 's/specifier = "==0.8.2"/editable = "\/src"/' $R; begin source $PATH; end source; cp $RUNNER_TEMP/held.toml $R; echo "SAY engine before: $(engine)"
begin real $PATH; c 0.77 0.171; for i in $(seq 60); do grep -aqE "update (done|failed)" $H/run/v2t.log && break; sleep 1; done; sleep 3; echo "SAY engine after: $(engine), $(grep requirements $R)"
for i in $(seq 40); do [ "$(state)" = idle ] && break; sleep 1; done; sleep 3; pgrep -x Voice2Text > /dev/null && echo "SAY app still runs, engine $(state)"; c 0.7708 0.0195; shot real-2; c 0.7708 0.0195; c 0.7708 0.0195; shot real-3; end real; exit 0
