"""What v2t's Python makes of a few made-up inputs, for the Swift engine's tests to match (V2TCoreTests).

    uv run --no-project --python 3.12 --with 'numpy<2.4' --with loguru python engine/golden.py

writes Tests/V2TCoreTests/golden.json; tests/test_swift_engine.py fails when it no longer says what Python does.
"""

from __future__ import annotations

import io
import json
import sys
from pathlib import Path
from unittest import mock

import numpy as np

HERE = Path(__file__).resolve().parent
GOLDEN = HERE / "Tests/V2TCoreTests/golden.json"
sys.path.insert(0, str(HERE.parent))

from v2t.backends import OllamaCleanup, PieceDecoder, _ChunkedCleanup, lookup_decode  # noqa: E402
from v2t.coreml import BLANK, PIECE_S, PIECE_SEARCH_S, SAMPLE_RATE, detokenize, tdt_greedy  # noqa: E402
from v2t.term_bias import TermBias  # noqa: E402

# (samples, loudest value) stretches of noise, 0 for digital silence
RECORDINGS = [
    [(80_000, 3000)],
    [(239_999, 3000)],  # one sample short of a cut
    [(240_000, 3000)],
    [(200_000, 3000), (2_000, 4), (100_000, 3000)],
    [(150_000, 3000), (5_000, 0), (40_000, 3000), (5_000, 0), (100_000, 3000)],  # the first of two silences
    [(236_000, 3000), (3_000, 0), (1_000, 3000)],  # a last piece of a fifth of a second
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
SAID = "um can we can we meet at noon to go over the uh budget for claude code"
LONG = " ".join(["So the plan is to ship it on Friday and tell everyone about it."] * 12)  # two chunks
# (dictation, mode, dictionary, the model's (reply, was it still writing at its limit) for each chunk)
DICTATED = [
    (SAID, "casual", ["Claude Code"], [(" Can we meet at noon to go over the budget for Claude Code?\n", False)]),
    (SAID, "casual", [], [("We should meet at noon to go over the budget for Claude Code, please.", False)]),  # other words
    (SAID, "strict", [], [("Can we meet at noon to go over the budget for Claude Code?", False)]),
    (SAID, "strict", [], [("Yes.", False)]),  # an answer, not a cleanup
    (SAID, "casual", [], [("  ", False)]),
    (SAID, "casual", [], [("Can we meet at noon to go over the budget for", True)]),
    (LONG, "strict", [], [("The plan the plan the plan", True), (LONG[: len(LONG) // 4].replace("So the", "The") + "\n", False)]),
    ("i think we should i think we could push it", "casual", [], [("I think we could push it.", False)]),  # few words, all said
    ("open cloud code now", "casual", ["Claude Code"], [("Open Claude Code now.", False)]),  # misheard
    ("", "casual", [], []),
]
# (chunk, mode, dictionary), as Ollama is asked for them
ASKED = [
    (SAID, "casual", ["Claude Code"]),
    ("El caf\u00e9 est\u00e1 fr\u00edo.", "strict", []),
    ("\u6211\u4eec\u3000\u4e0b\u5468\u4e94\u3000\u4e0b\u5348\u4e09\u70b9\u5f00\u4f1a", "casual", []),  # few words to a space-counter
]
# A vocabulary for the dictionary's words, starting words with a space as FluidAudio's file does; "" is the blank.
PIECES = [" cl", "awed", "aude", " and", " an", "th", "ropic", " code", "s", " kat", " cat", " sat", " uh", " ab",
          " cloud", " Caf", "e\u0301", "\u00e9", " ", "kat", "<unk>", " c", "+", "3", "x"]
CLAUDE = [{" cl": 9, " and": 1}, {"awed": 9, "aude": 7}, {" code": 9}]
KAT = {" cat": 9, " kat": 8}
AFTER_AUDE = {"": 9, "after": {"aude": {" code": 9}, "awed": {" cat": 9}}}
# (each frame's logit by piece, or by the piece before it; dictionary; most logits given up; whether a token stays on
# its frame instead of taking one)
FAVOURED = [
    (CLAUDE, [], 4.5, False),
    (CLAUDE, ["Claude"], 4.5, False),
    (CLAUDE, ["Claude Code", "Claude"], 4.5, False),
    ([{" cloud": 9, " cl": 6}, {"": 9, "after": {" cl": {"awed": 9, "aude": 6}}}], ["Claude"], 6, False),  # exactly 3 + 3
    ([{" cloud": 9, " cl": 6}, {"": 9, "after": {" cl": {"awed": 9, "aude": 6}}}], ["Claude"], 5.9, False),
    ([{" and": 9, " an": 8}, {" cl": 9, "th": 8.5}, {"awed": 9, "aude": 1}], ["Anthropic"], 4.5, False),  # cannot be finished
    ([KAT, {"s": 9}], ["Kat"], 4.5, False),  # inside a longer word
    ([KAT, {" sat": 9}], ["Kat"], 4.5, False),
    ([KAT, {"<unk>": 9}], ["Kat"], 4.5, False),  # a token that spells nothing ends the word
    ([KAT, {"s": 9, "<unk>": 8}], ["Kat<unk>"], 4.5, False),  # nor can a term be spelled with one
    ([KAT, {"3": 9}], ["Kat"], 4.5, False),
    ([{" cl": 9}, {"": 9, " and": 1}, {"awed": 9, "aude": 7}], ["Claude"], 4.5, False),  # silence inside, ends with the audio
    ([{" cl": 9}, *[{"": 9}] * 50, {"awed": 9, "aude": 7}], ["Claude"], 4.5, False),
    ([{" cl": 9}, *[{"": 9}] * 70, {"awed": 9, "aude": 7}], ["Claude"], 4.5, False),  # further than one search goes
    ([*CLAUDE[:2], AFTER_AUDE], [], 4.5, False),
    ([*CLAUDE[:2], AFTER_AUDE], ["Claude"], 4.5, False),  # goes on from the term as written
    ([KAT, {"": 9}], ["Kat"], 4.5, True),  # written once, though it would fit again and again
    ([KAT, *CLAUDE[:2]], ["Kat", "Claude"], 4.5, False),
    ([{" and": 9, "after": {"": {" uh": 9}, " uh": KAT}}, {"": 9}], ["Kat"], 4.5, True),  # the frame's third token is its last
    # a term's own third token on a frame moves it on, so " sat" is never heard
    ([{"": 9, "after": {"": {" cl": 9}, " cl": {"awed": 9, "aude": 7}, "aude": {" code": 9}, " code": {" sat": 9}}}, {"": 9}],
     ["Claude Code"], 4.5, True),
    # ...but silence inside the term starts the count again, so here it is
    ([{"": 9, "after": {"": {" cl": 9}, " cl": {"awed": 9, "aude": 7}}},
      {"": 9, "after": {"aude": {" code": 9}, " code": {" sat": 9}}}, {"": 9}], ["Claude Code"], 4.5, True),
    ([{" and": 9, " ab": 8}], ["AB"], 4.5, False),  # too short to favour
    ([{" and": 9, " c": 8}, {"+": 9}, {"+": 9}], ["C++"], 4.5, False),
    ([{" and": 9, " c": 8}, {"3": 9}, {"x": 9}], ["C3x"], 4.5, False),
    ([{" cat": 9, " Caf": 8}, {"s": 9, "\u00e9": 8}], ["Cafe\u0301"], 4.5, False),  # an accent written the other way
    ([{" cat": 9, " Caf": 8}, {"s": 9, "e\u0301": 8}], ["CAF\u00c9"], 4.5, False),
    ([{" cat": 9, " ": 8}, {"s": 9, "kat": 8}], ["Kat"], 4.5, False),  # a bare space starts no term
    ([{" cl": 9, " kat": 8.5}, {"s": 9, "aude": 7}, {"": 9}], ["Claude", "Kats"], 4.5, False),  # the cheaper of two
    # both give up 3; the one found first is written
    ([{" uh": 9, " kat": 8, " cat": 7}, {"th": 9, "3": 8, "s": 7}, {"": 9}], ["Cat3", "Kats"], 4.5, False),
]
VOCAB = {4: "\u2581go", 5: "\u2581Hel", 6: "lo", 7: ",", 8: "\u2581wor", 9: "ld"}


def noise(stretches) -> np.ndarray:
    """Repeatable noise, made the same way in CoreTests.swift."""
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


def cleaned(text, mode, vocabulary, replies) -> dict:
    class Replying(_ChunkedCleanup):
        def _generate(self, chunk, mode):
            chunks.append(chunk)
            reply, limited = replies[len(chunks) - 1]
            return reply, None, limited

    chunks: list[str] = []
    model = Replying()
    model.vocabulary = tuple(vocabulary)
    clean, _, _ = model.cleanup(text, mode)
    return {
        "text": text, "mode": mode, "vocabulary": vocabulary, "chunks": chunks,
        "replies": [{"text": reply, "limited": limited} for reply, limited in replies],
        "clean": clean, "stats": model.last_stats,
    }


def asked(chunk, mode, vocabulary) -> dict:
    """The JSON sent to Ollama, but for `stream`: Swift takes the answer whole."""
    model = OllamaCleanup("a-model")
    model.vocabulary = tuple(vocabulary)
    with mock.patch("urllib.request.urlopen", return_value=io.BytesIO(b'{"done": true}')) as sent:
        model._generate(chunk, mode)
    request = json.loads(sent.call_args.args[0].data)
    del request["stream"]
    return {"chunk": chunk, "mode": mode, "vocabulary": vocabulary, "request": json.dumps(request)}


def favoured(frames, terms, limit, stays) -> dict:
    """What is written, and the frames the model was asked about in turn."""
    asked: list[int] = []

    def joint(t, before):
        asked.append(t)
        frame = frames[t].get("after", {}).get(before, frames[t])
        scores = {PIECES.index(piece) if piece else BLANK: score for piece, score in frame.items() if piece != "after"}
        ids = sorted(scores, key=lambda i: -scores[i])
        return ids[0], 0 if stays and ids[0] != BLANK else 1, ids, [scores[i] for i in ids]

    def predict(token, _):
        piece = "" if token == BLANK else PIECES[token]
        return piece, piece

    vocab = dict(enumerate(PIECES))
    tokens = tdt_greedy(len(frames), joint, predict, "", max_symbols=3, bias=TermBias(terms, vocab, limit))
    return {
        "frames": [{"scores": {k: v for k, v in f.items() if k != "after"}, "after": f.get("after", {})} for f in frames],
        "terms": terms, "limit": limit, "stays": stays, "tokens": tokens, "text": detokenize(tokens, vocab), "asked": asked,
    }


def golden() -> dict:
    tdt = [(answers, *decoded(answers)) for answers in SPOKEN]
    return {
        "pieces": [{"stretches": [list(s) for s in r], "ends": cuts(r)} for r in RECORDINGS],
        "tdt": [
            {"answers": answers, "tokens": tokens, "fed": fed, "text": detokenize(tokens, VOCAB)}
            for answers, tokens, fed in tdt
        ],
        "favoured": [favoured(*case) for case in FAVOURED],
        "pieces_favoured": PIECES,
        "lookup": [looked_up(*case) for case in CLEANED],
        "cleanup": [cleaned(*case) for case in DICTATED],
        "ollama": [asked(*case) for case in ASKED],
        "vocab": {str(token): piece for token, piece in VOCAB.items()},
    }


def lines(value) -> str:
    """A list with one case a line."""
    return "[\n" + ",\n".join(json.dumps(case) for case in value) + "\n]" if isinstance(value, list) else json.dumps(value)


if __name__ == "__main__":
    GOLDEN.write_text("{\n" + ",\n".join(f'"{name}": {lines(value)}' for name, value in golden().items()) + "\n}\n")
