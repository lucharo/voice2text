#!/usr/bin/env python3
"""Write the iPhone jobs that time a Core ML cleanup model with #92's levers against Apple's model (#343).

    tools/coreml_cleanup_job.py --inputs <dictations.jsonl> --afm-prompt <prompt.json> --out <dir> \
        [--model <folder>] [--model64 <folder>] [--tokenizer Qwen/Qwen2.5-0.5B-Instruct]

`--inputs` holds real dictations as the phone produced them (`id`, `chunks`: the app's 120-word chunks).
`--afm-prompt` is the prompt file today's app sends Apple's model (instructions with the user's dictionary,
the dictation frame, the 3x cap), as phone_bench's afm arm reads it. `--refs` gives each dictation's
reference text for the scorer. Writes three jobs under <dir>:

- `main/`: Apple's model with today's prompt and chunks against the Core ML model (`anemll-prefix`: the
  prompt's KV cache kept between dictations, 768-token context, 2 chunks, 6-bit weights, 128-token prefill)
  on the same dictations. (Its memory beside Parakeet is its own footprint plus Parakeet's, measured on
  their own: loading both needs Parakeet's 632 MB of models staged in Res/models and built into the app.)
- `levers/`: on the first 30 dictations, the same model without the kept cache, and with 64-token prefill.
- `background/`: the Core ML arm with `keepalive: audio`, which run_coreml_cleanup.sh sends to the
  background partway through, to see whether cleanup keeps running there as v2t does while it records.

A 768-token context holds the casual rules (about 360 tokens), the chat template and as many of the casual
examples as fit in --prefix-budget tokens, plus a chunk and its answer, so the Core ML arm cleans the same
text cut at --chunk-words words (backends.chunk_text, the app's chunker) and leaves out the dictionary (474
tokens of it in today's prompt), which does not fit.
"""
import argparse
import json
import shutil
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parents[1]
REPO = HERE.parents[1]
sys.path.insert(0, str(REPO))
from v2t import backends  # noqa: E402

MODEL = "v2t__qwen25-0.5b-ctx768-b128-lut6"
MODEL64 = "v2t__qwen25-0.5b-ctx768-b64-lut6"


def chat_prompt(tokenizer, budget: int) -> tuple[dict, int]:
    """The casual system prompt and the leading casual examples that fit in `budget` template tokens."""
    system = backends.PROMPTS["casual"]
    examples: list[list[str]] = []

    def length(ex):
        msgs = [{"role": "system", "content": system}]
        for raw, clean in ex:
            msgs += [{"role": "user", "content": raw}, {"role": "assistant", "content": clean}]
        return len(tokenizer.encode(tokenizer.apply_chat_template(msgs, tokenize=False, add_generation_prompt=False)))

    n = length(examples)
    for raw, clean in backends.EXAMPLES["casual"]:
        m = length(examples + [[raw, clean]])
        if m > budget:
            break
        examples.append([raw, clean])
        n = m
    return {"system": system, "examples": examples}, n


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--inputs", type=Path, required=True)
    ap.add_argument("--afm-prompt", type=Path, required=True)
    ap.add_argument("--out", type=Path, required=True)
    ap.add_argument("--model", default=MODEL)
    ap.add_argument("--model64", default=MODEL64)
    ap.add_argument("--tokenizer", default="Qwen/Qwen2.5-0.5B-Instruct")
    ap.add_argument("--chunk-words", type=int, default=60)
    ap.add_argument("--prefix-budget", type=int, default=520)
    ap.add_argument("--refs", type=Path, help="JSONL with id and wispr_formatted (Wispr Flow's text of the same "
                    "dictation), copied to <out>/refs.jsonl for score_cleanup_job.py; never pushed to the phone")
    a = ap.parse_args(argv)

    from transformers import AutoTokenizer
    tok = AutoTokenizer.from_pretrained(a.tokenizer)
    chat, prefix = chat_prompt(tok, a.prefix_budget)
    rows = [json.loads(line) for line in a.inputs.read_text().splitlines() if line.strip()]
    inputs = []
    for r in rows:
        text = " ".join(r["chunks"])
        inputs.append({"id": r["id"], "chunks": r["chunks"],
                       "chunks_by": {str(a.chunk_words): backends.chunk_text(text, a.chunk_words)}})
    longest = max(len(tok.encode(c)) for r in inputs for c in r["chunks_by"][str(a.chunk_words)])
    afm_name = "afm-today.json"
    chat_name = "qwen-casual.json"
    ins_name = "dictations.jsonl"
    coreml = {"id": "coreml", "runtime": "anemll-prefix", "model": a.model,
              "options": {"prompt": chat_name, "chunk_words": str(a.chunk_words)}}
    jobs = {
        "main": {"name": "coreml-cleanup-343", "set": "cleanup", "inputs": ins_name, "block": 25, "order": "abba",
                 "arms": [{"id": "afm", "runtime": "afm", "options": {"prompt": afm_name}}, coreml]},
        "levers": {"name": "coreml-levers-343", "set": "cleanup", "inputs": ins_name, "limit": 30, "block": 10,
                   "order": "abba", "arms": [
                       {"id": "cached", "runtime": "anemll-prefix", "model": a.model,
                        "options": {"prompt": chat_name, "chunk_words": str(a.chunk_words)}},
                       {"id": "uncached", "runtime": "anemll-prefix", "model": a.model,
                        "options": {"prompt": chat_name, "chunk_words": str(a.chunk_words), "reuse": "false"}},
                       {"id": "prefill64", "runtime": "anemll-prefix", "model": a.model64,
                        "options": {"prompt": chat_name, "chunk_words": str(a.chunk_words)}}]},
        "background": {"name": "coreml-background-343", "set": "cleanup", "inputs": ins_name, "offset": 30,
                       "limit": 40, "block": 40, "order": "sequential", "arms": [
                           {"id": "coreml", "runtime": "anemll-prefix", "model": a.model,
                            "options": {"prompt": chat_name, "chunk_words": str(a.chunk_words), "keepalive": "audio"}}]},
    }
    for sub, job in jobs.items():
        d = a.out / sub
        (d / "prompts").mkdir(parents=True, exist_ok=True)
        (d / "job.json").write_text(json.dumps(job, indent=1) + "\n")
        (d / ins_name).write_text("".join(json.dumps(r, ensure_ascii=False) + "\n" for r in inputs))
        (d / "prompts" / chat_name).write_text(json.dumps(chat, indent=1, ensure_ascii=False) + "\n")
        if any(arm["runtime"] == "afm" for arm in job["arms"]):
            shutil.copyfile(a.afm_prompt, d / "prompts" / afm_name)
    if a.refs:
        want = {r["id"] for r in inputs}
        refs = [{"id": r["id"], "ref": r["wispr_formatted"]} for r in map(json.loads, a.refs.read_text().splitlines())
                if r.get("id") in want and r.get("wispr_formatted") and not r.get("wispr_cut")]
        (a.out / "refs.jsonl").write_text("".join(json.dumps(r, ensure_ascii=False) + "\n" for r in refs))
    print(f"{len(inputs)} dictations; Core ML prompt {prefix} tokens with {len(chat['examples'])} examples; "
          f"longest {a.chunk_words}-word chunk {longest} tokens; jobs in {a.out}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
