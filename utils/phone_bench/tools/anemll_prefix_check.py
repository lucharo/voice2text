#!/usr/bin/env python3
"""Run an ANEMLL model folder on the Mac the way the bench's `anemll-prefix` arm runs it on the phone (#343).

    tools/anemll_prefix_check.py <model folder> <job dir> [--limit 8] [--units ane]

The same steps as App/AnemllPrefix.swift: the chat template, prefill from the first token the KV cache does
not already hold in batches of the model's batch size (the last one ending just before the prompt's final
token), that token through `infer` and the LM head, then greedy decoding. Cleans the first --limit
dictations of <job dir>/job.json's inputs with its anemll-prefix arm's prompt and chunk size, once keeping
the cache and once not, and prints seconds per chunk, how many tokens each prefilled and whether the two
agree, so a conversion can be checked before it goes to the phone. Needs coremltools and transformers.
"""
import argparse
import json
import statistics
import sys
import time
from pathlib import Path

import numpy as np

UNITS = {"ane": "CPU_AND_NE", "gpu": "CPU_AND_GPU", "cpu": "CPU_ONLY", "all": "ALL"}


def meta(folder: Path) -> dict:
    import yaml
    return yaml.safe_load((folder / "meta.yaml").read_text())["model_info"]["parameters"]


