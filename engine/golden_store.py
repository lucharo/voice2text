"""What v2t/config.py makes of made-up dictionaries, histories and settings, for the Swift engine's tests to match (V2TStoreTests).

    uv run --no-project --python 3.12 --with 'numpy<2.4' python engine/golden_store.py

writes Tests/V2TStoreTests/golden.json; tests/test_swift_engine.py fails when it no longer says what Python does.
"""

from __future__ import annotations

import json
import os
import sys
import tempfile
import tomllib
from pathlib import Path
from unittest import mock

HERE = Path(__file__).resolve().parent
GOLDEN = HERE / "Tests/V2TStoreTests/golden.json"
sys.path.insert(0, str(HERE.parent))

import numpy as np  # noqa: E402

from v2t import backends, config, hotkeys, wake  # noqa: E402

# (dictionary.txt or None for no file, terms added, replacements added, dictated texts)
DICTIONARIES = [
    (None, ["Zürich"], [], ["to zürich"]),
    ("", [], [["teh", "the"]], ["Teh end of teh tether"]),
    (
        "# mine: keep this\n\nOrsolya\n  Kestrel Bay  \norsolya\n#Term\nnew york => NYC\nYork => Yorkshire\n"
        "NEW YORK => New York City\n => nothing\nnothing =>\na => b => c\n   # indented\n",
        ["ORSOLYA", "Fjord"],
        [["york", "yorkshire"], ["new york", "nyc"], ["kestrel", "Kestrel"]],
        ["In New York, near york and Yorkers.", "a kestrel bay", "a", ""],
    ),
    (
        "\r\nWindows\r\nlines => rows\r\n",
        [],
        [],
        ["two lines, underlines, lines2, LINES"],
    ),
    (
        config.DICTIONARY_HEADER + "\n# after the header\nTailscale\na b testing => A/B testing\nU.S. => United States\n"
        "c++ => C++\ncost => $1 \\1 \\\\g<0>\nk8s => Kubernetes\n",
        ["Mutagen"],
        [["c++", "C++"]],
        [
            "the C L I and an A B testing plan in the U.S. office",
            "an a b testing, AB testing and a-b testing",
            "I S S H into the U.S. Congress. See the F.A.Q.",
            "the cost of c++ on K8S",
        ],
    ),
    # the longest heard side first, counted in code points; then alphabetically
    ("ab => 1\nba => 2\nabc => 3\n1 => ab\nfjord => Fjord\ncafe\u0301 => latte\n", [], [], ["abc ab ba 1", "fjord cafe\u0301"]),
    # an accent as a letter of its own or on its letter: two entries, as Python sees them
    ("Zo\u00eb\nZoe\u0308\nblas\u00e9 => one\nblase\u0301 => two\nn\u0303 => \u00f1\n", ["zo\u00eb", "Rene\u0301", "Ren\u00e9"], [],
     ["blas\u00e9 blase\u0301", "n\u0303"]),
    ("日本 => Japan\n東京\nñandú => rhea\n", ["東京"], [], ["日本 の Ñandú", "日本語"]),
]


def dictionary(text, terms, replacements, dictated) -> dict:
    with tempfile.TemporaryDirectory() as home, mock.patch.dict(os.environ, {"V2T_HOME": home}):
        if text is not None:
            config.dictionary_path().write_bytes(text.encode())
        read = config.read_dictionary()
        texts = []
        for spoken in dictated:
            joined = config.join_spelled_acronyms(spoken)
            texts.append({
                "spoken": spoken,
                "written": config.apply_replacements(joined, read[1]),
                "fired": config.replacements_fired(joined, read[1]),
            })
        config.write_dictionary(read[0] + terms, read[1] + [tuple(r) for r in replacements])
        return {
            "text": text, "terms": read[0], "replacements": read[1], "texts": texts,
            "add": {"terms": terms, "replacements": replacements}, "after": config.dictionary_path().read_text(),
        }


