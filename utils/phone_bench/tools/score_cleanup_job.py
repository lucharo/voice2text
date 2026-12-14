#!/usr/bin/env python3
"""Score the #343 iPhone jobs written by coreml_cleanup_job.py and run by run_coreml_cleanup.sh.

    tools/score_cleanup_job.py --jobs <jobs dir> --results <results dir>

Every chunk gets the app's guards (phone_to_bench.guarded: a capped, empty or out-of-bounds answer keeps
the words as heard; the rest are held to the spoken words, with the user's dictionary), then each dictation
is scored as the #122 comparison scored Apple's model: seconds per dictation (the sum of its chunks), words
changed against what was heard, word differences against the reference (Wispr Flow's text of the same
dictation, from <jobs>/refs.jsonl), punctuation and capitals F1 (cleanup_eval), fillers and repeats left.
Speed comparisons are paired by dictation and run in the same job (abba blocks), so the ratio holds under
the phone's state at the time. Writes <results>/summary.json and prints the tables.
"""
import argparse
import collections
import json
import math
import statistics
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parents[1]
REPO = HERE.parents[1]
sys.path[:0] = [str(REPO), str(REPO / "utils/asr_grid"), str(HERE)]
import cleanup_eval as ce  # noqa: E402
import grid  # noqa: E402
import phone_common as pc  # noqa: E402
from phone_to_bench import guarded  # noqa: E402
from v2t import config  # noqa: E402


def pct(xs, q):
    """The median for q = 0.5, else the nearest-rank percentile, as the cleanup benchmark reports them."""
    if not xs:
        return None
    if q == 0.5:
        return statistics.median(xs)
    return sorted(xs)[max(math.ceil(q * len(xs)) - 1, 0)]


def word_edits(a: str, b: str) -> tuple[int, int]:
    na, nb = grid.normalise(a, "en"), grid.normalise(b, "en")
    return grid.edits(na, nb), len(na)


def arm_rows(results: Path, job: dict, arm: str) -> tuple[dict, list[dict]]:
    rows = pc.read_rows(results / job["name"] / f"{job['name']}.{arm}.jsonl")
    return {r["id"]: r for r in rows if r.get("event") == "clean"}, rows


def done(rows: dict) -> dict:
    """The dictations the arm cleaned without an error: a row the runner wrote after the arm threw has no chunks,
    and a chunk that failed or did not fit the context keeps its words with an error, in near-zero time. Those
    count in the text scores (as the app keeps them) but not in timings or speed comparisons."""
    return {i: r for i, r in rows.items() if r.get("chunk_in") and not r.get("errors")}


def secs(r: dict) -> float:
    return sum(r.get("chunk_s") or [r.get("s", 0.0)])


def score_arm(rows: dict, inputs: dict, refs: dict, vocab, replacements) -> dict:
    """Text scores over every dictation the arm has a row for. One that failed outright keeps the words as
    heard, as the app does; it counts in `failed` and is left out of the timings."""
    c = collections.Counter()
    chg = [0, 0]
    ref_err = [0, 0, 0]  # edits, reference words, dictations with a reference
    stats = collections.Counter()
    for iid, r in rows.items():
        raw = " ".join(inputs[iid]["chunks"])
        stats["errors"] += len(r.get("errors") or [])
        ins = r.get("chunk_in")
        if ins:
            hyp, st = guarded(ins, r.get("chunk_out") or [], r.get("chunk_limited") or [False] * len(ins), vocab)
            stats.update(st)
        else:
            hyp = raw
            stats["failed"] += 1
        hyp = config.apply_replacements(hyp, replacements)
        c += ce.leftovers(raw, hyp)
        e, n = word_edits(raw, hyp)
        chg[0] += e
        chg[1] += n
        if iid in refs:
            c += ce.compare(refs[iid], hyp)
            e, n = word_edits(refs[iid], hyp)
            ref_err[0] += e
            ref_err[1] += n
            ref_err[2] += 1
    s = {k: (round(v, 2) if isinstance(v, float) else v) for k, v in ce.summary(c).items()}
    if not ref_err[2]:  # punctuation, capitals and digits are measured against the reference
        s.update({k: None for k in ("punct_f1", "comma_f1", "stop_f1", "question_f1", "cap_f1", "digits")})
    stats["failed"] += 0  # present when nothing failed
    t = [secs(r) for r in done(rows).values()]
    s.update(n=len(rows), s_p50=pct(t, 0.5), s_p90=pct(t, 0.9),
             words_changed_pct=round(100 * chg[0] / max(chg[1], 1), 2),
             vs_ref_wer=round(100 * ref_err[0] / ref_err[1], 2) if ref_err[1] else None, ref_n=ref_err[2], **stats)
    return s


