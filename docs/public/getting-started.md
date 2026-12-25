---
title: Getting started
description: "Install voice2text on your Mac, iPhone, iPad or terminal and make your first local dictation."
---

# Getting started

Pick your surface below. Every surface transcribes speech on your own device and shares one private iCloud dictionary when signed in.

| Surface | Best for | Install |
| --- | --- | --- |
| **Mac app** | Menu bar, floating dictation pill, per-app cleanup, <kbd class="v2t-kbd">⌃⌥V</kbd> history | One-line installer or `.dmg` download |
| **iPhone & iPad** | On-device keyboard, Action button voice notes, offline history | Free on the [App Store](https://apps.apple.com/app/id6831059370) |
| **CLI & API** | `v2t transcribe` for audio/video files, `v2t serve` OpenAI API, coding agents | `uv tool install` |

## What you need on a Mac

- An Apple Silicon Mac (macOS 13 or later).
- About 1.3 GB of free disk space for the default models (more if you add other models).

## Mac: install Voice2Text { #the-menu-app-optional }

Run the one-line installer in Terminal:

```bash
curl -fsSL https://v2t.luischav.es/install.sh | sh
```

It installs `uv` if needed, installs the local engine on Python 3.13, verifies and installs the signed **Voice2Text** app into `/Applications`, and opens it.

**Prefer no Terminal?** Download `Voice2Text.dmg` from the [latest release](https://github.com/lucharo/voice2text/releases/latest), drag **Voice2Text** to **Applications**, and open it. First-time setup installs the local engine automatically.

On a new install, **Voice2Text** walks you through three steps. If you do not see its window, open **Voice2Text** again: in 0.9.0 it can be behind your other windows.

1. **Permissions**: **Microphone** and **Accessibility** (the screen moves on by itself once both are granted).
2. **Speech & cleanup**: installs the local engine if needed and downloads Parakeet v3 for the Neural Engine once (~630 MB), with progress shown. Cleanup starts **By app** (recommended): email, chat and browsers are tidied, while terminals, code editors and coding agents get your words as heard, for speed. Choose **Off** or **Every app** instead.
3. **Try it**: test **Fn** right in the setup box, change your hotkey (or set **Press 🌐 key to** to **Do Nothing** in Keyboard Settings), and tick **Start at login**.

Once loaded, the menu header shows **Ready** and the hotkey works within a second of future restarts. You can also toggle **Start at Login** anytime under **More › Quick Settings**.

### Everyday shortcuts

| Action | Keys |
| --- | --- |
| Push-to-talk dictation | Hold **Fn**, speak, let go |
| Hands-free dictation | Double-tap **Fn**; tap once to finish |
| Start with a phrase | Turn on **General › Start with a phrase**, then say "dictate" and keep talking; it ends after 3 s of silence, or **Fn** |
| Recent dictations at cursor | **⌃⌥V** (Return or `1`–`9` pastes; Option-click or **⌘C** copies) |
| Cancel / undo cancel | **Esc** / **⌘Z** within 5 seconds |
| Open the Voice2Text window | **More › Open Voice2Text…** (**⌘,**) |
| Stop a terminal engine | **Ctrl+C** |

??? note "Install with Homebrew instead"

    ```bash
    uv tool install --python 3.13 --compile-bytecode voice2text
    brew trust --tap lucharo/voice2text
    brew trust --cask lucharo/voice2text/voice2text
    brew tap lucharo/voice2text https://github.com/lucharo/voice2text.git
    brew install --cask voice2text
    ```

    Keep `--python 3.13`: the default Core ML backend has no native library for Python 3.14.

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

Click the menu's update card (**Version X available**) when the menu-bar icon shows an up-arrow badge — that updates both the engine and the app automatically (whether installed via the `.dmg`, the one-line installer, or Homebrew) and restarts.

From a terminal, run `v2t update` to see the exact upgrade commands, or:

```bash
uv tool upgrade --compile-bytecode voice2text
```

If you installed the menu app via Homebrew, also run `brew upgrade --cask voice2text`, then relaunch **Voice2Text** (or choose **More › Restart v2t** after an engine-only upgrade). If you run `v2t` in a terminal, stop and rerun it.

For another hotkey, model or per-app rule, see [Configuration](reference/config.md). Keep the defaults for a first dictation.

---
<!-- doc-audit:last-reviewed -->
_Last reviewed: 2026-12-16 · verified against code._
