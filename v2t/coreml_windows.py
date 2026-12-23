"""Weight-shared smaller-window Core ML encoder functions for Parakeet v3 (#92).

FluidInference ships Parakeet v3's Core ML encoder (`Encoder_v2.mlmodelc`) with one
fixed 15 s window (1501 mel frames -> 188 encoder frames), so a 3 s dictation pays
for 15 s of encoder compute. Because Parakeet v3's FastConformer uses full
bidirectional attention with a center-symmetric relative positional encoding
(`[1, 8, 128, 375]` pre-folded in `model.mil`) and masks out padded frames in every
attention and depthwise-conv layer, slicing the sequence dimension to 501 frames
(5 s -> 63 encoder frames) or 801 frames (8 s -> 101 encoder frames) and center-slicing
the relative-position table produces bit-for-bit identical encoder outputs on every
valid frame while cutting end-to-end short-dictation wait nearly in half.

This module rebuilds a multifunction Core ML package (`w5` and `w8`) directly from the
already-downloaded `Encoder_v2.mlmodelc/model.mil` and hardlinks its `weights/weight.bin`
(only ~1.5 MB extra disk, zero PyTorch/NeMo dependencies, zero extra downloads).
"""

from __future__ import annotations

import fcntl
import hashlib
import json
import os
import platform
import re
import shutil
import tempfile
import uuid
from pathlib import Path

import numpy as np

# (function_name, mel_frames) ordered shortest-first.
# Preprocessor emits `floor(samples / 160) + 1` frames, so 5.0 s = 80,000 samples -> 501
# mel frames (63 encoder frames) and 8.0 s = 128,000 samples -> 801 mel frames (101).
SHORT_WINDOWS: tuple[tuple[str, int], ...] = (("w5", 501), ("w8", 801))
SHORT_FORMAT_VERSION = "1"
BASE_MEL_FRAMES = 1501
BASE_ENC_FRAMES = 188
BASE_REL_POS_LEN = 2 * BASE_ENC_FRAMES - 1  # 375 (center index 187 = distance 0)

# Bark 3.0 Pro ships a multifunction fp16 encoder (`full15` + `short8`), where `short8`
# declares a 1501-frame mel input and slices to 801 frames (8.0 s) inside MIL. v2t
# quantises both functions to weight-shared per-channel symmetric int8 during its
# one-time local compile, keeping `full15` as the default function (#92).
BARK_PRO_FUNCTIONS: tuple[str, ...] = ("full15", "short8")
BARK_PRO_DEFAULT_FUNCTION = "full15"
BARK_PRO_SHORT_MAX_FRAMES = 801

_HEADER_SIG = (
    "func main<ios17>(tensor<fp32, [1, 128, 1501]> mel, tensor<int32, [1]> mel_length)"
)
_BARK_SHORT8_RE = re.compile(
    r"func\s+short8<ios\d+>\(\s*tensor<fp32,\s*\[1,\s*128,\s*(\d+)\]>\s+mel\s*,"
    r"\s*tensor<int32,\s*\[1\]>\s+mel_length\s*\)"
)
_TYPED_VAL_RE = re.compile(r"tensor<([a-z0-9]+),\s*\[([^\]]*)\]>\((.*)\)$", re.DOTALL)
_BLOB_RE = re.compile(
    r'BLOBFILE\(path\s*=\s*tensor<string,\s*\[\]>\("([^"]+)"\),\s*'
    r"offset\s*=\s*tensor<uint64,\s*\[\]>\((\d+)\)\)"
)
_OUT_DECL_RE = re.compile(r"tensor<([a-z0-9]+),\s*\[([^\]]*)\]>\s+([A-Za-z0-9_]+)")
_OP_CALL_RE = re.compile(r"^([a-z0-9_]+)\((.*)\)\[(.*)\];$", re.DOTALL)


def _macos_major() -> int:
    """Major macOS version (0 on non-Darwin); multifunction Core ML requires macOS 15+."""
    if platform.system() != "Darwin":
        return 0
    ver = platform.mac_ver()[0]
    try:
        return int(ver.split(".", 1)[0])
    except ValueError:
        return 0


