# The Mac engine in Swift

`Voice2Text.app/Contents/MacOS/v2t` is both the app's engine and the Terminal command. It runs on Apple silicon with
macOS 14 or later. It offers Parakeet v3 (the default), Qwen3-ASR 1.7B, Cohere Nano and, from macOS 15, Bark 3.0 Pro.
See [Speech engines and hardware](https://v2t.luischav.es/engines/).

A `v2t/….py` named in a comment is from 0.9.1, the last version in Python (`git show v0.9.1:v2t/app.py`).

| Target | What goes in it | Imports |
|---|---|---|
| `V2TCore` | what every engine needs: the two model protocols, downloading a model, decoding, the dictionary's words, cleaning a dictation | Foundation |
| `V2TStore` | the settings, dictionary and history, the last recordings, and what the running engine says it does | Foundation, SQLite |
| `V2TDictation` | from a key press to the pasted text: `Engine`, which the program runs | Foundation |
| `V2TCommands` | the `v2t` commands: `run`, `setup`, `menubar`, `service`, `history`, `dictionary`, `config`, `status`, `stop`, `agents`, `transcribe`, `serve`, `bench` and `update` | Foundation, [ArgumentParser](https://github.com/apple/swift-argument-parser) |
| `V2TMac` | Parakeet v3, Bark 3.0 Pro and Cohere Nano on Core ML, Apple Intelligence, hearing the hotkey and the microphone, pasting, pausing music | Apple's frameworks |
| [`V2TMLXCleanup` and `V2TMLXSpeech`](mlx), a package of their own | Qwen3.5 cleanup and Qwen3-ASR on the GPU | MLX |
| [`v2t`](mlx/Sources/v2t), in that package too | the program the Mac app starts: it picks the models and runs a command or, given none, `V2TDictation.Engine`. `v2t agents` reads the skills from the app's Resources or from beside a standalone program | all of them |

All but `V2TMac` import nothing of Apple's beyond Foundation, and CI tests them on Linux. `V2TCore` takes what the iPhone app
already has from [`V2TKeyboardCore`](../ios/Packages/V2TKeyboardCore): `V2TCleanup` (the cleanup prompt and word guard)
and `V2TPieces` (where a recording is cut, and decoding it while it is recorded).

## What the app sees

- **`SpeechModel`**: `transcribe(samples)` for a file, `dictation()` for a recording still being made, `favour(terms)` for
  the dictionary's words.
- **`CleanupModel`**: `MLXCleanup` (Qwen3.5 0.8B, 2B or 4B), `AppleCleanup` or `OllamaCleanup`. A
  model gives its own words for one chunk with `reply`; `clean(text, mode:, vocabulary:)` cuts the dictation into chunks,
  applies the guards and reports what it did.
- **`Parakeet.folder()`**: where the speech model is, downloaded there the first time. `HubCache` keeps models in Hugging
  Face's own cache, so it can reuse downloads from 0.9.1.
- **`Parakeet.addShortWindows(to:under:)`**: adds the encoder's 5 s and 8 s windows, which make a short dictation quicker, while
  the 15 s one is already in use. Call it once the model has loaded; if it throws, say so in the log and carry on.
  The app carries their program (`short-windows.lzma`, from `short_windows.py`) and runs it on the downloaded weights.
- **`Parakeet(bark:)`**, from **`Parakeet.barkFolder(under:)`**: Bark 3.0 Pro, a fine-tune of Parakeet v3 for English, on macOS
  15 or later. Instead of converting a 16-bit encoder as 0.9.1 did, the engine downloads it ready made from
  [`lucharo/underdog-bark-3.0-pro-coreml-int8`](https://huggingface.co/lucharo/underdog-bark-3.0-pro-coreml-int8).
- **`Parakeet.warmIfIdle()`**: called as a recording starts, it wakes a model that has not run for a minute. The weights
  Core ML runs on the CPU stay in memory (`PinnedFiles`), so macOS cannot drop them between dictations.
- **`CohereNano`**: Cohere Transcribe 2 Nano through the iPhone app's own
  [`V2TSpeech`](../ios/Packages/V2TSpeech), downloaded into FluidAudio's folder the first time.
- **`QwenSpeech`**: Qwen3-ASR 1.7B, through [mlx-audio-swift](https://github.com/Blaizzy/mlx-audio-swift).
- **`MLXCleanup.bringBack()`**: called as a recording starts, it reads back what macOS swapped out of the cleanup model.

`UserDictionary` reads and writes the same `dictionary.txt` as 0.9.1, under the same lock. What its lines mean, how
the replacements run and what else is done to every text at the end is in `v2t/native/dictionary`, which the Mac and
iPhone apps compile too; `Sources/V2TStore/Shared` links to those files.

`History` adds and reads rows of the same `history.sqlite`, and imports what the older `transcriptions.jsonl` has gained,
as 0.9.1 did. A row and an import are each written whole or not at all.

`Settings` reads the same `config.toml` and changes only a setting's own line, so comments and unknown settings stay. It also
says whether a dictation into an app is cleaned. `TOML.swift` reads TOML 1.0 as Python's `tomllib` does.

`DictationKeys` turns key events into what the recorder has to do, and says which of them the front app must not get. It
goes by the keys and their times alone, so it answers at once however long the microphone takes to open. `KeyListener` in
`V2TMac` feeds it the Mac's keys, which takes the Accessibility permission.

`Microphone` records at the device's own rate and converts to 16 kHz mono (#241). When that device goes away in the middle of a dictation, the new default one takes over.

`Engine` puts these together. It loads the `Models` it is given, hears the Mac app's signals and has the
`Recorder` do what the keys ask. A `Dictation` is transcribed and cleaned while it is still being recorded. `Desktop` is the
Mac around it, for the tests to replace: the app in front, the clipboard, the music.

`WakeListener` listens for the wake phrase through the Mac's own microphone, when the settings ask for it. `SpeechFinder`
cuts out what is said after a pause, and the speech model in use writes that down; `WakePhrase` says whether it opens with
the phrase. The dictation that starts then ends by itself after a silence.

`v2t config` prints values as in `config.toml`. `v2t config --json` includes the Mac app's lists of models.
`v2t update` asks GitHub, not PyPI: the app and its engine are one version.

`v2t transcribe` reads 16-bit WAV files at 16 kHz itself and hands anything else to ffmpeg. A file that cannot be read does
not lose the others, and a cleanup model that fails leaves the words as they were heard. `v2t serve` answers on this Mac
only, one recording at a time, and refuses web pages it was not told about.

[`v2t bench`](https://v2t.luischav.es/reference/cli/#bench) starts the program again for each model. It uses the same six samples as
0.9.1, with `say` for speech and an empty dictionary. Only timings, audio lengths and memory use come back to the parent.

## Building the app

From the repository root with Xcode 26, run `just app` or `python3 scripts/build_app.py app build/Voice2Text.app`.
The build script uses only the Python standard library. It puts the engine, resources and `v2t/skills` in the app.
Run `build/Voice2Text.app/Contents/MacOS/v2t --help` to try the command without installing anything.

## Tests

```bash
swift test --package-path engine
```

`V2TMac` is built and tested on a Mac only, without the model's files; [`utils/swift_engine`](../utils/swift_engine) runs it
on real audio. `just bench` runs `utils/asr_grid/bench.py` with the research dependencies in the root `pyproject.toml`.

The `golden.json` files in `Tests/V2TCoreTests`, `Tests/V2TStoreTests` and `Tests/V2TCommandsTests` record what 0.9.1
did with made-up inputs. Edit the expected results by hand only when changing behaviour on purpose.

For tests in which both engines write the same files, set `V2T_PYTHON` to a Python interpreter with NumPy and
`voice2text==0.9.1` (install the latter with `--no-deps`). The tests skip without it.
