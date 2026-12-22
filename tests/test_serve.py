"""`v2t serve` over real HTTP on 127.0.0.1, with a stand-in model (no MLX, no Core ML)."""

from __future__ import annotations

import http.client
import io
import json
import os
import shutil
import subprocess
import tempfile
import threading
import time
import unittest
import wave
from pathlib import Path
from unittest import mock

import numpy as np

from v2t import backends, config, serve

RATE = 16_000


def wav_bytes(samples: np.ndarray, rate: int = RATE, channels: int = 1) -> bytes:
    out = io.BytesIO()
    with wave.open(out, "wb") as w:
        w.setnchannels(channels)
        w.setsampwidth(2)
        w.setframerate(rate)
        w.writeframes(np.asarray(samples, dtype="<i2").tobytes())
    return out.getvalue()


def multipart(fields: dict[str, str], file: tuple[str, bytes] | None, boundary="----v2tTestBoundary7MA4YWxk") -> tuple[bytes, str]:
    """A multipart/form-data body as fetch's FormData writes it."""
    parts = []
    for name, value in fields.items():
        parts.append(f'--{boundary}\r\nContent-Disposition: form-data; name="{name}"\r\n\r\n{value}\r\n'.encode())
    if file is not None:
        parts.append(
            f'--{boundary}\r\nContent-Disposition: form-data; name="file"; filename="{file[0]}"\r\n'
            f"Content-Type: application/octet-stream\r\n\r\n".encode() + file[1] + b"\r\n"
        )
    parts.append(f"--{boundary}--\r\n".encode())
    return b"".join(parts), f"multipart/form-data; boundary={boundary}"


class FakeSTT:
    """Decodes whole recordings like Parakeet on Core ML: `decode(pcm)` at `sample_rate`.
    Records what it was given, on which thread, and whether two decodes overlapped."""

    sample_rate = RATE

    def __init__(self, text="hello there", hold: threading.Event | None = None):
        self.text = text
        self.hold = hold
        self.decoded: list[np.ndarray] = []
        self.threads: set[int] = set()
        self.busy = 0
        self.overlapped = False
        self.lock = threading.Lock()

    def decode(self, pcm: np.ndarray) -> str:
        with self.lock:
            self.busy += 1
            self.overlapped |= self.busy > 1
        try:
            if self.hold is not None and pcm.any():  # the warm-up decode is silence: never held
                self.hold.wait(5)
            self.threads.add(threading.get_ident())
            self.decoded.append(pcm)
            return self.text if pcm.any() else ""
        finally:
            with self.lock:
                self.busy -= 1


class Harness(unittest.TestCase):
    """A server on a free port around a stand-in model; V2T_HOME is a temp folder."""

    allow_origins: tuple[str, ...] = ()

    def setUp(self):
        home = tempfile.TemporaryDirectory()
        self.addCleanup(home.cleanup)
        self.home = Path(home.name)
        env = mock.patch.dict(os.environ, {"V2T_HOME": home.name})
        env.start()
        self.addCleanup(env.stop)
        self.cfg = config.load({"backend": "parakeet-coreml"})
        self.stt = FakeSTT()
        self.loads = 0
        self.load_gate = threading.Event()
        self.load_gate.set()

    def start(self):
        def make_stt(backend, model):
            self.loads += 1
            self.load_gate.wait(5)
            return self.stt

        self.engine = serve.Engine(self.cfg, make_stt=make_stt)
        self.server = serve.Server(self.engine, 0, self.allow_origins)
        thread = threading.Thread(target=self.server.serve_forever, kwargs={"poll_interval": 0.05}, daemon=True)
        thread.start()
        self.addCleanup(self.server.server_close)
        self.addCleanup(self.server.shutdown)
        self.loaded = self.engine.load()
        return self.server

    def connect(self) -> http.client.HTTPConnection:
        conn = http.client.HTTPConnection("127.0.0.1", self.server.port, timeout=10)
        self.addCleanup(conn.close)
        return conn

    def request(self, method, path, body=b"", headers=None, conn=None):
        conn = conn or self.connect()
        conn.request(method, path, body=body, headers=headers or {})
        response = conn.getresponse()
        return response.status, dict(response.getheaders()), response.read()

    def transcribe(self, audio: bytes, filename="dictation.wav", headers=None, conn=None, **fields):
        body, content_type = multipart({"model": "whisper", **fields}, (filename, audio))
        return self.request("POST", serve.TRANSCRIPTIONS, body, {"Content-Type": content_type, **(headers or {})}, conn)


