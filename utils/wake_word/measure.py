# /// script
# requires-python = ">=3.11"
# dependencies = ["sherpa-onnx==1.12.*", "sentencepiece", "soundfile", "numpy"]
# ///
# `vad-asr` also imports v2t: run it in the repo's project (`uv run --with sherpa-onnx --with sentencepiece
# --with soundfile python utils/wake_word/measure.py --detector vad-asr ...`)
"""How often an on-device wake word starts dictation by mistake, and how often it misses the word.

Two detectors, both on this Mac, nothing uploaded:
- `kws`: sherpa-onnx's open-vocabulary keyword spotter (Zipformer, GigaSpeech, 3.3M parameters, Apache-2.0),
  which takes the wake word as text, with no training.
- `vad-asr`: Silero VAD (MIT) finds each stretch of speech; the speech model v2t already runs (Parakeet v3,
  Core ML on the Neural Engine) transcribes its first 2.5 s, and the wake word must open the transcript.

False starts per hour: every file under the negatives (LibriSpeech test-clean and test-other read speech, DEMAND
office, living room, kitchen and café noise, and the last dictations v2t kept) streamed through the spotter.
Misses per 100 tries: each word spoken by every installed English `say` voice at three speeds, placed inside
DEMAND noise at 20, 10, 5 and 0 dB SNR. Cost: CPU seconds per audio hour, one thread.

    uv run --no-config --index-url https://pypi.org/simple utils/wake_word/measure.py \
        --data ~/.v2t/eval/wake-word/data --out ~/.v2t/eval/wake-word/results --threshold 0.25

Data (utils/wake_word/README.md lists the downloads): DATA/sherpa-onnx-kws-zipformer-gigaspeech-3.3M-2024-01-01,
DATA/LibriSpeech/test-{clean,other}, DATA/demand/<ENV>/ch01.wav. Results go to OUT as one JSON per threshold.
"""

from __future__ import annotations

import argparse
import json
import random
import re
import subprocess
import tempfile
import time
from pathlib import Path

import numpy as np
import sentencepiece
import sherpa_onnx
import soundfile as sf

RATE = 16000
WORDS = ["HEY VOICE", "HEY SCRIBE", "START DICTATING"]
# `vad-asr` checks every word on every transcript at once, so it takes more candidates for the same cost
MORE_WORDS = ["HEY VOICE", "HEY SCRIBE", "START DICTATING", "HEY DICTATION", "VOICE TO TEXT", "TAKE A NOTE"]
SNRS = [20, 10, 5, 0]
SPEEDS = [150, 185, 220]
# `say` voices that sound like a person: not the novelty voices that sing or warble, nor the 1990s synthesisers
# (Eloquence: Eddy, Flo, Grandma…; MacinTalk: Fred, Ralph…), which neither detector understands and no one sounds like
NOT_A_PERSON = {"Albert", "Bad News", "Bahh", "Bells", "Boing", "Bubbles", "Cellos", "Good News", "Jester", "Organ",
                "Superstar", "Trinoids", "Whisper", "Wobble", "Zarvox", "Eddy", "Flo", "Grandma", "Grandpa", "Reed",
                "Rocko", "Sandy", "Shelley", "Fred", "Ralph", "Kathy", "Junior"}


def spotter(model: Path, threshold: float, words: list[str], score: float) -> sherpa_onnx.KeywordSpotter:
    tokens = model / "tokens.txt"
    # the model's own BPE pieces, as sherpa-onnx-cli text2token writes them (its helper also wants pypinyin)
    pieces = sentencepiece.SentencePieceProcessor(model_file=str(model / "bpe.model"))
    encoded = [pieces.encode(w, out_type=str) for w in words]
    keywords = Path(tempfile.mkdtemp()) / "keywords.txt"
    keywords.write_text("".join(" ".join(t) + f" @{w.replace(' ', '_')}\n" for t, w in zip(encoded, words)))
    return sherpa_onnx.KeywordSpotter(
        tokens=str(tokens),
        encoder=str(model / "encoder-epoch-12-avg-2-chunk-16-left-64.int8.onnx"),
        decoder=str(model / "decoder-epoch-12-avg-2-chunk-16-left-64.onnx"),
        joiner=str(model / "joiner-epoch-12-avg-2-chunk-16-left-64.int8.onnx"),
        num_threads=1,
        keywords_file=str(keywords),
        keywords_score=score,
        keywords_threshold=threshold,
        max_active_paths=4,
        num_trailing_blanks=1,
        provider="cpu",
    )


