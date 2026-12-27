---
title: Getting started
description: "Install voice2text on your Mac, iPhone, iPad or terminal and make your first local dictation."
---

# Getting started

Speech stays on your device. The Mac and iPhone apps can share a private iCloud dictionary.

| Surface | Best for | Install |
| --- | --- | --- |
| **Mac app** | Menu bar, floating dictation pill, per-app cleanup, <kbd class="v2t-kbd">⌃⌥V</kbd> history | One-line installer or `.dmg` download |
| **iPhone & iPad** | On-device keyboard, Action button voice notes, offline history | Free on the [App Store](https://apps.apple.com/app/id6831059370) |
| **CLI & API** | `v2t transcribe` for audio/video files, `v2t serve` OpenAI API, coding agents | Included in the Mac app, or `uv tool install voice2text` |

## What you need on a Mac

- An Apple silicon Mac with macOS 14 or later. [On macOS 13, stay on 0.9.1](faq.md#macos-13).
- About 87 MB for the app and 1.3 GB for the default models.

## Mac: install Voice2Text { #the-menu-app-optional }

Run the one-line installer in Terminal:

```bash
curl -fsSL https://v2t.luischav.es/install.sh | sh
```

It verifies the signed app, installs it in `/Applications` (or `~/Applications` if needed) and opens it. The Swift engine is in the app. You need neither Python nor uv.

**Prefer no Terminal?** Download `Voice2Text.dmg` from the [latest release](https://github.com/lucharo/voice2text/releases/latest), drag **Voice2Text** to **Applications**, and open it.

On a new install, **Voice2Text** walks you through three steps:

1. **Permissions**: **Microphone** and **Accessibility** (the screen moves on by itself once both are granted).
2. **Speech & cleanup**: download Parakeet v3 once (about 630 MB). Cleanup starts **By app** (recommended): email, chat and browsers are tidied, while terminals, code editors and coding agents get your words as heard, for speed. Choose **Off** or **Every app** instead.
3. **Try it**: test **Fn** right in the setup box, change your hotkey (or set **Press 🌐 key to** to **Do Nothing** in Keyboard Settings), and tick **Start at login**.

When the menu says **Ready**, hold **Fn** in any text field, speak and let go. You can also toggle **Start at Login** anytime under **More › Quick Settings**.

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
    brew trust --tap lucharo/voice2text
    brew trust --cask lucharo/voice2text/voice2text
    brew tap lucharo/voice2text https://github.com/lucharo/voice2text.git
    brew install --cask voice2text
    ```

    Open **Voice2Text**. Homebrew links `v2t` for you.

### Using v2t in Terminal { #install-and-dictate }

When you open Voice2Text from `/Applications` or `~/Applications`, it links `~/.local/bin/v2t` to the engine in the app. It leaves a `v2t` that is already there, in `/opt/homebrew/bin` or in `/usr/local/bin`, but replaces the one uv installed for 0.9.1 or older. If Terminal cannot find the new link, add `export PATH="$HOME/.local/bin:$PATH"` to `~/.zshrc` and open a new terminal.

**Without the app**, [uv](https://docs.astral.sh/uv/) can install the same compiled engine from PyPI (about 28 MB, no package dependencies). If you later install the app too, the command runs the app's engine unless the package has a newer one.

```bash
uv tool install voice2text
v2t
```

Grant your terminal **Microphone** and **Accessibility** access in System Settings → Privacy & Security, wait until `v2t status` in another terminal starts with `idle`, then click any text field and hold **Fn**.

If nothing happens, start with [Help](faq.md).

## iPhone and iPad

Install **v2t** free from the [App Store](https://apps.apple.com/app/id6831059370) (iOS 26+). First launch walks you through enabling the keyboard with **Allow Full Access** (required so the keyboard can trigger the app's on-device recorder; nothing leaves the phone) and downloading the speech model once.

See [iPhone and iPad](iphone.md) for device support, Action button voice notes, mid-dictation microphone switching and private iCloud dictionary sync.

## CLI and local server

With either installation, you can transcribe audio and video files or serve the local model over an OpenAI-compatible API on `127.0.0.1`:

```bash
# Transcribe an Opus file (requires ffmpeg)
v2t transcribe memo.opus --clean

# Serve OpenAI's transcription API locally for other apps
v2t serve
curl -s http://127.0.0.1:8178/v1/audio/transcriptions -F file=@memo.m4a
```

See [CLI and Local API](reference/cli.md) for every command, flag and coding-agent skill.

## Update

Click **Version X available** in the menu to update and restart the app, engine included. `v2t update` checks for a release without installing it.

- **Installer or disk image:** you can also rerun the installer or replace the app from the latest `.dmg`.
- **Homebrew:** run `brew upgrade --cask voice2text` and reopen the app.
- **Terminal only:** run `uv tool install --upgrade voice2text`, then stop and restart `v2t`.

Updating from 0.9.1 keeps your settings, history and dictionary in `~/.v2t` and leaves downloaded models in their cache. If Terminal still uses the old engine, see [Help](faq.md#terminal-still-uses-the-old-engine).

**Going back to 0.9.1:** if you use Cohere Nano, first choose **Parakeet v3** in **Models**, or run `v2t config set transcription.backend parakeet-coreml transcription.model ""`. Otherwise 0.9.1 cannot start. Quit Voice2Text, replace it with the app from the [0.9.1 disk image](https://github.com/lucharo/voice2text/releases/tag/v0.9.1), then run `uv tool install --force --python 3.13 voice2text==0.9.1` and reopen it. Both versions use the same files.

For another hotkey, model or per-app rule, see [Configuration](reference/config.md). Keep the defaults for a first dictation.

---
<!-- doc-audit:last-reviewed -->
_Last reviewed: 2026-12-16 · verified against code._