def short_encoder_root() -> Path:
    """Root folder under V2T_HOME holding immutable fingerprint-keyed short encoders."""
    from .config import home

    return home() / "models" / "parakeet-v3-short-windows"


def short_encoder_dir(fingerprint: str) -> Path:
    """Immutable cache path for the compiled short-window encoder matching `fingerprint`."""
    return short_encoder_root() / fingerprint / "Encoder_v2_short.mlmodelc"


def _source_encoder(folder: Path) -> Path:
    return folder / "Encoder_v2.mlmodelc"


def builtin_short_windows(folder: Path) -> tuple[tuple[str, int, int], ...]:
    """Built-in multifunction short windows already present in `folder/Encoder_v2.mlmodelc`.

    Returns `((func_name, max_mel_frames, input_mel_frames), ...)` ordered shortest-first.
    Bark 3.0 Pro ships `short8` inside `Encoder_v2.mlmodelc` declaring `[1, 128, 1501]` mel
    input (slicing to 801 frames inside MIL); returning `input_mel_frames` lets
    `CoreMLParakeet.window()` pass the exact tensor width the function expects.
    """
    if _macos_major() < 15:
        return ()
    mil_path = _source_encoder(folder) / "model.mil"
    if not mil_path.is_file():
        return ()
    try:
        with mil_path.open("r", encoding="utf-8", errors="replace") as f:
            for line in f:
                if "func short8" not in line:
                    continue
                m = _BARK_SHORT8_RE.search(line)
                if m:
                    input_frames = int(m.group(1))
                    if input_frames >= BARK_PRO_SHORT_MAX_FRAMES:
                        return (("short8", BARK_PRO_SHORT_MAX_FRAMES, input_frames),)
    except OSError:
        return ()
    return ()


def _replace_dir(staged: Path, target: Path) -> None:
    """Atomically replace directory `target` with `staged`, restoring on failure."""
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


def quantize_multifunction_int8(
    src_pkg: Path,
    dst_pkg: Path,
    *,
    functions: tuple[str, ...] = BARK_PRO_FUNCTIONS,
    default_function: str = BARK_PRO_DEFAULT_FUNCTION,
    work_dir: Path | None = None,
) -> Path:
    """Re-save a multifunction `.mlpackage` (e.g. Bark 3.0 Pro's `Encoder.mlpackage`)
    with weight-shared per-channel symmetric int8 weights.

    coremltools 9's `linear_quantize_weights` refuses multifunction models directly, so
    each function is split out as `main`, quantised to per-channel symmetric int8, and
    recombined with `save_multifunction` (which deduplicates shared weights across
    `full15` and `short8`, cutting Bark 3.0 Pro's encoder from 1,197 MB to 600 MB).
    """
    if default_function not in functions:
        raise ValueError(f"default_function {default_function!r} must be in {functions!r}")
    src_pkg, dst_pkg = Path(src_pkg), Path(dst_pkg)
    if not src_pkg.exists():
        raise FileNotFoundError(f"encoder package missing: {src_pkg}")
    if dst_pkg.suffix != ".mlpackage":
        raise ValueError(f"destination path must end in .mlpackage: {dst_pkg}")

    from .coreml import _import_coremltools

    ct = _import_coremltools(require_native=False)
    import coremltools.optimize.coreml as cto
    from coremltools.converters.mil.converter import mil_convert
    from coremltools.models.utils import _apply_graph_pass
    from coremltools.optimize.coreml._quantization_passes import WeightDecompressor

    model = ct.models.MLModel(str(src_pkg), skip_model_load=True)
    spec_version = model.get_spec().specificationVersion

    dst_pkg.parent.mkdir(parents=True, exist_ok=True)
    if work_dir is not None:
        work_dir = Path(work_dir)
        shutil.rmtree(work_dir, ignore_errors=True)
        work_dir.mkdir(parents=True, exist_ok=True)
        owned_tmp = None
        tmp_dir = work_dir
    else:
        owned_tmp = tempfile.TemporaryDirectory(
            prefix=f".{dst_pkg.stem}-work-", dir=dst_pkg.parent
        )
        tmp_dir = Path(owned_tmp.name)

    try:
        parts: dict[str, Path] = {}
        for fn in functions:
            prog = _apply_graph_pass(
                model,
                WeightDecompressor(op_selector=lambda op: True),
                skip_model_load=True,
                return_pymil_prog=True,
            )
            if fn not in prog.functions:
                raise ValueError(
                    f"{src_pkg} has no function {fn!r} (found: {sorted(prog.functions)})"
                )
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
            part_path = tmp_dir / f"single-int8-{fn}.mlpackage"
            single.save(str(part_path))
            parts[fn] = part_path
            del prog, single

        desc = ct.utils.MultiFunctionDescriptor()
        for fn, part_path in parts.items():
            desc.add_function(str(part_path), src_function_name="main", target_function_name=fn)
        desc.default_function_name = default_function

        # Stage inside tmp_dir (same filesystem as dst_pkg, covered by caller's work_dir
        # cleanup on SIGKILL) while keeping the .mlpackage suffix save_multifunction checks.
        staged = tmp_dir / f"{dst_pkg.stem}.staged.mlpackage"
        if staged.exists():
            shutil.rmtree(staged)
        ct.utils.save_multifunction(desc, str(staged))
        _replace_dir(staged, dst_pkg)
    finally:
        if owned_tmp is not None:
            owned_tmp.cleanup()
        else:
            shutil.rmtree(tmp_dir, ignore_errors=True)
    return dst_pkg