def detect(kws, audio: np.ndarray) -> list[tuple[str, float]]:
    """Every keyword found in `audio` (16 kHz mono float32), with the second it fired, fed 100 ms at a time
    as a live microphone would."""
    if isinstance(kws, VadAsr):
        return kws.detect(audio)
    stream = kws.create_stream()
    found, step = [], RATE // 10
    for start in range(0, len(audio), step):
        stream.accept_waveform(RATE, audio[start:start + step])
        while kws.is_ready(stream):
            kws.decode_stream(stream)
            if result := kws.get_result(stream):
                found.append((result, (start + step) / RATE))
                kws.reset_stream(stream)  # one start per word, as dictation would begin
    stream.input_finished()
    while kws.is_ready(stream):
        kws.decode_stream(stream)
        if result := kws.get_result(stream):
            found.append((result, len(audio) / RATE))
            kws.reset_stream(stream)
    return found


class VadAsr:
    """Silero VAD, then the speech model on the start of each stretch of speech: fires when the transcript opens
    with the wake word. `detect` matches `KeywordSpotter`'s results: (label, second it fired)."""

    def __init__(self, data: Path, words: list[str], vad: str = "silero"):
        from v2t.backends import ParakeetCoreMLSTT

        self.vad = vad  # "silero", or "energy": v2t.wake.Segmenter, what the engine ships, with nothing to download
        config = sherpa_onnx.VadModelConfig()
        config.silero_vad.model = str(data / "silero_vad.onnx")
        config.silero_vad.threshold = 0.5
        config.silero_vad.min_silence_duration = 0.3
        config.silero_vad.min_speech_duration = 0.25
        config.silero_vad.max_speech_duration = 2.5  # a word said straight into dictation still ends a piece
        config.sample_rate = RATE
        self.config = config
        self.stt = ParakeetCoreMLSTT()
        self.stt.decode(np.zeros(RATE, dtype=np.float32))  # the first Neural Engine load compiles
        self.words = {w: re.sub(r"[^a-z ]", "", w.lower()).split() for w in words}
        self.phrases = {w: w.lower() for w in words}  # as typed, digits kept ("v2t"): the engine's matcher's input
        self.decodes = 0
        self.decode_s = 0.0

    def detect(self, audio: np.ndarray) -> list[tuple[str, float]]:
        if self.vad == "energy":
            return self._detect_energy(audio)
        vad = sherpa_onnx.VoiceActivityDetector(self.config, buffer_size_in_seconds=60)
        found = []
        window = self.config.silero_vad.window_size
        for start in range(0, len(audio), window):
            vad.accept_waveform(audio[start:start + window])
            found += self._drain(vad, (start + window) / RATE)
        vad.flush()
        return found + self._drain(vad, len(audio) / RATE)

    def _detect_energy(self, audio: np.ndarray) -> list[tuple[str, float]]:
        from v2t import wake

        segmenter, found = wake.Segmenter(), []
        step = RATE // 10  # 100 ms at a time, as a live microphone
        for start in range(0, len(audio), step):
            for piece in segmenter.pieces(audio[start:start + step]):
                if piece.opens:  # as the listener: speech run on past a 2.5 s cut opens nothing
                    found += self._match(piece.audio, (start + step) / RATE)
        for piece in segmenter.flush_pieces():
            if piece.opens:
                found += self._match(piece.audio, len(audio) / RATE)
        return found

    def _match(self, piece: np.ndarray, now: float) -> list[tuple[str, float]]:
        from v2t import wake

        t0 = time.perf_counter()
        text = self.stt.decode(piece)
        self.decode_s += time.perf_counter() - t0
        self.decodes += 1
        found = []
        for label, phrase in self.phrases.items():
            if wake.matches(text, phrase, close=1.01):  # word for word only
                found.append((label.replace(" ", "_"), now))
            if wake.matches(text, phrase):
                found.append((label.replace(" ", "_") + "~", now))
        return found

    def _drain(self, vad, now: float) -> list[tuple[str, float]]:
        found = []
        while not vad.empty():
            piece = np.asarray(vad.front.samples, dtype=np.float32)
            vad.pop()
            t0 = time.perf_counter()
            text = self.stt.decode(piece)
            self.decode_s += time.perf_counter() - t0
            self.decodes += 1
            heard = re.sub(r"[^a-z ]", " ", text.lower()).split()
            for label, word in self.words.items():
                if heard[:len(word)] == word:
                    found.append((label.replace(" ", "_"), now))
                # close enough, letter by letter, to cover a sound misheard (voice/boys, start/stop): `~` marks it
                if self.close(heard[:len(word)], word):
                    found.append((label.replace(" ", "_") + "~", now))
        return found

    @staticmethod
    def close(heard: list[str], word: list[str], ratio: float = 0.75) -> bool:
        import difflib

        return len(heard) == len(word) and difflib.SequenceMatcher(None, " ".join(heard), " ".join(word)).ratio() >= ratio


