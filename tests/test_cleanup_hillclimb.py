"""The hill-climb's llama-server executor (utils/asr_grid/cleanup_hillclimb.py), against a fake
server on localhost that records each request and answers as llama-server does."""

import contextlib
import csv
import io
import json
import os
import shutil
import sys
import tempfile
import threading
import time
import unittest
import unittest.mock
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from types import SimpleNamespace

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "utils/asr_grid"))
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import cleanup_distil as cd
import cleanup_hillclimb as hc
import cleanup_optimize as co

ROOT = Path(__file__).resolve().parents[1]


class Tracker:
    """Counts chat requests in flight across fake servers, and the order they finish in."""

    def __init__(self):
        self.lock, self.active, self.peak, self.finished = threading.Lock(), 0, 0, []


class FakeLlamaServer:
    """/tokenize splits on spaces; /v1/chat/completions answers `reply` (a string, or a function of
    the last user message) with `finish`, after `delay(text)` seconds."""

    def __init__(self, reply="Hello there.", finish="stop", delay=None, tracker=None, model_path="/m/x.gguf"):
        self.requests, self.reply, self.finish, self.model_path = [], reply, finish, model_path
        self.delay, self.tracker = delay or (lambda text: 0), tracker or Tracker()
        fake = self

        class Handler(BaseHTTPRequestHandler):
            def do_POST(self):
                body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
                fake.requests.append((self.path, body))
                if self.path == "/tokenize":
                    out = {"tokens": list(range(len(body["content"].split())))}
                elif self.path == "/apply-template":
                    out = {"prompt": "|".join(m["content"] for m in body["messages"]) + "|<think>"}
                elif self.path == "/completion":
                    out = {"content": fake.reply, "stop_type": "limit" if fake.finish == "length" else "eos",
                           "timings": {"prompt_ms": 5.0}}
                else:
                    text, t = body["messages"][-1]["content"], fake.tracker
                    with t.lock:
                        t.active += 1
                        t.peak = max(t.peak, t.active)
                    time.sleep(fake.delay(text))
                    with t.lock:
                        t.active -= 1
                        t.finished.append(text)
                    reply = fake.reply(text) if callable(fake.reply) else fake.reply
                    out = {"choices": [{"message": {"content": reply}, "finish_reason": fake.finish}],
                           "timings": {"prompt_ms": 12.0}}
                data = json.dumps(out).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)

            def do_GET(self):
                data = json.dumps({"model_path": fake.model_path}).encode() if self.path == "/props" else b""
                self.send_response(200 if self.path in ("/health", "/props") else 404)
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)

            def log_message(self, *args):
                pass

        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.url = f"http://127.0.0.1:{self.server.server_address[1]}"
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

    def close(self):
        self.server.shutdown()
        self.server.server_close()

    def chats(self):
        return [b for p, b in self.requests if p == "/v1/chat/completions"]


