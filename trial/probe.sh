out=$RUNNER_TEMP/out; mkdir -p $out; open -a Finder; xcrun swiftc trial/probe.swift -o $RUNNER_TEMP/probe && $RUNNER_TEMP/probe | tee $out/probe.txt
