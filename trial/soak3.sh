# soak3.sh <order of engines> <dictations>: the change, 0.9.1's Swift engine and Python's, one after the other on one Mac
out=$RUNNER_TEMP/out; mkdir -p $out $RUNNER_TEMP/new $RUNNER_TEMP/old; here=$PWD
gh run download $GITHUB_RUN_ID -n app -D $RUNNER_TEMP/a && tar -xzf $RUNNER_TEMP/a/app.tgz -C $RUNNER_TEMP/new
gh run download 51851077255 -n fresh -D $RUNNER_TEMP/b && tar -xzf $RUNNER_TEMP/b/app.tgz -C $RUNNER_TEMP/old
uv tool install -q --python 3.13 voice2text==0.9.1; xcrun swiftc trial/hold.swift -o $RUNNER_TEMP/hold
brew install -q blackhole-2ch switchaudio-osx > /dev/null 2>&1; sudo killall coreaudiod; sleep 5
for t in input output system; do SwitchAudioSource -t $t -s "BlackHole 2ch"; done
say -o $RUNNER_TEMP/w.wav --data-format=LEI16@48000 "one two"; afplay $RUNNER_TEMP/w.wav; afplay $RUNNER_TEMP/w.wav  # the first sound of a new Mac comes late
python3 $here/trial/soak3.py $1 $2
