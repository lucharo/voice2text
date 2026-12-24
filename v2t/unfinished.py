"""The audio of a dictation still under way, saved as it grows: a crash or a power cut then costs its last few
seconds, not all of it (#452).

One 16-bit, 16 kHz WAV each in run/unfinished/, owner-only and out of backups, gone as soon as its text is made or the
dictation is dropped. What is there when v2t starts was cut off, and is turned into text then: it stays until that text
is in the history, but its name counts the tries (`…~1.wav`), so that one that crashes v2t cannot do so at every start.
The Swift engine keeps and finds the same files (engine/Sources/V2TStore/Unfinished.swift).
"""

import ctypes
import os
import plistlib
import struct
import sys
import threading
import uuid
from datetime import datetime, timezone
from pathlib import Path

import numpy as np
from loguru import logger

from . import config

SAVE_EVERY_S = 3.0
RATE = 16000
HEADER = 44
TRIES = 2


def pcm16(audio: np.ndarray) -> np.ndarray:
    """16-bit PCM of float audio (full scale 1). Clipped first: resampling overshoots
    ±1.0 on loud transients, and a bare int16 cast wraps those samples into
    full-scale clicks of the opposite sign (#312)."""
    return (np.clip(audio, -1.0, 1.0) * 32767).astype(np.int16)


class Saving:
    """Saves `recording` (app.Capture), which the microphone's thread adds to, on a thread of its own until `finish`.
    `rate` is what the microphone was asked for."""

    def __init__(self, recording, rate: int, every: float = SAVE_EVERY_S):
        self.recording, self.rate, self.every = recording, rate, every
        self.path = config.unfinished_dir() / f"{config.recording_stamp()}-{uuid.uuid4().hex[:8]}.wav"
        self.taken = self.written = 0  # blocks, and bytes of audio, known to be in the file
        self.over, self.lock = threading.Event(), threading.Lock()
        self.removed = self.failed = False
        self.thread = threading.Thread(target=self._run, daemon=True, name="v2t-unfinished")
        self.thread.start()

    def _run(self) -> None:
        while not self.over.wait(self.every):
            self.save()
        self.save()  # the end of it, which its text is still to be made from

    def save(self) -> None:
        """Add what came since the last time. What could not be written (a full disk) is tried again with the next."""
        with self.lock:
            if self.removed:
                return
            audio, taken = self.recording.since(self.taken, self.rate, self.over.is_set())
            if not len(audio):
                return
            data = pcm16(audio).astype("<i2").tobytes()
            try:
                if not self.written:
                    _make_folder(self.path.parent)
                with os.fdopen(os.open(self.path, os.O_RDWR | os.O_CREAT, 0o600), "r+b") as file:
                    if not self.written:
                        file.write(_header())
                    file.truncate(HEADER + self.written)  # what a failed try left after it
                    file.seek(HEADER + self.written)
                    file.write(data)
                    file.flush()
                    os.fsync(file.fileno())
            except OSError as error:
                if not self.failed:
                    logger.warning(f"Could not save the recording while it goes on: {error}")
                self.failed = True
                return
            self.taken = taken
            self.written += len(data)

    def finish(self) -> None:
        """No more audio comes: the thread saves the rest and ends."""
        self.over.set()

    def remove(self) -> None:
        """Its text is made, or it was dropped."""
        self.over.set()
        with self.lock:
            self.removed = True
            remove(self.path)


def _header() -> bytes:
    """A WAV header that names no length: the file grows, and `read` goes by its size."""
    return struct.pack("<4sI8sIHHIIHH4sI", b"RIFF", 36, b"WAVEfmt ", 16, 1, 1, RATE, RATE * 2, 2, 16, b"data", 0)


def _make_folder(folder: Path) -> None:
    folder.mkdir(exist_ok=True, mode=0o700)
    folder.chmod(0o700)
    if sys.platform != "darwin":
        return
    # as `tmutil addexclusion` marks it; os has no setxattr on a Mac, and Foundation takes long to import
    mark = plistlib.dumps("com.apple.backupd", fmt=plistlib.FMT_BINARY)
    name = b"com.apple.metadata:com_apple_backup_excludeItem"
    if ctypes.CDLL(None).setxattr(os.fsencode(folder), name, mark, ctypes.c_size_t(len(mark)), 0, 0):
        logger.warning("Could not keep the unfinished recordings out of backups")


def left() -> list[Path]:
    """The recordings a crash cut off, oldest first. Ask before anything is recorded."""
    return sorted(config.unfinished_dir().glob("*.wav"))


def next_try(path: Path) -> Path | None:
    """The recording under the name of its next try. None where it has had its last: it is gone then."""
    name, _, tries = path.stem.partition("~")
    if tries == str(TRIES):
        logger.warning(f"Deleting a recording cut off by a crash: {TRIES} tries gave no text")
        remove(path)
        return None
    return path.rename(path.with_name(f"{name}~{int(tries or 0) + 1}.wav"))


def put_back(path: Path) -> None:
    """That try did not count: nothing crashed, but its text could not be written."""
    path.rename(path.with_name(path.stem.partition("~")[0] + ".wav"))


def read(path: Path) -> np.ndarray | None:
    """Its audio, as the microphone gives it, at RATE. None where it is no such recording."""
    data = path.read_bytes()
    if data[:HEADER] != _header():
        return None
    samples = np.frombuffer(data[HEADER : len(data) - (len(data) - HEADER) % 2], dtype="<i2")
    return (samples.astype(np.float32) / 32767).reshape(-1, 1)


def began(path: Path) -> str | None:
    """When it was made, as the history writes it."""
    try:
        moment = datetime.strptime(path.name[:20], "%Y-%m-%dT%H-%M-%SZ")
    except ValueError:
        return None
    return moment.replace(tzinfo=timezone.utc).isoformat(timespec="seconds")


def remove(path: Path) -> None:
    try:
        path.unlink(missing_ok=True)
    except OSError as error:
        logger.warning(f"Could not delete an unfinished recording: {error}")
