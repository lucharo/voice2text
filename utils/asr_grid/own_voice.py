"""Score speech models on the maintainer's own dictations, against the text Wispr Flow stored.

Maintainer-only. Every public set is someone else reading short sentences aloud; this one is his
voice, his names and his dictation lengths. Audio and text stay owner-only under
~/.v2t/eval/own-voice on his own Macs; only totals leave it.

    python own_voice.py clips                                     # list the recordings in raw/
    python grid.py run --system S --set own-voice                 # each model transcribes them
    python own_voice.py score                                     # every model, paired with the default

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
from grid import DEFAULT  # noqa: E402

HOME = Path.home() / ".v2t/eval/own-voice"
SET = "own-voice"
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


# --- texts --------------------------------------------------------------------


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


def score(extra: list[Path], as_json: bool = False) -> list[dict]:
    refs = grid.read_jsonl(HOME / "clips.jsonl")
    if not refs:
        raise SystemExit("no clips yet: run `own_voice.py clips` first")
    _, rules = dictionary()
    terms = dictionary_terms()
    cells = {s: results(s) for s in systems()}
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
    s = sub.add_parser("score")
    s.add_argument("--with", dest="extra", type=Path, action="append", default=[],
                   help="also score a JSONL file of {id, text} rows, named by its file name")
    s.add_argument("--json", action="store_true")
    a = p.parse_args(argv)
    if a.command == "score":
        score(a.extra, a.json)
    else:
        clips()
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
