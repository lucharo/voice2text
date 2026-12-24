# Swift engine test (#370)

Today's default Mac engine, Parakeet v3 on Core ML and Qwen3.5 0.8B cleanup on MLX, as Swift command-line tools, to
measure what replacing the Python engine would gain. Nothing here is shipped or used by the app.

| Folder | What it is | Needs |
|---|---|---|
| `Sources/Engine` | the command line, around the speech models in [`engine`](../../engine/README.md) | macOS 14 |
| `Sources/v2t-engine` | the speech-only tool | the same |
| `cleanup` | the tool with cleanup and Qwen3-ASR, around [`engine/mlx`](../../engine/mlx) | macOS 14, Xcode |

```bash
swift build -c release --package-path utils/swift_engine
swift test --package-path utils/swift_engine          # no model needed
utils/swift_engine/.build/release/v2t-engine [--bark ROOT | [--models MODELS] [--short ROOT]] [--favour TERMS.txt] clip.wav
utils/swift_engine/.build/release/v2t-engine --nano clip.wav  # Cohere Transcribe 2 Nano (0.45 GB) instead
```

`MODELS` is the folder Python reads (`v2t.coreml.model_folder()`); without it the tool finds that folder itself, and
downloads the model the first time (0.63 GB). `ROOT` is Python's `~/.v2t/models`, or any other folder. With `--short` the tool
adds the encoder's 5 s and 8 s windows Python built there, or builds them there itself; without it every piece runs the 15 s
window. `--bark` runs Bark 3.0 Pro instead, from the folder Python built there, or else a ready-made copy it downloads
(0.64 GB). `TERMS.txt` holds dictionary words to favour, one a line. Each file prints one JSON line:
`text`, `decode_s`, `audio_s`, `peak_mem_gb`, and on the first `load_s` and how many `short_windows` it has. With `--serve` the tool stays loaded and
answers `{"path": …}` lines, which is how `grid.py` runs it as `parakeet-v3-swift`.

Files must be 16 kHz. `grid.py race` compares words and speed; `cold.py` compares start-up and memory, which the grid
counts differently for an engine in its own process; with `--cleanup QWEN` and the tool below it times the cleaned text.
What they found is in `internal/faq-evidence.md`, "Would v2t gain from an engine in Swift?".

MLX's Metal shaders need `xcodebuild`, not `swift build`:

```bash
cd utils/swift_engine/cleanup
xcodebuild build -scheme v2t-engine-cleanup -configuration Release -destination platform=macOS \
  -derivedDataPath .build/xcode -skipMacroValidation
.build/xcode/Build/Products/Release/v2t-engine-cleanup [--models MODELS] [--short ROOT] [--qwen ASR] \
  [--cleanup QWEN] [--mode casual] [--vocabulary TERMS.txt] clip.wav
```

`QWEN` is the model's folder, or `default`, `2b` or `4b` to have Qwen3.5 0.8B (0.65 GB), 2B (1.7 GB) or 4B (3.1 GB)
downloaded; `apple` is Apple Intelligence, `ollama[:MODEL]` a running Ollama. `ASR` is a folder or `default` for Qwen3-ASR
(2.47 GB), which then transcribes instead of Parakeet. Cleanup adds `clean`, `clean_s` and `stats` to each line, and
`--serve` also takes `{"text": …}` to clean a text as it is. `cleanup/race.py` compares its texts and time with Python's;
MLX's own versions disagree on near ties, so read a difference beside the one between two of them.
