# /// script
# requires-python = ">=3.11"
# dependencies = ["numpy", "soundfile"]
# ///
"""Build the transit-noise sets: clean read speech mixed with recorded transit and street noise.

Maintainer-only (#279). Dictations on the London Underground come back with many more mistakes
than at a desk, and no other grid set has loud transit noise. These sets put a number on it.

    uv run --script utils/asr_grid/fetch_transit.py     # download, then write every set

Speech: the grid's own 150 `ls-clean` clips (LibriSpeech test-clean, CC BY 4.0, openslr.org/12),
picked by grid.py's seeded sample, so `transit-clean` is `ls-clean` and every set below holds
the same 150 utterances. The test-clean archive is downloaded if it is not there yet.

Noise: DEMAND (Thiemann, Ito and Vincent 2013, CC BY 4.0, zenodo.org/records/1227121), the
16 kHz recordings, first microphone of the array (`ch01.wav`, 300 s each):

- metro: TMETRO, inside a moving subway train
- station: PSTATION, a busy subway station
- traffic: STRAFFIC, a street with heavy traffic
- bus: TBUS, inside a moving bus

Each clip gets one kind (the four in turn over a seeded shuffle of the clips, so 37 or 38 clips
each) and one seeded stretch of that recording. Only the level changes between sets: the noise
is scaled so that speech power over noise power, both over the whole clip, is the set's SNR
(20, 10, 5, 0, -5 and -10 dB), and a mix that would clip is scaled down as a whole, which keeps the
SNR. Writes `~/.v2t/eval/labelled/transit-<snr>/` with `audio/<id>.wav` (16-bit),
`transcripts.tsv` (id, text) and `noise.tsv` (id, kind, offset in seconds); `grid.py prepare`
then builds the manifests. A set already written is skipped. `denoise_transit.py` writes a denoised copy of each set beside it.
"""

from __future__ import annotations

import random
import shutil
import sys
import tarfile
import urllib.request
import zipfile
from pathlib import Path

import numpy as np
import soundfile as sf

sys.path.insert(0, str(Path(__file__).resolve().parent))
import grid  # the ls-clean sample, SEED and paths

LABELLED = grid.EVAL / "labelled"
DEMAND = LABELLED / "demand"
LIBRISPEECH_URL = "https://www.openslr.org/resources/12/test-clean.tar.gz"
DEMAND_URL = "https://zenodo.org/records/1227121/files/{env}_16k.zip?download=1"
NOISES = {"metro": "TMETRO", "station": "PSTATION", "traffic": "STRAFFIC", "bus": "TBUS"}
SNRS = (20, 10, 5, 0, -5, -10)  # dB; `transit-clean` is the speech alone


def set_name(snr: int | None) -> str:
    if snr is None:
        return "transit-clean"
    return f"transit-{snr}db" if snr >= 0 else f"transit-minus{-snr}db"


def download(url: str, dest: Path) -> Path:
    if dest.exists():
        return dest
    print(f"downloading {url}")
    partial = dest.with_name(dest.name + ".part")
    urllib.request.urlretrieve(url, partial)
    partial.rename(dest)
    return dest


def fetch_librispeech() -> None:
    """test-clean into grid.LIBRISPEECH, moved there only once fully extracted, so an
    interrupted extraction never leaves a split a rerun would trust."""
    if (grid.LIBRISPEECH / "test-clean").is_dir():
        return
    archive = download(LIBRISPEECH_URL, grid.private_dir(LABELLED) / "test-clean.tar.gz")
    staging = LABELLED / "test-clean.partial"
    shutil.rmtree(staging, ignore_errors=True)
    with tarfile.open(archive) as tar:  # LibriSpeech/test-clean/...
        tar.extractall(staging, filter="data")
    grid.LIBRISPEECH.mkdir(parents=True, exist_ok=True)
    (staging / "LibriSpeech/test-clean").rename(grid.LIBRISPEECH / "test-clean")
    shutil.rmtree(staging)
    archive.unlink()


def publish(path: Path, write) -> None:
    """`write(tmp)`, then rename it to `path`: a file that exists is complete."""
    tmp = path.with_name(path.name + ".part")
    write(tmp)
    tmp.rename(path)


def fetch_noise(kind: str) -> np.ndarray:
    env = NOISES[kind]
    wav = grid.private_dir(DEMAND) / f"{env}_ch01.wav"
    if not wav.exists():
        archive = download(DEMAND_URL.format(env=env), DEMAND / f"{env}_16k.zip")
        with zipfile.ZipFile(archive) as z:
            publish(wav, lambda tmp: tmp.write_bytes(z.read(f"{env}/ch01.wav")))
        archive.unlink()
    audio, rate = sf.read(str(wav), dtype="float32")
    assert rate == grid.SAMPLE_RATE, (wav, rate)
    return audio


def power(x: np.ndarray) -> float:
    return float(np.mean(np.square(x, dtype=np.float64)))


def mix(speech: np.ndarray, noise: np.ndarray, snr: float) -> np.ndarray:
    """Speech plus noise scaled to `snr` dB below it; scaled down as a whole if it would clip."""
    gain = np.sqrt(power(speech) / (power(noise) * 10 ** (snr / 10)))
    out = speech + gain * noise
    peak = float(np.max(np.abs(out)))
    return out / peak * 0.99 if peak > 0.99 else out


def main() -> None:
    fetch_librispeech()
    clips = grid.librispeech_set("test-clean")  # the 150 `ls-clean` clips, in order
    noises = {kind: fetch_noise(kind) for kind in NOISES}
    order = [c["id"] for c in clips]
    random.Random(grid.SEED).shuffle(order)
    kinds = list(NOISES)
    kind_of = {cid: kinds[i % len(kinds)] for i, cid in enumerate(order)}
    plan = []
    for clip in clips:
        speech, rate = sf.read(clip["path"], dtype="float32")
        assert rate == grid.SAMPLE_RATE
        noise = noises[kind_of[clip["id"]]]
        start = random.Random(f"{grid.SEED}-{clip['id']}").randrange(len(noise) - len(speech))
        plan.append((clip, speech, noise[start : start + len(speech)], start / grid.SAMPLE_RATE))
    for snr in (None, *SNRS):
        root = grid.private_dir(LABELLED / set_name(snr))
        if (root / "noise.tsv").exists():  # written last: the set is complete
            continue
        audio_dir = grid.private_dir(root / "audio")
        texts, kinds_tsv = [], []
        for clip, speech, noise, offset in plan:
            out = speech if snr is None else mix(speech, noise, snr)
            sf.write(str(audio_dir / f"{clip['id']}.wav"), out, grid.SAMPLE_RATE, subtype="PCM_16")
            texts.append(f"{clip['id']}\t{clip['text']}\n")
            kinds_tsv.append(f"{clip['id']}\t{'none' if snr is None else kind_of[clip['id']]}\t{offset:.2f}\n")
        (root / "transcripts.tsv").write_text("".join(texts))
        # last, and whole or not at all: it marks the set complete for this script and grid.py
        body = "".join(kinds_tsv)
        publish(root / "noise.tsv", lambda tmp, body=body: tmp.write_text(body))
        print(f"{root.name}: {len(plan)} clips -> {root}")


if __name__ == "__main__":
    main()
