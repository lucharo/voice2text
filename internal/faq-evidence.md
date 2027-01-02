<!-- Maintainer-only. Never built into the docs site; public pages never link here. -->

# User FAQ: sources and verification

The answers users read are in `docs/faq.md`. These are the original entries with their code sources, measurements and verification dates, including notes from the managed work Mac.

## How can I tell whether Voice2Text is still loading or healthy?

**Short answer:** “Loading transcription model…” means startup is still in progress. “Stop v2t”
only means the engine process exists; it does not prove the models are ready. The app is ready when
the menu says “Ready” or `v2t status` reports `idle`, permissions are granted, and no launch error is
shown. That confirms service-level health, but only a real hold-and-release hotkey dictation (Fn by
default) confirms end-to-end recording, transcription, cleanup and paste.

If the menu remains on a loading state, allow first-launch model loading to finish and inspect
**Log**. “Could not start — open Log” or a non-empty error field from `v2t status` is an explicit
failure. During active use, `recording`, `transcribing`, and `cleaning` are healthy working states.

### Sources

- [Menu state rendering](../v2t/native/Voice2Text.swift) — maps startup, ready, active and error
  states and shows why “Stop v2t” can appear before readiness.
- [Status command](https://github.com/lucharo/voice2text/blob/v0.9.1/v2t/cli.py) — reports live state, selected models, mode and launch error.
- [Smoke tests](https://github.com/lucharo/voice2text/blob/v0.9.1/tests/test_smoke.py) — verifies the `idle` status output and error-state
  behaviour.
- [Getting started](../docs/getting-started.md) and [FAQ](../docs/faq.md) — document the live menu states, `v2t status`, permissions and
  the hotkey interaction.

_Created: 2026-08-29 · Updated: 2026-08-29 · Verified: 2026-08-29 · Scope/version: v0.3.0
behaviour._

## Why did the models take 45 seconds to load, and does v2t ever need the Hugging Face revision checks?

**Short answer:** The weights load in a few seconds from the local cache (figures below). The 45 s
was Hugging Face's revision check, one round trip per model file, which stalls on slow or SSL-intercepted networks.
Measured on hotel Wi-Fi: Parakeet 45 s → 0.5 s and the cleanup model 19 s → 1.2 s with the checks
off. v2t now turns them off whenever the model's snapshot is already in the cache, and never needs
them at that point: a dictation tool has no reason to follow upstream weight updates on a warm start.
The checks still run for a first download or a partial cache, where the network is genuinely needed.

**Warm-start timings (updated 2026-10-19).** From the `parakeet ready (Ns)` and `cleanup (mlx)
ready (Ns)` lines in `~/.v2t/run/v2t.log` and `v2t.log.1` on the M4 Pro, 24 real starts from
2026-09-28 to 2026-10-15: Parakeet 1.7 s typical, 5.8 s p90, 15.6 s worst; cleanup (`Qwen3.5-2B`)
4.4 s typical, 5.3 s p90, 6.0 s worst; about 6 s a launch. A recount on 2026-10-19 found 25 starts
(Parakeet median 1.8 s, p90 6.1 s, worst 15.6 s; cleanup median 4.4 s, p90 5.5 s), the extra one
on 2026-10-15 15:27 under benchmark load, when Parakeet took 11.0 s and cleanup 23.5 s. Since
0.5.15 Parakeet is read as the 2.5 GB fp32 file and quantised to 8-bit at load
(`PARAKEET_BITS`, `_quantized()` in `v2t/backends.py`, 96547fd / #51); parakeet-mlx 0.5.2 reads
no `quantization` block, so saving an 8-bit copy (0.75 GB) would need a custom loader and is
deferred. The cleanup model's 4.4 s is the larger target.

**Core ML start-up (correction).** An earlier figure of 0.4 s for loading Core ML Parakeet
(issue #55 body, the 2026-10-15 prototype comment on #52) was wrong. Remeasured on 2026-10-19:
Core ML 3.3 to 4.9 s against 1.4 to 2.7 s for MLX. Split up the same day (#56, `loadparts.py`): `import coremltools` took 3.3 to 4.9 s
because it also imports torch, scikit-learn and scipy when installed (v2t's dev env has torch
through mlx-whisper); the four models then loaded in 0.1 to 0.3 s together, so the compile cache
is reused. With coremltools 9.0 alone, `import coremltools` took 0.69 s warm and 6.97 s cold;
with scikit-learn and scipy installed too, as every v2t install has them (parakeet-mlx → librosa →
scikit-learn, uv.lock), it took 1.27 to 1.57 s warm and 20.5 s cold. Draft #56's own run on 2026-10-15, under load
about 19, gave Core ML 2.8 to 3.8 s, MLX 8-bit 0.9 to 6.0 s and both models 4.1 to 5.4 s. The
first Neural Engine load after the model files change recompiles and took 28.8 s.

### Sources

- [`load_cache_first`](https://github.com/lucharo/voice2text/blob/v0.9.1/v2t/backends.py) — flips `huggingface_hub.constants.HF_HUB_OFFLINE`
  around the load when `cached_locally` finds a snapshot, and retries online on failure.
- [Smoke tests](https://github.com/lucharo/voice2text/blob/v0.9.1/tests/test_smoke.py) — `test_cached_models_load_without_hub_revision_checks`
  and `test_partial_cache_falls_back_to_an_online_load`.
- [How it works, Startup](../docs/how-it-works.md#startup) and the [FAQ](../docs/faq.md) — the
  user-facing statements.
- [PR #51](https://github.com/lucharo/voice2text/pull/51) (96547fd) — load-time quantisation,
  "quantization happens at load, ~2 s".
- [Draft PR #56](https://github.com/lucharo/voice2text/pull/56) — its Core ML load timings.

_Created: 2026-09-04 · Updated: 2026-10-19 · Verified: 2026-10-19 (log recount; timings measured
on an M4 Pro)._

## Why does the login service need the menu app? Why can't the engine just run all the time?

**Short answer:** Because macOS grants the microphone to an app identity, not to a bare process. The
engine is a Python process; started from a terminal it borrows that terminal's Microphone and
Accessibility grants, and started by `launchd` on its own it has no identity to be granted to, so
the microphone is silently denied. `Voice2Text.app` exists to be that identity: it asks for the two
permissions once, then starts and supervises one warm engine, and `v2t service install` launches the
same bundle at login so both routes share one stable grant. On a managed Mac that blocks unsigned
apps, the working alternative is a terminal window that stays open with `v2t` running; a Developer
ID-signed and notarised bundle would restore the menu route there.

### Sources

- [Menu app source](../v2t/native/Voice2Text.swift) — requests microphone and accessibility, then
  launches the engine with `V2T_LAUNCH_CONTEXT=menubar`.
- [LaunchAgent](https://github.com/lucharo/voice2text/blob/v0.9.1/v2t/service.py) — `ProgramArguments` runs the app bundle, not Python.
- [Getting started, the menu app](../docs/getting-started.md#the-menu-app-optional) — permissions paragraph.

_Created: 2026-09-04 · Updated: 2026-09-04 · Verified: 2026-09-04 · Scope: v0.3.x on macOS 26; the
launchd-without-bundle path has not been re-tested on this macOS version._

## How do I change between the pill styles?

**Short answer:** Open the menu-bar waveform icon and choose **Pill**. **Near text cursor** is the
default; in an app that exposes no text caret it sits at the bottom of the focused field or pane.
**Bottom of screen** pins it there, and **Off** hides it.

The bubble sits at the caret in apps that report caret bounds through accessibility: native text
views (TextEdit, Notes, Mail, Messages, Xcode) and, since 0.5.5, Chromium and Electron fields with
text in them (Chrome, Brave, Claude, Slack), measured from the character before the caret. An empty
Chromium field reports no caret, so the pill sits just below the field. Ghostty 1.3.1 reports its
focused pane but not where the cursor is inside it (its accessibility view has no caret-bounds
call), so there the pill sits at the bottom of the pane you are typing in.

The live transcript is experimental and off by default since 0.5.5: `live_transcript = true` under
`[transcription]` in `config.toml` turns it on. Words appear about 1 s after you say them, but an
early wrong word can pull you into correcting yourself mid-sentence. Cleanup shows a live seconds
counter. Placement persists across launches. See the
[pill section of How it works](../docs/how-it-works.md#the-pill) for Esc and Undo behaviour.

### Sources

- [Native menu and pill](../v2t/native/Voice2Text.swift) — selector, defaults, caret and pane
  anchors, rendering.
- [Ghostty 1.3.1 surface view](https://github.com/ghostty-org/ghostty/blob/v1.3.1/macos/Sources/Ghostty/Surface%20View/SurfaceView_AppKit.swift)
  — accessibility overrides, none for caret bounds.
- [Preview constants](https://github.com/lucharo/voice2text/blob/v0.9.1/v2t/backends.py) — `PREVIEW_STEP_S`, `PARTIAL_STEP_S` and the
  2026-10-06 preview measurements.
- [Engine status](https://github.com/lucharo/voice2text/blob/v0.9.1/v2t/app.py) and [smoke tests](https://github.com/lucharo/voice2text/blob/v0.9.1/tests/test_smoke.py) — streaming capability.

_Created: 2026-10-05 · Updated: 2026-10-05 · Verified: 2026-10-05 · Scope: v0.5.0 source,
native build and automated checks; live selector interaction was not exercised in this audit._

## A dictation came out as noise. Which microphone did v2t record from, and was it live?

**Short answer:** Look at the dictation's history row: `sqlite3 ~/.v2t/history/history.sqlite
"select ts, device, audio_s, loud_frac, peak, outcome from transcriptions order by id desc limit 5"`.
`device` is the macOS default input at the moment the recording started, and `loud_frac` is the
share of the recording with speech-level sound (a real dictation reads well above 0.1; a dead
input reads about 0, often with a `peak` near 1.0 from the pop of a Bluetooth link opening). When
`loud_frac` is under 2%, v2t already told you at the time: the text was pasted, but the log, a
macOS notification and the `warning` field of `v2t status` named the device and the level. The
usual cause is a Bluetooth headset whose hands-free (HFP) microphone link another app holds, Teams
in particular. Check System Settings → Sound → Input while speaking; if the meter does not move,
pick another input there. The last recording's audio is kept at `~/.v2t/run/last-recording.wav`
for `v2t transcribe`.

### Sources

- [Level measurement](https://github.com/lucharo/voice2text/blob/v0.9.1/v2t/app.py) — `audio_levels` and `level_warning` define `loud_frac`
  (100 ms frames above RMS 0.01, in runs of three or more, so a click does not count) and the 2%
  threshold; `_default_input_name` records the device.
- [History schema](https://github.com/lucharo/voice2text/blob/v0.9.1/v2t/config.py) — `HISTORY_COLUMNS` lists every column, including
  `device`, `rms`, `peak`, `zero_frac`, `loud_frac`, `level_warning` and `outcome`.
- [Guide, History](../docs/guide.md#history) — the same query and the warning's three surfaces.

_Created: 2026-09-11 · Verified: 2026-09-11 (a 62 s headset recording with `loud_frac` 0.0 and a
1.0 peak at 1.6 s; the built-in microphone read as `loud_frac` above 0.9 in tests)._

## How do I get the menu app onto a Mac that has no Apple signing identity, such as a managed work laptop?

**Short answer:** Install the prebuilt one. `brew trust --tap lucharo/voice2text && brew trust --cask lucharo/voice2text/voice2text`
(Homebrew 6 refuses to load a third-party tap it has not been told to trust), then `brew tap lucharo/voice2text https://github.com/lucharo/voice2text.git` and
`brew install --cask voice2text` put a `Voice2Text.app` signed with a Developer ID Application
certificate (team `7V3HZUL435`), notarised by Apple and stapled, into `/Applications`; Gatekeeper
accepts it with no certificate on the installing Mac. The engine is still `uv tool install
voice2text`: the shell carries no user paths and finds `~/.v2t` and that interpreter at launch,
and its menu says "v2t is not installed" with the command to run when it cannot. `v2t menubar
install` still compiles a local copy into `~/Applications` when a signing identity is available,
but refuses once the cask is installed, because two copies share one bundle ID and take each other's
permissions (see the next question). On a managed work Mac the notarised cask launches and
endpoint security (defendpointd) logs no rule match for it. If endpoint security refuses the
notarised app, the block is on the publisher team, which only the
device administrator can allow-list.

### Sources

- [Release script](../scripts/release-macos.sh) — `v2t menubar build` for the portable bundle,
  then notarise, staple, verify, upload to the GitHub Release and rewrite the cask.
- [Cask](../Casks/voice2text.rb) — served straight from the GitHub Release; the repository is
  public, so no token is involved.
- [Swift shell](../v2t/native/Voice2Text.swift) — the launch-time fallback to `~/.v2t` and the
  `uv tool` interpreter when nothing is baked into Info.plist.

_Verified: 2026-09-28 · Scope: v0.4.1. Allow-listing the team on a managed Mac is outside this
repository._

## Why does the menu app ask for Microphone or Accessibility again when I already granted it?

**Short answer:** Usually because a second copy of `Voice2Text.app` exists, most often an old
`v2t menubar install` build in `~/Applications` beside the cask in `/Applications`. Both carry the
bundle ID `com.lucharo.voice2text`, and macOS keeps one grant per ID pinned to one signature, so
whichever copy asks last takes the grant from the other, and Spotlight may open either. Since
v0.4.1 the menu names a second copy with a button that bins it (or hands over to `/Applications`),
and `v2t menubar install` refuses beside the cask. After removing the extra copy, one fresh grant
sticks; **Reset Permissions** in the menu clears a grant pinned to an older signature. A single
re-prompt right after `tccutil reset` or a first install is expected. Since v0.4.1 Start also waits
for the Accessibility switch instead of failing, so you no longer press Start twice.

### Sources

- [Swift shell](../v2t/native/Voice2Text.swift) — `otherCopy`, `resolveOtherCopy`,
  `resetPermissions` and the `awaiting-accessibility` phase.
- [Menu app install](https://github.com/lucharo/voice2text/blob/v0.9.1/v2t/menubar.py) — the refusal when the cask copy exists.
- The unified log shows the cause: `log show --predicate 'subsystem == "com.apple.TCC"'` prints
  `Failed to match existing code requirement` with each copy's `binary_path`.

_Verified: 2026-09-28 · Scope: v0.4.1. Diagnosed on the work Mac, where a 0.3.0 ad-hoc build in
`~/Applications` was taking the cask's grants._

## Where does the app icon come from?

**Short answer:** From the waveform logo in `assets/logo/` (the real waveform of the words "voice
to text", from #18). Since v0.4.1 `assets/logo/app-icon.sh` renders `logo.svg` onto the macOS icon
grid into `v2t/native/AppIcon.icns`, and the bundle build copies it into `Contents/Resources` with
`CFBundleIconFile`, so both the cask and `v2t menubar install` show it in Finder and the privacy
panes. The menu-bar glyph is a separate SF Symbol that changes with state.

### Sources

- [Logo README](../assets/logo/README.md) — how the logo and the icon are regenerated.
- [Menu app build](https://github.com/lucharo/voice2text/blob/v0.9.1/v2t/menubar.py) — where the icon enters the bundle.

_Verified: 2026-09-28 · Scope: v0.4.1._

## Can I redo a dictation?

**Short answer:** Yes. `~/.v2t/run/last-recording.wav` is kept after each dictation
(`behavior.keep_last_audio`, default `true`, owner-only and overwritten each time), and `v2t
transcribe ~/.v2t/run/last-recording.wav` decodes it again. 0.5.15 removed only the second,
temporary WAV that handed short recordings to parakeet-mlx through ffmpeg.

### Sources

- [`keep_last_audio`](https://github.com/lucharo/voice2text/blob/v0.9.1/v2t/config.py) and the method that writes the file in [`v2t/app.py`](https://github.com/lucharo/voice2text/blob/v0.9.1/v2t/app.py).
- [Config reference](../docs/reference/config.md) and [CLI reference, transcribe](../docs/reference/cli.md#transcribe).
- [PR #51](https://github.com/lucharo/voice2text/pull/51) (96547fd): `_transcribe_whole` calls
  `stt.decode` on the array for Parakeet.

_Created: 2026-10-19 · Verified: 2026-10-19 · Scope: v0.5.15._

## Can v2t transcribe faster on a Mac?

**Short answer:** 0.5.15 decodes short dictations from the recorded array and loads Parakeet in
8-bit except `self_attn`. On 450 clips (M4 Pro, 2026-10-14, arms interleaved per clip):

| Arm | Weights in memory | WER ls-clean / ls-other / fleurs-es | Wait p50 |
|---|--:|---|--:|
| WAV round trip, bf16 (0.5.14) | 1254 MB | 2.00 / 4.21 / 5.40% | 0.166 s |
| Direct decode, bf16 | 1254 MB | 1.94 / 4.21 / 5.42% | 0.121 s |
| Direct, 8-bit except `self_attn` (0.5.15) | 867 MB | 2.03 / 4.28 / 5.40% | 0.095 s |
| Direct, 4-bit, all Linear | 479 MB | 2.29 / 4.74 / 5.67% | 0.091 s |

A rerun at 15:45 with the GPU idle (load 21 to 29 from Defender and Zscaler) gave 0.195 s for the
0.5.14 WAV path, 0.120 s direct bf16 and 0.087 s for 0.5.15. The two direct arms matched the first
run; the WAV path, which is CPU work, slowed with load. Quantising `self_attn` breaks streaming:
`transcribe_stream` rebuilds attention as an unquantised module and the quantised `scales` and
`biases` raise `Received 10 parameters not in model`. 8-bit changed the text on 45 of 450 clips.
Long dictations in 30 s pieces stay at 2.3% (`ls-long`, 2.28%).

### Sources

- [PR #51](https://github.com/lucharo/voice2text/pull/51), merged as 96547fd; its agent notes hold
  the table and the rerun.
- [`CHANGELOG.md`](../CHANGELOG.md), 0.5.15.
- `PARAKEET_BITS` and `_quantized()` in [`v2t/backends.py`](https://github.com/lucharo/voice2text/blob/v0.9.1/v2t/backends.py).

_Created: 2026-10-19 · Verified: 2026-10-19 · Scope: v0.5.15._

## Does v2t use the Neural Engine?

**Superseded (noted 2026-12-23):** Parakeet v3 on Core ML is now the default; see `docs/public/engines.md`. The entry below is October's record.

**Short answer:** Opt-in from 0.5.16 (`backend = "parakeet-coreml"`, #56), with no MLX; the
default stays MLX (#59 proposes switching). Before #56: MLX uses only the GPU and CPU; the Neural Engine needs Core
ML and a converted model (FluidInference's Parakeet v3 Core ML files, used by FluidAudio). All
figures are on the M4 Pro, 450 short clips:

| Date | Run | Wait p50 | WER ls-clean / ls-other / fleurs-es | WER > 15 s |
|---|---|--:|---|--:|
| 2026-10-14 | FluidAudio int8-v2 on the ANE (Swift), loaded Mac (load 33 to 39) | 0.056 s (MLX 8-bit 0.087 s) | 2.29 / 4.51 / 6.40% | 6.49% |
| 2026-10-15 | Same, 3 rotated rounds, load 16 to 60 | 0.114 s (MLX 8-bit 0.172 s); ratio 0.71 per clip, quicker on 90% | 2.29 / 4.51 / 6.40% | 6.49% (MLX 4.94%) |
| 2026-10-15 | Core ML on the GPU, int8-v2 | 0.597 s | 2.29 / 4.55 / 6.05% | 5.83% |
| 2026-10-15 | Python prototype `ct_parakeet.py` through coremltools, interleaved, load 16 to 36 | 0.062 s (MLX 8-bit 0.101 s); quicker on 96% | 2.00 / 4.66 / 5.67% | 5.25% |
| 2026-10-15 | Draft #56 `ParakeetCoreMLSTT` against v0.5.15, 3 rounds, load 18.9 to 24.5 | 0.054 s (MLX 8-bit 0.091 s); ratio 0.64, quicker on 450 of 450 | as the prototype | – |

- **Why the errors rise over 15 s:** FluidInference converted the encoder with a fixed 15 s input
  (FluidAudio uses overlapping 15 s windows). That window is a conversion choice, not a Core ML
  limit: Core ML also takes enumerated shapes (for example 2, 5, 15 and 30 s), which usually stay
  on the ANE, and the conversion code is public in FluidInference's `mobius` repo. No upstream
  issue has been filed. The prototype and #56 cut audio at the quietest 0.1 s near every 12 s
  mark (`PieceDecoder`'s rule), which is why they score 5.25% rather than 6.49%.
- **Python is enough:** from coremltools the encoder takes 29 ms per 15 s window on the ANE and a
  decoder step 0.2 to 0.3 ms, close to Swift; the prototype's text matched FluidAudio's word for
  word on a smoke test that included a 3.5-minute recording.
- **Memory (#56, `phys_footprint`, two runs per arm):** MLX 8-bit peaks at 2650 / 2685 MB, Core ML
  alone at 341 / 336 MB, and `parakeet-coreml` at 2630 / 2073 MB, because it keeps MLX loaded for
  the live text. It is not a memory saving until the live text moves to Core ML, which is why
  Luis kept #56 a draft on 2026-10-16. Between dictations it sits 0.2 to 0.8 GB above MLX alone.
  Round 2 of #56 (2026-10-19) moved the live text to Core ML pieces and dropped MLX: 299 to 300 MB
  after load and 336 to 337 MB at peak, and 360 MB at peak over a 40-dictation live replay, against
  4149 MB for v0.5.15's live path. The same replay: release wait 0.058 s against 0.294 s, preview
  words kept in the final text 97.2% against 94.9%. Whole transcription of ls-long, interleaved:
  0.88 s against 1.36 s per recording, 2.45% against 2.28% WER.
- **Start-up:** see the startup entry above (Core ML 3.3 to 4.9 s against MLX 1.4 to 2.7 s on
  2026-10-19; the 0.4 s figure is wrong).
- **Size of the gain:** FluidAudio quotes about 150 times real time against v2t's 77 times (108 times
  with #51), which read as "twice as fast"; per clip the measured saving is tens of milliseconds.
  The larger gains are power, fans and a free GPU.

### Sources

- [Issue #52](https://github.com/lucharo/voice2text/issues/52), comments of 2026-10-14 and
  2026-10-15 (the three ANE runs and the prototype).
- [Issue #55](https://github.com/lucharo/voice2text/issues/55) (the opt-in backend proposal).
- [Draft PR #56](https://github.com/lucharo/voice2text/pull/56), agent notes (grid row, interleaved
  timing, peak memory, load). Not merged; revalidate this entry when it lands.

_Created: 2026-10-19 · Verified: 2026-10-19 against #52, #55 and #56 · Scope: v0.5.15, #56 draft._

## Why does v2t use Parakeet v3 and not Cohere, Qwen3-ASR, Whisper or Voxtral?

**Short answer:** In the grid report of 2026-10-15 (`~/.v2t/eval/grid/2026-10-15-report.md`,
private; the systems were added in #54), WER on ls-clean / ls-other / fleurs-es and p50 offline
wait:

| System | WER | Wait p50 (ls-clean) | ls-long | Notes |
|---|---|--:|--:|---|
| parakeet-v3 (bf16 reference) | 1.9 / 4.2 / 5.4% | 0.14 s | 2.3% (30 s pieces) | Ships; 0.5.15's 8-bit is quicker |
| cohere-transcribe | 1.4 / 2.7 / 4.9% | 0.18 s | 1.5% | Peak about 4.8 GB; 29% `wispr` disagreement |
| qwen3-asr-1.7b-8bit | 1.6 / 4.2 / 5.0% | 0.35 s | 2.1% whole, 2.2% chunked | `wispr` p50 1.65 s whole |
| whisper-turbo | 1.8 / 4.5 / 5.0% | 1.48 s | 5.0% whole, 2.7% chunked | |
| voxtral-rt-4bit | 2.5 / 6.4 / 5.4% | 0.70 s | 2.2% | 17.1% `wispr` disagreement |
| nemotron-3.5-stream | 3.1 / 8.3 / 8.8% | 0.07 s | 4.2% | |
| parakeet-redux | 2.5 / 5.5 / 5.7% | 0.10 s | 3.0% chunked | 178 MB download |
| phonon-2 | 2.3 / 5.0 / – | 0.05 s | 4.3% whole | 164 MB, English only |

Cohere Transcribe has no language detection and transcribes silence, as its model card warns. On 5
`wispr` dictations (17 to 803 s) where every other system and Wispr's own ASR heard almost nothing,
it invented about 7,000 words of repeated text, which is its whole 29%. It would need voice
detection in front of it. `wispr` has no ground truth: its percentages are disagreement with the
other systems' consensus, not errors. The ls-long and `wispr` waits come from the loaded 2026-10-14 run and
read 15 to 30% high; the short-set waits were rerun on a quieter Mac on 2026-10-15.

### Sources

- [PR #54](https://github.com/lucharo/voice2text/pull/54), merged as 2affc82, and
  [`utils/asr_grid/README.md`](../utils/asr_grid/README.md).
- The report and `2026-10-15-pareto.png` stay under `~/.v2t/eval/grid/`; cite #54, not the files.

_Created: 2026-10-19 · Verified: 2026-10-19 against the 2026-10-15 report._

## Why do v2t's error rates differ from model cards and the Open ASR Leaderboard?

**Since 2026-10-27 the grid follows the leaderboard.** `utils/asr_grid/oasr` holds its scorer
(commit 2aaa07a), FLEURS references lose their parentheses (#76), and two sets were added:
`ami-ihm` (150 clips of the leaderboard's AMI-Cleaned, all 16 test meetings) and `earnings22-aa`
(its 6 cleaned calls, scored per call). Every grid system that was still in the model cache ran
on both (24 cells, 2026-10-27, `~/.v2t/eval/grid/run-leaderboard-sets.log`); Qwen3-ASR bf16,
Nemotron 3.5 and Voxtral, whose weights had been deleted, were downloaded again and run on
2026-10-28 once the disk had room (`run-missing-three.log`, `finish-voxtral.log`), then deleted.
Leaderboard scorer, 95% interval from resampling clips (calls for Earnings22):

| System | ami-ihm | earnings22-aa | published (AMI-Cleaned / Earnings22-AA) |
|---|--:|--:|--:|
| parakeet-v3 (MLX bf16) | 8.92 (6.6–11.5) | 6.07 (4.0–8.1) | 9.42 / 5.85 |
| parakeet-v3-coreml | 8.72 (6.5–11.1) | 7.15 (4.3–9.7) | 9.42 / 5.85 |
| qwen3-asr-1.7b-8bit | 7.67 (5.8–9.8) | 5.90 (3.6–7.8) | 8.31 / 5.84 (bf16) |
| qwen3-asr-1.7b (bf16) | 7.60 (5.8–9.6) | 5.77 (3.6–7.6) | 8.31 / 5.84 |
| voxtral-rt-4bit | 11.63 (9.3–14.2) | 10.19 (5.3–15.4) | 13.34 / 9.31 (full precision) |
| nemotron-3.5-stream | 13.75 (10.5–18.0) | 13.63 (8.9–17.1) | 13.43 / 15.30 |
| parakeet-unified-en | 7.80 (5.7–10.3) | 6.66 (4.1–8.8) | – |
| parakeet-ultra | 7.53 (5.9–9.5) | 5.97 (3.7–8.0) | – |
| parakeet-redux | 8.53 (6.7–10.5) | 7.84 (5.0–10.2) | – |
| phonon-2 | 9.78 (7.6–12.3) | 6.98 (4.3–9.4) | 9.32 / 6.96 |
| cohere-transcribe | 6.68 (4.8–8.9) | 6.82 (4.0–9.1) | 7.02 / 7.88 |
| whisper-turbo | 13.09 (10.4–16.2) | 9.87 (5.8–13.6) | 13.88 / 8.09 |
| bark-3.0 (other session's cell) | 7.34 | – | 7.82 / 7.05 (card) |

The analysis below is the one that led there, on the grid as it was before.

**Short answer (before the change):** Scoring and set preparation explain nearly every gap. Parakeet v3 (parakeet-mlx,
bf16) over the *full* test sets on the M4 Pro, scored with the leaderboard's own normaliser and
alignment: LibriSpeech clean 1.48% (2,620 utterances), other 3.14% (2,939), FLEURS es_419 3.31%
(908, parentheses taken out of the references as in the leaderboard's copy). Leaderboard: 1.52 /
3.13 / 3.25%. The same run in 8-bit (v2t's `_quantized`): FLEURS 3.27%.

Per model, three numbers per set: published | grid scorer (`grid.normalise` + rapidfuzz, as in the
reports) | leaderboard scorer on the same 150 clips, with the 95% interval from 4,000 bootstrap
resamples of clips.

| System | LS clean | LS other | FLEURS es |
|---|---|---|---|
| parakeet-v3 (MLX bf16) | 1.52 \| 1.94 \| 1.74 (1.0–2.6) | 3.13 \| 4.21 \| 3.69 (2.8–4.6) | 3.25 \| 5.42 \| 3.24 (2.5–4.1) |
| parakeet-v3-coreml (Mac ANE) | 1.52 \| 2.00 \| 1.68 (1.0–2.5) | 3.13 \| 4.66 \| 4.06 (3.3–5.0) | 3.25 \| 5.67 \| 3.40 (2.6–4.3) |
| Parakeet v3 Core ML, iPhone 16 Pro (`phone-r1`) | 1.52 \| 2.29 \| 1.90 (1.1–2.8) | 3.13 \| 4.51 \| 3.91 (3.1–4.8) | 3.25 \| 6.42 \| 4.13 (3.0–5.5) |
| parakeet-ultra (selcukkubur MLX) | 1.41 \| 1.77 \| 1.52 (0.8–2.4) | 2.98 \| 4.66 \| 4.14 (3.2–5.2) | 2.72 \| 4.72 \| 2.75 (2.1–3.5) |
| parakeet-redux | 1.96 \| 2.55 \| 2.23 (1.4–3.2) | 4.34 \| 5.52 \| 5.01 (3.8–6.2) | 3.71 \| 5.72 \| 3.74 (3.0–4.5) |
| parakeet-unified-en | 1.63 \| 1.58 \| 1.45 (0.8–2.3) | 3.11 \| 3.57 \| 2.90 (2.1–3.7) | – |
| phonon-2 | 1.73 \| 2.26 \| 1.94 (1.2–2.8) | 3.92 \| 5.04 \| 4.44 (3.5–5.5) | – |
| Bark 3.0, Core ML ANE (`bark-mac.jsonl`) | 1.89 \| 2.55 \| 2.10 (1.2–3.1) | 4.08 \| 5.82 \| 5.31 (4.1–6.6) | English only \| 15.74 \| 12.14 |
| qwen3-asr-1.7b | 1.26 \| 1.65 \| 1.26 (0.6–2.1) | 2.94 \| 4.36 \| 3.76 (2.8–4.8) | 2.92 \| 4.85 \| 3.36 (2.6–4.2) |
| qwen3-asr-1.7b-8bit | 1.26 \| 1.65 \| 1.26 (0.6–2.1) | 2.94 \| 4.25 \| 3.65 (2.7–4.7) | 2.92 \| 4.97 \| 3.02 (2.3–3.7) |
| whisper-turbo | 2.13 \| 1.81 \| 1.68 (0.9–2.6) | 3.71 \| 4.55 \| 3.65 (2.7–4.7) | 2.73 \| 5.02 \| 2.92 (2.2–3.7) |
| cohere-transcribe | 0.97 \| 1.42 \| 1.29 (0.6–2.2) | 2.05 \| 2.71 \| 2.33 (1.6–3.1) | 3.26 \| 4.92 \| 3.48 (2.6–4.4) |
| voxtral-rt-4bit | 1.62 \| 2.48 \| 2.00 (1.2–3.0) | 4.94 \| 6.39 \| 5.68 (4.3–7.3) | 2.80 \| 5.45 \| 3.31 (2.5–4.2) |
| nemotron-3.5-stream | 2.83 \| 3.06 \| 2.68 (1.8–3.7) | 6.79 \| 8.31 \| 7.60 (5.8–9.8) | 4.23 \| 8.82 \| 4.35 (3.5–5.2) |

What each gap comes from:

- **Compound merging** (English). The leaderboard aligns with kaldialign `merge_compounds=True`
  and normalises compounds; LibriSpeech's references split many (`to night`, `any one`,
  `neo platonists`). Full test-clean, Parakeet v3: 1,008 errors with the grid scorer, 785 with the
  leaderboard's. On the full sets the grid scorer reads 1.90 / 3.64% against 1.48 / 3.14%.
- **FLEURS parentheses** (Spanish). The grid scores the raw transcription; 94 of the 908
  references contain parentheses, and Whisper's basic normaliser (the grid's and the
  leaderboard's) deletes `(...)` with its words, so the speaker's words become insertions. The
  leaderboard's `hf-audio/open-asr-leaderboard-multilingual-datasets` `fleurs_es` text has no
  parentheses (0 of 908; otherwise the same text up to quote marks). Those 94 clips hold 511 of
  Parakeet v3's 1,196 full-set errors. Stripping the parenthesis characters from the reference
  brings the full set from 4.98% to 3.31%. The leaderboard also turns digits into words
  (`num2words`) for Spanish; that moves little.
- **Sampling.** The full-set runs place our 150-clip samples within the range of random 150-clip
  draws (4,000 draws): LS clean 1.74% against 1.48% full (18% of draws as high), LS other 3.69%
  against 3.14% (11% as high), FLEURS 3.24% against 3.31%. Resampling LibriSpeech speakers (37 and
  33) instead of clips gives about the same intervals (Parakeet v3: 1.0–3.1 and 3.4–5.1 with the
  grid scorer, against 1.2–2.9 and 3.3–5.2). AMI and Earnings22 each come from 3
  recordings (one Parquet shard each: meetings EN2002a/b/c; three calls), so a cluster interval is
  meaningless there; read those sets as three recordings, not as the corpus.
- **Relative order.** Paired bootstrap of each model's difference from parakeet-v3 on the same
  clips: 25 of the 27 published differences between distinct models fall inside the interval
  (each source's own Parakeet v3 figure as its baseline: NVIDIA's card for Unified EN, Moondream's
  cards for Ultra and Redux). Outside: whisper-turbo on LS clean (ours −0.06, interval −0.41 to
  +0.27; leaderboard +0.61, unexplained) and parakeet-ultra on LS other (ours +0.45, −0.03 to
  +1.03; card −0.15; we run a third-party MLX conversion, not Moondream's runtime, an untested
  explanation).
- **AMI microphone.** The leaderboard's AMI is IHM (headset): its loader reads
  `speech-seq2seq/ami` `audio/ihm/`, and `AMI-Cleaned` also drops clips under 1 s. The grid's is
  SDM (room). 127 of the grid's 150 segments are in the IHM test shard 0 with identical text;
  leaderboard scorer, same segments:

  | System | Headset (IHM) | Room (SDM) | Leaderboard AMI-Cleaned | AMI original IHM |
  |---|--:|--:|--:|--:|
  | Parakeet v3, MLX bf16 | 12.06 | 34.94 | 9.42 | 10.86 (Moondream card), 11.31 (NVIDIA card) |
  | Qwen3-ASR 1.7B, 8-bit | 10.16 | 29.31 | 8.31 (bf16) | |
  | Whisper large-v3 turbo | 17.14 | 43.27 | 13.88 | |

- **Earnings22 references.** The leaderboard switched on 2026-08-21 to
  `Earnings22-Cleaned-AA-chunked`: corrected transcripts, chunks joined and scored per call
  (Parakeet v3 5.85%). The grid uses `distil-whisper/earnings22` chunked with the original
  transcripts, which carry `<unk>` and `<inaudible>` tags. Parakeet v3 on original references:
  10.75% (Moondream's card, leaderboard pipeline, Sept 2026), 11.42% (NVIDIA's card), 10.26% on
  the grid's 150 clips with the leaderboard scorer (10.78% grid scorer).
- **Quantisation and runtime.** Paired against parakeet-v3 (MLX bf16): Core ML on the Mac −0.06 /
  +0.38 / +0.17, iPhone +0.16 / +0.23 / +0.89 (interval +0.03 to +2.14). Qwen3-ASR 8-bit against
  bf16 and phonon-2 packed against default are within noise. Parakeet v3 8-bit on all of FLEURS:
  3.27% against 3.31% bf16.
- **Long audio.** Every clip in these sets is under 35 s, and the leaderboard's short-form track
  decodes whole clips too, so chunking plays no part here. Its long-form track (Earnings21,
  Earnings22, CORAAL) has no counterpart in the grid's `ls-long`.
- **Language coverage.** Bark 3.0's card says English only; 12.14% on FLEURS Spanish.
- **Averages.** Bark's 4.94% is a seven-set average (cleaned AMI, Earnings22, VoxPopuli). The
  leaderboard's default average now covers eleven sets including private ones (Parakeet v3 6.18%);
  `utils/model_intake/models.toml` holds the 2026-10-23 average (6.51%) and its results-dataset
  URLs now ask for a sign-in.

### Sources

- Open ASR Leaderboard Space (`hf-audio/open_asr_leaderboard`, last modified 2026-10-26), main and
  Spanish-zoom tables read 2026-10-27 through its Gradio config and API, version `26-10-2026`.
  Scorer: [`normalizer/`](https://github.com/huggingface/open_asr_leaderboard/tree/2aaa07a5ea7c5b18ea53c511426d2079b35d1200/normalizer)
  and [`nemo_asr/run_eval_ml.py`](https://github.com/huggingface/open_asr_leaderboard/blob/2aaa07a5ea7c5b18ea53c511426d2079b35d1200/nemo_asr/run_eval_ml.py)
  at commit 2aaa07a. AMI loader:
  [`open-asr-leaderboard/datasets-test-only`](https://huggingface.co/datasets/open-asr-leaderboard/datasets-test-only/blob/main/datasets-test-only.py)
  (`_AMI_AUDIO_ARCHIVE_URL`).
- Model cards, read 2026-10-27 (revision): `nvidia/parakeet-tdt-0.6b-v3` (541d1f9),
  `nvidia/parakeet-unified-en-0.6b` (fe53cd8), `moondream/parakeet-ultra` (73175eb),
  `moondream/parakeet-redux` (2bf1286), `FermionResearch/Phonon-2` (3e6ab3a),
  `ConwayResearch/Underdog-Bark-3.0` (85db2ad), `Qwen/Qwen3-ASR-1.7B` (7278e1e),
  `mistralai/Voxtral-Mini-4B-Realtime-2602` (2769294), `nvidia/nemotron-3.5-asr-streaming-0.6b`
  (ea30d66).
- Ours: the grid cells under `~/.v2t/eval/grid/results/`, the Core ML files of #52, and the
  scripts, full-set transcripts, AMI headset run and a snapshot of the leaderboard tables under
  `~/.v2t/eval/public-vs-ours/` (private).

_Created: 2026-10-27 · Updated: 2026-10-27 (grid follows the leaderboard) · Verified: 2026-10-27 · Leaderboard version 26-10-2026._

## Does denoising help speech recognition on the Tube or in a noisy street?

**Short answer:** No. On the DEMAND transit sets (#279, PR #289), putting DeepFilterNet 3 in
front of the model never helped any of the three on-device models. Down to 5 dB it stays within
0.6 points. It costs 1.3 to 2.2 points at 0 dB and 8.6 to 10.6 points at −10 dB, and paired on the
same clips that cost is real at both levels. For example, Cohere Transcribe 2 Nano goes from 19.1%
to 27.7% at −10 dB. The models cope better with the noise than with the denoiser's artefacts.

### Sources

- [PR #289](https://github.com/lucharo/voice2text/pull/289), merged as 4740d43. See
  [`utils/asr_grid/README.md`](../utils/asr_grid/README.md), "Transit and street noise", and its
  `-dfn` rows.

_Created: 2026-12-10 · Verified: 2026-12-10 against the 150-clip transit sets on Max._

## Can the speech model itself favour the words in my dictionary?

**Short answer:** Yes, on the Mac with Parakeet v3 on Core ML (`transcription.favour_dictionary`, on by default since 23 Dec 2026). On
91 of the maintainer's dictations with 326 terms loaded, terms right in the pasted text rose from 75.6% to 88.4% (65
to 76 of 86 uses; 12.8 points, 95% interval 5.7 to 25.5, resampling dictations; 9 dictations gained, none lost). That
is after his dictionary replacements, which already fix some misses; the speech model alone went from 57.0% to 74.4%.
On 450 public clips where nobody says the terms, word error rate did not move (1.71, 4.10 and 3.43% on LibriSpeech
clean, other and FLEURS Spanish) and one clip changed ("mal" became "Marx"). Decoding makes 5% more model calls, 81 ms
a clip against 79 ms.

The joint model returns its 64 likeliest tokens at each step, and in a stricter check, word by word in place, 34 of 36
misses could be spelled entirely from them. v2t looks for the cheapest whole term from each step and writes it when it
gives up at most 4.5 logits in all. FluidAudio's own rule, 4.5 added to every token that continues a term, reached
67.4% with 50 terms (the speech model alone; v2t's rule also got 67.4% with those 50) but added 0.87, 1.58 and 0.68
points of errors on the three public sets, because it starts terms it cannot finish.

Qwen3-ASR given 50 terms as context reached 88.2% on another 62 dictations, where Parakeet got 64.0%, at a median wait
of 2.73 s against 0.42 s (#70), so the two studies compare only loosely.

**What it does not show.** The reference is Wispr Flow's text, not a hand-corrected transcript. The setting also wrote
13 terms where that text has none; read against the sentence, all but one looked right, but nobody listened. 4.5 was chosen on
these same dictations (it is also FluidAudio's default). Chosen on a random half and scored on the other half instead,
over 1,000 splits, pasted terms came out 85.3 to 89.3% right, depending on whether the choice went by fewest errors,
most terms right or terms right less terms never said. Bark 3.0 Pro's joint
returns no candidates, so the setting does nothing there. The iPhone app does not have it: Nemotron's joint returns 64
candidates too, but FluidAudio's vocabulary bonus does not cover `UnifiedAsrManager`, the route the app uses, and
nothing was tried there.

### Sources

- [`v2t/term_bias.py`](https://github.com/lucharo/voice2text/blob/v0.9.1/v2t/term_bias.py) and `tdt_greedy` in [`v2t/coreml.py`](https://github.com/lucharo/voice2text/blob/v0.9.1/v2t/coreml.py), from
  [#399](https://github.com/lucharo/voice2text/pull/399).
- [`utils/asr_grid/dictionary_bias.py`](../utils/asr_grid/dictionary_bias.py) `probe` and `run`, on Max, 22 Dec 2026.
- FluidAudio [#1246](https://github.com/FluidInference/FluidAudio/pull/1246) and
  [#1257](https://github.com/FluidInference/FluidAudio/pull/1257).
- [#70](https://github.com/lucharo/voice2text/issues/70), Qwen3-ASR with dictionary context.

_Created: 2026-12-22 · Verified: 2026-12-22 on Max with the code of #399._

## Where is Cohere Transcribe 2 Nano on the Pareto, and can v2t use it?

**Short answer:** It is on the size frontier. Over LibriSpeech clean, LibriSpeech other and FLEURS
Spanish (150 clips each, run on Max), its mean error is 2.74% at 0.91 GB, against Parakeet v3 Core ML's
3.08% at 0.63 GB. Compared on the same clips, it makes 0.83 points fewer errors than Parakeet on LibriSpeech other (95%
interval 0.04 to 1.62) and ties it on the other two sets and overall (0.27 fewer, −0.12 to 0.65).
It is about twice as slow: a median
wait of 0.29 s against 0.15 s, through transformers on the Mac's GPU. In real Tube noise it is the best
on-device model (34.7% against Parakeet's 43.6% at −10 dB) and ties Wispr Flow's cloud.

v2t can't ship it through transformers, but FluidInference's Core ML port runs it through
FluidAudio's `CoherePipeline` (`.transcribe2Nano`), the runtime the iPhone app already uses, and keeps
its accuracy (#302). With the INT8 encoder on the Neural Engine (0.53 GB on disk) it scores 1.45 / 3.27 /
3.62% against transformers' 1.42 / 3.27 / 3.52%, and stays within 0.32 points of transformers on all 20
transit and Tube sets. Its median wait is 0.25 to 0.29 s on English clips (0.43 s on FLEURS), about
twice Parakeet v3 Core ML's, and flat with clip length because its encoder always runs a 35 s window.
mlx-audio 0.6 is not measured.

On an iPhone 16 Pro (`jobs/cohere-nano.json`, the same 450 clips, ABBA blocks of 50 beside Parakeet v3
int8) the Core ML port keeps the Mac's accuracy: 1.45 / 3.35 / 3.60% (mean 2.80%), against Parakeet's
1.90 / 3.91 / 4.03% (mean 3.28%). Its median decode is 0.27 s against Parakeet's 0.10 s (95th
percentile 0.51 s against 0.25 s), so on the phone it is about 2.6 times slower. The first load took
20 s against 16 s, and reloads under a second. The app's footprint peaked at 0.73 GB with Nano and
0.71 GB with Parakeet. The phone ran hot: iOS reported its thermal state as serious for 82% of Nano's
clips and 89% of Parakeet's, so these are hot-phone times for both.

A newer decoder (v5, int8 where v4 was fp16, in FluidAudio 0.18.8) decodes in 0.69 times the time on the Mac for the same words, and
takes the download from 0.53 to 0.45 GB. It is not timed on a phone. The encoder still runs on the Neural Engine, which
is where it belongs: its [model card](https://huggingface.co/FluidInference/cohere-transcribe-2.0-nano-coreml) gives 41 ms
there and 141 ms on the GPU of an M5 Pro.

It is the iPhone app's default on devices that can run Apple Intelligence, in verbatim mode; Nemotron stays a choice in
**Settings › Advanced › Speech model**, and people already on it keep it.
The app fetches 454 MB, only the files it loads: FluidAudio's own list adds 55 MB of word timings. With several
languages ticked, Nano finds the one spoken.

### Sources

- [PR #301](https://github.com/lucharo/voice2text/pull/301), merged as f097c18.
- [PR #289](https://github.com/lucharo/voice2text/pull/289), the transit and Tube results.
- [PR #302](https://github.com/lucharo/voice2text/pull/302), the Core ML port.
- [#275](https://github.com/lucharo/voice2text/issues/275).

_Created: 2026-12-10 · Verified: 2026-12-11 against `~/.v2t/eval/grid/nano-pareto-scores.json` on Max
and `~/.v2t/eval/phone-jobs/cohere-nano/` on the M1; the newer decoder 2026-12-23 on Max._

## Which speech model makes the fewest mistakes on the maintainer's own dictations?

**Short answer:** Qwen3-ASR 1.7B, with 2.5% of words wrong against 5.2% for Parakeet v3, the Mac default, but its wait is about
four times as long. In the pieces the iPhone app decodes, Cohere Transcribe 2 Nano makes 1.00 point fewer errors
than Nemotron, the iPhone's model (95% interval 0.38 to 1.55).

90 dictations, 86.5 minutes, 10,720 words, run on Max on 2026-12-22 and scored against the text Wispr Flow stored for
each, after the maintainer's dictionary replacements. Changes are paired with the first model named, in points, with
a 95% interval over dictations. The wait is the median over the 73 dictations of at most 90 s (median 25 s), all timed within
15 minutes while Max was busy with other work, so only the ratios between models mean anything.

| Whole dictation | Words wrong | Against Parakeet v3 Core ML | Wait |
|---|--:|--:|--:|
| Qwen3-ASR 1.7B, 8-bit | 2.51% | −2.69 (−3.24 to −2.20) | 1.34 s |
| Cohere Transcribe 2 | 3.56% | −1.63 (−1.96 to −1.33) | 1.32 s |
| Cohere Transcribe 2 Nano, transformers | 3.68% | −1.51 (−1.80 to −1.19) | 0.65 s |
| Bark 3.0 Pro | 4.24% | −0.95 (−1.36 to −0.56) | 0.30 s |
| Cohere Transcribe 2 Nano, Core ML | 4.95% | −0.24 (−1.06 to +0.77) | 0.65 s |
| Parakeet v3 Core ML (Mac default) | 5.20% | – | 0.32 s |
| Nemotron Unified INT8 | 5.25% | +0.06 (−0.46 to +0.50) | 0.39 s |
| Cohere Transcribe 2 Nano, Core ML, clean mode | 5.67% | +0.48 (−0.41 to +1.47) | not timed with the others |
| Whisper turbo | 21.01% | +15.81 (+8.82 to +25.10) | 1.18 s |

| In the iPhone app's pieces (466, at most 14.9 s) | Words wrong | Against Nemotron |
|---|--:|--:|
| Cohere Transcribe 2 Nano, Core ML | 3.95% | −1.00 (−1.55 to −0.38), 43 dictations better, 18 worse |
| Cohere Transcribe 2 Nano, Core ML, clean mode | 4.36% | −0.59 (−1.17 to +0.09), 38 better, 25 worse |
| Nemotron Unified INT8 (iPhone's model) | 4.94% | – |
| Parakeet v3 Core ML | 5.19% | +0.24 (−0.25 to +0.80), 24 better, 35 worse |

The iPhone app moved to FluidAudio 0.18.8 on 2026-12-23, with a newer Nano decoder (v5, INT8). The same 466 pieces with it:

| With FluidAudio 0.18.8 | Words wrong | Against Nemotron, also on 0.18.8 | Against its own row above |
|---|--:|--:|--:|
| Nano, finding the language itself (as in the app) | 3.90% | −0.95 (−1.43 to −0.44), 41 better, 18 worse | −0.05 (−0.15 to +0.03) |
| Nano, told English | 3.96% | −0.90 (−1.38 to −0.37), 42 better, 19 worse | +0.01 (−0.08 to +0.09) |
| Nemotron Unified INT8 | 4.85% | – | −0.09 (−0.41 to +0.23) |

- Wispr Flow is itself a speech model. Where it misheard, a model that heard right is counted wrong, so the order and
  the gaps count, not the levels.
- Whisper turbo gets more than 30% of the words wrong on 13 of the 90. On the worst of them it writes about twice as
  many words as were said.
- Nano's Core ML port does better in pieces than whole: decoded whole, it gets 32% and 25% of the words wrong on two dictations.
- The pieces ran on a Mac's Neural Engine, not on a phone, and were cut by the app's own rule (`own_voice.py pieces`).
- The dictionary's words come up only 85 times, too few to separate most models.

### Sources

- `own_voice.py score` and `score --pieces` ([`utils/asr_grid/README.md`](../utils/asr_grid/README.md)), [PR #402](https://github.com/lucharo/voice2text/pull/402).
- The recordings, texts and per-dictation results stay under `~/.v2t/eval` on the maintainer's Macs.

_Created: 2026-12-22 · Verified: 2026-12-23 against `~/.v2t/eval/grid/results/own-voice` and `own-voice-pieces` (with its `fluidaudio-0.18.8` folder) on Max._

## Can a speech model use a dictionary and clean up as it transcribes?

**Short answer:** Cohere Transcribe 2 and Nano can drop fillers and repetitions in the same pass,
but neither accepts a dictionary or a free-text prompt. Word hints favour a spelling that fits the
sound. They do not instruct a model to rewrite a sentence. A text input alone does not prove that
an ASR model follows editing instructions, either.

### Is clean mode particular to Cohere? How does it work?

No. The difference is **where the choice enters**. An encoder turns the recording into a sequence
of sound features. A decoder uses those features to decide what text to write.

- **Choose a mode before the first word.** Cohere Transcribe 2 and Nano use a FastConformer
  encoder and a Transformer decoder. The [full](https://huggingface.co/CohereLabs/cohere-transcribe-2.0/blob/main/chat_template.jinja)
  and [Nano](https://huggingface.co/CohereLabs/cohere-transcribe-2.0-nano/blob/main/chat_template.jinja)
  templates put `<|clean|>` or `<|verbatim|>` in the decoder's starting sequence. Same weights,
  different next-word predictions. The decoder can skip a hesitation without ever writing it.
- **Change the recogniser's weights.** Parakeet v3's transducer predicts both a piece of text and
  how far to advance through the audio. Its relatives can learn to skip false starts too.
  [Psy2's loader](https://huggingface.co/qvac/TranscribePsy2-0.6B/blob/262713ce81f8284619a16847a53c98554b07ee4c/transcribepsy2.py#L46-L68)
  folds small learned changes into the encoder and prediction layers. [Ribbon](https://huggingface.co/OpenWhispr/ribbon-1)
  also ships a version with those changes already applied. Neither needs a second text editor.
- **Supply context.** [Qwen3-ASR](https://huggingface.co/Qwen/Qwen3-ASR-1.7B/blob/main/config.json)
  pairs an audio encoder with a Qwen language model. The reference code accepts text alongside
  audio. That differs from **phrase hints** and from a clean switch. [TinyASR's English/Spanish pack](https://huggingface.co/TelegramMessenger/TinyASR/blob/main/checkpoints/float32/en-es-it-pt/config.json)
  uses a Zipformer and a transducer. Its optional second look uses more audio context, not a text editor.
- **Edit a completed draft.** When enabled, [v2t's default Mac cleanup](https://huggingface.co/lucharo/v2t-cleanup-0.8B-4bit)
  reads text, not audio. It is a Qwen3.5 model fine-tuned for dictation, not Qwen3-ASR.
  Keeping the draft lets the app compare what the editor changed. With only clean output,
  a dropped word is harder to spot. Removing a stutter and preserving an emphatic repetition
  are distinct tests.

| Model | Input beyond audio | Built-in cleanup | What v2t uses |
|---|---|---|---|
| [Telegram TinyASR](https://github.com/dkaraush/tinyasr/blob/c2e03f26442ab2e4b9e14c3919a85eede2f86d84/src/context.rs) | One language; its decoder can extract and favour phrases from text | Punctuation, not a clean mode | Not in the app |
| [Parakeet v3](https://huggingface.co/nvidia/parakeet-tdt-0.6b-v3) | Audio only; a decoder can favour words | No | [Mac decoder](../engine/Sources/V2TMac/Parakeet.swift) favours dictionary terms by default; [iPhone](../ios/Packages/V2TSpeech/Sources/V2TSpeech/ParakeetBackend.swift) passes audio |
| [Bark 3.0 Pro](../engine/Sources/V2TMac/Parakeet.swift) | Audio only in this port | No; Bark Clean is a different model | Mac receives only the winning token, not alternatives to favour |
| [Nemotron Unified](../ios/Packages/V2TSpeech/Sources/V2TSpeech/NemotronBackend.swift) | Language in this port | No clean switch here | iPhone sets the language |
| [Cohere Nano](https://huggingface.co/CohereLabs/cohere-transcribe-2.0-nano) | Language and transcript mode only | Yes | [Mac](../engine/Sources/V2TMac/CohereNano.swift) and [iPhone](../ios/Packages/V2TSpeech/Sources/V2TSpeech/CohereNanoBackend.swift) use verbatim |
| [TranscribePsy2](https://huggingface.co/qvac/TranscribePsy2-0.6B) | Audio in the tested port | Optional NeMo adapter | Not in the app; the [Core ML export](https://huggingface.co/Landgrafchik/transcribepsy2-0.6b-coreml) omits the adapter |
| [Ribbon 1](https://huggingface.co/OpenWhispr/ribbon-1) | Audio in the tested port | Separate clean weights | Not in the app; the grid loads one version at a time |
| [Qwen3-ASR 1.7B](https://github.com/QwenLM/Qwen3-ASR/blob/7c6daf77a2421100f5fb066495372c00129d39ff/qwen_asr/inference/qwen3_asr.py#L448-L461) | Free text in the reference implementation's system message | No dedicated clean switch; the editing prompt tested below increased word edits | [Mac MLX](../engine/mlx/Sources/V2TMLXSpeech/QwenSpeech.swift) passes audio only |
| [Cohere Transcribe 2](https://huggingface.co/CohereLabs/cohere-transcribe-2.0) | Language and transcript mode only | Yes | Not in the app; the [Core ML benchmark](../utils/asr_grid/fa_helper/Sources/main.swift) can select either mode |

Dictionary replacements in [the Mac transcriber](../engine/Sources/V2TCommands/Transcriber.swift)
are a separate text step. The [Voice Arena comparison below](#how-does-cohere-transcribe-2-nano-do-on-voice-arenas-dictation-edits-and-which-dictation-setup-scores-best)
used the earlier Qwen3.5 0.8B cleanup model, not the [current fine-tune](../docs/public/reference/config.md#cleanup-models).

### Did phrase hints or editing instructions help?

**TinyASR's hints helped spelling. Qwen3-ASR's editing instructions did not help this time.**
On two synthetic voices reading 12 invented names, TinyASR got 16 of 24 spellings right with the
correct title and 6 with no title. The wrong title also gave 6, with no wrong title inserted.
On 151 public Voice Arena clips, Qwen3-ASR needed 406 word edits with instructions and 391 without.

Full Cohere 2 clean matched 51 intended texts, Nano clean 47 and Parakeet with the fine-tuned
editor 43. The paired intervals for both clean modes against the editor include zero. These are
exact matches after word normalisation, not a judge's opinion of what can be sent unchanged.
See the [paired comparisons and prompt](../utils/asr_grid/README.md#public-comparison-2-january-2027)
and [public counts](../docs/public/assets/speech-accuracy-2027-01.json).

_Created: 2026-12-31 · Updated: 2027-01-02 · Verified: 2027-01-02 against the linked sources and public comparison._

## How does Cohere Transcribe 2 Nano do on Voice Arena's dictation edits, and which dictation setup scores best?

**Short answer:** On Voice Arena's 151 public Dictation Bench clips, judged by their AMEND judge
(Claude Opus 5.5), Cohere Transcribe 2 Nano's raw transcripts need no edit 53.0% of the time
(45.0 to 60.9) with 1.36% of characters edited, against Parakeet v3 Core ML's 45.7% and 1.86%:
7.3 points more drafts with no edit, paired over the same clips (+2.0 to +12.6). Its clean mode
changes only 14 drafts and reaches 54.3%; with v2t's casual cleanup on Qwen3.5 0.8B it reaches
55.0% verbatim and 55.6% in clean mode. The best setup measured is Cohere Transcribe 2 (2B) in
clean mode, 64.9% alone (0.60 s, 4.29 GB) and 64.9% with the cleanup, which only lowers its edit
rate (1.01% to 0.92%). Its clean mode adds 4.0 points over verbatim (+1.3 to +7.3). The 0.8B
cleanup adds 0.0 to 2.0 points to each speech model, every interval crossing zero, so on these
clips the speech model matters more than the cleanup.

| Setup | ZER (95% CI) | AMEND | Wait, median | Weights |
|---|--:|--:|--:|--:|
| Cohere Transcribe 2, clean mode (+ 0.8B cleanup) | 64.9% (57.0 to 72.2) | 1.01% (0.92%) | 0.60 s (0.74 s) | 4.29 GB (4.92 GB) |
| Cohere Transcribe 2 (+ 0.8B cleanup) | 60.9% (62.3%) | 1.22% (1.08%) | 0.60 s (0.73 s) | 4.29 GB (4.92 GB) |
| Cohere Transcribe 2 Nano, clean mode (+ 0.8B cleanup) | 54.3% (55.6%) | 1.20% (1.11%) | 0.31 s (0.43 s) | 0.91 GB (1.54 GB) |
| Cohere Transcribe 2 Nano (+ 0.8B cleanup) | 53.0% (55.0%) | 1.36% (1.25%) | 0.30 s (0.43 s) | 0.91 GB (1.54 GB) |
| Parakeet v3 Core ML, v2t's default (+ 0.8B cleanup) | 45.7% (47.7%) | 1.86% (1.61%) | 0.15 s (0.27 s) | 0.63 GB (1.26 GB) |

Against the 22 dictation apps Voice Arena publishes on 150 of the same clips (read 17 Dec 2026), the
best setup here sits below 17 of them on drafts needing no edit: Superwhisper leads at 90.0%, Wispr
Flow has 87.3%, ChatGPT Dictation 65.3% and Apple Dictation 35.3%. 21 of the 22 are above v2t's
default. Their no-edit share is a 3-of-5 judges' vote and ours is one judge's, so compare AMEND, which
has the same judge: 10 of the 22 are below our best 0.92% (Wispr Flow 0.23%).

Waits are medians on Max (M1 Max, 64 GB) through the grid, so Nano's runs through transformers;
its Core ML port waits about the same (see the Nano Pareto entry above). Every interval is wide
at 151 clips: neighbouring rows overlap. The full table, figure and method are in
[`utils/asr_grid/README.md`](../utils/asr_grid/README.md), "Dictation leaderboard".

### Sources

- `utils/asr_grid/leaderboard.py board` over `~/.v2t/eval/voicearena/scored-asr-*+casual@0.8b.csv`
  on the M1 (the drafts were made on Max, `~/.v2t/eval/grid/results/voicearena/`).
- `utils/asr_grid/voicearena_apps.csv`, from https://voicearena.com/dictation-bench.
- [#220](https://github.com/lucharo/voice2text/issues/220), the Voice Arena judge.

_Created: 2026-12-13 · Verified: 2026-12-17 against `~/.v2t/eval/voicearena/board.json` on the M1 and voicearena.com._

## Is Cohere Transcribe 2 Nano better for dictation than the model the iPhone runs?

**Short answer:** Yes, on Voice Arena's 151 public clips. The iPhone app runs Nemotron Unified (Core ML, int8), whose
drafts need no edit 45.0% of the time. Nano's Core ML port, the 0.53 GB int8 build a phone would load, gets 51.7%: 6.6
points more, paired over the same clips (95% interval 0.7 to 13.2; 17 drafts better, 7 worse). In its clean mode, which
leaves out fillers, it gets 53.6%: 8.6 points more (2.0 to 15.2; 20 better, 7 worse). Characters edited fall from 1.66% to 1.34%
and 1.19%. Nemotron and Parakeet v3, the Mac's default, tie (45.0 and 45.7%).

| Model, Core ML | Needs no edit (95% CI) | Characters edited |
|---|--:|--:|
| Nemotron Unified, int8 | 45.0% (37.1 to 53.0) | 1.66% |
| Parakeet v3 | 45.7% (37.7 to 53.6) | 1.86% |
| Cohere Transcribe 2 Nano, int8 | 51.7% (43.7 to 59.6) | 1.34% |
| Cohere Transcribe 2 Nano, int8, clean mode | 53.6% (45.7 to 61.6) | 1.19% |

**What it does not show.** The clips are other people reading English prompts, scored by one judge (Claude Opus 5.5).
On short read speech the two models tie (mean word error rate 2.83% for Nemotron and 2.80% for Nano, separate phone
runs). The drafts were made on a Mac from the same Core ML files, not on a phone. The one phone timing of Nano is against
Parakeet (0.27 s against 0.10 s a clip, in the Pareto entry above). Nano was told the
language here; it can also find it itself, about as accurately ([grid README](../utils/asr_grid/README.md)).

### Sources

- `utils/asr_grid/leaderboard.py board` and the paired comparison over `~/.v2t/eval/voicearena/scored-asr-{nemotron-unified-int8,cohere-transcribe-2-nano-coreml,cohere-transcribe-2-nano-coreml-clean}.csv`
  on the M1; drafts from `grid.py run --set voicearena` on Max, FluidAudio 21da845.
- [#399](https://github.com/lucharo/voice2text/pull/399); [#85](https://github.com/lucharo/voice2text/issues/85) for Nemotron on
  the phone.

_Created: 2026-12-22 · Verified: 2026-12-22 against the scored files._

## Which Macs were the benchmarks run on?

**Short answer:** The ASR grid (#54, #51, #56) ran on an M4 Pro with 48 GB. The `just bench`
rows in [`benchmarks/results/GRID.md`](../benchmarks/results/GRID.md) come from an M1 Pro
(2026-06-16) and an M1 Max (2026-07-24) and time `say` clips only, which every model transcribes at
about 0 to 2% WER, so they say nothing about accuracy.

_Created: 2026-10-19 · Verified: 2026-10-19._

## What would v2t on an iPhone use?

**Short answer:** Proposed, not measured. FluidAudio running Parakeet v3 through Core ML on the
Neural Engine, plus Apple Foundation Models for cleanup, with transcription in the main app: an
iOS custom keyboard cannot record and is capped at roughly 60 to 70 MB. FluidAudio's Core ML files
come to about 600 MB (#55). Phone candidates from the grid: Parakeet Redux (178 MB download,
2.5 / 5.5 / 5.7%) and Phonon-2 (164 MB, English only, 2.3 / 5.0%); FluidAudio lists Core ML builds
of them at about 220 MB and 360 MB (#52).

**Estimate (2026-10-14, not measured).** Parakeet v3 needs roughly 15 GFLOP per second of audio.
M4 Pro GPU 8.1 TFLOPS FP32 and 273 GB/s; iPhone 16 Pro GPU 2.3 TFLOPS and about 60 GB/s. Working
back from the Mac and Argmax's figure (iPhone 16 Pro ANE 4.3 times faster than its GPU for
Parakeet v3): ANE about 150 times real time, GPU about 35 times, against v2t's 77 times (108 times
with #51). Per #52, a 10 s dictation would take 0.06 to 0.1 s on the ANE and 0.3 to 0.4 s on the
GPU, against 0.12 s measured on the Mac GPU. A phone would be quicker only because it would use the
ANE; its GPU is slower than the Mac's.

### Sources

- [Issue #52](https://github.com/lucharo/voice2text/issues/52) (estimate table, references to
  FluidAudio, Argmax and KeyboardKit).
- [`utils/asr_grid/README.md`](../utils/asr_grid/README.md) (phone-candidate rows).

_Created: 2026-10-19 · Unresolved until #52 has iPhone timings._

## Is the iPhone keyboard slow to type on?

**Short answer:** no, since 22 Dec 2026. Three things made it feel slower than Apple's keyboard, and none of them showed in the
debug log's timings; a screen recording of both keyboards typing the same words (`ios/tools/sim_kb_feel.py`) did.

- **The letter waited for the suggestions.** `insertText` only queues its text: iOS sends it to the app once the keyboard's
  main thread is back in its run loop. The bar's search ran in the same turn, so each letter waited for it: about 5 ms
  median and 10 ms p95 on an iPhone 16 Pro. The search now runs in the next
  turn, still on the main thread (decision qmx4mdui2a951).
- **Changes faded in.** The key letters are bare layers, which Core Animation fades and slides for 0.25 s unless told not
  to: all 26 at every shift change, still settling while the next letter was typed. The bar's words are system buttons,
  which fade a new title in, and each key started the fade again. Both now change in one frame.
- **The balloon went with the finger.** A quick tap is down for about 60 ms (median 62 ms over 2,028 letter taps, 12 Nov
  logs). Apple keeps the balloon about 60 ms after the lift and shades the key under it; so does v2t now.

On an iPhone 16 Pro in normal power, the keyboard draws at 120 Hz while you type. Its own change appears about
42 ms after you lift your finger. In Low Power Mode, which holds the screen to 60 Hz, it takes about 71 ms. Both
are iOS's own estimates from one person's typing log of 26 and 28 December 2026. We haven't measured when the
letter appears in the app you type into. `FrameRateBoost` asks for 120 Hz from each touch until 0.5 s after the last.

### Sources

- `ios/tools/kb_log_report.py` reads the `drawn` lines: UIKit's estimated presentation time and update counts.
- 28 Dec 2026, iPhone 16 Pro, build 186, normal power, 163 letters: lift to handling 16.3 ms, handling to v2t
  handing over its change 0.3 ms, rest of that frame 8.3 ms, two more 120 Hz frames 16.7 ms. Lift to screen
  41.6 ms median, 45.7 ms p95; 119.9 updates a second. “Sooner” (20 letters against 143) was never granted:
  41.6 ms median both ways. The old probe's 60 Hz reading came from its own timer, not UIKit. Why that timer
  read 120 Hz on 2 Dec 2026 is unexplained.
- 26 Dec 2026, same phone, build 184, Low Power Mode, 188 letters: lift to screen 70.7 ms median, 79.1 ms p95;
  60.0 updates a second.
- Simulator, 359 keys: commit 2.8 ms, next vsync 15.9 ms, frame 32.5 ms, period 16.67 ms on every key; the keyboard's
  `appear` line read maxFPS 60 and over60 false.
- Phone runs of 2 Dec 2026, iPhone 16 Pro, iOS 27.2.1, Release, about 370 keys each, in the order after, before,
  after: 17.1, 33.4 and 17.1 ms median from handling to frame, periods 8.3, 16.7 and 8.3 ms. 1 Dec, before: 33.5 ms.
- Apple, "Optimizing iPhone and iPad apps to support ProMotion displays".
- Simulator recordings of 22 Dec 2026, iOS 27.2, both keyboards in one run (`ios/tools/sim_kb_feel.py`). Capitals to small
  letters: Apple one frame, v2t about 226 ms before and one frame after. E held for 30, 62, 120 and 250 ms, time until the
  balloon went: Apple 98, 132, 193 and 315 ms; v2t 108, 150, 203 and 325 ms, against 30, 79, 138 and 255 ms before. One
  press each on a busy Mac, so differences under about 20 ms mean nothing.
- Simulator, 400 ms of blocking work put in the keyboard: straight after `insertText`, the letter reached the screen 415, 417
  and 423 ms after the lift; in the next run-loop turn, 5, 8 and 10 ms.
- `ios/Tests/KeyboardFeelTests.swift` holds each of these but the letter's order, which only a recording shows.

_Created: 2026-12-01 · Updated: 2026-12-30 · Verified: 2026-12-26 and 2026-12-28 on iPhone 16 Pro for the screen
estimates, 2026-12-22 on the Simulator for the rest · Scope/version: builds 184 and 186._

## Does a scripted typing run on the iPhone tell us anything?

**Short answer:** yes, about timing only. `ios/tools/phone_kb_timing.sh` runs `PhoneTimingUITests` on a connected phone
(10 exercise sentences, 30 straight swipes, 3 cancelled dictations) and reports time per key, lift to frame, swipe decode
and mic key to recording panel. Its taps land on key centres, so it cannot judge accuracy: misreads such as "speed" read
as "spread" (#204) or fast-tap misses (#140) need the debug log from real fingers.

### Sources

- `ios/tools/kb_log_report.py` (edit time, lift to frame, swipe decode, mic to panel) and
  `ios/UITests/PhoneTimingUITests.swift`, from #229.
- Phone runs of 29 and 30 Nov 2026, iPhone 16 Pro, Release: 375 keys before #230, 387 after; lift-to-edit and
  edit-to-frame split from the `frame` lines' `fromLift` and `fromEdit`.
- The keyboard review on #226 (issuecomment-7265936473); #237 for the 33.5 ms.

_Created: 2026-12-01 · Verified: 2026-11-30 on iPhone L · Scope/version: main after #230._

## Would v2t gain from an engine in Swift?

**Short answer:** a simpler install, and little speed. A Swift tool running the same models writes the same words. Against
the Python engine with #410's two fixes it starts in 0.71 of the time (about 0.3 s less, once per launch) and transcribes in 0.97 of
the time, 8 ms on the median dictation. Python's packages take about 816 MB on disk; the Swift tools take 24 MB with cleanup.

All on an M1 Max with 64 GB, both engines on the same model files, clips interleaved.

| Parakeet v3, whole clips | Clips | Swift's text identical to Python's | Words wrong, either | Swift's time / Python's before #410 |
|---|--:|--:|--:|--:|
| LibriSpeech clean | 150 | 150 | 1.71% | 1.00 |
| LibriSpeech other | 150 | 150 | 4.10% | 0.98 |
| FLEURS Spanish | 150 | 150 | 3.43% | 0.98 |
| The maintainer's own dictations | 90 | 90, then 89 | 5.20% | 0.86 |

Every set ran twice. The one text that differed has the same words with other punctuation and capitals, from a cut that was a near tie.

The own-voice gap was Python's slow search for a cut on clips over 15 s, which #410 fixed: on 45 of those dictations Swift then took
0.97 of Python's time (0.95 under 15 s, 0.97 from 30 s), and all 45 texts were the same in Swift, the fixed Python and the
old one. Live dictation decodes pieces while the speaker talks, so even less of this reaches a user.

| Process start to first text, median | Python before #410 | Python after #410 | Swift |
|---|--:|--:|--:|
| Speech, old and new Python in one run | 1.19 s | 0.90 s | |
| Speech, new Python and Swift in one run | | 1.05 s | 0.72 s |
| Speech and cleanup | 3.3 s | not measured | 2.4 s |

Load differed between the runs, so compare along a row. Each ran the engine alone; the app adds its own start. Peak memory was 0.085 GB for Python and 0.047 GB for Swift
with speech alone, 2.58 and 2.48 GB with cleanup; macOS does not count Core ML's model memory in either.

**Cleanup** (Qwen3.5 0.8B on MLX) makes the same number of mistakes, and its texts differ from Python's as often as Python's do
between two MLX versions. It took 1.37 times as long as today's Python, but 1.12 times as long as Python on the MLX
version nearest to mlx-swift's, so most of that is the MLX version.

**FluidAudio's own Parakeet v3** in place of a port of `v2t/coreml.py`: 1.90, 3.91, 4.01 and 4.96% words wrong on the four
sets, so better on two and worse on two, and 0.94 to 1.20 of Python's time.

Not tested: recording live from the microphone, any speech model but Parakeet v3 in Swift on the Mac, any Mac but the M1 Max.

### Sources

- [`utils/swift_engine/README.md`](../utils/swift_engine/README.md): the tools, `cold.py` and `cleanup/race.py`.
- `grid.py race` with tags `swift-acc`, `swift-time` and `after-fix`, kept in `~/.v2t/eval/grid/races` on Max. The
  same engine raced against itself read 0.96 to 1.03.
- Issue #370 lists what a full port would still have to move.

_Created: 2026-12-23 · Verified: 2026-12-23 on Max, load 10 to 25 · Scope/version: #408 and #410._
