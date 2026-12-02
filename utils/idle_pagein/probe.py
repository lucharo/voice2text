"""Does a cleanup after a long idle wait on the model's weights coming back into memory (#168)?

One process loads the cleanup model twice (two separate copies of the weights, 1.0 GB each for
Qwen3.5-2B-4bit) and then sits idle the way the engine does, so macOS compresses or swaps the
weights out on its own: nothing here forces memory out or loads the Mac. At each scheduled probe
it runs, for both copies in alternating order:

- cold: a cleanup straight away, as the engine does today;
- touch: one read per memory page of the weights first (what a recording's start would do in the
  background), then the cleanup.

Each copy then runs a second, warm cleanup as its own control. Before anything it records the
share of that copy's weight pages not in memory (mincore), and around each step the process's
page-ins, faults, compressed bytes and the system's swap-ins.

    HF_HUB_OFFLINE=1 nice -n 19 .venv/bin/python utils/idle_pagein/probe.py \
        --out ~/v2t-idle-pagein.jsonl --at 30,90,180,300,480
"""

from __future__ import annotations

import argparse
import ctypes
import json
import mmap
import os
import time
from datetime import datetime, timezone

TEXT = (
    "so I was thinking about the the plan for next week and um I think we should move the "
    "review to Tuesday because Monday is a holiday for half the team and uh the other thing is "
    "that the numbers from the last run look a bit off so maybe we rerun it before the meeting "
    "and I can send everyone a short summary on Monday evening with the charts and the open "
    "questions so that we spend the meeting on decisions and not on reading slides you know"
)

libc = ctypes.CDLL(None, use_errno=True)
libc.mach_task_self.restype = ctypes.c_uint32
libc.mach_host_self.restype = ctypes.c_uint32
PAGE = mmap.PAGESIZE


class TaskVMInfo(ctypes.Structure):
    _fields_ = [
        ("virtual_size", ctypes.c_uint64), ("region_count", ctypes.c_int32),
        ("page_size", ctypes.c_int32), ("resident_size", ctypes.c_uint64),
        ("resident_size_peak", ctypes.c_uint64), ("device", ctypes.c_uint64),
        ("device_peak", ctypes.c_uint64), ("internal", ctypes.c_uint64),
        ("internal_peak", ctypes.c_uint64), ("external", ctypes.c_uint64),
        ("external_peak", ctypes.c_uint64), ("reusable", ctypes.c_uint64),
        ("reusable_peak", ctypes.c_uint64), ("purgeable_volatile_pmap", ctypes.c_uint64),
        ("purgeable_volatile_resident", ctypes.c_uint64),
        ("purgeable_volatile_virtual", ctypes.c_uint64), ("compressed", ctypes.c_uint64),
        ("compressed_peak", ctypes.c_uint64), ("compressed_lifetime", ctypes.c_uint64),
        ("phys_footprint", ctypes.c_uint64),
    ]


class TaskEvents(ctypes.Structure):
    _fields_ = [(n, ctypes.c_int32) for n in (
        "faults", "pageins", "cow_faults", "messages_sent", "messages_received",
        "syscalls_mach", "syscalls_unix", "csw")]


class HostVM(ctypes.Structure):  # vm_statistics64
    _fields_ = [
        ("free_count", ctypes.c_uint32), ("active_count", ctypes.c_uint32),
        ("inactive_count", ctypes.c_uint32), ("wire_count", ctypes.c_uint32),
        ("zero_fill_count", ctypes.c_uint64), ("reactivations", ctypes.c_uint64),
        ("pageins", ctypes.c_uint64), ("pageouts", ctypes.c_uint64),
        ("faults", ctypes.c_uint64), ("cow_faults", ctypes.c_uint64),
        ("lookups", ctypes.c_uint64), ("hits", ctypes.c_uint64), ("purges", ctypes.c_uint64),
        ("purgeable_count", ctypes.c_uint32), ("speculative_count", ctypes.c_uint32),
        ("decompressions", ctypes.c_uint64), ("compressions", ctypes.c_uint64),
        ("swapins", ctypes.c_uint64), ("swapouts", ctypes.c_uint64),
        ("compressor_page_count", ctypes.c_uint32), ("throttled_count", ctypes.c_uint32),
        ("external_page_count", ctypes.c_uint32), ("internal_page_count", ctypes.c_uint32),
        ("total_uncompressed_pages_in_compressor", ctypes.c_uint64),
    ]


