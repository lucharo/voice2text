# Help

## Is it ready?

The menu says **Ready**, or `v2t status` starts with `idle`. `loading-stt` and `loading-cleanup` mean the models are still loading. First use downloads them. `launch-error` includes the reason startup failed.

## Nothing happens when I hold Fn

Check Microphone and Accessibility access for your terminal or **Voice2Text**, whichever you launch. Set System Settings → Keyboard → **Press 🌐 key to** to **Do Nothing**. Hold Fn while speaking; a quick tap does not start dictation.

If Fn opens the emoji picker, the menu's **Globe key** card opens that setting. To keep Fn for emoji, choose Right Command under **General › Dictation › Key** instead.

## The install used Python 3.14

The default Core ML backend needs Python 3.11 to 3.13. Reinstall with:

```bash
uv tool install --reinstall --python 3.13 --compile-bytecode voice2text
```

## An update left the old engine

The menu keeps offering the same update, or the microphone cannot be chosen and **Start with a phrase** does not switch on. `v2t update` then names an engine older than the menu app. The engine was installed at one version, as the Homebrew line in the release notes up to 0.8.2 did, and the app up to 0.9.0 cannot update such an engine. A newer app does when you click the update in its menu. With 0.9.0, or if the menu says the engine is still old, run this once, then choose **More › Restart v2t**:

```bash
uv tool install --upgrade --python 3.13 --compile-bytecode voice2text
```

If you added packages of your own to it, name them in that command again with `--with`, or `--with-editable` for a folder.

## It records, but does not paste

Click a text field before releasing Fn and check Accessibility permission. Recover the result from **Last dictation** in the menu (a click copies it, or ⌘C with the menu open) or:

```bash
v2t history --last 1
```

Copy the displayed cleaned text and paste it into the intended field.

## The microphone is silent or the text is nonsense

Speak while watching System Settings → Sound → Input. The menu's **Microphone** tile names the one in use, and if a recording hears almost no speech-level sound (for example a Bluetooth headset whose call link dropped), a warning card appears in the menu until the next good recording; clicking the card opens Sound → Input. The dictation bubble's waveform shows the sound `v2t` captures. Check `v2t status` and the log for input warnings.

To retry the last recording (or any of the last 10 in `~/.v2t/run/recordings/`, named with their UTC timestamp and history id):

```bash
v2t transcribe ~/.v2t/run/last-recording.wav
```

`behavior.keep_last_audio` must be enabled, as it is by default (`behavior.keep_audio_count`, default `10`, controls how many are kept).

## The menu switch says another engine is running

If a terminal `v2t` process is running alongside the menu app, or left `~/.v2t/run/v2t.lock` behind after its terminal closed, click the card that says so in the menu. Voice2Text stops the old engine and starts its own.

<!-- FAQ dates: Created 2026-12-14; Updated 2026-12-16; Verified 2026-12-16 against v2t/config.py, v2t/native/AppWindow.swift and v2t/native/Voice2Text.swift at bcab23c (0.8.2). -->

## Cleanup did not run in my terminal or editor

That is the default. With cleanup on, **By app** (`cleanup.per_app = true`) gives terminals, code editors and coding-agent desktop apps your words as heard, so commands and prompts stay verbatim and skip cleanup's wait, while chat, email and browsers are cleaned; new installs start this way from 0.8.2. To change it for the app in front, use **For \<App\>** under **Cleanup** in the menu or `v2t config set cleanup.apps.<app> cleanup`. To clean up everywhere, choose **Every app** under **Models › Cleanup** in the Voice2Text window, or turn off **Choose Mode by App** under **More › Quick Settings**. See [Per-app cleanup](guide.md#per-app-cleanup).

## Cleanup changed what I said

