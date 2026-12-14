---
title: Getting started
description: "Install voice2text on your Mac, iPhone, iPad or terminal and make your first local dictation."
---

# Getting started

Pick your surface below. Every surface transcribes speech on your own device and shares one private iCloud dictionary when signed in.

| Surface | Best for | Install |
| --- | --- | --- |
| **Mac app** | Menu bar, floating dictation pill, per-app cleanup, <kbd class="v2t-kbd">⌃⌥V</kbd> history | `uv tool install` + Homebrew cask |
| **iPhone & iPad** | On-device keyboard, Action button voice notes, offline history | Free on the [App Store](https://apps.apple.com/app/id6831059370) |
| **CLI & API** | `v2t transcribe` for audio/video files, `v2t serve` OpenAI API, coding agents | `uv tool install` |

## What you need on a Mac

- An Apple Silicon Mac.
- [uv](https://docs.astral.sh/uv/) and Python 3.11 to 3.13 (`uv` downloads Python if needed).
- About 1.3 GB of free disk space for the default models (more if you add other models).

## Mac: install the engine and menu app { #the-menu-app-optional }

Install the local engine, then add the signed **Voice2Text** menu app:

```bash
uv tool install --python 3.13 --compile-bytecode voice2text
brew trust --tap lucharo/voice2text
brew trust --cask lucharo/voice2text/voice2text
brew tap lucharo/voice2text https://github.com/lucharo/voice2text.git
brew install --cask voice2text
```

Keep `--python 3.13`: the default Core ML backend has no native library for Python 3.14.

Open **Voice2Text** in `/Applications`. On a new install, it walks you through setup one step at a time:

1. **Microphone** and **Accessibility** permissions (the screen moves on by itself once granted).
2. **Globe key**: in System Settings → Keyboard, set **Press 🌐 key to** to **Do Nothing**, or pick Right Command under **More › Settings › Hotkey**.
3. **Speech model**: downloads Parakeet v3 for the Neural Engine once (~630 MB), with progress shown.
4. **Cleanup**: off unless you turn it on. When enabled, per-app rules keep terminals and code editors raw while tidying email, chat and browsers.

Once loaded, the menu header shows **Ready** and the hotkey works within a second of future restarts.

### Everyday shortcuts

| Action | Keys |
| --- | --- |
| Push-to-talk dictation | Hold **Fn**, speak, let go |
| Hands-free dictation | Double-tap **Fn**; tap once to finish |
| Recent dictations at cursor | **⌃⌥V** (Return or `1`–`9` pastes; Option-click or **⌘C** copies) |
| Cancel / undo cancel | **Esc** / **⌘Z** within 5 seconds |
| Open the Voice2Text window | **More › Open Voice2Text…** (**⌘,**) |
| Stop a terminal engine | **Ctrl+C** |

To start the menu app automatically at login, quit **Voice2Text**, then run:

```bash
v2t service install
```

### Terminal-only Mac setup { #install-and-dictate }

If you prefer running without the menu app, skip Homebrew and start the engine directly:

```bash
uv tool install --python 3.13 --compile-bytecode voice2text
v2t
```

Grant your terminal **Microphone** and **Accessibility** access in System Settings → Privacy & Security, wait until `v2t status` in another terminal starts with `idle`, then click any text field and hold **Fn**.

If nothing happens, start with [Help](faq.md).

## iPhone and iPad

Install **v2t** free from the [App Store](https://apps.apple.com/app/id6831059370) (iOS 26+). First launch walks you through enabling the keyboard with **Allow Full Access** (required so the keyboard can trigger the app's on-device recorder; nothing leaves the phone) and downloading the speech model once.

See [iPhone and iPad](iphone.md) for device support, Action button voice notes, mid-dictation microphone switching and private iCloud dictionary sync.

## CLI and local server

Once the `v2t` engine is installed, you can transcribe audio and video files or serve the local model over an OpenAI-compatible API on `127.0.0.1`:

```bash
# Transcribe a file (requires ffmpeg)
v2t transcribe memo.opus --clean

# Serve OpenAI's transcription API locally for other apps
v2t serve
curl -s http://127.0.0.1:8178/v1/audio/transcriptions -F file=@memo.m4a
```

See [CLI and Local API](reference/cli.md) for every command, flag and coding-agent skill.

## Update

```bash
uv tool upgrade --compile-bytecode voice2text
```

If you installed the menu app, also run `brew upgrade --cask voice2text`, then relaunch **Voice2Text** (or choose **More › Restart v2t** after an engine-only upgrade). If you run `v2t` in a terminal, stop and rerun it. Alternatively, click the menu's update banner (**Version X available · Click to update and restart**) when the menu-bar icon shows an up-arrow badge — that updates and restarts automatically.

For another hotkey, model or per-app rule, see [Configuration](reference/config.md). Keep the defaults for a first dictation.

---
<!-- doc-audit:last-reviewed -->
_Last reviewed: 2026-12-13 · verified against code._
