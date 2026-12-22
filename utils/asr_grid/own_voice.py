"""Score speech models on the maintainer's own dictations, against the text Wispr Flow stored.

Maintainer-only. Every public set is someone else reading short sentences aloud; this one is his
voice, his names and his dictation lengths. Audio and text stay owner-only under
~/.v2t/eval/own-voice on his own Macs; only totals leave it.

    python own_voice.py clips                                     # list the recordings in raw/
    python grid.py run --system S --set own-voice                 # each model transcribes them
    python own_voice.py score                                     # every model, paired with the default

A phone decodes a dictation in pieces while it is recorded, not whole. For that case, `pieces` cuts
the clips as the iPhone app does, `grid.py run --set own-voice-pieces` transcribes them, and
`score --pieces` joins each dictation's texts and scores them.

Wispr Flow is itself a speech model, and none of those scored here. Where it misheard him, a model that
heard him right is counted wrong, so read the order and the gaps between models, not the levels.
"""

from __future__ import annotations

import argparse
import json
import re
import sys
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).parent))
sys.path.insert(0, str(Path(__file__).resolve().parents[2]))
import grid  # noqa: E402
from grid import DEFAULT, SAMPLE_RATE  # noqa: E402

HOME = Path.home() / ".v2t/eval/own-voice"
SET = "own-voice"
PIECES = f"{SET}-pieces"
# ios/Packages/V2TKeyboardCore/Sources/V2TPieces, in samples: a cut near each 12 s, within 2.9 s, in the
# middle of the quietest 0.1 s, and a last piece padded to 0.5 s
PIECE, PIECE_SEARCH, QUIET, SHORTEST_TAIL = 192_000, 46_400, 1_600, 8_000
MIN_WORDS = 5  # fewer in Wispr's text is a test or a slip of the key
RESAMPLES = 10_000


# --- clips --------------------------------------------------------------------


def write_private(path: Path, rows: list[dict]) -> None:
    grid.private_dir(path.parent)
    path.touch(0o600)
    path.write_text("".join(json.dumps(r, ensure_ascii=False) + "\n" for r in rows))


def clips() -> None:
    """clips.jsonl from raw/wispr.jsonl (rows of Wispr's History table) and raw/wispr/<id>.wav, and
    the grid's set file, which carries no text."""
    rows, dropped = [], 0
    for r in grid.read_jsonl(HOME / "raw/wispr.jsonl"):
        text, wav = r.get("asrText") or "", HOME / f"raw/wispr/{r['id']}.wav"
        if r.get("status") == "dismissed" or len(text.split()) < MIN_WORDS or not wav.exists():
            dropped += 1
            continue
        rows.append({"id": r["id"], "duration_s": round(grid._duration(wav), 3), "lang": "en", "text": text})
    write_private(HOME / "clips.jsonl", rows)
    grid.private_dir(grid.GRID)
    write_private(grid.SETS / f"{SET}.jsonl", [
        {**r, "path": str(HOME / f"raw/wispr/{r['id']}.wav"), "text": None} for r in rows
    ])
    print(f"{len(rows)} dictations, {sum(r['duration_s'] for r in rows) / 60:.1f} min; "
          f"dropped {dropped}: cancelled, near-empty or without audio")


def cut_point(audio: np.ndarray) -> int | None:
    """Where the app's PieceCutter cuts `audio`, or None when it is short enough to be the last piece.

    The same sums in the same order, in double precision, and its rule that a later window must be clearly
    quieter. `v2t.backends.PieceDecoder`, the Mac's cutter, settles near ties differently."""
    if len(audio) < PIECE + PIECE_SEARCH:
        return None
    lo = PIECE - PIECE_SEARCH
    power = audio[lo : lo + 2 * PIECE_SEARCH].astype(np.float64) ** 2
    steps = np.concatenate([power[:QUIET], power[QUIET:] - power[:-QUIET]])
    sums = np.cumsum(steps)[QUIET - 1 :].tolist()
    best, at = sums[0], 0
    for n, total in enumerate(sums):
        if total < best - 1e-9 * max(1, best):
            best, at = total, n
    return lo + at + QUIET // 2