GIVEN = {"ts": "2026-02-01T00:00:00+00:00", "host": "a-mac", "version": "1.0"}
# transcriptions.jsonl, a line a time as the file grew, then the rows added
HISTORIES = [
    ([], [GIVEN, {**GIVEN, "raw": "one", "clean": "One.", "streamed": True, "audio_s": 2, "rms": 0.25, "stt_s": None}]),
    (
        [
            '{"ts": "2026-01-01T00:00:00+00:00", "raw": "héllo", "clean": "Héllo.", "audio_s": 1.5}\n'
            '{"ts": "2026-01-01T00:01:00+00:00", "source": "/a.wav", "raw": "file", "streamed": false, "peak": NaN}\n'
            'not json\n[1]\n\n{"raw": "no time"}\n{"ts": "", "raw": "empty time"}\n'
            '{"ts": "2026-01-01T00:02:00+00:00", "trigger": "latched", "outcome": "error: x", "mood": {"a": [1, null]}}\n'
            '{"ts": "2026-01-01T00:03:00+00:00", "raw": "still being wr',
            'itten"}\n',
            '{"ts": "2026-01-01T00:04:00+00:00", "raw": "\\u00e9 \\"quoted\\" \\ud83d\\ude00", "id": 99}\n',
        ],
        [{**GIVEN, "raw": "it's; DROP TABLE\u0000 x", "new_field": "kept", "again": [1.5, True], "cleanup_chunks": 3}],
    ),
]


def history(grown, added) -> dict:
    with tempfile.TemporaryDirectory() as home, mock.patch.dict(os.environ, {"V2T_HOME": home}):
        config.ensure_dirs()
        after = []
        for piece in grown:
            with config.legacy_history_path().open("a") as f:
                f.write(piece)
            after.append(config.read_history())
        for record in added:
            config.append_history(record)
        return {"grown": grown, "after": after, "added": added, "records": config.read_history()}


