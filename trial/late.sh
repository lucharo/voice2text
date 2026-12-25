# MenuPanelTests with the resize-after-SwiftUI fix, the code before it, and the two position breaks, each with the
# test as it is and with content that arrives in the main queue's own turn (as engine news does)
[ -n "$GITHUB_ACTIONS" ] || exit 1; mkdir -p $RUNNER_TEMP/out; R=$RUNNER_TEMP
P=v2t/native/MenuPanel.swift; T=tests/native/MenuPanelTests.swift
sed 's/model.didTakeContent = {/model.didTakeContent = {}; _ = {/; s/^        model.content = content$/        model.content = content; if isOpen { DispatchQueue.main.async { [weak self] in self?.place() } }/' $P > $R/once.swift
sed 's/let opened = panel.isVisible/let opened = false/' $P > $R/old.swift
sed 's/let left = opened ? panel.frame.minX : /let left = /' $P > $R/nox.swift
for f in once old nox; do cmp -s $P $R/$f.swift && echo "SAY $f not broken"; done
cp $P $R/new.swift
python3 - <<'Q'
import os
s=open('tests/native/MenuPanelTests.swift').read(); a='        controller.show(content)\n        wait('
assert s.count(a)==3, s.count(a)
open(os.environ['RUNNER_TEMP']+'/queued.swift','w').write(s.replace(a,'        DispatchQueue.main.async { [content] in controller.show(content) }\n        wait('))
Q
cp $T $R/plain.swift
for p in new once old nox; do for t in plain queued; do
  (mkdir -p $R/$p-$t; cp $R/$t.swift $R/$p-$t/MenuPanelTests.swift; cp $R/$p.swift $R/$p-$t/MenuPanel.swift
   xcrun swiftc -parse-as-library -target "$(uname -m)-apple-macos13.0" $R/$p-$t/*.swift -framework AppKit -framework SwiftUI -o $R/$p-$t/t 2>&1 | grep error: | sed 's/^/SAY /') &
done; done; wait
run() { for i in $(seq $3); do perl -e 'alarm 30; exec @ARGV' $R/$1-$2/t 2>&1 | grep -E "FAIL|all menu panel" || echo "no answer"; done | sed -E 's/\(-?[0-9.]+, -?[0-9.]+, [0-9.]+, [0-9.]+\)/F/g' | sort | uniq -c | sed "s/^ */SAY $1 $2 x/"; }
run once queued 10; run new plain 60; run new queued 60; run once plain 20; run old plain 4; run nox plain 4; exit 0
