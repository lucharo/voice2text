# why the open panel sometimes does not grow: what it knew each time it placed itself, and 5 s later
[ -n "$GITHUB_ACTIONS" ] || exit 1; mkdir -p $RUNNER_TEMP/out
python3 - <<'P'
p='v2t/native/MenuPanel.swift'; s=open(p).read()
s=s.replace('private lazy var host','lazy var host',1).replace('private func place()','func place()',1)
s=s.replace('        let opened = panel.isVisible\n','        let opened = panel.isVisible\n        trace.append("place open=\\(opened) fit=\\(size.height)")\n',1)
s=s.replace('final class MenuPanelController {\n','final class MenuPanelController {\n    var trace: [String] = []\n',1)
s=s.replace('        guard isOpen else { return }\n        isOpen = false\n','        guard isOpen else { return }\n        trace.append("close")\n        isOpen = false\n',1)
s=s.replace('private final class PanelHost','final class PanelHost',1)
open(p,'w').write(s)
p='tests/native/MenuPanelTests.swift'; s=open(p).read()
a='        wait("it makes room for another notice") { panel.frame.height > grown.height + 30 }\n'
assert s.count(a)==1
s=s.replace(a,'''        let end = Date().addingTimeInterval(5)
        while panel.frame.height <= grown.height + 30, Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
        let grew = panel.frame.height > grown.height + 30
        print("SEE grew=\\(grew) open=\\(controller.isOpen) visible=\\(panel.isVisible) panel=\\(panel.frame.height) fits=\\(controller.host.fittingSize.height) trace=\\(controller.trace.joined(separator: "; "))")
        if !grew { controller.place(); print("SEE placed again: \\(panel.frame.height)"); exit(0) }
''')
s=s.replace('private final class PanelHost','final class PanelHost',1)
open(p,'w').write(s)
P
xcrun swiftc -parse-as-library -target "$(uname -m)-apple-macos13.0" v2t/native/MenuPanel.swift tests/native/MenuPanelTests.swift -framework AppKit -framework SwiftUI -o $RUNNER_TEMP/t || exit 1
for i in $(seq 40); do perl -e 'alarm 20; exec @ARGV' $RUNNER_TEMP/t 2>&1 | grep -E "^SEE|FAIL"; done | sort | uniq -c | sed 's/^ */SAY x/'; exit 0
