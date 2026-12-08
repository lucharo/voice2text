"""macOS scheduling, I/O priority, App Nap prevention and small weight pinning.

Without these, an accessory menu-bar app (LSUIElement) and its child Python engine can be
demoted by macOS to Utility QoS (PRI 20) and App Napped, while clean mapped Core ML BNNS
weight files get evicted under memory pressure. Measured on an M1 Pro under 8-process CPU
load (10 interleaved rounds on 10.5 s audio): escaping Utility QoS cut Parakeet Core ML
decode from 2,918 ms median (5,079 ms max) to 361 ms (471 ms max) and event-loop sleep
jitter from 70.3 ms (216.6 ms max) to 4.7 ms (25.2 ms max). Every call here is a safe
no-op off macOS or when a system policy refuses it.
"""

from __future__ import annotations

import contextlib
import ctypes
import mmap
import os
import sys
import threading
from pathlib import Path
from typing import Iterable

# Apple <sys/qos.h> values; both work without root via pthread_set_qos_class_self_np.
QOS_USER_INTERACTIVE = 0x21
QOS_USER_INITIATED = 0x19

# Apple <sys/resource.h>: setiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_PROCESS, IOPOL_IMPORTANT)
IOPOL_TYPE_DISK = 0
IOPOL_SCOPE_PROCESS = 0
IOPOL_IMPORTANT = 1

# Foundation NSActivityOptions: UserInitiatedAllowingIdleSystemSleep keeps App Nap off while
# still letting the Mac sleep normally; LatencyCritical disables timer coalescing during a dictation.
ACTIVITY_USER_INITIATED = 0x00EFFFFF
ACTIVITY_LATENCY_CRITICAL = 0xFF00000000

# Upper bound on mapped Core ML BNNS files pinned in RAM (~36 MB for Parakeet v3), so a
# future Core ML cache layout can never accidentally wire gigabytes on a 16 GB Mac.
PIN_LIMIT_BYTES = 128 * 2**20

_PROC_PIDREGIONPATHINFO = 8
_MAXPATHLEN = 1024

_darwin_libc = None
_darwin_objc = None
_activity_lock = threading.Lock()


class _ActivityToken:
    """Retained Objective-C NSProcessInfo activity handle; ended at most once."""

    __slots__ = ("ptr",)

    def __init__(self, ptr: int):
        self.ptr = ptr


def _objc():
    """Minimal libobjc bridge to NSProcessInfo (~6 ms, avoids ~770 ms PyObjC Foundation import)."""
    global _darwin_objc
    if sys.platform != "darwin":
        return None
    if _darwin_objc is None:
        foundation = ctypes.CDLL("/System/Library/Frameworks/Foundation.framework/Foundation")
        objc = ctypes.CDLL("/usr/lib/libobjc.A.dylib")
        objc.objc_getClass.argtypes = [ctypes.c_char_p]
        objc.objc_getClass.restype = ctypes.c_void_p
        objc.sel_registerName.argtypes = [ctypes.c_char_p]
        objc.sel_registerName.restype = ctypes.c_void_p
        objc.objc_autoreleasePoolPush.argtypes = []
        objc.objc_autoreleasePoolPush.restype = ctypes.c_void_p
        objc.objc_autoreleasePoolPop.argtypes = [ctypes.c_void_p]
        objc.objc_autoreleasePoolPop.restype = None
        cls_pi = objc.objc_getClass(b"NSProcessInfo")
        cls_str = objc.objc_getClass(b"NSString")
        if not cls_pi or not cls_str:
            return None
        _darwin_objc = {
            "foundation": foundation,
            "objc": objc,
            "cls_pi": cls_pi,
            "cls_str": cls_str,
            "sel_pi": objc.sel_registerName(b"processInfo"),
            "sel_str": objc.sel_registerName(b"stringWithUTF8String:"),
            "sel_begin": objc.sel_registerName(b"beginActivityWithOptions:reason:"),
            "sel_end": objc.sel_registerName(b"endActivity:"),
            "sel_retain": objc.sel_registerName(b"retain"),
            "sel_release": objc.sel_registerName(b"release"),
            "msg_0": ctypes.CFUNCTYPE(ctypes.c_void_p, ctypes.c_void_p, ctypes.c_void_p)(
                ("objc_msgSend", objc)
            ),
            "msg_cstr": ctypes.CFUNCTYPE(
                ctypes.c_void_p, ctypes.c_void_p, ctypes.c_void_p, ctypes.c_char_p
            )(("objc_msgSend", objc)),
            "msg_begin": ctypes.CFUNCTYPE(
                ctypes.c_void_p, ctypes.c_void_p, ctypes.c_void_p, ctypes.c_uint64, ctypes.c_void_p
            )(("objc_msgSend", objc)),
            "msg_void_id": ctypes.CFUNCTYPE(
                None, ctypes.c_void_p, ctypes.c_void_p, ctypes.c_void_p
            )(("objc_msgSend", objc)),
            "msg_void_0": ctypes.CFUNCTYPE(None, ctypes.c_void_p, ctypes.c_void_p)(
                ("objc_msgSend", objc)
            ),
        }
    return _darwin_objc


