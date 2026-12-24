"""Wake phrase: say it, and a hands-free dictation starts.

Strictly on this Mac, and with nothing new to download: `Segmenter` finds each stretch of speech by its loudness
against the room's own noise floor, the speech model the engine already holds transcribes the first 2.5 s of it,
and `matches` checks whether that opens with the phrase. Measured with `utils/wake_word/measure.py`.
"""

from __future__ import annotations

import collections
import difflib
import re
import threading
import unicodedata
from typing import NamedTuple

import numpy as np

RATE = 16000


class Heard(NamedTuple):
    """A piece of speech the listener heard (16 kHz), for the engine's model thread: the listener's sample count
    where it ended (`Listener.take` continues from exactly there), the room's noise floor before it began, and the
    engine's recording count then, so a piece heard before a dictation is never acted on after it."""

    piece: np.ndarray
    ended: int
    floor_db: float
    generation: int = 0
    listener: object = None  # its sample counts are this listener's: a replaced listener's pieces are dropped


class Piece(NamedTuple):
    """One stretch of speech, with the sample count (since the segmenter began) where it ended, and the room's noise
    floor just before it began: what a dictation it starts measures silence against, before its own speech fills
    the level history."""

    audio: np.ndarray
    end: int
    floor_db: float
    opens: bool = True  # False: speech ran on from a piece cut at its longest, so this one opens no utterance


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
        self.position = 0  # samples consumed into frames
        self.start_floor = floor_dbfs  # the room's floor when the piece in hand began
        self.running_on = False  # the last piece was cut at its longest and no pause has come since
        self.gap = 0  # frames without speech in a row, between pieces
        self.start_opens = True  # whether the piece in hand began after a pause

    @staticmethod
    def level(frame: np.ndarray) -> float:
        return 10 * float(np.log10(np.mean(frame.astype(np.float64) ** 2) + 1e-12))

    def feed(self, audio: np.ndarray) -> list[np.ndarray]:
        """Takes 16 kHz mono float32; returns the pieces this audio completed."""
        return [piece.audio for piece in self.pieces(audio)]

    def pieces(self, audio: np.ndarray) -> list[Piece]:
        """As `feed`, with where each piece ended and the room's floor before it."""
        self.pending = np.concatenate([self.pending, np.asarray(audio, dtype=np.float32).reshape(-1)])
        done = []
        while len(self.pending) >= self.FRAME:
            frame, self.pending = self.pending[: self.FRAME], self.pending[self.FRAME :]
            self.position += self.FRAME
            done += self._frame(frame)
        return done

    def restart(self) -> None:
        """Drop the piece in hand: a recording or a call came between, so what follows opens a new utterance."""
        self.piece, self.loud, self.quiet = [], 0, 0
        self.before.clear()
        self.running_on = False

    def flush(self) -> list[np.ndarray]:
        return [piece.audio for piece in self.flush_pieces()]

    def flush_pieces(self) -> list[Piece]:
        """The piece in hand at the end of the audio, with where it ended and whether it opens an utterance."""
        return self._end() if self.piece else []

    def floor(self) -> float:
        """The room's noise floor now: the quiet end of the last 3 s."""
        return float(np.percentile(self.history, 20)) if len(self.history) >= 10 else self.floor_dbfs

    def _frame(self, frame: np.ndarray) -> list[Piece]:
        level = self.level(frame)
        floor = float(np.percentile(self.history, 20)) if len(self.history) >= 10 else level
        speech = level > max(floor + self.margin_db, self.floor_dbfs)
        if not self.piece:
            self.loud = self.loud + 1 if speech else 0
            self.gap = 0 if speech else self.gap + 1
            if self.gap >= self.hangover:
                self.running_on = False  # a pause: the next piece opens an utterance
            if self.loud >= 2:  # two in a row: speech, with its onset kept
                self.start_opens = not self.running_on
                self.start_floor = self.floor()  # before this speech joins the history
                self.piece = [*self.before, frame]
                self.before.clear()
                self.quiet = 0
            else:
                self.before.append(frame)
            self.history.append(level)
            return []
        self.history.append(level)
        self.piece.append(frame)
        self.quiet = 0 if speech else self.quiet + 1
        if self.quiet >= self.hangover or len(self.piece) >= self.max_frames:
            self.running_on = self.quiet < self.hangover  # cut mid-speech: what follows continues this utterance
            return self._end()
        return []

    def _end(self) -> list[Piece]:
        piece, self.piece, self.loud = self.piece, [], 0
        voiced = len(piece) - self.quiet
        self.quiet = 0
        if voiced < self.min_frames:
            return []
        return [Piece(np.concatenate(piece), self.position, self.start_floor, self.start_opens)]


