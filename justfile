# Lint with ruff
lint:
    uv run ruff check v2t/ tests/

# Fast checks; no models, microphone, or permissions needed
check: lint
    uv run python -m unittest -v tests.test_smoke tests.test_agents tests.test_apple_cleanup tests.test_build_app tests.test_ci_lists tests.test_cleanup_eval tests.test_coreml_cleanup_job tests.test_cleanup_hillclimb tests.test_cleanup_judge tests.test_fetch_transit tests.test_grid_at tests.test_hotkeys tests.test_input_device tests.test_install_script tests.test_kb_local_dictation tests.test_kb_log_report tests.test_leaderboard tests.test_model_intake tests.test_notes_receiver tests.test_own_voice tests.test_phone_bench tests.test_phone_bench_models tests.test_prompt_search tests.test_qwen_coreml tests.test_serve tests.test_short_windows tests.test_swift_engine tests.test_term_bias tests.test_unfinished tests.test_voicearena
    uv run python -m v2t.config
    uv run python -m v2t.backends
    xcrun swiftc -typecheck -parse-as-library -target "$(uname -m)-apple-macos14.0" v2t/native/*.swift v2t/native/dictionary/*.swift -framework AppKit -framework AVFoundation -framework ApplicationServices -framework Carbon -framework CloudKit -framework CoreAudio -framework Security -framework ServiceManagement -framework SwiftUI
    zsh tests/native/run.zsh

# Contributor benchmark harness (the dev group includes optional Whisper)
bench *args:
    uv run python -m v2t.bench {{args}}

# Speech-to-text model intake dashboard over the ASR grid's results (maintainers)
intake:
    uvx marimo run --sandbox utils/model_intake/intake.py

# Build the package
build: check
    rm -rf dist/
    uv build
    uvx twine check dist/*

# Publish to PyPI (reads UV_PUBLISH_TOKEN from the environment)
publish:
    uv publish dist/*

# Sign, notarise and staple the menu app for other Macs; --publish uploads it and rewrites the cask
release-macos *args:
    scripts/release-macos.sh {{args}}

# Build and publish only from a clean checkout
release:
    @test -z "$(git status --porcelain --untracked-files=all)" || (echo "working tree must be clean"; exit 1)
    just build
    just publish
