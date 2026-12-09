# CLI

Use `v2t --help` or `v2t <command> --help` for usage. `v2t` and `v2t run` both start dictation.

| Command | Purpose |
|---|---|
| [`v2t`](#v2t) | Run push-to-talk dictation |
| [`transcribe`](#transcribe) | Transcribe audio or video files |
| [`serve`](#serve) | Serve the transcription model to other apps on this Mac |
| [`history`](#history) | Read or search past transcriptions |
| [`dictionary`](#dictionary) | Manage terms and replacements |
| [`setup`](#setup) | Choose models interactively |
| [`status`](#status) | Show engine state |
| [`stop`](#stop) | Stop the engine |
| [`config`](#config) | Read or change configuration |
| [`menubar`](#menubar) | Install, open or build the menu app |
| [`service`](#service) | Manage the login item |
| [`agents`](#agents) | Give coding agents the v2t skills and note |
| [`update`](#update) | Check for updates and print upgrade commands |

## v2t

```bash
v2t --strict
```

| Option | Value | Effect |
|---|---|---|
| `--config` | path | Use this configuration file |
| `--backend` | `parakeet-coreml`, `parakeet`, `whisper`, `qwen3-asr` | Transcription backend |
| `--model` | model ID or Core ML folder | Override the transcription model |
| `--cleanup-engine` | `mlx`, `ollama` | Cleanup engine |
| `--cleanup-model` | model ID or Ollama tag | Override the cleanup model |
| `--no-cleanup` | | Skip LLM cleanup |
| `--casual` | | Light cleanup, the default |
| `--strict` | | Also restructure and remove false starts |
| `--pause-music` | | Pause media while recording; requires `nowplaying-cli` |

## transcribe

```bash
v2t transcribe memo.opus
```

| Argument or option | Value | Effect |
|---|---|---|
| `AUDIO …` | file paths | Files to transcribe; formats supported by ffmpeg |
| `--config` | path | Use this configuration file |
| `--backend` | `parakeet-coreml`, `parakeet`, `whisper`, `qwen3-asr` | Transcription backend |
| `--model` | model ID or Core ML folder | Override the transcription model |
| `--clean` | | Enable LLM cleanup, off by default for files |
| `--casual` | | Light cleanup; implies `--clean` |
| `--strict` | | Restructuring cleanup; implies `--clean` |

Requires the `ffmpeg` command. In a terminal, it prints the result and copies it to the clipboard. Redirected output is plain text without a clipboard copy. Dictionary replacements apply with cleanup on or off.

## serve

```bash
v2t serve
curl -s http://127.0.0.1:8178/v1/audio/transcriptions -F file=@memo.m4a
```

Loads the transcription model once and keeps it in memory, then answers OpenAI's transcription API on `127.0.0.1`, so any app that can use OpenAI for speech-to-text can use v2t instead by setting its base URL to `http://127.0.0.1:8178/v1`. The audio never leaves the Mac.

| Option | Value | Effect |
|---|---|---|
| `--port` | number | Port on `127.0.0.1`, 8178 by default; `0` picks a free one |
| `--config` | path | Use this configuration file |
| `--backend` | `parakeet-coreml`, `parakeet`, `whisper`, `qwen3-asr` | Transcription backend |
| `--model` | model ID or Core ML folder | Override the transcription model |
| `--allow-origin` | origin, repeatable | Let a web page at this origin call it, besides pages on `localhost` |

| Route | Answer |
|---|---|
| `POST /v1/audio/transcriptions` | Multipart `file` (anything ffmpeg reads; a 16 kHz WAV skips ffmpeg), `response_format` `json` (`{"text": …}`, the default) or `text`, and `cleanup=true` to run the LLM cleanup. Other fields, such as `model` and `language`, are ignored. Dictionary replacements always apply. |
| `GET /v1/models` | The loaded backend |
| `GET /` or `/health` | 200 once the model is loaded, 503 while it loads |

It listens on `127.0.0.1` only and refuses a request whose `Host` is not this server, and a web page whose origin is not a `localhost` one or one given with `--allow-origin`. Requests are transcribed one at a time in the order they arrive. It runs beside the dictation engine and loads its own copy of the model. Transcriptions are not added to history.

## history

```bash
v2t history standup --raw
```

| Argument or option | Value | Effect |
|---|---|---|
| `term` | text | Match raw or cleaned text |
| `--last`, `-n` | integer | Recent entries to show; default `10`, `0` for all |
| `--raw` | | Also show raw transcription |
| `--json` | | Print JSON lines |

## dictionary

```bash
v2t dictionary add "my sequel => MySQL"
```

| Subcommand | Arguments | Effect |
|---|---|---|
| `show` | | List terms and replacements; the default |
| `add` | term or `heard => written` | Add an entry |
| `apply` | optional text file | Apply replacements; read standard input if no file is given |
| `import-wispr` | optional `--db PATH` | Import from Wispr Flow's local dictionary database |

## setup

`v2t setup` prompts for models and writes `config.toml`. Run it in a terminal, or use `v2t config --init` for defaults without questions.

## status

`v2t status` prints a tab-separated line with state, models, cleanup mode, launch error and the last dictation's warning.

| State | Meaning |
|---|---|
| `off` | No engine running |
| `loading-stt`, `loading-cleanup` | Loading models |
| `idle` | Ready |
| `recording`, `transcribing`, `cleaning`, `delivering` | Dictation in progress |
| `cancelled`, `stopping` | Cancelled or shutting down |
| `launch-error` | Startup failed; read the error field |

## stop

`v2t stop` requests shutdown. `--force` kills the engine immediately.

## config

| Argument or option | Effect |
|---|---|
| `--init` | Write a commented file if none exists |
| `--path` | Print paths only |
| `--json` | Print paths, settings and model choices as JSON |
| `set SECTION.KEY VALUE …` | Change settings; multiple pairs are validated and written together |

```bash
v2t config set cleanup.mode strict
```

## menubar

| Argument or option | Effect |
|---|---|
| `install` | Compile into `~/Applications` and open; the default action |
| `open` | Open the installed app |
| `build PATH` | Build a portable bundle at a directory or `.app` path |
| `--identity` | Code-signing identity for `build` |

For a prebuilt app, use [Homebrew](../getting-started.md#the-menu-app-optional). `install` refuses when the Homebrew copy is present, to avoid conflicting permissions.

## service

| Subcommand | Effect |
|---|---|
| `install` | Install the login item and start the menu app |
| `start`, `stop` | Start or stop it now |
| `status` | Show whether it is loaded |
| `uninstall` | Remove the login item |

## agents

| Argument or option | Effect |
|---|---|
| (none) | Show, for Claude Code, Codex and Pi, whether the v2t skills are installed and the note line is present |
| `install skills HARNESS` | Copy `v2t-transcribe` and `v2t-dictionary` into that agent's skills folder, replacing older copies |
| `install line HARNESS` | Append the note line to that agent's `CLAUDE.md` or `AGENTS.md` |
| `remove skills HARNESS`, `remove line HARNESS` | Undo either; other skills and lines are left alone |
| `--json` | Print the status as JSON (the menu app reads this) |

`HARNESS` is `claude` (`~/.claude/skills`, `~/.claude/CLAUDE.md`), `codex` (`~/.agents/skills`, `~/.codex/AGENTS.md`) or `pi` (`~/.pi/agent/skills`, `~/.pi/agent/AGENTS.md`). The note line ends with `<!-- voice2text -->`.

## update

`v2t update` checks for a newer release and prints the appropriate upgrade commands. Contributors handle source-checkout installs. Results are cached for one day.

| Option | Effect |
|---|---|
| `--json` | Print the result as JSON |
| `--app` | App bundle path, for identifying a Homebrew install |
| `--app-version` | That bundle's version |

---
<!-- doc-audit:last-reviewed -->
_Last reviewed: 2026-11-11 · commit `641c3a0` · verified against code._
