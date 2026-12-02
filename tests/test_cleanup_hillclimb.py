"""The hill-climb's llama-server executor (utils/asr_grid/cleanup_hillclimb.py), against a fake
server on localhost that records each request and answers as llama-server does."""

import contextlib
import json
import shutil
import sys
import tempfile
import threading
import unittest
import unittest.mock
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from types import SimpleNamespace

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "utils/asr_grid"))
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import cleanup_hillclimb as hc
import cleanup_optimize as co

ROOT = Path(__file__).resolve().parents[1]


class FakeLlamaServer:
    """/tokenize splits on spaces; /v1/chat/completions answers `reply` with `finish`."""

    def __init__(self, reply="Hello there.", finish="stop"):
        self.requests, self.reply, self.finish = [], reply, finish
        fake = self

        class Handler(BaseHTTPRequestHandler):
            def do_POST(self):
                body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
                fake.requests.append((self.path, body))
                if self.path == "/tokenize":
                    out = {"tokens": list(range(len(body["content"].split())))}
                else:
                    out = {"choices": [{"message": {"content": fake.reply}, "finish_reason": fake.finish}],
                           "timings": {"prompt_ms": 12.0}}
                data = json.dumps(out).encode()
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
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

    def test_clean_many_keeps_item_order_when_run_in_parallel(self):
        fake = FakeLlamaServer(reply="Same words here.")
        self.addCleanup(fake.close)
        items = [{"id": f"i{n}", "draft": "same words here"} for n in range(12)]
        got = [it["id"] for it, _ in hc.clean_many(self.cleaner(fake), self.variant, "k", items)]
        self.assertEqual(got, [it["id"] for it in items])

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

    def test_three_refusals_give_none(self):
        editor = self.editor([("refusal", "")] * 3)
        self.assertIsNone(editor.call("propose-1", lambda n: f"P{n}", co.SCHEMA_PROPOSE))
        self.assertEqual([r["messages"][0]["content"][:2] for r in editor.client.requests], ["P0", "P1", "P2"])


class HarnessSampling(unittest.TestCase):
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