def can_build_short_windows(folder: Path) -> bool:
    """Whether `folder/Encoder_v2.mlmodelc` is a supported 15 s Parakeet v3 MIL encoder
    on a macOS 15+ host that supports multifunction Core ML models."""
    if _macos_major() < 15:
        return False
    src_enc = _source_encoder(folder)
    mil_path = src_enc / "model.mil"
    weight_path = src_enc / "weights" / "weight.bin"
    if not mil_path.is_file() or not weight_path.is_file():
        return False
    try:
        with mil_path.open("r", encoding="utf-8", errors="replace") as f:
            head = f.read(1024)
    except OSError:
        return False
    return _HEADER_SIG in head


def _fingerprint_with_weight_sha(
    src_enc: Path,
    windows: tuple[tuple[str, int], ...] = SHORT_WINDOWS,
    record: Path | None = None,
) -> tuple[str, str] | None:
    """Return `(fingerprint, weight_sha256)` for `src_enc`'s MIL, weights, and window set.

    With `record`, the weights are read only when that file does not already hold their
    digest for the same file, size and date.
    """
    mil_path = src_enc / "model.mil"
    weight_path = src_enc / "weights" / "weight.bin"
    try:
        mil_bytes = mil_path.read_bytes()
        weight_sha = _recorded_sha256(weight_path.resolve(), record)
    except OSError:
        return None
    h = hashlib.sha256()
    h.update(f"v{SHORT_FORMAT_VERSION}:{windows}:{weight_sha}:".encode())
    h.update(mil_bytes)
    return h.hexdigest(), weight_sha


def source_fingerprint(
    src_enc: Path, windows: tuple[tuple[str, int], ...] = SHORT_WINDOWS
) -> str | None:
    """Stable content-addressed cache key for `src_enc`'s MIL program, weights, and window set."""
    res = _fingerprint_with_weight_sha(src_enc, windows=windows)
    return None if res is None else res[0]


def short_encoder_ready(target: Path, fingerprint: str) -> bool:
    """True when `target` holds a complete compiled multifunction model matching `fingerprint`."""
    try:
        return (
            (target / "fingerprint").read_text().strip() == fingerprint
            and (target / "coremldata.bin").is_file()
            and (target / "model.mil").is_file()
            and (target / "weights" / "weight.bin").is_file()
        )
    except OSError:
        return False


def _subsampled_dims(mel_frames: int) -> tuple[int, int, int]:
    """Output time dimensions across Parakeet's three stride-2, pad-1 subsampling convs."""
    m1 = (mel_frames - 1) // 2 + 1
    m2 = (m1 - 1) // 2 + 1
    t = (m2 - 1) // 2 + 1
    return m1, m2, t


