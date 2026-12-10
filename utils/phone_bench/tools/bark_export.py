#!/usr/bin/env python3
"""Export Bark 3.0's decoder and int8 Core ML encoder for the iPhone bench (#72).

Flattens `decoder.npz` into one float32 blob (`decoder.f32`) plus `decoder.json`,
copies `vocab.json`, re-saves `BarkEncoder.mlpackage` from palettised+sparse weights
to per-channel symmetric int8 (deduplicating shared weights across `w8`/`w15`), and
compiles it to `BarkEncoder.mlmodelc` with `xcrun coremlcompiler compile`.

The shipped palettised encoder takes ~288 s to compile on iPhone ANE (and gets
killed for memory on GPU at 3.5 min). Re-saving to int8 cuts iPhone ANE first load
to ~25 s (0.27 GB peak) and Mac ANE `w8` first load from 114 s to ~11 s with the
same WER (#72).

    uv run utils/phone_bench/tools/bark_export.py <Underdog-Bark-3.0>/coreml/ane Res/bark
"""
import argparse
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

import numpy as np

DEFAULT_FUNCTIONS = ("w8", "w15")


def export_decoder(src: Path, dst: Path) -> dict[str, dict]:
    """Flatten `src/decoder.npz` into `dst/decoder.f32` + `dst/decoder.json` and copy `vocab.json`."""
    src, dst = Path(src), Path(dst)
    dst.mkdir(parents=True, exist_ok=True)
    with np.load(src / "decoder.npz") as z:

        def weight(k: str) -> np.ndarray:
            """int8 weights carry a per-row scale; the Swift decoder reads plain float32."""
            if k + ".q" in z:
                return z[k + ".q"].astype(np.float32) * z[k + ".s"].astype(np.float32)[:, None]
            return z[k].astype(np.float32)

        names = [
            "decoder.embedding.weight",
            "decoder.decoder_projector.weight",
            "decoder.decoder_projector.bias",
            "joint.head.weight",
            "joint.head.bias",
            "mel_filters",
        ]
        for i in range(2):
            names += [
                f"decoder.lstm.weight_ih_l{i}",
                f"decoder.lstm.weight_hh_l{i}",
                f"decoder.lstm.bias_ih_l{i}",
                f"decoder.lstm.bias_hh_l{i}",
            ]
        index: dict[str, dict] = {}
        off = 0
        tmp_blob = dst / f".decoder.f32.tmp-{os.getpid()}"
        try:
            with tmp_blob.open("wb") as f:
                for n in names:
                    a = np.ascontiguousarray(weight(n))
                    f.write(a.tobytes())
                    index[n] = {"offset": off, "shape": list(a.shape)}
                    off += a.size
            os.replace(tmp_blob, dst / "decoder.f32")
        except Exception:
            tmp_blob.unlink(missing_ok=True)
            raise
    (dst / "decoder.json").write_text(json.dumps(index))
    shutil.copy2(src / "vocab.json", dst / "vocab.json")
    return index


def resave_encoder(
    src_pkg: Path,
    dst_pkg: Path,
    *,
    precision: str = "int8",
    functions: tuple[str, ...] = DEFAULT_FUNCTIONS,
) -> Path:
    """Re-save Bark 3.0's multifunction Core ML encoder with plain int8 or fp16 weights.

    coremltools 9's `decompress_weights` and `linear_quantize_weights` refuse
    multifunction models, so each function (`w8`, `w15`) is decompressed and
    quantised separately as `main`, then recombined with `save_multifunction`
    (which deduplicates shared weights).
    """
    if precision not in ("int8", "fp16"):
        raise ValueError(f"unsupported precision {precision!r}; choose 'int8' or 'fp16'")
    import coremltools as ct
    import coremltools.optimize.coreml as cto
    from coremltools.converters.mil.converter import mil_convert
    from coremltools.models.utils import _apply_graph_pass
    from coremltools.optimize.coreml._quantization_passes import WeightDecompressor

    src_pkg, dst_pkg = Path(src_pkg), Path(dst_pkg)
    if not src_pkg.exists():
        raise FileNotFoundError(f"encoder package missing: {src_pkg}")
    if dst_pkg.suffix != ".mlpackage":
        raise ValueError(f"destination path must end in .mlpackage: {dst_pkg}")
    model = ct.models.MLModel(str(src_pkg), skip_model_load=True)
    spec_version = model.get_spec().specificationVersion

    dst_pkg.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="bark-resave-") as tmp:
        tmp_dir = Path(tmp)
        parts: dict[str, Path] = {}
        for fn in functions:
            t0 = time.perf_counter()
            prog = _apply_graph_pass(
                model,
                WeightDecompressor(op_selector=lambda op: True),
                skip_model_load=True,
                return_pymil_prog=True,
            )
            if fn not in prog.functions:
                raise ValueError(f"{src_pkg} has no function {fn!r} (found: {sorted(prog.functions)})")
            for other in [k for k in prog.functions if k != fn]:
                del prog.functions[other]
            prog.functions["main"] = prog.functions.pop(fn)
            prog.default_function_name = "main"
            single = mil_convert(
                prog,
                convert_to="mlprogram",
                convert_from="milinternal",
                specification_version=spec_version,
                compute_units=ct.ComputeUnit.ALL,
                skip_model_load=True,
            )
            if precision == "int8":
                single = cto.linear_quantize_weights(
                    single,
                    cto.OptimizationConfig(
                        global_config=cto.OpLinearQuantizerConfig(
                            mode="linear_symmetric",
                            dtype="int8",
                            granularity="per_channel",
                        )
                    ),
                )
            part_path = tmp_dir / f"single-{precision}-{fn}.mlpackage"
            single.save(str(part_path))
            parts[fn] = part_path
            print(f"resave {precision} {fn}: {time.perf_counter() - t0:.1f}s", flush=True)

        desc = ct.utils.MultiFunctionDescriptor()
        for fn, part_path in parts.items():
            desc.add_function(str(part_path), src_function_name="main", target_function_name=fn)
        desc.default_function_name = functions[0]

        # coremltools' save_multifunction calls MLModel.save, which requires a .mlpackage extension
        staged = dst_pkg.parent / f".{dst_pkg.stem}.tmp-{os.getpid()}.mlpackage"
        if staged.exists():
            shutil.rmtree(staged)
        try:
            ct.utils.save_multifunction(desc, str(staged))
            _replace_dir(staged, dst_pkg)
        except Exception:
            if staged.exists():
                shutil.rmtree(staged)
            raise
    return dst_pkg