class LlamaServerExecutor(unittest.TestCase):
    def setUp(self):
        self.variant = hc.Variant("Clean it.", [("um hi", "Hi.")], True)

    def cleaner(self, fake, sampling=None):
        cleaner = hc.LlamaServerCleanup(fake.url, sampling)
        cleaner._messages = lambda chunk, mode: [{"role": "system", "content": "Clean it."},
                                                 {"role": "user", "content": chunk}]
        return cleaner

    def test_greedy_request_sends_v2t_messages_with_thinking_off_and_the_token_limit(self):
        fake = FakeLlamaServer()
        self.addCleanup(fake.close)
        text, ttft, limited = self.cleaner(fake)._generate("one two three four", "casual")
        body = fake.chats()[0]
        seed = body.pop("seed")
        self.assertEqual(body, {
            "messages": [{"role": "system", "content": "Clean it."}, {"role": "user", "content": "one two three four"}],
            "max_tokens": int(4 * 1.5) + 64,
            "chat_template_kwargs": {"enable_thinking": False},
            "cache_prompt": True,
            "temperature": 0.0, "top_p": 1.0, "repeat_penalty": 1.0, "top_k": 1,
        })
        self.assertIsInstance(seed, int)
        self.assertEqual((text, ttft, limited), ("Hello there.", 0.012, False))

    def test_a_model_that_always_thinks_gets_its_thinking_closed_before_it_answers(self):
        fake = FakeLlamaServer(reply="Hi.", finish="length")
        self.addCleanup(fake.close)
        cleaner = self.cleaner(fake)
        cleaner.no_think_suffix = "</think>\n"
        got = cleaner._generate("um hi", "casual")
        completion = next(b for p, b in fake.requests if p == "/completion")
        self.assertEqual((completion["prompt"], completion["n_predict"], "messages" in completion, got),
                         ("Clean it.|um hi|<think></think>\n", int(2 * 1.5) + 64, False, ("Hi.", 0.005, True)))

    def test_sampling_settings_reach_the_request_without_forcing_greedy(self):
        fake = FakeLlamaServer()
        self.addCleanup(fake.close)
        self.cleaner(fake, {"temperature": 0.3, "top_p": 0.9, "repeat_penalty": 1.1})._generate("a b", "casual")
        body = fake.chats()[0]
        self.assertEqual({k: body.get(k) for k in ("temperature", "top_p", "repeat_penalty", "top_k")},
                         {"temperature": 0.3, "top_p": 0.9, "repeat_penalty": 1.1, "top_k": None})

    def test_a_reply_at_the_token_limit_falls_back_to_the_chunk(self):
        fake = FakeLlamaServer(reply="looping looping looping", finish="length")
        self.addCleanup(fake.close)
        out = hc.clean_one(self.cleaner(fake), self.variant, "k", "um so the plan works")
        self.assertEqual((out["clean"], out["model"], out["stats"]),
                         ("um so the plan works", "looping looping looping", {"chunks": 1, "guarded": 0, "limited": 1}))

    def test_clean_many_spreads_items_over_servers_and_keeps_each_result_with_its_item(self):
        tracker = Tracker()
        # the first drafts answer slowest, so replies come back out of order
        delay = lambda text: 0.03 * (12 - int(text.split()[1])) if text.startswith("item") else 0  # noqa: E731
        fakes = [FakeLlamaServer(reply=lambda text: text.capitalize() + ".", delay=delay, tracker=tracker)
                 for _ in range(2)]
        for fake in fakes:
            self.addCleanup(fake.close)
        cleaner = self.cleaner(fakes[0])
        cleaner.url = ",".join(f.url for f in fakes)
        items = [{"id": f"i{n}", "draft": f"item {n} words"} for n in range(12)]
        with unittest.mock.patch.dict(os.environ, {"V2T_LLAMA_PARALLEL": "2"}):
            got = [(it["id"], out["model"]) for it, out in hc.clean_many(cleaner, self.variant, "k", items)]
        self.assertEqual(got, [(f"i{n}", f"Item {n} words.") for n in range(12)])
        drafts = [t for t in tracker.finished if t.startswith("item")]
        self.assertNotEqual(drafts, [f"item {n} words" for n in range(12)], "replies finished out of order")
        self.assertGreaterEqual(tracker.peak, 3, "requests ran at once on both servers")
        self.assertTrue(all(f.chats() for f in fakes), "both servers took requests")

    def test_every_server_must_serve_the_requested_model(self):
        right, wrong = FakeLlamaServer(model_path="/g/b.gguf"), FakeLlamaServer(model_path="/g/a.gguf")
        for fake in (right, wrong):
            self.addCleanup(fake.close)
        hc.LlamaServerCleanup(right.url).check_model("b.gguf")
        with self.assertRaisesRegex(SystemExit, "serves /g/a.gguf, not b.gguf"):
            hc.LlamaServerCleanup(f"{right.url},{wrong.url}").check_model("b.gguf")

    def test_a_local_model_must_be_the_very_file_it_is_stamped_with(self):
        fake = FakeLlamaServer(model_path="/old/student.gguf")
        self.addCleanup(fake.close)
        hc.LlamaServerCleanup(fake.url).check_model("student.gguf", Path("/old/student.gguf"))
        with self.assertRaisesRegex(SystemExit, "not /new/student.gguf"):
            hc.LlamaServerCleanup(fake.url).check_model("student.gguf", Path("/new/student.gguf"))

    def test_mlx_refuses_a_sampling_variant(self):
        with self.assertRaises(SystemExit):
            hc._cleaner("2b", hc.Variant("s", [], True, {"temperature": 0.5}))


class FakeEditorClient:
    """The Anthropic SDK's messages.stream: answers (stop_reason, text) in turn, records kwargs."""

    def __init__(self, replies):
        self.replies, self.requests = list(replies), []
        self.messages = SimpleNamespace(stream=self.stream)

    def stream(self, **kwargs):
        self.requests.append(kwargs)
        stop, text = self.replies.pop(0)
        reply = SimpleNamespace(content=[SimpleNamespace(type="text", text=text)], stop_reason=stop, model="fake",
                                usage=SimpleNamespace(input_tokens=10, output_tokens=5))
        return contextlib.nullcontext(SimpleNamespace(get_final_message=lambda: reply))