def load(path: Path) -> np.ndarray:
    audio, rate = sf.read(path, dtype="float32", always_2d=True)
    audio = audio[:, 0]
    if rate != RATE:  # v2t's own recordings are 16 kHz; anything else is resampled crudely, it is noise
        audio = np.interp(np.arange(0, len(audio), rate / RATE), np.arange(len(audio)), audio).astype(np.float32)
    return audio


def not_wake_started(recordings: Path) -> set[str]:
    """History ids of dictations known not to have been started by the wake phrase (trigger hold or latched):
    only their recordings are negatives. A recording with no history row (history off, or the phrase alone with
    nothing to paste) may open with the phrase, so it is left out."""
    import sqlite3

    history = recordings.parent.parent / "history" / "history.sqlite"
    if not history.exists():
        return set()
    with sqlite3.connect(f"file:{history}?mode=ro", uri=True) as db:
        try:
            rows = db.execute("SELECT id FROM transcriptions WHERE trigger IN ('hold', 'latched')")
            return {str(row[0]) for row in rows}
        except sqlite3.Error:
            return set()


def negatives(data: Path, recordings: Path) -> list[tuple[str, Path]]:
    files = [("read speech", p) for p in sorted((data / "LibriSpeech").rglob("*.flac"))]
    files += [("room noise", p) for p in sorted((data / "demand").glob("*/ch01.wav"))]
    known = not_wake_started(recordings)
    files += [("your dictations", p) for p in sorted(recordings.glob("*.wav"))
              if re.sub(r"^.*Z[-_]", "", p.stem) in known]
    return files


def voices() -> list[str]:
    listing = subprocess.run(["say", "-v", "?"], capture_output=True, text=True, check=True).stdout
    names = [m.group(1).strip() for m in re.finditer(r"^(.+?)\s+(en_[A-Z]{2})\s+#", listing, re.M)]
    return [n for n in dict.fromkeys(names) if n.split(" (")[0] not in NOT_A_PERSON]


def spoken(word: str, voice: str, speed: int, folder: Path) -> np.ndarray:
    path = folder / f"{re.sub(r'[^A-Za-z0-9]+', '_', voice)}-{speed}-{word.replace(' ', '_')}.wav"
    if not path.exists():
        subprocess.run(["say", "-v", voice, "-r", str(speed), "--data-format=LEF32@16000", "-o", str(path), word.lower()],
                       check=True, capture_output=True)
    return load(path)


