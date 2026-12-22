"""Score speech models on the maintainer's own dictations, against transcripts he corrected.

Maintainer-only. Every public set is someone else reading short sentences aloud; this one is his
voice, his names and his dictation lengths. Audio and text stay owner-only under
~/.v2t/eval/own-voice on his own Macs; only totals leave it.

    python own_voice.py clips       # pick clips from raw/, split them in two halves, set their order
    python own_voice.py manifest    # on another Mac, after copying the folder there: the grid's set file
    python grid.py run --system S --set own-voice                 # each model transcribes them
    python own_voice.py times       # when each word was said, for the page (mlx-whisper)
    python own_voice.py drafts      # one draft per clip, voted by model families
    python own_voice_page.py        # the page he corrects them on
    python own_voice.py score       # every model against his corrections, paired with the default
    python own_voice.py score --locked --why "..."                # a final comparison, on the other half

The halves were set before any score existed (`split` in clips.jsonl). `tune` may be looked at and
tuned on. `locked` is for final comparisons only: each use is written to locked-uses.jsonl.

A draft must not favour a model being scored. Each model family has one vote on every stretch where
the texts differ, all of them see the same dictionary replacements first, and every difference is
marked with the other readings, unnamed, so he settles it by ear.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import random
import re
import sys
import time
from collections import Counter
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).parent))
sys.path.insert(0, str(Path(__file__).resolve().parents[2]))
import grid  # noqa: E402
import own_voice_page as page  # noqa: E402
from grid import DEFAULT  # noqa: E402
from own_voice_page import FIRST, HOME, write_jsonl  # noqa: E402

SET = "own-voice"
LONG_S = 90  # a longer clip is cut...
CUT_S = 60  # ...at its quietest moment within CUT_SEARCH_S of here: his time goes on more clips
CUT_SEARCH_S = 10
MIN_WORDS = 5  # fewer in Wispr's text is a test or a slip of the key
MIN_SPEECH_S = 1.5
FIRST_LOCKED = 10  # how many of the page's FIRST clips are from the locked half
RESAMPLES = 10_000
SEED = 20261222

# One vote per model family, by its strongest member here. Wispr Flow's stored text votes too
# where a clip has one: it is not scored, so it can only break ties between those that are.
VOTERS = {
    "parakeet": DEFAULT,
    "nemotron": "nemotron-unified-int8",
    "cohere": "cohere-transcribe-2",
    "whisper": "whisper-turbo",
    "qwen": "qwen3-asr-1.7b-8bit",
}


# --- clips --------------------------------------------------------------------


def frame_db(audio: np.ndarray, frame: int = 480) -> np.ndarray:
    frames = audio[: len(audio) // frame * frame].reshape(-1, frame)
    return 10 * np.log10((frames**2).mean(axis=1) + 1e-12)


def speech_s(audio: np.ndarray) -> float:
    """Seconds within 25 dB of the clip's loud parts (and above -55 dBFS)."""
    db = frame_db(audio)
    return float((db > max(np.percentile(db, 95) - 25, -55)).sum() * 480 / grid.SAMPLE_RATE) if len(db) else 0.0


def cut_point(audio: np.ndarray) -> int:
    """The middle of the quietest 300 ms within CUT_SEARCH_S of CUT_S."""
    db = frame_db(audio)
    per_s = grid.SAMPLE_RATE / 480
    lo, hi = int((CUT_S - CUT_SEARCH_S) * per_s), int((CUT_S + CUT_SEARCH_S) * per_s)
    level = np.convolve(db, np.ones(10) / 10, mode="valid")[lo:hi]
    return (lo + int(level.argmin()) + 5) * 480


def split_halves(clips: list[dict]) -> dict[str, str]:
    """id -> `tune` or `locked`: neighbours in (day, length) go one to each half, by a seeded coin."""
    rng = random.Random(SEED)
    ranked = sorted(clips, key=lambda c: (c["recorded_at"][:10], c["duration_s"], c["id"]))
    halves = {}
    for i in range(0, len(ranked), 2):
        names = ["tune", "locked"]
        rng.shuffle(names)
        halves.update({c["id"]: name for c, name in zip(ranked[i : i + 2], names)})
    return halves


