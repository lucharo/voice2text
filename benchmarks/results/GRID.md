# Cross-machine grid

The rollup view: rows = machines (with chip, core count and memory), columns = models.
Fill each cell by running `just bench` on that machine (it also writes a detailed
`<date>-<chip>-<memory>GB.md` file). Compare a column down the rows to see how a model
scales with hardware.

## Current defaults — load (cold / warm), peak memory & speed

_STT: `parakeet-coreml` (`FluidInference/parakeet-tdt-0.6b-v3-coreml`, medium clip ~10 s). Cleanup: median TTFT / total over 3 samples._

| machine | parakeet-coreml load (cold / warm) | parakeet-coreml peak | parakeet-coreml medium | Qwen3.5-0.8B load (cold / warm) | Qwen3.5-0.8B peak | Qwen3.5-0.8B median | Qwen3.5-2B load (cold / warm) | Qwen3.5-2B peak | Qwen3.5-2B median |
|---|--:|--:|--:|--:|--:|--:|--:|--:|--:|
| Apple M4 Pro · 14 cores · 48 GB | 15.5s / 0.57s | 0.14 GB¹ | 0.10s (98×) | 4.0s / 2.7s | 2.58 GB | 0.02 / 0.08s | 3.5s / 3.2s | 3.08 GB | 0.03 / 0.09s |
| Apple M1 Pro · 8 cores · 16 GB | _pending (#208)_ | _pending_ | _pending_ | _pending_ | _pending_ | _pending_ | _pending_ | _pending_ | _pending_ |

¹ Engine process physical footprint; Core ML's Neural Engine buffers in `aned` sit outside it.

_Detailed per-run numbers: [`2026-12-13-Apple-M4-Pro-48GB.md`](2026-12-13-Apple-M4-Pro-48GB.md) (defaults), [`2026-06-16-Apple-M1-Pro.md`](2026-06-16-Apple-M1-Pro.md) (historical MLX), [`2026-07-24-Apple-M1-Max.md`](2026-07-24-Apple-M1-Max.md) (historical MLX)._

## Historical MLX speech-to-text — transcription time on the medium clip (RTF)

_Pre-Core ML default runs (June/July 2026). Lower time / higher RTF is better. Needs Apple Silicon (MLX)._

| machine | parakeet-tdt-0.6b-v3 | parakeet-tdt-0.6b-v2 | whisper-large-v3-turbo |
|---|--:|--:|--:|
| Linux x86 (remote container) | n/a — no MLX | n/a — no MLX | n/a — no MLX |
| Apple M1 Pro · 8 cores · 16 GB (2026-06-16) | 0.29s (36×) | 0.27s (40×) | 1.61s (7×) |
| Apple M1 Max (2026-07-24) | 0.18s (57×) | 0.17s (61×) | 0.76s (14×) |

## Historical text cleanup — TTFT / total on the median sample

_Lower is better. mlx engine needs Apple Silicon; ollama engine needs Ollama._

| machine | mlx:Qwen3-4B-Instruct-2507-4bit | mlx:Qwen2.5-3B-Instruct-4bit (legacy) | mlx:Qwen2.5-1.5B-Instruct-4bit | ollama:qwen3:4b-instruct-2507 |
|---|--:|--:|--:|--:|
| Linux x86 (remote container) | n/a — no MLX | n/a — no MLX | n/a — no MLX | _todo²_ |
| Apple M1 Pro · 8 cores · 16 GB (2026-06-16) | 0.55 / 0.97s | 0.30 / 0.51s | _not run_ | _not run_ |
| Apple M1 Max (2026-07-24) | 0.28 / 0.50s | _not run_ | 0.12 / 0.19s | _not run_ |

² The default cleanup (mlx-lm) needs Apple Silicon. The remote Linux box can only
run the `ollama:` column, and only once Ollama is installed — CPU x86 timings
aren't representative of a Mac, so treat that cell as a sanity check, not a target.

## Transcript quality (accuracy)

Speed ≠ accuracy. The benchmark clips are macOS `say` (synthetic, clean), so all
three STT models score ~0–2% WER on them locally — a sanity check (they transcribe
correctly and punctuate/capitalise well), too easy to separate models.

For real-world accuracy, trust the [Open ASR Leaderboard](https://huggingface.co/spaces/hf-audio/open_asr_leaderboard),
which computes WER across 8 datasets with proper normalisation (more rigorous than
a quick local run):

| model | English avg WER | notes |
|---|--:|---|
| parakeet-tdt-0.6b-v2 | ~6.0% | English-only; topped the leaderboard |
| **parakeet-tdt-0.6b-v3** (default) | ~6.3% | multilingual; small English cost vs v2 |
| whisper-large-v3-turbo | ~7.5–8% | distilled large-v3, trades accuracy for speed |

So the default (**Parakeet v3**) is ~6.3% WER *and* the fastest here — the right
call. Switch to v2 (`model = "mlx-community/parakeet-tdt-0.6b-v2"`) for a hair more
English accuracy if you never need other languages. Cleanup can't recover missing
words, so STT WER is the accuracy that matters; punctuation/casing it fixes anyway.

---

**How to fill this in**

```bash
# on each Mac:
just bench                      # both tables -> ~/.v2t/benchmarks/results/<date>-<host>.md
# on a Linux box with Ollama:
just bench --cleanup --cleanup-models ollama:qwen3:4b-instruct-2507
```

Then copy the medium-clip / median-sample numbers from each per-host file into
the rows above.
