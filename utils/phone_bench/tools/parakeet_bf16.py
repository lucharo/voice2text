#!/usr/bin/env python3
"""Convert a float32 Parakeet MLX snapshot to bfloat16 for the iPhone bench (#74).

mlx-community/parakeet-tdt-0.6b-v3 ships a 2.5 GB float32 model.safetensors.
mlx-audio-swift loads those float32 arrays and casts them to bf16 while both copies
are alive (~3.96 GB on the Mac), which crosses the iPhone's ~3.5 GB per-app limit
and gets killed 1 s after launch. Casting the checkpoint to bf16 once on the Mac
cuts the folder to ~1.25 GB and the loaded footprint to ~1.36 GB with the same text.

    uv run utils/phone_bench/tools/parakeet_bf16.py <src-dir-or-hf-repo> [dst-dir]

Default destination: ~/.v2t/eval/phone-models/v2t__parakeet-tdt-0.6b-v3-bf16
"""
import argparse
import json
import os
import shutil
import struct
import sys
from pathlib import Path

DEFAULT_DST = Path.home() / ".v2t/eval/phone-models/v2t__parakeet-tdt-0.6b-v3-bf16"
SKIP_NAMES = {".DS_Store", ".gitattributes"}


def safetensors_header(path: Path) -> dict:
    """Read only the JSON header of a .safetensors file (no tensor data loaded)."""
    with path.open("rb") as f:
        raw_len = f.read(8)
        if len(raw_len) != 8:
            raise ValueError(f"{path}: truncated safetensors header length")
        header_len = struct.unpack("<Q", raw_len)[0]
        raw_header = f.read(header_len)
        if len(raw_header) != header_len:
            raise ValueError(f"{path}: truncated safetensors header")
    return json.loads(raw_header.decode("utf-8"))


def safetensors_dtypes(path: Path) -> dict[str, str]:
    """Map tensor name -> safetensors dtype string (e.g. 'F32', 'BF16') without loading weights."""
    header = safetensors_header(path)
    return {
        name: info["dtype"]
        for name, info in header.items()
        if name != "__metadata__" and isinstance(info, dict) and "dtype" in info
    }


def float32_weight_bytes(folder: Path) -> int:
    """Total bytes of F32/F64 tensors across *.safetensors in `folder`."""
    total = 0
    for path in sorted(folder.glob("*.safetensors")):
        header = safetensors_header(path)
        for name, info in header.items():
            if name == "__metadata__" or not isinstance(info, dict):
                continue
            if info.get("dtype") in ("F32", "F64"):
                lo, hi = info.get("data_offsets", (0, 0))
                total += max(0, int(hi) - int(lo))
    return total


def _resolve_source(src: str) -> Path:
    path = Path(src).expanduser()
    if path.is_dir():
        return path
    if "/" in src and not src.startswith(("/", ".", "~")):
        from huggingface_hub import snapshot_download

        return Path(snapshot_download(src))
    raise SystemExit(f"source folder does not exist: {path}")


def _overlaps(a: Path, b: Path) -> bool:
    ra, rb = a.resolve(), b.resolve()
    return ra == rb or ra.is_relative_to(rb) or rb.is_relative_to(ra)


def convert_parakeet_bf16(src: Path, dst: Path, *, force: bool = False) -> dict[str, int]:
    """Cast floating-point weights in `src/*.safetensors` to bfloat16 and copy metadata into `dst`."""
    import mlx.core as mx

    src = Path(src).expanduser()
    dst = Path(dst).expanduser()
    if not src.is_dir():
        raise SystemExit(f"source folder does not exist: {src}")
    if _overlaps(src, dst):
        raise SystemExit(f"{dst} overlaps source {src}; write to a separate folder")
    if dst.exists() and not force:
        raise SystemExit(f"{dst} already exists (pass --force to replace it)")
    if not (src / "config.json").is_file():
        raise SystemExit(f"{src} is missing config.json")
    weight_files = sorted(src.glob("*.safetensors"))
    if not weight_files:
        raise SystemExit(f"{src} has no *.safetensors files")

    dst.parent.mkdir(parents=True, exist_ok=True)
    staging = dst.parent / f".{dst.name}.tmp-{os.getpid()}"
    if staging.exists():
        shutil.rmtree(staging)
    staging.mkdir(parents=True)

    src_bytes = 0
    dst_bytes = 0
    cast_count = 0
    kept_count = 0
    try:
        for item in sorted(src.iterdir()):
            if item.name.startswith(".") or item.name in SKIP_NAMES or item.suffix == ".safetensors":
                continue
            if item.is_file():
                shutil.copy2(item, staging / item.name)
            elif item.is_dir():
                shutil.copytree(item, staging / item.name, ignore=shutil.ignore_patterns(".DS_Store"))

        for wf in weight_files:
            src_bytes += wf.stat().st_size
            loaded = mx.load(str(wf), return_metadata=True)
            if isinstance(loaded, tuple):
                weights, metadata = loaded
            else:
                weights, metadata = loaded, None
            converted = {}
            for name, arr in weights.items():
                if mx.issubdtype(arr.dtype, mx.floating):
                    converted[name] = arr.astype(mx.bfloat16)
                    cast_count += 1
                else:
                    converted[name] = arr
                    kept_count += 1
            out_wf = staging / wf.name
            if metadata:
                mx.save_safetensors(str(out_wf), converted, metadata=metadata)
            else:
                mx.save_safetensors(str(out_wf), converted)
            dst_bytes += out_wf.stat().st_size
            bad = [k for k, dt in safetensors_dtypes(out_wf).items() if dt in ("F32", "F64", "F16")]
            if bad:
                raise RuntimeError(f"{out_wf.name} still has non-bf16 float tensors: {bad[:5]}")

        backup = None
        if dst.exists():
            backup = dst.parent / f".{dst.name}.old-{os.getpid()}"
            if backup.exists():
                shutil.rmtree(backup)
            dst.rename(backup)
        try:
            staging.rename(dst)
        except Exception:
            if backup is not None and backup.exists() and not dst.exists():
                backup.rename(dst)
            raise
        if backup is not None and backup.exists():
            shutil.rmtree(backup)
    except Exception:
        if staging.exists():
            shutil.rmtree(staging)
        raise

    return {
        "files": len(weight_files),
        "cast": cast_count,
        "kept": kept_count,
        "src_bytes": src_bytes,
        "dst_bytes": dst_bytes,
    }


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("src", help="local snapshot folder or Hugging Face repo id (e.g. mlx-community/parakeet-tdt-0.6b-v3)")
    ap.add_argument("dst", nargs="?", type=Path, default=DEFAULT_DST, help=f"output folder (default: {DEFAULT_DST})")
    ap.add_argument("--force", action="store_true", help="replace destination folder if it already exists")
    a = ap.parse_args(argv)
    src = _resolve_source(a.src)
    stats = convert_parakeet_bf16(src, a.dst, force=a.force)
    gb = 1024**3
    print(
        f"wrote {a.dst} ({stats['cast']} float tensors cast to bf16, {stats['kept']} kept; "
        f"{stats['src_bytes'] / gb:.2f} GB -> {stats['dst_bytes'] / gb:.2f} GB)"
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
