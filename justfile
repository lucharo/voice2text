# Lint with ruff
lint:
    uv run --only-group lint ruff check tests/ scripts/ pypi/

# Fast checks; no models, microphone, or permissions needed
check: lint
    uv run python -m unittest -v tests.test_build_app tests.test_ci_lists tests.test_cleanup_eval tests.test_coreml_cleanup_job tests.test_cleanup_hillclimb tests.test_cleanup_judge tests.test_fetch_transit tests.test_grid tests.test_grid_at tests.test_install_script tests.test_kb_local_dictation tests.test_kb_log_report tests.test_leaderboard tests.test_letter_timing tests.test_model_intake tests.test_notes_receiver tests.test_own_voice tests.test_phone_bench tests.test_phone_bench_models tests.test_prompt_search tests.test_qwen_coreml tests.test_voicearena
    xcrun swiftc -typecheck -parse-as-library -target "$(uname -m)-apple-macos14.0" v2t/native/*.swift v2t/native/dictionary/*.swift -framework AppKit -framework AVFoundation -framework ApplicationServices -framework Carbon -framework CloudKit -framework CoreAudio -framework Security -framework ServiceManagement -framework SwiftUI
    zsh tests/native/run.zsh

# Contributor benchmark harness (the dev group includes optional Whisper)
bench *args:
    uv run python utils/asr_grid/bench.py {{args}}

# Speech-to-text model intake dashboard over the ASR grid's results (maintainers)
intake:
    uvx marimo run --sandbox utils/model_intake/intake.py

# Build the app, signed with the best identity in the keychain (needs Xcode 26)
app:
    python3 scripts/build_app.py app build/Voice2Text.app

# Sign, notarise and staple the menu app for other Macs; --publish uploads it and rewrites the cask
release-macos *args:
    scripts/release-macos.sh {{args}}