def reading_order(clips: list[dict], halves: dict[str, str], terms: list[str]) -> list[str]:
    """Clip ids in the order he sees them: first FIRST clips spread evenly over lengths up to a
    minute, FIRST_LOCKED of them locked, then the clips whose stored text has a dictionary word (few do, and
    their score needs them), then the rest shuffled."""
    rng = random.Random(SEED)
    first: list[str] = []
    for half, n in (("tune", FIRST - FIRST_LOCKED), ("locked", FIRST_LOCKED)):
        pool = sorted((c for c in clips if halves[c["id"]] == half and c["duration_s"] <= CUT_S),
                      key=lambda c: (c["duration_s"], c["id"]))
        n = min(n, len(pool))
        first += [pool[int((i + 0.5) * len(pool) / n)]["id"] for i in range(n)]
    rest = sorted(c["id"] for c in clips if c["id"] not in first)
    rng.shuffle(first)
    rng.shuffle(rest)
    stored = {c["id"]: c["wispr"] or "" for c in clips}
    rest.sort(key=lambda cid: not term_hits(stored[cid], stored[cid], terms)[1])
    return first + rest


def clips() -> None:
    import soundfile as sf

    out = HOME / "clips.jsonl"
    if out.exists():
        raise SystemExit(f"{out} exists: the split is fixed once made; move it away to start again")
    meta = {r["id"]: r for r in grid.read_jsonl(HOME / "raw/wispr.jsonl")}
    audio_dir = grid.private_dir(HOME / "audio")
    kept, dropped = [], Counter()
    for wav in sorted((HOME / "raw").glob("*/*.wav")):
        m = meta.get(wav.stem, {})
        audio = grid.load_audio(str(wav))
        wispr = m.get("asrText")
        if m.get("status") == "dismissed":
            dropped["cancelled"] += 1
            continue
        if speech_s(audio) < MIN_SPEECH_S or (m and len((wispr or "").split()) < MIN_WORDS):
            dropped["silent or near-empty"] += 1
            continue
        cid, cut = wav.stem, len(audio) > LONG_S * grid.SAMPLE_RATE
        if cut:
            cid, audio = f"{cid}-a", audio[: cut_point(audio)]
        path = audio_dir / f"{cid}.wav"
        sf.write(str(path), audio, grid.SAMPLE_RATE, subtype="PCM_16")
        path.chmod(0o600)
        kept.append({
            "id": cid, "path": f"audio/{path.name}", "duration_s": round(len(audio) / grid.SAMPLE_RATE, 3),
            "lang": "en", "source": wav.parent.name, "recorded_at": m.get("timestamp") or wav.stem,
            "cut": cut,
            # the stored text covers the whole recording, so it is no reading of a cut one
            "wispr": None if cut else wispr,
        })
    halves = split_halves(kept)
    place = {cid: i for i, cid in enumerate(reading_order(kept, halves, dictionary_terms()))}
    rows = sorted(({**c, "split": halves[c["id"]], "order": place[c["id"]]} for c in kept), key=lambda c: c["order"])
    write_jsonl(out, rows)
    manifest(rows)
    for name in ("tune", "locked"):
        part = [c for c in rows if c["split"] == name]
        print(f"{name}: {len(part)} clips, {sum(c['duration_s'] for c in part) / 60:.1f} min")
    print(f"first {FIRST}: {sum(c['duration_s'] for c in rows[:FIRST]) / 60:.1f} min; "
          f"cut to about a minute: {sum(c['cut'] for c in rows)}; dropped: {dict(dropped)}")


