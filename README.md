# `voice2text`

[![check](https://img.shields.io/github/actions/workflow/status/lucharo/voice2text/check.yml?branch=main&label=check)](https://github.com/lucharo/voice2text/actions/workflows/check.yml)
[![PyPI](https://img.shields.io/pypi/v/voice2text)](https://pypi.org/project/voice2text/)
[![macOS](https://img.shields.io/badge/macOS-Apple%20Silicon-blue?logo=apple)](https://v2t.luischav.es/getting-started/)
[![App Store](https://img.shields.io/badge/iOS-App%20Store-black?logo=apple)](https://apps.apple.com/app/id6831059370)
[![Licence: GPL-2.0](https://img.shields.io/badge/licence-GPL--2.0-green)](LICENSE)

**Voice-as-an-Interface, done simply.** Hold a key or tap the mic — speech is transcribed on your device, optionally tidied per app, and pasted where you type.

- **Mac app:** menu bar control, floating dictation pill with live timer, per-app cleanup rules and `⌃⌥V` recent dictations at your cursor.
- **iPhone & iPad:** free 120 Hz offline keyboard on the [App Store](https://apps.apple.com/app/id6831059370), Action button voice notes and private encrypted iCloud dictionary sync.
- **CLI & Local API:** `v2t transcribe` for audio/video files, `v2t serve` OpenAI-compatible server on `127.0.0.1:8178` and coding-agent skills (`v2t agents`).

```bash
curl -fsSL https://v2t.luischav.es/install.sh | sh
```

Or download `Voice2Text.dmg` from the [latest release](https://github.com/lucharo/voice2text/releases/latest) and drag **Voice2Text** to Applications. Open it, grant **Microphone** and **Accessibility**, and download the speech model. Hold **Fn** to dictate.

The app includes the Swift engine and the `v2t` command. It needs an Apple silicon Mac with macOS 14 or later, not Python or uv. [On macOS 13, stay on 0.9.1](https://v2t.luischav.es/faq/#macos-13). For Terminal without the app, run `uv tool install voice2text` and then `v2t`.

[Documentation](https://v2t.luischav.es/) · [Getting started](https://v2t.luischav.es/getting-started/) · [Mac app](https://v2t.luischav.es/guide/) · [iPhone & iPad](https://v2t.luischav.es/iphone/) · [CLI & API](https://v2t.luischav.es/reference/cli/) · [Benchmarks](https://v2t.luischav.es/benchmarks/) · [Speech engines and hardware](https://v2t.luischav.es/engines/) · [Help](https://v2t.luischav.es/faq/)

## Built with voice2text

A voice note inbox lets you find a recording by searching for a word you said. Your app converts the saved audio to an array of 16 kHz mono `Float` samples. [V2TSpeech](https://github.com/lucharo/voice2text/blob/main/ios/README.md#the-speech-engine-in-another-app) transcribes them on the iPhone, and your app saves and searches the transcript.

## Contributing

Build the app with Xcode 26 and `just app`. For contributor checks, run `uv sync --frozen`, then `just check`. See the [maintainer docs](https://v2t.luischav.es/maintainers/).

---
<!-- doc-audit:last-reviewed -->
_Last reviewed: 2026-12-23 · verified against code._