def _spans(text: str) -> list[tuple[int, int]]:
    """Where each word is: letters and digits in any script, with the combining marks written on them (the vowel
    signs of Devanagari, Thai's tone marks), so "लिखो" is one word, not "लिख" and a stray "ो"."""
    spans, start = [], None
    for index, char in enumerate(text):
        joined = char.isalnum() or (start is not None and unicodedata.category(char).startswith("M"))
        if joined and start is None:
            start = index
        elif not joined and start is not None:
            spans.append((start, index))
            start = None
    if start is not None:
        spans.append((start, len(text)))
    return spans


def words(text: str) -> list[str]:
    """Words in any script, lower case, punctuation dropped: "Start dictating." → ["start", "dictating"],
    "hey 你好" → ["hey", "你好"]."""
    lower = text.lower()
    return [lower[a:b] for a, b in _spans(lower)]


class Resampler:
    """Linear resampling of a stream that arrives in blocks of any length, keeping its phase and last sample from one
    block to the next, so short odd-length blocks keep the stream's duration and shape (a dictation the phrase
    started is fed the listener's 16 kHz blocks at audio.sample_rate)."""

    def __init__(self, rate: int, to: int):
        self.rate, self.to = rate, to
        self.step = rate / to  # input samples per output sample
        self.phase = 0.0  # where the next output sample falls, in input samples from the next block's first
        self.last: float | None = None

    def __call__(self, block: np.ndarray) -> np.ndarray:
        block = np.asarray(block, dtype=np.float32).reshape(-1)
        if self.rate == self.to:
            return block
        if not len(block):
            return block
        x = block if self.last is None else np.concatenate([[np.float32(self.last)], block])
        start = self.phase + (0 if self.last is None else 1)
        count = int(np.floor((len(x) - 1 - start) / self.step)) + 1 if len(x) - 1 >= start else 0
        out = np.interp(start + np.arange(count) * self.step, np.arange(len(x)), x).astype(np.float32)
        self.phase = start + count * self.step - len(x)
        self.last = float(x[-1])
        return out


# Scripts written without spaces between words: Chinese (CJK ideographs and their extensions), Japanese kana,
# Thai, Lao, Khmer and Myanmar. Korean Hangul uses spaces, so it is matched word by word like Latin script.
_UNSPACED = re.compile(
    "[\u0e00-\u0eff\u1000-\u109f\u1780-\u17ff\u2e80-\u2fdf\u3040-\u30ff\u3400-\u4dbf\u4e00-\u9fff"
    "\uf900-\ufaff\U00020000-\U0003134f]"
)


# A phrase is matched within one piece of speech (Segmenter's max_speech_s, 2.5 s), so it must be short enough to say
# in one: up to 4 words, or 8 characters in a script written without spaces (about 2 s at an unhurried pace).
MAX_PHRASE_WORDS = 4
MAX_UNSPACED_LETTERS = 8


def phrase_problem(phrase: str) -> str | None:
    """Why `phrase` cannot work as a wake phrase, or None when it can."""
    if not re.search(r"[^\W_]", phrase):
        return "wake.phrase must have at least one letter or digit"
    if _unspaced(phrase) and len(_letters(phrase)) > MAX_UNSPACED_LETTERS:
        return f"wake.phrase must be at most {MAX_UNSPACED_LETTERS} characters, to be said in one breath"
    if len(words(phrase)) > MAX_PHRASE_WORDS:
        return f"wake.phrase must be at most {MAX_PHRASE_WORDS} words, to be said in one breath"
    return None


def _unspaced(phrase: str) -> bool:
    """Whether the phrase is in a script written without spaces between words (Chinese, Japanese, Thai): there a
    transcript's first "word" can run on into the dictation, so the phrase is matched letter by letter."""
    return bool(_UNSPACED.search(phrase))


def _letters(text: str) -> str:
    return "".join(words(text))