class EditorRefusal(unittest.TestCase):
    def editor(self, replies):
        root = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, root)
        editor = co.Editor.__new__(co.Editor)
        editor.client, editor.root, editor.log, editor.effort = FakeEditorClient(replies), root, root / "calls.jsonl", "high"
        editor.plain = set()
        return editor

    def test_after_a_refusal_the_editor_asks_for_json_in_the_text(self):
        editor = self.editor([("refusal", ""), ("end_turn", 'Here: {"lessons": [], "drop": [1]} done')])
        self.assertEqual(editor.call("reflect-1", "PROMPT", co.SCHEMA_REFLECT), {"lessons": [], "drop": [1]})
        first, second = editor.client.requests
        self.assertEqual(first["extra_body"]["output_config"],
                         {"effort": "high", "format": {"type": "json_schema", "schema": co.SCHEMA_REFLECT}})
        self.assertEqual(second["extra_body"]["output_config"], {"effort": "high"})
        self.assertIn(json.dumps(co.SCHEMA_REFLECT), second["messages"][0]["content"])

    def test_a_kind_of_call_that_refused_goes_plain_on_its_next_step(self):
        editor = self.editor([("refusal", ""), ("end_turn", '{"lessons": [], "drop": []}'),
                              ("end_turn", '{"lessons": [], "drop": []}')])
        editor.call("reflect-1", "P", co.SCHEMA_REFLECT)
        editor.call("reflect-2", "P", co.SCHEMA_REFLECT)
        self.assertEqual(editor.client.requests[2]["extra_body"]["output_config"], {"effort": "high"})

    def test_a_plain_reply_of_the_wrong_shape_is_retried(self):
        bad = '{"candidates": [{"rationale": "r", "focus": "f", "system": "s", "sampling": {"temperature": 0, "top_p": 1, "repeat_penalty": 1}, "examples": [["a", "A"]]}]}'
        good = bad.replace('[["a", "A"]]', '[{"raw": "a", "clean": "A"}]')
        editor = self.editor([("refusal", ""), ("end_turn", bad), ("end_turn", good)])
        self.assertEqual(editor.call("propose-1", "P", co.SCHEMA_PROPOSE), json.loads(good))

    def test_three_refusals_give_none(self):
        editor = self.editor([("refusal", "")] * 3)
        self.assertIsNone(editor.call("propose-1", lambda n: f"P{n}", co.SCHEMA_PROPOSE))
        self.assertEqual([r["messages"][0]["content"][:2] for r in editor.client.requests], ["P0", "P1", "P2"])


