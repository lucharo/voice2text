#!/bin/bash
# One-off: the environments and models the transit-noise cells need, on a Mac with room.
# Run from the repo root. Idempotent: each step skips what is already there.
set -euo pipefail
export PATH="/opt/homebrew/bin:$HOME/.local/bin:$PATH"
ENVS="$HOME/.v2t/eval/grid-envs"
MODELS="$HOME/.v2t/eval/grid-models"
SCORE="kaldialign>=0.12 num2words regex"
mkdir -p "$ENVS" "$MODELS"

echo "== v2t venv (parakeet-v3)"
uv sync --python 3.12
VIRTUAL_ENV=.venv uv pip install $SCORE pyyaml soundfile

echo "== bark env"
[ -x "$ENVS/bark/bin/python" ] || uv venv --python 3.12 "$ENVS/bark"
VIRTUAL_ENV="$ENVS/bark" uv pip install mlx-audio==0.5.7 coremltools==9.0 constriction==0.5.0 soundfile soxr whisper-normalizer $SCORE

echo "== transformers env (Cohere Transcribe 2 Nano: its code is on transformers' main branch)"
[ -x "$ENVS/transformers/bin/python" ] || uv venv --python 3.12 "$ENVS/transformers"
VIRTUAL_ENV="$ENVS/transformers" uv pip install "transformers[torch,audio] @ git+https://github.com/huggingface/transformers" soundfile $SCORE

echo "== models"
hf download mlx-community/parakeet-tdt-0.6b-v3 >/dev/null
hf download CohereLabs/cohere-transcribe-2.0-nano >/dev/null
hf download ConwayResearch/Underdog-Bark-3.0 --local-dir "$MODELS/underdog-bark-3.0" >/dev/null
hf download ConwayResearch/Underdog-Bark-3.0-Pro --local-dir "$MODELS/underdog-bark-3.0-pro" >/dev/null
echo "== done"