class Model:
    def __init__(self, folder: Path, units: str):
        import coremltools as ct
        p = meta(folder)
        self.ctx, self.batch = int(p["context_length"]), int(p["batch_size"])
        cu = getattr(ct.ComputeUnit, UNITS[units])

        def load(name, fn=None):
            return ct.models.CompiledMLModel(str(folder / name), cu, function_name=fn)

        self.embed = load(p["embeddings"])
        self.head = load(p["lm_head"])
        n = int(p["num_chunks"])
        ffn = p["ffn"]
        names = [ffn.replace("_chunk_01of", f"_chunk_{i:02d}of") for i in range(1, n + 1)]
        self.infer = [load(x, "infer") for x in names]
        self.prefill = [load(x, "prefill") for x in names]
        self.state = self.prefill[0].make_state()
        self.cached: list[int] = []

    def mask(self, rows: int, start: int) -> np.ndarray:
        m = np.full((1, 1, rows, self.ctx), -np.inf, np.float16)
        for i in range(rows):
            m[0, 0, i, : min(start + i, self.ctx - 1) + 1] = 0
        return m

    def run_infer(self, token: int, pos: int, logits: bool = True) -> int:
        h = self.embed.predict({"input_ids": np.array([[token]], np.int32)})["hidden_states"]
        p = np.array([pos], np.int32)
        for c in self.infer:
            h = c.predict({"hidden_states": h, "position_ids": p, "causal_mask": self.mask(1, pos), "current_pos": p},
                          state=self.state)["output_hidden_states"]
        if not logits:
            return -1
        out = self.head.predict({"hidden_states": h})
        parts = [out[f"logits{k}"].reshape(-1) for k in range(1, len(out) + 1) if f"logits{k}" in out]
        return int(np.argmax(np.concatenate(parts)))

    def run_prefill(self, toks: list[int], start: int, end: int) -> None:
        if end - start <= 2 or end < self.batch:
            for pos in range(start, end):
                self.run_infer(toks[pos], pos, logits=False)
            return
        pos = start
        while pos < end:
            s = min(pos, end - self.batch)
            ids = np.array([toks[s : s + self.batch]], np.int32)
            h = self.embed.predict({"input_ids": ids})["hidden_states"]
            p = np.arange(s, s + self.batch, dtype=np.int32)
            for c in self.prefill:
                h = c.predict({"hidden_states": h, "position_ids": p, "causal_mask": self.mask(self.batch, s),
                               "current_pos": np.array([s], np.int32)}, state=self.state)["output_hidden_states"]
            pos = s + self.batch

    def clean(self, toks: list[int], cap: int, eos: set[int], reuse: bool) -> tuple[list[int], int, float, float] | None:
        """None when the prompt fills the context, which the phone arm keeps as heard (limited)."""
        L = len(toks)
        if L >= self.ctx - 1:
            return None
        t0 = time.perf_counter()
        p = 0
        if reuse:
            while p < min(len(self.cached), L) and self.cached[p] == toks[p]:
                p += 1
        p = min(p, L - 1)
        self.run_prefill(toks, p, L - 1)
        nxt = self.run_infer(toks[L - 1], L - 1)
        ttft = time.perf_counter() - t0
        self.cached = toks[:]
        gen: list[int] = []
        cap = min(cap, self.ctx - L)
        while nxt not in eos and len(gen) < cap:
            gen.append(nxt)
            pos = L - 1 + len(gen)
            if len(gen) == cap or pos >= self.ctx:
                break
            nxt = self.run_infer(nxt, pos)
            self.cached.append(gen[-1])
        return gen, L - 1 - p, ttft, time.perf_counter() - t0


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("model", type=Path)
    ap.add_argument("job", type=Path)
    ap.add_argument("--limit", type=int, default=8)
    ap.add_argument("--units", choices=sorted(UNITS), default="ane")
    ap.add_argument("--out", type=Path, help="write each chunk's outputs and timings here (JSONL)")
    a = ap.parse_args(argv)
    from transformers import AutoTokenizer
    tok = AutoTokenizer.from_pretrained(str(a.model))
    job = json.loads((a.job / "job.json").read_text())
    arm = next(x for x in job["arms"] if x["runtime"] == "anemll-prefix")
    opt = arm.get("options", {})
    chat = json.loads((a.job / "prompts" / opt["prompt"]).read_text())
    rows = [json.loads(x) for x in (a.job / job["inputs"]).read_text().splitlines()][: a.limit]
    t0 = time.perf_counter()
    m = Model(a.model, a.units)
    print(f"loaded in {time.perf_counter() - t0:.1f} s: ctx {m.ctx}, batch {m.batch}, {len(m.infer)} chunks")
    eos = {tok.eos_token_id, tok.convert_tokens_to_ids("<|im_end|>"), tok.convert_tokens_to_ids("<|endoftext|>")}

    def prompt(text: str) -> list[int]:
        msgs = [{"role": "system", "content": chat["system"]}]
        for raw, clean in chat["examples"]:
            msgs += [{"role": "user", "content": raw}, {"role": "assistant", "content": clean}]
        msgs.append({"role": "user", "content": text})
        return tok.encode(tok.apply_chat_template(msgs, tokenize=False, add_generation_prompt=True))

    chunks = [c for r in rows for c in (r.get("chunks_by", {}).get(opt.get("chunk_words", ""), r["chunks"]))]
    m.clean(prompt("um so I think we should uh ship it"), 64, eos, True)  # warm-up, fills the prompt's cache
    res = {}
    for reuse in (True, False):
        res[reuse] = []
        for c in chunks:
            toks = prompt(c)
            r = m.clean(toks, max(64, 3 * len(c.split())), eos, reuse)
            if r is None:
                print(f"  limited: a {len(toks)}-token prompt fills the {m.ctx}-token context, kept as heard")
                res[reuse].append({"in": c, "out": c, "prefilled": 0, "ttft": 0.0, "s": 0.0, "tokens": 0, "prompt": len(toks), "limited": True})
                continue
            gen, pre, ttft, total = r
            res[reuse].append({"in": c, "out": tok.decode(gen, skip_special_tokens=True).strip(), "prefilled": pre,
                               "ttft": ttft, "s": total, "tokens": len(gen), "prompt": len(toks)})
    agree = sum(x["out"] == y["out"] for x, y in zip(res[True], res[False]))
    for reuse in (True, False):
        r = [x for x in res[reuse] if not x.get("limited")]
        if not r:
            print(f"{'kept cache' if reuse else 'no cache  '}: every chunk filled the context; nothing timed")
            continue
        print(f"{'kept cache' if reuse else 'no cache  '}: {len(r)} chunks, s/chunk p50 {statistics.median(x['s'] for x in r):.3f}, "
              f"first token p50 {statistics.median(x['ttft'] for x in r) * 1000:.0f} ms, prefilled p50 "
              f"{statistics.median(x['prefilled'] for x in r):.0f} tokens, decode {sum(x['tokens'] for x in r) / sum(x['s'] - x['ttft'] for x in r):.1f} tok/s")
    print(f"same text with and without the kept cache: {agree}/{len(chunks)}")
    for x in res[True][:3]:
        print(f"  in : {x['in'][:150]}\n  out: {x['out'][:150]}")
    if a.out:
        a.out.write_text("".join(json.dumps({"reuse": k, **x}) + "\n" for k, v in res.items() for x in v))
    return 0


if __name__ == "__main__":
    sys.exit(main())
