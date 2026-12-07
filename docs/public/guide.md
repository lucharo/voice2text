# Guide

## Transcribe a file

File transcription requires [ffmpeg](https://ffmpeg.org/download.html). With [Homebrew](https://brew.sh), install it using `brew install ffmpeg`.

```bash
v2t transcribe memo.opus
v2t transcribe memo.opus > notes.txt
v2t transcribe --clean memo.opus
```

In a terminal, the first command prints the transcript and copies it to the clipboard. Redirecting the output writes plain text without copying it. Audio and video formats supported by ffmpeg work; pass several paths to transcribe several files.

Files skip LLM cleanup by default. `--clean` enables it; dictionary replacements still apply either way.

## Casual or strict cleanup

| Mode | Intended edit |
|---|---|
| Casual, the default | Punctuation, capitals, repeated words, "um" and "uh" |
| Strict | Also remove false starts and restructure sentences |
| Off | Skip the cleanup model |

Turn cleanup on or off and pick its model under **Models** in the Voice2Text window (**Open Voice2Text…** in the menu). New installs start with cleanup off. Choose a mode in the menu's **Settings**, or for one terminal run:

```bash
v2t --strict
v2t --no-cleanup
```

Cleanup can make mistakes. Casual mode uses a word guard to limit changes; chunks that fail length or token-limit checks fall back to the raw transcript. Review important text. [Benchmarks](benchmarks.md) separates cleanup fidelity from speech recognition.

## History

```bash
v2t history
v2t history --last 3 --raw
v2t history standup
```

History keeps raw and cleaned text with timings and input details. In the menu app, the **History** button opens the window's History page: search, switch between the cleaned and the raw text, and copy any dictation. The last-transcription row in the menu copies the newest dictation, to recover text that landed in the wrong window.

By default, v2t keeps the last 10 recordings under `~/.v2t/run/recordings/` (named `<UTC timestamp>-<history id>.wav`, and shown in `v2t history`), with `~/.v2t/run/last-recording.wav` pointing at the latest one. To transcribe the latest again:

```bash
v2t transcribe ~/.v2t/run/last-recording.wav
```

Adjust `behavior.keep_audio_count`, or turn off `behavior.save_history` or `behavior.keep_last_audio` in the [config](reference/config.md) to stop keeping those records.

## Dictionary

Add preferred spellings for names and jargon:

```bash
v2t dictionary add Parakeet
v2t dictionary add "my sequel => MySQL"
v2t dictionary apply transcript.txt
```

A plain term is a hint to the cleanup model. A `heard => written` entry applies a case-insensitive replacement after cleanup, including when cleanup is off. Replacements apply longest heard side first, so `new york => NYC` runs before `york => Yorkshire`, and a second line for the same heard side is ignored. `apply` lets you check replacements on a text file, or on standard input when no file is given.

The menu app keeps `dictionary.txt` the same as the iPhone and iPad app's dictionary through your private iCloud database (**Dictionary → Sync with iCloud**, on unless you turn it off). An edit to the file, by hand, by an agent or with `v2t dictionary add`, goes up within a few seconds while the app runs, and changes from your other devices arrive within five minutes. Each entry is last writer wins, a deletion reaches the other devices too, and comment lines stay on the Mac. It needs the notarised app from `brew install --cask voice2text` and an iCloud account on the Mac; a menu app built with `v2t menubar install` cannot use iCloud and says so under **Dictionary**.

## Coding agents

Give Claude Code, Codex or Pi the `v2t-transcribe` and `v2t-dictionary` skills, and a line telling them you dictate so they offer to add misheard words to your dictionary:

```bash
v2t agents
v2t agents install skills claude
v2t agents install line claude
v2t agents remove line claude
```

The harnesses are `claude`, `codex` and `pi`. The **Agents** page in the Voice2Text window does the same with one click. Nothing is written until you ask; the line ends with `<!-- voice2text -->`.

See the [CLI reference](reference/cli.md) for the full commands and options.

---
<!-- doc-audit:last-reviewed -->
_Last reviewed: 2026-11-11 · commit `641c3a0` · verified against code._