def _remap_shape(shape: list[int], mel_frames: int, m1: int, m2: int, t: int) -> list[int]:
    """Map an Encoder_v2 (1501 -> 751 -> 376 -> 188) shape to (mel_frames -> m1 -> m2 -> t)."""
    if mel_frames == BASE_MEL_FRAMES:
        return list(shape)
    pos = 2 * t - 1
    pos_pad = 2 * t
    conv_pad = t + 8
    out = list(shape)
    exact = {
        (1, 128, 1501): [1, 128, mel_frames],
        (1, 1501, 128): [1, mel_frames, 128],
        (1, 1, 1501, 128): [1, 1, mel_frames, 128],
        (1, 256, 751, 64): [1, 256, m1, 64],
        (1, 256, 376, 32): [1, 256, m2, 32],
        (1, 256, 188, 16): [1, 256, t, 16],
        (1, 188, 256, 16): [1, t, 256, 16],
        (1, 8, 188, 376): [1, 8, t, pos_pad],
        (1, 8, 376, 188): [1, 8, pos_pad, t],
        (1, 8, 375, 188): [1, 8, pos, t],
        (1, 8, 188, 375): [1, 8, t, pos],
        (1, 1024, 196): [1, 1024, conv_pad],
        # Relative-pos dequantize stays 375; a center slice_by_index immediately trims it to 2*t - 1.
        (1, 8, 128, 375): [1, 8, 128, 375],
    }
    if tuple(out) in exact:
        return exact[tuple(out)]
    return [t if d == BASE_ENC_FRAMES else d for d in out]


def _split_top_level(text: str) -> list[str]:
    parts, depth, in_str, start = [], 0, False, 0
    for i, ch in enumerate(text):
        if ch == '"':
            in_str = not in_str
        elif not in_str:
            if ch in "([<":
                depth += 1
            elif ch in ")]>":
                depth -= 1
            elif ch == "," and depth == 0:
                parts.append(text[start:i].strip())
                start = i + 1
    tail = text[start:].strip()
    if tail:
        parts.append(tail)
    return parts


def _parse_scalar(dtype_str: str, tok: str):
    tok = tok.strip()
    if dtype_str == "string":
        if not (tok.startswith('"') and tok.endswith('"')):
            raise ValueError(f"bad MIL string literal: {tok!r}")
        return tok[1:-1]
    if dtype_str == "bool":
        return tok == "true"
    if dtype_str in ("int32", "int64", "int8", "uint64", "uint32", "uint8"):
        return int(tok)
    if dtype_str in ("fp16", "fp32"):
        return float.fromhex(tok) if ("0x" in tok or "0X" in tok) else float(tok)
    raise ValueError(f"unsupported MIL scalar dtype {dtype_str!r}")


def _parse_flat_values(dtype_str: str, body: str) -> list:
    body = body.strip()
    if not body:
        return []
    if dtype_str == "string":
        return re.findall(r'"([^"]*)"', body)
    cleaned = body.replace("[", "").replace("]", "")
    return [_parse_scalar(dtype_str, part) for part in cleaned.split(",") if part.strip()]


def _parse_typed_value(expr: str) -> tuple[str, list[int], str, object]:
    m = _TYPED_VAL_RE.match(expr.strip())
    if not m:
        raise ValueError(f"cannot parse MIL typed value: {expr[:120]!r}")
    dtype_str = m.group(1)
    shape = [int(x) for x in m.group(2).split(",") if x.strip()]
    inner = m.group(3).strip()
    bm = _BLOB_RE.match(inner)
    if bm:
        return dtype_str, shape, "blob", (bm.group(1), int(bm.group(2)))
    return dtype_str, shape, "imm", inner


