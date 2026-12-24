"""The microphone, read out of PortAudio's own buffer.

With a callback, PortAudio runs Python on the CoreAudio thread once per block, and the
built-in microphone gives about a thousand blocks a second. Whenever another thread holds
the interpreter (a preview being decoded, a model loading), the block that is due cannot be
taken and its sound is gone, with no overflow reported: 5 to 10% of a long dictation. Here
PortAudio keeps the sound itself, in a buffer of several seconds that needs no Python, and
a thread of this process empties it whenever it gets to run.
"""

from __future__ import annotations

import ctypes
import threading

import sounddevice as sd
from loguru import logger

# PortAudio's buffer holds at least this many seconds of sound: the longest the engine may be busy.
BUFFER_S = 4.0
# How often it is emptied. The sound waits in the buffer meanwhile, so this only sets how
# promptly the pill's level and the live preview follow the voice.
POLL_S = 0.01
BLOCK_S = 0.01
# How long the end of a recording waits for a read under way.
READ_WAIT_S = 1.0
# CoreAudio's usual block, in the device's own frames (11 ms at 48 kHz).
DEVICE_FRAMES = 512


class InputStream:
    """`sd.InputStream` with a callback, except that `callback` runs on a thread of this
    process rather than CoreAudio's and gets every frame, late rather than never. `drain`
    hands over what has arrived so far, for a recording that is about to end."""

    def __init__(self, *, samplerate: int, callback, **options):
        self.callback = callback
        self.reading = threading.Lock()  # blocks reach the callback one at a time and in order
        self.ended = threading.Event()
        self.stream = sd.InputStream(
            samplerate=samplerate, latency=BUFFER_S, blocksize=round(samplerate * BLOCK_S), **options
        )
        _usual_device_blocks()

    @property
    def active(self) -> bool:
        """False once the stream has ended, by a stop or because its microphone went away."""
        return self.stream.active

    def start(self) -> None:
        self.stream.start()
        threading.Thread(target=self._read, name="v2t-mic", daemon=True).start()

    def drain(self) -> bool:
        """Give the callback everything that has arrived. It never waits for more: PortAudio is asked only for
        what it has. False when the read before it hangs."""
        if not self.reading.acquire(timeout=READ_WAIT_S):
            return False  # it must not hold up the hotkey
        try:
            frames = 0 if self.ended.is_set() else self.stream.read_available
            if frames > 0:
                block, overflowed = self.stream.read(frames)
                self.callback(block, frames, None, "input overflow" if overflowed else None)
            return True
        finally:
            self.reading.release()

    def _read(self) -> None:
        failed = False
        while not self.ended.wait(POLL_S):
            try:
                self.drain()
                failed = False
            except Exception as error:
                if not failed:  # once, not a hundred times a second
                    logger.warning(f"Could not read the microphone: {error}")
                failed = True

    def stop(self) -> None:
        self._end_reads()
        self.stream.stop()

    def close(self) -> None:
        self._end_reads()
        self.stream.close()

    def _end_reads(self) -> None:
        """Wait for a read under way, however long; none follows it. PortAudio frees the stream
        in a close, and a read still in it would go on in freed memory. With a read that never
        returns the stream stays open and its closing thread stays alive, which the engine
        treats as a stop that hangs: it restarts itself."""
        self.ended.set()
        with self.reading:
            pass


class PropertyAddress(ctypes.Structure):
    _fields_ = [("selector", ctypes.c_uint32), ("scope", ctypes.c_uint32), ("element", ctypes.c_uint32)]


def _usual_device_blocks() -> None:
    """Have CoreAudio go on delivering blocks of the usual size. Asked for a long buffer,
    PortAudio also makes the device's own blocks as large as it can (4096 frames), and the
    end of a dictation, up to a quarter of a second, would still be in one. The size is this
    process's own, so the device whose blocks are large is the one just opened. A failure
    costs only that delay."""
    try:
        audio = ctypes.CDLL("/System/Library/Frameworks/CoreAudio.framework/CoreAudio")
    except OSError:  # not macOS
        return

    def address(selector: bytes):
        everywhere = int.from_bytes(b"glob", "big")
        return ctypes.pointer(PropertyAddress(int.from_bytes(selector, "big"), everywhere, 0))

    size = ctypes.c_uint32(0)
    if audio.AudioObjectGetPropertyDataSize(1, address(b"dev#"), 0, None, ctypes.byref(size)):
        return
    devices = (ctypes.c_uint32 * (size.value // 4))()
    if audio.AudioObjectGetPropertyData(1, address(b"dev#"), 0, None, ctypes.byref(size), devices):
        return
    for device in devices[: size.value // 4]:
        frames, size = ctypes.c_uint32(0), ctypes.c_uint32(4)
        blocks = address(b"fsiz")
        status = audio.AudioObjectGetPropertyData(device, blocks, 0, None, ctypes.byref(size), ctypes.byref(frames))
        if status == 0 and frames.value > DEVICE_FRAMES:
            audio.AudioObjectSetPropertyData(
                device, blocks, 0, None, 4, ctypes.byref(ctypes.c_uint32(DEVICE_FRAMES))
            )
