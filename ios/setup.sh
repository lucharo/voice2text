#!/bin/bash
# Generate the Xcode project, and optionally build or test.
#   ./setup.sh          generate V2T.xcodeproj
#   ./setup.sh test     generate + run the app's unit and UI tests on an iPhone simulator
# The keyboard engines and the speech engine have their own Mac-run tests: (cd Packages/V2TKeyboardCore && swift test),
# (cd Packages/V2TSpeech && swift test).
# Env: V2T_TEAM (Apple development team for signing), V2T_SIM (simulator name or UDID; default: first iPhone).
set -euo pipefail
cd "$(dirname "$0")"
export V2T_TEAM=${V2T_TEAM:-7V3HZUL435}
uv run --quiet tools/build_lexicons.py build/lexicons   # pinned AOSP word lists + Tatoeba bigrams -> keyboard lexicons
uv run --quiet tools/fetch_misspellings.py build/misspellings   # pinned real misspellings + correct text for the autocorrect tests
# pinned real phone taps (18 MB download) for the touch-model eval; the eval is skipped without them, so a host
# that is down does not stop a build
uv run --quiet tools/fetch_noisy_typing.py build/noisy-typing || echo "noisy-typing data not fetched: NoisyTypingEval is skipped" >&2
# a synthetic dictation for the Simulator UI tests (V2T_FIXTURE_AUDIO), so no test records the room
if [ ! -f build/fixtures/dictation-en.wav ]; then
  mkdir -p build/fixtures
  say -o build/fixtures/dictation-en.aiff "Testing the v two t keyboard on the simulator."
  afconvert -f WAVE -d LEF32@16000 -c 1 build/fixtures/dictation-en.aiff build/fixtures/dictation-en.wav
fi
# about 3 s of speech is ~190 KB; `say` run over ssh on Max wrote ~4 KB of nothing, and every dictation UI test then
# typed nothing (2026-12-09). Checked on every run, so a silent clip left by an earlier run is caught too.
if [ "$(wc -c < build/fixtures/dictation-en.wav)" -lt 50000 ]; then
  rm -f build/fixtures/dictation-en.aiff build/fixtures/dictation-en.wav
  echo "setup.sh: the test clip has no speech (say made none); copy build/fixtures/dictation-en.wav from a Mac where it worked" >&2
  exit 1
fi
xcodegen generate --quiet

if [ "${1:-}" = test ]; then
  sim=${V2T_SIM:-$(xcrun simctl list devices available | sed -nE 's/^ +iPhone[^(]*\(([0-9A-F-]{36})\).*/\1/p' | head -1)}
  [ -n "$sim" ] || { echo "no iPhone simulator available; create one in Xcode" >&2; exit 1; }
  xcodebuild -project V2T.xcodeproj -scheme V2T -destination "id=$sim" -derivedDataPath build -quiet test
fi
