# /// script
# requires-python = ">=3.11"
# dependencies = [
#   "torch>=2.4",
#   "transformers>=5.20",
#   "peft>=0.20",
#   "safetensors",
#   "huggingface_hub",
#   "numpy<2.4",
#   "voice2text==0.9.1",  # the Python engine
# ]
# ///
"""Distil the casual cleanup into a small model with LoRA, for the cleanup search (#253, stage 4).

Maintainer-only. The student sees exactly what v2t sends it (the shipped prompt, variant `casual`:
system message, worked examples as prior turns, then one chunk) and learns to answer with a target
that v2t's word guard leaves unchanged, so nothing it learns is undone by the guard. Targets come from the synthetic
training splits only (synth v1 `train`, synth v2 `v2-train`), never Voice Arena. The intended text
written by Claude Opus 5.5 passed the guard unchanged more often than Qwen3.5 4B's own cleanups with
its searched prompt (192 against 179 of 250 drafts), so it is the teacher.

Training dependencies stay out of the app: `uv run` reads them from the script block above (add
`--extra-index-url https://download.pytorch.org/whl/cpu` for the CPU build of torch on a machine
without a GPU; PyPI stays the index for everything else).

    uv run utils/asr_grid/cleanup_distil.py data                     # train.jsonl, with the guard check
    uv run utils/asr_grid/cleanup_distil.py train --base Qwen/Qwen3.5-0.8B --out ~/distil/q08b --epochs 3
    uv run utils/asr_grid/cleanup_distil.py merge --base Qwen/Qwen3.5-0.8B --adapter ~/distil/q08b/epoch2 \\
        --out ~/distil/q08b-merged

The merged model converts like any Qwen3.5 checkpoint: `mlx_lm.convert --hf-path <merged> -q
--q-bits 4` for the Mac, and llama.cpp's convert_hf_to_gguf.py then llama-quantize for a GGUF to
score here (`cleanup_hillclimb.py run` with a gguf- model whose file is that GGUF).
"""

from __future__ import annotations

import argparse
import json
import random
import sys
import time
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
sys.path.insert(0, str(Path(__file__).parents[2]))
import cleanup_hillclimb as hc

SETS = ("train", "v2-train", "v2-train-extra")  # synthetic training splits; never dev or Voice Arena


def examples(variant_name: str = "casual") -> list[dict]:
    """(chunk, target) pairs whose target the guard leaves as it is: single-chunk drafts only, since
    a target is written for the whole draft."""
    from v2t import backends

    variant = hc.get_variant(variant_name)
    out = []
    for name in SETS:
        for it in hc.load_set(name):
            chunks = backends.chunk_text(it["draft"])
            target = it["intended"].strip()
            if len(chunks) == 1 and hc.guard(variant, chunks[0], target) == target:
                out.append({"id": it["id"], "chunk": chunks[0], "target": target})
    return out


def messages(variant: hc.Variant, chunk: str) -> list[dict]:
    out = [{"role": "system", "content": variant.system}]
    for raw, clean in variant.examples:
        out += [{"role": "user", "content": raw}, {"role": "assistant", "content": clean}]
    return out + [{"role": "user", "content": chunk}]


def cmd_data(a) -> None:
    rows = examples(a.variant)
    out = Path(a.out).expanduser()
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text("".join(json.dumps(r) + "\n" for r in rows))
    print(f"{len(rows)} examples whose target the guard keeps -> {out}")


def encode(tok, variant: hc.Variant, row: dict) -> tuple[list[int], list[int]]:
    """Token ids for prompt + target + end of turn, and labels that score only the answer."""
    text = tok.apply_chat_template(messages(variant, row["chunk"]), add_generation_prompt=True,
                                   enable_thinking=False, tokenize=False)
    prompt = tok.encode(text, add_special_tokens=False)
    answer = tok.encode(row["target"] + "<|im_end|>", add_special_tokens=False)
    return prompt + answer, [-100] * len(prompt) + answer


def load_text_model(base: str):
    import torch
    from transformers import AutoModelForCausalLM, AutoTokenizer

    tok = AutoTokenizer.from_pretrained(base)
    model = AutoModelForCausalLM.from_pretrained(base, dtype=torch.float32)
    return tok, model