class RunFiles(unittest.TestCase):
    """Run files under a scratch ROOT: resuming, re-guarding, scoring and export."""

    def setUp(self):
        self.root = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.root)
        patcher = unittest.mock.patch.object(hc, "ROOT", self.root)
        patcher.start()
        self.addCleanup(patcher.stop)
        items = [{"id": "a", "batch": 1, "kinds": ["filler"], "draft": "so um we ship it", "intended": "So we ship it."}]
        (self.root / "synth.jsonl").write_text("".join(json.dumps(i) + "\n" for i in items))
        (self.root / "runs" / "dev").mkdir(parents=True)

    def write_run(self, name, rows):
        path = self.root / "runs" / "dev" / f"{name}.jsonl"
        path.write_text("".join(json.dumps(r) + "\n" for r in rows))
        return path

    def test_reguard_redoes_a_sampled_run_of_a_named_variant(self):
        path = self.write_run("v2+train3+t0.3p1rp1@gguf-x", [{
            "id": "a", "clean": "stale", "model": "So we ship it.", "model_parts": ["So we ship it."],
            "limited_parts": [False], "stats": {"chunks": 1, "guarded": 0, "limited": 0}, "seconds": 0}])
        hc.cmd_reguard(SimpleNamespace(set="dev"))
        self.assertEqual(json.loads(path.read_text())["clean"],
                         hc.guard(hc._variants()["v2+train3"], "so um we ship it", "So we ship it."))

    def test_reguard_redoes_a_cleanup_of_another_asrs_drafts(self):
        va = self.nano_csv("so um we ship it")
        run = self.root / "runs" / "va@nano" / "v2+train3@0.8b.jsonl"
        run.parent.mkdir(parents=True)
        run.write_text(json.dumps({
            "id": "c1", "draft": "so um we ship it", "clean": "stale", "model": "So we ship it.",
            "model_parts": ["So we ship it."], "limited_parts": [False],
            "stats": {"chunks": 1, "guarded": 0, "limited": 0}, "seconds": 0}) + "\n")

        with unittest.mock.patch.object(hc, "VA", va), \
                unittest.mock.patch.object(sys, "argv", ["cleanup_hillclimb.py", "reguard", "--set", "va@nano"]):
            hc.main()

        self.assertEqual(json.loads(run.read_text())["clean"],
                         hc.guard(hc._variants()["v2+train3"], "so um we ship it", "So we ship it."))

    def test_reguard_reads_a_sampling_suffix_written_in_exponent_form(self):
        self.assertEqual(hc.run_variant("v2+train3+t1e-05p1rp1@gguf-x"), hc._variants()["v2+train3"])

    def test_a_length_only_export_uses_the_runs_own_length_guard(self):
        raw, said = "We can we can we can meet at noon", "We can meet at noon."
        va = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, va)
        with open(va / "data.csv", "w", newline="") as f:
            w = csv.DictWriter(f, fieldnames=["id", "v2t_raw", "v2t_clean", "cleanup_model", "cleanup_s"])
            w.writeheader()
            w.writerow({"id": "c1", "v2t_raw": raw, "v2t_clean": "", "cleanup_model": "", "cleanup_s": ""})
        (self.root / "runs" / "va").mkdir()
        rec = {"id": "c1", "clean": raw, "model": said, "model_parts": [said], "limited_parts": [False],
               "stats": {"chunks": 1, "guarded": 1, "limited": 0}, "seconds": 0}
        out = {}
        for run in ("casual-0.6.2@gguf-x", "v2+train3@gguf-x"):  # without and with the disfluency guard
            (self.root / "runs" / "va" / f"{run}.jsonl").write_text(json.dumps(rec) + "\n")
            with unittest.mock.patch.object(hc, "VA", va):
                hc.cmd_va_csv(SimpleNamespace(run=run, set="va", model_text=False, length_guard_only=True))
            out[run] = next(csv.DictReader(open(va / f"data-{run}+length.csv")))["v2t_clean"]
        self.assertEqual(out, {"casual-0.6.2@gguf-x": raw, "v2+train3@gguf-x": said})

    def test_another_asrs_drafts_come_from_its_own_csv_and_export_beside_it(self):
        va = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, va)
        fields = ["id", "domain", "intended_text", "v2t_raw", "v2t_clean", "cleanup_model", "cleanup_s"]
        for name, raw in (("data.csv", "parakeet draft"), ("data-asr-nano.csv", "nano draft")):
            with open(va / name, "w", newline="") as f:
                w = csv.DictWriter(f, fieldnames=fields)
                w.writeheader()
                w.writerow({"id": "c1", "domain": "d", "intended_text": "it", "v2t_raw": raw, "v2t_clean": raw,
                            "cleanup_model": "", "cleanup_s": 0})
        with unittest.mock.patch.object(hc, "VA", va):
            self.assertEqual([i["draft"] for i in hc.load_set("va@nano")], ["nano draft"])
            (self.root / "runs" / "va@nano").mkdir(parents=True)
            (self.root / "runs" / "va@nano" / "casual@0.8b.jsonl").write_text(
                json.dumps({"id": "c1", "clean": "Nano draft.", "seconds": 0.2}) + "\n")
            hc.cmd_va_csv(SimpleNamespace(run="casual@0.8b", set="va@nano", model_text=False, length_guard_only=False))
        row = next(csv.DictReader(open(va / "data-asr-nano+casual@0.8b.csv")))
        self.assertEqual((row["v2t_raw"], row["v2t_clean"], row["cleanup_s"]), ("nano draft", "Nano draft.", "0.2"))
        self.assertFalse((va / "data-casual@0.8b.csv").exists())

    def nano_csv(self, raw: str) -> Path:
        """A Voice Arena folder holding data-asr-nano.csv with one draft, `raw`."""
        va = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, va)
        fields = ["id", "domain", "intended_text", "v2t_raw", "v2t_clean", "cleanup_model", "cleanup_s"]
        with open(va / "data-asr-nano.csv", "w", newline="") as f:
            w = csv.DictWriter(f, fieldnames=fields)
            w.writeheader()
            w.writerow({"id": "c1", "domain": "d", "intended_text": "it", "v2t_raw": raw, "v2t_clean": raw,
                        "cleanup_model": "", "cleanup_s": 0})
        return va

    def test_an_export_refuses_a_cleanup_of_an_older_draft(self):
        va = self.nano_csv("new nano draft")
        (self.root / "runs" / "va@nano").mkdir(parents=True)
        (self.root / "runs" / "va@nano" / "casual@0.8b.jsonl").write_text(
            json.dumps({"id": "c1", "draft": "old nano draft", "clean": "Old nano draft.", "seconds": 0.2}) + "\n")

        with unittest.mock.patch.object(hc, "VA", va), self.assertRaisesRegex(SystemExit, "older drafts"):
            hc.cmd_va_csv(SimpleNamespace(run="casual@0.8b", set="va@nano", model_text=False, length_guard_only=False))

        self.assertFalse((va / "data-asr-nano+casual@0.8b.csv").exists())

    def test_a_cleanup_of_another_asr_does_not_resume_over_its_changed_drafts(self):
        va = self.nano_csv("new nano draft")
        run = self.root / "runs" / "va@nano" / "raw@2b.jsonl"
        run.parent.mkdir(parents=True)
        run.write_text(json.dumps({"id": "c1", "draft": "old nano draft", "clean": "old nano draft"}) + "\n")
        run.with_suffix(".harness").write_text("raw\n")
        args = SimpleNamespace(variant="raw", model="2b", set="va@nano", limit=None, sampling=None)

        with unittest.mock.patch.object(hc, "VA", va), self.assertRaisesRegex(SystemExit, "since changed"):
            hc.cmd_run(args)

    def test_a_cleanup_of_another_asr_keeps_the_draft_it_cleaned(self):
        va = self.nano_csv("nano draft")
        args = SimpleNamespace(variant="raw", model="2b", set="va@nano", limit=None, sampling=None)

        with unittest.mock.patch.object(hc, "VA", va):
            hc.cmd_run(args)

        rec = json.loads((self.root / "runs" / "va@nano" / "raw@2b.jsonl").read_text())
        self.assertEqual(rec["draft"], "nano draft")

    def test_a_set_name_is_a_known_set_or_a_grid_system(self):
        self.assertEqual(hc.set_name("va@cohere-transcribe-2-nano"), "va@cohere-transcribe-2-nano")
        for bad in ("va@", "nope"):
            with self.assertRaises(Exception):
                hc.set_name(bad)

    def test_an_empty_model_reply_counts_against_the_model_only_score(self):
        rec = {"model_parts": [""], "limited_parts": [False], "stats": {"chunks": 1, "guarded": 1, "limited": 0}, "seconds": 0}
        path = self.write_run("v@gguf-x", [{"id": "a", "clean": "so um we ship it", "model": ""} | rec])
        self.assertEqual(hc.score_run(hc.load_set("dev"), path)["zer_model"], 0.0)

    def test_a_run_does_not_resume_over_another_harness(self):
        path = self.write_run("opt-c@gguf-x", [])
        path.with_suffix(".harness").write_text("someotherhash\n")
        (self.root / "opt" / "c").mkdir(parents=True)
        (self.root / "opt" / "c" / "harness.json").write_text(json.dumps({"harness": {"system": "s", "examples": []}}))
        args = SimpleNamespace(variant="opt:c", model="gguf-x", set="dev", limit=None, sampling=None)
        with self.assertRaisesRegex(SystemExit, "another harness"):
            hc.cmd_run(args)

    def test_a_run_from_before_harness_stamps_is_not_resumed(self):
        self.write_run("opt-c@gguf-x", [{"id": "z", "clean": "old"}])
        (self.root / "opt" / "c").mkdir(parents=True)
        (self.root / "opt" / "c" / "harness.json").write_text(json.dumps({"harness": {"system": "s", "examples": []}}))
        args = SimpleNamespace(variant="opt:c", model="gguf-x", set="dev", limit=None, sampling=None)
        with self.assertRaisesRegex(SystemExit, "no harness stamp"):
            hc.cmd_run(args)

    def test_synth_v2_splits_by_generator_and_batch(self):
        items = [{"id": f"{g}{b}", "generator": g, "batch": b} for g in "ab" for b in range(5)]
        items += [{"id": f"{g}t{b}", "generator": g, "batch": b, "split": "train"} for g in "ab" for b in (1, 2)]
        (self.root / "synth2.jsonl").write_text("".join(json.dumps(i) + "\n" for i in items))
        names = ("v2-train", "v2-dev", "v2-dev-b", "v2-train-extra")
        self.assertEqual({name: [i["id"] for i in hc.load_set(name)] for name in names},
                         {"v2-train": ["a0", "a4"], "v2-dev": ["a1", "a2", "a3"], "v2-dev-b": ["b0", "b1", "b2", "b3", "b4"],
                          "v2-train-extra": ["at1", "at2", "bt1", "bt2"]})

    def test_rank_leaves_out_an_arm_with_no_judged_drafts(self):
        va = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, va)
        rec = {"id": "a", "clean": "So we ship it.", "model": "So we ship it.", "model_parts": ["So we ship it."],
               "limited_parts": [False], "stats": {"chunks": 1, "guarded": 0, "limited": 0}, "seconds": 0}
        for run, zer in (("v@gguf-x", 0.5), ("w@gguf-x", None), ("u@gguf-x", 0.4)):
            self.write_run(run, [rec])
            (va / f"summary-{run}.json").write_text(json.dumps({"v2t_clean": {"ZER": zer}}))
        out = io.StringIO()
        with unittest.mock.patch.object(hc, "VA", va), contextlib.redirect_stdout(out):
            hc.cmd_rank(SimpleNamespace(set="dev", only=None))
        self.assertIn("w@gguf-x: no judged drafts in its summary, left out", out.getvalue())
        self.assertEqual(sum("Voice Arena" in line for line in out.getvalue().splitlines()), 2)

    def test_a_run_of_a_local_gguf_does_not_resume_over_other_weights(self):
        gguf = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, gguf)
        (gguf / "student.gguf").write_bytes(b"epoch 1")
        self.write_run("v2+train3@gguf-local-student", [])
        args = SimpleNamespace(variant="v2+train3", model="gguf-local-student", set="dev", limit=None, sampling=None)
        with unittest.mock.patch.dict(os.environ, {"V2T_GGUF_DIR": str(gguf)}):
            first = hc.local_weights("gguf-local-student")
            (self.root / "runs" / "dev" / "v2+train3@gguf-local-student.harness").write_text(
                hc.variant_fingerprint(hc._variants()["v2+train3"]) + f" {first}\n")
            (gguf / "student.gguf").write_bytes(b"epoch 2")
            self.write_run("v2+train3@gguf-local-student", [{"id": "z", "clean": "x"}])
            with self.assertRaisesRegex(SystemExit, "other weights"):
                hc.cmd_run(args)
        self.assertTrue(first.startswith("weights:"))

    def test_model_chunks_keeps_each_chunks_token_limit(self):
        rec = {"model_parts": ["A.", "looping"], "limited_parts": [False, True], "stats": {"limited": 1}}
        self.assertEqual(hc.model_chunks(rec, ["a", "b"]), [("a", "A.", False), ("b", "looping", True)])
        self.assertIsNone(hc.model_chunks({"model_parts": ["A.", "x"], "stats": {"limited": 1}}, ["a", "b"]),
                          "an old record cannot say which chunk hit its limit")


