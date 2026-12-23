"""What v2t's Python makes of a few made-up inputs, for the Swift engine's tests to match (EngineTests).

    uv run --no-project --python 3.12 --with 'numpy<2.4' --with loguru python utils/swift_engine/golden.py

writes Tests/EngineTests/golden.json; tests/test_swift_engine.py fails when it no longer says what Python does.
"""

from __future__ import annotations

import json
import sys
from pathlib import Path

import numpy as np

HERE = Path(__file__).resolve().parent
GOLDEN = HERE / "Tests/EngineTests/golden.json"
sys.path.insert(0, str(HERE.parents[1]))

from v2t.backends import PieceDecoder, lookup_decode  # noqa: E402
from v2t.coreml import BLANK, PIECE_S, PIECE_SEARCH_S, SAMPLE_RATE, detokenize, tdt_greedy  # noqa: E402

# (samples, loudest value) stretches of noise, 0 for digital silence
RECORDINGS = [
    [(80_000, 3000)],
    [(239_999, 3000)],  # one sample short of a cut
    [(240_000, 3000)],
    [(200_000, 3000), (2_000, 4), (100_000, 3000)],
    [(150_000, 3000), (5_000, 0), (40_000, 3000), (5_000, 0), (100_000, 3000)],  # the first of two silences
    [(170_000, 2000), (3_000, 9), (190_000, 2000), (2_500, 30), (400_000, 2000), (900, 0), (30_000, 2000)],
]
# per encoder frame, the (token, duration) answers joint gives in turn; the last one repeats
SPOKEN = [
    [[[BLANK, 1]]] * 3,
    [[[5, 1]], [[BLANK, 0]], [[6, 2]], [[7, 1]], [[8, 0], [9, 0], [BLANK, 3]]],
    [[[4, 0]], [[BLANK, 4]]],  # never moves on by itself: ten tokens, then the next frame
    [[[5, 1]]] * 9 + [[[6, 0], [7, 0], [BLANK, 1]]],  # the ten are per frame, not in all
    [],
]
# (dictation tokens, what the model writes, most tokens it may write); 0 ends the text
CLEANED = [
    (list(range(1, 31)), list(range(1, 31)), 60),  # copied whole
    (list(range(1, 31)), [1, 2, 3, 4, 5, 6, 40, 8, 9, 10, 11, 12, 13, 14, 20, 21, 22, 23], 60),  # leaves it twice
    ([7, 8, 9, 1, 7, 8, 9, 2, 3], [7, 8, 9, 2, 3], 60),  # the latest place its last words occur
    (list(range(1, 31)), list(range(1, 31)), 10),  # stopped at the limit
    ([1, 2, 3, 0, 5], [1, 2, 3], 60),  # an end token in the dictation is never taken from it
    ([1, 2], [1, 2, 3], 60),  # too short to look anything up
]
VOCAB = {4: "\u2581go", 5: "\u2581Hel", 6: "lo", 7: ",", 8: "\u2581wor", 9: "ld"}


def noise(stretches) -> np.ndarray:
    """Repeatable noise, made the same way in EngineTests.swift."""
    x, out = 1, []
    for samples, loudest in stretches:
        for _ in range(samples):
            x = (x * 1103515245 + 12345) % 2**31
            out.append((x >> 16) % (2 * loudest + 1) - loudest)
    return np.array(out, np.float32) / 32768


def cuts(stretches) -> list[int]:
    lengths: list[int] = []
    decoder = PieceDecoder(lambda piece: lengths.append(piece.size) or "", SAMPLE_RATE, PIECE_S, PIECE_SEARCH_S)
    decoder.add(noise(stretches))
    decoder.finish()
    return np.cumsum(lengths).tolist()


def decoded(answers) -> tuple[list[int], list[int]]:
    """The tokens, and every token handed to the prediction network."""
    fed: list[int] = []
    left = [list(frame) for frame in answers]

    def joint(t, _):
        return left[t].pop(0) if len(left[t]) > 1 else left[t][0]

    tokens = tdt_greedy(len(answers), joint, lambda token, state: (fed.append(token), state), None)
    return tokens, fed


class Scripted:
    """A model that writes `script` then ends the text, whatever it is asked; it records what it was fed. Where the
    tokens it was fed stop following the script it answers -1."""

    def __init__(self, script: list[int]):
        self.script, self.seen, self.calls = [*script, 0], [], []
        self.next = self.script[0]

    def feed(self, tokens):
        self.calls.append(list(tokens))
        picks = []
        for token in tokens:
            self.seen.append(token)
            n = len(self.seen)
            picks.append(self.script[n] if n < len(self.script) and self.seen == self.script[:n] else -1)
        return picks

    def checkpoint(self):
        return list(self.seen)

    def rollback(self, saved, fed):
        self.seen = saved


def looked_up(source, script, limit) -> dict:
    model = Scripted(script)
    tokens = lookup_decode(model, source, {0}, limit)
    return {"source": source, "script": script, "limit": limit, "tokens": tokens, "calls": model.calls}


def golden() -> dict:
    tdt = [(answers, *decoded(answers)) for answers in SPOKEN]
    return {
        "pieces": [{"stretches": [list(s) for s in r], "ends": cuts(r)} for r in RECORDINGS],
        "tdt": [
            {"answers": answers, "tokens": tokens, "fed": fed, "text": detokenize(tokens, VOCAB)}
            for answers, tokens, fed in tdt
        ],
        "lookup": [looked_up(*case) for case in CLEANED],
        "vocab": {str(token): piece for token, piece in VOCAB.items()},
    }


if __name__ == "__main__":
    GOLDEN.write_text(json.dumps(golden(), indent=1) + "\n")