class TranscriptionTests(Harness):
    def test_wav_from_pi_stt_is_decoded_without_ffmpeg_and_answered_as_json(self):
        self.start()
        samples = (np.sin(np.arange(RATE) / 10) * 8000).astype(np.int16)
        with mock.patch.object(subprocess, "run", side_effect=AssertionError("ffmpeg ran")):
            status, headers, body = self.transcribe(wav_bytes(samples), prompt="Pi", **{"keywords[]": "fluide"})
        self.assertEqual((status, json.loads(body)), (200, {"text": "hello there"}))
        self.assertEqual(headers["Content-Type"], "application/json")
        np.testing.assert_array_equal(self.stt.decoded[-1], samples.astype(np.float32) / 32768.0)

    def test_text_format_answers_plain_text(self):
        self.start()
        status, headers, body = self.transcribe(wav_bytes(np.full(800, 900)), response_format="text")
        self.assertEqual((status, headers["Content-Type"], body), (200, "text/plain; charset=utf-8", b"hello there"))

    def test_stereo_wav_is_mixed_to_mono(self):
        self.start()
        stereo = np.array([[1000, 3000], [-2000, 0]], dtype=np.int16)
        status, _, _ = self.transcribe(wav_bytes(stereo.reshape(-1), channels=2))
        self.assertEqual(status, 200)
        np.testing.assert_array_equal(self.stt.decoded[-1], np.array([2000, -1000], dtype=np.float32) / 32768.0)

    def test_dictionary_replacements_apply_and_an_edit_applies_to_the_next_request(self):
        self.start()
        self.stt.text = "ask lucia about the release"
        config.write_dictionary([], [("lucia", "Lucía")])
        _, _, first = self.transcribe(wav_bytes(np.full(800, 900)))
        config.write_dictionary([], [("lucia", "LUCIA")])
        _, _, second = self.transcribe(wav_bytes(np.full(800, 900)))
        self.assertEqual(
            [json.loads(first)["text"], json.loads(second)["text"]],
            ["ask Lucía about the release", "ask LUCIA about the release"],
        )

    def test_a_model_that_can_favour_words_gets_the_dictionary_with_each_request(self):
        config.write_config("[transcription]\nfavour_dictionary = true\n")
        self.cfg = config.load()
        self.stt.favour = mock.Mock()
        self.start()
        for terms in (["Anthropic"], ["Anthropic", "Kat"]):
            config.write_dictionary(terms, [("clawed", "Claude")])
            self.transcribe(wav_bytes(np.full(800, 900)))
        self.assertEqual(
            [call.args[0] for call in self.stt.favour.call_args_list],
            [["Anthropic", "Claude"], ["Anthropic", "Kat", "Claude"]],
        )

    def test_a_cleanup_model_that_cannot_load_keeps_the_raw_text_and_is_tried_again(self):
        self.start()
        cleaner = mock.Mock(spec=["cleanup", "vocabulary"])
        cleaner.cleanup.return_value = ("Hello there.", {})
        loads = [SystemExit("mlx-lm missing"), RuntimeError("offline"), cleaner]
        with mock.patch.object(backends, "make_cleanup", side_effect=loads):
            texts = [self.transcribe(wav_bytes(np.full(800, 900)), cleanup="true") for _ in range(3)]
        self.assertEqual(
            [(status, json.loads(body)["text"]) for status, _, body in texts],
            [(200, "hello there"), (200, "hello there"), (200, "Hello there.")],
        )

    def test_cleanup_runs_only_when_asked_and_loads_the_cleaner_once(self):
        self.start()
        cleaner = mock.Mock(spec=["cleanup", "vocabulary"])
        cleaner.cleanup.return_value = ("Hello there.", {})
        with mock.patch.object(backends, "make_cleanup", return_value=cleaner) as make:
            plain = json.loads(self.transcribe(wav_bytes(np.full(800, 900)))[2])["text"]
            cleaned = [json.loads(self.transcribe(wav_bytes(np.full(800, 900)), cleanup="true")[2])["text"] for _ in range(2)]
        self.assertEqual((plain, cleaned, make.call_count), ("hello there", ["Hello there.", "Hello there."], 1))
        cleaner.cleanup.assert_called_with("hello there", self.cfg.mode)

    def test_empty_recording_is_empty_text_without_a_decode(self):
        self.start()
        self.loaded.result(5)
        before = len(self.stt.decoded)
        status, _, body = self.transcribe(wav_bytes(np.zeros(0)))
        self.assertEqual((status, json.loads(body), len(self.stt.decoded)), (200, {"text": ""}, before))

    def test_a_long_recording_goes_through_the_backends_pieces(self):
        class PiecedSTT(FakeSTT):
            def pieces(self):
                return backends.PieceDecoder(self.decode, self.sample_rate, piece_s=2.0, search_s=0.5)

        self.stt = PiecedSTT(text="word")
        self.start()
        _, _, body = self.transcribe(wav_bytes(np.full(RATE * 5, 900)))
        self.assertEqual(json.loads(body)["text"], "word word word")  # cuts near 2 s and 4 s

    def test_whisper_reads_the_uploaded_file_itself(self):
        class WhisperLike:
            def __init__(self):
                self.seen = []

            def transcribe(self, path):
                self.seen.append((Path(path).suffix, Path(path).read_bytes()[:8]))
                return " from whisper "

        self.stt = WhisperLike()
        self.start()
        self.loaded.result(5)
        self.assertEqual(self.stt.seen, [(".wav", b"RIFF\x24\x7d\x00\x00")], "warmed with a second of silence before ready")
        status, _, body = self.transcribe(b"RIFF....", filename="clip.webm")
        self.assertEqual((status, json.loads(body), self.stt.seen[1]), (200, {"text": "from whisper"}, (".webm", b"RIFF....")))

    @unittest.skipUnless(shutil.which("ffmpeg"), "ffmpeg not installed")
    def test_browser_audio_goes_through_ffmpeg_at_the_models_rate(self):
        self.start()
        with tempfile.TemporaryDirectory() as folder:
            source = Path(folder) / "in.wav"
            source.write_bytes(wav_bytes((np.sin(np.arange(44_100) / 7) * 8000).astype(np.int16), rate=44_100))
            m4a = Path(folder) / "out.m4a"
            subprocess.run(["ffmpeg", "-nostdin", "-loglevel", "error", "-i", str(source), str(m4a)], check=True)
            status, _, body = self.transcribe(m4a.read_bytes(), filename="recording.m4a")
        self.assertEqual((status, json.loads(body)), (200, {"text": "hello there"}))
        self.assertAlmostEqual(self.stt.decoded[-1].size / RATE, 1.0, delta=0.1)  # 1 s, resampled to 16 kHz

    @unittest.skipUnless(shutil.which("ffmpeg"), "ffmpeg not installed")
    def test_audio_ffmpeg_cannot_read_is_a_400(self):
        self.start()
        status, _, body = self.transcribe(b"not audio at all", filename="x.webm")
        self.assertEqual((status, json.loads(body)["error"]["code"]), (400, "invalid_request"))

    def test_missing_ffmpeg_is_a_500_that_says_so(self):
        self.start()
        with mock.patch.object(subprocess, "run", side_effect=FileNotFoundError("ffmpeg")):
            status, _, body = self.transcribe(b"webm bytes", filename="x.webm")
        self.assertEqual(status, 500)
        self.assertIn("ffmpeg is not installed", json.loads(body)["error"]["message"])


