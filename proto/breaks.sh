# the microphone rows' test against ModelMenu with one thing taken out, all at once
out=$1; f=v2t/native/ModelMenu.swift
one() {
  mkdir -p $out/$1
  python3 -c 'import sys; p,q,a,b=sys.argv[1:]; s=open(p).read(); assert s.count(a)==1, a; open(q,"w").write(s.replace(a,b))' $f $out/$1/ModelMenu.swift "$2" "$3" &&
  xcrun swiftc -parse-as-library -target x86_64-apple-macos13.0 v2t/native/InputAudio.swift $out/$1/ModelMenu.swift tests/native/InputAudioTests.swift -framework AppKit -framework CoreAudio -lsqlite3 -o $out/$1/t &&
  $out/$1/t 2>&1 | grep -E "FAIL|passed|failed|menu lists" | sed "s/^/SAY $1: /"
}
one untouched '"audio.device", $0.id' '"audio.device", $0.id' &
one title '"audio.device", $0.id' '"audio.device", $0.title' &
one tick '$0.id == selection' '$0.id == ""' &
wait
