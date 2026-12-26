---
name: v2t-transcribe
description: >
  Turn an audio or video file into text on-device with `v2t transcribe`
  (voice2text, Parakeet v3 on Core ML, Apple silicon). Use for any "transcribe this
  file/audio/recording/voice note" request, for one file or many, and whenever a
  task needs the text of a recording rather than the microphone. Covers the
  command forms, verbatim vs LLM cleanup, stdout/clipboard behaviour, history,
  speed, and what to do when v2t or ffmpeg is missing. Triggers: "transcribe",
  "transcribe this", ".m4a/.opus/.wav/.mp3 to text", "what does this recording say".
allowed-tools:
  - Bash
  - Read
---

# Transcribe a file with v2t

`v2t transcribe` runs speech-to-text fully on-device. **Never upload audio to a cloud STT API**
(OpenAI, Deepgram, …), even when a key is in the environment — ask first if a cloud service seems
genuinely necessary.

## The command

```bash
v2t transcribe "<file>"                  # transcript → stdout (+ clipboard when interactive)
v2t transcribe "<file>" > notes.txt      # redirected: clean text, no clipboard copy
v2t transcribe a.m4a b.opus              # several files, each under a `# filename` heading
v2t transcribe --clean "<file>"          # add the LLM cleanup pass (off by default)
v2t transcribe --casual "<file>"         # cleanup, punctuation + fillers only (implies --clean)
v2t transcribe --strict "<file>"         # cleanup with restructuring
v2t transcribe --model cohere-nano "<file>"  # try another speech model
```

16-bit PCM WAV at 16 kHz needs no converter. Anything else ffmpeg reads works, including `.m4a`, `.mp3`, `.opus` and video. `--model` and `--backend` are aliases: choose one of `parakeet-v3-coreml`, `qwen3-asr`, `cohere-nano` or `bark-3.0-pro` (English only, macOS 15 or later). `--config PATH` selects another settings file.

## What to expect

- **No cleanup by default.** Pass `--clean` only when the user wants tidied prose. By default, cleanup runs locally. If `cleanup.engine` is `ollama`, check `ollama.url` before sending text or dictionary terms to another machine.
- **Progress on stderr, transcript on stdout.** Each file has a summary with its word count, processing time and speed relative to real time. Capture stdout alone to get plain text.
- **One process, many files.** The model loads once per invocation, so pass every file to a single
  command instead of looping or running parallel processes.
- **History.** Every result is a row in `~/.v2t/history/history.sqlite` (table `transcriptions`)
  with its source path, unless the user set `save_history = false` in `~/.v2t/config.toml`.
- **Recovering a cut dictation.** The app keeps the last 10 hotkey recordings under
  `~/.v2t/run/recordings/` (named `<UTC timestamp>-<history id>.wav`; `behavior.keep_audio_count`
  controls how many and `keep_last_audio = false` turns it off), with `~/.v2t/run/last-recording.wav`
  always pointing at the latest one, so `v2t transcribe ~/.v2t/run/last-recording.wav` (or any file
  in `run/recordings/`) redoes a dictation that came out short.
- **Reading it back.** `v2t history` lists recent entries with timings, `v2t history <term>` searches
  raw and clean text, `--json` re-emits rows. For anything else, `sqlite3` on the database:
  dictation rows also carry `device`, `loud_frac` and `outcome`, which is where a silent microphone shows.
- **Dictionary.** Names and jargon in `~/.v2t/dictionary.txt` guide Parakeet v3 and the optional cleanup pass (`--clean`). Only `heard => written` lines are deterministic and they apply even without cleanup. `v2t dictionary add <term>`. To turn a transcript's mishearings into entries and prove
  they fire, follow the `v2t-dictionary` skill next to this one.

Long recordings can take a while — run them in the background rather than blocking, and read the
summary line when they finish.

## When it isn't there

| Symptom | Fix |
|---|---|
| `command not found: v2t` | On Apple silicon with macOS 14 or later, open Voice2Text from Applications and check that `~/.local/bin` is on `PATH`. Without the app, `uv tool install voice2text` installs the same compiled engine. |
| `v2t update` reports an old uv install | `uv tool install --upgrade voice2text`. To try a local `just app` build, use `build/Voice2Text.app/Contents/MacOS/v2t` directly. |
| Missing ffmpeg | `brew install ffmpeg` for files other than 16-bit PCM WAV at 16 kHz |

## Beyond one file

Pulling recordings out of Apple Voice Memos, categorising transcripts, and filing them into Drafts
or GitHub issues is a separate workflow that lives outside this repo — it calls `v2t transcribe`
for the transcription step.
