"""v2t serve: the configured speech-to-text backend, loaded once and kept warm, behind
OpenAI's transcription API on 127.0.0.1 (#29).

    POST /v1/audio/transcriptions   multipart: file=<audio>, response_format=json|text,
                                    cleanup=true for the cleanup pass; other fields ignored
    GET  /v1/models                 the loaded backend
    GET  /  and  /health            200 once the model is loaded, 503 while it loads

One thread owns the model: it loads it, then runs transcriptions one at a time in the
order they arrive, so a second request queues rather than fails. Requests are read on
threads of their own, so a probe answers while a transcription runs. Every route
checks Host (a loopback bind alone does not stop DNS rebinding) and Origin: a browser
page may call it only from a loopback origin or one given with --allow-origin.
"""

from __future__ import annotations

import argparse
import email.message
import email.utils
import io
import json
import queue
import re
import sys
import tempfile
import threading
import time
import wave
from concurrent.futures import Future
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Callable

import numpy as np

from . import config

DEFAULT_PORT = 8178  # whisper-server's default is 8080 (#29)
MAX_BODY = 100 * 1024 * 1024  # OpenAI takes 25 MB; ten minutes of 16 kHz WAV is 19 MB
LOOPBACK_ORIGIN = re.compile(r"https?://(127\.0\.0\.1|localhost|\[::1\])(:\d+)?")
TRANSCRIPTIONS = "/v1/audio/transcriptions"


class BadRequest(Exception):
    """The request's fault: answered 400 with this message."""


class TooLarge(BadRequest):
    """A body over MAX_BODY: answered 413."""


def parse_multipart(body: bytes, content_type: str) -> tuple[dict[str, str], tuple[str, bytes] | None]:
    """The text fields (first value of each name) and the first file part, as
    (filename, bytes), of a multipart/form-data body."""
    header = email.message.Message()
    header["content-type"] = content_type
    boundary = header.get_param("boundary")
    if header.get_content_type() != "multipart/form-data" or not boundary:
        raise BadRequest("expected a multipart/form-data body with a boundary")
    fields: dict[str, str] = {}
    file = None
    # each part starts after CRLF--boundary; the body's first delimiter has no CRLF before it
    for part in (b"\r\n" + body).split(b"\r\n--" + str(boundary).encode())[1:]:
        if part.startswith(b"--"):
            break  # the closing delimiter
        head, sep, content = part.partition(b"\r\n\r\n")
        if not sep:
            continue
        disposition = email.message.Message()
        for line in head.decode("utf-8", "replace").split("\r\n"):
            name, colon, value = line.partition(":")
            if colon and name.strip().lower() == "content-disposition":
                disposition["content-disposition"] = value.strip()
        name = disposition.get_param("name", header="content-disposition")
        filename = disposition.get_param("filename", header="content-disposition")
        if name is None:
            continue
        name = email.utils.collapse_rfc2231_value(name)
        if filename is not None:
            if file is None and name == "file":
                file = (email.utils.collapse_rfc2231_value(filename), content)
        elif name not in fields:
            fields[name] = content.decode("utf-8", "replace")
    return fields, file


def wav_pcm(data: bytes, rate: int) -> np.ndarray | None:
    """Mono float32 straight from a PCM16 WAV already at `rate` (what pi-stt sends), or
    None for anything else, which goes through ffmpeg."""
    try:
        with wave.open(io.BytesIO(data)) as w:
            if w.getsampwidth() != 2 or w.getframerate() != rate or w.getcomptype() != "NONE":
                return None
            channels = w.getnchannels()
            frames = w.readframes(w.getnframes())
    except (wave.Error, EOFError):
        return None
    pcm = np.frombuffer(frames, "<i2").astype(np.float32) / 32768.0
    return pcm.reshape(-1, channels).mean(axis=1) if channels > 1 else pcm


def read_pcm(data: bytes, filename: str, rate: int) -> np.ndarray:
    """Mono float32 at `rate` from any audio ffmpeg reads."""
    from . import backends

    pcm = wav_pcm(data, rate)
    if pcm is not None:
        return pcm
    # a file, not a pipe: ffmpeg cannot seek a pipe, and an MP4 with its index at the end needs to
    with tempfile.NamedTemporaryFile(suffix=Path(filename).suffix[:16]) as f:
        f.write(data)
        f.flush()
        try:
            return backends.read_audio(f.name, rate)
        except FileNotFoundError as e:
            raise RuntimeError("ffmpeg is not installed (brew install ffmpeg)") from e
        except Exception as e:  # CalledProcessError: ffmpeg could not read it
            raise BadRequest(f"could not decode the audio in {filename or 'file'}") from e


