---
title: How it works
description: "Inside voice2text's on-device transcription, early cleanup, word guard and multi-surface design."
---

# How it works

![The default Mac dictation path: speak, transcribe on the Mac, optionally tidy the text, then paste into the focused app.](assets/dictation-flow.png)

## On the Mac

The default Mac pipeline runs **Parakeet v3 on the Apple Neural Engine** via Core ML for transcription and **Qwen3.5-0.8B (4-bit) through MLX** for optional cleanup. Both run completely on your Mac. [Speech engines and hardware](engines.md) explains why each runs where it does.

- **Fast short dictations**: on macOS 15+, Core ML uses weight-shared 5 s, 8 s and 15 s encoder windows so short clips do not wait on 15 s padding.
- **Streaming long dictations**: audio is transcribed in pieces cut at quiet moments while you speak. Once 80+ words have settled at a sentence boundary, cleanup also runs in the background while you keep talking — so when you let go, only the final stretch remains.
- **Stays fast under load**: the menu app and engine hold a user-initiated macOS activity (without blocking idle sleep), pin compiled Neural Engine weight files in RAM (~36 MB), and pre-warm swapped cleanup weights as soon as a recording starts.
- **Per-app cleanup & word guard**: when cleanup is on, terminals, code editors and coding agents default to raw text while messaging, email and browsers get tidied. Casual cleanup checks every edited word and number (keeping signs, decimals, currencies and units) against what you spoke, reverting unintended changes.
- **Your dictionary while it listens**: where a dictionary word fits the sound nearly as well as the speech model's own guess, the model writes the word ([how to turn it off](guide.md#dictionary)).
- **Safe delivery**: v2t joins spelled-out acronyms ("C L I" → "CLI"), applies your dictionary replacements longest-match first, pastes into the focused app and restores your previous clipboard 2 seconds later.

Experimental live words in the dictation bubble are a preview only; they never replace the final transcription.

Today this engine is written in Python. A [Swift one is on its way](engines.md#what-runs-where), and none of it ships yet.

## On iPhone and iPad

The iOS app runs **Cohere Transcribe 2 Nano** on Apple Intelligence devices (or **Parakeet v3** on older supported phones) entirely on device. Where Cohere Nano is the default you can pick **NVIDIA Nemotron Unified ASR 0.6B** instead. Speech is paired with optional on-device Apple Intelligence cleanup using the same prompt and word guard. Your dictionary syncs across Mac, iPhone and iPad through your own encrypted private iCloud database — never audio or history.

## From other apps

`v2t serve` keeps the same local transcription model warm in memory and answers OpenAI's `/v1/audio/transcriptions` API on `127.0.0.1:8178`, with `Host` and `Origin` checks so external websites cannot call it.

[Speech engines and hardware](engines.md) · [Change the defaults](reference/config.md) · [See measured results](benchmarks.md) · [Privacy](privacy.md)

---
<!-- doc-audit:last-reviewed -->
_Last reviewed: 2026-12-23 · verified against code._
