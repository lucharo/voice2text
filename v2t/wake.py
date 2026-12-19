"""Wake phrase: say it, and a hands-free dictation starts.

Strictly on this Mac, and with nothing new to download: `Segmenter` finds each stretch of speech by its loudness
against the room's own noise floor, the speech model the engine already holds transcribes the first 2.5 s of it,
and `matches` checks whether that opens with the phrase. Measured with `utils/wake_word/measure.py`.
"""

from __future__ import annotations

import collections
import difflib
import re
from typing import NamedTuple

import numpy as np

RATE = 16000


class Heard(NamedTuple):
    """A piece of speech the listener heard (16 kHz), for the engine's model thread: when it ended (listener clock),
    and the engine's recording count then, so a piece heard before a dictation is never acted on after it."""

    piece: np.ndarray
    ended_at: float
    generation: int = 0


def resample(audio: np.ndarray, rate: int, to: int) -> np.ndarray:
    """Linear resampling, enough for speech the model transcribes: the listener runs at 16 kHz whatever the
    engine's capture rate (audio.sample_rate may be 48 kHz)."""
    if rate == to or not len(audio):
        return audio.astype(np.float32, copy=False)
    count = int(round(len(audio) * to / rate))
    return np.interp(np.arange(count) * rate / to, np.arange(len(audio)), audio).astype(np.float32)


class Segmenter:
    """Speech pieces out of a live stream, by loudness against the room's own noise floor.

    A frame (30 ms) is speech when it is `margin_db` louder than the quiet end (20th percentile) of the last 3 s,
    and louder than `floor_dbfs` at all. A piece starts on two speech frames in a row, keeps 150 ms from before them
    (the onset), ends after `hangover_s` without speech, and is cut at `max_speech_s` so a phrase said straight into
    dictation still ends a piece. Pieces shorter than `min_speech_s` are dropped: a cough, a click.
    """

    FRAME = RATE * 30 // 1000

    def __init__(
        self,
        *,
        margin_db: float = 9.0,
        floor_dbfs: float = -55.0,
        min_speech_s: float = 0.25,
        max_speech_s: float = 2.5,
        hangover_s: float = 0.3,
    ):
        self.margin_db = margin_db
        self.floor_dbfs = floor_dbfs
        self.min_frames = int(min_speech_s * 1000 / 30)
        self.max_frames = int(max_speech_s * 1000 / 30)
        self.hangover = int(hangover_s * 1000 / 30)
        self.history: collections.deque[float] = collections.deque(maxlen=100)  # 3 s of frame levels
        self.before: collections.deque[np.ndarray] = collections.deque(maxlen=5)  # 150 ms of onset
        self.pending = np.zeros(0, dtype=np.float32)
        self.piece: list[np.ndarray] = []
        self.loud = 0  # speech frames in a row before a piece starts
        self.quiet = 0  # frames without speech since the last one, inside a piece

    @staticmethod
    def level(frame: np.ndarray) -> float:
        return 10 * float(np.log10(np.mean(frame.astype(np.float64) ** 2) + 1e-12))

    def feed(self, audio: np.ndarray) -> list[np.ndarray]:
        """Takes 16 kHz mono float32; returns the pieces this audio completed."""
        self.pending = np.concatenate([self.pending, np.asarray(audio, dtype=np.float32).reshape(-1)])
        done = []
        while len(self.pending) >= self.FRAME:
            frame, self.pending = self.pending[: self.FRAME], self.pending[self.FRAME :]
            done += self._frame(frame)
        return done

    def flush(self) -> list[np.ndarray]:
        return self._end() if self.piece else []

    def _frame(self, frame: np.ndarray) -> list[np.ndarray]:
        level = self.level(frame)
        floor = float(np.percentile(self.history, 20)) if len(self.history) >= 10 else level
        speech = level > max(floor + self.margin_db, self.floor_dbfs)
        self.history.append(level)
        if not self.piece:
            self.loud = self.loud + 1 if speech else 0
            if self.loud >= 2:  # two in a row: speech, with its onset kept
                self.piece = [*self.before, frame]
                self.before.clear()
                self.quiet = 0
            else:
                self.before.append(frame)
            return []
        self.piece.append(frame)
        self.quiet = 0 if speech else self.quiet + 1
        if self.quiet >= self.hangover or len(self.piece) >= self.max_frames:
            return self._end()
        return []

    def _end(self) -> list[np.ndarray]:
        piece, self.piece, self.loud = self.piece, [], 0
        voiced = len(piece) - self.quiet
        self.quiet = 0
        return [np.concatenate(piece)] if voiced >= self.min_frames else []