class Engine:
    """The model and the one thread that uses it: loads it, then runs each job in order."""

    def __init__(self, cfg: config.Config, make_stt: Callable | None = None):
        from . import backends

        self.cfg = cfg
        self.make_stt = make_stt or backends.make_stt
        self.model = cfg.stt_model or backends.STT[cfg.backend].default_model
        self.label = backends.short_model(self.model)
        self.ready = threading.Event()
        self.stt = None
        self.short_windows = None  # adds Core ML's shorter windows between requests (coreml.ShortWindows)
        self.cleaner = None
        self._jobs: queue.Queue = queue.Queue()
        # a daemon thread, so a stop while a model loads or downloads does not wait for it
        threading.Thread(target=self._work, name="v2t-model", daemon=True).start()

    def _work(self) -> None:
        while True:
            try:
                fn, args, future = self._jobs.get(timeout=0.5 if self.short_windows is not None else None)
            except queue.Empty:
                if self.short_windows.ready():
                    self.short_windows.add()
                elif not self.short_windows.waiting:
                    self.short_windows = None  # all added, or left out
                continue
            if future.set_running_or_notify_cancel():
                try:
                    future.set_result(fn(*args))
                except BaseException as e:  # SystemExit from a backend that cannot load
                    future.set_exception(e)

    def _submit(self, fn, *args) -> Future:
        future: Future = Future()
        self._jobs.put((fn, args, future))
        return future

    def load(self) -> Future:
        return self._submit(self._load)

    def _load(self) -> None:
        from . import backends

        stt = self.make_stt(self.cfg.backend, self.cfg.stt_model)
        # one second of silence through the model: the first decode builds its kernels (and mlx-whisper loads its
        # weights only then), so the first request does not pay for it, and a model that cannot run fails the start
        silence = np.zeros(int(getattr(stt, "sample_rate", 16_000)), dtype=np.float32)
        if callable(getattr(stt, "decode", None)):
            stt.decode(silence)
        else:
            with tempfile.NamedTemporaryFile(suffix=".wav") as f:
                with wave.open(f.name, "wb") as w:
                    w.setnchannels(1)
                    w.setsampwidth(2)
                    w.setframerate(silence.size)
                    w.writeframes(silence.astype("<i2").tobytes())
                stt.transcribe(f.name)
        self.stt = stt
        self.short_windows = backends.add_short_windows(stt)
        self.ready.set()

    def close(self) -> None:
        """End a helper process still at work."""
        if self.short_windows is not None:
            self.short_windows.close()

    def transcribe(self, data: bytes, filename: str, cleanup: bool = False) -> tuple[str, float]:
        """The text, and the seconds of audio when known; waits its turn."""
        return self._submit(self._transcribe, data, filename, cleanup).result()

    def _transcribe(self, data: bytes, filename: str, cleanup: bool) -> tuple[str, float]:
        stt = self.stt
        if stt is None:
            raise RuntimeError("the model did not load")
        from . import backends

        dictionary = config.read_dictionary()  # read each time: an edit applies at once
        backends.favour_dictionary(stt, self.cfg.favour_dictionary, *dictionary)
        seconds = 0.0
        if callable(getattr(stt, "decode", None)):
            rate = int(stt.sample_rate)
            pcm = read_pcm(data, filename, rate)
            seconds = pcm.size / rate
            if not pcm.size:
                raw = ""
            elif callable(getattr(stt, "pieces", None)):
                # as the app decodes a recording: whole under WHOLE_FILE_S on MLX, else in pieces
                pieces = stt.pieces()
                pieces.add(pcm)
                raw = pieces.finish()
            else:
                raw = stt.decode(pcm)
        else:  # Whisper reads files itself, through ffmpeg
            with tempfile.NamedTemporaryFile(suffix=Path(filename).suffix[:16] or ".wav") as f:
                f.write(data)
                f.flush()
                raw = stt.transcribe(f.name)
        return self._finish(raw.strip(), cleanup, *dictionary), seconds

    def _finish(self, text: str, cleanup: bool, vocabulary: list, replacements: list) -> str:
        """What `v2t transcribe` does after the model: cleanup if asked, then the dictionary."""
        if cleanup and text:
            from . import backends

            try:  # the transcript in hand beats a failed request, also when the cleanup model cannot load
                if self.cleaner is None:  # (a failed load is tried again on the next request)
                    self.cleaner = backends.make_cleanup(
                        self.cfg.cleanup_engine, self.cfg.cleanup_model, self.cfg.ollama_url
                    )
                self.cleaner.vocabulary = tuple(vocabulary)
                text = self.cleaner.cleanup(text, self.cfg.mode)[0] or text
            except (Exception, SystemExit) as e:
                print(f"v2t serve: cleanup failed ({e}), kept the raw text", file=sys.stderr)
        return config.apply_replacements(config.join_spelled_acronyms(text), replacements)


