"""Can the speech model be made to favour the user's dictionary words while it decodes?

Maintainer-only, not packaged. Parakeet v3's Core ML joint returns its 64 likeliest tokens at
each step (`top_k_ids`, `top_k_logits`). A bonus on the tokens that
continue a dictionary term can turn a near miss into the term, with no new model. The matching
rules follow FluidAudio's `NemotronVocabularyBias` and `TdtVocabularyBias` (Apache-2.0,
PRs #1246 and #1257): compare on piece text without case, open a term only with a piece of two
letters or more, never boost blank.

    python dictionary_bias.py probe --clips C.jsonl --dictionary D.txt     # the cheap test first
    python dictionary_bias.py run --clips C.jsonl --dictionary D.txt --boosts 0,flat:4.5,whole:4.5
    python dictionary_bias.py run --set ls-clean --dictionary D.txt --terms T.txt --boosts 0,whole:4.5

`probe` takes each dictionary term the model missed and searches for the smallest bonus that
would have let the greedy decoder spell it, from the 64 candidates alone. `run` compares
`flat:<bonus>` on each token with `whole:<limit>`, v2t's own rule (v2t/term_bias.py). A clips
file has one JSON object a line: `id`, `wav`, `said` (the reference text). Only totals are
printed; the per-clip texts go to --out, owner-only.
"""

from __future__ import annotations

import argparse
import heapq
import itertools
import json
import os
import random
import re
import sys
import time
from collections import Counter
from pathlib import Path

import numpy as np

HERE = Path(__file__).resolve().parent
sys.path[:0] = [str(HERE), str(HERE.parents[1])]

from v2t.term_bias import MARK, TermBias, fold, piece_form, usable  # noqa: E402


def letters(piece: str) -> int:
    return len(piece.replace(MARK, ""))


class Pieces:
    """The model's vocabulary, looked up by folded piece text."""

    def __init__(self, vocab: dict[int, str]):
        shipped = TermBias((), vocab)
        self.text, self.ids = shipped.text, shipped.ids
        if not any(p.startswith(MARK) for p in self.text.values()):
            raise ValueError("no piece starts a word: the vocabulary marks word starts some other way")

    def continuing(self, form: str, offset: int) -> dict[int, int]:
        """Token id -> new offset, for every piece that continues `form` from `offset`."""
        out = {}
        for end in range(offset + 1, len(form) + 1):
            piece = form[offset:end]
            if piece != MARK:
                out.update(dict.fromkeys(self.ids.get(piece, ()), end))
        return out


class Bias:
    """The tokens worth a bonus given what has been written so far."""

    def __init__(self, terms: list[str], pieces: Pieces, boost: float):
        self.pieces, self.boost = pieces, boost
        self.forms = sorted({piece_form(t) for t in terms if usable(t)})
        self.longest = max(map(len, self.forms), default=0)
        self.prefixes: dict[str, list[str]] = {}
        for form in self.forms:
            for end in range(1, len(form)):
                self.prefixes.setdefault(form[:end], []).append(form)
        # a new word can start at any step, so opening a term takes two letters or more
        self.fresh = {
            i for form in self.forms for i in pieces.continuing(form, 0) if letters(pieces.text[i]) >= 2
        }
        self.reset()

    def reset(self) -> None:
        self.tail = ""
        self._ids: set[int] | None = None

    def observe(self, token: int) -> None:
        self.tail = (self.tail + self.pieces.text.get(token, ""))[-self.longest :] if self.longest else ""
        self._ids = None

    def ids(self) -> set[int]:
        if self._ids is None:
            self._ids = set(self.fresh)
            for start in range(len(self.tail)):
                prefix = self.tail[start:]
                for form in self.prefixes.get(prefix, ()):
                    self._ids.update(self.pieces.continuing(form, len(prefix)))
        return self._ids

    def pick(self, token: int, top_ids: np.ndarray, top_logits: np.ndarray, blank: int) -> int:
        """The token to write: the model's own, or a boosted candidate that beats it."""
        boosted = self.ids()
        if not boosted:
            return token
        best, best_score = token, None
        scores = dict(zip(top_ids.tolist(), top_logits.tolist()))
        if token not in scores:
            return token
        best_score = scores[token] + (self.boost if token != blank and token in boosted else 0.0)
        for i, logit in scores.items():
            if i in boosted and i != blank and logit + self.boost > best_score:
                best, best_score = i, logit + self.boost
        return best