class RequestShapeTests(Harness):
    def test_unsupported_response_format_is_a_400(self):
        self.start()
        status, _, body = self.transcribe(wav_bytes(np.full(800, 900)), response_format="verbose_json")
        self.assertEqual((status, json.loads(body)["error"]["code"]), (400, "invalid_request"))

    def test_no_file_part_is_a_400(self):
        self.start()
        body, content_type = multipart({"model": "x"}, None)
        status, _, answer = self.request("POST", serve.TRANSCRIPTIONS, body, {"Content-Type": content_type})
        self.assertEqual(status, 400)
        self.assertIn("multipart field `file`", json.loads(answer)["error"]["message"])

    def test_a_body_that_is_not_multipart_is_a_400(self):
        self.start()
        status, _, _ = self.request("POST", serve.TRANSCRIPTIONS, b"{}", {"Content-Type": "application/json"})
        self.assertEqual(status, 400)

    def test_a_chunked_body_is_read_whole(self):
        self.start()
        body, content_type = multipart({}, ("d.wav", wav_bytes(np.full(800, 900))))
        chunks = [body[i : i + 300] for i in range(0, len(body), 300)]
        conn = self.connect()
        conn.request("POST", serve.TRANSCRIPTIONS, body=iter(chunks), headers={"Content-Type": content_type}, encode_chunked=True)
        response = conn.getresponse()
        self.assertEqual((response.status, json.loads(response.read())), (200, {"text": "hello there"}))

    def test_a_body_over_the_limit_is_a_413_before_it_is_read(self):
        self.start()
        with mock.patch.object(serve, "MAX_BODY", 1000):
            status, headers, _ = self.transcribe(wav_bytes(np.full(800, 900)))
        self.assertEqual((status, headers.get("Connection")), (413, "close"))

    def test_a_negative_length_is_a_400_and_never_a_read_to_the_end(self):
        self.start()
        conn = self.connect()
        conn.putrequest("POST", serve.TRANSCRIPTIONS)
        conn.putheader("Content-Type", "multipart/form-data; boundary=x")
        conn.putheader("Content-Length", "-1")
        conn.endheaders()
        response = conn.getresponse()  # the connection stays open: a read to its end would never answer
        self.assertEqual((response.status, json.loads(response.read())["error"]["message"]), (400, "Content-Length is negative"))

        conn = self.connect()
        conn.putrequest("POST", serve.TRANSCRIPTIONS)
        conn.putheader("Content-Type", "multipart/form-data; boundary=x")
        conn.putheader("Transfer-Encoding", "chunked")
        conn.endheaders()
        conn.send(b"-1\r\n")
        response = conn.getresponse()
        self.assertEqual((response.status, json.loads(response.read())["error"]["message"]), (400, "a malformed chunk"))

    def test_unknown_routes_are_404(self):
        self.start()
        self.assertEqual(
            [self.request("GET", "/v1/nope")[0], self.request("POST", "/v1/chat/completions", b"x")[0]], [404, 404]
        )

    def test_models_lists_the_loaded_backend(self):
        self.start()
        status, _, body = self.request("GET", "/v1/models")
        model = {"id": "parakeet-coreml", "object": "model", "created": 0, "owned_by": "v2t", "root": backends.ParakeetCoreMLSTT.default_model}
        self.assertEqual((status, json.loads(body)), (200, {"object": "list", "data": [model]}))


