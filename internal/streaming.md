<!-- Maintainer-only. Never built into the docs site; public pages never link here. -->

# Streaming: evidence

The user-facing explanation is `docs/public/how-it-works.md`. These are the measurements and reasoning behind it, as recorded when the rule shipped.

## How do I turn streaming transcription on or off, and what does it actually change?

**Update (after 0.5.16, #19):** the stream and `streaming_mode` are gone. Every backend but Whisper
decodes the held recording in pieces (`PieceDecoder`); Parakeet on MLX keeps a recording under
`WHOLE_FILE_S` (60 s) whole for release and previews it for the menu bar, as the stream used to.
The answer below is the record of 0.3 to 0.5.16.

**Short answer:** It was on by default with the Parakeet backend: `streaming_mode = "hacky"` under
`[transcription]`, or `v2t --streaming-mode hacky`; `off` restores decoding after release. While the
hotkey is held the recogniser is fed every 5 s and the menu bar shows *Recording… N words*. Under
60 s the recording is still decoded whole-file on release, so the text and timing are what `off`
gives. From 60 s (0.5.8 on) the stream closes and the recording is decoded whole in ~30 s pieces
while the key is held, so release waits on the last piece only (next entries). Cleanup latency is
unchanged either way. Whisper has no streaming path and always decodes after release.

From 0.3 to 0.5.7 the streamed text itself was kept from 60 s. On the 2026-09-08 bench that cut the
wait after release from about 1.4 s median (4.7 s p90, 111 s worst case on a 12-minute clip) to
about 0.33 s, at the cost of slightly different text (0.7% fewer words at the median, 5% at the 10th
percentile).

### Sources

- [`STREAM_CHUNK_S`, `STREAM_TAKEOVER_S`, `PIECE_S`](https://github.com/lucharo/voice2text/blob/v0.9.1/v2t/backends.py) — the constants and the
  measurements that picked them.
- [`process_live`](https://github.com/lucharo/voice2text/blob/v0.9.1/v2t/app.py) — the feed loop and the 60 s takeover to pieces.
- [Streaming benchmark](../utils/wisprflow_benchmarking_profiling/README.md) — `--streaming`
  reports the latency left after release and the disagreement per duration bucket.

_Created: 2026-09-08 · Verified: 2026-09-08 (208 clips, M4 Pro, PR #17) · Updated: 2026-10-06 (0.5.8)._

## Why is the streamed text not identical to whole-file decoding, when it is the same model?

**Short answer:** Same weights, different attention. Parakeet's FastConformer encoder is
bidirectional: every audio frame attends to the whole clip, so offline decoding needs all the audio
first. parakeet-mlx's `transcribe_stream` swaps that for a ±20 s local window plus a cache, and
normalises the log-mel features per push, neither of which the offline checkpoint was trained for.
That is where the drift comes from, and why the mode is called `hacky`. Push size does not change
the latency (a push costs ~0.3 s whatever its length, because the context is re-encoded each time)
but it does change accuracy: on 208 clips 1 s pushes disagreed with whole-file decoding by 0.156 of
the words at the median, 5 s pushes by 0.062. A decoder-only model such as GPT-2 has none of this:
causal attention only looks left, so generating token by token is the batch computation split in
time. A `clean` mode would use a checkpoint trained to stream (NVIDIA's `parakeet-unified` or the
cache-aware Nemotron streaming models); none is in MLX yet. (Correction, 2026-10-06: mlx-audio
0.5.7 runs `nemotron-3.5-asr-streaming-0.6b` as a cache-aware stream, and the ASR grid includes it.) Whisper's encoder is also bidirectional
over a fixed 30 s window and mlx-whisper exposes no cached path, so streaming it would mean
re-encoding the last 30 s every second.

### Sources

- [`ParakeetStream`](https://github.com/lucharo/voice2text/blob/v0.9.1/v2t/backends.py) — the wrapper around `transcribe_stream(context_size=(256, 256), depth=1)`.
- [Issue #19](https://github.com/lucharo/voice2text/issues/19) — the clean-mode candidates and the
  MLX gap.
- [Issue #12](https://github.com/lucharo/voice2text/issues/12) and
  [PR #17](https://github.com/lucharo/voice2text/pull/17) — the measurements behind the numbers.

_Created: 2026-09-08 · Verified: 2026-09-08._

## Would 30 s pieces beat the 5 s stream for long dictations?

**Short answer (measured 2026-10-06, shipped in 0.5.8):** yes, with the same model. From 60 s up, decoding
the recording in pieces of about 30 s, cut at the quietest 100 ms near each mark and decoded whole
while the key is still held, is both more accurate and quicker on release than the 5 s stream v2t kept until 0.5.7:

| Parakeet on ls-long (40 labelled clips, 65–286 s) | WER | wait p50 | p90 | max |
|---|--:|--:|--:|--:|
| v3, 5 s stream (v2t to 0.5.7) | 5.3% | 0.46 s | 0.75 s | 1.75 s |
| v3 in pieces | 2.3% | 0.28 s | 0.54 s | 0.68 s |
| Ultra, 5 s stream | 3.4% | 0.41 s | 0.60 s | 1.01 s |
| Ultra in pieces | 2.3% | 0.33 s | 0.59 s | 0.94 s |

On 86 long dictations (no ground truth, so disagreement) v3 in pieces gave 5.9% against 8.3% for the
stream. Ultra adds nothing over v3 once both run in pieces on labelled audio; it disagrees less on
dictations (5.2% against 6.1% on all 208), which is agreement, not correctness. The release wait
depends on the last piece (at most about 35 s of audio) while decoding keeps up in real time; a
slower model falls behind and the queued pieces add to the wait.

Earlier waits from the grid swung between runs (v3 in pieces: p90 0.54 s, 1.48 s): `grid.py` never
returned MLX's buffer cache, which grew about 3.5 GB per long clip until the 48 GB Mac swapped. The
table comes from the run that clears it between clips, with no swap-outs; the stream baseline ran
before and after the piece runs and agreed (p50 0.50 s, then 0.46 s).

**Decision (Luis, 2026-10-06):** build pieces with v3, the model v2t already ships. Shipped in
0.5.8 (`PieceDecoder` in `v2t/backends.py`). On three ls-long clips (65, 137 and 286 s) fed through
the app's own `process_live` with the real model, the pasted text was identical to the grid's
`parakeet-v3+chunked` text.

**Worth watching: Parakeet Ultra.** Moondream's post-training of Parakeet v3 (September 2026): the
same 0.6B architecture, CC-BY-4.0, so parakeet-mlx loads it as a drop-in. The MLX copy
the grid used, `selcukkubur/parakeet-ultra-mlx`, is one person's conversion;
`beshkenadze/parakeet-ultra-mlx-fp16` is the other (October 2026). It beats v3 when both stream
(3.4% against 5.3% on ls-long) and ties it in pieces, so it is worth a look if v2t ever keeps the
stream for some lengths, or once an official MLX release appears.

### Sources

- [ASR grid README](../utils/asr_grid/README.md) — `grid.py chunk` and the `ls-long` set.

_Created: 2026-10-06 · Verified: 2026-10-06._

## Can a streaming model replace the backend's previews without touching the text?

**Short answer (measured 2026-10-29, #19):** yes. `transcription.preview = "nemotron"` runs NVIDIA's
Nemotron-Labs Unified ASR 0.6B as a stream beside the backend, for the live words only; the pasted
text still comes from the backend's pieces. In the app the live text changed every 0.63 s against
1.13 s for Parakeet's own previews, and the pasted text was the same as one direct decode on every
replay.

**Why a Python port, not a Swift helper.** FluidAudio's `StreamingUnifiedAsrManager` (55f65d9) is
only a mel front end, an 87-line windower and a greedy RNNT loop around three Core ML models.
`v2t/nemotron.py` ports those onto coremltools, as `v2t/coreml.py` already does for Parakeet, so the
preview runs in the engine's own processing thread with no second process to build, ship, start,
feed and restart. The port is checked against FluidAudio itself: on 52 clips (10 each of
LibriSpeech clean and other, FLEURS Spanish, Earnings22 and AMI far-field, plus two LibriSpeech
recordings of 186 and 207 s) its final text and its sampled partial texts were identical to
`fa-helper`'s, token for token (`utils/nemotron_preview/parity.py`). Accuracy is therefore #85's:
WER 1.71 / 4.06 / 5.21 / 9.08 / 32.18% on ls-clean, ls-other, fleurs-es, earnings22 and ami-sdm
against 1.71 / 3.95 / 5.45 / 10.75 / 32.94% for the removed Parakeet stream.

**In the app** (`utils/nemotron_preview/replay.py`): five recordings of 20 to 69 s replayed in real
time through `process_live` with Parakeet v3 on Core ML, the live transcript on, the two preview
arms interleaved clip by clip with the order rotated; two of the five are the maintainer's own
dictations (69 s crosses the 60 s mark). M4 Pro, every run under `taskpolicy -b nice -n 19`, 5-minute
load 14.6 to 17.1, 50 to 55% memory free, 12 GB of disk free (one round).

| | live text changed every (median) | first words after | wait after release (median) | pasted text = direct decode |
|---|--:|--:|--:|--:|
| backend previews | 1.13 s | 1.3 s | 0.27 s | 5 of 5 |
| Nemotron | 0.63 s | 1.9 to 3.2 s | 0.23 s | 5 of 5 |

Nemotron's 360 steps took 52 ms at the median, 142 ms at p90 and 856 ms at worst (background QoS
on a loaded Mac; #85 measured 35 to 47 ms at normal priority), so each 0.56 s chunk is decoded
before the next arrives. Its first words come later because its first window needs 1.12 s of audio
and only words that are final are shown. No step timed out in this run; when the Neural Engine
does time out a prediction (seen in #85's grid), the encoder is loaded again and the step retried
once, and a second failure turns the preview off for that recording only. The wait after release
is one round and not a claim: the preview runs only while the key is held.

### Sources

- [`v2t/nemotron.py`](https://github.com/lucharo/voice2text/blob/v0.9.1/v2t/nemotron.py), [`app.process_live`](https://github.com/lucharo/voice2text/blob/v0.9.1/v2t/app.py).
- [Issue #85](https://github.com/lucharo/voice2text/issues/85) — the model's grid results; PR #86
  for `fa-helper`.
- `~/.v2t/eval/nemotron-preview/` — `parity-sets.log`, `replay-1.jsonl`.

_Created: 2026-10-29 · Verified: 2026-10-29._