class Decoder:
    """v2t's CoreMLParakeet with its loop opened up: encode once, decode many ways."""

    def __init__(self):
        from v2t.coreml import BLANK, DECODER_STATE, MAX_SYMBOLS, CoreMLParakeet, model_folder

        self.blank, self.max_symbols = BLANK, MAX_SYMBOLS
        self.zeros = np.zeros(DECODER_STATE, np.float32)
        self.m = CoreMLParakeet(model_folder())
        self.vocab = self.m.vocab
        self.pieces = Pieces(self.vocab)

    def windows(self, audio: np.ndarray) -> list[tuple[np.ndarray, int]]:
        """Each piece's encoder frames, cut where v2t cuts the audio."""
        from v2t.coreml import WINDOW

        m, found = self.m, []

        def encode(pcm: np.ndarray) -> str:
            m._release_held()
            x = np.zeros((1, WINDOW), np.float32)
            x[0, : pcm.size] = pcm
            mel = m._predict(m.pre, {"audio_signal": x, "audio_length": np.array([pcm.size], np.int32)})
            n = mel["mel_length"].astype(np.int32)
            model, width = m._encoder_for(int(n.reshape(-1)[0]))
            frames = mel["mel"] if width is None else mel["mel"][:, :, :width]
            enc = m._predict(model, {"mel": frames, "mel_length": n})
            found.append((np.array(enc["encoder"]), int(enc["encoder_length"].reshape(-1)[0])))
            return ""

        pieces = m.pieces()
        pieces.decode = encode
        pieces.add(audio)
        pieces.finish()
        return found

    def joint(self, frames: np.ndarray, t: int, out) -> tuple[int, int, np.ndarray, np.ndarray]:
        j = self.m._predict(self.m.joint, {"encoder_step": frames[:, :, t : t + 1], "decoder_step": out})
        return (
            int(j["token_id"].reshape(-1)[0]),
            int(j["duration"].reshape(-1)[0]),
            j["top_k_ids"].reshape(-1),
            j["top_k_logits"].reshape(-1),
        )

    def predict(self, token: int, state):
        o = self.m._predict(
            self.m.dec,
            {
                "targets": np.array([[token]], np.int32),
                "target_length": np.array([1], np.int32),
                "h_in": state[0],
                "c_in": state[1],
            },
        )
        return o["decoder"], (o["h_out"], o["c_out"])

    def greedy(
        self, frames: np.ndarray, length: int, bias: Bias | None = None, memo: dict | None = None
    ) -> list[tuple[int, int, int]]:
        """v2t's tdt_greedy with a flat bonus on each token; (token, frame it was written at,
        frame after) each. `memo` holds this window's model calls, so another arm only pays
        where it differs."""
        memo = {} if memo is None else memo
        if bias:
            bias.reset()
        path: tuple[int, ...] = ()  # the tokens so far, which fix the decoder's state

        def step(key, call, *args):
            if key not in memo:
                memo[key] = call(*args)
            return memo[key]

        out, state = step(path, self.predict, self.blank, (self.zeros, self.zeros))
        written, t, emitted = [], 0, 0
        while t < length:
            token, duration, ids, logits = step((path, t), self.joint, frames, t, out)
            if bias:
                token = bias.pick(token, ids, logits, self.blank)
            if token != self.blank:
                path += (token,)
                out, state = step(path, self.predict, token, state)
                emitted += 1
                if bias:
                    bias.observe(token)
            if duration == 0 and (token == self.blank or emitted >= self.max_symbols):
                duration = 1
            if duration > 0:
                emitted = 0
            if token != self.blank:
                written.append((token, t, t + duration))
            t += duration
        self.m._release_held()
        return written

    def shipped(self, frames: np.ndarray, length: int, bias: TermBias | None, memo: dict) -> list[int]:
        """The tokens v2t itself writes: its tdt_greedy, over model calls kept in `memo` by the
        tokens before them, which fix the decoder's state."""
        from v2t.coreml import tdt_greedy

        def joint(t, out):
            path, step = out
            if (path, t) not in memo:
                memo[path, t] = self.joint(frames, t, step)
                token, duration, ids, logits = memo[path, t]
                memo[path, t] = token, duration, ids.tolist(), logits.tolist()
            return memo[path, t]

        def predict(token, state):
            path = (*state[0], token)
            if path not in memo:
                memo[path] = self.predict(token, state[1])
            step, after = memo[path]
            return (path, step), (path, after)

        tokens = tdt_greedy(length, joint, predict, ((), (self.zeros, self.zeros)), bias=bias)
        self.m._release_held()
        return tokens

    def text(self, windows: list[list[int]]) -> str:
        from v2t.coreml import detokenize

        return " ".join(filter(None, (detokenize(tokens, self.vocab) for tokens in windows)))

    def least_boost(self, frames, length, written, first: int, last: int, term: str, budget: int = 800):
        """The smallest bonus with which greedy decoding spells `term` in place of
        written[first:last], and the worst rank it needs; (None, None) when some token of the
        term is outside the 64 candidates wherever the search could reach."""
        form = piece_form(term)
        end = min(length, (written[last][1] if last < len(written) else length) + 2)
        out, state = self.predict(self.blank, (self.zeros, self.zeros))
        heap, order = [], itertools.count()
        for i in range(last + 1):
            t = written[i - 1][2] if i else 0
            if i >= first:
                heapq.heappush(heap, (0.0, next(order), 0, t, 0, 0, out, state))
            if i < last:
                out, state = self.predict(written[i][0], state)
        seen = set()
        while heap and budget:
            need, _, rank, t, offset, emitted, out, state = heapq.heappop(heap)
            if offset == len(form):
                return need, rank
            if t >= end:
                continue
            budget -= 1
            token, duration, ids, logits = self.joint(frames, t, out)
            top = float(logits.max())
            if token == self.blank:
                heapq.heappush(
                    heap, (need, next(order), rank, t + max(1, duration), offset, 0, out, state)
                )
            nexts = self.pieces.continuing(form, offset)
            ranked = np.argsort(-logits)
            for r, k in enumerate(ranked.tolist()):
                i = int(ids[k])
                if i not in nexts:
                    continue
                key = (t, offset, i, round(need, 3))
                if key in seen:
                    continue
                seen.add(key)
                o, s = self.predict(i, state)
                n = emitted + 1
                step = 1 if duration == 0 and n >= self.max_symbols else duration
                gap = max(need, top - float(logits[k]))
                heapq.heappush(
                    heap,
                    (gap, next(order), max(rank, r + 1), t + step, nexts[i], 0 if step else n, o, s),
                )
        self.m._release_held()
        return None, None


