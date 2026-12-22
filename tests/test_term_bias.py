"""Dictionary terms favoured while Parakeet decodes: the rule (v2t/term_bias.py) through the
decode loop that ships, and every place that hands the model the user's dictionary."""

import contextlib
import io
import os
import tempfile
import types
import unittest
from pathlib import Path
from unittest import mock

import numpy as np

from v2t import app, backends, cli, config, coreml
from v2t.coreml import BLANK
from v2t.term_bias import TermBias

# as FluidAudio's vocabulary file has them: a plain space starts a word
PIECES = [" cl", "awed", "aude", " and", " an", "th", "ropic", " code", "s", " kat", " cat",
          " sat", " uh", " ab", " cloud"]
VOCAB = dict(enumerate(PIECES))
ID = {piece: i for i, piece in VOCAB.items()}


def model(frames: list[dict], stays: bool = False):
    """A joint and prediction network over scripted frames: each frame's logits by piece ("" is
    blank), one frame a token, or none after a token when `stays`. The decoder's state is the
    pieces so far, so a frame can answer by them: {"after": {last piece: logits}}."""
    calls = []

    def joint(t, out):
        calls.append(t)
        if len(calls) > 500:
            raise AssertionError("the decoder does not move on")
        frame = frames[t].get("after", {}).get(out[-1] if out else "", frames[t])
        logits = {ID.get(piece, BLANK): score for piece, score in frame.items() if piece != "after"}
        ranked = sorted(logits, key=lambda i: -logits[i])
        duration = 0 if stays and ranked[0] != BLANK else 1
        return ranked[0], duration, ranked, [float(logits[i]) for i in ranked]

    def predict(token, state):
        out = () if token == BLANK else (*state, PIECES[token])
        return out, out

    return joint, predict, calls


def decode(frames: list[dict], *terms: str, limit: float = 4.5, stays: bool = False) -> str:
    joint, predict, _ = model(frames, stays)
    bias = TermBias(terms, VOCAB, limit)
    tokens = coreml.tdt_greedy(len(frames), joint, predict, (), max_symbols=3, bias=bias)
    return coreml.detokenize(tokens, VOCAB)


class RuleTests(unittest.TestCase):
    CLAUDE = [{" cl": 9, " and": 1}, {"awed": 9, "aude": 7}, {" code": 9}]

    def test_a_term_is_written_when_its_sound_fits_nearly_as_well(self):
        self.assertEqual(decode(self.CLAUDE), "clawed code")
        self.assertEqual(decode(self.CLAUDE, "Claude"), "claude code")

    def test_the_limit_counts_the_whole_term_not_each_token(self):
        frames = [{" cloud": 9, " cl": 6}, {"after": {" cl": {"awed": 9, "aude": 6}}, "": 9}]
        self.assertEqual(decode(frames, "Claude", limit=6), "claude")  # gives up exactly 3 + 3
        self.assertEqual(decode(frames, "Claude", limit=5.9), "cloud")

    def test_a_term_that_cannot_be_finished_leaves_no_half_word(self):
        # a flat bonus on each token wrote " an" here, the start of the term
        frames = [{" and": 9, " an": 8}, {" cl": 9, "th": 8.5}, {"awed": 9, "aude": 1}]
        self.assertEqual(decode(frames, "Anthropic"), "and clawed")

    def test_a_term_is_not_written_inside_a_longer_word(self):
        self.assertEqual(decode([{" cat": 9, " kat": 8}, {"s": 9}], "Kat"), "cats")
        self.assertEqual(decode([{" cat": 9, " kat": 8}, {" sat": 9}], "Kat"), "kat sat")

    def test_a_term_may_have_silence_in_it_and_end_with_the_recording(self):
        frames = [{" cl": 9}, {"": 9, " and": 1}, {"awed": 9, "aude": 7}]
        self.assertEqual(decode(frames, "Claude"), "claude")

    def test_decoding_goes_on_from_the_term_as_written(self):
        # the last frame's answer depends on the piece before it
        frames = [*self.CLAUDE[:2], {"after": {"aude": {" code": 9}, "awed": {" cat": 9}}, "": 9}]
        self.assertEqual(decode(frames), "clawed cat")
        self.assertEqual(decode(frames, "Claude"), "claude code")

    def test_a_term_that_takes_no_time_is_written_once(self):
        # tokens stay on their frame, where the same term would fit again and again
        text = decode([{" cat": 9, " kat": 8}, {"": 9}], "Kat", stays=True)
        self.assertEqual(text.split().count("kat"), 1)

    def test_two_terms_in_a_row_are_both_written(self):
        frames = [{" cat": 9, " kat": 8}, *self.CLAUDE[:2]]
        self.assertEqual(decode(frames, "Kat", "Claude"), "kat claude")

    def test_a_term_counts_towards_the_most_tokens_one_frame_may_have(self):
        # three tokens a frame, and none here moves on: the third must be the last
        frames = [{"after": {"": {" uh": 9}, " uh": {" cat": 9, " kat": 8}}, " and": 9}, {"": 9}]
        self.assertEqual(decode(frames, "Kat", stays=True), "uh kat and")

    def test_terms_under_three_letters_are_left_out(self):
        self.assertFalse(TermBias(["AB", "C++"], VOCAB))
        self.assertEqual(decode([{" and": 9, " ab": 8}], "AB"), "and")


