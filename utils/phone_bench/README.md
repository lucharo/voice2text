# iPhone bench

An iOS app that times speech-to-text and cleanup models on an iPhone. You give it a job file, it works
through the job by itself, and it resumes from its result files after any relaunch. The Mac only starts a
job and collects results, so you can unplug the phone partway through.

Runtimes ("arms") one app can alternate:

| runtime | set | what runs | model |
| --- | --- | --- | --- |
| `mlx` | cleanup | an LLM through mlx-swift-lm (`options.prompt: <file>` for a chat prompt in `prompts/`, `options.device: cpu` for the CPU, `options.speech: "true"` to keep Parakeet loaded too so `mb` covers both) | folder in Documents/models |
| `anemll` | cleanup | an ANEMLL Core ML LLM on the Neural Engine | folder in Documents/models |
| `anemll-prefix` | cleanup | an ANEMLL Core ML LLM on the Neural Engine, keeping the prompt's KV cache between chunks (#343; `options`: `prompt: <file>` as for `mlx`, `chunk_words` to clean the item's `chunks_by` at that size, `reuse: "false"` to prefill the whole prompt every time, `speech: "true"` to keep Parakeet loaded too, `keepalive: audio` to play silence so iOS keeps the app running in the background) | folder in Documents/models: a chunked ANEMLL conversion whose LM head returns logits |
| `afm` | cleanup | Apple Foundation Models (`options.wrap: "true"` for the wrapped prompt, `options.prompt: <file>` for a prompt file in `prompts/` next to the job) | built in |
| `parakeet-coreml` | speech | Parakeet TDT v3 through FluidAudio on Core ML | bundled in Res/models |
| `mlx-stt` | speech | a speech model through mlx-audio-swift (`options.model_type`, default parakeet) | folder in Documents/models |
| `bark` | speech | Bark 3.0's Core ML encoder plus a Swift decoder (`options.units`: ane, gpu, cpu, all) | bundled in Res/bark |
| `nemotron-unified` | speech | Nemotron-Labs Unified ASR through FluidAudio on Core ML (`options`: `mode` offline or stream, `precision` int8 or fp16, `context` 70,7,7, `lang` clip, auto or a code) | folder in Documents/models holding the repo's `coreml/` files |
| `cohere-nano` | speech | Cohere Transcribe 2 Nano through FluidAudio's CoherePipeline on Core ML (`options`: `lang` clip or a code, `units` ane, gpu, cpu or all) | folder in Documents/models holding one precision folder of the repo (`q8/` or `f16/`) |

## Set up

```sh
cd utils/phone_bench
./stage.py --from /path/to/Res   # clips, cleanup inputs and Core ML models; checked against res-manifest.json
./setup.sh build                 # fetches ANEMLL, generates the Xcode project, builds a Release app
```

`stage.py` describes each resource. They are not committed; `res-manifest.json` pins every file by SHA-256.
Without a copy of `Res`, `tools/clips_from_grid.py` rebuilds `Res/clips` from the ASR grid's sample sets
(`~/.v2t/eval/grid/sets`, on a Mac: it uses afconvert) and checks every file against the manifest; `Res/models` is
the `Decoder`, `Encoder_v2`, `JointDecisionv3` and `Preprocessor` folders plus `config.json`, `parakeet_vocab.json`
and `parakeet_v3_vocab.json` of FluidInference/parakeet-tdt-0.6b-v3-coreml. A speech-only job runs with empty
`Res/bark` and `Res/cleanup` folders.
Set `V2T_TEAM` to your Apple development team before `setup.sh` if it is not the default.

Models the job reads from Documents/models come from `~/.v2t/eval/phone-models/<org>__<repo>` on the Mac,
for example:

```sh
hf download mlx-community/Qwen2.5-0.5B-Instruct-4bit --local-dir ~/.v2t/eval/phone-models/mlx-community__Qwen2.5-0.5B-Instruct-4bit
```

