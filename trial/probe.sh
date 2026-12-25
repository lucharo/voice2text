out=$RUNNER_TEMP/out; mkdir -p $out; cd $RUNNER_TEMP; open -a Finder
for f in probe count watch; do xcrun swiftc $GITHUB_WORKSPACE/trial/$f.swift -o $f; done
try() { # try <name> <times> <linger ms>
  ./watch > $out/$1.log & w=$!; sleep 1; a=$(./count); for i in $(seq $2); do ./probe 0.03 $3; sleep 0.02; done; sleep 1
  echo "SAY $1: $2 presses; a listener got $(grep -c down $out/$1.log) downs, $(grep -c up $out/$1.log) ups; macOS counted $(($(./count)-a)) changes"; kill $w; }
./watch > $out/first.log & w=$!; sleep 1; a=$(./count); open -a TextEdit; sleep 3; ./probe 4 0; sleep 2  # as the runs that lost one
echo "SAY first: $(tail -n +2 $out/first.log | cut -d' ' -f1,2 | tr '\n' ' '); macOS counted $(($(./count)-a)) changes"; kill $w
try quits-at-once 200 0; try lingers 200 200
for i in $(seq $(sysctl -n hw.ncpu)); do (while :; do :; done) & done; try quits-at-once-busy 200 0; try lingers-busy 200 200; kill $(jobs -p); exit 0