def cut_pieces(audio: np.ndarray) -> list[np.ndarray]:
    out = []
    while cut := cut_point(audio):
        out.append(audio[:cut])
        audio = audio[cut:]
    if out:
        audio = np.pad(audio, (0, max(0, SHORTEST_TAIL - len(audio))))
    return [*out, audio]


def pieces() -> None:
    import soundfile as sf

    folder, rows = grid.private_dir(HOME / "pieces"), []
    for r in grid.read_jsonl(grid.SETS / f"{SET}.jsonl"):
        for n, piece in enumerate(cut_pieces(grid.load_audio(r["path"]))):
            path = folder / f"{r['id']}_{n:03}.wav"
            sf.write(str(path), piece, SAMPLE_RATE, subtype="PCM_16")
            rows.append({**r, "id": path.stem, "path": str(path), "duration_s": round(len(piece) / SAMPLE_RATE, 3)})
    write_private(grid.SETS / f"{PIECES}.jsonl", rows)
    print(f"{len(rows)} pieces, the longest {max(r['duration_s'] for r in rows):.1f} s")


# --- texts --------------------------------------------------------------------


def results(system: str, of: str = SET) -> dict[str, str]:
    texts = {r["id"]: grid.final_text(system, r) or "" for r in grid.read_jsonl(grid.RESULTS / of / f"{system}.jsonl")}
    if of == SET:
        return texts
    joined: dict[str, list[str]] = {}
    lost = set()
    for r in grid.read_jsonl(grid.SETS / f"{of}.jsonl"):
        clip = r["id"].rsplit("_", 1)[0]
        if r["id"] not in texts:
            lost.add(clip)
        joined.setdefault(clip, []).append(texts.get(r["id"], "").strip())
    return {clip: " ".join(filter(None, parts)) for clip, parts in joined.items() if clip not in lost}


def systems(of: str = SET) -> list[str]:
    folder = grid.RESULTS / of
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


def score(extra: list[Path], as_json: bool = False, of: str = SET) -> list[dict]:
    refs = grid.read_jsonl(HOME / "clips.jsonl")
    if not refs:
        raise SystemExit("no clips yet: run `own_voice.py clips` first")
    _, rules = dictionary()
    terms = dictionary_terms()
    cells = {s: results(s, of) for s in systems(of)}
    for path in extra:  # another worker's setup: JSONL rows of {"id", "text"}
        cells[path.stem] = {r["id"]: r["text"] for r in grid.read_jsonl(path)}
    need = {r["id"] for r in refs}
    for s in [s for s, rows in cells.items() if need - set(rows)]:
        print(f"left out: {s} is missing {len(need - set(cells.pop(s)))} of {len(need)} clips", file=sys.stderr)
    if DEFAULT not in cells:
        raise SystemExit(f"{DEFAULT} has not run on every clip, and every model is compared with it")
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
        print(table(rows))
    return rows


def table(rows: list[dict]) -> str:
    r0 = rows[0]
    lines = [
        f"{r0['clips']} dictations against Wispr Flow's stored text, {r0['words']} words, {r0['term_uses']} uses of "
        f"dictionary terms. Each text is scored after his dictionary replacements. In brackets: the change from {DEFAULT} "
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


def main(argv: list[str]) -> int:
    p = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    sub = p.add_subparsers(dest="command", required=True)
    sub.add_parser("clips")
    sub.add_parser("pieces")
    s = sub.add_parser("score")
    s.add_argument("--with", dest="extra", type=Path, action="append", default=[],
                   help="also score a JSONL file of {id, text} rows, named by its file name")
    s.add_argument("--pieces", action="store_true", help="score the texts of the pieces, joined")
    s.add_argument("--json", action="store_true")
    a = p.parse_args(argv)
    if a.command == "score":
        score(a.extra, a.json, PIECES if a.pieces else SET)
    else:
        {"clips": clips, "pieces": pieces}[a.command]()
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