def mix(word: np.ndarray, noise: np.ndarray, snr: float, rng: random.Random) -> tuple[np.ndarray, float]:
    """The word 1.5 s into 4 s of noise at `snr` dB (power of the spoken part against the noise)."""
    total = int(1.5 * RATE) * 2 + len(word)
    offset = rng.randrange(0, len(noise) - total)
    bed = noise[offset:offset + total].copy()
    voiced = word[np.abs(word) > 0.01]
    gain = np.sqrt(np.mean(voiced ** 2) / (np.mean(bed ** 2) * 10 ** (snr / 10) + 1e-12))
    bed[int(1.5 * RATE):int(1.5 * RATE) + len(word)] += word / max(gain, 1e-6)
    return bed / max(1.0, np.abs(bed).max()), 1.5 + len(word) / RATE


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--data", type=Path, required=True)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--threshold", type=float, default=0.25)
    parser.add_argument("--score", type=float, default=2.0, help="the keyword spotter's boost for the words")
    parser.add_argument("--recordings", type=Path, default=Path.home() / ".v2t/run/recordings")
    parser.add_argument("--skip-negatives", action="store_true")
    parser.add_argument("--detector", choices=["kws", "vad-asr"], default="kws")
    parser.add_argument("--words", help="comma-separated phrases to score instead of the built-in candidates")
    parser.add_argument("--vad", choices=["silero", "energy"], default="silero", help="vad-asr's speech finder")
    args = parser.parse_args()
    model = args.data / "sherpa-onnx-kws-zipformer-gigaspeech-3.3M-2024-01-01"
    words = ([w.strip().upper() for w in args.words.split(",") if w.strip()] if args.words
             else WORDS if args.detector == "kws" else MORE_WORDS)
    kws = spotter(model, args.threshold, words, args.score) if args.detector == "kws" else VadAsr(args.data, words, args.vad)
    # each way of matching a word is scored on its own: exact, and for vad-asr, close (`~`)
    labels = {w: [w.replace(" ", "_")] + ([w.replace(" ", "_") + "~"] if args.detector == "vad-asr" else []) for w in words}
    args.out.mkdir(parents=True, exist_ok=True)
    report: dict = {"detector": args.detector, "threshold": args.threshold, "score": args.score, "words": words,
                    "model": model.name if args.detector == "kws" else f"{args.vad} vad + parakeet-coreml"}

    # misses per 100 tries
    rng = random.Random(7)
    noises = [load(p) for p in sorted((args.data / "demand").glob("*/ch01.wav"))]
    by_voice: dict[str, list[int]] = {}
    said = args.out.parent / "said"
    said.mkdir(parents=True, exist_ok=True)
    tries = {label: {snr: [0, 0] for snr in SNRS} for w in words for label in labels[w]}  # [heard, tried]
    wrong_word, delays = 0, []
    for voice in voices():
        for speed in SPEEDS:
            for word in words:
                clip = spoken(word, voice, speed, said)
                for snr in SNRS:
                    for noise in noises:  # each room: office, living room, kitchen, café
                        audio, word_end = mix(clip, noise, snr, rng)
                        found = detect(kws, audio)
                        fired = {r for r, _ in found}
                        wrong_word += sum(1 for r in fired if r.rstrip("~") != word.replace(" ", "_"))
                        by_voice.setdefault(voice, [0, 0])[1] += 1
                        for label in labels[word]:
                            tries[label][snr][1] += 1
                            hits = [t for r, t in found if r == label]
                            if hits:
                                tries[label][snr][0] += 1
                                if label == labels[word][0]:
                                    by_voice[voice][0] += 1
                                    delays.append(hits[0] - word_end)
    report["misses_per_100"] = {w: {str(s): round(100 * (t - h) / t, 1) for s, (h, t) in by.items()} for w, by in tries.items()}
    report["tries_per_cell"] = next(iter(next(iter(tries.values())).values()))[1]
    report["other_word_fired"] = wrong_word
    report["heard_per_100_by_voice"] = {v: round(100 * h / t, 1) for v, (h, t) in by_voice.items()}
    report["delay_after_word_s"] = {"median": float(np.median(delays)) if delays else None,
                                    "p90": float(np.percentile(delays, 90)) if delays else None}

    # false starts per hour, and CPU per audio hour
    if not args.skip_negatives:
        by_kind: dict[str, dict] = {}
        if isinstance(kws, VadAsr):
            kws.decodes, kws.decode_s = 0, 0.0  # the negatives' own
        cpu0 = time.process_time()
        audio_s = 0.0
        examples = []
        for kind, path in negatives(args.data, args.recordings):
            audio = load(path)
            audio_s += len(audio) / RATE
            found = detect(kws, audio)
            # exact and close matching are two ways of deciding, each counted on its own: one segment that matches
            # word for word also matches closely, and adding the two would count one false start twice
            entry = by_kind.setdefault(kind, {"hours": 0.0, "false_starts": 0, "false_starts_close": 0, "by_word": {}})
            entry["hours"] += len(audio) / RATE / 3600
            entry["false_starts"] += sum(1 for r, _ in found if not r.endswith("~"))
            entry["false_starts_close"] += sum(1 for r, _ in found if r.endswith("~"))
            for r, t in found:
                entry["by_word"][r] = entry["by_word"].get(r, 0) + 1
                if len(examples) < 40:
                    examples.append({"file": path.name, "kind": kind, "word": r, "at_s": round(t, 1)})
        cpu = time.process_time() - cpu0
        for entry in by_kind.values():
            entry["per_hour"] = round(entry["false_starts"] / entry["hours"], 2) if entry["hours"] else None
            entry["per_hour_close"] = round(entry["false_starts_close"] / entry["hours"], 2) if entry["hours"] else None
            entry["hours"] = round(entry["hours"], 2)
        report["false_starts"] = by_kind
        report["false_start_examples"] = examples
        report["cpu_share_of_one_core"] = round(cpu / audio_s, 4)
        if isinstance(kws, VadAsr):
            report["speech_model_decodes_per_hour"] = round(kws.decodes / (audio_s / 3600), 1)
            report["speech_model_seconds_per_hour"] = round(kws.decode_s / (audio_s / 3600), 1)
    path = args.out / (f"{args.detector}-threshold-{args.threshold:.2f}.json" if args.detector == "kws"
                       else "vad-asr.json" if args.vad == "silero" else "energy-asr.json")
    path.write_text(json.dumps(report, indent=1))
    print(json.dumps(report, indent=1))


if __name__ == "__main__":
    main()