def _build_function(mil_lines: list[str], func_name: str, mel_frames: int):
    """Parse `Encoder_v2.mlmodelc/model.mil` into one MIL_pb2.Function resized to `mel_frames`."""
    from coremltools.proto import MIL_pb2, Model_pb2

    dtype_map = {
        "bool": MIL_pb2.BOOL,
        "string": MIL_pb2.STRING,
        "fp16": MIL_pb2.FLOAT16,
        "fp32": MIL_pb2.FLOAT32,
        "int8": MIL_pb2.INT8,
        "int32": MIL_pb2.INT32,
        "int64": MIL_pb2.INT64,
        "uint8": MIL_pb2.UINT8,
        "uint32": MIL_pb2.UINT32,
        "uint64": MIL_pb2.UINT64,
    }

    def tensor_type(dtype_str: str, shape: list[int]) -> MIL_pb2.ValueType:
        vt = MIL_pb2.ValueType()
        vt.tensorType.dataType = dtype_map[dtype_str]
        vt.tensorType.rank = len(shape)
        for d in shape:
            dim = vt.tensorType.dimensions.add()
            dim.constant.size = d
        return vt

    def immediate_value(dtype_str: str, shape: list[int], flat_vals: list) -> MIL_pb2.Value:
        v = MIL_pb2.Value()
        v.type.CopyFrom(tensor_type(dtype_str, shape))
        tv = v.immediateValue.tensor
        if dtype_str == "fp16":
            tv.bytes.values = np.array(flat_vals, dtype=np.float16).tobytes()
        elif dtype_str == "fp32":
            tv.floats.values.extend(flat_vals)
        elif dtype_str == "int32":
            tv.ints.values.extend(flat_vals)
        elif dtype_str == "int8":
            tv.bytes.values = np.array(flat_vals, dtype=np.int8).tobytes()
        elif dtype_str == "uint64":
            tv.longInts.values.extend(flat_vals)
        elif dtype_str == "bool":
            tv.bools.values.extend(flat_vals)
        elif dtype_str == "string":
            tv.strings.values.extend(flat_vals)
        else:
            raise ValueError(f"unsupported immediate MIL dtype: {dtype_str}")
        return v

    def blob_value(dtype_str: str, shape: list[int], path: str, offset: int) -> MIL_pb2.Value:
        v = MIL_pb2.Value()
        v.type.CopyFrom(tensor_type(dtype_str, shape))
        v.blobFileValue.fileName = path
        v.blobFileValue.offset = offset
        return v

    if mel_frames >= BASE_MEL_FRAMES or mel_frames < 17:
        raise ValueError(f"short window mel_frames must be in [17, {BASE_MEL_FRAMES - 1}], got {mel_frames}")

    m1, m2, t = _subsampled_dims(mel_frames)
    pos = 2 * t - 1
    pos_pad = 2 * t
    opset = "CoreML8"

    fn = MIL_pb2.Function()
    fn.opset = opset
    in_mel = fn.inputs.add()
    in_mel.name = "mel"
    in_mel.type.CopyFrom(tensor_type("fp32", [1, 128, mel_frames]))
    in_len = fn.inputs.add()
    in_len.name = "mel_length"
    in_len.type.CopyFrom(tensor_type("int32", [1]))

    blk = fn.block_specializations[opset]
    blk.outputs.extend(["encoder", "encoder_length"])

    sliced_pos: dict[str, str] = {}
    saw_expand_dims = 0
    saw_const_7 = 0
    saw_rel_pos = 0

    for line in mil_lines:
        s = line.strip()
        if not s or s.startswith(("program(", "[buildInfo", "{", "}", "func ")):
            continue
        lhs, rhs = s.split(" = ", 1)
        outs = [
            (m.group(1), [int(x) for x in m.group(2).split(",") if x.strip()], m.group(3))
            for m in _OUT_DECL_RE.finditer(lhs)
        ]
        cm = _OP_CALL_RE.match(rhs)
        if not cm:
            raise ValueError(f"cannot parse MIL op: {rhs[:120]!r}")
        op_type, args_str, attrs_str = cm.group(1), cm.group(2), cm.group(3)

        op = blk.operations.add()
        op.type = op_type

        if args_str.strip():
            for item in _split_top_level(args_str):
                k, vname = item.split("=", 1)
                k, vname = k.strip(), vname.strip()
                vname = sliced_pos.get(vname, vname)
                op.inputs[k].arguments.add().name = vname

        is_rel_pos_dequant = (
            op_type == "constexpr_affine_dequantize"
            and len(outs) == 1
            and outs[0][1] == [1, 8, 128, BASE_REL_POS_LEN]
        )

        for odtype, oshape, oname in outs:
            new_shape = _remap_shape(oshape, mel_frames, m1, m2, t)
            if not is_rel_pos_dequant and any(
                d in (BASE_MEL_FRAMES, 751, 376, BASE_ENC_FRAMES, BASE_REL_POS_LEN, 196)
                for d in new_shape
            ):
                raise ValueError(f"unmapped base sequence dim in {oname}: {oshape} -> {new_shape}")
            o = op.outputs.add()
            o.name = oname
            o.type.CopyFrom(tensor_type(odtype, new_shape))

        out_name = outs[0][2]
        for item in _split_top_level(attrs_str):
            k, expr = item.split("=", 1)
            k = k.strip()
            dt, sh, kind, payload = _parse_typed_value(expr)
            if kind == "blob":
                bpath, boff = payload
                op.attributes[k].CopyFrom(blob_value(dt, sh, bpath, boff))
            elif op_type == "const" and k == "val":
                if out_name == "expand_dims_0":
                    saw_expand_dims += 1
                    op.attributes[k].CopyFrom(immediate_value("int32", [1, t], list(range(t))))
                    continue
                if out_name == "const_7":
                    if "false" in str(payload):
                        raise ValueError("const_7 attention mask is not all-true; refusing resize")
                    saw_const_7 += 1
                    op.attributes[k].CopyFrom(immediate_value("bool", [1, t, t], [True] * (t * t)))
                    continue
                vals = _parse_flat_values(dt, str(payload))
                if vals == [1, BASE_ENC_FRAMES, -1]:
                    vals = [1, t, -1]
                elif vals == [1, BASE_ENC_FRAMES, 1]:
                    vals = [1, t, 1]
                elif vals == [1, 8, -1, BASE_ENC_FRAMES]:
                    vals = [1, 8, -1, t]
                elif vals == [1, 8, 2 * BASE_ENC_FRAMES, BASE_ENC_FRAMES]:
                    vals = [1, 8, pos_pad, t]
                elif vals == [1, 8, BASE_ENC_FRAMES, BASE_REL_POS_LEN]:
                    vals = [1, 8, t, pos]
                elif vals == [1, 8, BASE_ENC_FRAMES, BASE_ENC_FRAMES]:
                    vals = [1, 8, t, t]
                op.attributes[k].CopyFrom(
                    immediate_value(dt, _remap_shape(sh, mel_frames, m1, m2, t), vals)
                )
            else:
                vals = _parse_flat_values(dt, str(payload))
                op.attributes[k].CopyFrom(immediate_value(dt, sh, vals))

        if is_rel_pos_dequant:
            saw_rel_pos += 1
            start_idx = BASE_ENC_FRAMES - t  # center 187 -> distances +(t-1)..0..-(t-1)
            end_idx = (BASE_ENC_FRAMES - 1) + t
            begin_name = f"{out_name}_cslice_begin"
            end_name = f"{out_name}_cslice_end"
            mask_name = f"{out_name}_cslice_mask"
            sliced_name = f"{out_name}_cslice"

            for cname, cdt, csh, cvals in (
                (begin_name, "int32", [4], [0, 0, 0, start_idx]),
                (end_name, "int32", [4], [1, 8, 128, end_idx]),
                (mask_name, "bool", [4], [True, True, True, False]),
            ):
                cop = blk.operations.add()
                cop.type = "const"
                co = cop.outputs.add()
                co.name = cname
                co.type.CopyFrom(tensor_type(cdt, csh))
                cop.attributes["name"].CopyFrom(immediate_value("string", [], [cname]))
                cop.attributes["val"].CopyFrom(immediate_value(cdt, csh, cvals))

            sop = blk.operations.add()
            sop.type = "slice_by_index"
            for sk, sv in (
                ("x", out_name),
                ("begin", begin_name),
                ("end", end_name),
                ("end_mask", mask_name),
            ):
                sop.inputs[sk].arguments.add().name = sv
            so = sop.outputs.add()
            so.name = sliced_name
            so.type.CopyFrom(tensor_type("fp16", [1, 8, 128, pos]))
            sop.attributes["name"].CopyFrom(immediate_value("string", [], [sliced_name]))
            sliced_pos[out_name] = sliced_name

    if saw_expand_dims != 1 or saw_const_7 != 1 or saw_rel_pos < 1:
        raise ValueError(
            f"unexpected Encoder_v2 MIL layout (expand_dims={saw_expand_dims}, "
            f"const_7={saw_const_7}, rel_pos={saw_rel_pos})"
        )

    fdesc = Model_pb2.FunctionDescription()
    fdesc.name = func_name
    for name, adt, shape in (
        ("mel", Model_pb2.ArrayFeatureType.FLOAT32, [1, 128, mel_frames]),
        ("mel_length", Model_pb2.ArrayFeatureType.INT32, [1]),
    ):
        inp = fdesc.input.add()
        inp.name = name
        inp.type.multiArrayType.dataType = adt
        inp.type.multiArrayType.shape.extend(shape)
    for name, adt, shape in (
        ("encoder", Model_pb2.ArrayFeatureType.FLOAT32, [1, 1024, t]),
        ("encoder_length", Model_pb2.ArrayFeatureType.INT32, [1]),
    ):
        out = fdesc.output.add()
        out.name = name
        out.type.multiArrayType.dataType = adt
        out.type.multiArrayType.shape.extend(shape)
    return fn, fdesc


