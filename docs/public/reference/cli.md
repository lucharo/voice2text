---
title: CLI and Local API
description: "Every v2t command, file transcription, the local OpenAI-compatible transcription server (v2t serve) and coding-agent skills."
---

# CLI and Local API

Use `v2t --help` or `v2t <command> --help` for usage. `v2t` and `v2t run` both start push-to-talk dictation.

| Command | Purpose |
| --- | --- |
| [`v2t`](#v2t) | Run push-to-talk dictation |
| [`transcribe`](#transcribe) | Transcribe audio or video files |
| [`serve`](#serve) | Serve the transcription model over OpenAI's API on `127.0.0.1` |
| [`history`](#history) | Read or search past transcriptions |
| [`dictionary`](#dictionary) | Manage terms and replacements |
| [`agents`](#agents) | Give coding agents the v2t skills and note |
| [`config`](#config) | Read or change configuration (including per-app cleanup) |
| [`setup`](#setup) | Choose models interactively |
| [`status`](#status) | Show engine state |
| [`stop`](#stop) | Stop the engine |
| [`menubar`](#menubar) | Install, open or build the menu app |
| [`service`](#service) | Manage the login item |
| [`update`](#update) | Check for updates and print upgrade commands |

## v2t { #v2t }

```bash
v2t --strict
```

| Option | Value | Effect |
| --- | --- | --- |
| `--config` | path | Use this configuration file |
| `--backend` | `parakeet-coreml`, `parakeet`, `whisper`, `qwen3-asr` | Transcription backend |
| `--model` | model ID or Core ML folder | Override the transcription model |
| `--cleanup-engine` | `mlx`, `ollama`, `apple` | Cleanup engine |
| `--cleanup-model` | model ID or Ollama tag | Override the cleanup model |
| `--no-cleanup` | | Skip LLM cleanup |
| `--casual` | | Light cleanup, the default |
| `--strict` | | Also restructure and remove false starts |
| `--pause-music` | | Pause media while recording; requires `nowplaying-cli` |

## transcribe { #transcribe }

```bash
v2t transcribe memo.opus
v2t transcribe --clean meeting.mp4 > notes.txt
```

| Argument or option | Value | Effect |
| --- | --- | --- |
| `AUDIO …` | file paths | Files to transcribe; any format supported by `ffmpeg` |
| `--config` | path | Use this configuration file |
| `--backend` | `parakeet-coreml`, `parakeet`, `whisper`, `qwen3-asr` | Transcription backend |
| `--model` | model ID or Core ML folder | Override the transcription model |
| `--clean` | | Enable LLM cleanup (off by default for files) |
| `--casual` | | Light cleanup; implies `--clean` |
| `--strict` | | Restructuring cleanup; implies `--clean` |

Requires `ffmpeg`. In a terminal, it prints the result and copies it to the clipboard. Redirected output is plain text without a clipboard copy. Dictionary replacements apply with cleanup on or off. Long recordings are split at quiet moments by `parakeet-coreml` (~12 s cuts, 15 s maximum window), `parakeet` on MLX (files of 60 s or more into ~30 s pieces) and `qwen3-asr` (~30 s pieces); `whisper` decodes files whole.

## serve { #serve }

```bash
v2t serve
curl -s http://127.0.0.1:8178/v1/audio/transcriptions -F file=@memo.m4a
```

Loads the transcription model once and keeps it warm in memory, then answers OpenAI's transcription API on `127.0.0.1`. Any app that supports a custom OpenAI speech-to-text base URL can point at `http://127.0.0.1:8178/v1` and keep every recording on your Mac.

| Option | Value | Effect |
| --- | --- | --- |
| `--port` | number | Port on `127.0.0.1`, `8178` by default; `0` picks a free one |
| `--config` | path | Use this configuration file |
| `--backend` | `parakeet-coreml`, `parakeet`, `whisper`, `qwen3-asr` | Transcription backend |
| `--model` | model ID or Core ML folder | Override the transcription model |
| `--allow-origin` | origin, repeatable | Allow a web page at this origin, besides pages on `localhost` |

| Route | Answer |
| --- | --- |
| `POST /v1/audio/transcriptions` | Multipart `file` (anything `ffmpeg` reads; a 16 kHz WAV skips `ffmpeg`), `response_format` `json` (`{"text": …}`, default) or `text`, and `cleanup=true` to run LLM cleanup. Fields such as `model` and `language` are ignored. Dictionary replacements always apply. |
| `GET /v1/models` | The loaded backend |
| `GET /` or `/health` | `200` once the model is loaded, `503` while loading |

`v2t serve` binds to `127.0.0.1` only, checks `Host` on every request (preventing DNS rebinding), and allows browser `Origin` headers only from `localhost` or origins passed with `--allow-origin`. Requests are transcribed in order, one at a time. It runs beside the dictation engine with its own copy of the model, and requests are not added to history.

## history { #history }

```bash
v2t history standup --raw
```

| Argument or option | Value | Effect |
| --- | --- | --- |
| `term` | text | Match raw or cleaned text |
| `--last`, `-n` | integer | Recent entries to show; default `10`, `0` for all |
| `--raw` | | Also show raw transcription |
| `--json` | | Print JSON lines |

## dictionary { #dictionary }

```bash
v2t dictionary add "my sequel => MySQL"
```

| Subcommand | Arguments | Effect |
| --- | --- | --- |
| `show` | | List terms and replacements; the default |
| `add` | term or `heard => written` | Add an entry |
| `apply` | optional text file | Apply replacements; reads standard input if no file is given |
| `import-wispr` | optional `--db PATH` | Import from Wispr Flow's local dictionary database |

## agents { #agents }

| Argument or option | Effect |
| --- | --- |
| (none) | Show, for Claude Code, Codex and Pi, whether the v2t skills are installed and the note line is present |
| `install skills HARNESS` | Copy `v2t-transcribe`, `v2t-dictionary` and `v2t-notes-receiver` into that agent's skills folder, replacing older copies |
| `install line HARNESS` | Append the note line to that agent's `CLAUDE.md` or `AGENTS.md` |
| `remove skills HARNESS`, `remove line HARNESS` | Undo either; other skills and lines are left alone |
| `--json` | Print the status as JSON (read by the menu app) |

`HARNESS` is `claude` (`~/.claude/skills`, `~/.claude/CLAUDE.md`), `codex` (`~/.agents/skills`, `~/.codex/AGENTS.md`) or `pi` (`~/.pi/agent/skills`, `~/.pi/agent/AGENTS.md`). The note line ends with `<!-- voice2text -->`.

## config { #config }

| Argument or option | Effect |
| --- | --- |
| `--init` | Write a commented `config.toml` if none exists |
| `--path` | Print paths only |
| `--json` | Print paths, settings, per-app metadata and model choices as JSON |
| `set SECTION.KEY VALUE …` | Change settings; multiple pairs are validated and written together |

```bash
v2t config set cleanup.mode strict
v2t config set cleanup.apps.Ghostty cleanup cleanup.apps.Slack none
```

## setup { #setup }

`v2t setup` prompts for models and writes `config.toml`. Run it in a terminal, or use `v2t config --init` for defaults without prompts.

## status { #status }

`v2t status` prints a tab-separated line with state, models, cleanup mode, launch error and the last dictation's warning.

| State | Meaning |
| --- | --- |
| `off` | No engine running |
| `loading-stt`, `loading-cleanup` | Loading models |
| `idle` | Ready |
| `recording`, `transcribing`, `cleaning`, `delivering` | Dictation in progress |
| `cancelled`, `stopping` | Cancelled or shutting down |
| `launch-error` | Startup failed; read the error field |

## stop { #stop }

`v2t stop` requests shutdown. `--force` kills the engine immediately.

## menubar { #menubar }

| Argument or option | Effect |
| --- | --- |
| `install` | Compile into `~/Applications` and open; the default action |
| `open` | Open the installed app |
| `build PATH` | Build a portable bundle at a directory or `.app` path |
| `--identity` | Code-signing identity for `build` |

For a prebuilt, signed app with iCloud dictionary sync, use [Homebrew](../getting-started.md#the-menu-app-optional). `install` refuses when the Homebrew copy is present, to avoid conflicting permissions.

## service { #service }

| Subcommand | Effect |
| --- | --- |
| `install` | Install the login item and start the menu app |
| `start`, `stop` | Start or stop it now |
| `status` | Show whether it is loaded |
| `uninstall` | Remove the login item |

## update { #update }

`v2t update` checks for a newer release and prints the upgrade commands. Contributors handle source-checkout installs. Results are cached for one day.

| Option | Effect |
| --- | --- |
| `--json` | Print the result as JSON |
| `--app` | App bundle path, for identifying a Homebrew install |
| `--app-version` | That bundle's version |

---
<!-- doc-audit:last-reviewed -->
_Last reviewed: 2026-12-13 · verified against code._
