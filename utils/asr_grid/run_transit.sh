#!/bin/bash
# Every transit-noise cell (#279), one at a time: the DEMAND sets, their denoised copies and the
# London Underground sets, then each system on each set. Cells resume where they stopped, so a rerun only fills gaps.
# Run from the repo root after the environments in README.md's Run section exist.
set -euo pipefail
export PATH="/opt/homebrew/bin:$HOME/.local/bin:$PATH"
ENVS="$HOME/.v2t/eval/grid-envs"
G=utils/asr_grid/grid.py

uv run -q --script utils/asr_grid/fetch_transit.py
uv run -q --script utils/asr_grid/denoise_transit.py 2>&1 | grep -v -E 'INFO|UserWarning|AudioMetaData|not a git'
"$ENVS/bark/bin/python" $G prepare | grep -E 'transit|tube'

cells() {
  .venv/bin/python $G run --system parakeet-v3-coreml --set "$1"
  "$ENVS/bark/bin/python" $G run --system bark-3.0-pro --set "$1"
  "$ENVS/transformers/bin/python" $G run --system cohere-transcribe-2-nano --set "$1"
}
for level in clean 20db 10db 5db 0db minus5db minus10db; do
  cells "transit-$level"
  cells "transit-$level-dfn"
  [ "$level" = clean ] || cells "tube-$level"  # tube's clean speech is transit-clean
done
echo "== all cells done"