Compare the raw and cleaned text with `v2t history --last 1 --raw`. Try casual mode or `v2t --no-cleanup`. Use a [dictionary replacement](guide.md#dictionary) for a recurring spelling error. Cleanup cannot guarantee word-for-word fidelity.

## Permissions keep being requested

Check for two copies of **Voice2Text**, often in `/Applications` and `~/Applications`. The menu identifies a second copy. Keep one, then grant permissions again. **Reset permissions** in the menu can clear an old grant after an app update.

## The bubble is misplaced or missing

Choose **Pill → Near text cursor**, **Bottom of screen** or **Off** in the menu. If an app does not expose its text cursor, the bubble uses a fallback position. Native Mac apps expose the cursor on their own. Chromium browsers and Electron apps such as Slack and VS Code keep their accessibility tree off for speed until an assistive tool asks, so `v2t` asks when you dictate; on the first dictation into a cold Electron app the bubble can start at the fallback position and move to the cursor once the app builds its tree (~2 s). Live words are off by default; enable **More › Quick Settings → Live Words in Bubble (Experimental)** to try the preview.

## Does the bubble change anything in the apps I dictate into?

No settings change. To locate the text cursor in Chromium browsers and Electron apps, `v2t` sets an accessibility flag in the running app (`AXEnhancedUserInterface` in browsers, `AXManualAccessibility` in Electron apps). It lives only in that app's memory: no preference file or System Settings entry is modified, and no panel opens. Without Accessibility permission, macOS refuses the request silently and the bubble stays at its fallback position; `v2t` only prompts for permission at start or when you open Accessibility settings from its menu.

Up to 0.6.2, `v2t` left the Electron flag on until the app restarted, which could keep busy pages using extra CPU and could flip VS Code into Screen Reader Optimized mode on a second dictation. From 0.7.0 ([#267](https://github.com/lucharo/voice2text/issues/267), [#268](https://github.com/lucharo/voice2text/pull/268)), `v2t` checks whether a text cursor is already readable first — skipping native apps and apps where another assistive tool already enabled the tree — holds the Electron flag across back-to-back dictations without re-writing `true`, and switches it back off after 60 s idle or when `v2t` quits. Browsers' flag switches off as soon as each dictation ends.

<!-- FAQ dates: Created 2026-12-08; Updated 2026-12-23; Verified 2026-12-23 against internal/faq-evidence.md (own dictations, 22 Dec) and #370; the rest 2026-12-14 against #92, #129, #208 and the Benchmarks page (frontier charts). -->

## Which model should I choose?

Start with the defaults: Parakeet v3 for speech and Qwen3.5 0.8B for cleanup. They are the quickest, and they fit a 16 GB Mac comfortably. Pick Qwen3-ASR 1.7B when fewer mistakes matter more than the wait: on 90 of the maintainer's dictations, 2.5% of its words differed from Wispr Flow's transcript, against 5.2% for Parakeet v3, and it took about four times as long. Wispr Flow is a speech model too and makes its own mistakes, so read those as a comparison, not as exact error rates. Pick Bark 3.0 Pro if you only dictate in English. [Speech engines and hardware](engines.md) explains the choice, and which models the coming Swift engine will keep. [Where each model stands](benchmarks.md#landscape) shows the measured trade-offs, with [every speech model on one Mac](benchmarks.md#frontier) on one chart, and [Configuration](reference/config.md) lists the available backends.

On a Mac with Apple Intelligence on, the **Cleanup** menu also offers **Apple Intelligence (on this Mac)**: on an M1 Pro it formatted best of the cleanup models (25.65% formatted WER against 28.24% for the default) and kept 99.21% of words, but took 1.19 s per clip against 0.17 s, and downloads nothing ([#129](https://github.com/lucharo/voice2text/issues/129#issuecomment-7680067130)).

<!-- FAQ dates: Created 2026-12-13; Updated 2026-12-14; Verified 2026-12-14 against utils/asr_grid/README.md (PR #289) and #129's M1 Pro results (issuecomment-7680067130). -->

## How well does it work on the Tube or in the street?

Well down to moderate noise, and worse on a loud Underground platform. [Benchmarks](benchmarks.md#in-noise) shows word errors at six noise levels with real London Underground recordings, and why a denoiser does not help.

## What models does v2t use on an iPhone? { #what-would-v2t-on-an-iphone-use }

iPhones that can run Apple Intelligence use **Cohere Transcribe 2 Nano** (454 MB) on device with optional Apple Intelligence cleanup. Older supported iPhones use **NVIDIA Parakeet TDT 0.6B v3**, with dictionary replacements. Where Cohere Nano is the default, **Settings › Advanced › Speech model** also offers **NVIDIA Nemotron Unified ASR 0.6B** (627 MB), the default before it: up to 0.2 s quicker, but on 90 real dictations, tested on a Mac, a fifth fewer of Cohere Nano's words differed from Wispr Flow's transcript. From app 1.3, either can download **Faster cleanup** (Qwen2.5 0.5B, 584 MB) in **Settings › Tidy punctuation** (in 1.3, **Settings › Advanced › Cleanup model**): about twice as fast as Apple Intelligence, but it leaves more filler words in. Liquid AI's LFM2.5-350M was tried too and rewrote 21.5% of what was said, against 3.4% for Qwen2.5 0.5B ([#67](https://github.com/lucharo/voice2text/issues/67)). See [iPhone and iPad](iphone.md#will-it-work-on-my-device) and [Benchmarks on the iPhone](benchmarks.md#on-the-iphone).

<!-- FAQ dates: Created 2026-12-16; Updated 2026-12-16; Verified 2026-12-16 against #92 Stage 4 (M4 Pro 666-846 ms vs 59-129 ms MLX) and #343/#350. -->

## Can cleanup run on the Neural Engine, like speech? { #cleanup-on-the-neural-engine }

On an iPhone, yes (app 1.3 and later): **Faster cleanup** runs Qwen2.5 0.5B on the Neural Engine so cleanup stays fast and works in the background where iOS gives apps no GPU (see [What models does v2t use on an iPhone?](#what-would-v2t-on-an-iphone-use)). On a Mac, no: Core ML builds of the same cleanup model ran 6.5 to 14.3 times slower than the MLX 4-bit version v2t uses (666–846 ms against 59–129 ms on an M4 Pro), so Mac cleanup stays on MLX ([#92](https://github.com/lucharo/voice2text/issues/92)). [Neural Engine or GPU?](engines.md#neural-engine-or-gpu) has the chart.

## Are there separate iPhone transcription and cleanup results?

Yes. [Benchmarks](benchmarks.md#on-the-iphone) separates speech recognition, cleanup fidelity and cleanup-engine timing, with links to the original measurements. The embedded [Mac speech model intake notebook](benchmarks.md#marimo-notebook) compares Mac speech models on a recorded public snapshot, with an option to open it full-page.

## Where is the iPhone keyboard debug log?

In the app, open **Settings › Developer › Keyboard debug log** (TestFlight builds only). See [Typing](iphone.md#typing) for what it records and how to export it. Check the version in TestFlight when a newly released feature is missing.

## Is the iPhone keyboard slow to type on?

No. On an iPhone 16 Pro the keyboard shows its next frame about 34 ms after you lift your finger, by its debug log's estimate, and it draws at 120 Hz while you type. The app you type into draws the letter itself, maybe a frame later. The letter is sent first and the suggestions are worked out after it.

## Does my dictionary sync between the Mac and the iPhone?

Yes, through your private iCloud database, with the Mac menu app from Homebrew, the installer or the `.dmg` (0.7.0 and later) and **Sync with iCloud** on: under **Dictionary** in the Mac menu, and in the **…** menu of the iPhone app's Dictionary screen, whose top line says whether it is on and when it last synced. An edit to the Mac's `dictionary.txt`, including one an agent makes, goes up within a few seconds while the menu app runs; the iPhone picks it up in the background, usually within minutes, or the next time you open v2t there if it was force-quit. See [Dictionary](guide.md#dictionary). A menu app built with `v2t menubar install` cannot use iCloud.

## How do TestFlight builds reach the App Store?

The [release guide](maintainers/index.md#how-do-i-promote-a-testflight-build-to-the-app-store) explains build selection and Apple review. It also covers [inviting friends and public links](maintainers/index.md#how-do-i-invite-friends-or-get-a-shareable-testflight-link).

<!-- FAQ dates: Created 2026-11-11; Updated 2026-11-30; Verified 2026-11-30. -->

## Where is the log?

`~/.v2t/run/v2t.log`. Include the relevant error and the output of `v2t config` when [reporting a problem](https://github.com/lucharo/voice2text/issues). Remove personal transcript text before posting.

## Which step made a dictation slow?

The log times transcription, cleanup and pasting separately. Transcription runs while you speak, so after you stop only the last piece is left. Cleanup also runs while you speak once 80 or more words have settled up to a sentence end, so on a long dictation only the rest is cleaned after you stop, and the log line then says how many words were cleaned while recording; a short dictation is still cleaned whole after you stop ([#183](https://github.com/lucharo/voice2text/pull/183)). A cleanup past its **stall mark** writes every thread's stack to the log; include that warning and the stacks when reporting it, after removing personal text.

The first cleanup after hours of idle used to be the slow one: macOS had moved the idle cleanup model's weights out of memory, and that cleanup read them back first ([#168](https://github.com/lucharo/voice2text/issues/168)). v2t now reads them back while you speak, from the moment a recording shows ([#245](https://github.com/lucharo/voice2text/pull/245)).

## Why does a restart sometimes take 20 seconds?

macOS empties Core ML's cache by itself, and when it has, loading the speech model prepares it for the Neural Engine again: 12 to 28 s, in about half of one Mac's restarts, and up to a minute on a busy Mac. The hotkey works within a second anyway: a helper process does that preparation, and a dictation made meanwhile is pasted once the model is ready, with the menu reading **Ready · speech model loading…** ([#244](https://github.com/lucharo/voice2text/issues/244)). It prepares only what every dictation needs. Two extras that shorten the wait after dictations of up to 8 s follow in the background, one at a time, with the same words either way; v2t leaves them out, and says so in the log, when macOS has under 1.5 GB of disk to spare. The log says `Core ML prepared Encoder_v2 for the Neural Engine` when it happens; with Core ML's cache intact the hotkey works about 0.5 s after the engine starts and everything is loaded by about 4 s.

---
<!-- doc-audit:last-reviewed -->
_Last reviewed: 2026-12-23 · verified against code._