APPS = '''[cleanup]
enabled = true  # keep this
per_app = true

[cleanup.apps]
ghostty = "cleanup"
  "Visual Studio Code" = "none"   # mine
"com.apple.Terminal" = 'cleanup'

[mine]
other = [1, 2.5,
  "x"]  # a list
'''
TRICKY = '''# top
[cleanup] # See [cleanup.apps]
mode = "casual"
notes = \"\"\"
mode = "strict"
[hotkey]
\"\"\"
# the end of cleanup


["profile.name"]
mode = "strict"
when = 2026-12-23T10:00:00
[[extra]]
mode = "keep"
[hotkey]
key = 'fn'    # held
'''
# (config.toml or None for no file, (setting, value) pairs set together)
SETTINGS = [
    (None, []),
    (None, [("cleanup.mode", "strict")]),
    (None, [("audio.device", " Luis’s \"AirPods\" ")]),
    (None, [("cleanup.apps.Slack", "none"), ("transcription.favour_dictionary", "false"), ("behavior.keep_audio_count", "0")]),
    ("", [("transcription.model", '/models/whisper-🎙️-"ünï"\\x\t')]),
    ('[cleanup]\nmode = "casual"', [("cleanup.engine", "ollama"), ("cleanup.mode", "strict")]),
    ('\r\n[hotkey]\r\nkey = "fn"\r\n\r\n', [("hotkey.key", "Shift + Command+U"), ("audio.sample_rate", "48000")]),
    ('[transcription]\nfavour_dictionary = false\nfuture = {a = 1, b.c = [true]}\n[wake]\nphrase = "hey 你好"\n', [("wake.silence_s", "60")]),
    ("['cleanup']\n\"mode\" = 'casual' # c\n", [("cleanup.mode", "strict")]),
    # one name written with two kinds of accent, which TOML takes for two
    ('[mine]\n"é" = 1\n"e\u0301" = 2\n', [("cleanup.mode", "strict")]),
    ('[ cleanup . apps ]\nSlack = "none"\n', [("cleanup.enabled", "false")]),
    (TRICKY, [("cleanup.mode", "strict"), ("cleanup.enabled", "false"), ("hotkey.key", "ctrl+alt+f20"), ("ollama.url", "http://x")]),
    (APPS, [("cleanup.apps.Ghostty", "none")]),
    (APPS, [("cleanup.apps.visual studio code", "default"), ("cleanup.apps.com.apple.Terminal", ""), ("cleanup.apps.Mail.app", "cleanup")]),
    (APPS, [(f"cleanup.apps.{app}", "default") for app in ("ghostty", "visual studio code", "com.apple.Terminal")]),
    (APPS, [("cleanup.apps.Nothing", "default")]),
    ('[cleanup.apps]\nSlack = "none"\nslack = "none"\nMail = "none"\nSLACK = "none"\n', [("cleanup.apps.Slack", "cleanup")]),
    # a wrong value is put right by setting it, and stops a change to anything else
    ('[cleanup]\nmode = "stricts"\n', [("cleanup.mode", "strict")]),
    ('[cleanup]\nmode = "stricts"\n', [("hotkey.key", "cmd_r")]),
    ('[cleanup.apps]\nSlack = "bogus"\n', [("cleanup.apps.Slack", "default")]),
    # refused, and the file left as it was
    *[('[cleanup]\nmode = "casual"  # c\n', pairs) for pairs in (
        [("cleanup.mode", "loose")], [("cleanup.enabled", "yes")], [("cleanup.nothing", "1")], [("nothing", "1")],
        [("cleanup.enabled", "false"), ("audio.sample_rate", "0")], [("audio.sample_rate", "fast")], [("wake.silence_s", "61")],
        [("wake.silence_s", "0")], [("behavior.keep_audio_count", "-1")], [("wake.phrase", "one two three four five")],
        [("wake.phrase", "?!")], [("wake.phrase", "开始听写我的声音吧")], [("hotkey.key", "u")], [("hotkey.key", "shift+u")],
        [("hotkey.key", "cmd+cmd+u")], [("hotkey.key", "cmd+v")], [("hotkey.key", "")], [("hotkey.key", "cmd+")],
        [("transcription.preview_language", "xx")], [("cleanup.apps.Slack", "magic")], [("cleanup.apps. ", "none")],
        [("transcription.backend", "bark")],
    )],
    ('cleanup = {mode = "casual"}\n', [("cleanup.engine", "ollama")]),
    ("[cleanup]\nmode = \n", [("cleanup.mode", "strict")]),
    *[(text, []) for text in (
        "[cleanup]\nenabled = 1\n", "[audio]\nsample_rate = 16000.0\n", "[audio]\nsample_rate = true\n", "[audio]\ndevice = 5\n", "[ollama]\nurl = 5\n",
        "[hotkey]\nkey = 5\n", '[cleanup]\napps = "none"\n', '[cleanup.apps]\n" " = "none"\n', "[cleanup.apps]\nSlack = 1\n",
        '[behavior]\nkeep_last_audio = "true"\n', "[transcription]\nmodel = 2026-01-01\n",
        '[wake]\nphrase = "cafe\u0301 olé, 2½"\n',
    )],
]

# (config.toml or None for no file, settings, app name, bundle ID): whether a dictation there is cleaned
APP_MODES = [
    (None, changes, name, bundle)
    for changes in (
        [], [("cleanup.enabled", "false")], [("cleanup.per_app", "false")],
        [("cleanup.apps.ghostty", "cleanup"), ("cleanup.apps.Mail", "cleanup"), ("cleanup.apps.COM.apple.mail", "none")],
    )
    for name, bundle in (
        ("Ghostty", None), (" ghostty ", "x.y"), ("Mail", "com.apple.mail"), (None, "com.apple.Terminal"), ("Mail", None),
        (None, None), ("", ""),
    )
] + [
    # of one app's lines the last is used
    ('[cleanup.apps]\nSlack = "none"\nMAIL = "cleanup"\nslack = "cleanup"\nmail = "none"\nNotes = "cleanup"\nNOTES = "none"\n', [], name, None)
    for name in ("Slack", "Mail", "Notes")
] + [
    ('[cleanup]\napps = {slack = "cleanup", Slack = "none", Mail = "none", mail = "cleanup"}\n', [], name, None)
    for name in ("Slack", "Mail")
] + [
    ('[cleanup.apps]\n"Café" = "none"\n"Cafe\u0301" = "cleanup"\n', [], name, None) for name in ("Café", "Cafe\u0301")
]


