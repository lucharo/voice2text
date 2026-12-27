"""Transcribe files locally with the compiled v2t engine."""

import json
import re
import subprocess
import weakref
from http.client import HTTPConnection, HTTPException
from pathlib import Path
from threading import Event, Thread
from typing import Self
from uuid import uuid4

# As for the model servers in utils/asr_grid/cleanup_hillclimb.py.
_START_TIMEOUT = 300


class EngineError(Exception):
    """The engine did not start or could not transcribe a file."""


def _stop(child: subprocess.Popen[str]) -> None:
    if child.poll() is None:
        child.terminate()
        try:
            child.wait(timeout=5)
        except subprocess.TimeoutExpired:
            child.kill()
            child.wait()


class Engine:
    """Keep one speech model loaded until close() or the end of a with block."""

    def __init__(self, model: str | None = None) -> None:
        from .__main__ import program

        try:
            command = [program(), "serve", "--port", "0"]
        except ValueError as error:
            raise EngineError("v2t is not installed. Reinstall voice2text.") from error
        if model is not None:
            command.extend(["--model", model])
        try:
            child = subprocess.Popen(command, stderr=subprocess.PIPE, encoding="utf-8", errors="replace")
        except (OSError, ValueError) as error:
            raise EngineError(str(error)) from error
        self._child = child
        self._close = weakref.finalize(self, _stop, child)
        started = Event()
        port: int | None = None
        last = problem = ""

        def listen() -> None:
            # ServeCommand prints the address twice. Wait for the second, then keep draining the pipe.
            nonlocal port, last, problem
            assert child.stderr is not None
            with child.stderr:
                for line in child.stderr:
                    if port is not None:
                        continue
                    last = line.strip() or last
                    if last.startswith("Error:"):  # ArgumentParser follows this with usage and help.
                        problem = last
                    if match := re.fullmatch(r"v2t serve · .+ ready · http://127\.0\.0\.1:(\d+)/v1", last):
                        port = int(match[1])
                        started.set()
            started.set()  # exited before the model loaded

        try:
            Thread(target=listen, daemon=True).start()
            if not started.wait(_START_TIMEOUT):
                raise EngineError(f"v2t timed out while loading the model. {last}")
            if port is None:
                raise EngineError(problem or last or "v2t exited before loading the model.")
            self._port = port
        except BaseException:
            self.close()
            raise

    def __enter__(self) -> Self:
        return self

    def __exit__(self, *args: object) -> None:
        self.close()

    def close(self) -> None:
        """Stop this engine, leaving the app and any other servers alone."""
        self._close()

    def transcribe(self, path: str | Path, *, clean: bool = False) -> str:
        """Return the words without writing history or copying to the clipboard."""
        if self._child.poll() is not None:
            raise EngineError("This engine has stopped.")
        file = Path(path)
        name = re.sub(r'["\\\r\n]', "_", file.name)
        boundary = uuid4().hex
        fields = (
            f'--{boundary}\r\nContent-Disposition: form-data; name="cleanup"\r\n\r\n{json.dumps(clean)}\r\n'
            f'--{boundary}\r\nContent-Disposition: form-data; name="file"; filename="{name}"\r\n\r\n'
        )
        connection = HTTPConnection("127.0.0.1", self._port, timeout=600)
        try:
            body = b"".join((fields.encode(), file.read_bytes(), f"\r\n--{boundary}--\r\n".encode()))
            connection.request("POST", "/v1/audio/transcriptions", body, {"Content-Type": f"multipart/form-data; boundary={boundary}"})
            response = connection.getresponse()
            reply = json.load(response)
            if response.status != 200:
                raise EngineError(reply["error"]["message"])
            return reply["text"]
        except (OSError, HTTPException, ValueError, KeyError, TypeError) as error:
            raise EngineError(str(error)) from error
        finally:
            connection.close()


def transcribe(path: str | Path, *, model: str | None = None, clean: bool = False) -> str:
    """Transcribe one file. For several files use `with Engine() as engine:` instead."""
    with Engine(model) as engine:
        return engine.transcribe(path, clean=clean)
