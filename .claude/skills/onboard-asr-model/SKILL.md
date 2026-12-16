---
name: onboard-asr-model
description: "Onboard a new speech recognition model into voice2text's benchmarks: find its ports, register it, run it on the ASR grid and the noise sets, place it on the Pareto front, score it for dictation on Voice Arena alone, with cleanup and in its clean mode, port it to the app runtime, measure it on the iPhone, and write up the results. Use when Luis names a new ASR model to try, asks how a model compares, how it does on Voice Arena or the dictation leaderboard, or where it sits on the Pareto, or asks to onboard one."
---

# Onboard an ASR model

Worked example: Cohere Transcribe 2 Nano, Dec 2026 (#275, PRs #289, #301, #302, #303). Each step names the file
that owns it; read that file's docstring or README section before running it.

## 1. Find the model and every port of it

- Read the model card: parameters, licence, languages, disk size, reported numbers (Open ASR Leaderboard version,
  the vendor's own runs), and any built-in modes (verbatim/clean transcripts, prompts, language detection).
- List the ports before claiming there are none: Hugging Face search with
  `--tag base_model:quantized:<org>/<model>` and `base_model:finetune:<org>/<model>` (Core ML, MLX, GGUF, ONNX).
  Note which are official (the vendor's org) and which run on our runtimes: FluidAudio (Core ML, the app's
  runtime) and mlx-audio (the grid pins a version; check what the port needs).

## 2. Register it

- `utils/model_intake/models.toml`: a `[models.<id>]` entry (label, short, params_b, licence, languages, reported
  numbers with their source) and a `[systems.<id>]` entry (engine, precision, disk_gb).
- The engine must be in `ENGINES` in `utils/model_intake/intake.py`, or the notebook raises a KeyError.
- `utils/asr_grid/plot_pareto.py`: add it to `SYSTEMS` (label, disk GB).

## 3. Run it on the grid (Max)

- Add a system to `utils/asr_grid/grid.py` (an engine class whose `run` returns the text, the wait and
  `peak_mem_gb`; on MPS read `torch.mps.driver_allocated_memory()` after each clip). Its Python env lives in
  `~/.v2t/eval/grid-envs/<env>` on Max.
- Run on Max, one heavy run at a time (`pgrep -f grid.py`, `memory_pressure | tail -1` first): the three short sets
  (ls-clean, ls-other, fleurs-es, 150 clips each) beside Parakeet v3 Core ML in the same pass, then the transit and
  Tube noise sets (`run_transit.sh`). Mutagen can lag: if an edit has not reached Max, scp it.
- Score with `score_set`; `just intake` shows every cell on one screen.

## 4. Pareto and write-up

- The Pareto WER is the mean of the three short sets; check each per-set gap against the 95% intervals before
  calling it better or worse. Draw charts with direct labels and marker shapes, never colour alone.
- Add a system row to `utils/asr_grid/README.md` and an entry to `internal/faq-evidence.md` (short answer first,
  sources, Created/Verified line). Recompute every number in prose from the scores file before posting.

## 5. Dictation leaderboard (Voice Arena)

Where a model sits for dictation, raw and cleaned, comes from Voice Arena's 151 public Dictation Bench clips
(`utils/asr_grid/voicearena.py fetch` puts them under `~/.v2t/eval/voicearena`, CC BY-NC, never in the repo;
`grid.py prepare` then writes the `voicearena` set, 16 kHz copies in `clips-16k/`).

- Decide its kind: **ASR alone** (a verbatim transcript), **built-in clean mode** (it drops fillers itself, such as
  Cohere Transcribe 2's `transcript_mode="clean"` or Bark 3.0 Clean), or both as two grid systems (`<id>` and
  `<id>-clean`, the mode after `#` in the repo string). Add it to `ASR` in `utils/asr_grid/leaderboard.py` (label,
  GB on disk, kind).
- On Max: `grid.py run --system <s> --set voicearena`, then `leaderboard.py csv --system <s>`.
- Cleanup pairing: `cleanup_hillclimb.py run --variant casual --model 0.8b --set va@<s>` (and `--model 2b`), then
  `cleanup_hillclimb.py va-csv --set va@<s> --run casual@0.8b`, which writes `data-asr-<s>+casual@0.8b.csv`. Every
  ASR, clean mode included, gets an ASR + cleanup arm. Run cleanup after the ASR runs, never beside them: its
  seconds go into the setup's wait.
- Free first: `leaderboard.py board --proxy` scores every arm against the intended text after normalisation.
- The judge needs Luis's yes on every route. Count the new drafts (the judge's cache already holds every prompt it
  has answered), price them at $0.03 to $0.06 a call, and ask Luis in a questionnaire before any judge run.
  Recommend `voicearena.py judge --provider subscription --data data-asr-<s>+casual@0.8b.csv` on a Mac signed in
  to Claude Code: it runs the same judge through `claude -p`, costs no API money and still uses up the plan's
  limits, so it needs the same yes. Pass `--provider subscription` explicitly; the default is still
  `--provider vertex` (paid, needs a Vertex project), and `--provider openrouter` is the paid route where none is
  set. The judge reads and writes only `~/.v2t/eval/voicearena` (or `$V2T_VOICEARENA`) on the Mac it runs on,
  so if that is not Max, first copy the `data-asr-*.csv` files (the ASR-alone ones too, which the board checks
  against) and `judge_cache.jsonl` from Max's folder into the same folder there. The scores land beside them
  (`scored-asr-*.csv` with a `.judge.json` sidecar, and the grown `judge_cache.jsonl`): run
  `voicearena.py report --scored scored-asr-<s>+casual@0.8b.csv` and `leaderboard.py board` on that Mac, or copy
  those files back to Max's folder first.
- Write up: the table and figure in `utils/asr_grid/README.md`'s "Dictation leaderboard" section, and the FAQ.

## 6. Port it to the app runtime

- Run the Core ML port through FluidAudio on the Mac grid (`utils/asr_grid/fa_helper`) and compare it with the
  reference implementation on every set; it should match within a few tenths of a point.

## 7. Measure it on the iPhone

- `utils/phone_bench`: a new runtime needs every item in its README's "Adding a runtime" list, plus a job file in
  `jobs/` (ABBA blocks against Parakeet v3).
- Stage out of tree (`~/.v2t/eval/phone-bench-<model>`, `tools/clips_from_grid.py` for `Res/clips`) and copy the
  scripts from `origin/main` right before pushing: a stale `phone_common.py` refuses the job with
  "unknown runtime".
- Model folder in `~/.v2t/eval/phone-models/<org>__<repo>`. Luis plugs in and unlocks the phone, then puts the app
  under Guided Access: ask him in a questionnaire, then `phone_push.py` and `phone_sync.py <job> --watch 120`.
- Score the rows with the grid's OASR `normalise` and `edits` against the grid sets' references
  (`~/.v2t/eval/grid/sets/<set>.jsonl` on Max). Report the thermal state per arm: a hot phone slows both arms.
