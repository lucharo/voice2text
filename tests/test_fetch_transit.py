"""The transit-noise sets (utils/asr_grid/fetch_transit.py): mixing level and set generation."""

import random
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

import numpy as np
import soundfile as sf

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "utils/asr_grid"))
import fetch_transit as ft

RATE = 16000


def snr_db(speech: np.ndarray, mixed: np.ndarray, scale: float = 1.0) -> float:
    """The level of `speech` over what was added to it, after undoing a whole-mix `scale`."""
    noise = mixed / scale - speech
    return 10 * np.log10(ft.power(speech) / ft.power(noise))


class MixTest(unittest.TestCase):
    def test_mix_sets_the_requested_snr(self):
        rng = np.random.default_rng(0)
        speech = (0.01 * rng.standard_normal(RATE)).astype(np.float32)  # quiet: no level here clips
        noise = (0.3 * rng.standard_normal(RATE)).astype(np.float32)

        levels = {snr: snr_db(speech, ft.mix(speech, noise, snr)) for snr in (20, 0, -10)}

        for snr, measured in levels.items():
            self.assertAlmostEqual(measured, snr, places=2)

    def test_a_mix_that_would_clip_is_scaled_down_whole_keeping_the_snr(self):
        rng = np.random.default_rng(1)
        speech = np.full(RATE, 0.9, dtype=np.float32)
        noise = rng.standard_normal(RATE).astype(np.float32)

        mixed = ft.mix(speech, noise, -5)

        peak = float(np.max(np.abs(mixed)))
        self.assertAlmostEqual(peak, 0.99, places=5)
        unscaled = speech + np.sqrt(ft.power(speech) / (ft.power(noise) * 10 ** (-5 / 10))) * noise
        scale = peak / float(np.max(np.abs(unscaled)))
        self.assertAlmostEqual(snr_db(speech, mixed, scale), -5, places=2)


class GenerateTest(unittest.TestCase):
    """main() on three fake LibriSpeech clips and fake noise, written to a temporary folder."""

    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp())
        rng = np.random.default_rng(2)
        self.clips = []
        for i, seconds in enumerate((1.0, 1.5, 2.0)):
            path = self.tmp / f"utt-{i}.flac"
            sf.write(str(path), (0.1 * rng.standard_normal(int(seconds * RATE))).astype(np.float32), RATE)
            self.clips.append({"id": f"utt-{i}", "path": str(path), "duration_s": seconds,
                               "lang": "en", "text": f"WORDS {i}"})
        self.noise = {kind: (0.05 * rng.standard_normal(10 * RATE)).astype(np.float32) for kind in ft.NOISES}
        self.tube = {s[0]: (0.05 * rng.standard_normal((5 + i) * RATE)).astype(np.float32)
                     for i, s in enumerate(s for pool in ft.TUBE.values() for s in pool)}
        labelled = self.tmp / "labelled"
        patches = [
            mock.patch.object(ft, "LABELLED", labelled),
            mock.patch.object(ft, "fetch_librispeech", lambda: None),
            mock.patch.object(ft, "fetch_noise", lambda kind: self.noise[kind]),
            mock.patch.object(ft, "fetch_tube", lambda sound, _user: self.tube[sound]),
            mock.patch.object(ft.grid, "librispeech_set", lambda _split: self.clips),
        ]
        for p in patches:
            p.start()
            self.addCleanup(p.stop)
        self.labelled = labelled

    def read_set(self, name: str) -> tuple[list[str], list[str]]:
        root = self.labelled / name
        return tuple(root.joinpath("transcripts.tsv").read_text().splitlines()), \
            tuple(root.joinpath("noise.tsv").read_text().splitlines())

    def test_every_level_holds_the_same_clips_texts_and_noise_stretches(self):
        ft.main()

        names = [ft.set_name(None)] + [ft.set_name(s) for s in ft.SNRS]
        texts, noises = zip(*(self.read_set(n) for n in names[1:]))
        self.assertEqual(len(set(texts)), 1)  # one reference list for every level
        self.assertEqual(len(set(noises)), 1)  # one kind and offset per clip at every level
        clean_texts, clean_noise = self.read_set(names[0])
        self.assertEqual(clean_texts, texts[0])
        self.assertTrue(all(line.split("\t")[1] == "none" for line in clean_noise))
        clean = sf.read(str(self.labelled / names[0] / "audio/utt-0.wav"))[0]
        self.assertTrue(np.allclose(clean, sf.read(self.clips[0]["path"])[0], atol=1 / 32768))

    def test_transit_noise_stretches_stay_where_the_published_sets_put_them(self):
        ft.main()

        _, noise = self.read_set(ft.set_name(-10))
        for line, clip in zip(noise, self.clips):
            n = len(sf.read(clip["path"])[0])
            kind = line.split("\t")[1]
            start = random.Random(f"{ft.grid.SEED}-{clip['id']}").randrange(10 * RATE - n)
            self.assertEqual(line.split("\t")[2], f"{start / RATE:.2f}", kind)

    def test_tube_sets_mix_each_clip_with_a_recording_of_its_kind_at_every_level(self):
        ft.main()

        names = [ft.set_name(s, "tube") for s in ft.SNRS]
        self.assertFalse((self.labelled / "tube-clean").exists())  # transit-clean is the clean speech
        texts, noises = zip(*(self.read_set(n) for n in names))
        self.assertEqual(len(set(texts)), 1)
        self.assertEqual(len(set(noises)), 1)
        for line in noises[0]:
            kind, sound = line.split("\t")[1].split(":")
            self.assertIn(int(sound), [s[0] for s in ft.TUBE[kind]])
        mixed = sf.read(str(self.labelled / names[0] / "audio/utt-0.wav"))[0]
        clean = sf.read(self.clips[0]["path"])[0]
        self.assertAlmostEqual(10 * np.log10(ft.power(clean) / ft.power(mixed - clean)), ft.SNRS[0], delta=0.1)

    def test_a_finished_set_is_not_written_again_but_an_unfinished_one_is(self):
        ft.main()
        finished = self.labelled / ft.set_name(0) / "audio/utt-0.wav"
        unfinished = self.labelled / ft.set_name(-5)
        finished_mtime = finished.stat().st_mtime_ns
        (unfinished / "noise.tsv").unlink()  # as if interrupted before the marker was written

        ft.main()

        self.assertEqual(finished.stat().st_mtime_ns, finished_mtime)
        self.assertTrue((unfinished / "noise.tsv").exists())


if __name__ == "__main__":
    unittest.main()