# --- text ---------------------------------------------------------------------

WORD = re.compile(r"[\w'’.+#/&-]*\w[+#]*")


def plain(word: str) -> str:
    return re.sub(r"[^\w+#]", "", fold(word))


def spoken_words(text: str) -> list[tuple[str, str]]:
    return [(plain(w), w) for w in WORD.findall(text or "") if plain(w)]


def find_term(words: list[str], term: list[str]) -> list[int]:
    n = len(term)
    return [i for i in range(len(words) - n + 1) if words[i : i + n] == term]


def dictionary(path: Path) -> tuple[list[str], list[tuple[str, str]]]:
    terms, replacements = [], []
    for line in path.read_text().splitlines():
        line = line.strip()
        if line and not line.startswith("#"):
            heard, arrow, written = line.partition("=>")
            if arrow:
                replacements.append((heard.strip(), written.strip()))
            else:
                terms.append(line)
    return terms, replacements


def occurrences(text: str, terms: list[str]) -> list[tuple[int, str]]:
    """(word index, term) for each dictionary term in the text, the longest at each place."""
    words = [w for w, _ in spoken_words(text)]
    taken, found = set(), []
    for term in sorted(terms, key=lambda t: -len(t.split())):
        want = [w for w, _ in spoken_words(term)]
        for i in find_term(words, want) if want else []:
            if not taken.intersection(range(i, i + len(want))):
                taken.update(range(i, i + len(want)))
                found.append((i, term))
    return sorted(found)


def align(ref: list[str], hyp: list[str]) -> list[int]:
    """For each reference word boundary 0..len(ref), the hypothesis boundary it aligns to."""
    n, m = len(ref), len(hyp)
    d = np.zeros((n + 1, m + 1), np.int32)
    d[:, 0], d[0, :] = np.arange(n + 1), np.arange(m + 1)
    for i in range(1, n + 1):
        for j in range(1, m + 1):
            d[i, j] = min(d[i - 1, j] + 1, d[i, j - 1] + 1, d[i - 1, j - 1] + (ref[i - 1] != hyp[j - 1]))
    at, i, j = [0] * (n + 1), n, m
    at[n] = m
    while i:
        if j and d[i, j] == d[i - 1, j - 1] + (ref[i - 1] != hyp[j - 1]):
            i, j = i - 1, j - 1
            at[i] = j
        elif d[i, j] == d[i - 1, j] + 1:
            i -= 1
            at[i] = j
        else:
            j -= 1
    return at


