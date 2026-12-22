"""Scoring on the maintainer's own voice: the draft, the page's guards and saves, the paired scores."""

import contextlib
import http.client
import io
import json
import math
import sys
import tempfile
import threading
import unittest
from http.server import ThreadingHTTPServer
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "utils/asr_grid"))
import grid  # noqa: E402
import own_voice  # noqa: E402
import own_voice_page as page  # noqa: E402

OWNER = "someone@example.com"
TAILNET = "mac.example.ts.net:10492"


def write(path: Path, rows: list[dict]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("".join(json.dumps(r) + "\n" for r in rows))


def clip(cid: str, split: str = "tune", order: int = 0) -> dict:
    return {"id": cid, "path": f"audio/{cid}.wav", "duration_s": 4.0, "lang": "en", "split": split, "order": order}


def folder(test: unittest.TestCase, clips: list[dict]) -> Path:
    tmp = tempfile.TemporaryDirectory()
    test.addCleanup(tmp.cleanup)
    home = Path(tmp.name)
    write(home / "clips.jsonl", clips)
    write(home / "drafts.jsonl", [{"id": c["id"], "parts": [{"t": "the draft"}]} for c in clips])
    return home


def save(text: str, rev: int = 0, state: str = "done", as_is: bool = False) -> dict:
    return {"text": text, "state": state, "as_is": as_is, "rev": rev, "spent": 3, "parts": [{"t": text}]}


class PairedTest(unittest.TestCase):
    def test_a_small_steady_gap_is_real_though_the_separate_intervals_overlap(self):
        words = [20] * 100
        default = [i % 10 for i in range(100)]
        better = [e - (i % 3 == 0 and e > 0) for i, e in enumerate(default)]

        change, low, high = grid.paired(better, default, words)

        self.assertAlmostEqual(change, (sum(better) - sum(default)) / 2000)
        self.assertLess(high, 0)
        self.assertGreater(
            grid.interval(list(zip(better, words)))[1], grid.interval(list(zip(default, words)))[0]
        )

    def test_one_clip_has_a_difference_and_no_interval(self):
        change, low, high = grid.paired([1], [3], [10])

        self.assertAlmostEqual(change, -0.2)
        self.assertTrue(math.isnan(low) and math.isnan(high))
        self.assertEqual(grid.points((change, low, high)), "–")

    def test_the_report_compares_each_system_with_the_default(self):
        with tempfile.TemporaryDirectory() as tmp:
            sets, results = Path(tmp, "sets"), Path(tmp, "results")
            ids = [f"c{i}" for i in range(20)]
            write(sets / "s.jsonl", [{"id": i, "lang": "en", "text": "one red dog ran", "duration_s": 2} for i in ids])
            cells = {grid.DEFAULT: "one red dog", "whisper-turbo": "one red dog ran"}
            for system, text in cells.items():
                write(results / "s" / f"{system}.jsonl", [{"id": i, "offline": text, "offline_s": 0.1} for i in ids])
            with mock.patch.multiple(grid, SETS=sets, RESULTS=results):
                rows = {r["system"]: r["vs_default"] for r in grid.score_set("s")}

        self.assertEqual(rows, {grid.DEFAULT: None, "whisper-turbo": (-0.25, -0.25, -0.25)})


class DraftTest(unittest.TestCase):
    def test_most_families_win_and_the_others_are_offered(self):
        texts = {"a": "send it to Klaus now", "b": "send it to Claude now", "c": "send it to Claude now"}

        self.assertEqual(
            own_voice.draft(texts, ["a", "b", "c"]),
            [{"t": "send"}, {"t": "it"}, {"t": "to"}, {"t": "Claude", "alts": ["Klaus"], "split": False}, {"t": "now"}],
        )

    def test_a_text_without_a_vote_adds_a_reading_and_never_wins(self):
        texts = {"a": "the cat", "b": "the hat", "x": "the hat", "y": "the hat"}  # a tie, and a comes first

        self.assertEqual(
            own_voice.draft(texts, ["a", "b"])[1], {"t": "cat", "alts": ["hat"], "split": False}
        )

    def test_spellings_the_scorer_calls_one_are_not_marked_and_the_dictionarys_is_shown(self):
        texts = {"a": "the web hook", "b": "the web hook", "c": "the webhook"}

        self.assertEqual(own_voice.draft(texts, ["a", "b", "c"], ["webhook"]), [{"t": "the"}, {"t": "webhook"}])


class SplitTest(unittest.TestCase):
    def test_halves_are_even_and_the_first_clips_hold_both(self):
        clips = [{"id": f"c{i:02}", "recorded_at": f"2026-12-{1 + i % 9:02}", "duration_s": 90 if i == 40 else 5 + i,
                  "wispr": "ask Claude" if i == 40 else None} for i in range(50)]

        halves = own_voice.split_halves(clips)
        order = own_voice.reading_order(clips, halves, ["Claude"])
        first = [halves[c] for c in order[: page.FIRST]]

        self.assertEqual(sorted(halves.values()), ["locked"] * 25 + ["tune"] * 25)
        self.assertEqual((first.count("tune"), first.count("locked")), (20, 10))
        self.assertEqual(order[page.FIRST], "c40")  # the one with a dictionary word comes next
        self.assertEqual(sorted(order), sorted(halves))
        self.assertEqual(own_voice.split_halves(clips[::-1]), halves)


class ManifestTest(unittest.TestCase):
    def test_it_is_written_on_a_mac_that_never_prepared_the_grid(self):
        home = folder(self, [clip("a")])
        with mock.patch.multiple(grid, GRID=home / "g", SETS=home / "g/sets"), mock.patch.object(own_voice, "HOME", home):
            own_voice.manifest()

            self.assertEqual([r["id"] for r in grid.read_jsonl(home / "g/sets/own-voice.jsonl")], ["a"])


class ScoreTest(unittest.TestCase):
    def setUp(self):
        self.home = folder(self, [clip("a"), clip("b"), clip("held", "locked")])
        (self.home / "dictionary.txt").write_text("# names\nClaude\nClaude Code\nclot => Claude\n")
        store = page.Store(self.home)
        store.save("a", save("ask Claude Code first", as_is=True))
        store.save("b", save("then ask Claude"))
        store.save("held", save("a secret line"))
        self.results = self.home / "results"
        self.cell(grid.DEFAULT, a="ask cloud code first", b="then ask C L O T", held="a secret line")
        self.cell("whisper-turbo", a="ask Claude Code first", b="then ask Claude", held="a secret line")
        for patch in (
            mock.patch.object(own_voice, "HOME", self.home),
            mock.patch.object(grid, "RESULTS", self.results),
        ):
            patch.start()
            self.addCleanup(patch.stop)

    def cell(self, system: str, **texts: str) -> None:
        rows = [{"id": i, "offline": t} for i, t in texts.items()]
        write(self.results / own_voice.SET / f"{system}.jsonl", rows)

    def run_score(self, *argv: str) -> tuple[str, str]:
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            own_voice.main(["score", *argv])
        return out.getvalue(), err.getvalue()

    def test_each_model_is_scored_after_his_replacements_against_the_default(self):
        rows = json.loads(self.run_score("--json")[0])

        shown = [
            {k: r[k] for k in ("system", "clips", "words", "term_uses", "wer", "wer_raw", "terms", "no_edit")} for r in rows
        ]
        self.assertEqual(shown, [
            {"system": "whisper-turbo", "clips": 2, "words": 7, "term_uses": 2,
             "wer": 0, "wer_raw": 0, "terms": 1, "no_edit": 1},
            {"system": grid.DEFAULT, "clips": 2, "words": 7, "term_uses": 2,
             "wer": 1 / 7, "wer_raw": 2 / 7, "terms": 0.5, "no_edit": 0.5},
        ])
        self.assertAlmostEqual(rows[0]["wer_vs_default"][0], -1 / 7)

    def test_a_model_that_missed_a_corrected_clip_is_named_and_left_out(self):
        self.cell("whisper-turbo", a="ask Claude Code first")

        out, err = self.run_score("--json")

        self.assertEqual([r["system"] for r in json.loads(out)], [grid.DEFAULT])
        self.assertIn("whisper-turbo is missing 1 of 2", err)

    def test_the_locked_half_needs_a_reason_and_keeps_it(self):
        with self.assertRaises(SystemExit):
            self.run_score("--locked")
        self.assertFalse((self.home / "locked-uses.jsonl").exists())

        rows = json.loads(self.run_score("--locked", "--why", "pick a default", "--json")[0])

        self.assertEqual(rows[0]["clips"], 1)
        self.assertEqual([r["why"] for r in grid.read_jsonl(self.home / "locked-uses.jsonl")], ["pick a default"])

    def test_a_longer_term_uses_up_its_words_and_an_unsaid_one_is_counted(self):
        terms = ["Claude", "Claude Code"]

        self.assertEqual(own_voice.term_hits("ask Claude Code", "ask claude code", terms), (1, 1, 0))
        self.assertEqual(own_voice.term_hits("ask Claude Code", "ask Claude coat", terms), (0, 1, 1))
        self.assertEqual(own_voice.term_hits("ask the cloud", "ask the Claude", terms), (0, 0, 1))


class StoreTest(unittest.TestCase):
    def test_only_finished_clips_of_the_tune_half_are_handed_on(self):
        home = folder(self, [clip("a"), clip("b"), clip("c"), clip("held", "locked")])
        store = page.Store(home)

        store.save("a", save("what I  said", as_is=True))
        store.save("b", save("half way", state="editing"))
        store.save("c", save("a test", state="skipped"))
        store.save("held", save("a secret line"))

        rows = page.read_jsonl(home / "tune.jsonl")
        self.assertEqual([(r["id"], r["text"], r["intended"]) for r in rows], [("a", "what I said", "what I said")])

    def test_an_older_page_cannot_undo_a_newer_save(self):
        home = folder(self, [clip("a")])
        page.Store(home).save("a", save("first"))
        store = page.Store(home)  # a restart reads it back

        with self.assertRaises(page.Stale):
            store.save("a", save("from a page opened before"))

        self.assertEqual(store.clip("a")["parts"], [{"t": "first"}])
        store.save("a", save("second", rev=1))
        self.assertEqual([r["text"] for r in page.read_jsonl(store.log)], ["first", "second"])
        refused = page.read_jsonl(home / "refused.log.jsonl")  # not used, and not lost
        self.assertEqual([r["text"] for r in refused], ["from a page opened before"])

    def test_a_line_cut_short_costs_only_itself(self):
        home = folder(self, [clip("a"), clip("b")])
        page.Store(home).save("a", save("first"))
        with open(home / "corrections.log.jsonl", "a") as f:
            f.write('{"id": "a", "te')

        page.Store(home).save("b", save("next"))

        self.assertEqual({k: r["text"] for k, r in page.latest(home).items()}, {"a": "first", "b": "next"})

    def test_a_save_that_carries_no_marks_shows_its_own_text(self):
        store = page.Store(folder(self, [clip("a")]))

        store.save("a", {**save("mine"), "parts": None})

        self.assertEqual(store.clip("a")["parts"], [{"t": "mine"}])


class ServerTest(unittest.TestCase):
    def setUp(self):
        self.home = folder(self, [clip("a")])
        (self.home / "audio").mkdir()
        (self.home / "audio/a.wav").write_bytes(b"0123456789")
        self.server = ThreadingHTTPServer(("127.0.0.1", 0), None)
        self.port = self.server.server_address[1]
        self.server.RequestHandlerClass = page.handler(page.Store(self.home), self.port, {TAILNET}, OWNER)
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.addCleanup(self.server.server_close)
        self.addCleanup(self.server.shutdown)
        self.local = {"Host": f"127.0.0.1:{self.port}"}
        self.origin = {"Origin": f"http://127.0.0.1:{self.port}"}

    def ask(self, method: str, path: str, headers: dict, body: dict | None = None) -> tuple[int, bytes]:
        link = http.client.HTTPConnection("127.0.0.1", self.port, timeout=5)
        try:
            link.request(method, path, json.dumps(body) if body else None, headers)
            answer = link.getresponse()
            return answer.status, answer.read()
        finally:
            link.close()

    def test_every_route_refuses_a_request_that_is_not_his(self):
        away = {"Host": TAILNET, "Tailscale-User-Login": OWNER}
        refused = {
            "a name pointed at this Mac": {"Host": f"evil.example:{self.port}"},
            "another site's script": {**self.local, "Origin": "https://evil.example"},
            "another site's picture tag": {**self.local, "Sec-Fetch-Site": "cross-site", "Sec-Fetch-Mode": "no-cors"},
            "someone else on the tailnet": {**away, "Tailscale-User-Login": "other@example.com"},
            "nobody signed in": {"Host": TAILNET},
            "the tailnet page from another origin": {**away, "Origin": "https://evil.example"},
        }
        routes = [("GET", "/"), ("GET", "/clips"), ("GET", "/clip/a"), ("GET", "/audio/a"), ("POST", "/clip/a")]
        for why, headers in refused.items():
            for method, path in routes:
                with self.subTest(why=why, route=f"{method} {path}"):
                    self.assertEqual(self.ask(method, path, headers, save("no") if method == "POST" else None)[0], 403)
        self.assertEqual(self.ask("POST", "/clip/a", self.local, save("no origin"))[0], 403)
        self.assertEqual(page.latest(self.home), {})

    def test_he_reaches_it_from_this_mac_and_from_his_phone(self):
        phone = {"Host": TAILNET, "Tailscale-User-Login": OWNER.upper(), "Origin": f"https://{TAILNET}"}

        self.assertEqual(self.ask("GET", "/", self.local)[0], 200)
        self.assertEqual(self.ask("POST", "/clip/a", phone, save("from the phone")), (200, b'{"rev": 1}'))
        status, body = self.ask("POST", "/clip/a", {**self.local, **self.origin}, save("from an old page"))
        self.assertEqual((status, json.loads(body)["parts"]), (409, [{"t": "from the phone"}]))

    def test_the_page_is_not_told_which_half_a_clip_is_in(self):
        self.assertEqual(
            json.loads(self.ask("GET", "/clips", self.local)[1]),
            {"first": page.FIRST, "clips": [{"id": "a", "seconds": 4.0, "state": "new", "spent": 0}]},
        )

    def test_audio_comes_in_the_ranges_safari_asks_for(self):
        for asked, want in {
            "bytes=0-1": (206, b"01"), "bytes=7-": (206, b"789"), "bytes=-2": (206, b"89"), "bytes=5-99": (206, b"56789"),
            "bytes=10-": (416, b""), "lines=1-2": (200, b"0123456789"),
        }.items():
            with self.subTest(asked=asked):
                self.assertEqual(self.ask("GET", "/audio/a", {**self.local, "Range": asked}), want)

    def test_a_path_outside_the_clips_is_not_found(self):
        for path in ("/audio/../clips.jsonl", "/clip/zzz", "/clips.jsonl"):
            self.assertEqual(self.ask("GET", path, self.local)[0], 404)


if __name__ == "__main__":
    unittest.main()
