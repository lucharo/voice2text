"""Benchmark STT and cleanup models -> a hardware-aware markdown grid.

Each table is models-as-columns with machine hardware (chip, cores, memory), cold
and warm load times, peak memory, and per-sample speed. STT and the default mlx
cleanup need Apple Silicon; the ollama cleanup engine needs Ollama. Results are
written under ~/.v2t/benchmarks/results/ so you can collect a grid across machines.
Absolute times reflect THAT machine — compare models within a run, not across machines.

    just bench                     # both tables, default models, samples via `say`
    just bench --cleanup           # cleanup table only
    just bench --cleanup-models mlx:mlx-community/Qwen3.5-0.8B-4bit
"""

from __future__ import annotations

import argparse
import ctypes
import gc
import json
import os
import platform
import re
import resource
import shutil
import statistics
import subprocess
import sys
import tempfile
import time
import urllib.parse
import urllib.request
import wave
from datetime import date
from pathlib import Path

from v2t import backends, config

STT_MODELS = [
    "parakeet-coreml:FluidInference/parakeet-tdt-0.6b-v3-coreml",
    "parakeet:mlx-community/parakeet-tdt-0.6b-v3",
    "parakeet:mlx-community/parakeet-tdt-0.6b-v2",
    "whisper:mlx-community/whisper-large-v3-turbo",
]
CLEANUP_MODELS = [
    "mlx:mlx-community/Qwen3.5-0.8B-4bit",
    "mlx:mlx-community/Qwen3.5-2B-4bit",
    "mlx:mlx-community/Qwen2.5-1.5B-Instruct-4bit",
]

# (name, text) — `say` turns these into audio so the STT bench is self-contained.
SAY_SAMPLES = [
    ("short", "Hey, can you send me the report by end of day? Thanks a lot."),
    (
        "medium",
        "So basically I was thinking we could try the other approach for the migration, "
        "move the read traffic over first, watch the error rates for a day, and then cut the "
        "writes once we're confident nothing is on fire.",
    ),
    (
        "long",
        "Right, so the plan for next quarter. First, we finish the local transcription work, "
        "because the cloud dependency keeps breaking behind the corporate VPN and it's just not "
        "worth fighting. Second, we ship the menu bar toggle so it's one click to start and stop. "
        "Third, we benchmark every model on each machine, write the numbers down, and stop guessing "
        "which one is fastest. None of this is hard, it just needs doing, and I'd rather spend the "
        "time once than keep re-litigating it every single week in standup.",
    ),
]

# Filler-laden raw transcriptions for the cleanup table. Deliberately different
# from the few-shot examples in backends.EXAMPLES, so the bench never times a
# demonstration the model has already been shown.
CLEANUP_SAMPLES = [
    "ok so um can we move the standup to to 10 30 tomorrow no wait 11 is better",
    "yeah so the the thing is like we need to ship this by friday otherwise uh it slips again",
    "right um what I'd say is basically the migration went fine except uh the read replica lagged for like an hour",
]


def _sysctl(key: str) -> str:
    try:
        return subprocess.run(
            ["sysctl", "-n", key], capture_output=True, text=True, check=False
        ).stdout.strip()
    except OSError:
        return ""


def machine_info() -> dict:
    """Hardware identity recorded beside every evaluation result: chip, cores, memory_gb."""
    system = platform.system()
    arch = platform.machine()
    cores = os.cpu_count() or 0
    memory_gb: int | None = None
    if system == "Darwin":
        chip = _sysctl("machdep.cpu.brand_string") or _sysctl("hw.model") or "Mac"
        raw_cores = _sysctl("hw.ncpu")
        if raw_cores.isdigit():
            cores = int(raw_cores)
        raw_mem = _sysctl("hw.memsize")
        if raw_mem.isdigit():
            memory_gb = round(int(raw_mem) / (1024**3))
        ver = platform.mac_ver()[0]
        os_label = f"macOS {ver}" if ver else "macOS"
    else:
        chip = ""
        try:
            for line in Path("/proc/cpuinfo").read_text().splitlines():
                if line.lower().startswith("model name") and ":" in line:
                    chip = line.split(":", 1)[1].strip()
                    break
        except OSError:
            pass
        chip = chip or platform.processor() or arch or system
        try:
            pages = os.sysconf("SC_PHYS_PAGES")
            page_size = os.sysconf("SC_PAGE_SIZE")
            if pages > 0 and page_size > 0:
                memory_gb = round(pages * page_size / (1024**3))
        except (OSError, ValueError, AttributeError):
            pass
        os_label = f"{system} {platform.release()}".strip()
    return {
        "chip": chip,
        "cores": cores,
        "memory_gb": memory_gb,
        "os": os_label,
        "arch": arch,
    }


def format_machine(info: dict | None = None) -> str:
    """One-line human summary, e.g. 'Apple M4 Pro · 14 cores · 48 GB'."""
    info = info or machine_info()
    parts = [info.get("chip") or "unknown"]
    if info.get("cores"):
        parts.append(f"{info['cores']} cores")
    if info.get("memory_gb"):
        parts.append(f"{info['memory_gb']} GB")
    return " · ".join(parts)


