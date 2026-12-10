# /// script
# requires-python = ">=3.11"
# dependencies = ["numpy", "soundfile", "soxr"]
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

The `tube-<snr>` sets mix the same clips, at the same levels, with real London Underground
recordings from Freesound instead (no `tube-clean`: that is `transit-clean`), since DEMAND's
metro is not the Tube: `train` (eight rides
on board, Victoria, Jubilee, Bakerloo and District lines among them) or `platform` (four
recordings of trains arriving and leaving), half the clips each. Each clip takes a seeded
recording of its kind and a seeded stretch of it. The recordings are the sites' public 128 kbit/s
MP3 previews (the originals need a login), mixed to mono and resampled to 16 kHz; TUBE lists
each one with its author and licence (CC0 or CC BY).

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
TUBE_DIR = LABELLED / "tube-noise"
FREESOUND = "https://cdn.freesound.org/previews/{prefix}/{id}_{user}-hq.mp3"
# kind -> (Freesound id, uploader id, author, licence, what it is)
TUBE = {
    "train": [
        (416866, 5121236, "InspectorJ", "CC BY 4.0", "London Underground Train, Interior, A"),
        (252288, 623488, "blaukreuz", "CC0", "District line, Westminster to Victoria, inside"),
        (267701, 4486188, "kwahmah_02", "CC BY 3.0", "evening journey on the Jubilee line"),
        (223836, 571436, "3bagbrew", "CC0", "Last Train to Brixton (Victoria line)"),
        (178893, 3299593, "Motion_S", "CC BY 4.0", "London Underground Tube Ride"),
        (265281, 4486188, "kwahmah_02", "CC BY 3.0", "Baker Street to Piccadilly Circus"),
        (265283, 4486188, "kwahmah_02", "CC BY 3.0", "Bromley-by-Bow to Whitechapel"),
        (47241, 323828, "Noise Cuisine", "CC BY 4.0", "tube arrives at station, ride in full train"),
    ],
    "platform": [
        (265278, 4486188, "kwahmah_02", "CC BY 3.0", "Stratford station ambience"),
        (124693, 1848966, "keithpeter", "CC0", "Aldgate East, train arrives and departs"),
        (401989, 5121236, "InspectorJ", "CC BY 4.0", "London Underground, Arriving, A"),
        (178899, 3299593, "Motion_S", "CC BY 4.0", "London Underground Tube Departing"),
    ],
}


def set_name(snr: int | None, family: str = "transit") -> str:
    if snr is None:
        return f"{family}-clean"
    return f"{family}-{snr}db" if snr >= 0 else f"{family}-minus{-snr}db"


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


def fetch_tube(sound: int, user: int) -> np.ndarray:
    """One Freesound recording as 16 kHz mono, cached under TUBE_DIR."""
    import soxr

    wav = grid.private_dir(TUBE_DIR) / f"{sound}.wav"
    if not wav.exists():
        mp3 = download(FREESOUND.format(prefix=sound // 1000, id=sound, user=user), TUBE_DIR / f"{sound}.mp3")
        audio, rate = sf.read(str(mp3), dtype="float32", always_2d=True)
        mono = soxr.resample(audio.mean(axis=1), rate, grid.SAMPLE_RATE)
        publish(wav, lambda tmp: sf.write(str(tmp), mono, grid.SAMPLE_RATE, subtype="FLOAT", format="WAV"))
        mp3.unlink()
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


def kinds_of(clips: list[dict], kinds: list[str]) -> dict[str, str]:
    """Each clip's noise kind: the kinds in turn over a seeded shuffle of the clips."""
    order = [c["id"] for c in clips]
    random.Random(grid.SEED).shuffle(order)
    return {cid: kinds[i % len(kinds)] for i, cid in enumerate(order)}


def transit_plan(clips: list[dict], lengths: dict[str, int]) -> list[tuple]:
    """(clip, kind, noise, start) with DEMAND noise."""
    noises = {kind: fetch_noise(kind) for kind in NOISES}
    kind_of = kinds_of(clips, list(NOISES))
    plan = []
    for clip in clips:
        n = lengths[clip["id"]]
        noise = noises[kind_of[clip["id"]]]
        start = random.Random(f"{grid.SEED}-{clip['id']}").randrange(len(noise) - n)
        plan.append((clip, kind_of[clip["id"]], noise, start))
    return plan


def tube_plan(clips: list[dict], lengths: dict[str, int]) -> list[tuple]:
    """(clip, kind, recording, start) with London Underground recordings."""
    recordings = {s[0]: fetch_tube(s[0], s[1]) for pool in TUBE.values() for s in pool}
    kind_of = kinds_of(clips, list(TUBE))
    plan = []
    for clip in clips:
        n = lengths[clip["id"]]
        rng = random.Random(f"{grid.SEED}-tube-{clip['id']}")
        sound = rng.choice(TUBE[kind_of[clip["id"]]])[0]
        noise = recordings[sound]
        plan.append((clip, f"{kind_of[clip['id']]}:{sound}", noise, rng.randrange(len(noise) - n)))
    return plan


def main() -> None:
    fetch_librispeech()
    clips = grid.librispeech_set("test-clean")  # the 150 `ls-clean` clips, in order
    write_family("transit", (None, *SNRS), clips, transit_plan)
    write_family("tube", SNRS, clips, tube_plan)  # its clean speech is transit-clean


def write_family(family: str, levels: tuple, clips: list[dict], make_plan) -> None:
    if all((LABELLED / set_name(snr, family) / "noise.tsv").exists() for snr in levels):
        return
    speeches = {}
    for clip in clips:
        speeches[clip["id"]], rate = sf.read(clip["path"], dtype="float32")
        assert rate == grid.SAMPLE_RATE
    plan = []
    for clip, kind, noise, start in make_plan(clips, {cid: len(x) for cid, x in speeches.items()}):
        speech = speeches[clip["id"]]
        plan.append((clip, kind, speech, noise[start : start + len(speech)], start / grid.SAMPLE_RATE))
    for snr in levels:
        root = grid.private_dir(LABELLED / set_name(snr, family))
        if (root / "noise.tsv").exists():  # written last: the set is complete
            continue
        audio_dir = grid.private_dir(root / "audio")
        texts, kinds_tsv = [], []
        for clip, kind, speech, noise, offset in plan:
            out = speech if snr is None else mix(speech, noise, snr)
            sf.write(str(audio_dir / f"{clip['id']}.wav"), out, grid.SAMPLE_RATE, subtype="PCM_16")
            texts.append(f"{clip['id']}\t{clip['text']}\n")
            kinds_tsv.append(f"{clip['id']}\t{'none' if snr is None else kind}\t{offset:.2f}\n")
        (root / "transcripts.tsv").write_text("".join(texts))
        # last, and whole or not at all: it marks the set complete for this script and grid.py
        body = "".join(kinds_tsv)
        publish(root / "noise.tsv", lambda tmp, body=body: tmp.write_text(body))
        print(f"{root.name}: {len(plan)} clips -> {root}")


if __name__ == "__main__":
    main()
