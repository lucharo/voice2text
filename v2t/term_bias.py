"""The user's dictionary words, favoured while the speech model decodes.

Parakeet's joint model returns its 64 likeliest tokens at each step. From any step where a
dictionary term could start, `TermBias.look` searches those candidates for the cheapest way to
spell the whole term, and `coreml.tdt_greedy` writes it in place of the model's own words when
the score given up (the best logit less the term's, summed over its tokens) is within `LIMIT`.
A term that cannot be finished changes nothing: a plain bonus on each token turned "and" into
"an", the start of "Anthropic", and the errors on clean speech rose by half.

Pure Python, no numpy or Core ML. Matching ignores case; the text gets the model's own spelling
of the term, so a `heard => written` line can still fix its capitals. The search follows
FluidAudio's decode-time vocabulary (Apache-2.0, FluidInference/FluidAudio#1246), except that
FluidAudio commits to each boosted token.
"""

from __future__ import annotations

import heapq
import itertools
import re
import unicodedata
from typing import Callable, Iterable

MARK = "\u2581"  # a word's start in a piece; FluidAudio's vocabulary file writes a space
# The most a term's tokens may give up against the model's own choices, in logits. Measured by
# utils/asr_grid/dictionary_bias.py (22 Dec 2026) with a 326-term dictionary: at 4.5 terms right
# rose from 62.0% to 81.0% on 91 dictations, and public clips without the terms kept their words;
# at 6 it began to write terms over "uh, uh, uh", and at 8 into silence.
LIMIT = 4.5
MIN_LETTERS = 3  # shorter terms match too much ordinary speech
BUDGET = 60  # model steps one search may take

Found = tuple[tuple[int, int, int], ...]  # (token, its frame, the frame after) for each token


def fold(text: str) -> str:
    return unicodedata.normalize("NFC", text.lower())


def piece_form(term: str) -> str:
    """"Steve Jobs" -> "▁steve▁jobs", as the model's pieces spell it."""
    return "".join(MARK + word for word in fold(term).split())


def usable(term: str) -> bool:
    return len(re.sub(r"\W", "", term)) >= MIN_LETTERS


class TermBias:
    """Dictionary terms as paths through the model's vocabulary (`vocab`, id -> piece)."""

    def __init__(self, terms: Iterable[str], vocab: dict[int, str], limit: float = LIMIT):
        self.limit = limit
        self.text = {
            i: fold(p).replace(" ", MARK)
            for i, p in vocab.items()
            if not (p.startswith("<") and p.endswith(">"))
        }
        self.ids: dict[str, list[int]] = {}
        for i, piece in self.text.items():
            self.ids.setdefault(piece, []).append(i)
        self.terms = {piece_form(t) for t in terms if usable(t)}
        self._unfinished: dict[str, list[str]] = {}  # each start of a term -> the terms it starts
        for term in self.terms:
            for end in range(len(term)):
                self._unfinished.setdefault(term[:end], []).append(term)
        self._nexts: dict[str, dict[int, str]] = {}

    def __bool__(self) -> bool:
        return bool(self.terms)

    def nexts(self, done: str) -> dict[int, str]:
        """Token id -> the text so far with it, for every piece that takes `done` nearer a term."""
        if done not in self._nexts:
            self._nexts[done] = {
                i: term[:end]
                for term in self._unfinished.get(done, ())
                for end in range(len(done) + 1, len(term) + 1)
                if term[len(done) : end] != MARK
                for i in self.ids.get(term[len(done) : end], ())
            }
        return self._nexts[done]

    def _ends_word(self, token: int) -> bool:
        return not self.text.get(token, MARK)[:1].isalnum()

    def look(
        self, joint: Callable, predict: Callable, frames: int, blank: int, max_symbols: int,
        t: int, emitted: int, out, state, reply: tuple,
    ) -> tuple[Found, object, object] | None:
        """The cheapest whole term starting at frame `t`, with the decoder's output and state
        after it, or None. `reply` is the joint's answer at `t`, which the caller already has."""
        order = itertools.count()
        heap: list = [(0.0, next(order), "", t, emitted, out, state, ())]
        for _ in range(BUDGET):
            if not heap:
                return None
            cost, _, done, t, emitted, out, state, found = heapq.heappop(heap)
            if t >= frames:
                if done in self.terms:
                    return found, out, state
                continue
            token, duration, ids, logits = reply if not done else joint(t, out)
            if done in self.terms and token != blank and self._ends_word(token):
                return found, out, state
            if done and token == blank:
                heapq.heappush(
                    heap, (cost, next(order), done, t + max(1, duration), 0, out, state, found)
                )
            nexts, top = self.nexts(done), max(logits)
            for i, logit in zip(ids, logits):
                total = cost + top - logit
                if i not in nexts or total > self.limit:
                    continue
                ahead = 1 if duration == 0 and emitted + 1 >= max_symbols else duration
                after, moved = predict(i, state)
                heapq.heappush(
                    heap,
                    (total, next(order), nexts[i], t + ahead, 0 if ahead else emitted + 1,
                     after, moved, found + ((i, t, t + ahead),)),
                )
        return None