class Serve(unittest.TestCase):
    def test_serve_refuses_a_taken_port_before_downloading(self):
        fake = FakeLlamaServer()  # answers 404 to /health: taken all the same
        fake.server.RequestHandlerClass.do_GET = lambda handler: (handler.send_response(404), handler.end_headers())
        self.addCleanup(fake.close)
        folder = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, folder)
        # no GGUF in the folder: a download would start first if the port check came after it
        port = int(fake.url.rsplit(":", 1)[1])
        env = {"V2T_GGUF_DIR": str(folder), "LLAMA_SERVER": "/bin/true"}
        args = SimpleNamespace(model="gguf-2b", port=port, servers=1, parallel=1, threads=1, slot_ctx=64, start_timeout=5)
        with (unittest.mock.patch.dict(os.environ, env), unittest.mock.patch("urllib.request.urlretrieve") as fetch,
              self.assertRaisesRegex(SystemExit, "already in use")):
            hc.cmd_serve(args)
        fetch.assert_not_called()


class OptimiserLoop(unittest.TestCase):
    """cleanup_optimize.main with a fake small model and a fake editor: which harness a step keeps,
    and what the campaign's checkpoint holds afterwards."""

    START = "start"

    def setUp(self):
        self.root = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.root)
        item = lambda i: {"id": i, "batch": 0, "kinds": ["filler"], "draft": "it works", "intended": "It works."}  # noqa: E731
        sets = {"train": [item(f"p{n}") for n in range(10)], "dev": [item(f"d{n}") for n in range(20)]}
        # (probe, dev) share of drafts each harness gets right, by its system message
        self.quality = {self.START: (0.5, 0.5)}
        quality = self.quality

        class FakeExecutor:
            def __init__(self, model):
                pass

            def run(self, h, items):
                frac = quality[h["system"]][0 if items[0]["id"].startswith("p") else 1]
                good = round(frac * len(items))
                return {it["id"]: {"clean": it["intended"] if n < good else "Wrong.", "model": "Wrong.", "seconds": 0.1}
                        for n, it in enumerate(items)}

        self.replies = {}
        replies = self.replies

        class FakeEditor:
            made = 0

            def __init__(self, root, effort):  # like the real editor, writes no calls.jsonl until it calls
                FakeEditor.made += 1

            def call(self, stage, prompt, schema):
                return replies.get(stage.split("-")[0])

        start = hc.Variant(self.START, [], True)
        self.patches = [unittest.mock.patch.object(hc, "ROOT", self.root),
                        unittest.mock.patch.object(hc, "load_set", sets.__getitem__),
                        unittest.mock.patch.object(hc, "get_variant", lambda name: start),
                        unittest.mock.patch.object(co, "Executor", FakeExecutor),
                        unittest.mock.patch.object(co, "Editor", FakeEditor)]
        for patcher in self.patches:
            patcher.start()
            self.addCleanup(patcher.stop)

    @staticmethod
    def harness(system):
        return {"rationale": "r", "focus": "f", "system": system, "examples": [],
                "sampling": {"temperature": 0, "top_p": 1, "repeat_penalty": 1}}

    def run_main(self, *args):
        with unittest.mock.patch.object(sys, "argv", ["cleanup_optimize.py", "--campaign", "c", "--model", "gguf-2b",
                                                      "--k", "1", *args]), contextlib.redirect_stdout(io.StringIO()):
            co.main()
        return json.loads((self.root / "opt" / "c" / "harness.json").read_text())

    def step_with(self, candidate, composed=None):
        self.replies["propose"] = {"candidates": [self.harness("cand")]}
        self.replies["compose"] = {"candidates": [self.harness("comp")]} if composed else None
        self.quality["cand"] = candidate
        if composed:
            self.quality["comp"] = composed

    def test_a_candidate_better_on_the_probe_but_worse_on_dev_is_not_kept(self):
        self.step_with(candidate=(0.9, 0.4), composed=(0.8, 0.45))
        state = self.run_main("--steps", "1")
        self.assertEqual((state["step"], state["harness"]["system"], state["dev"]["zer"]), (1, self.START, 0.5))

    def test_a_dev_gain_is_kept_and_saved_though_reflection_fails(self):
        self.step_with(candidate=(0.6, 0.6))  # no composed harness, and reflect answers nothing
        state = self.run_main("--steps", "1")
        self.assertEqual((state["step"], state["harness"]["system"], state["dev"]["zer"]), (1, "cand", 0.6))

    def test_a_gain_under_min_gain_is_not_kept(self):
        self.step_with(candidate=(0.6, 0.55))
        state = self.run_main("--steps", "1", "--min-gain", "0.1")
        self.assertEqual(state["harness"]["system"], self.START)

    def test_a_fresh_campaign_with_no_steps_scores_its_start_without_the_editor(self):
        state = self.run_main("--steps", "0")
        self.assertEqual((state["step"], state["harness"]["system"], state["dev"]["zer"]), (0, self.START, 0.5))
        self.assertEqual(co.Editor.made, 0, "no Vertex AI client for a run with no steps")

    def test_a_resumed_campaign_rescores_its_incumbent(self):
        campaign = self.root / "opt" / "c"
        campaign.mkdir(parents=True)
        h = {"system": self.START, "examples": [], "sampling": dict(hc.GREEDY)}
        (campaign / "harness.json").write_text(json.dumps({"step": 3, "harness": h, "dev": {"zer": 0.99}}))
        state = self.run_main("--steps", "0")
        self.assertEqual((state["step"], state["dev"]["zer"]), (3, 0.5))