def recall(said: str, heard: str, terms: list[str]) -> tuple[Counter, Counter, Counter, Counter]:
    """Per term: times said, times right ignoring case, times right exactly, times added."""
    want = Counter(t for _, t in occurrences(said, terms))
    got = Counter(t for _, t in occurrences(heard, terms))
    exact = Counter(
        {t: len(re.findall(rf"(?<!\w){re.escape(t)}(?!\w)", heard)) for t in want}
    )
    right = Counter({t: min(n, got[t]) for t, n in want.items()})
    return want, right, Counter({t: min(right[t], exact[t]) for t in want}), got - want


# --- commands -----------------------------------------------------------------


def load_clips(args) -> list[dict]:
    from grid import SETS, read_jsonl

    if args.set:
        return [
            {"id": c["id"], "wav": c["path"], "said": c["text"], "lang": c["lang"]}
            for c in read_jsonl(SETS / f"{args.set}.jsonl")
        ]
    root = Path(args.clips).parent
    return [{"lang": "en", **c, "wav": str(root / c["wav"])} for c in read_jsonl(Path(args.clips))]


def load_audio(path: str) -> np.ndarray:
    import soundfile as sf

    audio, rate = sf.read(path, dtype="float32", always_2d=True)
    assert rate == 16000, f"{path}: {rate} Hz"
    return audio.mean(axis=1)


def write_private(path: Path, rows: list[dict]) -> None:
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    os.fchmod(fd, 0o600)  # a file already there keeps its own mode
    with os.fdopen(fd, "w") as f:
        f.writelines(json.dumps(r, ensure_ascii=False) + "\n" for r in rows)


def probe(args, clips: list[dict], terms: list[str]) -> None:
    dec, rows, said, right = Decoder(), [], 0, 0
    control: list[float | None] = []  # the same search on terms the model already gets: needs 0
    for clip in clips:
        found = occurrences(clip["said"], terms)
        if not found:
            continue
        windows = dec.windows(load_audio(clip["wav"]))
        decoded = [dec.greedy(f, n) for f, n in windows]
        # the hypothesis' words, each with its window and token span
        hyp, spans = [], []
        for w, written in enumerate(decoded):
            starts = [i for i, x in enumerate(written) if dec.pieces.text.get(x[0], "").startswith(MARK)]
            for a, b in zip(starts, [*starts[1:], len(written)]):
                word = plain("".join(dec.pieces.text.get(x[0], "") for x in written[a:b]).replace(MARK, " "))
                if word:
                    hyp.append(word)
                    spans.append((w, a, b))
        ref = [w for w, _ in spoken_words(clip["said"])]
        at = align(ref, hyp)
        for i, term in found:
            size = len(spoken_words(term))
            said += 1
            a, b = at[i], at[i + size]
            if hyp[a:b] == ref[i : i + size]:
                right += 1
                w, first = spans[a][:2]
                last = spans[b - 1][2] if spans[b - 1][0] == w else len(decoded[w])
                control.append(dec.least_boost(*windows[w], decoded[w], first, last, term)[0])
                continue
            near = spans[min(a, len(spans) - 1)] if spans else None
            if near is None:
                rows.append({"id": clip["id"], "term": term, "heard": "", "need": None, "rank": None})
                continue
            # a split word ("test flight") aligns only in part, so look from two words
            # before to one word after
            w = near[0]
            around = [s for s in spans[max(0, a - 2) : b + 1] if s[0] == w]
            first, last = around[0][1], around[-1][2]
            need, rank = dec.least_boost(*windows[w], decoded[w], first, last, term)
            rows.append(
                {"id": clip["id"], "term": term, "heard": " ".join(hyp[a:b]), "need": need, "rank": rank}
            )
    write_private(Path(args.out), rows)
    print(f"control: {sum(n == 0 for n in control)} of {len(control)} terms already right need no bonus")
    needs = [r["need"] for r in rows if r["need"] is not None]
    print(f"terms said {said}, right {right} ({right / max(1, said):.1%}), missed {len(rows)}")
    print(f"every token of the missed term among the 64: {len(needs)} of {len(rows)}")
    for bonus in (1.5, 3, 4.5, 6, 8, 10):
        print(f"  reachable with a bonus of {bonus}: {sum(n < bonus for n in needs)}")
    kinds = {r["term"] for r in rows}
    print(f"distinct missed terms {len(kinds)}, reachable {len({r['term'] for r in rows if r['need'] is not None})}")


