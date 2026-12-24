# each test run alone against the panel with one fix taken out, all at once
out=$1; f=v2t/native/MenuPanel.swift
one() {
  mkdir -p $out/$1
  python3 -c 'import sys; p,q,a,b=sys.argv[1:]; s=open(p).read(); assert s.count(a)==1, a; open(q,"w").write(s.replace(a,b))' $f $out/$1/MenuPanel.swift "$2" "$3" &&
  xcrun swiftc -parse-as-library -target x86_64-apple-macos13.0 $out/$1/MenuPanel.swift tests/native/MenuPanelTests.swift -framework AppKit -framework SwiftUI -o $out/$1/t &&
  $out/$1/t 2>&1 | sed "s/^/SAY $1: /"
}
one untouched "canBecomeKey: Bool { takesKeyboard }" "canBecomeKey: Bool { takesKeyboard }" &
one keyboard "canBecomeKey: Bool { takesKeyboard }" "canBecomeKey: Bool { true }" &
one tall "min(size.height, screen.height - 8)" "size.height" &
one noscroll "scroll.hasVerticalScroller = height < size.height" "scroll.hasVerticalScroller = false" &
wait
