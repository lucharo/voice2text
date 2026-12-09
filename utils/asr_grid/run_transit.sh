#!/bin/bash
# Every transit-noise cell (#279), one at a time: the sets and their denoised copies, then
# each system on each set. Cells resume where they stopped, so a rerun only fills gaps.
# Run from the repo root after the environments in README.md's Run section exist.
set -euo pipefail
export PATH="/opt/homebrew/bin:$HOME/.local/bin:$PATH"
ENVS="$HOME/.v2t/eval/grid-envs"
G=utils/asr_grid/grid.py

uv run -q --script utils/asr_grid/fetch_transit.py
uv run -q --script utils/asr_grid/denoise_transit.py 2>&1 | grep -v -E 'INFO|UserWarning|AudioMetaData|not a git'
"$ENVS/bark/bin/python" $G prepare | grep transit

for set in transit-clean transit-20db transit-10db transit-5db transit-0db transit-minus5db transit-minus10db; do
  for s in "$set" "$set-dfn"; do
    .venv/bin/python $G run --system parakeet-v3-coreml --set "$s"
    "$ENVS/bark/bin/python" $G run --system bark-3.0-pro --set "$s"
    "$ENVS/transformers/bin/python" $G run --system cohere-transcribe-2-nano --set "$s"
  done
done
echo "== all cells done"