class HostAndOriginTests(Harness):
    allow_origins = ("https://cards.example.com/",)

    def test_a_host_that_is_not_this_server_is_refused_on_every_route(self):
        self.start()
        rebound = {"Host": f"attacker.example:{self.server.port}"}
        body, content_type = multipart({}, ("d.wav", wav_bytes(np.full(800, 900))))
        statuses = [
            self.request("GET", "/", headers=rebound)[0],
            self.request("GET", "/v1/models", headers=rebound)[0],
            self.request("OPTIONS", serve.TRANSCRIPTIONS, headers=rebound)[0],
            self.request("POST", serve.TRANSCRIPTIONS, body, {**rebound, "Content-Type": content_type})[0],
        ]
        self.assertEqual(statuses, [403, 403, 403, 403])
        self.assertEqual(self.stt.decoded[1:], [])  # only the warm-up ran: the POST never reached the model

    def test_loopback_hosts_are_accepted(self):
        self.start()
        port = self.server.port
        statuses = [self.request("GET", "/v1/models", headers={"Host": f"{h}:{port}"})[0] for h in ("127.0.0.1", "localhost", "[::1]", "LocalHost")]
        self.assertEqual(statuses, [200, 200, 200, 200])

    def test_a_foreign_page_is_refused_and_a_loopback_or_allowed_page_gets_cors(self):
        self.start()
        results = {}
        for origin in ("https://evil.example", "null", "http://localhost:5173", "http://127.0.0.1:3000", "https://cards.example.com"):
            status, headers, _ = self.transcribe(wav_bytes(np.full(800, 900)), headers={"Origin": origin})
            results[origin] = (status, headers.get("Access-Control-Allow-Origin"))
        self.assertEqual(
            results,
            {
                "https://evil.example": (403, None),
                "null": (403, None),
                "http://localhost:5173": (200, "http://localhost:5173"),
                "http://127.0.0.1:3000": (200, "http://127.0.0.1:3000"),
                "https://cards.example.com": (200, "https://cards.example.com"),
            },
        )

    def test_preflight_from_an_allowed_page(self):
        self.start()
        status, headers, _ = self.request(
            "OPTIONS",
            serve.TRANSCRIPTIONS,
            headers={
                "Origin": "https://cards.example.com",
                "Access-Control-Request-Method": "POST",
                "Access-Control-Request-Headers": "authorization",
                "Access-Control-Request-Private-Network": "true",
            },
        )
        self.assertEqual(status, 204)
        self.assertEqual(
            {k: v for k, v in headers.items() if k.startswith("Access-Control")},
            {
                "Access-Control-Allow-Origin": "https://cards.example.com",
                "Access-Control-Allow-Methods": "GET, POST, OPTIONS",
                "Access-Control-Allow-Headers": "authorization",
                "Access-Control-Max-Age": "600",
                "Access-Control-Allow-Private-Network": "true",
            },
        )

    def test_preflight_from_a_foreign_page_is_refused(self):
        self.start()
        status, headers, _ = self.request("OPTIONS", serve.TRANSCRIPTIONS, headers={"Origin": "https://evil.example"})
        self.assertEqual((status, headers.get("Access-Control-Allow-Origin")), (403, None))


