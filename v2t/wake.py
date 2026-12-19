"""Wake phrase: say it, and a hands-free dictation starts.

Strictly on this Mac, and with nothing new to download: `Segmenter` finds each stretch of speech by its loudness
against the room's own noise floor, the speech model the engine already holds transcribes the first 2.5 s of it,
and `matches` checks whether that opens with the phrase. Measured with `utils/wake_word/measure.py`.
"""

from __future__ import annotations

import collections
import difflib
import re

import numpy as np

RATE = 16000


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


def matches(text: str, phrase: str, *, close: float = 0.75) -> bool:
    """Whether `text` opens with `phrase`: word for word, or letter by letter at least `close` alike, which covers
    one sound misheard ("stop dictating" for "start dictating"). The measured false-start rate holds for 0.75."""
    want = words(phrase)
    heard = words(text)[: len(want)]
    if not want or len(heard) < len(want):
        return False
    return heard == want or difflib.SequenceMatcher(None, " ".join(heard), " ".join(want)).ratio() >= close
