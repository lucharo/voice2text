"""The Mac side of the iPhone bench: job checks, item counts, result copies that only grow, progress and ETA."""
import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "utils/phone_bench"))
import phone_common as pc
import phone_sync

JOB = {"name": "j", "set": "cleanup", "block": 2, "arms": [
    {"id": "a", "runtime": "anemll", "model": "m1"}, {"id": "b", "runtime": "mlx", "model": "m2"}]}


def write(path: Path, rows: list[dict]) -> None:
    path.write_text("".join(json.dumps(r) + "\n" for r in rows))


class LoadJob(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        self.addCleanup(self.dir.cleanup)

    def load(self, job: dict) -> dict:
        p = Path(self.dir.name) / "job.json"
        p.write_text(json.dumps(job))
        return pc.load_job(p)

    def test_valid_job_loads_unchanged(self):
        self.assertEqual(self.load(JOB), JOB)

    def test_every_problem_is_reported_at_once(self):
        bad = {**JOB, "block": 0, "offset": -1, "order": "random", "arms": [
            {"id": "a", "runtime": "parakeet-coreml"}, {"id": "a", "runtime": "mlx"}, {"id": "log", "runtime": "tpu"}]}
        with self.assertRaises(SystemExit) as e:
            self.load(bad)
        want = [
            "block must be a positive integer",
            "offset must be an integer >= 0",
            "order must be one of ('abba', 'alternate', 'sequential')",
            "arms need unique ids",
            "arm id log is reserved for the job log",
            "arm a: runtime parakeet-coreml runs on the speech set, not cleanup",
            "arm a: runtime mlx needs a model",
            "arm log: unknown runtime 'tpu'",
        ]
        self.assertEqual(str(e.exception).split(": ", 1)[1].split("; "), want)

    def test_names_that_are_not_plain_file_names_are_refused(self):
        msgs = []
        for name in ("bench/q05", "..", "."):
            with self.assertRaises(SystemExit) as e:
                self.load({**JOB, "name": name})
            msgs.append(str(e.exception).split(": ", 1)[1])
        self.assertEqual(msgs, ["job name and arm ids may use only letters, digits, . _ -"] * 3)



class ShippedJobs(unittest.TestCase):
    """The Mac tools know every runtime the app runs, so every job in jobs/ can be pushed."""

    def test_every_shipped_job_loads(self):
        for path in sorted((pc.HERE / "jobs").glob("*.json")):
            with self.subTest(job=path.name):
                pc.load_job(path)

    def test_runtimes_and_sets_match_the_app(self):
        import re
        swift = (pc.HERE / "App/Arms.swift").read_text()
        start = swift.index("= [", swift.index("let runtimeSet"))  # past the [String: ItemSet] type
        table = swift[start:swift.index("]", start)]
        app = dict(re.findall(r'"([\w-]+)": \.(\w+)', table))
        self.assertEqual(app, pc.SETS)
        self.assertEqual(set(pc.RUNTIMES), set(pc.SETS))

class PromptJobs(unittest.TestCase):
    """A cleanup job may read its items and AFM prompt files from Documents (#126)."""

    AFM = {"name": "ps", "set": "cleanup", "block": 5, "inputs": "in.jsonl", "arms": [
        {"id": "a", "runtime": "afm", "options": {"prompt": "p1.json"}},
        {"id": "b", "runtime": "afm", "options": {"prompt": "p2.json"}},
        {"id": "c", "runtime": "afm", "options": {"prompt": "p1.json"}}]}

    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        self.addCleanup(self.dir.cleanup)
        self.path = Path(self.dir.name) / "job.json"

    def load(self, job: dict) -> dict:
        self.path.write_text(json.dumps(job))
        return pc.load_job(self.path)

    def test_inputs_and_prompt_files_are_pushed_once_each(self):
        job = self.load(self.AFM)

        files = pc.job_files(job, self.path)

        d = Path(self.dir.name)
        self.assertEqual(files, [(d / "in.jsonl", "in.jsonl"), (d / "prompts/p1.json", "prompts/p1.json"),
                                 (d / "prompts/p2.json", "prompts/p2.json")])

    def test_a_job_without_them_pushes_nothing_extra(self):
        self.assertEqual(pc.job_files(self.load(JOB), self.path), [])

    def test_bad_inputs_and_prompts_are_refused(self):
        bad = {**self.AFM, "set": "speech", "arms": [
            {"id": "a", "runtime": "mlx", "model": "m", "options": {"prompt": "p.json"}},
            {"id": "b", "runtime": "afm", "options": {"prompt": "../p.json"}}]}
        with self.assertRaises(SystemExit) as e:
            self.load(bad)
        self.assertEqual(str(e.exception).split(": ", 1)[1].split("; "), [
            "inputs is a file name (letters, digits, . _ -) for the cleanup set",
            "arm a: runtime mlx runs on the cleanup set, not speech",
            "arm b: runtime afm runs on the cleanup set, not speech",
        ])
        bad = {**self.AFM, "inputs": "x/in.jsonl", "arms": [
            {"id": "a", "runtime": "anemll", "model": "m", "options": {"prompt": "p.json"}},
            {"id": "b", "runtime": "afm", "options": {"prompt": "../p.json"}},
            {"id": "c", "runtime": "mlx", "model": "m", "options": {"prompt": "p.json"}},
            {"id": "d", "runtime": "anemll-prefix", "model": "m", "options": {"prompt": "p.json"}}]}
        with self.assertRaises(SystemExit) as e:
            self.load(bad)
        self.assertEqual(str(e.exception).split(": ", 1)[1].split("; "), [
            "inputs is a file name (letters, digits, . _ -) for the cleanup set",
            "arm a: prompt is a file name in prompts/ (letters, digits, . _ -), for the afm, mlx, anemll-prefix runtimes",
            "arm b: prompt is a file name in prompts/ (letters, digits, . _ -), for the afm, mlx, anemll-prefix runtimes",
        ])

    def test_inputs_may_not_be_a_file_the_job_writes(self):
        msgs = []
        for name in ("job.json", "ps.a.jsonl", "ps.log.jsonl"):
            with self.assertRaises(SystemExit) as e:
                self.load({**self.AFM, "inputs": name})
            msgs.append(str(e.exception).split(": ", 1)[1])
        self.assertEqual(msgs, ["inputs may not be job.json or one of the job's own result files (<name>.*)"] * 3)

    def test_items_are_counted_from_the_inputs_beside_the_job(self):
        (Path(self.dir.name) / "in.jsonl").write_text("".join(json.dumps({"id": str(i), "chunks": ["x"]}) + "\n" for i in range(7)))

        self.assertEqual(pc.item_count({**self.AFM, "limit": 5}, job_path=self.path), 5)


class PhoneToBench(unittest.TestCase):
    """Phone cleanup rows get the app's guards before the Mac scorers see them."""

    def test_each_chunk_is_guarded_as_the_app_guards_it(self):
        import phone_to_bench as ptb

        text, stats = ptb.guarded(
            ["so uh the plan is fine", "can you send it", "we we deliver on it"],
            ["So plan is fine.", "Sure, I will send it to you right now, no problem at all.", "We deliver"],
            [False, False, True], [])

        self.assertEqual(text, "So the plan is fine. can you send it we we deliver on it")
        self.assertEqual(stats, {"chunks": 3, "guarded": 1, "limited": 1})


class PhoneToBenchExport(unittest.TestCase):
    def test_an_export_never_lands_on_another_one(self):
        import phone_to_bench as ptb

        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            jobs = root / "phone-jobs"
            for job in ("j1", "j2"):
                (jobs / job).mkdir(parents=True)
                write(jobs / job / f"{job}.a.jsonl", [{"event": "clean", "id": "earnings22/x", "chunk_in": ["hi"],
                                                     "chunk_out": ["Hi."], "chunk_s": [0.5]}])
            with mock.patch.object(ptb.grid, "EVAL", root), mock.patch.object(ptb.cb, "MODELS", root / "m"), \
                 mock.patch.object(ptb.cb, "WISPR_MODELS", root / "w"), \
                 mock.patch.object(ptb.config, "read_dictionary", return_value=([], [])):
                ptb.convert("j1", "a", "phone-x")
                ptb.convert("j1", "a", "phone-x")  # the same export again is fine
                with self.assertRaises(SystemExit):
                    ptb.convert("j2", "a", "phone-x")
                (root / "m" / "phone-y" / "earnings22").mkdir(parents=True)  # results with no record
                write(root / "m" / "phone-y" / "earnings22" / "parakeet-v3.jsonl", [{"id": "x"}])
                with self.assertRaises(SystemExit):
                    ptb.convert("j1", "a", "phone-y")
                with open(jobs / "j1" / "j1.a.jsonl", "a") as f:  # an item that failed on the phone
                    f.write(json.dumps({"event": "clean", "id": "earnings22/z", "errors": ["boom"]}) + "\n")
                with self.assertRaises(SystemExit) as e:
                    ptb.convert("j1", "a", "phone-x")
                self.assertIn("1 items have no chunk_in", str(e.exception))


class PhoneToBenchIds(unittest.TestCase):
    def convert(self, rows):
        import phone_to_bench as ptb

        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            (root / "phone-jobs" / "j").mkdir(parents=True)
            write(root / "phone-jobs" / "j" / "j.a.jsonl", rows)
            with mock.patch.object(ptb.grid, "EVAL", root), mock.patch.object(ptb.cb, "MODELS", root / "m"), \
                 mock.patch.object(ptb.cb, "WISPR_MODELS", root / "w"), \
                 mock.patch.object(ptb.config, "read_dictionary", return_value=([], [])):
                out = ptb.convert("j", "a", "phone-x")
                return out, sorted(p.relative_to(root).as_posix() for p in root.glob("[mw]/*/*/*.jsonl"))

    @staticmethod
    def row(iid, key=None):
        r = {"event": "clean", "id": iid, "chunk_in": ["hi"], "chunk_out": ["Hi."], "chunk_s": [0.5]}
        return {**r, "key": key} if key else r

    def test_prompt_search_ids_land_under_their_sets(self):
        _out, files = self.convert([self.row("e22/x"), self.row("wispr/y")])

        self.assertEqual(files, ["m/phone-x/earnings22/parakeet-v3.jsonl", "w/phone-x/wispr/parakeet-v3.jsonl"])

    def test_items_with_no_reference_or_from_several_rounds_are_refused(self):
        for rows, msg in (([self.row("pieces/n/x")], "no references for: pieces"),
                          ([self.row("e22/x", "1|e22/x"), self.row("e22/x", "2|e22/x")], "more than one round")):
            with self.subTest(msg=msg), self.assertRaises(SystemExit) as e:
                self.convert(rows)
            self.assertIn(msg, str(e.exception))


class ItemCount(unittest.TestCase):
    def test_offset_limit_and_rounds_match_the_app(self):
        with tempfile.TemporaryDirectory() as d:
            (Path(d) / "clips").mkdir()
            (Path(d) / "clips/manifest.tsv").write_text("".join(f"x/{i}\tx{i}.wav\t1.0\n" for i in range(10)))
            job = {**JOB, "set": "speech", "offset": 7, "limit": 5, "rounds": 3}
            self.assertEqual(pc.item_count(job, Path(d)), 9)  # 3 items left after offset 7, 3 rounds

    def test_unstaged_resources_give_none(self):
        self.assertIsNone(pc.item_count(JOB, Path("/nonexistent")))


class CopyFrom(unittest.TestCase):
    """devicectl is the external dependency; it is replaced by a stand-in that writes the phone's copy."""

    def run_copy(self, phone: bytes | None, local: bytes | None) -> tuple[str, bytes, dict[str, bytes]]:
        """Returns what copy_from reported, the local file after, and any diverged copies kept beside it."""
        with tempfile.TemporaryDirectory() as d:
            dest = Path(d) / "r.jsonl"
            if local is not None:
                dest.write_bytes(local)

            def fake(*args, timeout=0):
                if phone is None:
                    return subprocess.CompletedProcess(args, 1, "", "no such file")
                Path(args[args.index("--destination") + 1]).write_bytes(phone)
                return subprocess.CompletedProcess(args, 0, "", "")

            with mock.patch.object(pc, "devicectl", fake):
                what = pc.copy_from("udid", "r.jsonl", dest)
            beside = {p.name.split(".diverged-")[0]: p.read_bytes() for p in Path(d).glob("r.diverged-*.jsonl")}
            return what, dest.read_bytes() if dest.exists() else b"", beside

    def test_phone_copy_extending_local_replaces_it(self):
        self.assertEqual(self.run_copy(b"1\n2\n", b"1\n"), ("copied", b"1\n2\n", {}))

    def test_identical_copy_is_unchanged(self):
        self.assertEqual(self.run_copy(b"1\n", b"1\n"), ("unchanged", b"1\n", {}))

    def test_diverging_phone_copy_is_kept_beside_local(self):
        # a restarted job as long as the old one: neither copy may be lost
        self.assertEqual(self.run_copy(b"9\n9\n", b"1\n2\n"), ("diverged", b"1\n2\n", {"r": b"9\n9\n"}))

    def test_missing_on_phone_leaves_nothing_behind(self):
        self.assertEqual(self.run_copy(None, None), ("absent", b"", {}))


class ReadRows(unittest.TestCase):
    def test_row_cut_mid_character_is_skipped(self):
        with tempfile.TemporaryDirectory() as d:
            p = Path(d) / "r.jsonl"
            p.write_bytes(b'{"id": "a"}\n' + '{"clean": "caf\u00e9"}'.encode()[:-3])
            self.assertEqual(pc.read_rows(p), [{"id": "a"}])


class Progress(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        self.addCleanup(self.dir.cleanup)
        self.out = Path(self.dir.name)

    def test_counts_rate_eta_and_state(self):
        t0 = 1_000_000.0
        write(self.out / "j.log.jsonl", [
            {"event": "start", "items": 10, "t": t0},
            {"event": "block_start", "arm": "a", "block": 1, "i": 2, "of": 10, "t": t0 + 1},
            {"event": "app", "state": "background", "t": t0 + 2}])
        # arm a: 6 items a minute apart, one repeated after a relaunch and one cut short mid-write
        write(self.out / "j.a.jsonl", [{"event": "clean", "id": f"i{k}", "t": t0 + 60 * k} for k in range(6)]
              + [{"event": "clean", "id": "i5", "t": t0 + 300, "errors": ["boom"], "thermal": 1, "battery": 0.5, "charging": False}])
        with open(self.out / "j.a.jsonl", "a") as f:
            f.write('{"event": "clean", "id": "i6", "t"')
        s = phone_sync.progress(JOB, self.out, t0 + 400)
        self.assertEqual(s, {
            "job": "j", "at": t0 + 400, "done": 6, "total": 20, "ended": False,
            "arms": {"a": {"done": 6, "errors": 1}, "b": {"done": 0, "errors": 0}},
            "per_min": 1.0, "eta": t0 + 300 + 14 * 60,
            "last_row": {"event": "clean", "t": t0 + 300, "thermal": 1, "battery": 0.5, "charging": False},
            "block": {"arm": "a", "block": 1, "i": 2, "of": 10},
            "app_state": "background"})

    def test_a_launch_stopped_by_an_arm_that_cannot_load_is_reported(self):
        write(self.out / "j.log.jsonl", [
            {"event": "start", "items": 1, "t": 1},
            {"event": "arm_failed", "arm": "a", "msg": "Apple Foundation Models unavailable", "t": 2},
            {"event": "stopped", "failed": ["a"], "t": 3}])

        s = phone_sync.progress(JOB, self.out, 4)

        self.assertEqual(s["stopped"], ["Apple Foundation Models unavailable", "stopped, failed arms: ['a']"])
        self.assertIn("STOPPED: Apple Foundation Models unavailable", phone_sync.line(s, "usb", 4))

    def test_a_stop_before_the_latest_launch_is_forgotten(self):
        write(self.out / "j.log.jsonl", [
            {"event": "start", "items": 1, "t": 1}, {"event": "stopped", "failed": ["a"], "t": 2},
            {"event": "start", "items": 1, "t": 3}])

        self.assertNotIn("stopped", phone_sync.progress(JOB, self.out, 4))

    def test_an_error_before_any_start_is_reported_as_stopped(self):
        write(self.out / "j.log.jsonl", [
            {"event": "error", "msg": "duplicate id x", "t": 1},
            {"event": "hb", "t": 2}])

        s = phone_sync.progress(JOB, self.out, 3)

        self.assertFalse(s["ended"])
        self.assertEqual(s["stopped"], ["duplicate id x"])
        self.assertIn("STOPPED: duplicate id x", phone_sync.line(s, "usb", 3))

    def test_an_error_after_an_earlier_launch_supersedes_it(self):
        cases = [
            ("after start", [{"event": "start", "items": 1, "t": 1}, {"event": "error", "msg": "missing resource", "t": 2}]),
            ("after end", [{"event": "start", "items": 1, "t": 1}, {"event": "end", "t": 2}, {"event": "error", "msg": "bad inputs", "t": 3}]),
            ("after stopped", [
                {"event": "start", "items": 1, "t": 1},
                {"event": "arm_failed", "arm": "a", "msg": "old arm failure", "t": 2},
                {"event": "stopped", "failed": ["a"], "t": 3},
                {"event": "error", "msg": "bad inputs", "t": 4},
            ]),
        ]
        for label, rows in cases:
            with self.subTest(label=label):
                write(self.out / "j.log.jsonl", rows)
                s = phone_sync.progress(JOB, self.out, 5)
                self.assertFalse(s["ended"])
                self.assertEqual(s["stopped"], [rows[-1]["msg"]])

    def test_an_error_before_the_latest_start_is_forgotten(self):
        write(self.out / "j.log.jsonl", [
            {"event": "error", "msg": "bad inputs", "t": 1},
            {"event": "start", "items": 1, "t": 2}])

        self.assertNotIn("stopped", phone_sync.progress(JOB, self.out, 3))

    def test_end_after_the_latest_start_marks_the_job_ended(self):
        write(self.out / "j.log.jsonl", [{"event": "start", "items": 1, "t": 1}, {"event": "end", "t": 2}])
        self.assertTrue(phone_sync.progress(JOB, self.out, 3)["ended"])

    def test_an_empty_job_counts_as_finished(self):
        write(self.out / "j.log.jsonl", [{"event": "start", "items": 0, "t": 1}, {"event": "end", "t": 2}])
        self.assertTrue(phone_sync.finished(phone_sync.progress(JOB, self.out, 3)))

    def test_end_from_an_earlier_launch_does_not_count(self):
        write(self.out / "j.log.jsonl", [{"event": "start", "t": 1}, {"event": "end", "t": 2}, {"event": "start", "t": 3}])
        self.assertFalse(phone_sync.progress(JOB, self.out, 4)["ended"])


class Finished(unittest.TestCase):
    def test_watch_stops_only_with_the_end_row_and_every_result_here(self):
        cases = [(True, 20, 20), (True, 19, 20), (False, 20, 20), (True, 20, None)]
        got = [phone_sync.finished({"ended": e, "done": d, "total": t}) for e, d, t in cases]
        self.assertEqual(got, [True, False, False, False])

    def test_a_diverged_phone_copy_keeps_the_watch_going(self):
        self.assertFalse(phone_sync.finished({"ended": True, "done": 20, "total": 20, "diverged": True}))

    def test_divergence_outlives_an_unreachable_poll(self):
        with tempfile.TemporaryDirectory() as d:
            out = Path(d)
            write(out / "j.log.jsonl", [{"event": "start", "items": 1, "t": 1}, {"event": "end", "t": 2}])
            for arm in ("a", "b"):
                write(out / f"j.{arm}.jsonl", [{"event": "clean", "id": "x", "t": 1}])
            # one sync sees a diverged phone copy, the next finds no phone
            copies = {"j.log.jsonl": "unchanged", "j.a.jsonl": "diverged", "j.b.jsonl": "unchanged"}
            with mock.patch.object(pc, "reach", side_effect=lambda u: "wired"), \
                 mock.patch.object(pc, "copy_from", side_effect=lambda u, n, p: copies[n]), \
                 mock.patch("builtins.print"):
                first = phone_sync.sync_once(JOB, out, "udid", None)
            with mock.patch.object(pc, "reach", return_value=None), mock.patch("builtins.print"):
                second = phone_sync.sync_once(JOB, out, "udid", None)
            self.assertEqual([phone_sync.finished(first), phone_sync.finished(second)], [False, False])

    def test_only_a_stop_read_from_the_phone_this_poll_ends_the_watch(self):
        with tempfile.TemporaryDirectory() as d:
            out = Path(d)
            write(out / "j.log.jsonl", [{"event": "start", "items": 1, "t": 1}, {"event": "stopped", "failed": ["a"], "t": 2}])
            got = []
            for link, copy in (("wired", "unchanged"), (None, None), ("wired", "copy failed")):
                with mock.patch.object(pc, "reach", return_value=link), \
                     mock.patch.object(pc, "copy_from", return_value=copy), mock.patch("builtins.print"):
                    got.append(phone_sync.sync_once(JOB, out, "udid", None)["stopped_now"])
            self.assertEqual(got, [True, False, False])

    def test_watch_exits_nonzero_on_a_fresh_pre_start_error(self):
        with tempfile.TemporaryDirectory() as d:
            out = Path(d) / "out"
            out.mkdir()
            job_file = Path(d) / "job.json"
            job_file.write_text(json.dumps(JOB))
            write(out / "j.log.jsonl", [{"event": "error", "msg": "malformed inputs", "t": 1}])
            # stale local error when phone is unreachable does not stop the watch
            with mock.patch.object(pc, "reach", return_value=None), mock.patch("builtins.print"):
                self.assertFalse(phone_sync.sync_once(JOB, out, "udid", None)["stopped_now"])
            # fresh error read from the phone ends --watch with exit code 1, even if arm files are absent
            copies = {"j.log.jsonl": "copied", "j.a.jsonl": "absent", "j.b.jsonl": "absent"}
            with mock.patch.object(sys, "argv", ["phone_sync.py", str(job_file), "--out", str(out), "--watch", "60"]), \
                 mock.patch.object(pc, "pick_device", return_value="udid"), \
                 mock.patch.object(pc, "reach", return_value="wired"), \
                 mock.patch.object(pc, "copy_from", side_effect=lambda u, n, p: copies[n]), \
                 mock.patch.object(phone_sync.time, "sleep", side_effect=AssertionError("should not sleep")), \
                 mock.patch("builtins.print"):
                self.assertEqual(phone_sync.main(), 1)


if __name__ == "__main__":
    unittest.main()
