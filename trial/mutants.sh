# the engine-version check: its test as it is, then with each line broken; and the whole app compiled
t() { xcrun swiftc -parse-as-library -target "$(uname -m)-apple-macos13.0" v2t/native/{EngineInstall,EngineProgram,Relaunch}.swift tests/native/EngineInstallTests.swift -framework ServiceManagement -o $RUNNER_TEMP/t$1 2> $RUNNER_TEMP/e$1 || { echo "SAY $1: does not compile: $(grep error: $RUNNER_TEMP/e$1 | head -2)"; return 2; }; $RUNNER_TEMP/t$1 > $RUNNER_TEMP/o$1 2>&1; r=$?; echo "SAY $1: exit $r $(grep FAIL $RUNNER_TEMP/o$1)"; return $r; }
f=v2t/native/EngineInstall.swift; mkdir -p $RUNNER_TEMP/out; cp $f $RUNNER_TEMP/keep; t clean || exit 1
m() { python3 - "$f" "$2" "$3" <<'P'
import sys; p,a,b=sys.argv[1:]; s=open(p).read(); assert s.count(a)==1,a; open(p,'w').write(s.replace(a,b))
P
t $1; cp $RUNNER_TEMP/keep $f; }
m older '!= .orderedAscending { return nil }' '== .orderedDescending { return nil }'
m brew 'step.contains("tool") && ' ''; m extras 'engine = name + extras' 'engine = name'; m free 'guard rest.allSatisfy({ ", ".contains($0) }) else { return nil }' ''
m always 'return nil
            }
        }
        return engine' 'engine = name
            }
        }
        return engine'; m added 'engine.map { added + [$0] }' 'engine.map { [$0] }'; m quote 'word.range(of: "^[A-Za-z0-9_./=:-]+$", options: .regularExpression) != nil' 'true'
m route 'info["engine_route"] as? String == "uv", ' ''; m offered 'info["update"] as? Bool == false,' 'true,'; m current 'version.compare(app, options: .numeric) == .orderedAscending else' 'true else'; m useless 'isHeld && step.contains("upgrade") ? nil : ' ''; m never 'isHeld && step.contains("upgrade") ? nil' 'isHeld ? nil'; m unheld 'isHeld && step.contains("upgrade") ? nil' 'step.contains("upgrade") ? nil'
m rest 'let end = receipt.range(of' 'let end = "".range(of'
xcrun swiftc -typecheck -parse-as-library -target "$(uname -m)-apple-macos13.0" v2t/native/*.swift v2t/native/dictionary/*.swift -framework AppKit -framework AVFoundation -framework ApplicationServices -framework Carbon -framework CloudKit -framework CoreAudio -framework Security -framework ServiceManagement -framework SwiftUI 2>&1 | grep error: | sed 's/^/SAY /'; echo "SAY whole app checked"
