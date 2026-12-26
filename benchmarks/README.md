# Benchmarks

For the Swift engine, run [`v2t bench`](https://v2t.luischav.es/reference/cli/#bench) on a Mac. It compares installed models on generated speech and fixed cleanup samples. It reports one load time per fresh process, peak physical footprint and median time per sample. macOS may have the files cached.

## Python research script (`just bench`)

Two tables, models-as-columns, **median of N runs per cell**, stamped with the machine's chip, core count, memory, start/end load, cold and warm load times, and peak memory:

- **Speech-to-text** — cold and warm load time, peak memory, transcription time and real-time factor (RTF = audio length ÷ processing time; higher is faster). Inputs are generated on the fly with macOS `say`, so the benchmark is self-contained.
- **Text cleanup** — cold and warm load time, peak memory, time-to-first-token and total time for MLX or Ollama cleanup models.

Absolute numbers reflect the machine they ran on. **Compare models within a file, not across machines** — that's the point of one file per host (`<date>-<chip>-<memory>GB.md`).

### Run it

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
  parakeet-coreml:FluidInference/parakeet-tdt-0.6b-v3-coreml \
  parakeet:mlx-community/parakeet-tdt-0.6b-v3 \
  parakeet:mlx-community/parakeet-tdt-0.6b-v2 \
  whisper:mlx-community/whisper-large-v3-turbo

just bench --cleanup-models \
  mlx:mlx-community/Qwen3.5-0.8B-4bit \
  mlx:mlx-community/Qwen3.5-2B-4bit \
  mlx:mlx-community/Qwen3.5-4B-4bit \
  ollama:qwen3:4b-instruct-2507-q4_K_M
```

Cleanup models are `engine:model` specs (`mlx:…` or `ollama:…`); a model that isn't
installed is marked `n/a` rather than aborting the run. Each model runs in its own fresh
subprocess so peak memory is uncontaminated (`--no-isolate` disables isolation;
`--no-cold-coreml` skips the isolated-cache Neural Engine compile probe). Each run writes
`~/.v2t/benchmarks/results/<date>-<chip>-<memory>GB.md`; copy results into this directory
when contributing to the grid.

### Default models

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

### Method

- Each model runs in its own fresh subprocess, warmed once, then each sample transcribed/cleaned `--repeat` times; the median is reported.
- **Hardware & state:** every result file records chip, core count, installed memory, OS/arch, and start/end 5-minute load, free memory and free disk.
- **Cold and warm load:** for Core ML (`parakeet-coreml`), cold load runs a fresh subprocess with an isolated empty `HOME`/`TMPDIR` cache directory so Core ML prepares the Neural Engine from scratch without touching the model folder or the user's shared cache, and warm load is a fresh-process load from the warm cache. For MLX/Whisper/Ollama, cold load is fresh-process load plus the first-call compile/prefix-cache prefill, and warm load is a fresh-process load with caches warm (including Whisper's `ModelHolder` weight load and Ollama's server load call).
- **Peak memory:** max of MLX's peak Metal allocation (`mx.get_peak_memory()`) and the kernel's peak physical footprint (`ledger_phys_footprint_peak`), or Ollama's runner process memory for `ollama:`.
- STT inputs: short / medium / long clips synthesized with `say` and converted to 16 kHz mono with `afconvert` — no audio files to ship, fully reproducible.
- Cleanup inputs: three filler-laden raw transcriptions in [`utils/asr_grid/bench.py`](../utils/asr_grid/bench.py), formerly [`v2t/bench.py`](https://github.com/lucharo/voice2text/blob/v0.9.1/v2t/bench.py).
- TTFT comes from streaming generation (mlx-lm or the Ollama HTTP API) and timing the first token.

- These clips measure speed, load time and memory. Accuracy comes from the ASR grid ([`utils/asr_grid`](../utils/asr_grid/README.md)), which also records machine hardware, load time and peak memory per run; how to time fairly on a loaded Mac, and how to benchmark on an iPhone, are in [`internal/README.md`](../internal/README.md#benchmarks).

See `results/` for collected runs (`2026-12-13-Apple-M4-Pro-48GB.md` covers the current defaults; the earlier June/July 2026 files predate the Core ML speech default and Qwen3.5 0.8B cleanup default). `utils/cleanup_speed/bench_streaming.py` times the shipped cleanup on your own history, batch against cleaning while you speak.