def settings(text, pairs) -> dict:
    with tempfile.TemporaryDirectory() as home, mock.patch.dict(os.environ, {"V2T_HOME": home}):
        os.environ.pop("V2T_CONFIG", None)
        file = config.config_path()
        if text is not None:
            file.write_bytes(text.encode())
        try:
            values = config.settings(config.set_values(pairs) if pairs else config.load())
        except (SystemExit, tomllib.TOMLDecodeError):
            values = None  # refused
        after = file.read_bytes().decode() if file.exists() else None
        assert values is not None or after == text
        return {"text": text, "set": pairs, "values": values, "after": after}


def app_mode(text, changes, name, bundle) -> dict:
    with tempfile.TemporaryDirectory() as home, mock.patch.dict(os.environ, {"V2T_HOME": home}):
        os.environ.pop("V2T_CONFIG", None)
        if text is not None:
            config.config_path().write_text(text)
        values = config.set_values(changes) if changes else config.load()
        mode, why = config.processing_mode_for_app(values, name, bundle)
        return {"text": text, "set": changes, "name": name, "bundle": bundle, "cleans": mode == "cleanup", "why": why}


def models() -> dict:
    """What Python calls the models the Swift engine has too."""
    offered = [c for c in backends.STT_CHOICES if c.backend not in ("parakeet", "whisper")]
    offered += [c for c in backends.CLEANUP_CHOICES if c.backend != "off"]
    engines = {**backends.STT, **backends.CLEANUP}
    names = [choice.model or engines[choice.backend].default_model for choice in offered]
    return {name: backends.short_model(name) for name in names}


# phrase: transcripts of what the wake phrase's listener heard
WAKE_PHRASES = {
    "start dictating": [
        "Start dictating.", "start, dictating! the meeting notes", "Stop dictating. Send the report", "Please start dictating", "Start", "",
        "Start dictating, buy milk.", "Buy milk.", "Smart dictation tools", "Star dictating \u2014 yes", "  \u201cStart dictating\u201d, he said",
    ],
    "dictate": [
        "Dictate -5 degrees", "Dictate - buy milk", "Dictate, -0.5 percent", "Dictate --7", "Dictate...", "Dictates it", "Dictator", "Date",
        "\u201cDictate\u201d the note", "DICTATE \u2026 now", "Dictate\n\nnew line", "Dictate -\u0665",
    ],
    "hey voice": ["Hey boys.", "Hey, voice: go", "hey voices carry"],
    "hey 你好": ["hey everyone", "Hey 你好。记一下", "Hey 你好, buy milk"],
    "开始听写": ["开始听写记下", "开始听写，记下牛奶。", "开始", "开始听", "开始。听写 a"],
    "开始帮我记录文字": ["开始帮我记录文子买奶", "开始帮你记录文子买奶"],
    "लिखो": ["लिखो दूध खरीदो", "लिख दूध"],
    "เริ่ม": ["เริ่มเขียน", "เริม่ จด"],
    "시작": ["시작하지 마세요", "시작 메모해 줘"],
    "café olé": ["Cafe\u0301 ole\u0301, two", "Caf\u00e9 ol\u00e9: two"],
    "take 2": ["Take 2, action", "take two", "Take \u00b2 now"],
    "?!": ["?!", "anything"],
}