**Parakeet v3 on MLX (`jobs/speech-3way.json`, #74):** `mlx-community/parakeet-tdt-0.6b-v3` ships 2.5 GB of
float32 weights. `mlx-audio-swift` casts every parameter to bf16 while the float32 copy is still alive (~3.96 GB
on the Mac), so iOS kills the app 1 s after launch on an 8 GB iPhone. Convert the snapshot to bf16 once on the
Mac (~1.25 GB on disk, ~1.36 GB loaded, same text):

```sh
uv run tools/parakeet_bf16.py mlx-community/parakeet-tdt-0.6b-v3
# writes ~/.v2t/eval/phone-models/v2t__parakeet-tdt-0.6b-v3-bf16
```

**Bark 3.0 Core ML (`Res/bark`, #72):** ConwayResearch's shipped palettised `BarkEncoder.mlpackage` takes ~288 s
on first load on the iPhone ANE (and is killed for memory on GPU). Re-save its `w8`/`w15` functions to per-channel
symmetric int8 (~573 MB, ~25 s first ANE load on iPhone 16 Pro, ~11 s on Mac, unchanged WER) and stage `Res/bark`:

```sh
./stage.py --bark /path/to/Underdog-Bark-3.0/coreml/ane
# or run tools/bark_export.py <Underdog-Bark-3.0>/coreml/ane Res/bark directly
```

The `nemotron-unified` arm reads the `coreml/` files of FluidInference/nemotron-labs-unified-asr-0.6b-coreml,
flattened into one folder (`jobs/nemotron-unified.json` uses the int8 offline encoder and the fp16 1.12 s
stream; `jobs/nemotron-stream-int8.json` compares the fp16 and int8 1.12 s streams):

```sh
hf download FluidInference/nemotron-labs-unified-asr-0.6b-coreml --local-dir /tmp/nemotron-unified \
  --include 'coreml/vocab.json' --include 'coreml/metadata.json' \
  --include 'coreml/nemotron_unified_decoder.mlmodelc/*' --include 'coreml/nemotron_unified_joint_decision_single_step.mlmodelc/*' \
  --include 'coreml/nemotron_unified_encoder_int8.mlmodelc/*' --include 'coreml/nemotron_unified_encoder_streaming_70_7_7.mlmodelc/*' \
  --include 'coreml/nemotron_unified_encoder_streaming_70_7_7_int8.mlmodelc/*'
mv /tmp/nemotron-unified/coreml ~/.v2t/eval/phone-models/FluidInference__nemotron-labs-unified-asr-0.6b-coreml
```

The `cohere-nano` arm reads one precision folder of FluidInference/cohere-transcribe-2.0-nano-coreml
(`jobs/cohere-nano.json`: the INT8 encoder a phone would ship, beside Parakeet v3, #275):

```sh
hf download FluidInference/cohere-transcribe-2.0-nano-coreml --local-dir /tmp/cohere-nano \
  --include 'q8/vocab.json' --include 'q8/cohere_encoder_v3.mlmodelc/*' \
  --include 'q8/cohere_decoder_cache_external_v4.mlmodelc/*'
mv /tmp/cohere-nano/q8 ~/.v2t/eval/phone-models/FluidInference__cohere-transcribe-2.0-nano-coreml-q8
```

Stream with the int8 encoder (`"precision": "int8"`): on the iPhone it took 31 ms per 0.56 s step against 347 ms for fp16, with the same text (`jobs/nemotron-stream-int8.json`, #85). Leave out whichever encoders a job does not use to keep the push small.

**Core ML cleanup with #92's levers (`anemll-prefix`, #343):** Qwen2.5-0.5B-Instruct converted by ANEMLL
(the revision `setup.sh` pins) with a 768-token context, two 12-layer chunks, 6-bit per-tensor palettes and
128-token prefill. The arm keeps the prompt's KV cache from one chunk to the next, so only the dictation is
prefilled. Convert on a Linux machine (`OMP_NUM_THREADS=1`, or the k-means workers hang after the fork, and
`numpy<2`), then compile the `.mlpackage` files on the Mac:

```sh
bash anemll/utils/convert_model.sh --model Qwen2.5-0.5B-Instruct --output out --context 768 --batch 128 \
  --chunk 2 --lut2 6,0 --lut3 6 --prefix qwen25 --skip-check --only <step>   # steps 1 2 3 4 5 7, one at a time
xcrun coremlcompiler compile out/<name>.mlpackage <model folder>            # each package, on the Mac
cp out/meta.yaml out/*.json out/merges.txt <model folder>/
sed -i '' 's/lut_lmhead: none/lut_lmhead: 6/; s/lm_head: qwen25_lm_head.mlmodelc/lm_head: qwen25_lm_head_lut6.mlmodelc/' <model folder>/meta.yaml
```

Step 7 writes `meta.yaml` before anything is compiled, and at this revision it looks only for a compiled
`.mlmodelc` LM head, so it names `qwen25_lm_head.mlmodelc` and no LUT; the `sed` points it at the 6-bit head
step 2 made. Prefill batch size is baked into the embeddings model too, so a second batch size needs its own
embeddings, not a copy.

`tools/coreml_cleanup_job.py` writes the three jobs (Apple's model against it on real dictations, the
levers on their own, and a background run), `run_coreml_cleanup.sh` runs them on a plugged-in phone and
`tools/score_cleanup_job.py` scores them.

## Run a job

```sh
./phone_push.py jobs/smoke-q05.json             # install, copy models and the job, launch
./phone_sync.py jobs/smoke-q05.json --watch 120 # pull results every 2 min until the job ends
```

1. Plug the phone in (or pair it for Wi-Fi once in Xcode's Devices window) and unlock it.
2. `phone_push.py` installs the app, copies the job's models (skipping folders already there), writes the
   job to Documents/job.json and launches the app.
3. Put the app under Guided Access (below), then unplug if you like. Plugged in, the phone charges and each
   row says so; unplugged, rows show the battery falling.
4. `phone_sync.py` copies the results whenever the phone answers, over USB or Wi-Fi, and prints one line:
   items done per arm, the rate, the estimated end, the current block, the last row's age, thermal state
   and battery. Out of reach, it reports from the last copy. A local copy is only replaced by a phone copy
   that extends it; one that diverges (a reinstalled app, a job restarted under the same name) is kept
   beside it as `<file>.diverged-<time>.jsonl`, so synced results are never lost.

To see progress without the Mac, look at the phone: the app shows the current arm, block and item, a bar
per arm with items done out of the total, the estimated end, and battery, charging and thermal state.

### Keeping the app in front

iOS gives a background app no GPU, so an MLX arm stops dead the moment the app leaves the screen, and a
lock suspends every arm. The app turns off the idle timer, so the screen does not dim or lock by itself.
Guided Access stops a tap, a swipe or the side button from sending it away:

1. Settings › Accessibility › Guided Access: turn it on, set a passcode, and set Display Auto-Lock to Never.
2. Open the bench app and triple-click the side button, then tap Start. In Options you can turn off Touch
   and the Side Button too.
3. To leave, triple-click the side button and enter the passcode.

Turn Low Power Mode off before a run; every row records it.

If the app dies anyway (Jetsam, a crash), tap its icon: with no launch arguments it reads Documents/job.json
and resumes. `phone_sync.py --relaunch-after 10` does the same from the Mac once the phone is reachable and
no row has arrived for 10 minutes, provided the phone's job.json is still this job.

**Known limitation: while a job runs, the phone can't be used for anything else.** Switching apps or
locking the phone sends the bench to the background, where iOS suspends it: an MLX arm stops at once,
since iPhones give background apps no GPU, and a Core ML arm stalls within minutes. Keep the bench on
screen, with Guided Access if needed.

A possible future route, untested: iOS 26's `BGContinuedProcessingTask` could keep the Core ML arms
(Neural Engine and CPU) running in the background; background GPU work, and so MLX, appears to be
allowed on iPad only. Timings taken while the phone is in use are not comparable with foreground ones,
so such runs would suit accuracy, not speed. Details in
[#84](https://github.com/lucharo/voice2text/issues/84#issuecomment-6495607003).

## The job file

```json
{
  "name": "smoke-q05",
  "set": "cleanup",
  "limit": 40,
  "block": 10,
  "order": "abba",
  "arms": [
    {"id": "anemll", "runtime": "anemll", "model": "anemll__anemll-Qwen-Qwen2.5-0.5B-Instruct-ctx2048-monolithic_0.3.5"},
    {"id": "mlx", "runtime": "mlx", "model": "mlx-community__Qwen2.5-0.5B-Instruct-4bit"}
  ]
}
```

| field | meaning |
| --- | --- |
| `name` | names the result files; a new name starts over, the same name resumes |
| `set` | `cleanup` (600 transcripts, Res/cleanup/inputs.jsonl) or `speech` (450 clips, Res/clips/manifest.tsv) |
| `inputs` | cleanup only: a JSONL file next to the job (`id`, `chunks`, optional `chunks_by` with the text cut at other sizes), copied to Documents and used instead of the bundled 600 transcripts |
| `offset`, `limit` | the slice of the set to run, in file order (default: all of it) |
| `rounds` | passes over the slice (default 1); speech timings used 3 |
| `block` | items one arm runs before the next arm takes over |
| `order` | `abba` (default: arms take turns, and each round reverses who goes first), `alternate` (ABAB) or `sequential` (all of one arm, then the next) |
| `arms` | `id` (unique, names its result file), `runtime` (table above), `model` (folder in Documents/models), `options` |

Every arm runs every item. A changed arm (another runtime, model or options) under the same job name and arm
id stops with an error rather than mixing two configurations in one file; give the job a new name. The schedule is a fixed list of (arm, block) steps. At each launch the app takes
the first step whose arm has not done all of that block's items, so the result files are the only state:
kill the app mid-block and the next launch reruns only the items with no row. Two blocks in a row for the
same arm keep its model loaded; switching arms unloads one model and loads the other.

A prompt file (`prompts/<name>.json`, also copied by `phone_push.py`) holds `instructions`, `frame` (the chunk
goes where `{text}` is), `cap` and `min_cap` (the response cap is max(min_cap, cap × the chunk's words)) and
`chunk_words` (which `chunks_by` entry to use). An arm with one also writes `chunk_in`, `chunk_out` and `chunk_s`
per item, so the Mac can apply the app's guards chunk by chunk. `prompt_search.py` writes these jobs.

A chat prompt file for the `mlx` arm holds `system` and `examples` ([raw, clean] pairs), as the Mac app builds
them. `phone_to_bench.py <job> <arm> <name>` applies the app's guards to an arm's rows and writes them where
`utils/asr_grid/cleanup_eval.py` and `cleanup_judge.py` score them beside the Mac models (#174). Qwen3.5 on
`device: cpu` crashes on its first forward pass: its gated-delta layers call a custom Metal kernel.

## Searching for a better cleanup prompt (#126)

`prompt_search.py` proposes cleanup prompts for Apple's model, runs each generation as one job on the phone,
scores it and keeps the best, with a held-out split for the end. See its docstring for the inputs and the rule
that decides when a candidate replaces the best.

```sh
cd ../..                                                         # repo root
.venv/bin/python utils/phone_bench/prompt_search.py build         # inputs, splits, the dictionary, once
.venv/bin/python utils/phone_bench/prompt_search.py raw           # the scores with no cleanup
.venv/bin/python utils/phone_bench/prompt_search.py loop --budget 12   # three jobs of four new candidates
.venv/bin/python utils/phone_bench/prompt_search.py heldout       # the best against today's, held out
.venv/bin/python utils/phone_bench/prompt_search.py report
```

Each generation runs today's prompt and the current best beside the new candidates, so every comparison is
within one job. `loop` pushes the job, then syncs every minute until it ends; keep the phone in front (Guided
Access) and plugged in. Interrupted, the same command resumes the job. `--engine mlx:<model>` runs the same loop
on the Mac through mlx-lm, to check the harness without a phone.

## Result files

In the app's Documents, copied by `phone_sync.py` to `~/.v2t/eval/phone-jobs/<name>/`:

- `<name>.<arm>.jsonl`: one `clean` (cleanup) or `clip` (speech) row per item with `id`, `key` (`<round>|<id>`
  when `rounds` > 1), `r`, `block`, `s` (seconds), the output (`clean` or `text`) and runtime fields (`ttft`,
  `tokens`, `limited`, `errors`); `start`, `load` and `unload` rows around each model load; `end` once the arm
  has done every item.
- `<name>.log.jsonl`: `start` per launch (the job, item count, items already done), `block_start` and
  `block_end`, a heartbeat every 10 s, `app` rows for each app-state change (resign_active, background,
  locked, memory_warning, ...), and `end` when every arm is done.

Every row carries `t` (Unix time on the phone), `thermal` (0 nominal to 3 critical), `low_power`, `battery`
(0 to 1), `charging`, `avail_mb` and, on most rows, `mb` (the app's footprint). A gap in the heartbeats means
the app was suspended or dead. The existing scorers read `clean` rows by `id`, so these files drop into
them unchanged.

## Adding a runtime

A new arm runtime needs all of these, or a job using it is refused or never runs:

- an `Arm` class and a case for it in `makeArm` (`App/Arms.swift`);
- an entry in `runtimeSet` beside it, or `JobSpec.validate` refuses the job as an unknown runtime;
- its entries in `RUNTIMES` and `SETS` in `phone_common.py`;
- the package pin in `project.yml` moved when it needs a newer version (then rerun `setup.sh`, which regenerates the Xcode project);
- job and arm ids that are plain file names, since results are written under them.

Read a clip's language from its set prefix (`fleurs-es/…`), never from the shape of its id.

## One app for MLX and ANEMLL

ANEMLL's Swift package asks for swift-transformers' `main` branch, and a local package's branch requirement
overrides the app's own version pin, which is why ANEMLL used to live in a second app. ANEMLL's core
compiles unchanged against swift-transformers 1.3.5, the version mlx-swift-lm's tokenizer loader uses, so
`setup.sh` clones ANEMLL at a pinned revision (its Swift package is a subfolder of the repo, which SwiftPM
cannot fetch by URL) and rewrites that one requirement to `exact: "1.3.5"`.