def machine_state(info: dict | None = None) -> dict:
    """Machine identity plus live load, free memory and free disk."""
    info = info or machine_info()
    free_pct: int | None = None
    if platform.system() == "Darwin":
        try:
            pressure = subprocess.run(
                ["memory_pressure"], capture_output=True, text=True, check=False
            ).stdout
            match = re.search(r"free percentage: (\d+)%", pressure)
            if match:
                free_pct = int(match.group(1))
        except OSError:
            pass
    try:
        load5 = round(os.getloadavg()[1], 1)
    except OSError:
        load5 = None
    return {
        "chip": info["chip"],
        "cores": info["cores"],
        "memory_gb": info["memory_gb"],
        "load5": load5,
        "mem_free_pct": free_pct,
        "disk_free_gb": round(shutil.disk_usage("/").free / 1e9, 1),
    }


def host_label(info: dict | None = None) -> str:
    info = info or machine_info()
    if platform.system() == "Darwin":
        slug = re.sub(r"[^A-Za-z0-9._-]+", "-", info["chip"].strip()).strip("-") or "mac"
        if info.get("memory_gb"):
            return f"{slug}-{info['memory_gb']}GB"
        return slug
    base = f"{info.get('arch') or platform.machine()}-{platform.system().lower()}"
    return f"{base}-{info['memory_gb']}GB" if info.get("memory_gb") else base


class _TaskVMInfoRev3(ctypes.Structure):
    """macOS `struct task_vm_info` through rev3 (84 natural_t = 336 bytes):
    carries `phys_footprint` (offset 144) and `ledger_phys_footprint_peak` (offset 168)."""

    _fields_ = [
        ("virtual_size", ctypes.c_uint64),
        ("region_count", ctypes.c_int32),
        ("page_size", ctypes.c_int32),
        ("resident_size", ctypes.c_uint64),
        ("resident_size_peak", ctypes.c_uint64),
        ("device", ctypes.c_uint64),
        ("device_peak", ctypes.c_uint64),
        ("internal", ctypes.c_uint64),
        ("internal_peak", ctypes.c_uint64),
        ("external", ctypes.c_uint64),
        ("external_peak", ctypes.c_uint64),
        ("reusable", ctypes.c_uint64),
        ("reusable_peak", ctypes.c_uint64),
        ("purgeable_volatile_pmap", ctypes.c_uint64),
        ("purgeable_volatile_resident", ctypes.c_uint64),
        ("purgeable_volatile_virtual", ctypes.c_uint64),
        ("compressed", ctypes.c_uint64),
        ("compressed_peak", ctypes.c_uint64),
        ("compressed_lifetime", ctypes.c_uint64),
        ("phys_footprint", ctypes.c_uint64),
        ("min_address", ctypes.c_uint64),
        ("max_address", ctypes.c_uint64),
        ("ledger_phys_footprint_peak", ctypes.c_int64),
        ("_rev3_rest", ctypes.c_int64 * 20),
    ]