class Server(ThreadingHTTPServer):
    daemon_threads = True

    def __init__(self, engine: Engine, port: int, allow_origins: tuple[str, ...] = ()):
        self.engine = engine
        self.allow_origins = {o.rstrip("/").lower() for o in allow_origins}
        super().__init__(("127.0.0.1", port), Handler)

    @property
    def port(self) -> int:
        return self.server_address[1]


class Handler(BaseHTTPRequestHandler):
    server: Server
    server_version = "v2t"
    protocol_version = "HTTP/1.1"  # keep-alive: a client's next request skips the connect

    def log_message(self, format, *args):  # one line per transcription instead (see _post)
        pass

    # -- checks every route makes --------------------------------------------------

    def _allowed(self) -> bool:
        """Host names this server (no DNS rebinding) and any Origin is a page allowed
        to call it; answers 403 and closes the connection otherwise."""
        port = self.server.port
        host = (self.headers.get("Host") or "").strip().lower()
        names = ("127.0.0.1", "localhost", "[::1]")
        allowed = {f"{name}:{port}" for name in names} | (set(names) if port == 80 else set())
        if host not in allowed:  # (a client leaves out the port only when it is HTTP's default)
            self._error(403, f"Host {host or '(none)'} is not this server", "forbidden_host", close=True)
            return False
        origin = self.headers.get("Origin")
        if origin is not None and not self._origin_ok(origin):
            self._error(403, f"Origin {origin} may not call this server", "forbidden_origin", close=True)
            return False
        return True

    def _origin_ok(self, origin: str) -> bool:
        origin = origin.strip().rstrip("/").lower()
        return bool(LOOPBACK_ORIGIN.fullmatch(origin)) or origin in self.server.allow_origins

    def _cors(self) -> dict[str, str]:
        origin = self.headers.get("Origin")
        if origin is None or not self._origin_ok(origin):
            return {}  # a refused page gets its 403 with no CORS, so it cannot read it
        return {"Access-Control-Allow-Origin": origin, "Vary": "Origin"}

    # -- answers ---------------------------------------------------------------------

    def _send(self, status: int, body: bytes, content_type: str, headers: dict | None = None, close=False):
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        for name, value in {**self._cors(), **(headers or {})}.items():
            self.send_header(name, value)
        if close:
            self.send_header("Connection", "close")
            self.close_connection = True
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def _json(self, status: int, data: dict, close=False):
        self._send(status, json.dumps(data).encode(), "application/json", close=close)

    def _error(self, status: int, message: str, code: str, close=False):
        kind = "invalid_request_error" if status < 500 else "server_error"
        self._json(status, {"error": {"message": message, "type": kind, "code": code}}, close=close)

    # -- routes ----------------------------------------------------------------------

    def do_OPTIONS(self):
        if not self._allowed():
            return
        asked = self.headers.get("Access-Control-Request-Headers")
        headers = {
            "Access-Control-Allow-Methods": "GET, POST, OPTIONS",
            "Access-Control-Allow-Headers": asked or "Authorization, Content-Type",
            "Access-Control-Max-Age": "600",
        }
        if self.headers.get("Access-Control-Request-Private-Network") == "true":
            headers["Access-Control-Allow-Private-Network"] = "true"  # Chrome, from a public page
        self._send(204, b"", "text/plain", headers)

    def do_GET(self):
        if not self._allowed():
            return
        path = self.path.split("?", 1)[0]
        engine = self.server.engine
        if path in ("/", "/health"):
            if engine.ready.is_set():
                self._json(200, {"status": "ok", "model": engine.model})
            else:
                self._json(503, {"status": "loading", "model": engine.model})
        elif path in ("/v1/models", f"/v1/models/{engine.cfg.backend}"):
            model = {"id": engine.cfg.backend, "object": "model", "created": 0, "owned_by": "v2t", "root": engine.model}
            self._json(200, model if path != "/v1/models" else {"object": "list", "data": [model]})
        else:
            self._error(404, f"no route GET {path}", "not_found")

    do_HEAD = do_GET

    def do_POST(self):
        if not self._allowed():
            return
        path = self.path.split("?", 1)[0]
        if path != TRANSCRIPTIONS:
            self._error(404, f"no route POST {path}", "not_found", close=True)
            return
        try:
            body = self._body()
        except BadRequest as e:
            self._error(413 if isinstance(e, TooLarge) else 400, str(e), "invalid_body", close=True)
            return
        try:
            self._post(body)
        except BadRequest as e:
            self._error(400, str(e), "invalid_request")
        except (Exception, SystemExit) as e:  # SystemExit: a backend's own "cannot run" message
            self._error(500, f"{type(e).__name__}: {e}", "transcription_failed")

    def _body(self) -> bytes:
        if "chunked" in (self.headers.get("Transfer-Encoding") or "").lower():
            parts, size = [], 0
            while True:
                line = self.rfile.readline(1024)
                try:
                    length = int(line.split(b";")[0].strip(), 16)
                except ValueError as e:
                    raise BadRequest("a malformed chunk") from e
                if length < 0:
                    raise BadRequest("a malformed chunk")
                if not length:
                    while self.rfile.readline(1024) not in (b"\r\n", b"\n", b""):
                        pass  # trailers
                    return b"".join(parts)
                size += length
                if size > MAX_BODY:
                    raise TooLarge(f"the body is larger than {MAX_BODY // 2**20} MB")
                parts.append(self.rfile.read(length))
                self.rfile.readline(1024)
        try:
            length = int(self.headers.get("Content-Length") or "")
        except ValueError as e:
            raise BadRequest("Content-Length is required") from e
        if length < 0:
            raise BadRequest("Content-Length is negative")
        if length > MAX_BODY:
            raise TooLarge(f"the body is larger than {MAX_BODY // 2**20} MB")
        return self.rfile.read(length)

    def _post(self, body: bytes):
        fields, file = parse_multipart(body, self.headers.get("Content-Type") or "")
        if file is None:
            raise BadRequest("no audio: send it as the multipart field `file`")
        fmt = fields.get("response_format", "json")
        if fmt not in ("json", "text"):
            raise BadRequest(f"response_format {fmt!r} is not supported: use json or text")
        cleanup = fields.get("cleanup", "").strip().lower() in ("true", "1", "yes")
        started = time.perf_counter()
        text, seconds = self.server.engine.transcribe(file[1], file[0], cleanup)
        took = time.perf_counter() - started
        audio = f"{seconds:.1f} s of audio" if seconds else f"{len(file[1]) // 1024} KB"
        print(f"v2t serve: {audio} in {took:.2f} s", file=sys.stderr, flush=True)
        if fmt == "text":
            self._send(200, text.encode(), "text/plain; charset=utf-8")
        else:
            self._json(200, {"text": text})


