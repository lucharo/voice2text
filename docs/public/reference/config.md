---
title: config.toml
description: "Configuration file layout, keys, per-app cleanup rules, transcription backends and cleanup models."
---

# config.toml

## Where things live { #where-things-live }

The data directory is `$V2T_HOME`, `$XDG_CONFIG_HOME/v2t` or `~/.v2t`, in that order. `V2T_CONFIG` or `v2t --config PATH` selects another configuration file.

| Path, relative to the data directory | Contents |
| --- | --- |
| `config.toml` | Settings; `v2t config --init` writes a commented default |
| `dictionary.txt` | Terms and [replacements](../guide.md#dictionary) |
| `history/history.sqlite` | Raw and cleaned text with timings |
| `run/v2t.log` | Log |
| `run/last-recording.wav` | Latest kept recording, replaced each time |
| `run/recordings/` | Last `behavior.keep_audio_count` recordings (default 10), named `<UTC timestamp>-<history id>.wav` |
| `run/unfinished/` | The dictation you are speaking now, saved every 3 seconds and deleted once it is text |

## Keys { #keys }

All keys are optional. File settings override the defaults below; command-line options override the file.

```toml
[transcription]
backend = "parakeet-coreml"
model = ""
favour_dictionary = true
live_transcript = false
preview = "backend"
preview_language = "auto"

[cleanup]
enabled = true
engine = "mlx"
model = ""
mode = "casual"
per_app = true

# Optional per-app overrides ("none" | "cleanup"), keyed by app name or bundle ID:
# [cleanup.apps]
# Ghostty = "cleanup"
# Slack = "none"

[hotkey]
key = "fn"

[audio]
sample_rate = 16000

[behavior]
pause_music = false
save_history = true
keep_last_audio = true
keep_audio_count = 10

[wake]
enabled = false
phrase = "dictate"
silence_s = 3

[ollama]
url = "http://localhost:11434"
```

| Key | Values | Effect |
| --- | --- | --- |
| `transcription.backend` | See [backends](#transcription-backends) | Choose the speech engine |
| `transcription.model` | Model ID; Core ML also accepts a folder | Blank uses the backend's default |
| `transcription.favour_dictionary` | Boolean | `parakeet-coreml` writes a [dictionary](../guide.md#dictionary) word where the sound fits it nearly as well as its own guess (default `true`) |
| `transcription.live_transcript` | Boolean | Experimental live words in the dictation bubble |
| `transcription.preview` | `backend`, `nemotron` | Source of preview words; does not change final text |
| `transcription.preview_language` | `auto` or a code listed below | Language hint for the Nemotron preview |
| `cleanup.enabled` | Boolean | Enable the cleanup model (default `true`) |
| `cleanup.engine` | `mlx`, `ollama`, `apple` | Local in-process MLX, an Ollama server, or Apple Intelligence on this Mac |
| `cleanup.model` | Model ID or Ollama tag | Blank uses the engine's default |
| `cleanup.mode` | `casual`, `strict` | [Cleanup behaviour](../guide.md#casual-or-strict-cleanup) |
| `cleanup.per_app` | Boolean | Pick raw (`none`) vs `cleanup` by frontmost app when cleanup is enabled (default `true`) |
| `cleanup.apps.<app>` | `none`, `cleanup` (or `default` in `v2t config set` to clear) | Override processing mode for an app name or bundle ID (case-insensitive) |
| `hotkey.key` | `fn`, `cmd_r`, `cmd_l`, `alt_r`, `alt_l`, `ctrl_r`, `ctrl_l`, or a [custom shortcut](#dictation-shortcut) | Dictation key |
| `audio.sample_rate` | Positive integer in Hz | Recording sample rate |
| `audio.device` | A microphone's name, or its Core Audio ID; blank for the Mac's default input | The microphone v2t records with. While it is not connected, v2t records with the default input and says so. The wake phrase always listens through the Mac's own microphone |
| `behavior.pause_music` | Boolean | Pause media; requires `nowplaying-cli` |
| `behavior.save_history` | Boolean | Save [transcription history](../guide.md#history) |
| `behavior.keep_last_audio` | Boolean | Keep recent recordings (`run/recordings/` and `run/last-recording.wav`) |
| `behavior.keep_audio_count` | Non-negative integer | How many recent recordings to keep (default `10`; `0` keeps none) |
| `wake.enabled` | Boolean | Start a hands-free dictation when you say the phrase; listens through the Mac's own microphone |
| `wake.phrase` | Text | What to say (default `dictate`) |
| `wake.silence_s` | 1 to 60 | Seconds of silence that end such a dictation (default `3`) |
| `ollama.url` | URL | Ollama endpoint |

### Dictation shortcut

Choose **General → Dictation → Key → Custom Shortcut…** in the Mac app, or set it from the terminal:

```bash
v2t config set hotkey.key 'cmd+u'
# or:
v2t config set hotkey.key 'ctrl+m'
```

Use one or more of `cmd`, `ctrl`, and `alt` (Option), with optional `shift`, plus a letter, number, `f1`–`f20`,
`space`, `tab`, `return`, `delete`, or `left` / `right` / `up` / `down`. Letter and number names refer to US-layout
key positions. You can hold the combination to dictate and release either the main key or a modifier to finish.
Double-tap the combination for hands-free dictation; tap it once more to stop.

While Voice2Text is on, the exact shortcut takes precedence over the same shortcut in other apps. macOS may still
keep some system shortcuts for itself. `cmd+v`, `cmd+z`, and `ctrl+alt+v` are reserved for paste, undo, and recent dictations.
Select **fn (Globe)** or run `v2t config set hotkey.key fn` to restore the default.

### Per-app defaults

When `cleanup.enabled = true` and `cleanup.per_app = true`, these terminals, code editors and coding-agent desktop apps default to raw (`none`): Terminal, iTerm2, Ghostty, Warp, WezTerm, kitty, Alacritty, Hyper, Rio, Tabby, Visual Studio Code, Cursor, Zed, Xcode, Windsurf, Sublime Text, Claude, Codex and fluide. Every other app defaults to `cleanup`.

Set or clear an override from the menu's **For \<App\>** control or with:

```bash
v2t config set cleanup.apps.Ghostty cleanup
v2t config set cleanup.apps.Slack none
v2t config set cleanup.apps.Slack default
```

### Live reload

The menu's **Transcription**, **Cleanup**, **For \<App\>** and **More › Settings** controls apply in place once any active dictation finishes: a new model replaces only that model, and other settings apply with no reload. A new `audio.sample_rate` restarts the engine. After editing `config.toml` by hand (or via `v2t config set`), restart the engine or send `SIGHUP` (`kill -HUP <pid>`, using `pid` from `~/.v2t/run/status.json`).

??? note "Preview language codes"

    `auto`, `en`, `es`, `fr`, `de`, `ru`, `pt`, `it`, `nl`, `pl`, `uk`, `ro`, `el`, `cs`, `hu`, `sv`, `da`, `fi`, `sk`, `hr`, `bg`, `lt`, `et`, `lv`, `sl`, `mt`.

## Transcription backends { #transcription-backends }

| Backend | Default model | Install |
| --- | --- | --- |
| `parakeet-coreml` | `FluidInference/parakeet-tdt-0.6b-v3-coreml`, Neural Engine | Included |
| `parakeet` | `mlx-community/parakeet-tdt-0.6b-v3`, MLX on the GPU | Included |
| `whisper` | `mlx-community/whisper-large-v3-turbo` | `uv tool install --python 3.13 --compile-bytecode 'voice2text[whisper]'` |
| `qwen3-asr` | `mlx-community/Qwen3-ASR-1.7B-8bit` | `uv tool install --python 3.13 --compile-bytecode 'voice2text[qwen]'` |

Core ML also supports the English-only `ConwayResearch/Underdog-Bark-3.0-Pro` model, and MLX `parakeet` supports `littlebearlabs/parakeet-unified-en-0.6b-mlx` (English-only). See [Benchmarks](../benchmarks.md) before switching models.

The coming Swift engine will not include `whisper`, `parakeet` (MLX) or Parakeet Unified. A file that names one of them will get the default model and a message saying so. Nothing changes until that engine ships; see [Speech engines and hardware](../engines.md#what-runs-where).

## Cleanup models { #cleanup-models }

The MLX default is `lucharo/v2t-cleanup-0.8B-4bit`, Qwen3.5 0.8B fine-tuned for v2t's casual cleanup; `mlx-community/Qwen3.5-0.8B-4bit` was the default before it. The Ollama default is `qwen3:4b-instruct-2507-q4_K_M`; pull it with `ollama pull qwen3:4b-instruct-2507-q4_K_M` before use.

`apple` uses Apple's on-device model (Apple Intelligence) through the menu app; it needs macOS 26 with Apple Intelligence turned on, and the menu's **Cleanup** list shows **Apple Intelligence (on this Mac)** only on such a Mac. It ignores `cleanup.model`, downloads nothing, and gets the same prompt and word guards as the other models. On an M1 Pro over 600 clips it kept 99.21% of words with the lowest formatted WER of the cleanup models (25.65% on Earnings22), but took 1.19 s per clip at the median against 0.17 s for the default ([#129](https://github.com/lucharo/voice2text/issues/129#issuecomment-7680067130)). If Apple Intelligence is unavailable, a dictation keeps the words as heard and `v2t.log` says why.

The default MLX pipeline runs locally. Choosing Ollama sends transcript text (and dictionary terms) to the configured `ollama.url`.

[Benchmarks](../benchmarks.md) keeps cleanup-model results separate from transcription results.

---
<!-- doc-audit:last-reviewed -->
_Last reviewed: 2026-12-23 · verified against code._
