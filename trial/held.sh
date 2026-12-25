out=$RUNNER_TEMP/out; mkdir -p $out; git fetch -q --depth 1 origin 8cc4e45febd82fee021489bf8b996f56d0bad901 v0.8.2 2>/dev/null || { git fetch -q --depth 1 origin 8cc4e45febd82fee021489bf8b996f56d0bad901; git fetch -q --depth 1 origin tag v0.8.2; }
mkdir $RUNNER_TEMP/main $RUNNER_TEMP/was; git archive 8cc4e45febd82fee021489bf8b996f56d0bad901 v2t | tar x -C $RUNNER_TEMP/main; git fetch -q --depth 1 origin tag v0.8.2; git archive v0.8.2 v2t | tar x -C $RUNNER_TEMP/was
uv venv -q --python 3.13 $RUNNER_TEMP/venv; uv pip install -q --python $RUNNER_TEMP/venv/bin/python sounddevice 'numpy<2.4' scipy pynput pyobjc-framework-AVFoundation loguru
open -a TextEdit; sleep 2
for e in guard main was; do case $e in guard) d=$PWD;; *) d=$RUNNER_TEMP/$e;; esac
  for key in $KEYS; do [ $e$key = wasctrl+m ] && continue; V2T_HOME=$(mktemp -d) PYTHONPATH=$d $RUNNER_TEMP/venv/bin/python trial/held.py $e $key 2>&1 | grep -E "SAY|Error" | tee -a $out/held.txt; done; done; exit 0