def cmd_serve(argv: list[str]) -> int:
    p = argparse.ArgumentParser(
        prog="v2t serve",
        description="serve the transcription model on 127.0.0.1 over OpenAI's transcription API",
    )
    p.add_argument("--port", type=int, default=DEFAULT_PORT, help=f"port on 127.0.0.1 (default {DEFAULT_PORT}; 0 picks a free one)")
    p.add_argument("--backend", choices=["parakeet", "parakeet-coreml", "whisper", "qwen3-asr"], help="override transcription backend")
    p.add_argument("--model", help="override STT model")
    p.add_argument("--config", help="path to a config.toml")
    p.add_argument(
        "--allow-origin",
        action="append",
        default=[],
        metavar="ORIGIN",
        help="a web page origin allowed to call it besides loopback ones (repeatable), e.g. https://cards.example.com",
    )
    a = p.parse_args(argv)
    if a.config:
        import os

        os.environ["V2T_CONFIG"] = a.config
    cfg = config.load({"backend": a.backend, "stt_model": a.model})

    engine = Engine(cfg)
    try:
        server = Server(engine, a.port, tuple(a.allow_origin))
    except OSError as e:
        raise SystemExit(f"v2t serve: cannot listen on 127.0.0.1:{a.port}: {e.strerror or e}") from e
    base = f"http://127.0.0.1:{server.port}/v1"
    print(f"v2t serve · loading {engine.label} · {base}", file=sys.stderr, flush=True)
    failure: list[BaseException] = []

    def loaded(future: Future) -> None:
        if (error := future.exception()) is not None:
            failure.append(error)
            threading.Thread(target=server.shutdown, daemon=True).start()
        else:
            print(f"v2t serve · {engine.label} ready · {base}", file=sys.stderr, flush=True)

    engine.load().add_done_callback(loaded)
    try:
        server.serve_forever(poll_interval=0.2)
    except KeyboardInterrupt:
        return 130
    finally:
        server.server_close()
        engine.close()
    if failure:
        error = failure[0]
        message = error.code if isinstance(error, SystemExit) else f"{type(error).__name__}: {error}"
        print(f"v2t serve: the model did not load: {message}", file=sys.stderr)
        return 1
    return 0