class WiringTests(unittest.TestCase):
    """The setting and the dictionary reach the speech model everywhere v2t transcribes."""

    ON = '[transcription]\nfavour_dictionary = true\n'

    def setUp(self):
        home = tempfile.TemporaryDirectory()
        self.addCleanup(home.cleanup)
        env = mock.patch.dict(os.environ, {"V2T_HOME": home.name})
        env.start()
        self.addCleanup(env.stop)
        self.home = Path(home.name)
        config.write_dictionary(["Kat"], [("clawed", "Claude")])
        self.stt = mock.Mock(spec=["favour", "decode", "transcribe", "sample_rate"], sample_rate=16000)
        self.stt.decode.return_value = self.stt.transcribe.return_value = "hello"

    def favoured(self) -> list:
        return [call.args[0] for call in self.stt.favour.call_args_list]

    def test_one_window_favours_the_dictionary_until_it_is_empty(self):
        joint, predict, _ = model(RuleTests.CLAUDE)

        def run(part, inputs):
            if part == "joint":
                token, duration, ids, logits = joint(int(inputs["encoder_step"][0, 0, 0]), tuple(inputs["decoder_step"]))
                best = {"token_id": np.array([token]), "duration": np.array([duration])}
                return best if bark else {**best, "top_k_ids": np.array([ids]), "top_k_logits": np.array([logits])}
            if part == "dec":
                state = inputs["h_in"] if isinstance(inputs["h_in"], tuple) else ()  # zeros at the start
                out, state = predict(int(inputs["targets"][0, 0]), state)
                return {"decoder": out, "h_out": state, "c_out": state}
            return {"mel": np.zeros((1, 1, 3)), "mel_length": np.array([3]),
                    "encoder": np.arange(3.0).reshape(1, 1, 3), "encoder_length": np.array([3])}

        parakeet = object.__new__(coreml.CoreMLParakeet)
        parakeet.pre, parakeet.dec, parakeet.joint, parakeet._held = "pre", "dec", "joint", {}
        parakeet.vocab, parakeet._encoder_for, parakeet._predict = VOCAB, lambda n: ("enc", None), run
        stt = object.__new__(backends.ParakeetCoreMLSTT)
        stt.coreml = parakeet
        texts = []
        for bark, terms in ((False, []), (False, ["Claude"]), (False, []), (True, ["Claude"])):
            stt.favour(terms)
            texts.append(parakeet.window(np.zeros(16, np.float32)))

        # Bark 3.0 Pro's joint gives no other candidates: it decodes as before
        self.assertEqual(texts, ["clawed code", "claude code", "clawed code", "clawed code"])

    def test_the_setting_is_off_until_turned_on_and_takes_only_true_or_false(self):
        self.assertIs(config.load().favour_dictionary, False)
        config.write_config(self.ON)
        self.assertIs(config.load().favour_dictionary, True)
        config.write_config('[transcription]\nfavour_dictionary = "yes"\n')
        with self.assertRaises(SystemExit):
            config.load()

    def test_the_app_hands_over_the_dictionary_as_written_and_each_edit(self):
        voice = app.VoiceToText(config.Config(cleanup_enabled=False, favour_dictionary=True))
        with mock.patch.object(backends, "make_stt", return_value=self.stt), mock.patch.object(voice, "_set_state"):
            voice.refresh_dictionary()  # before the model loads, as warmup does
            voice._load_stt()
        config.write_dictionary(["Kat", "Anthropic"], [])
        os.utime(config.dictionary_path(), (1, 2_000_000_000))  # force a new mtime
        voice.refresh_dictionary()

        self.assertEqual(self.favoured(), [["Kat", "Claude"], ["Kat", "Anthropic"]])

    def test_the_app_applies_the_setting_in_place(self):
        voice = app.VoiceToText(config.Config(cleanup_enabled=False))
        config.write_config("[cleanup]\nenabled = false\n")
        voice.cfg = config.load()
        voice.stt, voice.vocabulary = self.stt, ["Kat"]
        with mock.patch.object(voice, "_set_state"), mock.patch.object(app.os, "execv") as restart:
            for value in ("true", "false"):
                config.set_values([("transcription.favour_dictionary", value)])
                voice.request_reload()
                self.assertTrue(voice._begin_reload())
                voice._apply_settings()

        self.assertEqual(self.favoured(), [["Kat"], []])
        restart.assert_not_called()

    def test_v2t_transcribe_favours_the_dictionary_when_the_setting_is_on(self):
        clip = self.home / "clip.wav"
        clip.touch()
        for text in ("", self.ON):
            config.write_config(text)
            with (
                mock.patch.object(backends, "make_stt", return_value=self.stt),
                mock.patch.object(cli, "_audio_seconds", return_value=1.0),
                contextlib.redirect_stdout(io.StringIO()),
                contextlib.redirect_stderr(io.StringIO()),
            ):
                self.assertEqual(cli.cmd_transcribe([str(clip)]), 0)

        self.assertEqual(self.favoured(), [[], ["Kat", "Claude"]])

    def test_a_speech_model_that_cannot_favour_words_is_left_alone(self):
        backends.favour_dictionary(types.SimpleNamespace(), True, ["Kat"], [])


if __name__ == "__main__":
    unittest.main()
