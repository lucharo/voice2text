# Benchmarks

Compare the recorded Mac and iPhone measurements. Transcription, cleanup and word preservation
are separate tests.

<div class="v2t-bench" data-v2t-bench data-source="../assets/benchmarks.json" markdown="0"><p class="bench-loading" role="status">Loading recorded measurements…</p></div>

<noscript><p><a href="../assets/benchmarks.json">Download the recorded benchmark data (JSON).</a></p></noscript>

## Mac speech model intake notebook { #marimo-notebook }

Explore all 32 recorded Mac speech-to-text runs across 16 models and 7 engines (accuracy vs wait,
accuracy vs disk size, parallel trade-offs, reported vs local scores, engine matrix and raw table).
This notebook covers **Mac speech recognition only**; iPhone transcription and cleanup benchmarks
stay separate above.

- **Measured:** 29 September – 29 October 2026 on one Apple M4 Pro (one model on the GPU or Neural Engine at a time).
- **Datasets:** 8 public labelled sets — LibriSpeech clean, other and long; FLEURS Spanish; AMI far-field (room mic) and headset (AMI-Cleaned); Earnings22 original chunks and cleaned (6 whole calls). Personal dictations and audio are excluded.
- **Scorer:** Open ASR Leaderboard normalisation and compound-merging word alignment (`utils/asr_grid/oasr`).

<div class="intake-toolbar" markdown="0">
  <a class="intake-action intake-action--primary" href="../intake/" target="_blank" rel="noopener">Open full-page ↗</a>
  <a class="intake-action" href="../assets/intake-snapshot.json">Download snapshot (JSON)</a>
  <a class="intake-action" href="https://github.com/lucharo/voice2text/blob/main/utils/model_intake/intake.py" target="_blank" rel="noopener">Notebook source</a>
</div>

<div class="intake-frame-wrap" markdown="0">
  <iframe class="intake-frame" src="../intake/" title="Mac speech-to-text model intake notebook (read-only)" loading="lazy"></iframe>
</div>

<noscript><p><a href="../intake/">Open the read-only STT model intake notebook</a> or <a href="../assets/intake-snapshot.json">download the aggregate snapshot (JSON)</a>.</p></noscript>

Run the original live notebook locally against `~/.v2t/eval/grid` with `just intake`
(`uvx marimo run --sandbox utils/model_intake/intake.py`). When no local grid exists, the same
notebook falls back to the committed `utils/model_intake/snapshot.json`.

## Devices tested { #on-the-iphone }

All phone benchmarks ran on an iPhone 16 Pro, in a separate benchmark app. The iOS app was also tried on an iPhone 17 Pro. See [iPhone and iPad](iphone.md) for setup and device limits. These measurements do not establish performance on other devices or newer app builds.

## Keyboard correctness

Unit and Simulator tests cover typing rules, the dictionary and Swift/Python cleanup-guard parity.
Synthetic swipe traces test decoder quality. Real-finger accuracy, iPad device behaviour and phone
keystroke latency have not been benchmarked.

??? note "Methods and sources"

    - [Mac and iPhone speech results](https://github.com/lucharo/voice2text/issues/85#issuecomment-6485101617): human-labelled clips, scored with the Open ASR Leaderboard's normalisation. Mac datasets stay separate. The iPhone comparison uses the same 450 clips for both offline int8 models.
    - [Cleanup fidelity](https://github.com/lucharo/voice2text/issues/67#issuecomment-6444626974): 600 Parakeet transcripts, 150 each from LibriSpeech clean, other, AMI-SDM and Earnings22. Whisper-normalized WER counts word errors; formatted Earnings22 also counts case and punctuation. Apple's dictation-framed model is shown before and after the word guard.
    - [Cleanup pipeline timing](https://github.com/lucharo/voice2text/issues/67#issuecomment-6485264663): the completed 600-pair Qwen2.5-0.5B comparison, superseding the earlier partial runs. Core ML LUT6 and MLX 4-bit use different weight formats.
    - [Other cleanup models tested](https://github.com/lucharo/voice2text/issues/67#issuecomment-6449535063): exploratory trials, whose latencies are not ranked together here.

    These charts reproduce published October 2026 tables. The
    [benchmark harness and resource hashes](https://github.com/lucharo/voice2text/tree/main/utils/phone_bench)
    are committed, but the input bundle and per-clip outputs are not. Those raw files were unavailable
    during this docs rebuild, so the scores have not been independently recomputed. One phone's results
    do not establish performance on other devices.

---
<!-- doc-audit:last-reviewed -->
_Last reviewed: 2026-12-13 · verified against code and bundled Mac intake snapshot._
