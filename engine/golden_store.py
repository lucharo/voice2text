"""What v2t/config.py makes of made-up dictionaries and histories, for the Swift engine's tests to match (V2TStoreTests).

    uv run --no-project --python 3.12 --with 'numpy<2.4' python engine/golden_store.py

writes Tests/V2TStoreTests/golden.json; tests/test_swift_engine.py fails when it no longer says what Python does.
"""

from __future__ import annotations

import json
import os
import sys
import tempfile
from pathlib import Path
from unittest import mock

HERE = Path(__file__).resolve().parent
GOLDEN = HERE / "Tests/V2TStoreTests/golden.json"
sys.path.insert(0, str(HERE.parent))

from v2t import config  # noqa: E402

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


def golden() -> dict:
    return {
        "dictionaries": [dictionary(*case) for case in DICTIONARIES],
        "histories": [history(*case) for case in HISTORIES],
    }


if __name__ == "__main__":
    GOLDEN.write_text(json.dumps(golden(), indent=1, ensure_ascii=False) + "\n")