ROOM, TALK = 0.001, [0.1, 0.03, 0.15, 0.02, 0.08]  # a quiet room, and syllables that never pause down to it
# what the wake phrase's listener hears: samples in a block, then (seconds, how loud, what goes on)
SOUNDS = [
    (1600, [(2, ROOM, ""), (0.8, 0.1, ""), (1, ROOM, ""), (0.06, 0.1, ""), (1, ROOM, ""), (4, 0.1, ""), (1, ROOM, "")]),
    (15, [(2, 0.003, ""), (0.8, 0.008, ""), (0.1, 0.003, ""), (0.5, 0.2, ""), (1, 0.003, ""), (0.2, 0.2, ""), (1, 0.003, "")]),
    (480, [(0.2, 0.1, ""), (0.5, ROOM, ""), (1, 0.0015, ""), (1, 0.1, ""), (1, ROOM, "")]),  # speech from the start
    # one sentence without a pause, then another
    (1600, [(3, ROOM, ""), *[(0.1, loud, "") for loud in TALK * 9], (1.5, ROOM, ""), *[(0.1, loud, "") for loud in TALK * 2], (0.6, ROOM, "")]),
    # a dictation begins as it is cut, and the phrase comes again the moment that is over
    (1600, [(3, ROOM, ""), *[(0.1, loud, "") for loud in TALK * 6], (1, 0.1, "dictation"), (1, 0.1, ""), (0.6, ROOM, "")]),
    (700, [(2, ROOM, ""), (0.4, 0.1, ""), (0.4, 0.1, "key pressed"), (0.6, ROOM, "")]),  # too short a press to be seen
    # talk fills the last seconds before the phrase in it is recognised, and the next phrase is said more softly
    (1600, [(2, ROOM, ""), (4, 0.7, ""), (0.4, 0.7, "phrase"), (0.6, 0.0, "dictation"), (0.8, 0.07, ""), (0.6, ROOM, "")]),
    # calls: the phrase in one, one that ends mid-sentence, and the phrase after it
    (1600, [
        (2, ROOM, "call"), (0.8, 0.1, "call"), (1, ROOM, ""), (0.5, 0.1, "call"), (1.5, 0.1, ""), (0.6, ROOM, ""), (0.8, 0.1, ""), (0.6, ROOM, ""),
    ]),
    (1600, [(0.6, 0.1, "call"), *[(0.1, loud, "") for loud in TALK * 24], (0.8, 0.3, ""), (0.6, ROOM, "")]),  # 12 s of talk without a pause
    (15, [(0.6, 0.1, "call"), (2, 0.1, ""), (0.8, 0.3, ""), (0.6, ROOM, ""), (0.8, 0.3, ""), (0.6, ROOM, "")]),
    (512, [(4, ROOM, ""), (0.6, 0.01, "call"), (11, 0.01, ""), (0.8, 0.3, ""), (0.6, 0.01, "")]),  # a fan came on meanwhile
    (1600, [(0.6, 0.3, "call"), (11, 0.01, ""), (0.8, 0.3, ""), (0.6, 0.01, "")]),  # it is on from the start
]


def wake_phrase(phrase, texts) -> dict:
    return {"phrase": phrase, "texts": [
        {"text": text, "opens": wake.matches(text, phrase), "rest": wake.strip_phrase(text, phrase)} for text in texts
    ]}


def sound(block, parts) -> dict:
    found, now = [], {"on": "", "presses": 0}
    listener = wake.Listener(
        heard=found.append, busy=lambda: now["on"] == "dictation", device=None, generation=lambda: now["presses"],
        in_call=lambda: now["on"] == "call")
    for seconds, loud, on in parts:
        now["on"] = on
        now["presses"] += on == "key pressed"
        if on == "phrase":
            listener.take(found[-1].ended, lambda _audio: True, floor_db=found[-1].floor_db)
        samples = np.full(round(seconds * wake.RATE), loud, dtype=np.float32)
        samples[1::2] *= -1
        for start in range(0, len(samples), block):
            listener.feed(samples[start:start + block])
    return {
        "block": block, "parts": [{"seconds": seconds, "loud": loud, "on": on} for seconds, loud, on in parts],
        "found": [{"from": h.ended - len(h.piece), "to": h.ended, "floor": round(h.floor_db, 6)} for h in found],
    }


def golden() -> dict:
    return {
        "wake_phrases": [wake_phrase(*case) for case in WAKE_PHRASES.items()],
        "sounds": [sound(*case) for case in SOUNDS],
        "dictionaries": [dictionary(*case) for case in DICTIONARIES],
        "histories": [history(*case) for case in HISTORIES],
        "settings": [settings(*case) for case in SETTINGS],
        "app_modes": [app_mode(*case) for case in APP_MODES],
        "raw_apps": {"names": sorted(config._DEFAULT_RAW_NAMES), "bundles": sorted(config._DEFAULT_RAW_BUNDLES)},
        "hotkeys": {
            "keys": hotkeys.KEY_CODES, "flags": hotkeys.MODIFIERS, "held": hotkeys.PRESETS,
            "reserved": hotkeys._RESERVED, "languages": sorted(config.LANGUAGES),
        },
        "models": models(),
    }


if __name__ == "__main__":
    GOLDEN.write_text(json.dumps(golden(), indent=1, ensure_ascii=False) + "\n")