def words(text: str) -> list[str]:
    """Lower case letters and digits only: "Start dictating." → ["start", "dictating"]."""
    return re.sub(r"[^a-z0-9 ]", " ", text.lower()).split()


def strip_phrase(text: str, phrase: str) -> str:
    """`text` without the phrase it opens with (and the punctuation after it), as typed: "Start dictating, buy
    milk." → "buy milk."; unchanged when it does not open with the phrase."""
    if not matches(text, phrase):
        return text
    spans = list(re.finditer(r"[A-Za-z0-9]+", text))
    count = len(words(phrase))
    if len(spans) < count:
        return text
    return text[spans[count - 1].end():].lstrip(" \t,.;:!?-\u2013\u2014")


def matches(text: str, phrase: str, *, close: float = 0.75) -> bool:
    """Whether `text` opens with `phrase`: word for word, or letter by letter at least `close` alike, which covers
    one sound misheard ("stop dictating" for "start dictating"). The measured false-start rate holds for 0.75."""
    want = words(phrase)
    heard = words(text)[: len(want)]
    if not want or len(heard) < len(want):
        return False
    return heard == want or difflib.SequenceMatcher(None, " ".join(heard), " ".join(want)).ratio() >= close


# --- the microphone ----------------------------------------------------------------------------------------------

# The Mac's own microphone, by the names macOS gives it. The listener uses only this one: opening a Bluetooth
# headset's microphone switches the headset to its call profile, and music drops to call quality.
BUILT_IN_NAMES = ("macbook", "built-in", "imac", "studio display")


def built_in_input(devices: list[dict]) -> int | None:
    """The index of the Mac's own microphone among PortAudio's `devices` (`sounddevice.query_devices()`), or None
    (a Mac mini or a Mac Studio with no display microphone)."""
    for index, device in enumerate(devices):
        name = str(device.get("name", "")).lower()
        if device.get("max_input_channels", 0) > 0 and any(word in name for word in BUILT_IN_NAMES):
            return index
    return None


