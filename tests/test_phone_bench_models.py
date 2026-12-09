"""Unit tests for the phone bench model-conversion and staging tools (#74, #72)."""
import json
import struct
import sys
import tempfile
import types
import unittest
from pathlib import Path
from unittest import mock

import numpy as np

PHONE_BENCH = Path(__file__).resolve().parents[1] / "utils/phone_bench"
for _p in (str(PHONE_BENCH), str(PHONE_BENCH / "tools")):
    if _p not in sys.path:
        sys.path.insert(0, _p)

import bark_export  # noqa: E402
import parakeet_bf16  # noqa: E402
import phone_common as pc  # noqa: E402
import phone_push  # noqa: E402
import stage  # noqa: E402


def _write_safetensors(path: Path, tensors: dict[str, tuple[str, list[int], int]], metadata: dict | None = None) -> None:
    """Write a minimal valid .safetensors file with declared dtypes, shapes and byte lengths."""
    header: dict = {}
    if metadata:
        header["__metadata__"] = metadata
    offset = 0
    for name, (dtype, shape, nbytes) in tensors.items():
        header[name] = {"dtype": dtype, "shape": shape, "data_offsets": [offset, offset + nbytes]}
        offset += nbytes
    raw_header = json.dumps(header).encode("utf-8")
    with path.open("wb") as f:
        f.write(struct.pack("<Q", len(raw_header)))
        f.write(raw_header)
        f.write(b"\x00" * offset)


class FakeArray:
    """Minimal mlx.core.array stand-in tracking dtype and byte length."""

    def __init__(self, dtype: str, size: int = 4):
        self.dtype = dtype
        self.size = size

    def astype(self, dtype: str) -> "FakeArray":
        return FakeArray(dtype, self.size)


def _fake_mlx_module(loaded_by_file: dict[str, tuple[dict[str, FakeArray], dict | None]]):
    """Fake mlx.core whose load/save_safetensors round-trip real safetensors headers."""
    saved: list[tuple[Path, dict[str, str], dict | None]] = []

    def load(path: str, return_metadata: bool = False):
        weights, meta = loaded_by_file[Path(path).name]
        return (weights, meta) if return_metadata else weights

    def save_safetensors(path: str, arrays: dict[str, FakeArray], metadata: dict | None = None):
        out = Path(path)
        itemsize = {"F32": 4, "F16": 2, "BF16": 2, "I32": 4, "BOOL": 1}
        spec = {
            k: (v.dtype, [v.size], v.size * itemsize[v.dtype])
            for k, v in arrays.items()
        }
        _write_safetensors(out, spec, metadata=metadata)
        saved.append((out, {k: v.dtype for k, v in arrays.items()}, metadata))

    fake_mx = types.SimpleNamespace(
        floating="floating",
        bfloat16="BF16",
        issubdtype=lambda dt, kind: kind == "floating" and dt in ("F32", "F64", "F16", "BF16"),
        load=load,
        save_safetensors=save_safetensors,
    )
    return {"mlx": types.SimpleNamespace(core=fake_mx), "mlx.core": fake_mx}, saved