class DistilData(unittest.TestCase):
    def test_training_examples_come_from_training_splits_with_targets_the_guard_keeps(self):
        long_draft = " ".join(["word"] * 200)  # more than one chunk
        sets = {
            "train": [{"id": "keep", "draft": "so um we ship it", "intended": "So we ship it."},
                      {"id": "changed", "draft": "we ship it", "intended": "We ship it tomorrow."},
                      {"id": "long", "draft": long_draft, "intended": long_draft}],
            "v2-train": [{"id": "v2", "draft": "send the report", "intended": "Send the report."}],
            "v2-train-extra": [],
        }
        asked = []
        variant = hc.Variant("S", [], True)
        with (unittest.mock.patch.object(hc, "load_set", lambda name: asked.append(name) or sets[name]),
              unittest.mock.patch.object(hc, "get_variant", lambda name: variant)):
            got = cd.examples("casual")
        self.assertEqual(([r["id"] for r in got], asked), (["keep", "v2"], ["train", "v2-train", "v2-train-extra"]))

    def test_labels_score_the_answer_and_its_end_of_turn_only(self):
        class Tok:  # one id per character
            def apply_chat_template(self, messages, **kw):
                return f"<{len(messages)} messages>{messages[-1]['content']}|"

            def encode(self, text, add_special_tokens=False):
                return [ord(c) for c in text]

        ids, labels = cd.encode(Tok(), hc.Variant("S", [("a", "A")], True), {"chunk": "hi", "target": "Hi."})
        prompt = "<4 messages>hi|"
        answer = [ord(c) for c in "Hi.<|im_end|>"]
        self.assertEqual((ids, labels), ([ord(c) for c in prompt] + answer, [-100] * len(prompt) + answer))


