# /// script
# requires-python = ">=3.11"
# dependencies = [
#   "amend-va==0.1.*",
#   "anthropic[vertex]>=0.70",
#   "datasets>=3",
#   "soundfile",
#   "matplotlib",
# ]
# ///
"""Score v2t on Voice Arena's public dictation clips with their AMEND judge (#220).

Maintainer-only. Voice Arena's Dictation Bench plays read-aloud prompts into dictation apps
and has an LLM judge make the minimum edits each draft needs to serve what the speaker meant.
ZER is the share of drafts that need no edit; AMEND is character edits over characters,
pooled. 151 of its 759 clips are public (VoiceArena/Dictation_Dataset, CC BY-NC 4.0), so
they live under ~/.v2t/eval/voicearena, never in this repo.

    uv run utils/asr_grid/voicearena.py fetch                 # clips/ and meta.csv
    V2T_HOME=~/.v2t/eval/voicearena/home v2t transcribe --casual ~/.v2t/eval/voicearena/clips/*.flac
    uv run utils/asr_grid/voicearena.py csv                   # data.csv from that run's history
    uv run utils/asr_grid/voicearena.py judge --limit 5       # price it on 10 calls first
    uv run utils/asr_grid/voicearena.py judge                 # the rest (cached calls are reused)
    uv run utils/asr_grid/voicearena.py report                # ZER and AMEND with bootstrap CIs
    uv run utils/asr_grid/voicearena.py judge --data data-<run>.csv   # another cleanup (cleanup_hillclimb.py)
    uv run utils/asr_grid/voicearena.py report --scored scored-<run>.csv
    uv run utils/asr_grid/voicearena.py chart summary=before summary-<run>=after   # filled = interval above 0

`transcribe` runs once with cleanup: its history keeps both the raw transcript and the cleaned
text for each clip, so one pass gives both columns. Give that home a config.toml with
`save_history = true` (and no dictionary, unless you mean to score yours).

The judge is AMEND's own prompt and metric (amend-va): Claude Opus 5.5, adaptive thinking at
max effort, AMEND's JSON schema. `--provider vertex` (the default) calls it on Vertex AI through
the Anthropic SDK, reading ANTHROPIC_VERTEX_PROJECT_ID and CLOUD_ML_REGION; `--provider
openrouter` calls the same model through OpenRouter's Anthropic-compatible endpoint, reading
OPENROUTER_API_KEY, at the same list price; `--provider subscription` runs it through Claude Code
(`claude -p`) on the logged-in Claude subscription, so it costs no API money. Every call is cached by prompt in judge_cache.jsonl
with its token usage, keyed on the model's own name whichever route answered, so a rerun pays only
for new prompts and the cost comes from the provider's own counts.
"""

from __future__ import annotations

import argparse
import csv
import hashlib
import json
import os
import random
import sqlite3
import subprocess
import sys
import tempfile
import threading
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

ROOT = Path(os.environ.get("V2T_VOICEARENA", "~/.v2t/eval/voicearena")).expanduser()
COLS = ("v2t_raw", "v2t_clean")
MODEL = "claude-opus-5-5"
# USD per million tokens, Vertex AI global endpoint (regional endpoints are 10% more).
PRICE = {"input": 4.0, "output": 20.0}
SCHEMA = {
    "type": "object",
    "properties": {"fixed": {"type": "string"}},
    "required": ["fixed"],
    "additionalProperties": False,
}