def manifest(rows: list[dict] | None = None) -> None:
    """The grid's own set file, with no text in it: `grid.py run --set own-voice` reads this."""
    rows = rows or grid.read_jsonl(HOME / "clips.jsonl")
    grid.private_dir(grid.GRID)
    grid.private_dir(grid.SETS)
    write_jsonl(grid.SETS / f"{SET}.jsonl", [
        {"id": c["id"], "path": str(HOME / c["path"]), "duration_s": c["duration_s"], "lang": c["lang"], "text": None}
        for c in rows
    ])


# --- drafts -------------------------------------------------------------------


def key(word: str) -> str:
    """A word as the vote compares it: no case, no punctuation around it."""
    return re.sub(r"^\W+|\W+$", "", word.lower().replace("’", "'"))


def tokens(text: str) -> list[str]:
    """Words with their punctuation; a lone dash or full stop joins the word before it."""
    out: list[str] = []
    for word in text.split():
        if key(word) or not out:
            out.append(word)
        else:
            out[-1] += f" {word}"
    return [w for w in out if key(w)]


def slots(skeleton: list[str], other: list[str]) -> list[list[str]]:
    """`other`'s words against each place of `skeleton`: gap, word, gap, word, ..., gap."""
    from kaldialign import align

    out: list[list[str]] = [[] for _ in range(2 * len(skeleton) + 1)]
    words = iter(other)
    at = 0
    for a, b in align([key(w) for w in skeleton], [key(w) for w in other], "\0"):
        if a != "\0":
            at += 1
            if b != "\0":
                out[2 * at - 1].append(next(words))
        else:
            out[2 * at].append(next(words))
    return out


def distance(a: str, b: str) -> int:
    from kaldialign import edit_distance

    return edit_distance([key(w) for w in a.split()], [key(w) for w in b.split()])["total"]


def same(text: str) -> str:
    """Two readings are one when the scorer cannot tell them apart ("three" and "3", "web hook"
    and "webhook")."""
    return "".join(grid.normalise(text, "en"))


def elect(readings: dict[str, str], order: list[str], terms: list[str]) -> tuple[str, list[str]]:
    """(the winning reading, the others by votes). Most votes wins; a tie goes to the reading
    closest to all the others, then to `order`. Of two spellings the scorer calls one, the
    dictionary's is shown."""
    votes = Counter(same(t) for t in readings.values())
    shown: dict[str, str] = {}
    for name in sorted(order, key=lambda n: not term_hits(readings[n], readings[n], terms)[1]):
        shown.setdefault(same(readings[name]), readings[name])
    apart = {k: sum(distance(t, o) for o in readings.values()) for k, t in shown.items()}
    ranked = sorted(shown, key=lambda k: (-votes[k], apart[k], list(shown).index(k)))
    return shown[ranked[0]], [shown[k] for k in ranked[1:]]


def draft(texts: dict[str, str], votes: list[str], terms: list[str] = ()) -> list[dict]:
    """The draft as parts: {"t": words} where every text agrees, and {"t", "alts", "split"} where
    they differ. `votes` elect the words; the other texts only add readings. `split` is false when
    a single voter stands alone against the rest."""
    words = {name: tokens(t) for name, t in texts.items()}
    # the base for the alignment and the punctuation: the voter closest to the other voters
    base = min(votes, key=lambda v: (sum(distance(" ".join(words[v]), " ".join(words[o])) for o in votes), votes.index(v)))
    places = {name: slots(words[base], w) for name, w in words.items()}
    order = sorted(votes, key=lambda v: (v != base, votes.index(v)))
    n = 2 * len(words[base]) + 1
    differs = [len({tuple(key(w) for w in places[name][i]) for name in texts}) > 1 for i in range(n)]
    parts: list[dict] = []
    i = 0
    while i < n:
        if not differs[i]:
            if places[base][i]:
                parts.append({"t": " ".join(places[base][i])})
            i += 1
            continue
        j = i + 1  # one stretch: differing places, across a gap nobody filled
        while j < n and (differs[j] or (j + 1 < n and differs[j + 1] and not places[base][j])):
            j += 1
        readings = {name: " ".join(w for place in places[name][i:j] for w in place) for name in texts}
        i = j
        best, others = elect({v: readings[v] for v in votes}, order, terms)
        known = {same(best), *(same(t) for t in others)}
        for text in readings.values():  # texts without a vote
            if same(text) not in known:
                known.add(same(text))
                others.append(text)
        if not others:
            if best:
                parts.append({"t": best})
            continue
        against = sum(same(readings[v]) != same(best) for v in votes)
        parts.append({"t": best, "alts": others, "split": against > 1})
    return parts