def run_facts(rows: list[dict]) -> dict:
    """First load (the first launch's, which includes the Neural Engine's compile) and memory."""
    loads = [r for r in rows if r.get("event") == "load"]
    clean = [r for r in rows if r.get("event") == "clean"]
    return {"first_load_s": loads[0]["s"] if loads else None, "later_loads_s": [round(r["s"], 2) for r in loads[1:]],
            "load_mb": loads[0].get("mb") if loads else None, "peak_mb": max((r.get("mb", 0) for r in clean), default=None),
            "min_avail_mb": min((r.get("avail_mb", 1e9) for r in clean), default=None),
            "thermal": dict(collections.Counter(r.get("thermal") for r in clean)),
            "charging": dict(collections.Counter(r.get("charging") for r in clean))}


def paired(a: dict, b: dict) -> dict:
    """b against a on the dictations both finished: median of b/a, and how many b ran faster."""
    a, b = done(a), done(b)
    ids = sorted(set(a) & set(b))
    ratios = [secs(b[i]) / secs(a[i]) for i in ids if secs(a[i]) > 0]
    return {"n": len(ids), "ratio_p50": round(statistics.median(ratios), 3) if ratios else None,
            "faster": sum(secs(b[i]) < secs(a[i]) for i in ids)}


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--jobs", type=Path, required=True)
    ap.add_argument("--results", type=Path, required=True)
    a = ap.parse_args(argv)
    vocab, replacements = config.read_dictionary()
    refs = {r["id"]: r["ref"] for r in map(json.loads, (a.jobs / "refs.jsonl").read_text().splitlines())} \
        if (a.jobs / "refs.jsonl").exists() else {}
    out: dict = {}
    for stage in ("main", "levers", "background"):
        jp = a.jobs / stage / "job.json"
        if not jp.exists() or not (a.results / json.loads(jp.read_text())["name"]).exists():
            continue
        job = json.loads(jp.read_text())
        inputs = {r["id"]: r for r in map(json.loads, (a.jobs / stage / job["inputs"]).read_text().splitlines())}
        arms = {arm["id"]: arm_rows(a.results, job, arm["id"]) for arm in job["arms"]}
        st = out[stage] = {"arms": {}}
        for arm, (rows, allrows) in arms.items():
            st["arms"][arm] = {**score_arm(rows, inputs, refs, vocab, replacements), **run_facts(allrows)}
            if stage == "background":
                fg = [secs(r) for r in done(rows).values() if not r.get("background")]
                bg = [secs(r) for r in done(rows).values() if r.get("background")]
                st["arms"][arm].update(fg_n=len(fg), bg_n=len(bg), fg_s_p50=pct(fg, 0.5), bg_s_p50=pct(bg, 0.5))
        first = job["arms"][0]["id"]
        st["paired_vs_" + first] = {arm: paired(arms[first][0], arms[arm][0]) for arm in arms if arm != first}
        if stage == "background":
            log = pc.read_rows(a.results / job["name"] / f"{job['name']}.log.jsonl")
            t = [r["t"] for r in log if r.get("event") == "hb"]
            st["app_events"] = [r["state"] for r in log if r.get("event") == "app"]
            st["longest_heartbeat_gap_s"] = round(max((y - x for x, y in zip(t, t[1:])), default=0), 1)
    (a.results / "summary.json").write_text(json.dumps(out, indent=1) + "\n")
    cols = ["n", "failed", "s_p50", "s_p90", "words_changed_pct", "vs_ref_wer", "ref_n", "punct_f1", "cap_f1", "fillers_left",
            "guarded", "limited", "errors", "first_load_s", "peak_mb"]
    for stage, st in out.items():
        print(f"\n## {stage}\n\n| arm | " + " | ".join(cols) + " |\n|---|" + "---:|" * len(cols))
        for arm, s in st["arms"].items():
            print(f"| {arm} | " + " | ".join(f"{s.get(k):.2f}" if isinstance(s.get(k), float) else str(s.get(k)) for k in cols) + " |")
        for k, v in st.items():
            if k != "arms":
                print(f"{k}: {json.dumps(v)}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