def build_short_package(
    src_enc: Path,
    dst_pkg: Path,
    windows: tuple[tuple[str, int], ...] = SHORT_WINDOWS,
) -> None:
    """Build a weight-shared multifunction `.mlpackage` for `windows` from `src_enc`."""
    from coremltools.proto import Model_pb2

    mil_lines = (src_enc / "model.mil").read_text(encoding="utf-8").splitlines()
    spec = Model_pb2.Model()
    spec.specificationVersion = 9
    spec.description.defaultFunctionName = windows[-1][0]
    spec.description.metadata.shortDescription = (
        "Parakeet v3 int8-linear short-window multifunction encoder"
    )
    spec.mlProgram.version = 1

    for func_name, mel_frames in windows:
        fn, fdesc = _build_function(mil_lines, func_name, mel_frames)
        spec.mlProgram.functions[func_name].CopyFrom(fn)
        spec.description.functions.add().CopyFrom(fdesc)

    if dst_pkg.exists():
        shutil.rmtree(dst_pkg)
    data_dir = dst_pkg / "Data" / "com.apple.CoreML"
    weights_dir = data_dir / "weights"
    weights_dir.mkdir(parents=True)
    (data_dir / "model.mlmodel").write_bytes(spec.SerializeToString())

    src_weight = (src_enc / "weights" / "weight.bin").resolve()
    try:
        os.link(src_weight, weights_dir / "weight.bin")
    except OSError:
        shutil.copy2(src_weight, weights_dir / "weight.bin")

    root_id = str(uuid.uuid4()).upper()
    weights_id = str(uuid.uuid4()).upper()
    manifest = {
        "fileFormatVersion": "1.0.0",
        "itemInfoEntries": {
            root_id: {
                "author": "com.apple.CoreML",
                "description": "CoreML Model Specification",
                "name": "model.mlmodel",
                "path": "com.apple.CoreML/model.mlmodel",
            },
            weights_id: {
                "author": "com.apple.CoreML",
                "description": "CoreML Model Weights",
                "name": "weights",
                "path": "com.apple.CoreML/weights",
            },
        },
        "rootModelIdentifier": root_id,
    }
    (dst_pkg / "Manifest.json").write_text(json.dumps(manifest, indent=4))