def results(system: str) -> dict[str, str]:
    rows = grid.read_jsonl(grid.RESULTS / SET / f"{system}.jsonl")
    return {r["id"]: grid.final_text(system, r) or "" for r in rows}


def systems() -> list[str]:
    folder = grid.RESULTS / SET
    return sorted(p.stem for p in folder.glob("*.jsonl") if p.stem in grid.SYSTEMS)


def dictionary() -> tuple[list[str], list[tuple[str, str]]]:
    """(terms, replacements) from the copy of dictionary.txt kept beside the clips."""
    terms, rules = [], []
    for line in (HOME / "dictionary.txt").read_text().splitlines():
        line = line.strip()
        heard, arrow, written = (s.strip() for s in line.partition("=>"))
        if line.startswith("#") or not line:
            continue
        if not arrow:
            terms.append(line)
        elif heard and written:
            rules.append((heard, written))
    return terms, rules


def as_pasted(text: str, rules: list[tuple[str, str]]) -> str:
    """The text after v2t's own last steps: spelled-out acronyms joined, then his replacements."""
    from v2t.config import apply_replacements, join_spelled_acronyms

    return apply_replacements(join_spelled_acronyms(text), rules)


def dictionary_terms() -> list[str]:
    names, rules = dictionary()
    return [*names, *(written for _, written in rules)]


def drafts() -> None:
    clip_rows = grid.read_jsonl(HOME / "clips.jsonl")
    ids = {c["id"] for c in clip_rows}
    cells = {s: results(s) for s in systems()}
    short = {s: len(ids - set(rows)) for s, rows in cells.items() if ids - set(rows)}
    missing = [s for s in VOTERS.values() if s not in cells]
    if missing or short:
        raise SystemExit(f"run these first: {missing}; clips missing: {short}")
    _, rules = dictionary()
    terms = dictionary_terms()
    times = {r["id"]: r["words"] for r in grid.read_jsonl(HOME / "times.jsonl")}
    out, marks, splits, words = [], 0, 0, 0
    for c in clip_rows:
        texts = {s: rows[c["id"]] for s, rows in cells.items()}
        votes = list(VOTERS.values())
        if c["wispr"]:
            texts["wispr"] = c["wispr"]
            votes = ["wispr", *votes]  # first, so ties and spelling go to a text nobody scores
        parts = draft({s: as_pasted(t, rules) for s, t in texts.items()}, votes, terms)
        stamp(parts, times.get(c["id"], []))
        marks += sum("alts" in p for p in parts)
        splits += sum(p.get("split", False) for p in parts)
        words += sum(len(p["t"].split()) for p in parts)
        out.append({"id": c["id"], "parts": parts})
    write_jsonl(HOME / "drafts.jsonl", out)
    print(f"{len(out)} drafts, {words} words, {marks} places marked, {splits} of them real splits; "
          f"voters {list(VOTERS.values())} and Wispr's stored text")


def stamp(parts: list[dict], timed: list[list]) -> None:
    """Give each part the second it starts at (`s`), from words timed by another pass."""
    from kaldialign import align

    if not timed:
        return
    flat = [(i, key(w)) for i, p in enumerate(parts) for w in tokens(p["t"])]
    clock = iter(timed)
    at = iter(flat)
    last = 0.0
    for a, b in align([w for _, w in flat], [key(t[0]) for t in timed], "\0"):
        start = next(clock)[1] if b != "\0" else None
        if start is not None:
            last = start
        if a != "\0":
            i, _ = next(at)
            parts[i].setdefault("s", round(last, 2))
    for i, p in enumerate(parts):
        p.setdefault("s", parts[i - 1]["s"] if i else 0.0)


