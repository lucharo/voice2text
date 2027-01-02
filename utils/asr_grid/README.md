# ASR model grid

Maintainer-only. Not part of the `voice2text` package, not in the wheel or sdist. One question:
**is there a speech-to-text model, natively streaming or just newer, that beats Parakeet v3 for
dictation on this Mac?**

## Systems

| name | runtime | what it is |
|---|---|---|
| `parakeet-v3` | parakeet-mlx | v2t up to 0.5.7: whole-file under 60 s, the local-attention stream from 60 s up. Since 0.5.8 v2t ships `parakeet-v3+chunked` (below) |
| `parakeet-ultra` | parakeet-mlx | Moondream's v3 fine-tune (Sept 2026), same architecture, run as a drop-in for v3 (same 60 s rule). The grid uses `selcukkubur/parakeet-ultra-mlx`; `beshkenadze/parakeet-ultra-mlx-fp16` is the other MLX conversion (October 2026) |
| `parakeet-v3-coreml` | coremltools | v2t's opt-in `parakeet-coreml` decode: FluidAudio's Parakeet v3 Core ML files on the Neural Engine, whole-file. Needs `coremltools` in the environment (`uv sync --extra coreml`) and the files in FluidAudio's cache |
| `whisper-turbo` | mlx-whisper | v2t's alternative backend |
| `nemotron-3.5-stream` | mlx-audio | cache-aware streaming Nemotron 3.5, multilingual |
| `voxtral-rt-4bit` | mlx-audio | Mistral Voxtral Mini 4B Realtime, natively streaming, 4-bit |
| `qwen3-asr-1.7b` (and `-8bit`) | mlx-audio | best open model on the 2026 Open ASR Leaderboard, offline |
| `qwen3-asr-1.7b-coreml` (and `-ane`) | qwen-coreml | Qwen3-ASR 1.7B Core ML ports through native PyObjC `CoreML` (`utils/asr_grid/qwen_coreml.py`, `uv run --with pyobjc-framework-CoreML`): `mattt/qwen3-asr-1.7b-coreml` (2.36 GB, 8 s ANE encoder + block-16 GPU decoder, ctx 1024; `CPU_AND_NE` fails `-14`) and `xpchu/Qwen3-ASR-1.7B-CoreML-ANE` (2.67 GB, 8 s encoder + 4-part stateful decoder all on ANE, ctx 512, 0.26–0.35 GB process footprint). On the M4 Pro grid (13 Dec 2026, #64), `-ane` matches MLX 8-bit on LS-clean/LS-other/Earnings22 (1.29 / 3.65 / 8.46% vs 1.26 / 3.65 / 8.53%), coexists 10/10 with MLX Qwen3.5-0.8B cleanup, and runs 2.05× slower than MLX 8-bit / 12.7× slower than Parakeet Core ML (0.81 s vs 0.42 s vs 0.058 s interleaved p50); `mattt` runs 4.7× slower than MLX 8-bit (2.07 s). Grid-only (not shipped) |
| `cohere-transcribe` | mlx-audio | Cohere Transcribe 03-2026, 2B, Apache-2.0, offline, told each clip's language (it has no language detection). Full precision from `viethang/cohere-transcribe-03-2026`, an ungated mirror of the gated `CohereLabs` checkpoint, because mlx-audio reads that layout; the MLX conversions on the Hub (`beshkenadze/*`, `mlx-community/*`) use mlx-audio-swift or mlx-speech tensor names and come out as noise (2026-10-14) |
| `cohere-transcribe-2-nano` | transformers | Cohere Transcribe 2 Nano (7 Dec 2026), 456M, Apache-2.0, 14 languages, through transformers on PyTorch's MPS device as its model card runs it (its code is on transformers' main branch; the grid's mlx-audio 0.5.7 cannot load it, though mlx-audio 0.6 runs `mlx-community/cohere-transcribe-2.0-nano-*` and FluidAudio's `CoherePipeline` runs `FluidInference/cohere-transcribe-2.0-nano-coreml`), told each clip's language, verbatim, greedy. Its own environment, `grid-envs/transformers` (#275). On the short sets (Max, 10 Dec 2026) 1.42 / 3.27 / 3.52% against Parakeet v3 Core ML's 1.71 / 4.10 / 3.43% in the same run; paired on the same clips that is 0.83 points fewer errors on `ls-other` (0.04 to 1.62), and a tie on `ls-clean`, on `fleurs-es` and pooled (0.27 fewer, −0.12 to 0.65); median wait 0.29 s against 0.15 s; 1.85 GB of GPU memory after a clip, weights included. With the October numbers for the rest, its 2.74% mean at 0.91 GB puts it on the size Pareto front between Parakeet v3 Core ML and Qwen3-ASR 1.7B 8-bit |
| `cohere-transcribe-2-nano-coreml` (and `-f16`, `-clean`) | fluidaudio | the same model through FluidInference's Core ML port and FluidAudio's `CoherePipeline` (fa_helper), encoder and decoder on the Neural Engine: the INT8 encoder (`q8/`, 0.53 GB with the fp16 decoder) a phone would ship, and the fp16 one (`f16/`, 0.89 GB); told each clip's language, verbatim (`-clean`: its clean mode, on Voice Arena's clips only), no word timestamps (#275). On the short sets (Max, 10 Dec 2026) q8 scores 1.45 / 3.27 / 3.62% and f16 1.45 / 3.31 / 3.48% against transformers' 1.42 / 3.27 / 3.52%, and its text is identical to transformers' on 141 to 143 of each set's 150 clips: the port converts cleanly. On the 20 transit and Underground sets it stays within 0.32 points of transformers at every noise level and beats Parakeet v3 Core ML on each (tube −10 dB: 34.7 against 43.6%). Median wait 0.25 to 0.29 s on English clips (0.43 s on FLEURS), flat with clip length because the encoder always runs a 35 s window; the helper's peak footprint 0.08 GB, which leaves out the Neural Engine's own copy of the weights |
| `parakeet-redux` | mlx-audio | Moondream's ternary (1.58-bit) Parakeet v3, 178 MB, offline. Phone candidate |
| `phonon-2` (and `-packed`) | fermion-research | Fermion's Parakeet v3 retrained at ~2.1 bits, 164 MB, English only, through its own MLX engine (on mlx-audio's Parakeet graph) in an env of its own. `phonon-2` is the engine's default, which dequantises the encoder to fp16; `-packed` keeps it packed (`FERMION_P2_FAST=tdt16`), the memory a phone would need. Phone candidate |
| `cohere-transcribe-2` and `cohere-transcribe-2-coreml` (also `-clean`) | transformers, fluidaudio | [December's full-size 2B model](https://huggingface.co/CohereLabs/cohere-transcribe-2.0), not March's `cohere-transcribe` or Nano. Same language prompt and transcript modes as Nano. [FluidInference's port](https://huggingface.co/FluidInference/cohere-transcribe-2.0-coreml) uses fp16, not Nano's int8 encoder. |
| `ribbon-1` and `ribbon-1-coreml` (Core ML also `-clean`) | NeMo, fluidaudio | [OpenWhispr's Parakeet v3 fine-tune](https://huggingface.co/OpenWhispr/ribbon-1). Two downloads: verbatim and clean. AGPL-3.0, benchmark only. |
| `transcribepsy2` (also `-clean`) and `transcribepsy2-coreml` | NeMo, fluidaudio | [Tether's TranscribePsy2 0.6B](https://huggingface.co/qvac/TranscribePsy2-0.6B), a Parakeet v3 fine-tune. [Landgrafchik's port](https://huggingface.co/Landgrafchik/transcribepsy2-0.6b-coreml) remaps the blank token for FluidAudio and omits the optional clean adapter. |
| `parakeet-v3-8bit` | parakeet-mlx | Parakeet v3 as v2t's `parakeet` backend loads it since 0.5.15 (8-bit), whole-file |
| `bark-3.0` (and `-4bit`, `-coreml`) | bark | Conway Research's Underdog Bark 3.0 (October 2026): Parakeet v3 retrained through Parakeet Ultra, a 163 MB `model.bark`, English only. MLX through its own `bark_mlx.py` (mlx-audio's Parakeet graph, unpacked to fp16 or 4-bit); Core ML through its `bark_coreml.py` (encoder on the Neural Engine, numpy decoder, audio over 15 s cut at pauses). Each load of its `.mlpackage` recompiles for 5 to 6 minutes. Phone candidate |
| `bark-3.0-plus` (and `-plus-coreml`), `bark-3.0-clean` | bark | Bark 3.0 Plus (180 MB) and Clean, Plus trained to drop fillers and false starts (verbatim references count each drop) |
| `bark-3.0-pro` (and `-pro-4bit`, `-pro-coreml`) | bark, coremltools | Bark 3.0 Pro, bf16 (1.25 GB). Its Core ML files have FluidAudio's Parakeet v3 layout, so `-pro-coreml` runs them through v2t's own `parakeet-coreml` decode, compiled once with `xcrun coremlcompiler compile` into `~/.v2t/eval/grid-models/underdog-bark-3.0-pro-coreml` (encoder renamed `Encoder_v2.mlmodelc`) |
| `parakeet-unified-en` | parakeet-mlx | NVIDIA's English Parakeet Unified, offline mode only: `littlebearlabs/parakeet-unified-en-0.6b-mlx` (fp32, NeMo layout) mapped onto stock parakeet-mlx by `grid.load_nemo_layout` and cast to bf16 like every parakeet-mlx row. Its streaming mode is not run |
| `nemotron-unified` (and `-int8`, `-auto`) | fluidaudio | NVIDIA's Nemotron-Labs Unified ASR 0.6B, the multilingual (25 European languages) Parakeet Unified, offline on Core ML through FluidAudio's Swift `UnifiedAsrManager`: `FluidInference/nemotron-labs-unified-asr-0.6b-coreml`. Told each clip's language as its prompt (`en`, `es`); `-int8` is the half-size encoder, `-auto` lets the model pick the language. No MLX conversion exists (2026-10-29) |
| `nemotron-unified-stream-1.12` (and `-0.56`) | fluidaudio | the same model streaming through `StreamingUnifiedAsrManager` at 1.12 s and 0.56 s latency (encoders `[70, 7, 7]` and `[70, 2, 5]`). Streaming is buffered: every chunk re-encodes 5.6 s of left context, so each row also records the cost per step |
| `parakeet-v3-fluidaudio` | fluidaudio | the `parakeet-v3-coreml` files through FluidAudio's Swift decode, as the iPhone runs them: the like-for-like runtime for the rows above. It scores about 0.5 points worse pooled than `parakeet-v3-coreml` on the same files (2026-10-29) |

Each cell from 2026-10-14 also records MLX's peak memory per clip (weights included), the
report's `peak` column.

Not in the grid, because no MLX runtime runs them faithfully today (2026-09-29):

- `nvidia/nemotron-speech-streaming-en-0.6b` via `nemotron-asr-mlx` 0.2.0: its streaming path
  lacks the pre-encode cache and dropped words (45% WER streamed against 20% whole-file on the
  same 28 s LibriSpeech clip). mlx-audio's Nemotron session expects the multilingual prompt layer,
  so `nemotron-3.5-stream` is the cache-aware candidate.

## Public comparison (2 January 2027)

[Accuracy against wait](../../docs/public/images/speech-frontier-2027-01.png) ·
[Dictation and spelling hints](../../docs/public/images/speech-accuracy-2027-01.png) ·
[January accuracy data](../../docs/public/assets/speech-accuracy-2027-01.json)

### Transcription

Word errors against the spoken transcript, by set. Divide each count by the word count in its
heading, then average the **three rates**, not the counts. The gap is model minus Parakeet in
percentage points, with a paired 95% interval. Negative means fewer errors.

| Model | LS clean / 3,100 | LS other / 2,657 | ES / 4,143 | Mean WER | Gap vs Parakeet | Median ms |
|---|---:|---:|---:|---:|---:|---:|
| Parakeet v3 | 53 | 109 | 142 | 3.08% | reference | 78 |
| TranscribePsy2 | 50 | 101 | 123 | 2.79% | −0.29 (−0.53 to −0.06) | 90 |
| Ribbon 1 | 49 | 110 | 133 | 2.98% | −0.10 (−0.35 to +0.14) | 109 |
| Cohere Transcribe 2 Nano | 45 | 87 | 150 | 2.78% | −0.30 (−0.66 to +0.08) | 312 |
| Cohere Transcribe 2 | 38 | 72 | 133 | 2.38% | −0.70 (−1.04 to −0.33) | 1,014 |
| TinyASR | 163 | 283 | 229 | 7.15% | +4.07 (+3.44 to +4.67) | not timed |

Use the [grid systems](#systems) ending in `-coreml`, verbatim, on `ls-clean`, `ls-other` and
`fleurs-es` (150 clips each), with the [separate helper for Ribbon](#run). Parakeet ran through
the Python Core ML backend, the other timed models through Swift FluidAudio. Cohere used the
known language, the full model with an fp16 encoder and Nano with int8. No NeMo reference
results enter the table. Ribbon was in the earlier five-model run, not the January JSON.

Timing was a separate pass on an M1 Max, one warm model at a time, starting with audio in memory.
For each set, bracket the other models with Parakeet and average the two Parakeet times **per clip**.
Take the median across all 450 clips, not across set medians. All 2,700 accepted transcripts
(including both controls) matched the accuracy runs by clip ID. On the Spanish round, discard and
repeat any measurement that could overlap a background embedding request (51 repeats). Psy2 took
79 ms against Parakeet's 56 ms on English but 114 against 127 ms on Spanish. The sets also differ
in clip length. These are not app timings and exclude cleanup.

### Dictation

On `voicearena`, match each result by ID to the **intended** text (6,673 words), not the spoken
reference (6,914 words). `leaderboard.proxy_summary` counts identical normalised word lists and
scores word edits with compound merging. A different word split can cost zero edits without being
an exact match. These are not the [judged leaderboard](#dictation-leaderboard) scores.

| Path | Exact / 151 | Word edits / 6,673 |
|---|---:|---:|
| Parakeet v3 | 35 | 462 |
| Parakeet v3 + fine-tuned editor | 43 | 382 |
| TranscribePsy2 | 39 | 457 |
| TinyASR | 22 | 610 |
| Nano verbatim / clean | 45 / 47 | 422 / 406 |
| Full Cohere 2 verbatim / clean | 48 / 51 | 379 / 359 |
| Qwen3-ASR audio only / with instructions | 47 / 44 | 391 / 406 |

The editor ran on Parakeet's saved drafts: Python `MLXCleanup`,
[the fine-tuned 0.8B weights](https://huggingface.co/lucharo/v2t-cleanup-0.8B-4bit/tree/937837d886600bcb5d855f8e8a01ac579c889446),
casual mode, word guard on, empty vocabulary. The two Cohere `-clean` systems use only the
recogniser. Compared with the editor, full clean changed the word edit rate by −0.34 points
(−0.86 to +0.22) and Nano clean by +0.36 (−0.22 to +0.99). Neither is a clear win. Full clean
made fewer edits than Nano clean: −0.70 points (−1.06 to −0.40).

For [Qwen3-ASR 1.7B 8-bit](https://huggingface.co/mlx-community/Qwen3-ASR-1.7B-8bit/tree/a8379a2e2f9e313c9292cdf1af4055ab56d50d55),
compare `mlx-audio` 0.5.7 `model.generate` with `system_prompt=None` to the same audio with the
following system text. It added 46 prompt tokens on every clip and **increased** the word edit
rate by 0.22 points (+0.03 to +0.44). This tests one prompt, not context in general.

> Transcribe the intended message. Remove hesitation sounds, false starts and accidental repetitions. Keep the final wording of self-corrections. Preserve names, numbers and all other words. Add punctuation and capitalisation. Return only the edited transcript.

### TinyASR and spelling hints

This was a separate file test, not a grid runtime. Use [Telegram's INT4 English, Spanish, Italian and Portuguese pack](https://huggingface.co/TelegramMessenger/TinyASR/tree/0b8ad96c026b90e3d47e20fa2b3d7b0c87a68239/models)
with `silero_vad.onnx` (39,127,672 bytes together, unpacked, excluding the executable). With the
[pinned C API](https://github.com/dkaraush/tinyasr/blob/c2e03f26442ab2e4b9e14c3919a85eede2f86d84/include/tinyasr.h),
use four threads, beam four, known language and a new file per clip. Push one second of mono
16 kHz float samples at a time, drain words after each push and after finish, respecting `join`.
The public sets had no hints. File size does not establish peak memory or keyboard feasibility.

For the synthetic check, use macOS `say` (Samantha and Daniel) to render “Please send the new
document to NAME before lunch.” Once per name and voice, replay that same audio three ways: no
context, the name as title via `tinyasr_file_set_context(file, title, NULL, NULL, 0)`, or the next
name cyclically. The names, in order: Zelvoria, Tavreno, Nimvella, Corvanta, Velmora, Jasquill,
Ravendi, Brelvix, Dovarek, Linvero, Praxolin, Tessavon. Case-insensitive whole-name hits were
6, 16 and 6 out of 24. No wrong title appeared. The correct hint gained 41.7 points (20.8 to 62.5);
this small test does not measure recall on natural dictation.

All intervals here are percentile intervals from 2,000 paired bootstrap draws (NumPy `default_rng`,
seed 20260929). Resample clip IDs with replacement in manifest order, keeping systems paired and
recomputing rates from summed counts. For mean WER, draw separately within each set in table order
with one generator, then average the rates in each draw. For hints, resample the 12 names, keeping
both voices together. Intervals are per comparison, not adjusted for multiple comparisons.

## Clip sets

`ls-clean`, `ls-other` (LibriSpeech test, openslr.org), `fleurs-es` (FLEURS es_419 test): 150
labelled clips each, seeded. Every labelled set is scored the way the
[Open ASR Leaderboard](https://huggingface.co/spaces/hf-audio/open_asr_leaderboard) scores it:
its normalisers and its compound-merging alignment, copied into [`oasr/`](oasr/) at a pinned
commit, so a "to night" against "tonight" costs nothing and the numbers compare with its own
and with model cards that use its code. FLEURS references lose their parentheses, as in the
leaderboard's copy (the normaliser would otherwise delete the words inside, #76). Each row
carries a 95% interval from resampling its clips: on 150 clips it is about 1.5 points wide
on LibriSpeech. That interval says how sure one model's number is, not whether two models differ:
for that, read the `against default` column, the difference from `parakeet-v3-coreml` on the same
clips with its own 95% interval (`grid.paired`). The clips that are hard are hard for both, so a gap
well inside the two separate intervals can still be real. `wispr`: the 208
dictations exported by `../wisprflow_benchmarking_profiling`, which have no ground truth; each
system is scored against the consensus (medoid) of the other systems, its own model family left out. That
measures agreement, not correctness. Wispr Flow takes part through a local script (kept out of the repo), which sends each clip to its own
service (`wispr-flow-api`); the text its app stored is its final output, often formatted or truncated, and no longer votes.

Meetings and earnings calls come twice, fetched by `fetch_noisy.py`:

| set | what | compares with |
|---|---|---|
| `ami-sdm` | AMI on the room microphone, as a laptop hears a meeting; 150 clips from 3 meetings | nothing published (the leaderboard uses headsets) |
| `ami-ihm` | the leaderboard's `AMI-Cleaned`: each speaker's headset, clips under 1 s removed; 150 clips from all 16 test meetings | the leaderboard's AMI column and most model cards |
| `earnings22` | earnings calls in short chunks with the original transcripts (`<unk>`, `<inaudible>`); 150 clips from 3 calls | the original Earnings22 numbers on older cards |
| `earnings22-aa` | the leaderboard's `Earnings22-Cleaned-AA-chunked`: 6 calls, 341 chunks, corrected transcripts, scored per call | the leaderboard's Earnings22 column |

On the same 127 AMI segments Parakeet v3 makes 12.1% errors on the headset and 34.9% on the
room microphone, so an 8% AMI on a model card and our 30% are not in conflict.

### Transit and street noise

Dictations on the London Underground come back with many more mistakes than at a desk (#279),
and meetings and earnings calls are not loud transit noise. `fetch_transit.py` mixes the 150
`ls-clean` clips with recorded noise from [DEMAND](https://zenodo.org/records/1227121) (CC BY 4.0,
first microphone, 16 kHz): inside a metro train (`TMETRO`), a metro station (`PSTATION`), street
traffic (`STRAFFIC`) and inside a bus (`TBUS`), one recording per clip, 37 or 38 clips each. Only
the level changes from set to set: `transit-clean` (the speech alone, the same clips as
`ls-clean`), `transit-20db`, `transit-10db`, `transit-5db`, `transit-0db`, `transit-minus5db` and
`transit-minus10db`, where the number is
how much louder the speech is than the noise over the whole clip. Each clip keeps its stretch of
noise at every level, and its manifest row names it (`noise`). `denoise_transit.py` writes a copy
of every set through DeepFilterNet 3 (`<set>-dfn`), to see whether cleaning the audio before the
model helps; `plot_transit.py` draws WER against SNR and prints the tables below.

DEMAND's metro is not the Tube, and no open dataset has speech transcribed on the Underground
(CHiME-4's real bus and street recordings come closest, under a paid LDC licence). So the
`tube-<snr>` sets mix the same clips, at the same levels, with twelve real London Underground
recordings from Freesound: eight on board (Victoria, Jubilee, Bakerloo and District lines among
them) and four on platforms, half the clips each, every recording listed with its author and
licence (CC0 or CC BY) in `fetch_transit.py`. `transit-clean` is their clean point.

On Max (9 and 10 Dec 2026), all three local models barely notice noise down to 0 dB, then break: at −10 dB
v2t's default makes 23.5% errors. Noise from a busy metro station or inside a metro train costs
by far the most (Parakeet v3 at −10 dB: 43.8% and 29.4%, street traffic 13.6%, inside a bus
3.9%). DeepFilterNet 3 before the model never helps: it is within 0.6 points down to 5 dB and
costs 1.3 to 2.2 points at 0 dB and 8.6 to 10.6 at −10 dB, so the models cope better with the
noise than with the denoiser's artefacts. Paired on the same clips, that cost is real at 0 and
−10 dB for every model (95% intervals 0.5 to 3.7 and 6.3 to 13.2 points). Cohere Transcribe 2
Nano is lowest from 0 dB down; paired against the default it makes 2.2 points fewer errors at −5
dB (0.8 to 3.7) and 4.4 fewer at −10 dB (1.7 to 7.0), and ties at 0 dB.

Real Tube noise is far harder than DEMAND's at the same level. The default makes 43.6% errors
at −10 dB on the Tube sets against 23.5% (paired, 12.7 to 27.8 points more) and 18.8% against
8.1% at −5 dB; platforms (46.8%) are worse than on board (40.8%). Cohere Transcribe 2 Nano
holds up best there too: 8.9 points under the default at −10 dB (5.7 to 12.3) and 6.5 at −5 dB
(4.1 to 9.2).

Wispr Flow (its cloud service, called clip by clip from a local script as in the `wispr` set,
formatting off; it answered with its `canto_2.0` model) has the lowest WER down to −5 dB on
DEMAND noise (1.3% clean, 4.8% at −5 dB) and level with Cohere Transcribe 2 Nano below that:
paired, Wispr minus Cohere is −1.1 points at −5 dB (−2.2 to −0.1) on DEMAND, and a tie at
every Tube level (−10 dB: +1.8, −0.8 to +4.5). On the device, Cohere Nano matches the cloud
service in loud transit noise; the default trails both by 2 to 9 points from −5 dB down.

| WER, 150 clips | clean | 20 dB | 10 dB | 5 dB | 0 dB | −5 dB | −10 dB |
|---|--:|--:|--:|--:|--:|--:|--:|
| Cohere Transcribe 2 Nano | 1.4% | 1.5% | 1.6% | 1.8% | 2.3% | 5.9% | 19.1% |
| Cohere Transcribe 2 Nano + DeepFilterNet 3 | 1.5% | 1.5% | 1.6% | 1.9% | 3.8% | 8.5% | 27.7% |
| Parakeet v3, Core ML (v2t's default) | 1.7% | 1.8% | 1.9% | 2.4% | 2.7% | 8.1% | 23.5% |
| Parakeet v3, Core ML + DeepFilterNet 3 | 1.8% | 2.1% | 2.3% | 2.4% | 4.9% | 11.8% | 34.1% |
| Bark 3.0 Pro (MLX, bf16) | 1.8% | 1.6% | 1.8% | 1.7% | 2.5% | 9.4% | 22.2% |
| Bark 3.0 Pro + DeepFilterNet 3 | 1.8% | 1.9% | 2.0% | 2.3% | 3.8% | 10.7% | 31.1% |
| Wispr Flow (cloud) | 1.3% | 1.3% | 1.4% | 1.5% | 1.9% | 4.8% | 20.3% |

| WER, 150 clips, London Underground | clean | 20 dB | 10 dB | 5 dB | 0 dB | −5 dB | −10 dB |
|---|--:|--:|--:|--:|--:|--:|--:|
| Cohere Transcribe 2 Nano | 1.4% | 1.5% | 1.6% | 2.0% | 3.3% | 12.2% | 34.7% |
| Parakeet v3, Core ML (v2t's default) | 1.7% | 1.7% | 2.0% | 2.5% | 5.0% | 18.8% | 43.6% |
| Bark 3.0 Pro (MLX, bf16) | 1.8% | 1.6% | 1.7% | 2.2% | 3.9% | 16.3% | 42.1% |
| Wispr Flow (cloud) | 1.3% | 1.3% | 1.4% | 1.8% | 2.8% | 13.4% | 36.5% |

The SNR here is over the whole clip, and LibriSpeech is clean read speech close to the
microphone, and the noise is added rather than spoken over (no one raises their voice, no phone
microphone), so these levels do not map one to one onto a phone held on a train; recordings made
there (#279's second part) are what places a real dictation on this curve.

`<set>-full` (`ls-clean-full`, `ls-other-full`, `fleurs-es-full`, and `ami-ihm-full` after
`fetch_noisy.py --full ami-ihm`) is the whole test split: run a shortlisted model on it when a
decision needs the leaderboard's own precision (Parakeet v3 on LibriSpeech clean took about
20 minutes on a loaded M4 Pro). Its full-set numbers then match the leaderboard's: 1.48 / 3.14 /
3.31% against 1.52 / 3.13 / 3.25%. Prefer a labelled set whenever one fits the question. `silver.py`
builds a reference for the unlabelled dictations from three strong systems, but silver text cannot
reward a name or vocabulary fix the voters never got right, so judge dictionary and cleanup changes
on labelled sets. `cleanup_bench.py run|report` scores v2t's cleanup on its own: WER of raw against
cleaned text on the labelled sets, plus formatted WER on Earnings22.

### Dictionary words while decoding

`dictionary_bias.py` measures how often the speech model writes a dictionary term, with and without
`transcription.favour_dictionary` ([`v2t/term_bias.py`](https://github.com/lucharo/voice2text/blob/v0.9.1/v2t/term_bias.py)), and what the terms cost on clips
where nobody says them. `probe` is the cheap test: whether a missed term was among the 64 candidates the joint model
returns. `run` compares nothing (`0`), FluidAudio's bonus on each token (`flat:4.5`) and v2t's rule (`whole:4.5`).
On Max, 22 Dec 2026, 326 terms loaded (50 for `flat`):

| | Off | On (`whole:4.5`) | FluidAudio's bonus (50 terms) |
|---|--:|--:|--:|
| Terms right, 86 uses in 91 dictations | 57.0% | 74.4% | 67.4% |
| The same after replacements | 75.6% | 88.4% | 80.2% |
| WER, `ls-clean` / `ls-other` / `fleurs-es` | 1.71 / 4.10 / 3.43% | 1.71 / 4.10 / 3.43% | 2.58 / 5.68 / 4.10% |

Uses are counted by `own_voice.py`'s `term_hits`: a whole term, any case. The dictations' reference is Wispr Flow's text, not a hand-corrected one, and 4.5 was chosen on the same dictations.

### The maintainer's own voice

`own_voice.py` scores every system on the maintainer's own past dictations, against the text Wispr Flow
stored for each. The recordings and texts stay in `~/.v2t/eval/own-voice` (owner-only); only the code
and totals come here.

```bash
python utils/asr_grid/own_voice.py clips      # list the dictations exported to raw/
python utils/asr_grid/grid.py run --system parakeet-v3-coreml --set own-voice   # and each other system
python utils/asr_grid/own_voice.py score      # every system against Wispr Flow's text
```

`score` prints words wrong, dictionary terms right and dictations with no word to fix, each with its
paired difference from the default. Wispr Flow is itself a speech model and not one of those scored.
Where it misheard, a system that heard right is counted wrong, so read the order and the gaps between
systems, not the levels.

The iPhone app decodes a dictation in pieces of at most 14.9 s while it is recorded. To score a system
that way, cut the clips by the same rule and score the joined texts:

```bash
python utils/asr_grid/own_voice.py pieces
python utils/asr_grid/grid.py run --system parakeet-v3-coreml --set own-voice-pieces   # what the others are compared with
python utils/asr_grid/grid.py run --system nemotron-unified-int8 --set own-voice-pieces
python utils/asr_grid/own_voice.py score --pieces
```

## Run

Each runtime lives in its own environment so their pins never meet v2t's lock:

The `fluidaudio` rows run a small Swift program, [`fa_helper`](fa_helper/Sources/main.swift), that
keeps FluidAudio's models loaded and takes one clip per line; build it once, and put the Core ML
files where `grid.NEMOTRON_UNIFIED_DIR` points (FluidAudio's Parakeet v3 files are read from its own
folder, as v2t does):

```bash
swift build -c release --package-path utils/asr_grid/fa_helper
hf download FluidInference/nemotron-labs-unified-asr-0.6b-coreml --local-dir ~/.v2t/eval/grid-models/nemotron-unified-coreml \
  --include 'coreml/vocab.json' --include 'coreml/metadata.json' \
  --include 'coreml/nemotron_unified_decoder.mlmodelc/*' --include 'coreml/nemotron_unified_joint_decision_single_step.mlmodelc/*' \
  --include 'coreml/nemotron_unified_encoder.mlmodelc/*' --include 'coreml/nemotron_unified_encoder_int8.mlmodelc/*' \
  --include 'coreml/nemotron_unified_encoder_streaming_70_7_7.mlmodelc/*' --include 'coreml/nemotron_unified_encoder_streaming_70_2_5.mlmodelc/*'
.venv/bin/python utils/asr_grid/grid.py run --system nemotron-unified --set fleurs-es
# Cohere Transcribe 2 Nano's Core ML port (grid.COHERE_NANO_DIR); the helper loads v5 of a decoder before v4
hf download FluidInference/cohere-transcribe-2.0-nano-coreml --local-dir ~/.v2t/eval/grid-models/cohere-transcribe-2-nano-coreml \
  --include 'q8/vocab.json' --include 'q8/cohere_encoder_v3.mlmodelc/*' \
  --include 'q8/cohere_cross_kv.mlmodelc/*' --include 'q8/cohere_decoder_cache_external_v5_int8.mlmodelc/*' --include 'f16/vocab.json' \
  --include 'f16/cohere_encoder_v3.mlmodelc/*' --include 'f16/cohere_decoder_cache_external_v4.mlmodelc/*'
.venv/bin/python utils/asr_grid/grid.py run --system cohere-transcribe-2-nano-coreml --set ls-clean
```

For the two Parakeet fine-tunes, use `nemo_toolkit[asr]==2.7.2` in a separate environment
for the CPU reference (greedy, not the cards' beam search). Keep the grid's scoring environment
separate: NeMo pins an older `kaldialign`. Stage `ribbon-1/ribbon-1.nemo` and
`TranscribePsy2-0.6B/TranscribePsy2-0.6B.nemo` under `grid.EVAL / "grid-models"`.
Only after reviewing [Tether's loader](https://huggingface.co/qvac/TranscribePsy2-0.6B/blob/262713ce81f8284619a16847a53c98554b07ee4c/transcribepsy2.py)
make that file importable as `transcribepsy2` in the reference environment. A plain NeMo restore
misses the clean adapter. No model repo is added to the grid's import path.

For the full-size Cohere model, put `f16/` under `grid.EVAL / "grid-models/cohere-transcribe-2-coreml"`.
Only `vocab.json`, `cohere_encoder_v3.mlmodelc`, `cohere_cross_kv.mlmodelc` and
`cohere_decoder_cache_external_v5.mlmodelc` are needed. For TranscribePsy2 and Ribbon, put the four
`.mlmodelc` folders and `parakeet_vocab.json` directly under `grid-models/<system>` for each system.
Ribbon's `-clean` folder must come from the **clean** zip, not a copy of the verbatim one.

**Ribbon only:** build a separate copy of `fa_helper`. The pinned FluidAudio overrides the requested
blank token with `AsrModelVersion.blankId` in `AsrManager.swift`. In the separate copy, run
`swift package resolve` and `swift package edit FluidAudio`. In the editable dependency's
`AsrModels.swift`, split `.ultra` out of the `8192` case of `blankId` as `case .ultra: return 8198`
(the [six extra tokens](https://huggingface.co/OpenWhispr/ribbon-1/blob/main/config.json) are words or
symbols, not silence). Run `swift build -c release` there and set `V2T_FA_HELPER` to that copy's
`.build/release/fa-helper` for Ribbon only. The helper rejects a mismatched blank before decoding.
TranscribePsy2 uses the same single-encoder layout with the **unmodified** helper.

```bash
SCORE="kaldialign>=0.12 num2words regex"  # the leaderboard scorer in oasr/
uv venv ~/.v2t/eval/grid-envs/mlxaudio && VIRTUAL_ENV=~/.v2t/eval/grid-envs/mlxaudio \
  uv pip install mlx-audio==0.5.7 soundfile ${=SCORE}
VIRTUAL_ENV=~/.v2t/eval/grid-envs/mlxaudio uv pip install sentencepiece  # Cohere's tokenizer
VIRTUAL_ENV=.venv uv pip install ${=SCORE} pyyaml  # Parakeet and Whisper run in v2t's own venv
uv venv ~/.v2t/eval/grid-envs/phonon && VIRTUAL_ENV=~/.v2t/eval/grid-envs/phonon \
  uv pip install 'fermion-research[mlx]==0.2.11' soundfile ${=SCORE}

uv venv ~/.v2t/eval/grid-envs/bark && VIRTUAL_ENV=~/.v2t/eval/grid-envs/bark \
  uv pip install mlx-audio==0.5.7 coremltools==9.0 constriction==0.5.0 soundfile soxr whisper-normalizer
# Bark's repositories go in ~/.v2t/eval/grid-models/underdog-bark-3.0{,-plus,-clean,-pro} (hf download elsewhere, then rsync)

uv venv ~/.v2t/eval/grid-envs/transformers && VIRTUAL_ENV=~/.v2t/eval/grid-envs/transformers \
  uv pip install "transformers[torch,audio] @ git+https://github.com/huggingface/transformers" soundfile ${=SCORE}
hf download CohereLabs/cohere-transcribe-2.0-nano
# parakeet-v3-coreml reads v2t's own copy of the Core ML files; the grid loads offline, so fetch them once
HF_HUB_OFFLINE=0 .venv/bin/python -c 'from v2t.coreml import model_folder; print(model_folder())'

uv run --script utils/asr_grid/fetch_transit.py     # transit-* and tube-* sets (downloads LibriSpeech test-clean, DEMAND, Freesound)
uv run --script utils/asr_grid/denoise_transit.py   # their DeepFilterNet 3 copies
~/.v2t/eval/grid-envs/mlxaudio/bin/python utils/asr_grid/grid.py prepare
.venv/bin/python utils/asr_grid/grid.py run --system parakeet-v3 --set ls-clean
~/.v2t/eval/grid-envs/mlxaudio/bin/python utils/asr_grid/grid.py run --system voxtral-rt-4bit --set wispr
~/.v2t/eval/grid-envs/mlxaudio/bin/python utils/asr_grid/grid.py chunk --system qwen3-asr-1.7b-8bit --set wispr
~/.v2t/eval/grid-envs/mlxaudio/bin/python utils/asr_grid/grid.py report
~/.v2t/eval/grid-envs/mlxaudio/bin/python utils/asr_grid/report_html.py --headline "..."
.venv/bin/python utils/asr_grid/grid.py race --systems parakeet-v3-coreml,nemotron-unified --set ls-clean --limit 60 --tag race-1029
# the same Core ML system through v2t's code at an older commit, beside today's (needs a throwaway V2T_HOME;
# give the whole process a throwaway HOME, CFFIXED_USER_HOME and TMPDIR too, so Core ML's cache stays out of ~/Library)
V2T_HOME=$(mktemp -d) .venv/bin/python utils/asr_grid/grid.py race --systems parakeet-v3-coreml@668fb2f,parakeet-v3-coreml --set ls-clean --tag pareto-1214
V2T_HOME=$(mktemp -d) .venv/bin/python utils/asr_grid/cleanup_race.py   # Qwen3.5 0.8B against 2B, interleaved
uv run --script utils/asr_grid/plot_frontier.py            # the Benchmarks page's before/after frontiers
.venv/bin/python utils/asr_grid/grid.py agree --system nemotron-unified-stream-1.12 --against nemotron-unified
.venv/bin/python utils/asr_grid/plot_wait.py               # the README's wait-vs-length chart
python3 utils/asr_grid/plot_chips.py                       # the engines page's Neural Engine and GPU chart
uv run --script utils/asr_grid/plot_pareto.py              # WER vs size and vs wait, short sets
~/.v2t/eval/grid-envs/transformers/bin/python utils/asr_grid/grid.py run --system cohere-transcribe-2-nano --set transit-0db
bash utils/asr_grid/run_transit.sh                         # every transit and Tube cell, one at a time
uv run --script utils/asr_grid/plot_transit.py             # WER vs SNR on the transit and Tube sets
```

When disk is tight, sweep models one at a time: download one, run every set, delete it with
Hugging Face's cache API (`scan_cache_dir().delete_revisions(...)`; moving the files to a trash
frees nothing), then the next.

Run cells one at a time: two models on the GPU contaminate each other's timings. Check `df -h /`
and swap first: at 595 MB free a cell died with no traceback, and swapping inflated the waits of
another, so rerun a spoiled cell rather than keep it. Results from before 2026-10-06 on long sets
swapped by themselves: the harness kept MLX's buffer cache, about 3.5 GB per ls-long clip, and now
clears it after every clip. Voxtral's realtime session can end itself
early and return no words; `stopped_early_s` records where. Cells resume where they stopped. Models load offline from the Hugging Face cache; where huggingface.co is
blocked, download them elsewhere (`hf download <repo>` with `HF_HUB_CACHE` pointed at a folder)
and rsync that folder into `~/.cache/huggingface/hub`.

Everything is written under `~/.v2t/eval/grid` (owner-only): manifests, per-clip results with
transcripts, and `<date>-report.md`, which holds numbers only.

For every finished cell on one screen (WER against wait and against disk, our numbers against
the Open ASR Leaderboard's, which engine runs which model), run `just intake`: the notebook in
[`../model_intake`](../model_intake/intake.py) scores these results with `score_set` and reads its
model facts from [`models.toml`](../model_intake/models.toml), where a new model is onboarded.

### Voice Arena dictation edits

[`voicearena.py`](voicearena.py) scores the shipped transcription and cleanup on Voice Arena's 151
public Dictation Bench clips with their AMEND judge (#220): the share of drafts that need no edit
(ZER) and the character edit rate (AMEND), raw and cleaned, with bootstrap intervals. The clips are
CC BY-NC and stay under `~/.v2t/eval/voicearena` (or `$V2T_VOICEARENA`). The default judge is
Claude Opus 5.5 at max effort.

**Get the maintainer's agreement before every judge run.** On a Mac signed in to Claude Code,
prefer `voicearena.py judge --provider subscription` and check that `claude -p` uses the Claude
subscription. This uses plan quota. The dollar figure for new calls is a list-price equivalent,
not an API charge. Without the flag the CLI uses paid Vertex AI (`--provider vertex`), which needs
`ANTHROPIC_VERTEX_PROJECT_ID` and `CLOUD_ML_REGION`. Without a Vertex project, `--provider openrouter`
is a paid alternative, not an automatic fallback. The direct API (`--provider anthropic`) is also paid.

For the dictation leaderboard, use the Voice Arena folder on the Mac that runs the judge:

1. Copy the relevant `data-asr-*.csv` drafts there, including the speech model's own CSV if available.
   If the source has `judge_cache.jsonl` and the destination does not, copy it too. Never overwrite
   an existing cache. Subscription, Vertex and OpenRouter share successful results by model, effort
   and prompt. They can start without a cache. The direct Anthropic API skips it.
2. Pass the draft filename with `--data`, for example `--data data-asr-parakeet-v3-coreml+casual@0.8b.csv`.
   The judge writes `scored-asr-parakeet-v3-coreml+casual@0.8b.csv` and its `.csv.judge.json` sidecar.
3. Run `voicearena.py report --scored scored-asr-parakeet-v3-coreml+casual@0.8b.csv` and
   `leaderboard.py board` there, or copy the scored CSV and sidecar back beside the matching drafts
   first. The board checks scores against the drafts and writes `board.json`. Neither command needs
   the cache, so leave it on the judging Mac for reruns.

### Dictation leaderboard

[`leaderboard.py`](leaderboard.py) ranks whole dictation setups on the same 151 clips in three
kinds: a speech model alone (raw transcript), a speech model followed by a cleanup model, and a
speech model with a built-in clean mode (Cohere Transcribe 2's `transcript_mode="clean"`). The
speech models run through the grid (`grid.py run --set voicearena`, clips converted to 16 kHz), the
cleanup through `cleanup_hillclimb.py run --set va@<system> --variant casual` with v2t's shipped
casual prompt, and the judge is the one above. Waits are medians on Max (M1 Max, 64 GB, 11 Dec
2026); a cleanup setup's wait is the speech model's plus the cleanup's.

The board also carries 22 dictation apps with the scores [Voice Arena publishes](https://voicearena.com/dictation-bench)
for 150 of the same clips ([`voicearena_apps.csv`](voicearena_apps.csv), read 17 Dec 2026; `leaderboard.py apps`
refreshes it, and `leaderboard.py site` writes the docs site's interactive copy,
[`dictation-leaderboard.json`](../../docs/public/assets/dictation-leaderboard.json)). We did not run them, and two things differ: Voice Arena counts a draft as needing no edit when
3 of its 5 judges say so, where ours needs Claude Opus 5.5 alone to say so, and it drove each app on a Mac
through a virtual microphone, where ours read the clips as files. AMEND has the same judge on both sides, so
it is the closer comparison.

![Dictation leaderboard on Voice Arena's 151 public clips](fig/2026-12-17-dictation-leaderboard.png)

| Setup | Kind | ZER (95% CI) | AMEND (95% CI) | Wait, median | Weights |
|---|---|--:|--:|--:|--:|
| Superwhisper (S2) | Dictation app, published score | 90.0% (84.7 to 94.7) | 0.26% | – | – |
| SpeechifyAI (Homer v1.0) | Dictation app, published score | 88.0% (82.7 to 92.7) | 0.15% | – | – |
| Wispr Flow (Canto-2) | Dictation app, published score | 87.3% (82.0 to 92.7) | 0.23% | – | – |
| Aqua Voice | Dictation app, published score | 84.0% (78.0 to 89.3) | 0.36% | – | – |
| Function Voice 1 | Dictation app, published score | 84.0% (78.0 to 89.3) | 0.67% | – | – |
| Blurt | Dictation app, published score | 80.0% (73.3 to 86.0) | 0.38% | – | – |
| Willow Voice | Dictation app, published score | 78.0% (71.3 to 84.7) | 0.47% | – | – |
| Fireflies Talk | Dictation app, published score | 78.0% (71.3 to 84.7) | 1.39% | – | – |
| Soniox | Dictation app, published score | 78.0% (71.3 to 84.7) | 4.79% | – | – |
| Gemini 3.5 Transcribe | Dictation app, published score | 76.7% (70.0 to 83.3) | 1.32% | – | – |
| Spokenly | Dictation app, published score | 76.0% (68.7 to 82.7) | 0.56% | – | – |
| Granola | Dictation app, published score | 74.0% (66.7 to 80.7) | 0.76% | – | – |
| Kivi | Dictation app, published score | 70.0% (62.7 to 77.3) | 1.42% | – | – |
| Meta AI | Dictation app, published score | 70.0% (62.7 to 77.3) | 2.30% | – | – |
| Claude Dictation | Dictation app, published score | 66.0% (58.7 to 73.3) | 0.82% | – | – |
| Monologue | Dictation app, published score | 66.0% (58.7 to 73.3) | 0.96% | – | – |
| ChatGPT Dictation | Dictation app, published score | 65.3% (58.0 to 72.7) | 1.16% | – | – |
| Cohere Transcribe 2, clean mode + Qwen3.5 0.8B cleanup | ASR + cleanup | 64.9% (57.0 to 72.2) | 0.92% (0.67 to 1.20) | 0.74 s | 4.92 GB |
| Cohere Transcribe 2, clean mode | ASR with built-in clean mode | 64.9% (57.0 to 72.2) | 1.01% (0.74 to 1.34) | 0.60 s | 4.29 GB |
| Elchi | Dictation app, published score | 64.0% (56.0 to 71.3) | 1.63% | – | – |
| Cohere Transcribe 2 + Qwen3.5 0.8B cleanup | ASR + cleanup | 62.3% (54.3 to 69.5) | 1.08% (0.80 to 1.40) | 0.73 s | 4.92 GB |
| Cohere Transcribe 2 | ASR alone | 60.9% (53.0 to 68.2) | 1.22% (0.92 to 1.58) | 0.60 s | 4.29 GB |
| Cursor Dictation | Dictation app, published score | 56.0% (48.0 to 64.0) | 1.46% | – | – |
| Cohere Transcribe 2 Nano, clean mode + Qwen3.5 0.8B cleanup | ASR + cleanup | 55.6% (47.7 to 63.6) | 1.11% (0.85 to 1.42) | 0.43 s | 1.54 GB |
| Cohere Transcribe 2 Nano + Qwen3.5 0.8B cleanup | ASR + cleanup | 55.0% (47.0 to 62.9) | 1.25% (0.96 to 1.60) | 0.43 s | 1.54 GB |
| Cohere Transcribe 2 Nano, clean mode | ASR with built-in clean mode | 54.3% (46.4 to 62.3) | 1.20% (0.93 to 1.52) | 0.31 s | 0.91 GB |
| Cohere Transcribe 2 Nano, Core ML, clean mode | ASR with built-in clean mode | 53.6% (45.7 to 61.6) | 1.19% (0.92 to 1.50) | 0.37 s | 0.53 GB |
| Perplexity Dictation | Dictation app, published score | 53.3% (45.3 to 61.3) | 1.83% | – | – |
| Cohere Transcribe 2 Nano | ASR alone | 53.0% (45.0 to 60.9) | 1.36% (1.05 to 1.71) | 0.30 s | 0.91 GB |
| Cohere Transcribe 2 Nano, Core ML | ASR alone | 51.7% (43.7 to 59.6) | 1.34% (1.04 to 1.70) | 0.38 s | 0.53 GB |
| FluidVoice (Fluid Speech Pro) | Dictation app, published score | 50.0% (42.0 to 58.0) | 1.68% | – | – |
| Parakeet v3 Core ML (v2t default) + Qwen3.5 0.8B cleanup | ASR + cleanup | 47.7% (39.7 to 55.6) | 1.61% (1.26 to 1.99) | 0.27 s | 1.26 GB |
| Parakeet v3 Core ML (v2t default) | ASR alone | 45.7% (37.7 to 53.6) | 1.86% (1.47 to 2.29) | 0.15 s | 0.63 GB |
| Nemotron Unified, Core ML (the iPhone app's model) | ASR alone | 45.0% (37.1 to 53.0) | 1.66% (1.33 to 2.04) | 0.17 s | 0.63 GB |
| Apple Dictation | Dictation app, published score | 35.3% (28.0 to 43.3) | 2.65% | – | – |

The three Core ML rows (Nemotron and the two of Nano) are the files an iPhone runs, added on 22 Dec 2026 and not in
the figure or on the site; other work ran on Max that day, so their waits read high. Paired over the clips, Nano needs
no edit on 6.6 points more drafts than Nemotron (0.7 to 13.2), and on 8.6 more in clean mode (2.0 to 15.2).

On ZER, 17 of the 22 apps score above our best setup (Cohere Transcribe 2 in clean mode, 64.9%) and 21 above
v2t's default (Parakeet v3, 45.7% alone and 47.7% with cleanup); only Apple Dictation (35.3%) is below it. On AMEND, 10 of the 22
need fewer characters edited than our best (0.92%, with cleanup) and 19 fewer than Parakeet v3 alone (1.86%).

Paired over the same clips, the speech model matters more than either cleanup: Cohere Transcribe 2
Nano alone needs no edit on 7.3 points more drafts than Parakeet v3 (+2.0 to +12.6), and Cohere
Transcribe 2 in clean mode on 10.6 more than Nano in clean mode (+6.0 to +15.9). The 0.8B cleanup
adds 0.0 to 2.0 points to each speech model, every interval crossing zero. Clean mode adds 4.0
points to Cohere Transcribe 2 (+1.3 to +7.3) and 1.3 to Nano (−1.3 to +4.0), whose clean mode
changes only 14 of 151 drafts. Parakeet's raw score here (45.7%) is two points under the 47.7% in
the cleanup table below, which came through `v2t transcribe` rather than the grid; the intervals
overlap.

Only the core ten setups were judged (492 new judge prompts, 13 Dec 2026, on the Claude
subscription through `--provider subscription`; about $25 at list price had it gone through the API).
Whisper large-v3 turbo, Underdog Bark 3.0 Clean and the 2B cleanup have drafts and the free stand-in
score (`leaderboard.py board --proxy`), not judge scores. Adding a model: the
[`onboard-asr-model`](../../.claude/skills/onboard-asr-model/SKILL.md) skill, section 5.

### Hill-climbing the casual cleanup

[`cleanup_hillclimb.py`](cleanup_hillclimb.py) tunes the casual cleanup without tuning on Voice
Arena (#253). `synth` writes spoken drafts and the text the speaker meant with Claude Opus 5.5
(600 drafts in 24 calls, $5.19, 2 Dec 2026), split by batch into a training pool, which worked
examples come from, and a dev set. `run` cleans a set as v2t would, with a variant's prompt,
examples and guard; `score` compares every run on a set with the intended text after the Open ASR
Leaderboard's normalisation, a free stand-in for the judge; `reguard` redoes the guards from the
kept model text after a change to them. Only a variant worth it goes to Voice Arena: `run --set
va`, `va-csv`, then [the judge](#voice-arena-dictation-edits) with `--data data-<run>.csv`. `apple-export` and
`apple-import` run a variant through Apple's on-device model with
[`apple_cleanup.swift`](apple_cleanup.swift) on a Mac with Apple Intelligence on.

| Casual cleanup, Voice Arena's 151 clips | ZER | Change from raw (95% CI) |
|---|---|---|
| Raw transcript (Parakeet v3, Core ML) | 47.7% | |
| Cleanup up to 0.6.2, Qwen3.5 2B | 49.7% | +2.0 (0.0 to +4.6) |
| `v2+train3` (shipped), Qwen3.5 2B | 52.3% | +4.6 (+1.3 to +8.6) |
| `v2+train3` (shipped), Qwen3.5 0.8B | 50.3% | +2.6 (−0.7 to +6.0) |
| `v2r+train5`, Qwen3.5 2B | 51.0% | +3.3 (−0.7 to +7.3) |

### Searching the cleanup prompt automatically

[`cleanup_optimize.py`](cleanup_optimize.py) searches the casual cleanup's prompt, worked examples
and decoding (temperature, top_p, repeat_penalty) with Harness²'s propose, probe, compose, select
and reflect loop: Claude Opus 5.5 proposes, the small model cleans the 150 training drafts, the
best goes to the 450 dev drafts, and Voice Arena is judged only at the end. It stays one call per
chunk. Without MLX, both scripts run GGUF builds of the same models through llama.cpp's
llama-server (`cleanup_hillclimb.py serve`), one request per server: with several requests per
server its batching changed 52 of 450 greedy drafts between identical runs.

On a 96-core Linux node (Q4_K_M builds, 2 Dec 2026, scored with main's guard after #257 and #261), the
shipped prompt scored on dev: Qwen3.5 0.8B 40.4%, 2B 52.2%, 4B 57.6%, MiniCPM5 2B 50.0%, Granite
4.2 3B 55.8% (its Q4_K_M keeps writing after the answer on 63% of chunks, so Granite ran at Q8_0),
Ternary-Bonsai-2 2B 42.7% and 4B 49.1% (2-bit ternary), LFM2.5 1.2B 39.6% and 2.6B 46.9% (its
template always opens a thinking block, closed before it answers), and Qwen3.5 0.8B at 6 and 8 bits
42.2% and 42.7%.
Eight steps per Qwen model; the cost is the editor's tokens. The search kept greedy decoding every
time, and on the 2B harness every sampling setting tried scored 0.7 to 4.7 points lower on dev.
Voice Arena is scored with main's guard, and with the guard before #257 (e548dda) beside it:

| Searched harness ([`cleanup_harnesses/`](cleanup_harnesses)) | Dev, shipped → searched | Voice Arena ZER | Change from raw (95% CI) | Before #257 | Editor cost |
|---|---|---|---|---|---|
| Raw transcript | | 48.3% | | 48.3% | |
| Qwen3.5 0.8B, shipped prompt | | 50.3% | +2.0 (−1.3 to +5.3) | 51.0% | |
| Qwen3.5 0.8B, `opt:cpu-q08b` | 40.4% → 49.1% | 51.7% | +3.3 (−0.7 to +7.3) | 53.0% | $7.70 |
| Qwen3.5 2B, shipped prompt | | 51.7% | +3.3 (−0.7 to +7.3) | 53.0% | |
| Qwen3.5 2B, `opt:cpu-q2b` | 52.2% → 59.1% | 52.3% | +4.0 (0.0 to +7.9) | 53.6% | $10.09 |
| Qwen3.5 4B, shipped prompt | | 53.6% | +5.3 (+0.7 to +10.6) | 53.6% | |
| Qwen3.5 4B, `opt:cpu-q4b` | 57.6% → 65.3% | 55.6% | +7.3 (+2.0 to +12.6) | 57.6% | $7.52 |

Paired on Voice Arena with main's guard: the 4B harness against the shipped prompt on 2B, +4.0
points (+0.7 to +7.9; 7 clips better, 1 worse), and against the shipped prompt on 4B, +2.0 (−1.3
to +5.3; 5 better, 2 worse). The 0.8B and 2B harnesses gain 1.3 and 0.7 on their own model (2 and 1 clips better,
none worse): their dev gains come from disfluencies, which fill the synthetic set but few Voice
Arena clips. The searched prompts are 911 to 1,024 words against the shipped 797. Main's guard
costs up to 2.0 points against the one before #257 (none on shipped 4B): it puts back a filler `like` the model
dropped before a number or describing word (`running like 15 miles`, `like full width`).

v2t's word guard (`keep_spoken_words`) gives up some ZER and saves edits. Judged on the model's
own text: 2B shipped 55.0% without it against 51.7% with it (paired +3.3, −0.7 to +7.3), but AMEND
3.37% against 1.23%, because the model now and then answers or rewrites the dictation; 4B searched
60.3% against 55.6% (+4.6, +0.7 to +9.3), AMEND 1.58% against 1.09%. The length guard alone
catches one or two of those rewrites (2B shipped: 55.0%, AMEND 1.94%). Besides the `like` fillers,
the word guard reverts a misheard word (`Gift ideals` → `ideas`), `playin'` → `playing` and a
restart (`is it's due`). Voice Arena judging cost $32.60 over these runs (552 calls, raw re-scored
once).

### Smaller models and distillation

The aim: Qwen3.5 2B's cleanup at 0.8B's speed. A second synthetic set (`synth --version 2`, 675
drafts, $3.95, 3 Dec 2026) follows Voice Arena's mix: about half need no edit, and some have a word
the recogniser misheard, which the target keeps because v2t's guard puts a changed word back. Two
differently worded generators make its dev splits (`v2-dev`, `v2-dev-b`). `rank` checks a set
against Voice Arena: Spearman's rho between each judged arm's score on the set and its Voice Arena
ZER. Over all 11 judged arms it is 0.47 and 0.52 (synth v1 dev: 0.76). Over the 6 arms with v2t's
word guard it is 0.99 and 0.93 (synth v1: 0.93). The arms without the guard disagree by design:
their model fixes the misheard words, which Voice Arena's judge rewards and synth v2's targets do
not. The guard stays, so the guarded rho is the one that counts.

No other small model beats Qwen at its size with the shipped prompt (dev scores above; synth v2
agrees). Granite 4.2 3B scores below Qwen3.5 4B on both v2 splits at about the same speed, so no
model was judged on Voice Arena.

[`cleanup_distil.py`](cleanup_distil.py) distils the cleanup into Qwen3.5 0.8B with LoRA (rank 16,
every linear layer), on the 192 synthetic training drafts (v1 `train` and v2 `v2-train`, never a
dev split or Voice Arena) whose target, written by Claude Opus 5.5, the guard leaves unchanged.
Opus's targets passed the guard more often than Qwen3.5 4B's own cleanups with its searched prompt
(192 against 179 of 250). The student sees the shipped prompt, so v2t needs only the new weights.
Three epochs took 55 minutes on 64 CPU threads; epoch 2 scored best on all three dev sets.

| Shipped prompt, main's guard | Dev v1 / v2 a / v2 b | Voice Arena ZER | AMEND |
|---|---|---|---|
| Qwen3.5 0.8B | 40.4% / 69.0% / 67.6% | 50.3% | 1.61% |
| Qwen3.5 0.8B, distilled (192 drafts) | 59.3% / 84.7% / 79.3% | 53.6% | 1.23% |
| the same, MLX 4-bit on a Mac | 57.8% / - / - | 53.6% | 1.18% |
| Qwen3.5 2B | 52.2% / 78.0% / 76.4% | 51.7% | 1.23% |
| Qwen3.5 4B | 57.6% / 83.3% / 77.8% | 53.6% | 1.23% |

Paired on Voice Arena, the distilled 0.8B against shipped 2B: +2.0 points (−0.7 to +5.3; 4 clips
better, 1 worse); against shipped 0.8B, +3.3 (0.0 to +6.6). Its median cleanup took 1.24 s on this
CPU against 1.71 s for 2B. The merged model converts with `mlx_lm.convert -q --q-bits 4` (4.5 bits
per weight). On a Mac (3 Dec 2026) the MLX build gave the same Voice Arena ZER (raw 47.7% there:
+6.0, +2.0 to +10.6; against the MLX build of shipped 0.8B, +4.0, +0.7 to +7.9, 7 clips better and
1 worse, unchanged when re-guarded on 24 Dec after #319 and #347); 84% of its synth v1 dev outputs were identical to the GGUF build's, and on 60
of the maintainer's own dictations its cleanup took 0.209 s median and 0.575 s p90, against 0.267 s
and 1.002 s for the shipped 2B and 0.125 s and 0.394 s for the shipped 0.8B. A six-step prompt
search on the distilled model (`opt:cpu-student`, $5.41) raised its dev score from 59.3% to 60.9%
but not its Voice Arena ZER (53.6% either way), so it keeps the shipped prompt.

## Reading the numbers

- **Wait** is seconds from release to the final text: the whole-file decode for an offline
  system, the last push plus flush for a streaming one (everything earlier was fed and decoded
  while "recording"). For `parakeet-v3` it follows v2t's 60 s rule as it was up to 0.5.7.
- **`<system>+chunked`** gives a whole-file system the same 60 s rule. Under 60 s it is the
  whole-file run. From 60 s up, the recording is cut every ~30 s at the quietest 100 ms within 5 s
  of the mark (the splitter mlx-audio's Qwen3-ASR uses for long files), each piece is decoded as
  soon as its cut is known, and only the last piece is left after release. The wait counts any
  piece still queued at release. `grid.py chunk` writes these to `<system>.chunked.jsonl` beside
  the whole-file results; a chunked row is scored but never votes in the dictation consensus, so
  adding one moves no other number. `parakeet-v3+chunked` is what v2t ships since 0.5.8: the app's
  `PieceDecoder` cuts the same way, and gave the same text on the clips checked.
- **`race`** times systems against each other in one process, clip by clip, rotating their order
  each clip, and prints each one's per-clip wait ratio to the first system, per third of the run
  and overall, with the load, free memory and free disk before and after. Use it for any speed
  claim: the waits in a `run` cell move with whatever else the Mac is doing. It decodes whole
  files, so from 60 s up the app's waits are shorter than a race shows (its pieces leave only the
  last one after release); time that path with `grid.py chunk`. A parakeet-coreml system written
  `<system>@<git ref>` runs through v2t's code as it was at that commit (unpacked under
  `$V2T_HOME`, which it requires), so a change can be raced against the code before it. **`agree`** scores one
  system's text against another's, such as a stream against its own whole-file decode.
- **Streaming rows from FluidAudio** are fed one encoder chunk at a time (0.56 s or 0.16 s) and
  decoded as each chunk arrives, rather than in 0.5 s pushes; `step_p50_s` and `step_p90_s` are
  the cost of one chunk's step. Their `peak` is the helper's physical footprint, which leaves out
  weights the Neural Engine holds, so it is not comparable with MLX's. A long stream can fail
  with Core ML's "ANE op async execution has timed out"; the grid then restarts the helper,
  retries the clip once and marks the row `retried`.
- **FluidAudio 0.18.8 (7e73ea3) against 55f65d9**, the iPhone app's revision until 23 Dec 2026: the app's two models over
  the three short sets and Voice Arena (601 clips each), both builds of `fa_helper` taking each clip one after the other on
  Max (M1 Max, 64 GB), first one build leading and then the other. Max was busy, so decode times are given only as the median of
  each clip's own ratio. No set got worse beyond its 95% interval:

  | Words wrong, before → after | ls-clean | ls-other | fleurs-es | Voice Arena | Decode time, after / before |
  |---|--:|--:|--:|--:|--:|
  | Nemotron Unified INT8 | 1.68 → 1.68% | 3.35 → 3.39% | 3.36 → 3.38% | 3.02 → 2.95% | 0.77 to 0.81 |
  | Parakeet v3 | 1.90 → 1.90% | 3.91 → 3.91% | 4.10 → 4.01% | 2.86 → 2.69% | 0.89 to 0.91 |

  The text changes mostly at the end of a clip, where Nemotron used to drop the full stop or question mark: 396 of its 601
  texts ended in one before and 492 do now (Parakeet: 543 and 555). The first load after a fresh start took 28 s before and
  after with Nemotron, 56 and 31 s with Parakeet. Not repeated on an iPhone.
- **Nano's int8 v5 decoder against its fp16 v4**, both behind the int8 encoder, on FluidAudio 0.18.8: the same words within 0.03 points on FLEURS Spanish and
  Voice Arena (301 clips, 2 worse and none better), with a decode 0.69 times as long (median of the clips' ratios, the two decoders in turn on each clip). Every Nano row above ran v4.
  With no language given (`"lang": "auto"`) it finds the language itself: ls-clean 1.45 → 1.45%, ls-other 3.27 → 3.35%,
  fleurs-es 3.62 → 3.72%, Voice Arena 2.17 → 2.14%. On 1.5 and 3 s cuts of 75 English and 75 Spanish clips, no text
  changed by more than a word.
- **RTF** is compute over audio. A streaming system needs it well under 1 to keep up live.
- Streaming sessions are fed 0.5 s at a time and drained between feeds; the drain for mlx-audio
  sessions reads their queue state, which is pinned to mlx-audio 0.5.7.

What the grid found for long dictations, Parakeet in 30 s pieces against today's stream, is in
[internal/streaming.md](../../internal/streaming.md#would-30-s-pieces-beat-the-5-s-stream-for-long-dictations).
