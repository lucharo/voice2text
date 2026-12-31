---
title: CLI and Local API
description: "Every v2t command, file transcription, the local OpenAI-compatible transcription server (v2t serve) and coding-agent skills."
---

# CLI and Local API

The [Mac app includes `v2t`](../getting-started.md#install-and-dictate). Use `v2t --help` or `v2t <command> --help` for usage and `v2t --version` for the version.

| Command | Purpose |
| --- | --- |
| [`v2t` or `v2t run`](#v2t) | Run push-to-talk dictation |
| [`setup`](#setup) | Choose speech and cleanup models |
| [`menubar`](#menubar) | Open Voice2Text |
| [`service`](#service) | Start or stop the app and set Start at Login |
| [`transcribe`](#transcribe) | Transcribe audio or video files |
| [`serve`](#serve) | Serve the transcription model over OpenAI's API on `127.0.0.1` |
| [`bench`](#bench) | Compare speech and cleanup speed on this Mac |
| [`history`](#history) | Read or search past transcriptions |
| [`dictionary`](#dictionary) | Manage terms and replacements |
| [`agents`](#agents) | Give coding agents the v2t skills and note |
| [`config`](#config) | Read or change configuration (including per-app cleanup) |
| [`status`](#status) | Show engine state |
| [`stop`](#stop) | Stop the engine |
| [`update`](#update) | Check for a newer release |

## v2t { #v2t }

Run `v2t` alone to dictate without the menu app. Hold **Fn**, speak and let go. **Ctrl+C** stops the engine. Only one dictation engine can run at a time.

`v2t run` does the same. Both read [config.toml](config.md). `--config work.toml` selects another file. The other options override settings for this run only: the engine won't write the file or pick up edits to it until it restarts.

| Option | Effect |
| --- | --- |
| `--model` or `--backend` | Choose a [speech model](#transcribe) |
| `--cleanup-engine` | Use `mlx`, `ollama` or `apple` |
| `--cleanup-model` | Choose a model from `v2t run --help` |
| `--no-cleanup` | Skip cleanup |
| `--casual` or `--strict` | Choose light or restructuring cleanup |
| `--pause-music` | Pause music while recording |

## setup { #setup }

`v2t setup` asks which speech model to use and whether to clean up dictations. If Ollama is installed you can choose it instead of MLX. It asks before changing an existing file. For defaults without questions use `v2t config --init`.

## menubar { #menubar }

`v2t menubar`, `v2t menubar install` and `v2t menubar open` open the installed app or print the installation command. `v2t menubar build` points to the build script in the repository.

## service { #service }

`v2t service install` turns on **Start at Login**. macOS may ask you to approve Voice2Text in **System Settings → General → Login Items**. `v2t service uninstall` turns it off.

`v2t service start` opens the app with dictation on. `v2t service stop` quits it and its engine, leaving a separate Terminal engine alone. `v2t service status` reports what's running and whether the app starts at login.

## transcribe { #transcribe }

```bash
v2t transcribe memo.opus
v2t transcribe --clean meeting.mp4 > notes.txt
```

| Argument or option | Value | Effect |
| --- | --- | --- |
| `FILES …` | one or more paths | Audio or video files |
| `--config` | path | Use this configuration file |
| `--model` or `--backend` | `parakeet-v3-coreml`, `qwen3-asr`, `cohere-nano`, `bark-3.0-pro` | Pick a speech model for this command |
| `--clean` | | Enable LLM cleanup (off by default for files) |
| `--casual` | | Light cleanup; implies `--clean` |
| `--strict` | | Restructuring cleanup; implies `--clean` |

Both `transcribe` and `serve` read 16-bit PCM WAV at 16 kHz directly. For other audio and video, install `ffmpeg` (`brew install ffmpeg`). `--model` and `--backend` are aliases. Use one, not both. Either also accepts a [listed full model ID or backend](config.md#transcription-backends). `parakeet-coreml` selects Parakeet v3. An unknown model on the command line is an error.

In a terminal, `transcribe` prints the result and copies it to the clipboard. Redirected output is plain text without a clipboard copy. With several files each result starts with `# filename`. Dictionary replacements apply with cleanup on or off. Choose at most one of `--casual` and `--strict`.

## From Python { #python }

Install with `uv add voice2text` or `pip install voice2text` on Python 3.11 or later.

```python
from v2t import Engine, transcribe

text = transcribe("memo.m4a")
with Engine() as engine:
    first = engine.transcribe("one.wav")
    second = engine.transcribe("two.m4a", clean=True)
```

`transcribe` starts a local [server](#serve) for one file. `Engine` reuses the loaded model until the block ends. Both accept `model=` with the same choices as `--model` above. You get a string or a `v2t.EngineError`. Neither writes history or changes the clipboard.

## serve { #serve }

```bash
v2t serve
curl -s http://127.0.0.1:8178/v1/audio/transcriptions -F file=@memo.m4a
```

Loads the transcription model once and keeps it warm in memory, then answers OpenAI's transcription API on `127.0.0.1`. Any app that supports a custom OpenAI speech-to-text base URL can point at `http://127.0.0.1:8178/v1` and keep every recording on your Mac.

| Option | Value | Effect |
| --- | --- | --- |
| `--port` | integer from 0 to 65535 | Port on `127.0.0.1`, `8178` by default; `0` picks a free one |
| `--config` | path | Use this configuration file |
| `--model` or `--backend` | Same choices as [transcribe](#transcribe) | Pick one speech model for the server |
| `--allow-origin` | origin, repeatable | Allow a web page at this origin as well as local pages |

| Route | Answer |
| --- | --- |
| `POST /v1/audio/transcriptions` | Multipart `file` (same formats as `transcribe`), `response_format` `json` (`{"text": …}`, default) or `text`, and `cleanup=true` (also `1` or `yes`) to run LLM cleanup. Fields such as `model` and `language` are ignored. Dictionary replacements always apply. |
| `GET /v1/models` | List containing the loaded backend |
| `GET /v1/models/<backend>` | That backend's details |
| `GET /` or `/health` | `200` once the model is loaded, `503` while loading |

The request body limit is 100 MiB, including the multipart fields. The `GET` routes also accept `HEAD`. `v2t serve` binds to `127.0.0.1` only, checks `Host` on every request and allows browser `Origin` headers only from HTTP or HTTPS on `localhost`, `127.0.0.1` or `[::1]`, or from origins passed with `--allow-origin`. Requests are transcribed in order, one at a time. It runs beside the dictation engine with its own copy of the model, and requests are not added to history.

## bench { #bench }

```bash
v2t bench
v2t bench --stt --stt-models parakeet-v3-coreml cohere-nano
v2t bench --cleanup --cleanup-models v2t-cleanup-0.8B Qwen3.5-2B --repeat 5 --out cleanup.md
```

By default, `bench` tries both kinds of model already on your Mac. It uses three clips made with macOS `say` and three fixed texts, never your microphone, dictionary or history. It measures speed, not accuracy.

| Option | Effect |
| --- | --- |
| `--stt` or `--cleanup` | Run only speech or only cleanup |
| `--stt-models` or `--cleanup-models` | Choose one or more models for that table, separated by spaces. See `v2t bench --help` for names. Only named models can download. For Ollama, pull the model first. |
| `--repeat N` | Time each sample `N` times and report the median (default `3`) |
| `--out PATH` | Save the Markdown printed to standard output here instead of in `~/.v2t/benchmarks/results/` |

Each model loads in a fresh process, including a warm-up. macOS may have the files cached. Peak memory is that process's physical footprint, not memory used by other services. Ollama runs separately, so its cell shows `-`. For speech, `10×` means ten seconds of audio took one second to transcribe.

Skipped models and failures go to standard error. If no model finishes, `bench` exits with status `1`.

## history { #history }

```bash
v2t history standup --raw
```

| Argument or option | Value | Effect |
| --- | --- | --- |
| `term` | text | Match raw or cleaned text, ignoring case |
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

`HARNESS` is `claude` (`~/.claude/skills`, `~/.claude/CLAUDE.md`), `codex` (`~/.agents/skills`, `~/.codex/AGENTS.md`) or `pi` (`~/.pi/agent/skills`, `~/.pi/agent/AGENTS.md`). The note line ends with `<!-- voice2text -->` or `<!-- voice2text +blank -->` if v2t added a blank line before it.

## config { #config }

`v2t config` prints the paths and [settings](config.md), including defaults for keys you have not set.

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

## status { #status }

`v2t status` prints a tab-separated line with state, speech model, cleanup model, cleanup mode, error and the last dictation's warning.

| State | Meaning |
| --- | --- |
| `off` | No engine running |
| `loading-stt`, `loading-cleanup` | Waiting for the speech model to load or wake from idle, or for the cleanup model to load |
| `idle` | Ready |
| `recording`, `transcribing`, `cleaning`, `delivering` | Dictation in progress |
| `cancelled`, `stopping` | Cancelled or shutting down |
| `error`, `launch-error` | Dictation or startup failed; read the error field |

## stop { #stop }

`v2t stop` requests shutdown. `--force` kills the engine immediately.

## update { #update }

`v2t update` checks GitHub for a newer release and tells you [how to update](../getting-started.md#update). A successful check is cached for a day, a failed one for an hour.

| Option | Effect |
| --- | --- |
| `--json` | Print the result as JSON |
| `--app PATH`, `--app-version VERSION` | The app supplies its path and running version for the check |
| `--stage-app VERSION` | The app downloads and verifies this release |
| `--swap-app VERSION --bundle PATH` | The app replaces the named bundle with the staged release and reopens it |

---
<!-- doc-audit:last-reviewed -->
_Last reviewed: 2026-12-13 · verified against code._
