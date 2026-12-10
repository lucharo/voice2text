# /// script
# requires-python = ">=3.11,<3.12"
# dependencies = [
#   "deepfilternet==0.5.6",
#   "torch==2.1.2",
#   "torchaudio==2.1.2",
#   "numpy<2",
#   "soundfile",
# ]
# ///
"""A denoised copy of every transit-noise set: does cleaning the audio before the model help?

Maintainer-only (#279). Runs DeepFilterNet 3 (Schröter et al. 2023, MIT/Apache-2.0, a 2 M
parameter real-time speech enhancer, 48 kHz) over each `transit-*` set fetch_transit.py wrote,
on the CPU: each clip is resampled 16 → 48 kHz, enhanced at full strength (no attenuation
limit) and resampled back. Writes `~/.v2t/eval/labelled/<set>-dfn/` with the same
`transcripts.tsv` and `noise.tsv`, so `grid.py prepare` picks the copies up as sets of their own
and any system runs on them unchanged.

    uv run --script utils/asr_grid/denoise_transit.py

Pins: DeepFilterNet 0.5.6 imports torchaudio's pre-2.2 backend module and needs numpy < 2.
"""

from __future__ import annotations

import shutil
import time
from pathlib import Path

import soundfile as sf
import torch
import torchaudio.functional as AF
from df.enhance import enhance, init_df

LABELLED = Path.home() / ".v2t/eval/labelled"
SUFFIX = "-dfn"
RATE = 16000


def main() -> None:
    model, state, _ = init_df()  # DeepFilterNet3, downloaded on first use
    df_rate = state.sr()
    sources = sorted(
        p for p in LABELLED.glob("transit-*") if not p.name.endswith(SUFFIX) and (p / "noise.tsv").exists()
    )
    for src in sources:
        out = LABELLED / f"{src.name}{SUFFIX}"
        audio_out = out / "audio"
        audio_out.mkdir(parents=True, exist_ok=True, mode=0o700)
        t0, n = time.perf_counter(), 0
        for wav in sorted((src / "audio").glob("*.wav")):
            dest = audio_out / wav.name
            if dest.exists():
                continue
            audio, rate = sf.read(str(wav), dtype="float32")
            assert rate == RATE, (wav, rate)
            x = AF.resample(torch.from_numpy(audio)[None], RATE, df_rate)
            y = enhance(model, state, x)
            y = AF.resample(y, df_rate, RATE)[0, : len(audio)].clamp(-1, 1).numpy()
            tmp = dest.with_name(dest.name + ".part")  # renamed once whole: a .wav that exists is complete
            sf.write(str(tmp), y, RATE, subtype="PCM_16", format="WAV")
            tmp.rename(dest)
            n += 1
        for f in ("transcripts.tsv", "noise.tsv"):  # noise.tsv last: it marks the set complete
            shutil.copy(src / f, out / f"{f}.part")
            (out / f"{f}.part").rename(out / f)
        print(f"{out.name}: {n} clips denoised in {time.perf_counter() - t0:.0f}s")


if __name__ == "__main__":
    main()