def _task_info(flavor: int, struct):
    s, n = struct(), ctypes.c_uint32(ctypes.sizeof(struct) // 4)
    if libc.task_info(libc.mach_task_self(), flavor, ctypes.byref(s), ctypes.byref(n)):
        raise OSError("task_info failed")
    return s


def counters() -> dict:
    vm, ev = _task_info(22, TaskVMInfo), _task_info(2, TaskEvents)
    host, n = HostVM(), ctypes.c_uint32(ctypes.sizeof(HostVM) // 4)
    libc.host_statistics64(libc.mach_host_self(), 4, ctypes.byref(host), ctypes.byref(n))
    return {
        "footprint_mb": vm.phys_footprint / 2**20, "compressed_mb": vm.compressed / 2**20,
        "faults": ev.faults, "pageins": ev.pageins,
        "sys_swapins": host.swapins, "sys_decompressions": host.decompressions,
    }


def delta(a: dict, b: dict) -> dict:
    return {k: round(b[k] - a[k], 1) for k in a}


class PyBuffer(ctypes.Structure):
    _fields_ = [
        ("buf", ctypes.c_void_p), ("obj", ctypes.py_object), ("len", ctypes.c_ssize_t),
        ("itemsize", ctypes.c_ssize_t), ("readonly", ctypes.c_int), ("ndim", ctypes.c_int),
        ("format", ctypes.c_char_p), ("shape", ctypes.c_void_p), ("strides", ctypes.c_void_p),
        ("suboffsets", ctypes.c_void_p), ("internal", ctypes.c_void_p),
    ]


_get = ctypes.pythonapi.PyObject_GetBuffer
_get.argtypes = [ctypes.py_object, ctypes.POINTER(PyBuffer), ctypes.c_int]
_release = ctypes.pythonapi.PyBuffer_Release
_release.argtypes = [ctypes.POINTER(PyBuffer)]


def spans(cleaner) -> list[tuple[int, int]]:
    """(address, bytes) of every weight array and of the prompt prefix's cache, from the
    buffer protocol: no copy."""
    import mlx.core as mx
    from mlx.utils import tree_flatten

    arrays = [a for _, a in tree_flatten(cleaner.model.parameters())]
    for cache in cleaner._prefix_cache or []:
        arrays += [a for _, a in tree_flatten(cache.state) if isinstance(a, mx.array)]
    out = []
    for array in arrays:
        b = PyBuffer()
        _get(array, ctypes.byref(b), 0)
        out.append((b.buf, b.len))
        _release(ctypes.byref(b))
    return out


def not_resident(regions: list[tuple[int, int]]) -> float:
    """Share of the regions' pages not in memory (compressed or swapped), from mincore."""
    total = out = 0
    for addr, size in regions:
        start = addr - addr % PAGE
        pages = (addr + size - start + PAGE - 1) // PAGE
        vec = (ctypes.c_char * pages)()
        if libc.mincore(ctypes.c_void_p(start), ctypes.c_size_t(pages * PAGE), vec):
            continue
        total += pages
        out += sum(1 for flags in vec.raw if not flags & 1)  # MINCORE_INCORE
    return out / total if total else 0.0


def touch(regions: list[tuple[int, int]]) -> None:
    """Read one byte of every page, so each comes back into memory."""
    for addr, size in regions:
        start = addr - addr % PAGE
        for page in range(start, addr + size, PAGE):
            ctypes.c_char.from_address(page).value


def main() -> None:
    ap = argparse.ArgumentParser()
    ap.add_argument("--model", default="mlx-community/Qwen3.5-2B-4bit")
    ap.add_argument("--out", required=True)
    ap.add_argument("--at", default="30,90,180,300,480", help="minutes after start")
    args = ap.parse_args()
    os.environ.setdefault("HF_HUB_OFFLINE", "1")
    from v2t.backends import MLXCleanup

    arms = {name: MLXCleanup(args.model) for name in ("cold", "touch")}
    for c in arms.values():
        for _ in range(2):  # build the prefix cache and warm up
            c.cleanup(TEXT, "casual")
    import mlx.core as mx
    start = time.time()
    last = {name: time.time() for name in arms}
    with open(args.out, "a") as out:
        for k, minutes in enumerate(float(m) for m in args.at.split(",")):
            time.sleep(max(0.0, start + minutes * 60 - time.time()))
            order = list(arms) if k % 2 == 0 else list(arms)[::-1]
            for name in order:
                c, row = arms[name], {"probe": k, "arm": name}
                row["at"] = datetime.now(timezone.utc).isoformat(timespec="seconds")
                row["idle_min"] = round((time.time() - last[name]) / 60, 1)
                row["load1"] = round(os.getloadavg()[0], 1)
                row["not_resident"] = round(not_resident(spans(c)), 3)
                t0 = time.perf_counter()
                mx.eval(mx.ones(4) + 1)  # a GPU call that reads no weights
                row["gpu_ping_s"] = round(time.perf_counter() - t0, 4)
                before = counters()
                row["before"] = before
                if name == "touch":
                    t0 = time.perf_counter()
                    touch(spans(c))
                    row["touch_s"] = round(time.perf_counter() - t0, 3)
                    mid = counters()
                    row["touch_delta"] = delta(before, mid)
                    row["not_resident_after_touch"] = round(not_resident(spans(c)), 3)
                    before = mid
                _, ttft, total = c.cleanup(TEXT, "casual")
                after = counters()
                row.update(ttft_s=round(ttft, 3), cleanup_s=round(total, 3),
                           cleanup_delta=delta(before, after))
                _, ttft, total = c.cleanup(TEXT, "casual")
                row.update(warm_ttft_s=round(ttft, 3), warm_cleanup_s=round(total, 3))
                last[name] = time.time()
                out.write(json.dumps(row) + "\n")
                out.flush()


if __name__ == "__main__":
    main()
