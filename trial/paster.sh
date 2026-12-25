[ -n "$GITHUB_ACTIONS" ] || exit 1; mkdir -p $RUNNER_TEMP/out
swift build --build-tests --package-path engine 2>&1 | tail -2 | sed 's/^/SAY /'
for i in $(seq 60); do perl -e 'alarm 60; exec @ARGV' swift test --skip-build --package-path engine --filter PasterTests > /tmp/$i.log 2>&1; r=$?; echo "exit=$r $(grep -hoE 'value not absent|recorded an issue at [A-Za-z.]+:[0-9]+|Test run with .* (passed|failed)' /tmp/$i.log | sort -u | tr '\n' ';')"; done | sort | uniq -c | sed 's/^ */SAY x/'; exit 0