def others_recording(own_pids: set[int]) -> bool:
    """Whether a process other than `own_pids` is taking audio input right now (a call), from CoreAudio's process
    objects (macOS 14.4 on). False when it cannot be told, so the listener keeps going on an older macOS."""
    import ctypes

    try:
        library = ctypes.CDLL("/System/Library/Frameworks/CoreAudio.framework/CoreAudio")
    except OSError:
        return False

    class Address(ctypes.Structure):
        _fields_ = [("selector", ctypes.c_uint32), ("scope", ctypes.c_uint32), ("element", ctypes.c_uint32)]

    def code(text: bytes) -> int:
        return int.from_bytes(text, "big")

    def read(obj: int, selector: bytes, value) -> bool:
        address = Address(code(selector), code(b"glob"), 0)
        size = ctypes.c_uint32(ctypes.sizeof(value))
        return library.AudioObjectGetPropertyData(obj, ctypes.byref(address), 0, None, ctypes.byref(size),
                                                  ctypes.byref(value)) == 0

    # kAudioHardwarePropertyProcessObjectList on kAudioObjectSystemObject (1)
    address = Address(code(b"prs#"), code(b"glob"), 0)
    size = ctypes.c_uint32(0)
    if library.AudioObjectGetPropertyDataSize(1, ctypes.byref(address), 0, None, ctypes.byref(size)) != 0:
        return False
    objects = (ctypes.c_uint32 * (size.value // 4))()
    if library.AudioObjectGetPropertyData(1, ctypes.byref(address), 0, None, ctypes.byref(size), objects) != 0:
        return False
    for obj in objects:
        pid, running = ctypes.c_int32(0), ctypes.c_uint32(0)
        # kAudioProcessPropertyPID, kAudioProcessPropertyIsRunningInput
        if read(obj, b"ppid", pid) and read(obj, b"piri", running) and running.value and pid.value not in own_pids:
            return True
    return False


class Listener:
    """Keeps the Mac's own microphone open (at 16 kHz) while the engine is idle, cuts what it hears into speech
    pieces and hands each to `heard(piece, ended_at)`, which the engine transcribes on its model thread.

    While any dictation records or is processed (`busy()`), it hands nothing on. It keeps its last few seconds, so
    the engine can start a dictation from the words said right after the phrase (`since`). Its own stream, apart
    from the dictation's: the dictation may record from another input, and closing this one on every key press would
    slow each start.
    """

    KEEP_S = 4.0

    def __init__(self, heard, busy, *, device: int | None, name: str = "", open_stream=None, clock=None):
        import queue
        import threading
        import time

        self.heard, self.busy = heard, busy
        self.device, self.rate, self.name = device, RATE, name
        self.clock = clock or time.monotonic
        # while a dictation the phrase started records: every block, handed on as it comes (see `take`)
        self.forward = None
        self.blocks: queue.Queue = queue.Queue()
        self.recent: collections.deque[tuple[float, np.ndarray]] = collections.deque()
        self.recent_lock = threading.Lock()
        self.segmenter = Segmenter()
        self.stream = None
        self.open_stream = open_stream or self._open
        self.worker: threading.Thread | None = None
        self.running = False

    def _open(self, callback):
        import sounddevice as sd

        stream = sd.InputStream(samplerate=self.rate, channels=1, dtype="float32", device=self.device,
                                callback=callback)
        stream.start()
        return stream

    def start(self) -> None:
        """Open the microphone and start the worker; a stream already open is kept."""
        import threading

        if self.stream is None:
            self.stream = self.open_stream(self._callback)
        if self.worker is None:
            self.running = True
            self.worker = threading.Thread(target=self._work, name="v2t-wake", daemon=True)
            self.worker.start()

    def close_stream(self, wait: float = 0.0) -> None:
        """Stop and close the microphone on its own thread (a stop can hang, PortAudio#1174), waiting up to `wait`
        seconds for it; `start` opens it again. The worker keeps waiting for blocks."""
        import threading

        stream, self.stream = self.stream, None
        if stream is None:
            return

        def close() -> None:
            for step in (stream.stop, stream.close):
                try:
                    step()
                except Exception:
                    pass

        closer = threading.Thread(target=close, name="v2t-wake-close", daemon=True)
        closer.start()
        if wait:
            closer.join(wait)

    def stop(self) -> None:
        self.running = False
        self.close_stream()
        self.blocks.put(None)

    def _callback(self, indata, frame_count, time_info, status) -> None:
        self.blocks.put((self.clock(), indata[:, 0].copy()))  # the CoreAudio thread only queues

    def since(self, at: float) -> np.ndarray:
        """What the microphone heard from `at` (the listener's clock) until now, at 16 kHz."""
        with self.recent_lock:
            return self._since(at)

    def take(self, at: float, begin) -> bool:
        """Hand a dictation what was heard since `at`, then every later block: `begin(audio)` starts it (setting
        `forward`) and says whether it did. Under the lock `feed` holds, so no block is lost or given twice."""
        with self.recent_lock:
            return bool(begin(self._since(at)))

    def _since(self, at: float) -> np.ndarray:
        kept = [(start, block) for start, block in self.recent if start + len(block) / self.rate > at]
        if not kept:
            return np.zeros(0, dtype=np.float32)
        audio = np.concatenate([block for _start, block in kept])
        return audio[max(0, int(round((at - kept[0][0]) * self.rate))):]

    def floor_db(self) -> float:
        """The room's noise floor, as the segmenter has it now: what a dictation's silence is measured against."""
        history = self.segmenter.history
        return float(np.percentile(history, 20)) if len(history) >= 10 else self.segmenter.floor_dbfs

    def _work(self) -> None:
        while self.running:
            item = self.blocks.get()
            if item is None:
                return
            self.feed(*item)

    def feed(self, at: float, block: np.ndarray) -> None:
        """One block from the microphone, `at` the time it came: kept, then cut into pieces unless the engine is
        busy with a dictation."""
        with self.recent_lock:
            self.recent.append((at, block))
            while self.recent and self.recent[0][0] < at - self.KEEP_S:
                self.recent.popleft()
            forward = self.forward
            if forward is not None:
                forward(block)
        if self.busy():
            self.segmenter.piece, self.segmenter.loud = [], 0  # nothing said during a dictation is a phrase
            return
        end = at + len(block) / self.rate
        for piece in self.segmenter.feed(block):
            self.heard(piece, end)


class SilenceMeter:
    """Ends a dictation the phrase started: `silent()` once, after `silence_s` with no block louder than the room
    before it (`floor_db`, measured before the dictation and never raised by the dictation's own speech, so a long
    monologue never reads as quiet). Fed the dictation's own blocks, from its audio callback."""

    def __init__(self, floor_db: float, silence_s: float, silent, *, margin_db: float = 9.0,
                 floor_dbfs: float = -55.0, clock=None):
        import time

        self.threshold = max(floor_db + margin_db, floor_dbfs)
        self.silence_s, self.silent = silence_s, silent
        self.clock = clock or time.monotonic
        self.last_speech = self.clock()
        self.fired = False

    def add(self, block: np.ndarray) -> None:
        now = self.clock()
        if Segmenter.level(block) > self.threshold:
            self.last_speech = now
        elif not self.fired and now - self.last_speech >= self.silence_s:
            self.fired = True
            self.silent()