def cmd_train(a) -> None:
    import torch
    from peft import LoraConfig, get_peft_model

    torch.manual_seed(0)
    variant = hc.get_variant(a.variant)
    rows = [json.loads(line) for line in Path(a.data).expanduser().read_text().splitlines()]
    if a.limit:
        rows = rows[: a.limit]
    tok, model = load_text_model(a.base)
    config = LoraConfig(r=a.rank, lora_alpha=2 * a.rank, lora_dropout=0.05, task_type="CAUSAL_LM",
                        target_modules="all-linear")
    model = get_peft_model(model, config)
    model.print_trainable_parameters()
    data = [encode(tok, variant, r) for r in rows]
    opt = torch.optim.AdamW([p for p in model.parameters() if p.requires_grad], lr=a.lr)
    out = Path(a.out).expanduser()
    out.mkdir(parents=True, exist_ok=True)
    log = open(out / "train.log", "a")
    steps = a.epochs * len(data)
    sched = torch.optim.lr_scheduler.LambdaLR(opt, lambda s: min(1.0, (s + 1) / 10) * max(0.0, 1 - s / steps))
    step = 0
    for epoch in range(1, a.epochs + 1):
        order = list(range(len(data)))
        random.Random(epoch).shuffle(order)
        model.train()
        total, started = 0.0, time.time()
        for i in order:
            ids, labels = data[i]
            loss = model(input_ids=torch.tensor([ids]), labels=torch.tensor([labels])).loss
            loss.backward()
            torch.nn.utils.clip_grad_norm_(model.parameters(), 1.0)
            opt.step()
            sched.step()
            opt.zero_grad()
            total += loss.item()
            step += 1
            if step % 10 == 0:
                rec = {"epoch": epoch, "step": step, "loss": round(total / (order.index(i) + 1), 4),
                       "seconds": round(time.time() - started, 1)}
                print(json.dumps(rec), flush=True)
                log.write(json.dumps(rec) + "\n")
                log.flush()
        model.save_pretrained(out / f"epoch{epoch}")
        print(f"epoch {epoch}: mean loss {total / len(data):.4f}, {time.time() - started:.0f} s", flush=True)


def cmd_merge(a) -> None:
    """The adapter merged into the base, written in the base checkpoint's own layout (its config and
    every file but the weights, its vision and multi-token heads untouched): transformers saves the
    text model alone as `qwen3_5_text`, which mlx-lm 0.31 does not load, while the base's `qwen3_5`
    layout converts to MLX and GGUF like the published builds."""
    import shutil

    from huggingface_hub import snapshot_download
    from peft import PeftModel
    from safetensors import safe_open
    from safetensors.torch import save_file

    _tok, model = load_text_model(a.base)
    model = PeftModel.from_pretrained(model, str(Path(a.adapter).expanduser())).merge_and_unload()
    base_dir = Path(snapshot_download(a.base))
    out = Path(a.out).expanduser()
    out.mkdir(parents=True, exist_ok=True)
    tensors = {}
    for shard in sorted(base_dir.glob("*.safetensors")):
        with safe_open(shard, "pt") as f:
            tensors.update({k: f.get_tensor(k) for k in f.keys()})
    try:
        tensors = place_in_base(tensors, model.state_dict(), lambda v, like: v.to(like.dtype).contiguous())
    except KeyError as error:
        sys.exit(str(error))
    save_file(tensors, out / "model.safetensors", metadata={"format": "pt"})
    for f in base_dir.iterdir():
        if f.suffix != ".safetensors" and not f.name.endswith(".index.json") and f.is_file():
            shutil.copy(f, out / f.name)
    print(f"merged the adapter into the base layout -> {out}")


def place_in_base(base: dict, merged: dict, cast) -> dict:
    """The base checkpoint's tensors with the merged text model's in their place. The text model's
    names in memory ("model.layers.0…") sit under "model.language_model." in the base; the tied
    output layer has no tensor of its own there; every other base tensor (vision, multi-token
    prediction) is kept as it is. `cast(merged_tensor, base_tensor)` converts to the base's dtype."""
    out = dict(base)
    named = {k.replace("model.", "model.language_model.", 1) if k.startswith("model.") else k: v
             for k, v in merged.items()}
    missing = [k for k in named if k not in base and k != "lm_head.weight"]
    if missing:
        raise KeyError(f"{len(missing)} merged weights have no place in the base checkpoint: {missing[:3]}")
    for k, v in named.items():
        if k in base:
            out[k] = cast(v, base[k])
    return out


def main() -> None:
    p = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    sub = p.add_subparsers(dest="cmd", required=True)
    d = sub.add_parser("data")
    d.add_argument("--variant", default="casual")
    d.add_argument("--out", default=str(hc.ROOT / "distil" / "train.jsonl"))
    d.set_defaults(fn=cmd_data)
    t = sub.add_parser("train")
    t.add_argument("--base", default="Qwen/Qwen3.5-0.8B")
    t.add_argument("--variant", default="casual")
    t.add_argument("--data", default=str(hc.ROOT / "distil" / "train.jsonl"))
    t.add_argument("--out", required=True)
    t.add_argument("--epochs", type=int, default=3)
    t.add_argument("--rank", type=int, default=16)
    t.add_argument("--lr", type=float, default=2e-4)
    t.add_argument("--limit", type=int, help="first N examples only (a smoke run)")
    t.set_defaults(fn=cmd_train)
    m = sub.add_parser("merge")
    m.add_argument("--base", default="Qwen/Qwen3.5-0.8B")
    m.add_argument("--adapter", required=True)
    m.add_argument("--out", required=True)
    m.set_defaults(fn=cmd_merge)
    a = p.parse_args()
    a.fn(a)


if __name__ == "__main__":
    main()
