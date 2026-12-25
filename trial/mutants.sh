# the engine-version check: its test as it is, then with each line broken; and the whole app compiled
t() { xcrun swiftc -parse-as-library -target "$(uname -m)-apple-macos13.0" v2t/native/{EngineInstall,EngineProgram,Relaunch}.swift tests/native/EngineInstallTests.swift -framework ServiceManagement -o $RUNNER_TEMP/t$1 2> $RUNNER_TEMP/e$1 || { echo "SAY $1: does not compile: $(grep error: $RUNNER_TEMP/e$1 | head -2)"; return 2; }; $RUNNER_TEMP/t$1 > $RUNNER_TEMP/o$1 2>&1; r=$?; echo "SAY $1: exit $r $(grep FAIL $RUNNER_TEMP/o$1)"; return $r; }
f=v2t/native/EngineInstall.swift; mkdir -p $RUNNER_TEMP/out; cp $f $RUNNER_TEMP/keep; t clean || exit 1
m() { python3 - "$f" "$2" "$3" <<'P'
import sys; p,a,b=sys.argv[1:]; s=open(p).read(); assert s.count(a)==1,a; open(p,'w').write(s.replace(a,b))
P
t $1; cp $RUNNER_TEMP/keep $f; }
m older '== .orderedAscending else' '== .orderedDescending else'; m plain ', options: .numeric' ''; m silent 'return "the new engine does not answer. In Terminal, run: \(command)"' 'return nil'
m brew 'step.contains("tool") && ' ''; m extras '$0.hasPrefix("voice2text")' '$0 == "voice2text"'
uv run --frozen --python 3.13 v2t menubar build $RUNNER_TEMP/new/Voice2Text.app --identity - > $RUNNER_TEMP/app.log 2>&1; echo "SAY app compiles: exit $?"; tail -3 $RUNNER_TEMP/app.log