def _file_sha256(path: Path) -> str:
    with path.open("rb") as f:
        return hashlib.file_digest(f, "sha256").hexdigest()


def _recorded_sha256(path: Path, record: Path | None) -> str:
    """`path`'s SHA-256, kept in `record` until the file's inode, size or date changes:
    reading the encoder's 594 MB took about a quarter of each start."""
    stat = path.stat()
    seen = [str(path), stat.st_ino, stat.st_size, stat.st_mtime_ns]
    if record is not None:
        try:
            *was, digest = json.loads(record.read_text())
            if was == seen and isinstance(digest, str):
                return digest
        except (OSError, ValueError, TypeError):
            pass  # no record yet, or a damaged one: read the file
    digest = _file_sha256(path)
    if record is not None:
        try:
            record.parent.mkdir(parents=True, exist_ok=True)
            staged = record.with_name(f"{record.name}.{os.getpid()}")
            staged.write_text(json.dumps([*seen, digest]))
            os.replace(staged, record)
        except OSError:
            pass  # only the next start pays
    return digest


def _deduplicate_weights(
    src_weight: Path, compiled_weight: Path, *, src_digest: str | None = None
) -> bool:
    """Replace `compiled_weight` with a hardlink to `src_weight` iff byte-identical."""
    src_real = src_weight.resolve()
    try:
        if src_real.stat().st_size != compiled_weight.stat().st_size:
            return False
        if os.path.samefile(src_real, compiled_weight):
            return True
        expected = src_digest if src_digest is not None else _file_sha256(src_real)
        if expected != _file_sha256(compiled_weight):
            return False
        tmp_link = compiled_weight.with_name(f"weight.bin.link-{os.getpid()}")
        try:
            os.link(src_real, tmp_link)
            os.replace(tmp_link, compiled_weight)
            return True
        finally:
            if tmp_link.exists():
                tmp_link.unlink(missing_ok=True)
    except OSError:
        return False