def times() -> None:
    """When each word was said, from Whisper's alignment: the page plays from the word he taps."""
    import mlx_whisper

    out = HOME / "times.jsonl"
    rows = grid.read_jsonl(out)
    done = {r["id"] for r in rows}
    for c in grid.read_jsonl(HOME / "clips.jsonl"):
        if c["id"] in done:
            continue
        r = mlx_whisper.transcribe(
            grid.load_audio(str(HOME / c["path"])), path_or_hf_repo=grid.SYSTEMS["whisper-turbo"][1],
            language=c["lang"], word_timestamps=True, condition_on_previous_text=False,
        )
        words = [[w["word"].strip(), round(float(w["start"]), 2)] for s in r["segments"] for w in s["words"]]
        rows.append({"id": c["id"], "words": [w for w in words if key(w[0])]})
        write_jsonl(out, rows)
        grid.release_cache()
    print(f"{len(rows)} clips timed")


# --- corrections --------------------------------------------------------------


def references(split: str) -> list[dict]:
    return page.references(HOME, grid.read_jsonl(HOME / "clips.jsonl"), page.latest(HOME), split)


# --- scores -------------------------------------------------------------------


def term_pattern(term: str) -> re.Pattern:
    return re.compile(rf"(?<!\w){re.escape(term)}(?!\w)", re.IGNORECASE)


def term_hits(reference: str, text: str, terms: list[str]) -> tuple[int, int, int]:
    """(uses right, uses said, uses written but not said) of dictionary terms.

    A use is right when the term is spelled as in the dictionary, ignoring case. The longest term
    is counted first and its words are used up, so "Claude Code" is not also a "Claude"."""
    right = said = extra = 0
    for term in sorted({t.lower() for t in terms}, key=lambda t: (-len(t), t)):
        pattern = term_pattern(term)
        reference, in_ref = pattern.subn("\0", reference)
        text, in_text = pattern.subn("\0", text)
        said += in_ref
        right += min(in_ref, in_text)
        extra += max(0, in_text - in_ref)
    return right, said, extra


def score_texts(refs: list[dict], texts: dict[str, str], terms: list[str]) -> dict[str, np.ndarray]:
    """Per clip: word errors, reference words, dictionary uses right and said, extra uses, no edit."""
    rows = []
    for r in refs:
        ref = grid.normalise(r["text"], r["lang"])
        wrong = grid.edits(ref, grid.normalise(texts[r["id"]], r["lang"]), r["lang"])
        rows.append((wrong, len(ref), *term_hits(r["text"], texts[r["id"]], terms), wrong == 0))
    columns = ("errors", "words", "terms_right", "terms_said", "terms_extra", "no_edit")
    return dict(zip(columns, np.array(rows, dtype=float).reshape(-1, len(columns)).T))