def run(args, clips: list[dict], terms: list[str], replacements: list[tuple[str, str]]) -> None:
    from grid import edits, normalise
    from v2t import config

    dec = Decoder()
    loaded = Path(args.terms).read_text().splitlines() if args.terms else terms
    boosts = args.boosts.split(",")
    arms: dict[str, Bias | TermBias | None] = {}
    for b in boosts:
        kind, _, size = b.partition(":")
        arms[b] = (
            None if b == "0"
            else Bias(loaded, dec.pieces, float(size)) if kind == "flat"
            else TermBias(loaded, dec.vocab, float(size))
        )
    print(f"{len(clips)} clips, {len({piece_form(t) for t in loaded if usable(t)})} terms loaded")

    def decode(arm, window, memo) -> list[int]:
        if isinstance(arm, Bias):  # its own loop, and calls kept in another form than v2t's
            return [token for token, _, _ in dec.greedy(*window, arm, memo if args.time else None)]
        return dec.shipped(*window, arm, memo)

    rows, calls, spent = [], Counter(), Counter()
    for clip in clips:
        windows = dec.windows(load_audio(clip["wav"]))
        memos = [{} for _ in windows]
        texts = {}
        for b, arm in arms.items():
            if args.time:  # every arm pays for its own model calls
                memos = [{} for _ in windows]
            began = time.perf_counter()
            texts[b] = dec.text([decode(arm, w, memo) for w, memo in zip(windows, memos)])
            spent[b] += time.perf_counter() - began
            calls[b] += sum(map(len, memos))
        rows.append({"id": clip["id"], "lang": clip["lang"], "said": clip["said"], "texts": texts})
    write_private(Path(args.out), rows)

    def fixed(text: str) -> str:
        return config.apply_replacements(config.join_spelled_acronyms(text), replacements)

    if args.time:
        for b in boosts:
            print(f"decode {b}: {spent[b] / len(clips) * 1000:.0f} ms a clip, {calls[b] / calls['0']:.2f}x the model calls")
    errors: dict[str, list[tuple[int, int]]] = {}
    for b in boosts:
        errors[b] = []
        changed, said, right, exact, right_fixed, added = 0, 0, 0, 0, 0, 0
        for r in rows:
            text, ref = r["texts"][b], normalise(r["said"], r["lang"])
            errors[b].append((edits(ref, normalise(text, r["lang"]), r["lang"]), len(ref)))
            changed += text != r["texts"][boosts[0]]
            want, ok, cased, extra = recall(r["said"], text, terms)
            said, right, exact = said + want.total(), right + ok.total(), exact + cased.total()
            added += extra.total()
            right_fixed += recall(r["said"], fixed(text), terms)[1].total()
        wer = sum(e for e, _ in errors[b]) / sum(n for _, n in errors[b])
        line = f"bonus {b:>9}: WER {wer:.2%}, {changed} clips changed, {added} terms added unsaid"
        if said:
            line += f", terms right {right}/{said} = {right / said:.1%} (exact case {exact / said:.1%}, after replacements {right_fixed / said:.1%})"
        if b != boosts[0]:
            rng, base = random.Random(0), errors[boosts[0]]
            diffs = []
            for _ in range(2000):
                pick = rng.choices(range(len(base)), k=len(base))
                n = sum(base[i][1] for i in pick)
                diffs.append(sum(errors[b][i][0] - base[i][0] for i in pick) / n)
            diffs.sort()
            line += f", WER change {(sum(e for e, _ in errors[b]) - sum(e for e, _ in base)) / sum(n for _, n in base):+.2%} ({diffs[50]:+.2%} to {diffs[1949]:+.2%})"
        print(line, flush=True)


def main() -> None:
    p = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    p.add_argument("command", choices=("probe", "run"))
    source = p.add_mutually_exclusive_group(required=True)
    source.add_argument("--clips", help="JSON lines: id, wav (relative to the file), said")
    source.add_argument("--set", help="a grid set, such as ls-clean")
    p.add_argument("--dictionary", required=True, type=Path)
    p.add_argument("--terms", help="the terms to load, one a line (default: the whole dictionary)")
    p.add_argument(
        "--boosts", default="0,flat:4.5,whole:4.5",
        help="0 (none), flat:<bonus a token>, whole:<most a whole term may cost>; 0 comes first",
    )
    p.add_argument("--time", action="store_true", help="time each arm on its own model calls")
    p.add_argument("--out", required=True, help="per-clip results, owner-only")
    p.add_argument("--limit", type=int)
    args = p.parse_args()
    bare, replacements = dictionary(args.dictionary)
    terms = sorted({t for t in [*bare, *(w for _, w in replacements)] if usable(t) and t.isascii()})
    clips = load_clips(args)[: args.limit]
    if args.command == "probe":
        probe(args, clips, terms)
    else:
        run(args, clips, terms, replacements)


if __name__ == "__main__":
    main()