def process_memory_gb() -> tuple[float | None, float | None]:
    """`(current_footprint_gb, peak_footprint_gb)` for this process, in decimal GB.

    On macOS reads `task_info(TASK_VM_INFO)` (`phys_footprint` and
    `ledger_phys_footprint_peak`), which includes unified-memory GPU buffers; falls
    back to `ru_maxrss` on other platforms.
    """
    if platform.system() == "Darwin":
        try:
            libc = ctypes.CDLL(None, use_errno=True)
            libc.mach_task_self.restype = ctypes.c_uint32
            vm = _TaskVMInfoRev3()
            count = ctypes.c_uint32(ctypes.sizeof(_TaskVMInfoRev3) // 4)
            if libc.task_info(libc.mach_task_self(), 22, ctypes.byref(vm), ctypes.byref(count)) == 0:
                current = vm.phys_footprint / 1e9
                peak = max(vm.phys_footprint, max(0, vm.ledger_phys_footprint_peak)) / 1e9
                return round(current, 3), round(peak, 3)
        except OSError:
            pass
    try:
        rss = resource.getrusage(resource.RUSAGE_SELF).ru_maxrss
        # macOS reports bytes; Linux reports kilobytes.
        peak_gb = (rss / 1e9) if platform.system() == "Darwin" else (rss * 1024 / 1e9)
        return None, round(peak_gb, 3)
    except OSError:
        return None, None


def _pid_footprint_gb(pid: int) -> float | None:
    if platform.system() != "Darwin" or not Path("/usr/bin/footprint").exists():
        return None
    try:
        out = subprocess.run(
            ["/usr/bin/footprint", "-p", str(pid)], capture_output=True, text=True, check=False
        ).stdout
    except OSError:
        return None
    match = re.search(r"Footprint: ([\d.]+) (KB|MB|GB)", out)
    if not match:
        return None
    scale = {"KB": 1e3, "MB": 1e6, "GB": 1e9}[match.group(2)]
    return float(match.group(1)) * scale / 1e9


def _pid_rss_gb(pid: int) -> float | None:
    try:
        out = subprocess.run(
            ["ps", "-o", "rss=", "-p", str(pid)], capture_output=True, text=True, check=False
        ).stdout.strip()
    except OSError:
        return None
    return (int(out) * 1024 / 1e9) if out.isdigit() else None


def refuse_apple(engine: str) -> None:
    # 0.9.1 ran Apple's model through a helper in the Mac app, which the app no longer has: it would open instead
    if engine == "apple":
        raise SystemExit("Apple's model is timed by utils/mac_afm, or utils/swift_engine/cleanup with --cleanup apple")


def _ollama_ps_models(url: str) -> list[dict] | None:
    """List resident models reported by Ollama's `GET /api/ps`, or None if unreachable."""
    try:
        req = urllib.request.Request(f"{url.rstrip('/')}/api/ps")
        with urllib.request.urlopen(req, timeout=10) as response:
            payload = json.loads(response.read().decode("utf-8", "replace") or "{}")
    except Exception:
        return None
    models = payload.get("models")
    return models if isinstance(models, list) else None


def _normalize_ollama_name(name: str) -> str:
    norm = name.strip().lower()
    if not norm:
        return ""
    return norm if ":" in norm.rsplit("/", 1)[-1] else f"{norm}:latest"


def _match_ollama_ps_entry(models: list[dict], model_id: str) -> dict | None:
    target = _normalize_ollama_name(model_id)
    if not target:
        return None
    for entry in models:
        if not isinstance(entry, dict):
            continue
        for attr in ("name", "model"):
            seen = _normalize_ollama_name(str(entry.get(attr) or ""))
            if seen and seen == target:
                return entry
    return None


def ollama_model_memory_gb(model_id: str | None, url: str | None) -> float | None:
    """Memory held by `model_id` on the Ollama server at `url`, in decimal GB.

    Reads the model's own `size` from `GET {url}/api/ps`, so other concurrently loaded
    Ollama models never contaminate the measurement; returns None if the model or server
    cannot be identified (never summing unrelated runner processes or client memory).
    """
    if not model_id or not url:
        return None
    models = _ollama_ps_models(url)
    if models is None:
        return None
    entry = _match_ollama_ps_entry(models, model_id)
    if entry is None:
        return None
    size = entry.get("size")
    if isinstance(size, (int, float)) and not isinstance(size, bool) and size > 0:
        return round(float(size) / 1e9, 3)
    return None


def ollama_runner_gb() -> float | None:
    """Memory held by local Ollama runner process(es), in decimal GB (legacy aggregate)."""
    try:
        pids = subprocess.run(
            ["pgrep", "-f", "ollama runner|lib/ollama/llama-server"],
            capture_output=True,
            text=True,
            check=False,
        ).stdout.split()
    except OSError:
        return None
    sizes = [max(_pid_footprint_gb(int(p)) or 0.0, _pid_rss_gb(int(p)) or 0.0) for p in pids if p.isdigit()]
    return round(sum(sizes), 3) if any(sizes) else None


_FOLDER = str(Path(__file__).resolve().parent)


def _probe_env(extra: dict[str, str] | None = None) -> dict[str, str]:
    """Subprocess environment in which `bench` is importable regardless of cwd."""
    env = dict(os.environ)
    existing = env.get("PYTHONPATH", "")
    env["PYTHONPATH"] = f"{_FOLDER}{os.pathsep}{existing}" if existing else _FOLDER
    if extra:
        env.update(extra)
    return env


def _is_local_url(url: str | None) -> bool:
    if not url:
        return True
    try:
        host = (urllib.parse.urlparse(url).hostname or "").lower()
    except ValueError:
        return False
    return host in {"localhost", "127.0.0.1", "::1"}


def peak_memory_gb(
    uses_mlx: bool = True,
    engine: str = "",
    url: str | None = None,
    model_id: str | None = None,
) -> float | None:
    """Peak memory for the current benchmark step, in decimal GB.

    Combines MLX's peak Metal allocation (which RSS misses on Apple Silicon) with the
    kernel's peak physical footprint; for Ollama queries the server's `/api/ps` entry for
    `model_id` (returning None if unavailable, never substituting unrelated Ollama models
    or the Python client's own footprint).
    """
    if engine == "ollama":
        return ollama_model_memory_gb(model_id, url)
    candidates: list[float] = []
    _current, peak = process_memory_gb()
    if peak is not None:
        candidates.append(peak)
    if uses_mlx and "mlx.core" in sys.modules:
        try:
            mx = sys.modules["mlx.core"]
            candidates.append(mx.get_peak_memory() / 1e9)
        except Exception:
            pass
    return round(max(candidates), 3) if candidates else None


def _reset_mlx_peak() -> None:
    if "mlx.core" in sys.modules:
        try:
            sys.modules["mlx.core"].reset_peak_memory()
        except Exception:
            pass


def _release_memory() -> None:
    gc.collect()
    if "mlx.core" in sys.modules:
        try:
            backends.release_cache()
        except Exception:
            pass
    torch = sys.modules.get("torch")
    if torch is not None:
        try:
            mps = getattr(torch, "mps", None)
            backends_mps = getattr(getattr(torch, "backends", None), "mps", None)
            if mps is not None and backends_mps is not None and backends_mps.is_available():
                sync = getattr(mps, "synchronize", None)
                if callable(sync):
                    sync()
                mps.empty_cache()
        except Exception:
            pass


def _init_stt_model(stt) -> None:
    """Finish any lazy model initialization so load timers include actual weight loading.

    `WhisperSTT.__init__` only resolves `model_path`; `mlx-whisper` defers loading weights
    until `ModelHolder.get_model(...)` on the first transcription.
    """
    if isinstance(stt, backends.WhisperSTT):
        import mlx.core as mx
        from mlx_whisper.transcribe import ModelHolder

        ModelHolder.get_model(stt.model_path, mx.float16)


def _ollama_model_resident(model_id: str, url: str) -> bool | None:
    """Whether `model_id` is currently loaded in Ollama (`/api/ps`), or None if unreachable."""
    models = _ollama_ps_models(url)
    if models is None:
        return None
    return _match_ollama_ps_entry(models, model_id) is not None


def _ensure_ollama_cold(model_id: str, url: str) -> bool:
    """Ensure `model_id` is not resident in Ollama before a cold-load timing.

    Unloads a resident model (`keep_alive: 0`) and checks `/api/ps` until it leaves
    memory. Returns True only when `/api/ps` confirms a cold server state; False when
    cold state cannot be ensured or verified (callers then report `load_cold = None`).
    """
    resident = _ollama_model_resident(model_id, url)
    if resident is None:
        return False
    if not resident:
        return True
    try:
        req = urllib.request.Request(
            f"{url.rstrip('/')}/api/generate",
            data=json.dumps(
                {"model": model_id, "prompt": "", "keep_alive": 0, "stream": False}
            ).encode(),
            headers={"Content-Type": "application/json"},
        )
        with urllib.request.urlopen(req, timeout=30) as response:
            response.read()
    except Exception:
        return False
    deadline = time.monotonic() + 5.0
    while time.monotonic() < deadline:
        state = _ollama_model_resident(model_id, url)
        if state is False:
            return True
        if state is None:
            return False
        time.sleep(0.1)
    return _ollama_model_resident(model_id, url) is False


def _warm_ollama_model(model_id: str, url: str) -> None:
    """Trigger an actual Ollama server model load matching OllamaCleanup's runner options."""
    req = urllib.request.Request(
        f"{url.rstrip('/')}/api/generate",
        data=json.dumps(
            {
                "model": model_id,
                "prompt": "",
                "stream": False,
                "options": {"num_ctx": backends.OLLAMA_NUM_CTX},
            }
        ).encode(),
        headers={"Content-Type": "application/json"},
    )
    with urllib.request.urlopen(req, timeout=60) as response:
        payload = json.loads(response.read().decode("utf-8", "replace") or "{}")
        if payload.get("error"):
            raise RuntimeError(payload["error"])


def _init_cleanup_model(cleaner, url: str) -> None:
    """Finish any lazy cleanup load (`OllamaCleanup.__init__` makes no HTTP call)."""
    if isinstance(cleaner, backends.OllamaCleanup):
        _warm_ollama_model(cleaner.model_id, url)


def cold_coreml_load_s(model: str = "") -> float | None:
    """Time a cold Core ML Neural Engine load in an isolated temporary `HOME`/`TMPDIR`.

    Pointing `HOME` and `CFFIXED_USER_HOME` at an empty temp directory gives the probe its
    own private `com.apple.e5rt.e5bundlecache`, so Core ML prepares the Neural Engine from
    scratch while leaving the model directory (including symlinks and mtimes) and the user's
    or any concurrent process's shared Core ML cache completely untouched.
    """
    if platform.system() != "Darwin":
        return None
    from v2t import coreml

    repo = model or coreml.COREML_REPO
    if repo not in (coreml.COREML_REPO, coreml.BARK_PRO_REPO):
        source = Path(repo).expanduser()
    else:
        source = coreml.model_folder(repo=repo)
    if coreml.missing_files(source):
        return None
    with tempfile.TemporaryDirectory(prefix="v2t-cold-coreml-") as tmp:
        tmp_path = Path(tmp)
        fake_home = tmp_path / "home"
        (fake_home / "Library" / "Caches").mkdir(parents=True)
        fake_tmp = tmp_path / "tmp"
        fake_tmp.mkdir()
        out_file = tmp_path / "cold.json"
        env = _probe_env(
            {
                "HOME": str(fake_home),
                "CFFIXED_USER_HOME": str(fake_home),
                "TMPDIR": str(fake_tmp),
            }
        )
        probe = (
            "import json, sys, time; from pathlib import Path; "
            "from v2t.coreml import CoreMLParakeet; "
            "t0 = time.perf_counter(); "
            "m = CoreMLParakeet(Path(sys.argv[1])); "
            "s = time.perf_counter() - t0; m.close(); "
            "Path(sys.argv[2]).write_text(json.dumps({'load_cold': s}))"
        )
        proc = subprocess.run(
            [sys.executable, "-c", probe, str(source), str(out_file)],
            env=env,
            capture_output=True,
            text=True,
            check=False,
        )
        if proc.returncode != 0 or not out_file.exists():
            return None
        return float(json.loads(out_file.read_text())["load_cold"])


def wav_duration(path: Path) -> float:
    with wave.open(str(path)) as w:
        return w.getnframes() / w.getframerate()


def ensure_samples(directory: Path) -> list[tuple[str, Path, float]]:
    """Synthesize the SAY_SAMPLES with macOS `say` -> 16k mono wav (via afconvert)."""
    directory.mkdir(parents=True, exist_ok=True)
    out = []
    for name, text in SAY_SAMPLES:
        wav = directory / f"{name}.wav"
        if not wav.exists():
            aiff = directory / f"{name}.aiff"
            subprocess.run(["say", "-o", str(aiff), text], check=True)
            subprocess.run(
                [
                    "afconvert",
                    "-f",
                    "WAVE",
                    "-d",
                    "LEI16@16000",
                    "-c",
                    "1",
                    str(aiff),
                    str(wav),
                ],
                check=True,
            )
            aiff.unlink(missing_ok=True)
        out.append((name, wav, wav_duration(wav)))
    return out


def _median(xs: list[float]) -> float:
    return statistics.median(xs)


def _bench_one_stt(
    spec: str, samples: list[tuple[str, Path, float]], repeat: int, *, cold_coreml: bool = False
) -> dict | None:
    backend, _, model = spec.partition(":")
    uses_mlx = backend != "parakeet-coreml"
    load_cold: float | None = None
    if backend == "parakeet-coreml" and cold_coreml:
        print(f"  STT {spec} ... cold load (Neural Engine compile)")
        try:
            load_cold = cold_coreml_load_s(model)
        except (Exception, SystemExit) as error:
            print(f"    skipped ({error})")
            return None
        if load_cold is not None:
            print(f"    load (cold): {load_cold:.2f}s")
        else:
            print("    load (cold): n/a (cold probe did not complete)")
    print(f"  STT {spec} ... loading")
    _reset_mlx_peak()
    t0 = time.perf_counter()
    try:
        stt = backends.make_stt(backend, model, short_windows=True)
        _init_stt_model(stt)
    except (Exception, SystemExit) as error:
        print(f"    skipped ({error})")
        return None
    load_init = time.perf_counter() - t0
    row: dict = {"load": load_init, "load_warm": None}
    first_warm_done = False
    for name, wav, dur in samples:
        stt.transcribe(
            str(wav)
        )  # warm up: MLX compiles per input shape; the app warms up too
        if not first_warm_done:
            first_warm_done = True
            if backend != "parakeet-coreml":
                # For MLX/Whisper: fresh-process weight load plus first-call kernel compile.
                load_cold = time.perf_counter() - t0
        times = []
        for _ in range(repeat):
            t = time.perf_counter()
            stt.transcribe(str(wav))
            times.append(time.perf_counter() - t)
        proc = _median(times)
        row[name] = (proc, dur / proc if proc else 0.0)
        print(f"    {name} ({dur:.1f}s): {proc:.2f}s  RTF {dur / proc:.0f}x")
    # For Core ML, never substitute an ordinary load+transcribe for a skipped or failed cold probe.
    row["load_cold"] = load_cold
    row["peak_mem_gb"] = peak_memory_gb(uses_mlx=uses_mlx)
    peak_str = f"{row['peak_mem_gb']:.2f} GB" if row["peak_mem_gb"] is not None else "n/a"
    print(
        f"    load cold/init: {_fmt_sec(row['load_cold'])} / {_fmt_sec(load_init)}  peak: {peak_str}"
    )
    getattr(stt, "close", lambda: None)()
    del stt
    _release_memory()
    return row


def _run_isolated(worker_args: list[str]) -> dict | None:
    with tempfile.TemporaryDirectory(prefix="v2t-bench-worker-") as tmp:
        out_path = Path(tmp) / "result.json"
        proc = subprocess.run(
            [sys.executable, __file__, *worker_args, "--_worker-out", str(out_path)],
            env=_probe_env(),
            check=False,
        )
        if proc.returncode != 0 or not out_path.exists():
            return None
        data = json.loads(out_path.read_text())
        if data is None:
            return None
        # JSON turns 2-element tuples into lists; convert sample cells back to tuples.
        for key, value in list(data.items()):
            if isinstance(value, list) and len(value) == 2:
                data[key] = (float(value[0]), float(value[1]))
        return data


def _measure_fresh_warm_load_stt(spec: str) -> float | None:
    backend, _, model = spec.partition(":")
    with tempfile.TemporaryDirectory(prefix="v2t-bench-warm-") as tmp:
        out_path = Path(tmp) / "warm.json"
        probe = (
            "import json, sys, time; from pathlib import Path; "
            "import bench; from v2t import backends; "
            "t0 = time.perf_counter(); m = backends.make_stt(sys.argv[1], sys.argv[2], short_windows=True); "
            "bench._init_stt_model(m); s = time.perf_counter() - t0; "
            "getattr(m, 'close', lambda: None)(); "
            "Path(sys.argv[3]).write_text(json.dumps({'load_warm': s}))"
        )
        proc = subprocess.run(
            [sys.executable, "-c", probe, backend, model, str(out_path)],
            env=_probe_env(),
            capture_output=True,
            text=True,
            check=False,
        )
        if proc.returncode != 0 or not out_path.exists():
            return None
        return float(json.loads(out_path.read_text())["load_warm"])


def measure_warm_load_cleanup(spec: str, url: str = "http://localhost:11434") -> float | None:
    """Measure a warm cleanup load in a fresh process after the model has been warmed."""
    engine, _, model = spec.partition(":")
    with tempfile.TemporaryDirectory(prefix="v2t-bench-warm-") as tmp:
        out_path = Path(tmp) / "warm.json"
        probe = (
            "import json, sys, time; from pathlib import Path; "
            "import bench; from v2t import backends; "
            "t0 = time.perf_counter(); c = backends.make_cleanup(sys.argv[1], sys.argv[2], sys.argv[3]); "
            "bench._init_cleanup_model(c, sys.argv[3]); s = time.perf_counter() - t0; "
            "Path(sys.argv[4]).write_text(json.dumps({'load_warm': s}))"
        )
        proc = subprocess.run(
            [sys.executable, "-c", probe, engine, model, url, str(out_path)],
            env=_probe_env(),
            capture_output=True,
            text=True,
            check=False,
        )
        if proc.returncode != 0 or not out_path.exists():
            return None
        return float(json.loads(out_path.read_text())["load_warm"])


_measure_fresh_warm_load_cleanup = measure_warm_load_cleanup


def bench_stt(
    model_specs: list[str],
    samples,
    repeat: int,
    *,
    isolate: bool = False,
    cold_coreml: bool = False,
) -> dict:
    """{spec: {"load": s, "load_cold": s | None, "load_warm": s | None, "peak_mem_gb": gb, sample_name: (proc_s, rtf)} | None}."""
    results = {}
    for spec in model_specs:
        if isolate:
            audio_dir = samples[0][1].parent if samples else config.home() / "bench-audio"
            args = [
                "--_worker-stt",
                spec,
                "--repeat",
                str(repeat),
                "--audio",
                str(audio_dir),
            ]
            if not cold_coreml:
                args.append("--no-cold-coreml")
            row = _run_isolated(args)
            if row is not None:
                warm = _measure_fresh_warm_load_stt(spec)
                row["load_warm"] = warm
                if warm is not None:
                    row["load"] = warm
            results[spec] = row
        else:
            row = _bench_one_stt(spec, samples, repeat, cold_coreml=cold_coreml)
            if row is not None:
                backend, _, model = spec.partition(":")
                t0 = time.perf_counter()
                try:
                    stt = backends.make_stt(backend, model, short_windows=True)
                    _init_stt_model(stt)
                    row["load_warm"] = time.perf_counter() - t0
                    getattr(stt, "close", lambda: None)()
                    del stt
                    _release_memory()
                except (Exception, SystemExit):
                    row["load_warm"] = None
            results[spec] = row
    return results


def _bench_one_cleanup(spec: str, samples: list[str], repeat: int, url: str) -> dict | None:
    engine, _, model = spec.partition(":")
    print(f"  cleanup {spec} ...")
    _reset_mlx_peak()
    cold_verified = True
    t0 = time.perf_counter()
    try:
        cleaner = backends.make_cleanup(engine, model, url)
        if isinstance(cleaner, backends.OllamaCleanup):
            cold_verified = _ensure_ollama_cold(cleaner.model_id, url)
            t0 = time.perf_counter()
        _init_cleanup_model(cleaner, url)
        load_init = time.perf_counter() - t0
        cleaner.cleanup("hi")  # warm / pull / build prefix cache & compile kernels
        load_cold = (time.perf_counter() - t0) if cold_verified else None
    except (
        Exception,
        SystemExit,
    ) as e:  # one missing engine shouldn't abort the run
        print(f"    skipped ({e})")
        return None
    row: dict = {"load": load_init, "load_cold": load_cold, "load_warm": None}
    for i, sample in enumerate(samples):
        ttfts, totals = [], []
        for _ in range(repeat):
            _text, ttft, total = cleaner.cleanup(sample)
            ttfts.append(ttft if ttft is not None else total)
            totals.append(total)
        row[i] = (_median(ttfts), _median(totals))
        print(f"    sample {i}: ttft {row[i][0]:.2f}s  total {row[i][1]:.2f}s")
    row["peak_mem_gb"] = peak_memory_gb(
        uses_mlx=(engine == "mlx"),
        engine=engine,
        url=url,
        model_id=getattr(cleaner, "model_id", model),
    )
    peak_str = f"{row['peak_mem_gb']:.2f} GB" if row["peak_mem_gb"] is not None else "n/a"
    print(f"    load cold/init: {_fmt_sec(row['load_cold'])} / {_fmt_sec(load_init)}  peak: {peak_str}")
    del cleaner
    _release_memory()
    return row


def bench_cleanup(
    specs: list[str],
    samples: list[str],
    repeat: int,
    url: str,
    *,
    isolate: bool = False,
) -> dict:
    """{spec: {"load": s, "load_cold": s | None, "load_warm": s | None, "peak_mem_gb": gb, sample_idx: (ttft_s, total_s)} | None}."""
    results = {}
    for spec in specs:
        if isolate:
            row = _run_isolated(
                [
                    "--_worker-cleanup",
                    spec,
                    "--repeat",
                    str(repeat),
                    "--url",
                    url,
                ]
            )
            if row is not None:
                # JSON turns integer sample keys ("0", "1", "2") into strings; restore ints.
                for key in list(row):
                    if isinstance(key, str) and key.isdigit():
                        row[int(key)] = row.pop(key)
                warm = measure_warm_load_cleanup(spec, url)
                row["load_warm"] = warm
                if warm is not None:
                    row["load"] = warm
            results[spec] = row
        else:
            row = _bench_one_cleanup(spec, samples, repeat, url)
            if row is not None:
                engine, _, model = spec.partition(":")
                t0 = time.perf_counter()
                try:
                    cleaner = backends.make_cleanup(engine, model, url)
                    _init_cleanup_model(cleaner, url)
                    row["load_warm"] = time.perf_counter() - t0
                    del cleaner
                    _release_memory()
                except (Exception, SystemExit):
                    row["load_warm"] = None
            results[spec] = row
    return results


def _fmt_sec(value: float | None) -> str:
    return "n/a" if value is None else f"{value:.2f}s" if value < 1.0 else f"{value:.1f}s"


def _fmt_mem(value: float | None) -> str:
    return "n/a" if value is None else f"{value:.2f} GB"


def md_stt_table(results: dict, samples) -> str:
    specs = list(results)

    def label(s: str) -> str:
        backend, _, model = s.partition(":")
        return f"{backend} {model.rsplit('/', 1)[-1]}"

    head = "| sample | " + " | ".join(label(s) for s in specs) + " |"
    sep = "|---|" + "|".join("--:" for _ in specs) + "|"
    rows = [
        "| load (cold) | "
        + " | ".join(
            "n/a"
            if results[s] is None
            else _fmt_sec(
                results[s]["load_cold"]
                if "load_cold" in results[s]
                else results[s].get("load")
            )
            for s in specs
        )
        + " |",
        "| load (warm) | "
        + " | ".join(
            "n/a"
            if results[s] is None
            else _fmt_sec(
                results[s]["load_warm"]
                if "load_warm" in results[s]
                else results[s].get("load")
            )
            for s in specs
        )
        + " |",
        "| peak memory | "
        + " | ".join(
            "n/a" if results[s] is None else _fmt_mem(results[s].get("peak_mem_gb"))
            for s in specs
        )
        + " |",
    ]
    for name, _wav, dur in samples:
        cells = " | ".join(
            "n/a"
            if results[s] is None
            else f"{results[s][name][0]:.2f}s ({results[s][name][1]:.0f}x)"
            for s in specs
        )
        rows.append(f"| {name} ({dur:.1f}s) | {cells} |")
    note = (
        "\n_Cells: transcription time (real-time factor). Higher RTF = faster. "
        "Cold load: for Core ML, a fresh subprocess with an isolated empty cache directory forcing Neural Engine preparation; "
        "for MLX/Whisper, fresh-process load plus first-call compile. "
        "Warm load: fresh-process load with caches warm. Peak memory: max of MLX peak and process physical footprint "
        "(Core ML's Neural Engine buffers in `aned` sit outside the engine process)._"
    )
    return (
        "\n".join(["**Speech-to-text** — load, peak memory, time & RTF", "", head, sep, *rows])
        + "\n"
        + note
    )


def md_cleanup_table(results: dict, samples: list[str]) -> str:
    specs = list(results)

    def label(s: str) -> str:
        engine, _, model = s.partition(":")
        return f"{engine}:{model.rsplit('/', 1)[-1]}"

    def cell(spec: str, i: int) -> str:
        r = results[spec]
        return "n/a" if r is None else f"{r[i][0]:.2f} / {r[i][1]:.2f}s"

    head = "| sample | " + " | ".join(label(s) for s in specs) + " |"
    sep = "|---|" + "|".join("--:" for _ in specs) + "|"
    rows = [
        "| load (cold) | "
        + " | ".join(
            "n/a"
            if results[s] is None
            else _fmt_sec(
                results[s]["load_cold"]
                if "load_cold" in results[s]
                else results[s].get("load")
            )
            for s in specs
        )
        + " |",
        "| load (warm) | "
        + " | ".join(
            "n/a"
            if results[s] is None
            else _fmt_sec(
                results[s]["load_warm"]
                if "load_warm" in results[s]
                else results[s].get("load")
            )
            for s in specs
        )
        + " |",
        "| peak memory | "
        + " | ".join(
            "n/a" if results[s] is None else _fmt_mem(results[s].get("peak_mem_gb"))
            for s in specs
        )
        + " |",
    ]
    rows += [
        f"| {i} | " + " | ".join(cell(s, i) for s in specs) + " |"
        for i in range(len(samples))
    ]
    med = []
    for s in specs:
        r = results[s]
        med.append(
            "n/a"
            if r is None
            else f"{_median([r[i][0] for i in range(len(samples))]):.2f} / "
            f"{_median([r[i][1] for i in range(len(samples))]):.2f}s"
        )
    rows.append("| **median** | " + " | ".join(med) + " |")
    note = (
        "\n_Cells: time-to-first-token / total. Lower is better. "
        "Cold load: fresh-process load plus first-call prefix cache & kernel compile. "
        "Warm load: fresh-process load with caches warm. "
        "Peak memory: max of MLX peak and process physical footprint (Ollama: runner process)._"
    )
    return (
        "\n".join(["**Text cleanup** — load, peak memory, TTFT & total", "", head, sep, *rows])
        + "\n"
        + note
    )


def _format_state(label: str, state: dict | None) -> str | None:
    if not state:
        return None
    parts = []
    if state.get("load5") is not None:
        parts.append(f"load5 {state['load5']}")
    if state.get("mem_free_pct") is not None:
        parts.append(f"memory free {state['mem_free_pct']}%")
    if state.get("disk_free_gb") is not None:
        parts.append(f"disk free {state['disk_free_gb']} GB")
    return f"- **{label}:** " + " · ".join(parts) if parts else None


def write_results(
    body: str,
    out: Path | None,
    *,
    machine: dict | None = None,
    start_state: dict | None = None,
    end_state: dict | None = None,
) -> Path:
    info = machine or machine_info()
    out = out or (
        config.home() / "benchmarks/results" / f"{date.today()}-{host_label(info)}.md"
    )
    out.parent.mkdir(parents=True, exist_ok=True)
    meta_lines = [
        f"- **Machine:** {format_machine(info)} · {info.get('os', '')} · {info.get('arch', '')}".rstrip(" ·"),
    ]
    if start_line := _format_state("Start state", start_state):
        meta_lines.append(start_line)
    if end_line := _format_state("End state", end_state):
        meta_lines.append(end_line)
    header = (
        f"# v2t benchmark — {format_machine(info)} — {date.today()}\n\n"
        + "\n".join(meta_lines)
        + "\n\n_Compare models within this file; absolute times are machine-specific._\n\n"
    )
    out.write_text(header + body + "\n")
    return out


def main(argv: list[str]) -> int:
    def positive_int(value: str) -> int:
        parsed = int(value)
        if parsed < 1:
            raise argparse.ArgumentTypeError("must be at least 1")
        return parsed

    config.ensure_dirs()
    p = argparse.ArgumentParser(prog="v2t bench")
    p.add_argument("--stt", action="store_true", help="run the STT table only")
    p.add_argument("--cleanup", action="store_true", help="run the cleanup table only")
    p.add_argument(
        "--stt-models", nargs="+", default=STT_MODELS, help="backend:model specs"
    )
    p.add_argument(
        "--cleanup-models",
        nargs="+",
        default=CLEANUP_MODELS,
        help="engine:model specs (mlx:… or ollama:…)",
    )
    p.add_argument(
        "--repeat", type=positive_int, default=3, help="runs per cell, median reported"
    )
    p.add_argument(
        "--audio",
        type=Path,
        default=config.home() / "bench-audio",
        help="sample wav dir",
    )
    p.add_argument("--url", default="http://localhost:11434", help="ollama base url")
    p.add_argument("--out", type=Path, help="results markdown path")
    p.add_argument(
        "--no-isolate",
        action="store_true",
        help="run all models in one process instead of one fresh subprocess per model",
    )
    p.add_argument(
        "--no-cold-coreml",
        action="store_true",
        help="skip the isolated-cache Core ML cold Neural Engine compile probe",
    )
    # Internal single-model worker flags for isolated peak-memory and load timing.
    p.add_argument("--_worker-stt", help=argparse.SUPPRESS)
    p.add_argument("--_worker-cleanup", help=argparse.SUPPRESS)
    p.add_argument("--_worker-out", type=Path, help=argparse.SUPPRESS)
    a = p.parse_args(argv)
    for spec in a.cleanup_models:
        refuse_apple(spec.partition(":")[0])

    if a._worker_stt:
        samples = ensure_samples(a.audio)
        row = _bench_one_stt(
            a._worker_stt, samples, a.repeat, cold_coreml=not a.no_cold_coreml
        )
        if a._worker_out is not None:
            a._worker_out.write_text(json.dumps(row))
        return 0
    if a._worker_cleanup:
        row = _bench_one_cleanup(a._worker_cleanup, CLEANUP_SAMPLES, a.repeat, a.url)
        if a._worker_out is not None:
            a._worker_out.write_text(json.dumps(row))
        return 0

    info = machine_info()
    start_state = machine_state(info)
    isolate = not a.no_isolate
    cold_coreml = not a.no_cold_coreml
    print(f"Machine: {format_machine(info)} ({info['os']}, {info['arch']})")

    do_stt = a.stt or not a.cleanup
    do_cleanup = a.cleanup or not a.stt
    sections = []

    if do_stt:
        print("Speech-to-text:")
        samples = ensure_samples(a.audio)
        sections.append(
            md_stt_table(
                bench_stt(
                    a.stt_models,
                    samples,
                    a.repeat,
                    isolate=isolate,
                    cold_coreml=cold_coreml,
                ),
                samples,
            )
        )
    if do_cleanup:
        print("Text cleanup:")
        sections.append(
            md_cleanup_table(
                bench_cleanup(
                    a.cleanup_models,
                    CLEANUP_SAMPLES,
                    a.repeat,
                    a.url,
                    isolate=isolate,
                ),
                CLEANUP_SAMPLES,
            )
        )

    end_state = machine_state(info)
    out = write_results(
        "\n\n".join(sections),
        a.out,
        machine=info,
        start_state=start_state,
        end_state=end_state,
    )
    print(f"\nwrote {out}")
    print("\n" + "\n\n".join(sections))
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
