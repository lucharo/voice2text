# Benchmarks

Two tables, models-as-columns, **median of N runs per cell**:

- **Speech-to-text** — transcription time and real-time factor (RTF = audio length ÷ processing time; higher is faster). Inputs are generated on the fly with macOS `say`, so the benchmark is self-contained.
- **Text cleanup** — time-to-first-token and total time for MLX or Ollama cleanup models.

Absolute numbers reflect the machine they ran on. **Compare models within a file, not across machines** — that's the point of one file per host.

## Run it

```bash
just bench                 # both tables, default models
just bench --cleanup       # cleanup only (default models use MLX)
just bench --cleanup --cleanup-models ollama:qwen3:4b-instruct-2507-q4_K_M  # Ollama/Linux
just bench --stt           # STT only (needs Apple Silicon / MLX)
just bench --repeat 5      # more runs per cell
```

Override the model lists:

```bash
just bench --stt-models \
  parakeet:mlx-community/parakeet-tdt-0.6b-v3 \
  parakeet:mlx-community/parakeet-tdt-0.6b-v2 \
  whisper:mlx-community/whisper-large-v3-turbo

just bench --cleanup-models \
  mlx:mlx-community/Qwen3.5-0.8B-4bit \
  mlx:mlx-community/Qwen3.5-4B-4bit \
  ollama:qwen3:4b-instruct-2507-q4_K_M
```

Cleanup models are `engine:model` specs (`mlx:…` or `ollama:…`); a model that isn't
installed is marked `n/a` rather than aborting the run. Each run writes
`~/.v2t/benchmarks/results/<date>-<host>.md`; copy results into this directory when contributing
to the grid.

## Default models

| | model | notes |
|---|---|---|
| STT (default) | `FluidInference/parakeet-tdt-0.6b-v3-coreml` | backend `parakeet-coreml`: Parakeet v3 on the Neural Engine, 12 s pieces while you speak |
| STT (MLX) | `mlx-community/parakeet-tdt-0.6b-v3` | backend `parakeet`: the same model on MLX, multilingual (EN/ES/FR/DE…) |
| STT (alt) | `mlx-community/parakeet-tdt-0.6b-v2` | English-only, slightly higher EN accuracy |
| STT (fallback) | `mlx-community/whisper-large-v3-turbo` | the old default; best for rare languages/accents |
| cleanup (default) | `mlx:lucharo/v2t-cleanup-0.8B-4bit` | in-process; Qwen3.5 0.8B fine-tuned for the casual prompt, above the 2B on Voice Arena at about two thirds of its time (#253) |
| cleanup (previous default) | `mlx:mlx-community/Qwen3.5-2B-4bit` | 98% of words kept on real dictations |
| cleanup (older default) | `mlx:mlx-community/Qwen2.5-1.5B-Instruct-4bit` | 92% of words kept |
| cleanup (quality alt) | `mlx:mlx-community/Qwen3.5-4B-4bit` | non-thinking by default; better instruction following, ~2.3 GB |
| cleanup (ollama) | `ollama:qwen3:4b-instruct-2507-q4_K_M` | if you already run Ollama |

> **Use a non-thinking model.** Hybrid Qwen3 tags emit `<think>…</think>` blocks that
> add latency and pollute the output; Qwen2.5-Instruct, the `-instruct-2507` tags and the
> Qwen3.5 small models (non-thinking by default) don't. The mlx engine also renders the
> template with `enable_thinking=False`.
>
> The cleanup samples are deliberately different from the few-shot examples the prompt
> ships with, so the table never times a demonstration the model has already seen.

## Method

- Models loaded once, then each sample transcribed/cleaned `--repeat` times; the median is reported.
- STT inputs: short / medium / long clips synthesized with `say` and converted to 16 kHz mono with `afconvert` — no audio files to ship, fully reproducible.
- Cleanup inputs: three filler-laden raw transcriptions (see `v2t/bench.py`).
- TTFT comes from streaming generation (mlx-lm or the Ollama HTTP API) and timing the first token.

- These clips measure speed only. Accuracy comes from the ASR grid ([`utils/asr_grid`](../utils/asr_grid/README.md)); how to time fairly on a loaded Mac, and how to benchmark on an iPhone, are in [`internal/README.md`](../internal/README.md#benchmarks).

See `results/` for collected runs. Those files predate the Core ML speech default and the Qwen3.5 0.8B cleanup default, so neither default has a column there; `utils/cleanup_speed/bench_streaming.py` times the shipped cleanup on your own history, batch against cleaning while you speak.