class DistilMerge(unittest.TestCase):
    def test_merged_text_weights_replace_the_base_and_the_rest_stays(self):
        base = {"model.language_model.layers.0.w": ("base", "bf16"), "model.language_model.embed_tokens.weight": ("base", "bf16"),
                "model.visual.blocks.0.w": ("vision", "bf16"), "mtp.fc.weight": ("mtp", "bf16")}
        merged = {"model.layers.0.w": "trained", "model.embed_tokens.weight": "trained-embed", "lm_head.weight": "tied"}
        got = cd.place_in_base(base, merged, lambda v, like: (v, like[1]))
        self.assertEqual(got, {"model.language_model.layers.0.w": ("trained", "bf16"),
                               "model.language_model.embed_tokens.weight": ("trained-embed", "bf16"),
                               "model.visual.blocks.0.w": ("vision", "bf16"), "mtp.fc.weight": ("mtp", "bf16")})

    def test_a_merged_weight_with_no_place_in_the_base_is_refused(self):
        with self.assertRaisesRegex(KeyError, "no place in the base"):
            cd.place_in_base({"model.language_model.a": 1}, {"model.b": 2}, lambda v, like: v)


class Spearman(unittest.TestCase):
    def test_same_order_reversed_order_and_ties(self):
        self.assertEqual((hc.spearman([1, 2, 3], [10, 20, 30]), hc.spearman([1, 2, 3], [3, 2, 1])), (1.0, -1.0))
        self.assertAlmostEqual(hc.spearman([1, 2, 2, 3], [1, 2, 3, 4]), 0.9486832980505138)

    def test_one_side_all_ties_is_undefined(self):
        self.assertIsNone(hc.spearman([1, 1, 1], [1, 2, 3]))

    def test_arm_names_split_into_run_and_export_mode(self):
        self.assertEqual([hc.arm_parts(a) for a in ("v2+train3@gguf-2b+length", "v2+train3@gguf-2b+model",
                                                     "v2+train3@gguf-2b", "v2+train3+t0.2p0.9rp1@gguf-2b")],
                         [("v2+train3@gguf-2b", "length"), ("v2+train3@gguf-2b", "model"),
                          ("v2+train3@gguf-2b", ""), ("v2+train3+t0.2p0.9rp1@gguf-2b", "")])