def _libc():
    """libc on macOS with the scheduling/VM prototypes configured; None off macOS."""
    global _darwin_libc
    if sys.platform != "darwin":
        return None
    if _darwin_libc is None:
        lib = ctypes.CDLL(None, use_errno=True)
        lib.pthread_set_qos_class_self_np.argtypes = [ctypes.c_uint, ctypes.c_int]
        lib.pthread_set_qos_class_self_np.restype = ctypes.c_int
        lib.setiopolicy_np.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_int]
        lib.setiopolicy_np.restype = ctypes.c_int
        lib.proc_pidinfo.argtypes = [
            ctypes.c_int,
            ctypes.c_int,
            ctypes.c_uint64,
            ctypes.c_void_p,
            ctypes.c_int,
        ]
        lib.proc_pidinfo.restype = ctypes.c_int
        lib.mlock.argtypes = lib.munlock.argtypes = [ctypes.c_void_p, ctypes.c_size_t]
        lib.mlock.restype = lib.munlock.restype = ctypes.c_int
        _darwin_libc = lib
    return _darwin_libc


def set_thread_qos(qos: int = QOS_USER_INTERACTIVE) -> bool:
    """Promote the calling thread to `qos` on macOS (P-cores, ahead of background work)."""
    lib = _libc()
    if lib is None:
        return False
    try:
        return lib.pthread_set_qos_class_self_np(qos, 0) == 0
    except (OSError, AttributeError):
        return False


def set_important_io() -> bool:
    """Mark this process's disk I/O as important so page-ins beat background thrash."""
    lib = _libc()
    if lib is None:
        return False
    try:
        return lib.setiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_PROCESS, IOPOL_IMPORTANT) == 0
    except (OSError, AttributeError):
        return False


def begin_activity(reason: str, *, latency_critical: bool = False) -> object | None:
    """Ask macOS not to App Nap or timer-coalesce this process; returns a token to end later."""
    try:
        rt = _objc()
        if rt is None:
            return None
        options = ACTIVITY_USER_INITIATED | (ACTIVITY_LATENCY_CRITICAL if latency_critical else 0)
        pool = rt["objc"].objc_autoreleasePoolPush()
        try:
            pi = rt["msg_0"](rt["cls_pi"], rt["sel_pi"])
            ns_reason = rt["msg_cstr"](
                rt["cls_str"], rt["sel_str"], reason.replace("\x00", "").encode("utf-8")
            )
            if not pi or not ns_reason:
                return None
            ptr = rt["msg_begin"](pi, rt["sel_begin"], options, ns_reason)
            if not ptr:
                return None
            rt["msg_0"](ptr, rt["sel_retain"])
            return _ActivityToken(ptr)
        finally:
            rt["objc"].objc_autoreleasePoolPop(pool)
    except Exception:
        return None