def score(split: str, extra: list[Path], as_json: bool = False) -> list[dict]:
    refs = references(split)
    if not refs:
        raise SystemExit(f"no corrected clips in the {split} half yet")
    _, rules = dictionary()
    terms = dictionary_terms()
    cells = {s: results(s) for s in systems()}
    for path in extra:  # another worker's setup: JSONL rows of {"id", "text"}
        cells[path.stem] = {r["id"]: r["text"] for r in grid.read_jsonl(path)}
    need = {r["id"] for r in refs}
    for s in [s for s, rows in cells.items() if need - set(rows)]:
        print(f"left out: {s} is missing {len(need - set(cells.pop(s)))} of {len(need)} clips", file=sys.stderr)
    if DEFAULT not in cells:
        raise SystemExit(f"{DEFAULT} has not run on every corrected clip, and every model is compared with it")
    # as he would see them: each model's text after his own dictionary replacements
    by = {s: score_texts(refs, {k: as_pasted(rows[k], rules) for k in need}, terms) for s, rows in cells.items()}
    raw = {s: score_texts(refs, rows, terms) for s, rows in cells.items()}
    base = by[DEFAULT]
    ones = np.ones(len(refs))
    rows = []
    for s, m in by.items():
        rows.append({
            "system": s, "clips": len(refs), "words": int(m["words"].sum()), "term_uses": int(m["terms_said"].sum()),
            "wer": m["errors"].sum() / m["words"].sum(),
            "wer_raw": raw[s]["errors"].sum() / m["words"].sum(),
            "wer_vs_default": grid.paired(m["errors"], base["errors"], m["words"], RESAMPLES),
            "terms": m["terms_right"].sum() / max(1, m["terms_said"].sum()),
            "terms_raw": raw[s]["terms_right"].sum() / max(1, m["terms_said"].sum()),
            "terms_vs_default": grid.paired(m["terms_right"], base["terms_right"], m["terms_said"], RESAMPLES),
            "terms_extra": int(m["terms_extra"].sum()),
            "no_edit": m["no_edit"].mean(),
            "no_edit_vs_default": grid.paired(m["no_edit"], base["no_edit"], ones, RESAMPLES),
        })
    rows.sort(key=lambda r: r["wer"])
    if as_json:
        print(json.dumps(rows, indent=1))
    else:
        print(table(rows, split))
    return rows


def table(rows: list[dict], split: str) -> str:
    r0 = rows[0]
    lines = [
        f"{r0['clips']} corrected dictations ({split} half), {r0['words']} words, {r0['term_uses']} uses of dictionary "
        f"terms. Each text is scored after his dictionary replacements. In brackets: the change from {DEFAULT} "
        "in points on the same clips, with its 95% interval.",
        "",
        "| system | words wrong | vs default | terms right | vs default | terms not said | no word to fix | vs default |",
        "|---|--:|--:|--:|--:|--:|--:|--:|",
    ]
    for r in rows:
        own = r["system"] == DEFAULT
        cells = [r["system"] + (" (default)" if own else "")]
        for name in ("wer", "terms", "no_edit"):
            cells += [f"{100 * r[name]:.1f}%", "–" if own else grid.points(r[f"{name}_vs_default"])]
            if name == "terms":
                cells.append(str(r["terms_extra"]))
        lines.append("| " + " | ".join(cells) + " |")
    return "\n".join(lines)


def note_locked_use(why: str, extra: list[Path]) -> None:
    grid.private_dir(HOME)
    path = HOME / "locked-uses.jsonl"
    page.append(path, {
        "at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), "why": why, "with": [str(p) for p in extra],
        "clips": hashlib.sha256("".join(r["id"] for r in references("locked")).encode()).hexdigest()[:12],
    })


def main(argv: list[str]) -> int:
    p = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = p.add_subparsers(dest="command", required=True)
    for name in ("clips", "manifest", "times", "drafts"):
        sub.add_parser(name)
    s = sub.add_parser("score")
    s.add_argument("--locked", action="store_true", help="score the locked half: final comparisons only, and logged")
    s.add_argument("--why", help="with --locked: the comparison this settles")
    s.add_argument("--with", dest="extra", type=Path, action="append", default=[],
                   help="also score a JSONL file of {id, text} rows, named by its file name")
    s.add_argument("--json", action="store_true")
    a = p.parse_args(argv)
    if a.command == "score":
        if a.locked:
            if not a.why:
                p.error("--locked needs --why: the half stays useful only while its uses are few and written down")
            note_locked_use(a.why, a.extra)
        score("locked" if a.locked else "tune", a.extra, a.json)
    else:
        {"clips": clips, "manifest": manifest, "times": times, "drafts": drafts}[a.command]()
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