class HarnessSampling(unittest.TestCase):
    def test_a_greedy_only_campaign_drops_the_editors_sampling(self):
        h = co._clean_harness({"system": "s", "examples": [], "sampling": {"temperature": 0.7, "top_p": 0.9,
                                                                            "repeat_penalty": 1.1}}, greedy_only=True)
        self.assertEqual(h["sampling"], hc.GREEDY)

    def test_editor_sampling_is_clamped_to_a_sane_range(self):
        h = co._clean_harness({"system": " s ", "examples": [{"raw": "a", "clean": "A"}],
                               "sampling": {"temperature": 9, "top_p": 0, "repeat_penalty": 0.1}})
        self.assertEqual(h, {"system": "s", "examples": [["a", "A"]],
                             "sampling": {"temperature": 1.5, "top_p": 0.05, "repeat_penalty": 0.8}})

    def test_a_committed_campaign_harness_loads_when_no_live_state_exists(self):
        empty = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, empty)
        committed = json.loads((ROOT / "utils/asr_grid/cleanup_harnesses/cpu-q4b.json").read_text())["harness"]
        with unittest.mock.patch.object(hc, "ROOT", empty):
            v = hc.get_variant("opt:cpu-q4b")
        self.assertEqual((v.system, v.examples, v.sampling),
                         (committed["system"], [tuple(e) for e in committed["examples"]], committed["sampling"]))

    def test_an_opt_campaign_without_sampling_loads_as_greedy(self):
        self.assertEqual(co._variant({"system": "s", "examples": [["a", "A"]]}).sampling, {})


if __name__ == "__main__":
    unittest.main()
