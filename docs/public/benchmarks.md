# Benchmarks

Compare the recorded Mac and iPhone measurements. Transcription, cleanup and word preservation
are separate tests. To measure speed on your own Mac, run [`v2t bench`](reference/cli.md#bench).

<div class="v2t-bench" data-v2t-bench data-source="../assets/benchmarks.json" markdown="0"><p class="bench-loading" role="status">Loading recorded measurements…</p></div>

<noscript><p><a href="../assets/benchmarks.json">Download the recorded benchmark data (JSON).</a></p></noscript>

## Dictation: drafts you can send as they are { #dictation-leaderboard }

How many dictated drafts need no edit before you send them, on Voice Arena's 151 public Dictation Bench
clips: emails, chat messages, notes, code requests and AI prompts read aloud by 71 people, with
self-corrections ("seven thousand, wait no, four thousand"), restarts and fillers. A judge model
compares each draft with what the speaker meant and makes the fewest edits it needs. v2t's setups beside
the 22 dictation apps [Voice Arena publishes](https://voicearena.com/dictation-bench), on 150 of the same clips.

<div class="v2t-lb" data-v2t-leaderboard data-source="../assets/dictation-leaderboard.json" markdown="0"><p class="bench-loading" role="status">Loading the leaderboard…</p></div>

- **Parakeet v3 leaves 46% of drafts needing no edit, 48% with the earlier Qwen3.5 0.8B cleanup.** The most
  accurate model we measured, Cohere Transcribe 2 (2B, not a v2t option), reaches 65% with its own clean mode.
- **21 of the 22 apps score higher than v2t's default on drafts needing no edit**, and 17 higher than Cohere Transcribe 2;
  Superwhisper (S2) leads at 90%, Wispr Flow (Canto-2) has 87% and Apple Dictation 35%. On characters edited, 10 of the 22 need fewer edits
  than our best setup.
- **The two sources are not measured identically.** Voice Arena counts a draft as needing no edit when 3 of
  its 5 judges agree, where we use one judge; it drove each app on a Mac through a virtual microphone,
  where we read the clips as files; and its waits are each app's own, measured on its Mac over its network,
  where ours are the model's time on an M1 Max.

- **Open source here means the app and the models it runs are both public**: Elchi and FluidVoice.
  Blurt's code is public, but it sends every dictation to AssemblyAI's cloud models, so it counts as closed.

### Quality against wait { #dictation-pareto }

Every setup with a known wait: v2t's setups and the seven apps whose published wait matches the version
scored above. Circles are open source (filled for v2t's setups, hollow for apps), solid squares closed source; the solid
line joins the open-source best trade-offs and the dashed line the closed-source ones.

<div class="v2t-lb" data-v2t-leaderboard data-view="pareto" data-source="../assets/dictation-leaderboard.json" markdown="0"><p class="bench-loading" role="status">Loading the charts…</p></div>

<noscript><p><a href="../assets/dictation-leaderboard.json">Download the leaderboard data (JSON).</a></p></noscript>

Data: [`dictation-leaderboard.json`](assets/dictation-leaderboard.json), written by
`utils/asr_grid/leaderboard.py site`; method and the full table in
[Dictation leaderboard](https://github.com/lucharo/voice2text/blob/main/utils/asr_grid/README.md#dictation-leaderboard).

## Speech and cleanup on the same clips (2 January 2027) { #speech-january }

**TranscribePsy2 made fewer word errors than Parakeet v3** on 450 public English and Spanish clips:
2.79% against 3.08%. Its median transcription took 90 ms against 78 ms. It was slower on the English
clips but faster on the Spanish ones. December's full Cohere Transcribe 2 made the fewest errors
(2.38%) but took about a second per clip.

[Compare the five models and their paired intervals](images/speech-frontier-2027-01.png).
These are warm transcription times on an M1 Max with audio already in memory, not startup, cleanup,
time to paste or iPhone measurements. Parakeet ran through Python and the other timed models
through Swift FluidAudio, so the comparison includes decoder differences as well as model weights.
The error rate gives equal weight to LibriSpeech clean,
LibriSpeech other and FLEURS Spanish, with 150 clips each.

**Telegram's TinyASR fit in 39.1 MB of model files**, including speech detection, but had a 7.15%
word error rate. A spelling hint helped it get 16 of 24 invented names right, up from 6 without a
hint, in a test with two synthetic voices. Storage tells us neither how much memory it needs nor
whether it fits in an iPhone keyboard. We have no comparable time or memory measurement for it.

**Could one pass replace a separate editor?** On the 151 Voice Arena clips, Cohere 2 clean matched
51 intended texts, Nano clean 47 and Parakeet with the fine-tuned 0.8B editor 43. Neither clean
mode had a clear advantage over the editor. Giving Qwen3-ASR editing instructions increased word
edits from 391 to 406.

Here a match means the same words in order after normalisation. Unlike the [judge scores](#dictation-leaderboard),
this test cannot tell whether a differently worded draft is just as good or its formatting is right.
See the [dictation and name results](images/speech-accuracy-2027-01.png),
[public counts and intervals](assets/speech-accuracy-2027-01.json) and
[method](https://github.com/lucharo/voice2text/blob/main/utils/asr_grid/README.md#public-comparison-2-january-2027).
These tests do not change the [models available in the app](reference/config.md#transcription-backends).

## Mac speech model intake notebook { #marimo-notebook }

Explore all 32 recorded Mac speech-to-text runs across 16 models and 7 engines (accuracy vs wait,
accuracy vs disk size, parallel trade-offs, reported vs local scores, engine matrix and raw table).
This notebook covers **Mac speech recognition only**; iPhone transcription and cleanup benchmarks
stay separate above.

- **Measured:** 29 September – 29 October 2026 on one Apple M4 Pro (one model on the GPU or Neural Engine at a time).
- **Datasets:** 8 public labelled sets — LibriSpeech clean, other and long; FLEURS Spanish; AMI far-field (room mic) and headset (AMI-Cleaned); Earnings22 original chunks and cleaned (6 whole calls). Personal dictations and audio are excluded.
- **Scorer:** Open ASR Leaderboard normalisation and compound-merging word alignment (`utils/asr_grid/oasr`).

<div class="intake-toolbar" markdown="0">
  <a class="intake-action intake-action--primary" href="../intake/" target="_blank" rel="noopener">Open full-page ↗</a>
  <a class="intake-action" href="../assets/intake-snapshot.json">Download snapshot (JSON)</a>
  <a class="intake-action" href="https://github.com/lucharo/voice2text/blob/main/utils/model_intake/intake.py" target="_blank" rel="noopener">Notebook source</a>
</div>

<div class="intake-frame-wrap" markdown="0">
  <iframe class="intake-frame" src="../intake/" title="Mac speech-to-text model intake notebook (read-only)" loading="lazy"></iframe>
</div>

<noscript><p><a href="../intake/">Open the read-only STT model intake notebook</a> or <a href="../assets/intake-snapshot.json">download the aggregate snapshot (JSON)</a>.</p></noscript>

Run the original live notebook locally against `~/.v2t/eval/grid` with `just intake`
(`uvx marimo run --sandbox utils/model_intake/intake.py`). When no local grid exists, the same
notebook falls back to the committed `utils/model_intake/snapshot.json`.

## Where each model stands (December 2026) { #landscape }

These Mac measurements predate 0.10.0. The separate Nemotron preview and Parakeet Unified are no longer available, Cohere Nano is now a Mac option, and the default cleanup model has changed. See [current model choices](reference/config.md#transcription-backends).

Changes landed on 13 and 14 December made the default faster on short dictations, and two other models
cheaper to run. Each panel compares one model before and after, on one machine and one measure, so read
across a panel, not between panels.

![Before and after this week's changes, one panel per model: Parakeet v3 on Core ML by dictation length (M4 Pro, wait after you let go), Bark 3.0 Pro (M1 Pro, wait after you let go) and the Nemotron live preview (M4 Pro, time per clip while you speak). Every value is labelled; hollow circles are before, filled circles after, with an arrow between them.](images/model-landscape-2026-12.png)

- **The default, Parakeet v3 on Core ML, is about twice as fast on short dictations.** The speech step
  after you let go fell from 36 to 18 ms for dictations up to 3 s and from 41 to 23 ms at 3 to 5 s on an
  M4 Pro, with the same words on all 508 test clips ([#332](https://github.com/lucharo/voice2text/pull/332)),
  The faster model loader ([#321](https://github.com/lucharo/voice2text/pull/321)) saves about 0.4 s, but
  loading the two short windows adds 0.5 s, so the engine starts in 0.82 s instead of 0.69 s (warm, M4 Pro):
  a tenth of a second more, once, when the engine starts.
  On a Mac, cleanup (about 0.17 s) is now most of the wait; on the iPhone it is about 90% of it.
- **Bark 3.0 Pro halves its wait** (187 to 93 ms on an M1 Pro, the same 8.6% word errors) with an 8-bit
  encoder and an 8 s window ([#341](https://github.com/lucharo/voice2text/pull/341)). It has not been
  timed beside Parakeet on the same machine, so which is faster is not known.
- **The Nemotron live preview uses about 1.2 GB less memory and half the disk**, and 0.89 of the time
  ([#336](https://github.com/lucharo/voice2text/pull/336)).
- **The most accurate models are still the slowest.** Qwen3-ASR 1.7B catches 88% of dictionary terms
  against 66% for the default with cleanup (measured before the default used your
  dictionary while listening, on other dictations than the figures in [Speech engines](engines.md#what-makes-it-quick)), and Cohere Transcribe 2 Nano does best in Tube noise, but both
  take 2 to 6 times as long, and Cohere Transcribe 2 Nano was not yet a v2t option on the Mac
  ([#70](https://github.com/lucharo/voice2text/issues/70#issuecomment-7674453605),
  [#289](https://github.com/lucharo/voice2text/pull/289)).
- **Cleanup: Qwen3.5 0.8B was the default in this test.** The 2B and 4B models take 2 to 4 times as long and leave a
  few more drafts ready to send; Apple's model takes about 1.2 s on a Mac and has not been measured on that
  test ([#129](https://github.com/lucharo/voice2text/issues/129#issuecomment-7680067130),
  [cleanup chart](#cleanup-frontier)).
- **A 16 GB Mac runs the defaults comfortably** (0.13 GB for speech, 2.5 GB for cleanup, measured one at a
  time; [#208](https://github.com/lucharo/voice2text/issues/208#issuecomment-7681692434)).

Memory figures for Core ML leave out what the Neural Engine itself holds, and the cleanup times were taken
on a busy Mac, so read them as rough. Full tables: [#92](https://github.com/lucharo/voice2text/issues/92#issuecomment-7690706248).

### Every speech model on one Mac { #frontier }

Each point is one model: word errors against the wait after you let go, on 300 English clips of 2 to
35 s, on one M4 Pro. Hollow points are before 13 December, filled points after. The line joins the best
trade-offs: nothing to its lower left exists.

![Word errors against the wait after you let go for 17 speech models on an M4 Pro. Parakeet v3 on Core ML, the default, moves from 47 to 31 ms with the same 2.78% word errors; Bark 3.0 Pro moves from 72 to an estimated 36 ms at 2.68%. Cohere Transcribe 03-2026 (2B, 1.77%, 175 ms) and Parakeet Unified (2.12%, 184 ms) are the most accurate. Every point is labelled with its name, word errors and wait.](images/speech-frontier-wait-2026-12.png)

- **The default's wait fell from 47 to 31 ms**, with identical text on all 450 clips, Spanish included.
  The two v2t versions ran clip by clip in one process. On the Spanish clips, 136 of 150 of which run
  past the new 8 s window, the wait barely moved (0.98 of before).
- **More accuracy still costs about six times the wait.** The chart's “Cohere Transcribe 2B” is the March model
  (`cohere-transcribe-03-2026`), not December's Cohere Transcribe 2. The March model and
  Parakeet Unified make a quarter to a third fewer errors, at 175 to 184 ms and 4 to 6.5 times the disk. Most other
  gaps are smaller than each model's own 95% range, too close to call from this chart.
- **Bark 3.0 Pro's after point is an estimate**: its October wait on this Mac times the ratio #341
  measured on an M1 Pro. Its disk change is measured: 1.23 to 0.63 GB, the same as the default.

![The same models, word errors against the disk each takes. Bark 3.0 Pro moves from 1.23 to 0.63 GB; nothing else moved.](images/speech-frontier-disk-2026-12.png)

The Nemotron live preview ([#336](https://github.com/lucharo/voice2text/pull/336)) is not on these
charts: its words are replaced by the final text. Qwen3-ASR's Core ML ports ([#335](https://github.com/lucharo/voice2text/pull/335))
and Cohere Transcribe 2 Nano ([#275](https://github.com/lucharo/voice2text/issues/275)) were measured on
another Mac, so they are left off.

### Cleanup { #cleanup-frontier }

![Cleanup models: the share of Voice Arena dictation drafts a reader would leave untouched against time per dictation. No cleanup 47.7%; Qwen3.5 0.8B 50.3% at 0.17 s, 2B 52.3% at 0.33 s (M1 Pro times), 4B 53.6% at 0.72 s from a separate run; on this M4 Pro, 0.8B takes 0.06 s and 2B 0.10 s. Beside it, words kept: 99.0 to 99.5% for every model, Apple's included.](images/cleanup-frontier-2026-12.png)

Cleanup's job is a draft you can send as it is. On Voice Arena's 151 public dictation clips, a judge
leaves 47.7% of the transcribed drafts untouched; the default cleanup raises that to 50.3% and the 2B
model to 52.3% ([#254](https://github.com/lucharo/voice2text/pull/254)). The 4B model reached 53.6% in a
separate run on a different build ([#262](https://github.com/lucharo/voice2text/pull/262)), and Apple's
model has not been measured on this test. Every model keeps 99.0 to 99.5% of the words said. On another
Mac, the [dictation leaderboard](https://github.com/lucharo/voice2text/pull/320) put the default cleanup
after each speech model: it added 0 to 2 points each time, and every one of those gains is within the
margin of error, so the speech model matters more than the cleanup.

On this M4 Pro the default cleanup takes 0.06 s and the 2B model 0.10 s (1.69 times as long, timed
alternately on the same 600 transcripts). Scored against a word-for-word transcript, where removing fillers
counts as a difference, no cleanup model comes closer than the text as transcribed; the chart's footnote
gives those numbers.

## Devices tested { #on-the-iphone }

All phone speech and cleanup benchmarks ran on an iPhone 16 Pro (benchmark app, plus 330 real dictations up to 17.8 min logged in [#122](https://github.com/lucharo/voice2text/issues/122#issuecomment-7680645816), where speech wait stayed flat at **0.16–0.20 s** and Apple Intelligence cleanup took **1.65–2.82 s** median, ~90% of the Done-to-text wait). The iOS app was also tried on an iPhone 17 Pro. See [iPhone and iPad](iphone.md) for setup and device limits. These measurements do not establish performance on other devices or newer app builds.

Speech on that iPhone, 150 clips per column ([#85](https://github.com/lucharo/voice2text/issues/85),
[#275](https://github.com/lucharo/voice2text/issues/275)). The wait is the median time from the end of a clip to its text,
before any cleanup:

| Speech model | Words wrong, clear English | Harder English | Spanish | Wait |
| --- | --- | --- | --- | --- |
| NVIDIA Parakeet TDT 0.6B v3 | 1.9% | 3.9% | 4.0% | 0.10 s |
| NVIDIA Nemotron Unified 0.6B | 1.7% | 3.4% | 3.4% | 0.11 s |
| Cohere Transcribe 2 Nano | 1.5% | 3.4% | 3.6% | 0.27 s |

## In noise: the Tube and the street { #in-noise }

To test transit noise, 150 LibriSpeech clips were mixed with recorded noise at six levels, from
20 dB to −10 dB signal-to-noise ratio, and also scored clean. The noise came from DEMAND's metro, station, street and bus
recordings, and from twelve real London Underground recordings ([#279](https://github.com/lucharo/voice2text/issues/279),
[PR #289](https://github.com/lucharo/voice2text/pull/289), measured on a Mac in December 2026).

- Without a denoiser, every model stays under 3% word errors down to 0 dB on DEMAND noise.
- Real Tube noise is much harder. At −10 dB, v2t's default (Parakeet v3, Core ML) makes 43.6%
  errors on the Tube sets, against 23.5% on DEMAND's.
- Cohere Transcribe 2 Nano holds up best on the Mac: 8.9 points fewer errors than the default at
  −10 dB on the Tube sets, level with Wispr Flow's cloud service. The iPhone app offers it; the Mac app does not yet.
- A denoiser (DeepFilterNet 3) before the model never helps: it changes little down to 5 dB and
  adds errors at 0 dB and below.

The noise is added to clean read speech, so these levels do not map one to one onto a phone held
on a train. The full tables, the method and the commands are in
[Transit and street noise](https://github.com/lucharo/voice2text/blob/main/utils/asr_grid/README.md#transit-and-street-noise).

## Keyboard correctness

Unit and Simulator tests cover typing rules, the dictionary and Swift/Python cleanup-guard parity.
Synthetic swipe traces test decoder quality in CI. On real typing logs from one iPhone 16 Pro
(12 December 2026, 300 keyboard sessions, 42,976 events,
[#75](https://github.com/lucharo/voice2text/issues/75#issuecomment-7680761222)), **70% of real-finger
swipes were kept** (44 of 63 decoded), **0.03% of taps were read as swipes** (2 of 6,426),
autocorrect kept **89%** (90 applied, 10 taken back), and median key-to-suggestions-bar latency was
**5.0 ms** (11.3 ms p95 across 4,598 keys). iPad hardware behaviour has not been benchmarked yet.

??? note "Methods and sources"

    - [Mac and iPhone speech results](https://github.com/lucharo/voice2text/issues/85#issuecomment-6485101617): human-labelled clips, scored with the Open ASR Leaderboard's normalisation. Mac datasets stay separate. The iPhone comparison uses the same 450 clips for both offline int8 models.
    - [Cleanup fidelity](https://github.com/lucharo/voice2text/issues/67#issuecomment-6444626974): 600 Parakeet transcripts, 150 each from LibriSpeech clean, other, AMI-SDM and Earnings22. Whisper-normalized WER counts word errors; formatted Earnings22 also counts case and punctuation. Apple's dictation-framed model is shown before and after the word guard.
    - [Cleanup pipeline timing](https://github.com/lucharo/voice2text/issues/67#issuecomment-6485264663): the completed 600-pair Qwen2.5-0.5B comparison, superseding the earlier partial runs. Core ML LUT6 and MLX 4-bit use different weight formats.
    - [Other cleanup models tested](https://github.com/lucharo/voice2text/issues/67#issuecomment-6449535063): exploratory trials, whose latencies are not ranked together here.

    These charts reproduce published October 2026 tables. The
    [benchmark harness and resource hashes](https://github.com/lucharo/voice2text/tree/main/utils/phone_bench)
    are committed, but the input bundle and per-clip outputs are not. Those raw files were unavailable
    during this docs rebuild, so the scores have not been independently recomputed. One phone's results
    do not establish performance on other devices.

---
<!-- doc-audit:last-reviewed -->
_Last reviewed: 2026-12-23 · verified against code and bundled Mac intake snapshot._
