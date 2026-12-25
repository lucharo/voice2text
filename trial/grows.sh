# MenuPanelTests 40 times, saying where the icon, the screen and the panel were
[ -n "$GITHUB_ACTIONS" ] || exit 1; mkdir -p $RUNNER_TEMP/out
python3 - <<'P'
p='tests/native/MenuPanelTests.swift'; s=open(p).read()
where='(item.button?.window?.frame ?? .zero, NSScreen.main?.visibleFrame ?? .zero)'
s=s.replace('        let before = panel.frame\n','        let before = panel.frame, was = %s\n'%where,1)
s=s.replace('        check(panel.frame.maxY == before.maxY, "it grows downwards")\n','        print("SEE \\(panel.frame.maxY == before.maxY) panel \\(before) -> \\(panel.frame) icon \\(was) -> \\(%s)")\n'%where,1)
open(p,'w').write(s)
P
grep -c 'print("SEE' tests/native/MenuPanelTests.swift
xcrun swiftc -parse-as-library -target "$(uname -m)-apple-macos13.0" v2t/native/MenuPanel.swift tests/native/MenuPanelTests.swift -framework AppKit -framework SwiftUI -o $RUNNER_TEMP/t || exit 1
for i in $(seq 40); do perl -e 'alarm 20; exec @ARGV' $RUNNER_TEMP/t 2>&1 | grep -E "^SEE|FAIL" | sed 's/^/SAY /'; done | sort | uniq -c | sed 's/^ */SAY x/'; exit 0