def strip_phrase(text: str, phrase: str) -> str:
    """`text` without the phrase it opens with (and the punctuation after it), as typed: "Start dictating, buy
    milk." → "buy milk.", "开始听写记下" → "记下", "Dictate -5 degrees" → "-5 degrees"; unchanged when it does not
    open with the phrase."""
    if not matches(text, phrase):
        return text
    cut = 0
    if _unspaced(phrase):
        # as many letters as the phrase has, punctuation and spaces skipped: the matched part, misheard or not
        left = len(_letters(phrase))
        for a, b in _spans(text):
            if b - a >= left:
                cut = a + left
                break
            left -= b - a
        while cut < len(text) and unicodedata.category(text[cut]).startswith("M"):
            cut += 1  # a mark written on the last letter belongs to it
    else:
        spans = _spans(text)
        count = len(words(phrase))
        if len(spans) < count:
            return text
        cut = spans[count - 1][1]
    rest = text[cut:]
    while True:  # the separators after the phrase go; a sign that belongs to a number stays
        trimmed = re.sub(r"^-+(?!\d)", "", rest.lstrip(" \t,.;:!?\u2013\u2014\u3001\u3002\uff0c\uff1a\uff01\uff1f"))
        if trimmed == rest:
            return rest
        rest = trimmed