def end_activity(token: object | None) -> None:
    """Release an activity token returned by `begin_activity`."""
    if not isinstance(token, _ActivityToken) or sys.platform != "darwin":
        return
    with _activity_lock:
        ptr = token.ptr
        if not ptr:
            return
        token.ptr = 0
    try:
        rt = _objc()
        if rt is None:
            return
        pool = rt["objc"].objc_autoreleasePoolPush()
        try:
            pi = rt["msg_0"](rt["cls_pi"], rt["sel_pi"])
            if pi:
                rt["msg_void_id"](pi, rt["sel_end"], ptr)
            rt["msg_void_0"](ptr, rt["sel_release"])
        finally:
            rt["objc"].objc_autoreleasePoolPop(pool)
    except Exception:
        pass


@contextlib.contextmanager
def activity(reason: str, *, latency_critical: bool = False):
    """Hold a macOS process activity for the duration of a block."""
    token = begin_activity(reason, latency_critical=latency_critical)
    try:
        yield token
    finally:
        end_activity(token)


class _ProcRegionInfo(ctypes.Structure):
    _fields_ = [
        ("pri_protection", ctypes.c_uint32),
        ("pri_max_protection", ctypes.c_uint32),
        ("pri_inheritance", ctypes.c_uint32),
        ("pri_flags", ctypes.c_uint32),
        ("pri_offset", ctypes.c_uint64),
        ("pri_behavior", ctypes.c_uint32),
        ("pri_user_wired_count", ctypes.c_uint32),
        ("pri_user_tag", ctypes.c_uint32),
        ("pri_pages_resident", ctypes.c_uint32),
        ("pri_pages_shared_now_private", ctypes.c_uint32),
        ("pri_pages_swapped_out", ctypes.c_uint32),
        ("pri_pages_dirtied", ctypes.c_uint32),
        ("pri_ref_count", ctypes.c_uint32),
        ("pri_shadow_depth", ctypes.c_uint32),
        ("pri_share_mode", ctypes.c_uint32),
        ("pri_private_pages_resident", ctypes.c_uint32),
        ("pri_shared_pages_resident", ctypes.c_uint32),
        ("pri_obj_id", ctypes.c_uint32),
        ("pri_depth", ctypes.c_uint32),
        ("pri_address", ctypes.c_uint64),
        ("pri_size", ctypes.c_uint64),
    ]


class _VinfoStat(ctypes.Structure):
    _fields_ = [
        ("vst_dev", ctypes.c_uint32),
        ("vst_mode", ctypes.c_uint16),
        ("vst_nlink", ctypes.c_uint16),
        ("vst_ino", ctypes.c_uint64),
        ("vst_uid", ctypes.c_uint32),
        ("vst_gid", ctypes.c_uint32),
        ("vst_atime", ctypes.c_int64),
        ("vst_atimensec", ctypes.c_int64),
        ("vst_mtime", ctypes.c_int64),
        ("vst_mtimensec", ctypes.c_int64),
        ("vst_ctime", ctypes.c_int64),
        ("vst_ctimensec", ctypes.c_int64),
        ("vst_birthtime", ctypes.c_int64),
        ("vst_birthtimensec", ctypes.c_int64),
        ("vst_size", ctypes.c_int64),
        ("vst_blocks", ctypes.c_int64),
        ("vst_blksize", ctypes.c_int32),
        ("vst_flags", ctypes.c_uint32),
        ("vst_gen", ctypes.c_uint32),
        ("vst_rdev", ctypes.c_uint32),
        ("vst_qspare", ctypes.c_int64 * 2),
    ]


class _VnodeInfo(ctypes.Structure):
    _fields_ = [
        ("vi_stat", _VinfoStat),
        ("vi_type", ctypes.c_int),
        ("vi_pad", ctypes.c_int),
        ("vi_fsid", ctypes.c_int32 * 2),
    ]


class _VnodeInfoPath(ctypes.Structure):
    _fields_ = [("vip_vi", _VnodeInfo), ("vip_path", ctypes.c_char * _MAXPATHLEN)]