def _replace_dir(staged: Path, target: Path) -> None:
    """Replace directory `target` with `staged`, restoring `target` if the final rename fails."""
    backup = None
    if target.exists():
        backup = target.parent / f".{target.name}.old-{os.getpid()}"
        if backup.exists():
            shutil.rmtree(backup)
        target.rename(backup)
    try:
        staged.rename(target)
    except Exception:
        if backup is not None and backup.exists() and not target.exists():
            backup.rename(target)
        raise
    if backup is not None and backup.exists():
        shutil.rmtree(backup)


def compile_encoder(mlpackage: Path, dst_dir: Path) -> Path:
    """Compile `mlpackage` into `dst_dir/BarkEncoder.mlmodelc` using `xcrun coremlcompiler`."""
    mlpackage, dst_dir = Path(mlpackage), Path(dst_dir)
    dst_dir.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="bark-compile-", dir=dst_dir) as tmp:
        tmp_dir = Path(tmp)
        subprocess.run(
            ["xcrun", "coremlcompiler", "compile", str(mlpackage), str(tmp_dir)],
            check=True,
        )
        compiled = tmp_dir / f"{mlpackage.stem}.mlmodelc"
        if not compiled.is_dir():
            candidates = sorted(tmp_dir.glob("*.mlmodelc"))
            if len(candidates) != 1:
                raise RuntimeError(f"expected one .mlmodelc in {tmp_dir}, found {candidates}")
            compiled = candidates[0]
        target = dst_dir / "BarkEncoder.mlmodelc"
        _replace_dir(compiled, target)
    return target


def export_bark(
    src: Path,
    dst: Path,
    *,
    precision: str = "int8",
    decoder: bool = True,
    encoder: bool = True,
    mlpackage_out: Path | None = None,
) -> None:
    """Export Bark 3.0's decoder and compiled Core ML encoder into `dst`."""
    src, dst = Path(src).expanduser(), Path(dst).expanduser()
    if decoder:
        index = export_decoder(src, dst)
        print({k: v["shape"] for k, v in index.items()})
    if encoder:
        src_pkg = src / "BarkEncoder.mlpackage"
        if not src_pkg.exists():
            raise SystemExit(f"missing {src_pkg}")
        if precision == "raw":
            if mlpackage_out is not None:
                _copy_pkg(src_pkg, mlpackage_out)
            out = compile_encoder(src_pkg, dst)
        elif mlpackage_out is not None:
            pkg = resave_encoder(src_pkg, mlpackage_out, precision=precision)
            out = compile_encoder(pkg, dst)
        else:
            with tempfile.TemporaryDirectory(prefix="bark-pkg-") as tmp:
                pkg = resave_encoder(src_pkg, Path(tmp) / "BarkEncoder.mlpackage", precision=precision)
                out = compile_encoder(pkg, dst)
        print(f"compiled {precision} encoder: {out}")


def _copy_pkg(src_pkg: Path, dst_pkg: Path) -> None:
    dst_pkg.parent.mkdir(parents=True, exist_ok=True)
    staged = dst_pkg.parent / f".{dst_pkg.name}.tmp-{os.getpid()}"
    if staged.exists():
        shutil.rmtree(staged)
    try:
        shutil.copytree(src_pkg, staged)
        _replace_dir(staged, dst_pkg)
    except Exception:
        if staged.exists():
            shutil.rmtree(staged)
        raise


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("src", type=Path, help="<Underdog-Bark-3.0>/coreml/ane folder")
    ap.add_argument("dst", type=Path, help="output folder (e.g. Res/bark)")
    ap.add_argument(
        "--precision",
        choices=("int8", "fp16", "raw"),
        default="int8",
        help="encoder weight format (default: int8; raw compiles the palettised package as-is)",
    )
    ap.add_argument("--decoder-only", action="store_true", help="only export decoder.f32, decoder.json and vocab.json")
    ap.add_argument("--encoder-only", action="store_true", help="only re-save and compile BarkEncoder.mlmodelc")
    ap.add_argument(
        "--mlpackage-out",
        type=Path,
        help="also keep the re-saved .mlpackage at this path (e.g. for bark_coreml.py on the Mac)",
    )
    a = ap.parse_args(argv)
    if a.decoder_only and a.encoder_only:
        ap.error("cannot combine --decoder-only and --encoder-only")
    export_bark(
        a.src,
        a.dst,
        precision=a.precision,
        decoder=not a.encoder_only,
        encoder=not a.decoder_only,
        mlpackage_out=a.mlpackage_out,
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
