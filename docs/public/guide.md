---
title: Mac app
description: "Daily Mac use: menu bar, floating pill, per-app cleanup, recent dictations at the cursor, file transcription, dictionary sync and coding agents."
---

# Mac app

Everything you use day to day on an Apple Silicon Mac: the menu bar, the floating dictation pill, per-app cleanup, recent dictations, file transcription, your synced dictionary and coding-agent skills.

## Menu bar and window

Click the menu-bar icon for the panel. On top: what v2t is doing, and a switch that turns it on or off. Below that:

- **Last dictation**: click it (or press **⌘C** while the panel is open) to copy it.
- **Speech, Cleanup, Microphone and Pill**: a tile each, with what is in use now. Click one to change it. A change applies in place once any dictation under way finishes.
- **History, Dictionary and Settings** open that page of the window. **More** has the rest: recent dictations, quick settings, the config folder, the log, **Restart v2t** and **Quit**. **⌘,** opens the window, **⌘R** restarts v2t and **⌘Q** quits.

Anything that needs you shows as a card above the last dictation, only while it does:

- **A silent microphone**: a dictation held almost no speech-level sound, for example because a Bluetooth headset's call link dropped. The card stays until the next good recording and opens Sound → Input.
- **An update**: the menu-bar icon shows an up-arrow badge, and one click updates and restarts v2t. **More › Release Notes** says what is new.
- **Another v2t**: a terminal `v2t` is running, or left a stale lock after its terminal closed. One click stops it and starts the app's own.
- **A permission** v2t does not have yet.
- **What went wrong**, when v2t could not start or could not write a dictation. A click opens the log.

The **Voice2Text** window has five pages: **General** (the key, microphone, pill, live words, a field to try it, Start at login), **Models** (the speech and cleanup models in use, each with a **Change** menu), **Dictionary** (words to spell exactly and replacements, with iCloud sync), **History** (search; each dictation with its timings, the app it went to, **Heard** for the words before cleanup, and **Copy**), and **Agents** (install skills and notes for coding agents).

### Choose the microphone

**General › Microphone**, like the menu's **Microphone** tile, lists the microphones connected now. **System default** follows the input chosen in System Settings → Sound; any other choice stays on that microphone whatever macOS switches to, so connecting AirPods no longer moves your dictations to them. While the chosen one is not connected, v2t records with the system default, the pill says so once, and it goes back when the microphone does. If it is unplugged while you speak, the same dictation goes on with the system default. The wake phrase always listens through the Mac's own microphone. From a terminal: `v2t config set audio.device "MacBook Pro Microphone"`, or `""` for the system default.

## Floating pill and recent dictations

While you speak, a small pill sits near your text cursor (or at the bottom of the screen, or hidden — pick under **Pill** in the menu) with a live waveform and an elapsed-time counter (`0:00`, `0:14`, `1:05`). It renews across macOS Spaces and full-screen apps, and shows startup states (**Starting…**, **Loading speech model…**, **Restarting…**).

Press **⌃⌥V** in any app — browsers and Electron apps included — or choose **Recent Dictations…** in the menu to open a small list of your last 10 dictations right at your text cursor:

- Click a row, or press **Return** or **1**–**9**, to paste it at the cursor without losing your clipboard.
- Hold **Option** while clicking, or press **⌘C**, to copy it instead.

## Casual or strict cleanup { #casual-or-strict-cleanup }