class ParakeetBF16Tests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)

    def test_safetensors_header_inspection_reads_dtypes_and_float32_bytes(self):
        folder = self.root / "model"
        folder.mkdir()
        _write_safetensors(
            folder / "model.safetensors",
            {"w": ("F32", [10], 40), "b": ("BF16", [10], 20), "idx": ("I32", [4], 16)},
            metadata={"format": "mlx"},
        )

        self.assertEqual(
            parakeet_bf16.safetensors_dtypes(folder / "model.safetensors"),
            {"w": "F32", "b": "BF16", "idx": "I32"},
        )
        self.assertEqual(parakeet_bf16.float32_weight_bytes(folder), 40)

    def test_convert_casts_floats_keeps_ints_copies_metadata_and_skips_hidden(self):
        src = self.root / "src"
        dst = self.root / "dst"
        src.mkdir()
        (src / "config.json").write_text('{"model_type": "parakeet"}')
        (src / "tokenizer.model").write_bytes(b"tok")
        (src / ".gitattributes").write_text("*.safetensors filter=lfs\n")
        (src / ".cache").mkdir()
        (src / ".cache" / "junk").write_text("x")
        _write_safetensors(src / "model.safetensors", {"enc.w": ("F32", [8], 32), "step": ("I32", [1], 4)})

        modules, saved = _fake_mlx_module(
            {
                "model.safetensors": (
                    {"enc.w": FakeArray("F32", 8), "dec.w": FakeArray("F16", 4), "step": FakeArray("I32", 1)},
                    {"format": "mlx"},
                )
            }
        )
        with mock.patch.dict(sys.modules, modules):
            stats = parakeet_bf16.convert_parakeet_bf16(src, dst)

        self.assertEqual((stats["files"], stats["cast"], stats["kept"]), (1, 2, 1))
        self.assertEqual(saved[0][1], {"enc.w": "BF16", "dec.w": "BF16", "step": "I32"})
        self.assertEqual(saved[0][2], {"format": "mlx"})
        self.assertEqual(
            parakeet_bf16.safetensors_dtypes(dst / "model.safetensors"),
            {"enc.w": "BF16", "dec.w": "BF16", "step": "I32"},
        )
        self.assertEqual(parakeet_bf16.float32_weight_bytes(dst), 0)
        self.assertTrue((dst / "config.json").is_file())
        self.assertTrue((dst / "tokenizer.model").is_file())
        self.assertFalse((dst / ".gitattributes").exists())
        self.assertFalse((dst / ".cache").exists())

        with mock.patch.dict(sys.modules, modules), self.assertRaises(SystemExit):
            parakeet_bf16.convert_parakeet_bf16(src, dst)  # refuses overwrite without --force
        with mock.patch.dict(sys.modules, modules):
            parakeet_bf16.convert_parakeet_bf16(src, dst, force=True)
        self.assertTrue((dst / "model.safetensors").is_file())

    def test_convert_refuses_overlap_and_missing_required_files(self):
        src = self.root / "src"
        src.mkdir()
        modules, _ = _fake_mlx_module({})
        with mock.patch.dict(sys.modules, modules):
            with self.assertRaises(SystemExit) as e:
                parakeet_bf16.convert_parakeet_bf16(src, src / "sub")
            self.assertIn("overlaps", str(e.exception))

            with self.assertRaises(SystemExit) as e:
                parakeet_bf16.convert_parakeet_bf16(src, self.root / "out")
            self.assertIn("config.json", str(e.exception))

            (src / "config.json").write_text("{}")
            with self.assertRaises(SystemExit) as e:
                parakeet_bf16.convert_parakeet_bf16(src, self.root / "out")
            self.assertIn("safetensors", str(e.exception))

    def test_speech_3way_job_points_at_bf16_and_phone_push_refuses_float32_parakeet(self):
        job = pc.load_job(PHONE_BENCH / "jobs/speech-3way.json")
        mlx_arm = next(a for a in job["arms"] if a["id"] == "parakeet-mlx")
        self.assertEqual(mlx_arm["model"], "v2t__parakeet-tdt-0.6b-v3-bf16")

        models_dir = self.root / "phone-models"
        f32_dir = models_dir / "f32-parakeet"
        bf16_dir = models_dir / "bf16-parakeet"
        f32_dir.mkdir(parents=True)
        bf16_dir.mkdir(parents=True)
        _write_safetensors(f32_dir / "model.safetensors", {"w": ("F32", [1], 4)})
        _write_safetensors(bf16_dir / "model.safetensors", {"w": ("BF16", [1], 2)})

        # tiny limit override so we don't write a 1.5 GB fixture file in tests
        with mock.patch.object(phone_push, "F32_LIMIT_BYTES", 2):
            with self.assertRaises(SystemExit) as e:
                phone_push.check_mlx_speech_models(
                    {"arms": [{"id": "p", "runtime": "mlx-stt", "model": "f32-parakeet", "options": {"model_type": "parakeet"}}]},
                    models_dir,
                )
            self.assertIn("parakeet_bf16.py", str(e.exception))
            phone_push.check_mlx_speech_models(
                {"arms": [{"id": "p", "runtime": "mlx-stt", "model": "bf16-parakeet", "options": {"model_type": "parakeet"}}]},
                models_dir,
            )


class BarkExportTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)

    def _make_raw_bark(self, folder: Path) -> None:
        folder.mkdir(parents=True, exist_ok=True)
        arrays = {
            "decoder.embedding.weight.q": np.array([[2, -4], [6, 8]], dtype=np.int8),
            "decoder.embedding.weight.s": np.array([0.5, 0.25], dtype=np.float16),
            "decoder.decoder_projector.weight": np.ones((2, 2), dtype=np.float16),
            "decoder.decoder_projector.bias": np.zeros((2,), dtype=np.float32),
            "joint.head.weight": np.full((3, 2), 2.0, dtype=np.float32),
            "joint.head.bias": np.array([0.1, 0.2, 0.3], dtype=np.float32),
            "mel_filters": np.eye(2, dtype=np.float32),
        }
        for i in range(2):
            arrays[f"decoder.lstm.weight_ih_l{i}"] = np.ones((2, 2), dtype=np.float32)
            arrays[f"decoder.lstm.weight_hh_l{i}"] = np.ones((2, 2), dtype=np.float32)
            arrays[f"decoder.lstm.bias_ih_l{i}"] = np.zeros((2,), dtype=np.float32)
            arrays[f"decoder.lstm.bias_hh_l{i}"] = np.zeros((2,), dtype=np.float32)
        np.savez(folder / "decoder.npz", **arrays)
        (folder / "vocab.json").write_text('{"vocab_size": 3}')
        pkg = folder / "BarkEncoder.mlpackage"
        pkg.mkdir()
        (pkg / "Manifest.json").write_text("{}")

    def test_export_decoder_dequantizes_int8_weights_and_writes_index(self):
        src = self.root / "bark-src"
        dst = self.root / "bark-dst"
        self._make_raw_bark(src)

        index = bark_export.export_decoder(src, dst)

        self.assertEqual(index["decoder.embedding.weight"], {"offset": 0, "shape": [2, 2]})
        blob = np.frombuffer((dst / "decoder.f32").read_bytes(), dtype=np.float32)
        np.testing.assert_allclose(blob[:4].reshape(2, 2), [[1.0, -2.0], [1.5, 2.0]])
        self.assertEqual(json.loads((dst / "decoder.json").read_text()), index)
        self.assertEqual((dst / "vocab.json").read_text(), '{"vocab_size": 3}')

    def _fake_coremltools(self):
        events: list = []

        class FakeModel:
            def __init__(self, path, skip_model_load=False):
                self.path = path
                events.append(("load", Path(path).name, skip_model_load))

            def get_spec(self):
                return types.SimpleNamespace(specificationVersion=9)

            def save(self, out_path):
                if not str(out_path).endswith(".mlpackage"):
                    raise ValueError(f"MLModel.save requires .mlpackage extension, got {out_path}")
                Path(out_path).mkdir(parents=True, exist_ok=True)
                (Path(out_path) / "tag.txt").write_text(getattr(self, "tag", "single"))
                events.append(("save", Path(out_path).name, getattr(self, "tag", "single")))

        class FakeProg:
            def __init__(self):
                self.functions = {"w8": "fn_w8", "w15": "fn_w15"}
                self.default_function_name = "w8"

        def apply_graph_pass(model, graph_pass, skip_model_load=True, return_pymil_prog=True):
            events.append(("decompress", type(graph_pass).__name__))
            return FakeProg()

        def mil_convert(prog, **kwargs):
            self.assertEqual(list(prog.functions), ["main"])
            self.assertEqual(prog.default_function_name, "main")
            self.assertEqual(kwargs["specification_version"], 9)
            m = FakeModel.__new__(FakeModel)
            m.tag = f"fp16:{prog.functions['main']}"
            events.append(("mil_convert", prog.functions["main"]))
            return m

        def linear_quantize_weights(model, cfg):
            events.append(("quantize", cfg.global_config.dtype, cfg.global_config.granularity, cfg.global_config.mode))
            model.tag = model.tag.replace("fp16:", "int8:")
            return model

        class MultiFunctionDescriptor:
            def __init__(self):
                self.added: list[tuple[str, str, str]] = []
                self.default_function_name = None

            def add_function(self, path, src_function_name, target_function_name):
                self.added.append((Path(path).name, src_function_name, target_function_name))

        def save_multifunction(desc, out_path):
            if not str(out_path).endswith(".mlpackage"):
                raise ValueError(f"MLModel.save requires .mlpackage extension, got {out_path}")
            Path(out_path).mkdir(parents=True, exist_ok=True)
            (Path(out_path) / "meta.json").write_text(
                json.dumps({"added": desc.added, "default": desc.default_function_name})
            )
            events.append(("save_multifunction", desc.added, desc.default_function_name))

        class WeightDecompressor:
            def __init__(self, op_selector):
                self.op_selector = op_selector

        ct_models_utils = types.SimpleNamespace(_apply_graph_pass=apply_graph_pass)
        ct_models = types.SimpleNamespace(MLModel=FakeModel, utils=ct_models_utils)
        ct_opt_q = types.SimpleNamespace(WeightDecompressor=WeightDecompressor)
        ct_opt_coreml = types.SimpleNamespace(
            linear_quantize_weights=linear_quantize_weights,
            OptimizationConfig=lambda global_config: types.SimpleNamespace(global_config=global_config),
            OpLinearQuantizerConfig=lambda **kw: types.SimpleNamespace(**kw),
            _quantization_passes=ct_opt_q,
        )
        ct_opt = types.SimpleNamespace(coreml=ct_opt_coreml)
        ct_mil_conv = types.SimpleNamespace(mil_convert=mil_convert)
        ct_utils = types.SimpleNamespace(
            MultiFunctionDescriptor=MultiFunctionDescriptor,
            save_multifunction=save_multifunction,
        )
        ct_root = types.SimpleNamespace(
            models=ct_models,
            optimize=ct_opt,
            utils=ct_utils,
            ComputeUnit=types.SimpleNamespace(ALL="ALL"),
        )
        modules = {
            "coremltools": ct_root,
            "coremltools.models": ct_models,
            "coremltools.models.utils": ct_models_utils,
            "coremltools.optimize": ct_opt,
            "coremltools.optimize.coreml": ct_opt_coreml,
            "coremltools.optimize.coreml._quantization_passes": ct_opt_q,
            "coremltools.converters": types.SimpleNamespace(mil=types.SimpleNamespace(converter=ct_mil_conv)),
            "coremltools.converters.mil": types.SimpleNamespace(converter=ct_mil_conv),
            "coremltools.converters.mil.converter": ct_mil_conv,
        }
        return modules, events

    def test_resave_encoder_decompresses_quantizes_int8_and_recombines_functions(self):
        src = self.root / "bark-src"
        self._make_raw_bark(src)
        out_pkg = self.root / "BarkEncoder-int8.mlpackage"
        modules, events = self._fake_coremltools()

        with mock.patch.dict(sys.modules, modules):
            bark_export.resave_encoder(src / "BarkEncoder.mlpackage", out_pkg, precision="int8")
            with self.assertRaises(ValueError):
                bark_export.resave_encoder(src / "BarkEncoder.mlpackage", self.root / "bad.out", precision="int8")

        meta = json.loads((out_pkg / "meta.json").read_text())
        self.assertEqual(meta["default"], "w8")
        self.assertEqual(
            meta["added"],
            [["single-int8-w8.mlpackage", "main", "w8"], ["single-int8-w15.mlpackage", "main", "w15"]],
        )
        self.assertEqual(
            [e for e in events if e[0] == "quantize"],
            [("quantize", "int8", "per_channel", "linear_symmetric")] * 2,
        )

    def test_export_bark_compiles_encoder_and_stage_bark_handles_raw_and_exported(self):
        src = self.root / "bark-src"
        self._make_raw_bark(src)
        fake_res = self.root / "Res"
        fake_res.mkdir()
        modules, _ = self._fake_coremltools()

        def fake_run(cmd, check=False):
            self.assertEqual(cmd[:3], ["xcrun", "coremlcompiler", "compile"])
            out_dir = Path(cmd[4])
            compiled = out_dir / "BarkEncoder.mlmodelc"
            compiled.mkdir(parents=True)
            (compiled / "model.mil").write_text("compiled")
            return types.SimpleNamespace(returncode=0)

        with (
            mock.patch.dict(sys.modules, modules),
            mock.patch.object(bark_export.subprocess, "run", side_effect=fake_run),
            mock.patch.object(stage, "RES", fake_res),
        ):
            stage._stage_bark(src)

        self.assertEqual((fake_res / "bark/BarkEncoder.mlmodelc/model.mil").read_text(), "compiled")
        self.assertTrue((fake_res / "bark/decoder.f32").is_file())
        self.assertTrue((fake_res / "bark/vocab.json").is_file())

        # staging again from an already-exported folder copies it without invoking coremltools
        exported = self.root / "pre-exported"
        exported.mkdir()
        (exported / "BarkEncoder.mlmodelc").mkdir()
        (exported / "BarkEncoder.mlmodelc/model.mil").write_text("from-copy")
        (exported / "decoder.f32").write_bytes(b"1234")
        with mock.patch.object(stage, "RES", fake_res):
            stage._stage_bark(exported)
        self.assertEqual((fake_res / "bark/BarkEncoder.mlmodelc/model.mil").read_text(), "from-copy")

        # overlapping Res is refused
        with mock.patch.object(stage, "RES", fake_res), self.assertRaises(SystemExit) as e:
            stage._stage_bark(fake_res / "bark")
        self.assertIn("overlaps", str(e.exception))


if __name__ == "__main__":
    unittest.main()