class PortEightyTests(unittest.TestCase):
    def test_on_port_80_a_host_without_its_port_is_this_server(self):
        handler = serve.Handler.__new__(serve.Handler)
        handler.server = mock.Mock(port=80, allow_origins=set())
        answers = []
        handler._error = lambda status, *a, **k: answers.append(status)
        verdicts = {}
        for host in ("127.0.0.1", "localhost", "127.0.0.1:80", "evil.example", "127.0.0.1:8080"):
            handler.headers = {"Host": host}
            verdicts[host] = handler._allowed()
        self.assertEqual(
            verdicts,
            {"127.0.0.1": True, "localhost": True, "127.0.0.1:80": True, "evil.example": False, "127.0.0.1:8080": False},
        )


class LifecycleTests(Harness):
    def test_probe_says_loading_then_ok_and_a_request_waits_for_the_model(self):
        self.load_gate.clear()
        self.start()
        loading = self.request("GET", "/")
        answer: list = []
        post = threading.Thread(target=lambda: answer.append(self.transcribe(wav_bytes(np.full(800, 900)))))
        post.start()
        time.sleep(0.2)  # the request is queued behind the load: it has no answer yet
        self.assertEqual(answer, [])
        self.load_gate.set()
        post.join(5)
        self.assertEqual((loading[0], json.loads(loading[2])["status"]), (503, "loading"))
        self.assertEqual((answer[0][0], json.loads(answer[0][2])), (200, {"text": "hello there"}))
        self.assertEqual([self.request(p_, "/")[0] for p_ in ("GET", "HEAD")], [200, 200])

    def test_a_probe_answers_while_a_transcription_runs(self):
        self.stt.hold = threading.Event()
        self.addCleanup(self.stt.hold.set)
        self.start()
        self.loaded.result(5)
        post = threading.Thread(target=lambda: self.transcribe(wav_bytes(np.full(800, 900))))
        post.start()
        deadline = time.monotonic() + 5
        while self.stt.busy == 0 and time.monotonic() < deadline:
            time.sleep(0.01)
        self.assertEqual(self.stt.busy, 1)  # the decode is under way and held
        self.assertEqual(self.request("GET", "/health")[0], 200)
        self.stt.hold.set()
        post.join(5)

    def test_concurrent_requests_queue_on_the_one_model_thread(self):
        self.start()
        self.loaded.result(5)
        answers: list = []
        posts = [threading.Thread(target=lambda: answers.append(self.transcribe(wav_bytes(np.full(800, 900)))[0])) for _ in range(6)]
        for post in posts:
            post.start()
        for post in posts:
            post.join(10)
        self.assertEqual((answers, self.stt.overlapped, len(self.stt.threads)), ([200] * 6, False, 1))

    def test_repeated_requests_reuse_the_model_and_the_connection(self):
        self.start()
        conn = self.connect()
        statuses = []
        for _ in range(20):
            statuses.append(self.transcribe(wav_bytes(np.full(800, 900)), conn=conn)[0])
            if len(statuses) == 1:
                sock = conn.sock
        self.assertEqual((statuses, self.loads), ([200] * 20, 1))
        self.assertIsNotNone(sock)
        self.assertIs(conn.sock, sock)  # keep-alive: no new connection per request


