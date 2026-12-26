# voice2text

Local push-to-talk dictation for the Mac: hold a key, speak, let go, and the text is where your cursor is. Nothing leaves your Mac.

Most people want the app, which holds everything: <https://v2t.luischav.es>.

This package holds the same engine as a command, for an Apple silicon Mac on macOS 14 or later:

```bash
uv tool install voice2text
v2t --help
```

On macOS 13, uv installs 0.9.1, the last version that runs there.

## From Python

Use `uv add voice2text` or `pip install voice2text` with Python 3.11 or later. Install `ffmpeg` for files other than 16 kHz, 16-bit PCM WAV.

```python
from v2t import Engine, transcribe

text = transcribe("memo.m4a")
with Engine(model="cohere-nano") as engine:
    first = engine.transcribe("one.wav")
    second = engine.transcribe("two.m4a", clean=True)
```

`Engine` loads the model once for the whole block. Both `Engine` and `transcribe` take the same `model` names as `v2t transcribe --model` and use your settings by default. Neither saves to history or copies to the clipboard. Failures raise `v2t.EngineError`.
