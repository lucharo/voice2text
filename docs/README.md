# Documentation index

Luis confirmed on 5 November 2026 that current user and maintainer documentation may be rewritten. Historical reports, dated experiments and raw benchmark records retain their original meaning. The site builds only `docs/public/`; this index and the dictionary remain contributor metadata.

<!-- doc-index:begin -->
| Doc | What | Class | Owns |
| --- | --- | --- | --- |
| `README.md` | Decide whether to install | evergreen | `pyproject.toml`, `Casks/*` |
| `docs/public/index.md` | Multi-surface landing page (Mac, iPhone & iPad, CLI & Local API) | evergreen | `v2t/cli.py`, `ios/App/*`, `v2t/native/*` |
| `docs/public/getting-started.md` | Install, grant permissions and dictate across surfaces | evergreen | `v2t/app.py`, `v2t/menubar.py`, `Casks/*` |
| `docs/public/guide.md` | Mac app: menu bar, pill, per-app cleanup, recent dictations, files, `v2t serve`, history, dictionary and coding agents | evergreen | `v2t/cli.py`, `v2t/config.py`, `v2t/backends.py`, `v2t/native/*` |
| `docs/public/iphone.md` | iPhone and iPad setup, dictation, mic switcher, Action button notes and device limits | evergreen | `ios/App/*`, `ios/Keyboard/*`, `ios/Shared/*` |
| `docs/public/privacy.md` | Data use and local storage | evergreen | `ios/App/*`, `v2t/app.py` |
| `docs/public/how-it-works.md` | On-device pipeline across Mac, iPhone/iPad and `v2t serve` | evergreen | `v2t/app.py`, `v2t/backends.py`, `v2t/coreml.py` |
| `docs/public/engines.md` | Speech models, frameworks, chips, speed-ups and other platforms; what ships today and what is coming | evergreen | `v2t/backends.py`, `v2t/coreml.py`, `v2t/config.py`, `ios/Packages/V2TSpeech/*`, `engine/*`, `utils/asr_grid/plot_chips.py` |
| `docs/public/faq.md` | Resolve common visible problems | evergreen | `v2t/app.py`, `v2t/config.py`, `v2t/native/Voice2Text.swift` |
| `docs/public/reference/cli.md` | Supported commands, `v2t serve` API and flags | evergreen | `v2t/cli.py`, `v2t/serve.py` |
| `docs/public/reference/config.md` | Configuration keys, per-app cleanup rules and defaults | evergreen | `v2t/config.py`, `v2t/backends.py` |
| `docs/public/benchmarks.md` | Interpret published historical measurements | evergreen | `docs/public/assets/benchmarks.json`, `docs/public/assets/intake-snapshot.json`, `docs/public/intake/index.html`, `docs/public/javascripts/benchmarks.js`, `docs/public/assets/dictation-leaderboard.json`, `docs/public/javascripts/leaderboard.js`, `utils/model_intake/*` |
| `docs/public/maintainers/index.md` | Build, check and release | evergreen | `justfile`, `.github/workflows/*` |
| `ios/README.md` | Current iOS contributor instructions | evergreen | `ios/App/*`, `ios/Shared/*`, `ios/Packages/V2TSpeech/*`, `ios/project.yml`, `Package.swift` |
| `docs/DICTIONARY.md` | Load-bearing terminology | evergreen | — |
| `internal/**`, dated reports, experiment logs and raw result records | Preserve historical decisions and measurements | point-in-time | — |
<!-- doc-index:end -->
