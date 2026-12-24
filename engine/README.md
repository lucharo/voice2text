# The Mac engine in Swift

Takes over from v2t's Python part by part ([#370](https://github.com/lucharo/voice2text/issues/370)). Nothing here ships
yet: the app runs the Python engine until this one matches it. It will offer Parakeet v3 (the default), Qwen3-ASR 1.7B,
Cohere Transcribe 2 Nano and Bark 3.0 Pro, and will need macOS 14. For users:
[Speech engines and hardware](https://v2t.luischav.es/engines/).

| Target | What goes in it | Imports |
|---|---|---|
| `V2TCore` | what every engine needs: the two model protocols, downloading a model, decoding, the dictionary's words, cleaning a dictation | Foundation |
| `V2TStore` | the settings, dictionary and history (`v2t/config.py`), the last recordings, and what the running engine says it does | Foundation, SQLite |
| `V2TDictation` | from a key press to the pasted text (`v2t/app.py`): `Engine`, which the program runs | Foundation |
| `V2TCommands` | the `v2t` commands (`v2t/cli.py`): `history`, `dictionary`, `config`, `status`, `stop`, `agents`, `transcribe`, `serve` and `update` | Foundation, [ArgumentParser](https://github.com/apple/swift-argument-parser) |
| `V2TMac` | Parakeet v3, Bark 3.0 Pro and Cohere Nano on Core ML, Apple Intelligence, hearing the hotkey and the microphone, pasting, pausing music | Apple's frameworks |
| [`V2TMLXCleanup` and `V2TMLXSpeech`](mlx), a package of their own | Qwen3.5 cleanup and Qwen3-ASR on the GPU | MLX |
| [`v2t`](mlx/Sources/v2t), in that package too | the program the Mac app will start: it picks the models, and runs a command or, given none, `V2TDictation.Engine`. `v2t agents` takes `v2t/skills` from the app's Resources, where its build will put them, or from beside a program built alone | all of them |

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
  Face's own cache, as the Python engine does, so neither downloads what the other has.
- **`Parakeet.addShortWindows(to:under:)`**: adds the encoder's 5 s and 8 s windows, which make a short dictation quicker, while
  the 15 s one is already in use. Call it once the model has loaded; if it throws, say so in the log and carry on.
  The app carries their program (`short-windows.lzma`, from `short_windows.py`) and runs it on the downloaded weights.
- **`Parakeet(bark:)`**, from **`Parakeet.barkFolder(under:)`**: Bark 3.0 Pro, a fine-tune of Parakeet v3 for English, on macOS
  15 or later. Python downloads the 16-bit models and makes the encoder smaller itself; Swift downloads them ready made, from
  [`lucharo/underdog-bark-3.0-pro-coreml-int8`](https://huggingface.co/lucharo/underdog-bark-3.0-pro-coreml-int8).
- **`Parakeet.warmIfIdle()`**: called as a recording starts, it wakes a model that has not run for a minute. The weights
  Core ML runs on the CPU stay in memory (`PinnedFiles`), so macOS cannot drop them between dictations.
- **`CohereNano`**: Cohere Transcribe 2 Nano through the iPhone app's own
  [`V2TSpeech`](../ios/Packages/V2TSpeech), downloaded into FluidAudio's folder the first time.
- **`QwenSpeech`**: Qwen3-ASR 1.7B, through [mlx-audio-swift](https://github.com/Blaizzy/mlx-audio-swift).
- **`MLXCleanup.bringBack()`**: called as a recording starts, it reads back what macOS swapped out of the cleanup model.

`UserDictionary` reads and writes the same `dictionary.txt` as Python, under the same lock. What its lines mean and how
the replacements run is in `v2t/native/dictionary`, which the Mac and iPhone apps compile too; `Sources/V2TStore/Shared`
links to those files.

`History` adds and reads rows of the same `history.sqlite`, and imports what the older `transcriptions.jsonl` has gained,
as Python does. A row and an import are each written whole or not at all.

`Settings` reads the same `config.toml` and changes only a setting's own line, so comments and unknown settings stay. It also
says whether a dictation into an app is cleaned. `TOML.swift` reads TOML 1.0 as Python's `tomllib` does.

`DictationKeys` turns key events into what the recorder has to do, and says which of them the front app must not get. It
goes by the keys and their times alone, so it answers at once however long the microphone takes to open. `KeyListener` in
`V2TMac` feeds it the Mac's keys, which takes the Accessibility permission.

`Microphone` hears one device at the rate that runs at and gives 16 kHz mono, so nothing has to guess the rate as Python's
does (#241). When that device goes away in the middle of a dictation, the new default one takes over.

`Engine` puts these together. It loads the `Models` it is given, hears the Mac app's signals as Python's does, and has the
`Recorder` do what the keys ask. A `Dictation` is transcribed and cleaned while it is still being recorded. `Desktop` is the
Mac around it, for the tests to replace: the app in front, the clipboard, the music.

`WakeListener` listens for the wake phrase through the Mac's own microphone, when the settings ask for it. `SpeechFinder`
cuts out what is said after a pause, and the speech model in use writes that down; `WakePhrase` says whether it opens with
the phrase. The dictation that starts then ends by itself after a silence.

A command prints what Python's does, byte for byte, but for the reasons it refuses arguments with, the order of the keys in
JSON, and values in `config`, which are written as in `config.toml`.
`config --json` has the Mac app's lists of models, those Swift offers. `v2t update` asks GitHub, not PyPI: the app holds the
engine, so they are one version.

`v2t transcribe` reads 16-bit WAV files at 16 kHz itself and hands anything else to ffmpeg. A file that cannot be read does
not lose the others, and a cleanup model that fails leaves the words as they were heard. `v2t serve` answers on this Mac
only, one recording at a time, and refuses web pages it was not told about.

## Trying it in the app

`v2t menubar install --engine DIR` puts a built engine in the Mac app: `DIR` holds `v2t`, the `.bundle` folders built beside
it, and a copy of `v2t/skills`. That app's menu has Swift Engine (Trial), which switches between it and Python's, on the same
settings and history. Released apps do not hold it yet.

## Tests

```bash
swift test --package-path engine
```

`V2TMac` is built and tested on a Mac only, without the model's files; [`utils/swift_engine`](../utils/swift_engine) runs it
on real audio beside Python.

`Tests/V2TCoreTests/golden.json` holds what Python does with made-up inputs. After a change to the Python side rewrite it
with `golden.py`, `golden_store.py` for `V2TStoreTests` or `golden_commands.py` for `V2TCommandsTests`; `tests/test_swift_engine.py` fails until then.

The tests in which Python and Swift write the same files need `V2T_PYTHON`, a Python 3.11 or later with numpy. They are
skipped without it.