class _ProcRegionWithPath(ctypes.Structure):
    _fields_ = [("prp_prinfo", _ProcRegionInfo), ("prp_vip", _VnodeInfoPath)]


def mapped_coreml_files() -> list[Path]:
    """Compiled Core ML BNNS weight files mapped into this process (e5bundlecache / .bnnsir).

    Core ML compiles Preprocessor, Decoder and Joint into E5RT BNNS bundles and mmaps them as
    clean file-backed pages (~35.7 MB for Parakeet v3), which macOS evicts first under memory
    pressure. Walking our own VM regions via `proc_pidinfo` finds those exact files in ~3 ms
    without root or hardcoded cache paths.
    """
    lib = _libc()
    if lib is None:
        return []
    pid = os.getpid()
    addr = 0
    info = _ProcRegionWithPath()
    size = ctypes.sizeof(info)
    found: list[Path] = []
    seen: set[str] = set()
    try:
        while lib.proc_pidinfo(pid, _PROC_PIDREGIONPATHINFO, addr, ctypes.byref(info), size) > 0:
            raw = info.prp_vip.vip_path.decode("utf-8", "replace")
            if raw and raw not in seen and ("e5bundlecache" in raw or raw.endswith(".bnnsir")):
                seen.add(raw)
                path = Path(raw)
                if path.is_file():
                    found.append(path)
            nxt = info.prp_prinfo.pri_address + info.prp_prinfo.pri_size
            if nxt <= addr:
                break
            addr = nxt
    except (OSError, AttributeError):
        return []
    return found


def _mmap_span(mapping: mmap.mmap) -> tuple[int, int]:
    """(address, length) of a read-only mmap via backends.buffer_spans."""
    from .backends import buffer_spans

    spans = buffer_spans([mapping])
    return spans[0] if spans else (0, 0)


class PinnedFiles:
    """Small set of read-only files kept resident in RAM with `mlock`.

    Owns its own file descriptors and mmaps rather than touching Core ML's internal mappings,
    so unmapping never races; macOS's unified buffer cache shares the pinned physical pages
    with Core ML's mappings of the same files.
    """

    def __init__(self, entries: list[tuple[object, mmap.mmap, int, int, Path]] | None = None):
        self._entries = entries or []
        self.bytes = sum(length for _f, _mm, _addr, length, _p in self._entries)
        self.paths = [path for _f, _mm, _addr, _len, path in self._entries]

    @classmethod
    def pin(cls, paths: Iterable[Path], max_bytes: int = PIN_LIMIT_BYTES) -> PinnedFiles:
        lib = _libc()
        if lib is None or max_bytes <= 0:
            return cls()
        entries: list[tuple[object, mmap.mmap, int, int, Path]] = []
        seen: set[Path] = set()
        pinned_bytes = 0
        for path in paths:
            resolved = Path(path)
            if resolved in seen:
                continue
            seen.add(resolved)
            try:
                size = resolved.stat().st_size
            except OSError:
                continue
            if size <= 0 or pinned_bytes + size > max_bytes:
                continue
            handle = None
            mapping = None
            try:
                handle = resolved.open("rb")
                mapping = mmap.mmap(handle.fileno(), 0, access=mmap.ACCESS_READ)
                addr, length = _mmap_span(mapping)
                if addr and length and lib.mlock(addr, length) == 0:
                    entries.append((handle, mapping, addr, length, resolved))
                    pinned_bytes += length
                    handle = mapping = None
            except (OSError, ValueError):
                pass
            finally:
                if mapping is not None:
                    mapping.close()
                if handle is not None:
                    handle.close()
        return cls(entries)

    def close(self) -> None:
        lib = _libc()
        entries, self._entries = self._entries, []
        self.bytes = 0
        self.paths = []
        for handle, mapping, addr, length, _path in entries:
            if lib is not None:
                try:
                    lib.munlock(addr, length)
                except OSError:
                    pass
            try:
                mapping.close()
            except Exception:
                pass
            try:
                handle.close()
            except Exception:
                pass

    def __del__(self) -> None:
        self.close()