def matches(text: str, phrase: str, *, close: float = 0.75) -> bool:
    """Whether `text` opens with `phrase`: word for word, or letter by letter at least `close` alike, which covers
    one sound misheard ("stop dictating" for "start dictating"). The measured false-start rate holds for 0.75."""
    want = words(phrase)
    if not want:
        return False
    if _unspaced(phrase):
        # "开始听写记下": the phrase runs straight into the dictation, with no space to split on, so its letters are
        # compared with as many of the transcript's (one misheard is still close)
        letters = _letters(phrase)
        heard = _letters(text)[: len(letters)]
        if len(heard) < len(letters):
            return False  # "开始听" for "开始听写": part of the phrase is not the phrase
        return heard == letters or difflib.SequenceMatcher(None, heard, letters).ratio() >= close
    heard = words(text)[: len(want)]
    if len(heard) < len(want):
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
    pieces and hands each to `heard(Heard)`, which the engine transcribes on its model thread.

    While any dictation records or is processed (`busy()`), it hands nothing on. It keeps its last few seconds, and
    everything after a piece the engine has not decided on yet (up to `MAX_KEEP_S`), so a dictation the phrase starts
    gets every word said after it (`take`). Positions are sample counts, so nothing is lost or given twice. Its own
    stream, apart from the dictation's: the dictation may record from another input, and closing this one on every
    key press would slow each start.
    """

    KEEP_S = 4.0
    MAX_KEEP_S = 30.0  # a model this far behind: the candidate is dropped rather than started with words missing
    # a phrase heard longer ago than this is not acted on, nor transcribed: a dictation starting that late would
    # surprise, and a backlog behind a slow model is drained without running it
    STALE_S = 5.0

    CALL_CHECK_S = 0.5  # how often it asks whether another app records (a call)

    def __init__(self, heard, busy, *, device: int | None, name: str = "", generation=lambda: 0,
                 in_call=lambda: False, open_stream=None):
        import queue

        self.heard, self.busy, self.generation, self.in_call = heard, busy, generation, in_call
        self.call_checked = -10**9  # sample position of the last call check
        self.call_until = -10**9  # sample position up to which a call may have been under way
        self.after_call = False  # a call just ended: no new piece until the room has been quiet a moment
        # since then, the level of each AFTER_CALL_WINDOW_S of sound (however the microphone splits it into blocks)
        self.after_call_levels: collections.deque[float] = collections.deque(maxlen=100)
        self.after_call_audio = np.zeros(0, dtype=np.float32)  # the part of a window not yet complete
        self.last_generation = None  # the engine's recording count at the last block
        self.device, self.rate, self.name = device, RATE, name
        self.blocks: queue.Queue = queue.Queue()
        self.recent: collections.deque[tuple[int, np.ndarray]] = collections.deque()  # (first sample, block)
        self.recent_lock = threading.Lock()
        self.position = 0  # samples received
        self.pending: set[int] = set()  # where pieces the engine has not decided on ended
        self.segmenter = Segmenter()
        # while a dictation the phrase started records: every block, handed on as it comes (see `take`)
        self.forward = None
        self.stream = None
        self.closer = None  # the thread closing the last stream
        self.open_stream = open_stream or self._open
        self.worker: threading.Thread | None = None
        self.running = False

    def _open(self, callback):
        from v2t import mic

        stream = mic.InputStream(samplerate=self.rate, channels=1, dtype="float32", device=self.device,
                                 callback=callback)
        stream.start()
        return stream

    def start(self) -> None:
        """Open the microphone and start the worker; a stream already open is kept."""
        if self.stream is None:
            self.stream = self.open_stream(self._callback)
        if self.worker is None:
            self.running = True
            self.worker = threading.Thread(target=self._work, name="v2t-wake", daemon=True)
            self.worker.start()

    def close_stream(self, wait: float = 0.0) -> bool:
        """Stop and close the microphone on its own thread (a stop can hang, PortAudio#1174), waiting up to `wait`
        seconds for it; `start` opens it again. The worker keeps waiting for blocks. Whether it has closed: a
        PortAudio re-init must not run while it is still stopping."""
        stream, self.stream = self.stream, None
        if stream is None:  # already closing (stop): wait for that close as for a new one
            if self.closer is not None and wait:
                self.closer.join(wait)
            return self.closer is None or not self.closer.is_alive()

        def close() -> None:
            for step in (stream.stop, stream.close):
                try:
                    step()
                except Exception:
                    pass

        closer = threading.Thread(target=close, name="v2t-wake-close", daemon=True)
        self.closer = closer
        closer.start()
        if wait:
            closer.join(wait)
        return not closer.is_alive()

    def stop(self, wait: float = 0.0) -> bool:
        """Stop the worker and close the microphone, waiting up to `wait` seconds; whether it has closed."""
        self.running = False
        closed = self.close_stream(wait)
        self.blocks.put(None)
        return closed

    def _callback(self, indata, frame_count, time_info, status) -> None:
        self.blocks.put(indata[:, 0].copy())  # the microphone's thread only queues

    def take(self, ended: int, begin, floor_db: float | None = None) -> bool:
        """Hand a dictation everything heard from sample `ended` on, then every later block: `begin(audio)` starts it
        (setting `forward`) and says whether it did. Under the lock `feed` holds, so no block is lost or given twice;
        False, with nothing begun, when that audio is no longer all kept. `floor_db`, the room's level before the
        phrase, becomes the level history again: speech that ran on from the phrase filled it, and the next phrase,
        said as soon as this dictation is done, is heard against the room, not that speech."""
        with self.recent_lock:
            audio = self._from(ended)
            begun = audio is not None and bool(begin(audio))
            if begun and floor_db is not None:
                self.segmenter.history.clear()
                self.segmenter.history.extend([floor_db] * 10)
            return begun

    def age_s(self, ended: int) -> float:
        """How long ago, in seconds of audio, the piece that ended at sample `ended` ended."""
        return (self.position - ended) / self.rate

    def decided(self, ended: int) -> None:
        """The engine is done with the piece that ended at `ended`: its audio need not be kept for it any more."""
        with self.recent_lock:
            self.pending.discard(ended)

    def _from(self, ended: int) -> np.ndarray | None:
        if self.recent and self.recent[0][0] > ended:
            return None  # evicted: the dictation would start with words missing
        kept = [(start, block) for start, block in self.recent if start + len(block) > ended]
        if not kept:
            return np.zeros(0, dtype=np.float32)
        return np.concatenate([block for _start, block in kept])[max(0, ended - kept[0][0]):]

    AFTER_CALL_WINDOW_S = 0.1

    def _room_learnt_after_call(self, level: float) -> bool:
        """When the room after the call is louder than the floor from before it (listening began during the call, or
        the room got noisier meanwhile), quiet is learnt from what came after: 10 s of steady sound (every 100 ms window
        within 6 dB), which is a room's noise, never speech, whose syllables swing far wider. Those levels replace the
        history, so the room's own noise is the floor from then on."""
        levels = self.after_call_levels
        if len(levels) < levels.maxlen:
            return False
        if max(levels) - min(levels) > 6 or level > min(levels) + 3:
            return False
        self.segmenter.history.clear()
        self.segmenter.history.extend(levels)
        return True

    def floor_db(self) -> float:
        return self.segmenter.floor()

    def _work(self) -> None:
        while self.running:
            block = self.blocks.get()
            if block is None:
                return
            if isinstance(block, threading.Event):  # see `flush`
                block.set()
                continue
            self.feed(block)

    def flush(self) -> None:
        """Hand on everything the microphone has given so far, for a dictation about to end. It waits a second at
        most: a worker held up must not hold up the hotkey."""
        if self.stream is not None:
            self.stream.drain()
        if self.worker is not None and self.worker.is_alive():
            reached = threading.Event()
            self.blocks.put(reached)
            reached.wait(1.0)

    def feed(self, block: np.ndarray) -> None:
        """One block from the microphone: kept, handed to a dictation the phrase started, then cut into pieces
        unless the engine is busy with a dictation."""
        with self.recent_lock:
            self.recent.append((self.position, block))
            self.position += len(block)
            # keep the last KEEP_S, and back to the oldest piece not decided on, but never more than MAX_KEEP_S
            oldest = min(self.pending, default=self.position)
            keep = max(int(self.KEEP_S * self.rate), self.position - oldest)
            keep = min(keep, int(self.MAX_KEEP_S * self.rate))
            while self.recent and self.recent[0][0] + len(self.recent[0][1]) < self.position - keep:
                self.recent.popleft()
            forward = self.forward
            if forward is not None:
                forward(block)
        if self.position - self.call_checked >= self.CALL_CHECK_S * self.rate:
            self.call_checked = self.position
            if self.in_call():
                self.call_until = self.position + int(self.CALL_CHECK_S * self.rate)  # until the next check says
                self.after_call = True
                self.after_call_levels.clear()
                self.after_call_audio = np.zeros(0, dtype=np.float32)
        generation = self.generation()
        if generation != self.last_generation:
            # a recording started since the last block, however briefly: a phrase half heard before it is stale
            self.last_generation = generation
            self.segmenter.restart()
        if self.busy() or self.position <= self.call_until:
            # nothing said during a dictation or a call is a phrase; the segmenter starts again after it, in step
            self.segmenter.restart()
            self.segmenter.pending = np.zeros(0, dtype=np.float32)
            self.segmenter.position = self.position
            return
        if self.after_call:
            # speech going on as the call ended began during it ("please ... start dictating"): wait for a pause
            # (a quiet block) before a new piece may start
            # against the room as it was before: the speech going on is kept out of the level history, so a long
            # stretch of it never becomes the floor and passes for quiet
            # judged on 100 ms windows, not the microphone's blocks (as short as 15 samples on a Mac's own mic):
            # one quiet millisecond between syllables is no pause, nor a second of them the room's noise
            self.segmenter.position = self.position
            audio = np.concatenate([self.after_call_audio, block.astype(np.float32).reshape(-1)])
            window = max(1, int(self.AFTER_CALL_WINDOW_S * self.rate))
            while len(audio) >= window:
                level, audio = Segmenter.level(audio[:window]), audio[window:]
                self.after_call_levels.append(level)
                loud = level > max(self.segmenter.floor() + self.segmenter.margin_db, self.segmenter.floor_dbfs)
                if not loud or self._room_learnt_after_call(level):
                    self.after_call = False
                    break
            self.after_call_audio = audio if self.after_call else np.zeros(0, dtype=np.float32)
            return
        for piece in self.segmenter.pieces(block):
            if not piece.opens:
                continue  # "... and then dictate the letter": a phrase mid-sentence is not a phrase
            # the segmenter counts the same samples from the same start, so its positions are ours
            with self.recent_lock:
                self.pending.add(piece.end)
            self.heard(Heard(piece.audio, piece.end, piece.floor_db, generation, self))


class SilenceMeter:
    """Ends a dictation the phrase started: `silent()` once, after `silence_s` with no block louder than the room
    before it (`floor_db`, measured before the dictation and never raised by the dictation's own speech, so a long
    monologue never reads as quiet). Fed the dictation's own blocks, from its audio callback.

    It counts sound, not time, in windows of `WINDOW_S`: after the engine was busy, seconds of sound come as one
    block, whose level as a whole says nothing about the words in it."""

    WINDOW_S = 0.01

    def __init__(self, floor_db: float, silence_s: float, silent, *, rate: int = RATE, margin_db: float = 9.0,
                 floor_dbfs: float = -55.0):
        self.threshold = max(floor_db + margin_db, floor_dbfs)
        self.window = round(rate * self.WINDOW_S)
        self.limit, self.silent = round(silence_s / self.WINDOW_S), silent
        self.quiet = 0  # windows since the last loud one
        self.audio = np.zeros(0, dtype=np.float32)  # the part of a window not yet complete
        self.fired = False

    def add(self, block: np.ndarray) -> None:
        audio = np.concatenate([self.audio, block])
        whole = len(audio) - len(audio) % self.window
        self.audio = audio[whole:]
        for window in audio[:whole].reshape(-1, self.window):
            self.quiet = 0 if Segmenter.level(window) > self.threshold else self.quiet + 1
            if self.quiet >= self.limit and not self.fired:
                self.fired = True
                self.silent()