class CommandTests(unittest.TestCase):
    def setUp(self):
        home = tempfile.TemporaryDirectory()
        self.addCleanup(home.cleanup)
        env = mock.patch.dict(os.environ, {"V2T_HOME": home.name})
        env.start()
        self.addCleanup(env.stop)

    def test_a_model_that_cannot_load_ends_the_command_with_its_reason(self):
        stderr = io.StringIO()
        with (
            mock.patch.object(backends, "make_stt", side_effect=SystemExit("whisper backend needs: voice2text[whisper]")),
            mock.patch("sys.stderr", stderr),
        ):
            code = serve.cmd_serve(["--port", "0", "--backend", "whisper"])
        self.assertEqual(code, 1)
        self.assertIn("the model did not load: whisper backend needs: voice2text[whisper]", stderr.getvalue())

    def test_a_port_in_use_is_said(self):
        holder = serve.ThreadingHTTPServer(("127.0.0.1", 0), serve.BaseHTTPRequestHandler)
        self.addCleanup(holder.server_close)
        with self.assertRaises(SystemExit) as raised:
            serve.cmd_serve(["--port", str(holder.server_address[1])])
        self.assertIn("cannot listen on 127.0.0.1", str(raised.exception.code))

    def test_a_model_that_fails_its_warm_up_ends_the_command(self):
        class Broken:
            def transcribe(self, path):
                raise RuntimeError("weights are missing in /models/whisper")

        stderr, codes = io.StringIO(), []
        with mock.patch.object(backends, "make_stt", return_value=Broken()), mock.patch("sys.stderr", stderr):
            # on a thread: a server that wrongly reports ready would serve forever
            run = threading.Thread(target=lambda: codes.append(serve.cmd_serve(["--port", "0", "--backend", "whisper"])), daemon=True)
            run.start()
            run.join(10)
        self.assertEqual(codes, [1], "the command ends")
        self.assertIn("the model did not load: RuntimeError: weights are missing in /models/whisper", stderr.getvalue())

    def test_the_cli_routes_serve(self):
        from v2t import cli

        with mock.patch.object(serve, "cmd_serve", return_value=7) as command:
            self.assertEqual(cli.main(["serve", "--port", "0"]), 7)
        command.assert_called_once_with(["--port", "0"])


if __name__ == "__main__":
    unittest.main()
