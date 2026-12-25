# MenuPanelTests 25 times with the fix, then 10 times with the panel code from before it
[ -n "$GITHUB_ACTIONS" ] || exit 1; mkdir -p $RUNNER_TEMP/out
b() { xcrun swiftc -parse-as-library -target "$(uname -m)-apple-macos13.0" $1 tests/native/MenuPanelTests.swift -framework AppKit -framework SwiftUI -o $RUNNER_TEMP/$2; }
sed -e 's/let opened = panel.isVisible/let opened = false/' v2t/native/MenuPanel.swift > $RUNNER_TEMP/old.swift; cmp -s v2t/native/MenuPanel.swift $RUNNER_TEMP/old.swift && echo "SAY not broken"
sed -e 's/let left = opened ? panel.frame.minX : /let left = /' v2t/native/MenuPanel.swift > $RUNNER_TEMP/nox.swift; cmp -s v2t/native/MenuPanel.swift $RUNNER_TEMP/nox.swift && echo "SAY not broken"
b v2t/native/MenuPanel.swift new & b $RUNNER_TEMP/old.swift old & b $RUNNER_TEMP/nox.swift nox & wait
run() { for i in $(seq $2); do perl -e 'alarm 30; exec @ARGV' $RUNNER_TEMP/$1 2>&1 | grep -E "FAIL|all menu panel|waited"; done | sed -E 's/\(-?[0-9.]+, -?[0-9.]+, [0-9.]+, [0-9.]+\)/F/g' | sort | uniq -c | sed "s/^ */SAY $1 x/"; }
run new 25; run old 8; run nox 8; exit 0