def cmd_fetch(a) -> None:
    from datasets import Audio, load_dataset

    ds = load_dataset("VoiceArena/Dictation_Dataset", split="test").cast_column(
        "audio", Audio(decode=False)
    )
    (ROOT / "clips").mkdir(parents=True, exist_ok=True)
    rows = []
    for r in ds:
        ext = Path(r["audio"].get("path") or "x.flac").suffix or ".flac"
        path = ROOT / "clips" / f"{r['id']}{ext}"
        path.write_bytes(r["audio"]["bytes"])
        keep = ("id", "domain", "spoken_text", "intended_text", "audio_length_s")
        rows.append({k: r[k] for k in keep} | {"path": str(path)})
    with open(ROOT / "meta.csv", "w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=list(rows[0]))
        w.writeheader()
        w.writerows(rows)
    hours = sum(r["audio_length_s"] for r in rows) / 3600
    print(f"{len(rows)} clips, {hours:.2f} h -> {ROOT}")


def cmd_csv(a) -> None:
    meta = list(csv.DictReader(open(ROOT / "meta.csv")))
    con = sqlite3.connect(ROOT / "home" / "history" / "history.sqlite")
    con.row_factory = sqlite3.Row
    runs = {}
    # file runs only: a dictation recorded in this home has no source
    for row in con.execute("SELECT * FROM transcriptions WHERE source IS NOT NULL ORDER BY id"):
        runs[Path(row["source"]).stem] = dict(row)  # the latest run of each clip wins
    out, missing = [], []
    for m in meta:
        h = runs.get(m["id"])
        if h is None:
            missing.append(m["id"])
            continue
        out.append(
            {
                "id": m["id"],
                "domain": m["domain"],
                "spoken_text": m["spoken_text"],
                "intended_text": m["intended_text"],
                "v2t_raw": h["raw"] or "",
                "v2t_clean": h["clean"] or "",
                "backend": h["backend"],
                "model": h["model"],
                "cleanup_model": h["cleanup_model"],
                "version": h["version"],
                "stt_s": h["stt_s"],
                "cleanup_s": h["cleanup_s"],
            }
        )
    if missing:
        sys.exit(f"{len(missing)} clips have no transcript yet: {', '.join(missing[:5])}…")
    with open(ROOT / "data.csv", "w", newline="") as f:
        w = csv.DictWriter(f, fieldnames=list(out[0]))
        w.writeheader()
        w.writerows(out)
    print(f"wrote {ROOT / 'data.csv'} ({len(out)} rows)")


class VertexJudge:
    """AMEND's judge interface (`fix_many`) on Claude via Vertex AI, cached by prompt."""

    def __init__(self, model: str, effort: str, max_tokens: int, workers: int,
                 client=None, cache_path: Path | None = None, wire_model: str | None = None):
        if client is None:
            from anthropic import AnthropicVertex

            client = AnthropicVertex(
                region=os.environ["CLOUD_ML_REGION"],
                project_id=os.environ["ANTHROPIC_VERTEX_PROJECT_ID"],
            )
        self.client = client
        self.wire_model = wire_model or model  # the route's name for the model; the cache keys on `model`
        self.model, self.effort, self.max_tokens, self.workers = (
            model,
            effort,
            max_tokens,
            workers,
        )
        self.cache_path = cache_path or ROOT / "judge_cache.jsonl"
        self.cache = {}
        if self.cache_path.exists():
            for line in self.cache_path.read_text().splitlines():
                rec = json.loads(line)
                if rec.get("fixed") is not None:
                    self.cache[rec["key"]] = rec
        self.lock = threading.Lock()
        self.new_calls = []

    def _key(self, prompt: str) -> str:
        return hashlib.sha1(f"{self.model}|{self.effort}|{prompt}".encode()).hexdigest()

    route = None  # recorded on each cached call when it is not the API

    def _call(self, prompt: str) -> dict:
        # streamed: the SDK refuses a plain call with AMEND's 64k output limit
        with self.client.messages.stream(
            model=self.wire_model,
            max_tokens=self.max_tokens,
            thinking={"type": "adaptive"},
            extra_body={
                "output_config": {
                    "effort": self.effort,
                    "format": {"type": "json_schema", "schema": SCHEMA},
                }
            },
            messages=[{"role": "user", "content": prompt}],
        ) as stream:
            r = stream.get_final_message()
        return {
            "model": r.model,
            "stop_reason": r.stop_reason,
            "input_tokens": r.usage.input_tokens,
            "output_tokens": r.usage.output_tokens,
            "text": "".join(b.text for b in r.content if b.type == "text"),
        }

    def _log(self, msg: str) -> None:
        print(msg, file=sys.stderr, flush=True)

    def fix(self, prompt: str) -> str | None:
        key = self._key(prompt)
        if key in self.cache:
            return self.cache[key]["fixed"]
        started = time.time()
        for attempt in range(5):
            try:
                r = self._call(prompt)
                break
            except (ValueError, TypeError):  # our own request is wrong: retrying won't help
                raise
            except Exception as error:  # rate limits and transient 5xx: back off
                self._log(f"call failed ({type(error).__name__}: {error}); retry {attempt + 1}")
                time.sleep(min(2**attempt * 5, 120))
        else:
            return None
        fixed = None
        if r["stop_reason"] == "end_turn":
            try:
                fixed = json.loads(r["text"])["fixed"].strip()
            except (ValueError, KeyError, TypeError, AttributeError):
                pass
        rec = {
            "key": key,
            "model": r["model"],
            "effort": self.effort,
            "stop_reason": r["stop_reason"],
            "input_tokens": r["input_tokens"],
            "output_tokens": r["output_tokens"],
            "seconds": round(time.time() - started, 2),
            "fixed": fixed,
        } | ({"route": self.route} if self.route else {})
        with self.lock:
            with open(self.cache_path, "a") as f:
                f.write(json.dumps(rec) + "\n")
            if fixed is not None:
                self.cache[key] = rec
            self.new_calls.append(rec)
            self._log(f"call {len(self.new_calls)}: {r['stop_reason']} {rec['output_tokens']} out tokens")
        return fixed

    def fix_many(self, prompts: list[str], mode: str = "sync") -> list[str | None]:
        unique = list(dict.fromkeys(prompts))
        with ThreadPoolExecutor(max_workers=self.workers) as ex:
            lookup = dict(zip(unique, ex.map(self.fix, unique)))
        return [lookup[p] for p in prompts]


class SubscriptionJudge(VertexJudge):
    """The same judge through Claude Code (`claude -p`) on the logged-in Claude subscription.

    Same model, effort, prompt and schema; Claude Code returns the schema through its own
    structured-output tool rather than the API's output_config, and adds its tool definitions to
    the input. Calls share the API routes' cache, since the model answers the same prompt."""

    route = "claude-code"

    def __init__(self, model: str, effort: str, workers: int, cache_path: Path | None = None,
                 run=subprocess.run):
        super().__init__(model, effort, 0, workers, client=object(), cache_path=cache_path)
        self.run = run

    def _call(self, prompt: str) -> dict:
        cmd = ["claude", "-p", "--model", self.model, "--effort", self.effort, "--tools", "",
               "--strict-mcp-config", "--disable-slash-commands", "--setting-sources", "",
               # AMEND sends no system prompt; the API refuses an empty one, so the shortest neutral one
               "--no-session-persistence", "--system-prompt", "Follow the user's instructions.",
               "--json-schema", json.dumps(SCHEMA), "--output-format", "json"]
        # a nested Claude Code session would refuse or inherit this one's state
        env = {k: v for k, v in os.environ.items() if not k.startswith("CLAUDE_CODE") and k != "CLAUDECODE"}
        with tempfile.TemporaryDirectory() as empty:  # no CLAUDE.md to discover
            p = self.run(cmd, input=prompt, capture_output=True, text=True, cwd=empty, env=env,
                         timeout=1800)
        if p.returncode != 0:
            raise RuntimeError(f"claude -p exited {p.returncode}: {(p.stderr or p.stdout).strip()[-300:]}")
        d = json.loads(p.stdout)
        u = d["usage"]
        done = d.get("subtype") == "success" and d.get("structured_output") is not None
        return {
            "model": next(iter(d.get("modelUsage") or {self.model: 0})),
            "stop_reason": "end_turn" if done else d.get("stop_reason") or d.get("subtype"),
            "input_tokens": u["input_tokens"] + u.get("cache_creation_input_tokens", 0)
            + u.get("cache_read_input_tokens", 0),
            "output_tokens": u["output_tokens"],
            "text": json.dumps(d["structured_output"]) if done else "",
        }


def openrouter_model(model: str) -> str:
    """OpenRouter's name for an Anthropic model: claude-opus-5-5 -> anthropic/claude-opus-5.5."""
    family, _, version = model.rpartition("-")
    head, _, major = family.rpartition("-")
    return f"anthropic/{head}-{major}.{version}" if major.isdigit() and version.isdigit() else f"anthropic/{model}"


def openrouter_client():
    from anthropic import Anthropic

    return Anthropic(base_url="https://openrouter.ai/api", api_key=None,
                     auth_token=os.environ["OPENROUTER_API_KEY"])


def cost(calls) -> float:
    return sum(
        c["input_tokens"] * PRICE["input"] + c["output_tokens"] * PRICE["output"] for c in calls
    ) / 1e6


def cmd_judge(a) -> None:
    import pandas as pd
    from amend.api import score_dataframe
    from amend.judge import Judge

    if a.limit is not None and a.limit < 1:
        sys.exit("--limit must be at least 1")
    df = pd.read_csv(ROOT / a.data, dtype=str, keep_default_na=False)
    if a.limit:
        df = df.head(a.limit)
    if a.provider == "vertex":
        judge = VertexJudge(a.model, a.effort, a.max_tokens, a.workers)
    elif a.provider == "openrouter":
        judge = VertexJudge(a.model, a.effort, a.max_tokens, a.workers, client=openrouter_client(),
                            wire_model=openrouter_model(a.model))
    elif a.provider == "subscription":
        judge = SubscriptionJudge(a.model, a.effort, a.workers)
    else:  # AMEND's own judge, uncached: the Anthropic API (ANTHROPIC_API_KEY)
        judge = Judge(model=a.model, effort=a.effort, max_tokens=a.max_tokens, workers=a.workers, verbose=True)
    out = score_dataframe(df, list(COLS), judge=judge, retries=a.retries)
    # data.csv scores as scored.csv; another cleanup's data-<run>.csv (cleanup_hillclimb.py) as scored-<run>.csv
    stem = Path(a.data).stem.removeprefix("data")
    name = f"scored{stem}-{a.limit}.csv" if a.limit else f"scored{stem}.csv"
    out.to_csv(ROOT / name, index=False)
    # who judged it, so a board never ranks scores from two judges as one (leaderboard.judge_of)
    (ROOT / f"{name}.judge.json").write_text(json.dumps({"model": a.model, "effort": a.effort}) + "\n")
    print(f"wrote {ROOT / name}")
    if isinstance(judge, VertexJudge):
        new = judge.new_calls
        everything = [json.loads(line) for line in judge.cache_path.read_text().splitlines()]
        paid = "list-price equivalent, billed to the Claude subscription" if judge.route else "list price"
        print(f"new calls: {len(new)}, ${cost(new):.2f} ({paid}); all calls so far: {len(everything)}, ${cost(everything):.2f}")
        if new:
            print(f"per call: ${cost(new) / len(new):.4f}; at 302 calls: ${cost(new) / len(new) * 302:.2f}")


def bootstrap(stat, n: int, reps: int = 10000, seed: int = 0):
    rng = random.Random(seed)
    vals = sorted(stat([rng.randrange(n) for _ in range(n)]) for _ in range(reps))
    return vals[int(0.025 * reps)], vals[int(0.975 * reps) - 1]


def summarise(path: Path):
    rows = list(csv.DictReader(open(path)))
    out = {}
    for c in COLS:
        ok = [r for r in rows if r[f"{c}_edits"] not in ("", None)]
        edits = [float(r[f"{c}_edits"]) for r in ok]
        chars = [float(r[f"{c}_chars"]) for r in ok]
        n = len(ok)
        if not n:
            out[c] = {"rows": 0, "failed": len(rows), "ZER": None, "ZER_ci": None,
                      "AMEND": None, "AMEND_ci": None}
            continue

        def zer(idx):
            return sum(edits[i] == 0 for i in idx) / len(idx)

        def amend(idx):
            return sum(edits[i] for i in idx) / max(1.0, sum(chars[i] for i in idx))

        out[c] = {
            "rows": n,
            "failed": len(rows) - n,
            "ZER": zer(range(n)),
            "ZER_ci": bootstrap(zer, n),
            "AMEND": amend(range(n)),
            "AMEND_ci": bootstrap(amend, n),
        }
    # paired difference, clean minus raw, over clips both columns scored
    both = [r for r in rows if all(r[f"{c}_edits"] not in ("", None) for c in COLS)]
    d = [(float(r["v2t_clean_edits"]) == 0) - (float(r["v2t_raw_edits"]) == 0) for r in both]
    out["clean_minus_raw_ZER"] = (
        (sum(d) / len(d), bootstrap(lambda idx: sum(d[i] for i in idx) / len(idx), len(d)))
        if d
        else (None, None)
    )
    return out


def cmd_report(a) -> None:
    s = summarise(ROOT / a.scored)
    for c in COLS:
        r = s[c]
        if r["ZER"] is None:
            print(f"{c:10s} n=0 failed={r['failed']}  no scored drafts")
            continue
        print(
            f"{c:10s} n={r['rows']} failed={r['failed']}  "
            f"ZER {r['ZER']:.1%} [{r['ZER_ci'][0]:.1%}, {r['ZER_ci'][1]:.1%}]  "
            f"AMEND {r['AMEND']:.2%} [{r['AMEND_ci'][0]:.2%}, {r['AMEND_ci'][1]:.2%}]"
        )
    m, ci = s["clean_minus_raw_ZER"]
    if m is None:
        print("clean - raw ZER: no clip scored in both columns")
    else:
        print(f"clean - raw ZER: {m:+.1%} [{ci[0]:+.1%}, {ci[1]:+.1%}]")
    # scored-<run>.csv -> summary-<run>.json (a run name such as v2@0.8b has dots, so no with_suffix)
    (ROOT / (a.scored.removesuffix(".csv").replace("scored", "summary", 1) + ".json")).write_text(json.dumps(s, indent=2))


def cmd_chart(a) -> None:
    """One chart: each cleanup's ZER change from raw on the same clips, with its 95% interval,
    from the summary-*.json files `report` wrote. Labels sit on the points, so no colour is needed."""
    import matplotlib

    matplotlib.use("Agg")
    import matplotlib.pyplot as plt

    arms = []
    for spec in a.arms:
        name, label = spec.split("=", 1)
        s = json.loads((ROOT / f"{name}.json").read_text())
        m, (lo, hi) = s["clean_minus_raw_ZER"]
        arms.append((label, m * 100, lo * 100, hi * 100, s["v2t_clean"]["ZER"] * 100))
    fig, ax = plt.subplots(figsize=(8, 0.75 * len(arms) + 1.4), dpi=200)
    for y, (label, m, lo, hi, zer) in enumerate(reversed(arms)):
        significant = lo > 0
        ax.plot([lo, hi], [y, y], color="black", lw=2, ls="-" if significant else "--")
        ax.plot(m, y, marker="o" if significant else "s", ms=8, color="black", mfc="black" if significant else "white")
        ax.annotate(f"{label}\nZER {zer:.1f}%, {m:+.1f} [{lo:+.1f}, {hi:+.1f}]", (hi, y),
                    xytext=(8, 0), textcoords="offset points", va="center", fontsize=8)
    ax.axvline(0, color="grey", lw=1)
    ax.set_yticks([])
    ax.set_xlabel("Change in drafts needing no edit (ZER) from the raw transcript, points, 95% interval")
    ax.set_xlim(min(-2, min(x[2] for x in arms) - 1), max(x[3] for x in arms) + 9)
    ax.set_title(a.title, fontsize=10, loc="left")
    for side in ("top", "right", "left"):
        ax.spines[side].set_visible(False)
    fig.tight_layout()
    Path(a.out).parent.mkdir(parents=True, exist_ok=True)
    fig.savefig(a.out)
    print(f"wrote {a.out}")


def main() -> None:
    p = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    sub = p.add_subparsers(dest="cmd", required=True)
    sub.add_parser("fetch").set_defaults(fn=cmd_fetch)
    sub.add_parser("csv").set_defaults(fn=cmd_csv)
    j = sub.add_parser("judge")
    j.add_argument("--provider", choices=["vertex", "openrouter", "subscription", "anthropic"],
                   default="vertex")
    j.add_argument("--model", default=MODEL)
    j.add_argument("--effort", default="max")
    j.add_argument("--max-tokens", type=int, default=64000)
    j.add_argument("--workers", type=int, default=4)
    j.add_argument("--retries", type=int, default=3)
    j.add_argument("--limit", type=int)
    j.add_argument("--data", default="data.csv", help="another cleanup's drafts, e.g. data-<run>.csv")
    j.set_defaults(fn=cmd_judge)
    r = sub.add_parser("report")
    r.add_argument("--scored", default="scored.csv")
    r.set_defaults(fn=cmd_report)
    c = sub.add_parser("chart")
    c.add_argument("arms", nargs="+", help="summary-name=label, e.g. summary=Cleanup up to 0.6.2")
    c.add_argument("--out", default=str(ROOT / "fig" / "zer_change.png"))
    c.add_argument("--title", default="Casual cleanup on Voice Arena's 151 public dictation clips")
    c.set_defaults(fn=cmd_chart)
    a = p.parse_args()
    a.fn(a)


if __name__ == "__main__":
    main()