def ensure_short_encoder(
    folder: Path,
    target: Path | None = None,
    windows: tuple[tuple[str, int], ...] = SHORT_WINDOWS,
) -> Path | None:
    """Return the compiled short-window `.mlmodelc` for `folder`, building it once if needed.

    Returns None when the host or model does not support short-window rebuilding (so the
    caller keeps using the 15 s `Encoder_v2.mlmodelc`).
    """
    if not can_build_short_windows(folder):
        return None
    src_enc = _source_encoder(folder)
    record = (target.parent if target else short_encoder_root()) / "source-weights.json"
    res = _fingerprint_with_weight_sha(src_enc, windows=windows, record=record)
    if res is None:
        return None
    fp, weight_sha = res
    target = target or short_encoder_dir(fp)
    if short_encoder_ready(target, fp):
        return target

    target.parent.mkdir(parents=True, exist_ok=True)
    lock_path = target.with_name(target.name + ".lock")
    with open(lock_path, "w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        if short_encoder_ready(target, fp):
            return target
        from .coreml import _import_coremltools

        ct = _import_coremltools()
        pid = os.getpid()
        pkg = target.with_name(f"{target.stem}-pkg-{pid}.mlpackage")
        partial = target.with_name(f"{target.stem}-partial-{pid}.mlmodelc")
        backup = target.with_name(f"{target.stem}-old-{pid}.mlmodelc")
        shutil.rmtree(pkg, ignore_errors=True)
        shutil.rmtree(partial, ignore_errors=True)
        shutil.rmtree(backup, ignore_errors=True)
        try:
            build_short_package(src_enc, pkg, windows=windows)
            ct.utils.compile_model(str(pkg), str(partial))
            _deduplicate_weights(
                src_enc / "weights" / "weight.bin",
                partial / "weights" / "weight.bin",
                src_digest=weight_sha,
            )
            (partial / "fingerprint").write_text(fp + "\n")
            if target.exists():
                target.rename(backup)
            try:
                partial.rename(target)
            except Exception:
                if backup.exists() and not target.exists():
                    backup.rename(target)
                raise
            shutil.rmtree(backup, ignore_errors=True)
        finally:
            shutil.rmtree(pkg, ignore_errors=True)
            shutil.rmtree(partial, ignore_errors=True)
    return target
