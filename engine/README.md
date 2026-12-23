# The Mac engine in Swift

Takes over from v2t's Python part by part ([#370](https://github.com/lucharo/voice2text/issues/370)). Nothing here ships
yet: the app runs the Python engine until this one matches it.

| Target | What goes in it | Imports |
|---|---|---|
| `V2TCore` | what every engine needs: the two model protocols, decoding, cleaning a dictation | Foundation |
| `V2TStore` | the settings, dictionary and history (`v2t/config.py`) | Foundation, SQLite |
| `V2TMac`, next | the models on Core ML and MLX, then recording, hotkeys and pasting | Apple's frameworks |

The first two import nothing of Apple's beyond Foundation, and CI tests them on Linux. They take what the iPhone app
already has from [`V2TKeyboardCore`](../ios/Packages/V2TKeyboardCore): `V2TCleanup` (the cleanup prompt and word guard)
and `V2TPieces` (where a recording is cut, and decoding it while it is recorded).

## What the app sees

- **`SpeechModel`**: `transcribe(samples)` for a file, `dictation()` for a recording still being made, `favour(terms)` for
  the dictionary's words.
- **`CleanupModel`**: a model gives its own words for one chunk with `reply`; `clean(text, mode:, vocabulary:)` cuts the
  dictation into chunks, applies the guards and reports what it did.

`UserDictionary` reads and writes the same `dictionary.txt` as Python, under the same lock. What its lines mean and how
the replacements run is in `v2t/native/dictionary`, which the Mac and iPhone apps compile too; `Sources/V2TStore/Shared`
links to those files.

`History` adds and reads rows of the same `history.sqlite`, and imports what the older `transcriptions.jsonl` has gained,
as Python does. A row and an import are each written whole or not at all.

`Settings` reads the same `config.toml` and changes only a setting's own line, so comments and unknown settings stay. It also
says whether a dictation into an app is cleaned. `TOML.swift` reads TOML 1.0 as Python's `tomllib` does.

## Tests

```bash
swift test --package-path engine
```

`Tests/V2TCoreTests/golden.json` holds what Python does with made-up inputs. After a change to the Python side rewrite it
with `golden.py`, or `golden_store.py` for `V2TStoreTests`; `tests/test_swift_engine.py` fails until then.

The tests in which Python and Swift write the same files need `V2T_PYTHON`, a Python 3.11 or later with numpy. They are
skipped without it.