| Mode | Intended edit |
| --- | --- |
| **Casual** (default) | Punctuation, capitals, repeated words, fillers ("um", "uh", "like", "you know", "I mean", "kind of"), restarted false starts, spoken emails/URLs/file names/code names, joined acronyms ("C L I" → "CLI") and formatted amounts |
| **Strict** | Also restructure sentences more heavily |
| **Off** | Skip the cleanup model (dictionary replacements, acronym joining and [spoken quotation marks](#quotation-marks) still run) |

Choose **By app**, **Off** or **Every app**, and the cleanup model, under **Models › Cleanup** in the Voice2Text window. New installs start with **By app** (see [Per-app cleanup](#per-app-cleanup)). Choose **Casual** or **Strict** under **More › Quick Settings**, or set the mode in Terminal with `v2t config set cleanup.mode strict`. To turn cleanup off, use `v2t config set cleanup.enabled false`. [Reload the settings](reference/config.md#live-reload) after changing them in Terminal.

### Per-app cleanup { #per-app-cleanup }

With cleanup turned on, **By app** in the window's cleanup picker (**Choose Mode by App** under **More › Quick Settings**, `cleanup.per_app = true`, on by default) picks raw vs cleaned text by the app in front when you start speaking; **Every app** cleans up everywhere:

- **Terminals, code editors and coding agents** (Terminal, iTerm2, Ghostty, Warp, WezTerm, kitty, Alacritty, Hyper, Rio, Tabby, VS Code, Cursor, Zed, Xcode, Windsurf, Sublime Text, Claude, Codex, fluide) default to **Raw** (`none`), so shell commands and prompts stay verbatim.
- **Messaging, email, browsers and other apps** default to **Cleanup** (`cleanup`).
- With global cleanup off, every app gets raw text regardless of its per-app setting.

Switch the app in front under **For \<App\>** in the menu's **Cleanup** tile, edit `[cleanup.apps]` in [config.toml](reference/config.md), or run:

```bash
v2t config set cleanup.apps.Ghostty cleanup
v2t config set cleanup.apps.Slack none
v2t config set cleanup.apps.Slack default   # reset to built-in default
```

Cleanup can still make mistakes. Casual mode uses a word guard that preserves spoken numbers (including signs, decimals, currencies and units) and reverts unexpected edits back to what you said; chunks that fail length or token-limit checks fall back to the raw transcript. Review important text. [Benchmarks](benchmarks.md) separates cleanup fidelity from speech recognition.

## Quotation marks { #quotation-marks }

Say "quote unquote" before the words, or "quote" before and "unquote" after them. It works with cleanup on or off, on the Mac and the iPhone:

| You say | v2t writes |
| --- | --- |
| I tried the quote unquote quick fix | I tried the "quick fix" |
| the quote unquote experts say no | the "experts" say no |
| she said quote we ship it on Monday unquote and left | she said "we ship it on Monday" and left |

"Quote unquote" doesn't say where the quotation ends, so v2t marks at most two words, plus a "the" or "my" before them, and stops earlier where the sentence goes on. "Quote" on its own is never changed ("get a quote"), and "quote unquote" stays when nothing that can be quoted follows ("the sign says quote unquote"). It works in English only.

## Transcribe a file { #transcribe-a-file }

v2t reads 16-bit PCM WAV files at 16 kHz directly. For other formats, install [ffmpeg](https://ffmpeg.org/download.html) (`brew install ffmpeg`).

```bash
v2t transcribe memo.opus
v2t transcribe memo.opus > notes.txt
v2t transcribe --clean memo.opus
```

In a terminal, the first command prints the transcript and copies it to the clipboard. Redirecting output writes plain text without touching the clipboard. Any audio or video format supported by `ffmpeg` works. v2t cuts long recordings at quiet moments. To try another [speech model](engines.md#speech-engines) for just one file, run `v2t transcribe --model cohere-nano memo.opus`.

Files skip LLM cleanup by default; `--clean` (or `--casual` / `--strict`) enables it. Dictionary replacements apply either way.

## Local OpenAI-compatible server { #local-server }

Other apps on your Mac can share v2t's on-device speech model over OpenAI's transcription API:

```bash
v2t serve
curl -s http://127.0.0.1:8178/v1/audio/transcriptions -F file=@memo.m4a
```

Point any OpenAI-compatible client's base URL at `http://127.0.0.1:8178/v1`. Audio stays on your Mac, dictionary replacements apply automatically, and `Host`/`Origin` checks block DNS rebinding from external websites. See [`v2t serve`](reference/cli.md#serve) for options and routes.

## History { #history }

```bash
v2t history
v2t history --last 3 --raw
v2t history standup
```

History stores raw and cleaned text with timings and audio-rate diagnostics in `~/.v2t/history/history.sqlite`. In the menu app, **History** opens the searchable History tab; **⌃⌥V** opens your last 10 dictations at the cursor.

By default, v2t keeps the last 10 recordings under `~/.v2t/run/recordings/` (named `<UTC timestamp>-<history id>.wav`), with `~/.v2t/run/last-recording.wav` pointing at the newest one. To re-transcribe the latest recording:

```bash
v2t transcribe ~/.v2t/run/last-recording.wav
```

With history or audio retention on, v2t also saves the dictation to `~/.v2t/run/unfinished/` every 3 seconds, readable only by you and left out of Time Machine, and deletes it once it is text. If v2t or the Mac stops in the middle, v2t recovers it on the next start and adds it to history if enabled. The file stays until the history has its text or until two tries gave no text.

Adjust `behavior.keep_audio_count`, or disable `behavior.save_history` or `behavior.keep_last_audio` in [config.toml](reference/config.md).

## Dictionary { #dictionary }

Add preferred spellings for names and jargon:

```bash
v2t dictionary add Parakeet
v2t dictionary add "my sequel => MySQL"
v2t dictionary apply transcript.txt
```

A plain term hints the cleanup model (and is kept only where it sounds like what you said). A `heard => written` entry applies a case-insensitive whole-word replacement after cleanup, including when cleanup is off. Replacements apply longest heard side first (`new york => NYC` before `york => Yorkshire`), and duplicate lines for the same heard side are ignored. `apply` tests replacements on a file or standard input.

The default speech model (Parakeet v3 on Core ML) uses the dictionary too: where a term, or the written side of a replacement, sounds nearly as likely as the model's own guess, it writes the term. To have the dictionary act only after the speech model:

```bash
v2t config set transcription.favour_dictionary false
```

### iCloud sync across Mac, iPhone and iPad

The signed menu app (Homebrew, the installer or the `.dmg`) syncs `dictionary.txt` with the iPhone and iPad app through your private, encrypted iCloud database (**More › Dictionary → Sync with iCloud**, on by default). Edits — by hand, by an agent, or via `v2t dictionary add` — upload within seconds while the menu app runs, and changes from other devices arrive within minutes. Each entry uses last-writer-wins, deletions sync too, and `#` comment lines stay local to the Mac. The command alone does not sync with iCloud.

## Coding agents { #coding-agents }

Give Claude Code, Codex or Pi the `v2t-transcribe`, `v2t-dictionary` and `v2t-notes-receiver` skills, plus a short note telling them you dictate so they can check raw transcripts with `v2t history` and offer to add misheard terms to your dictionary:

```bash
v2t agents
v2t agents install skills claude
v2t agents install line claude
v2t agents remove line claude
```

Supported harnesses are `claude`, `codex` and `pi`. The **Agents** tab in the Voice2Text window does the same in one click. Nothing is written until you ask; the note line ends with `<!-- voice2text -->`.

See [CLI and Local API](reference/cli.md) for the complete command reference.

---
<!-- doc-audit:last-reviewed -->
_Last reviewed: 2026-12-13 · verified against code._
