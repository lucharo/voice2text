# soak.sh <first engine> <dictations> <run with the app>
out=$RUNNER_TEMP/out; mkdir -p $out $RUNNER_TEMP/new; here=$PWD
gh run download $3 -n fresh -D $RUNNER_TEMP/dl && tar -xzf $RUNNER_TEMP/dl/app.tgz -C $RUNNER_TEMP/new; shasum -a 256 $RUNNER_TEMP/dl/app.tgz | sed 's/^/SAY /'
uv tool install -q --python 3.13 voice2text==0.9.1; echo "SAY engine $($(uv tool dir)/voice2text/bin/python -c 'import v2t;print(v2t.__version__)')"
xcrun swiftc trial/hold.swift -o $RUNNER_TEMP/hold
brew install -q blackhole-2ch switchaudio-osx > /dev/null 2>&1; sudo killall coreaudiod; sleep 5
for t in input output system; do SwitchAudioSource -t $t -s "BlackHole 2ch"; done
python3 $here/trial/soak.py $1 $2
