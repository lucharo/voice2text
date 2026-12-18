#!/usr/bin/env python3
"""Take the notes v2t's Send notes posts from the iPhone and keep each one as a JSON file an agent can read.

  receive_notes.py serve [--port 8879] [--dir ~/.v2t/notes]   listen on 127.0.0.1 and keep what arrives
  receive_notes.py link https://<public address> [--dir …]     the link v2t posts to, and a setup link for a QR code

v2t posts to <public address>/v2t/<key>. The key is made on first use, kept in <dir>/.key, and is the only lock, so it
is never logged. A note is answered 200 once its file is on disk; v2t sends it again until then, always with the same
id, so a repeat is kept once. A test note ("test": true) is answered and not kept. Standard library only.
"""

import argparse
import hmac
import json
import os
import re
import secrets
import sys
import threading
import time
import urllib.parse
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

PATH = "/v2t/"
MAX_BODY = (
    1024 * 1024
)  # a note is text: the longest of hundreds of real ones was under 10 KB


def log(text):
    print(time.strftime("%Y-%m-%d %H:%M:%S"), text, flush=True)


def key_of(folder: Path) -> str:
    """The key in <folder>/.key, made the first time. The folder, the key and every note are this user's only."""
    folder.mkdir(mode=0o700, parents=True, exist_ok=True)
    folder.chmod(0o700)
    path = folder / ".key"
    if not path.exists():
        # written whole beside it, then linked into place: an interrupted or second first run never sees an empty key
        tmp = folder / f".key.{os.getpid()}"
        write_private(tmp, secrets.token_urlsafe(32) + "\n")
        try:
            os.link(tmp, path)
        except FileExistsError:
            pass
        finally:
            tmp.unlink()
    key = path.read_text().strip()
    if not re.fullmatch(r"[A-Za-z0-9_-]{32,}", key):
        raise SystemExit(f"{path} does not hold a key: delete it and start again")
    return key


def write_private(path: Path, text: str):
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        f.write(text)


def parse(body: bytes):
    """(id, date, text, is a test) from v2t's JSON, or None when it is not a note."""
    try:
        note = json.loads(body)
        note_id = str(uuid.UUID(note["id"]))
        date, text = note["date"], note["text"]
    except (ValueError, KeyError, TypeError, AttributeError):
        return None
    if (
        not isinstance(date, str)
        or not re.fullmatch(r"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ", date)
        or not isinstance(text, str)
    ):
        return None
    return note_id, date, text, note.get("test") is True


KEEPING = threading.Lock()  # a resend can arrive while the first delivery of the same note is still being written


def keep(folder: Path, note_id, date, text) -> bool:
    """Writes <date>-<id>.json once; False when it was already there."""
    path = folder / f"{date.replace(':', '')}-{note_id}.json"
    with KEEPING:
        if path.exists():
            return False
        tmp = path.with_suffix(".tmp")
        write_private(
            tmp,
            json.dumps({"id": note_id, "date": date, "text": text}, ensure_ascii=False)
            + "\n",
        )
        os.replace(tmp, path)
    return True


class Server(ThreadingHTTPServer):
    def __init__(self, port: int, key: str, folder: Path):
        self.key, self.folder = key, folder
        super().__init__(("127.0.0.1", port), Handler)


class Handler(BaseHTTPRequestHandler):
    server: Server

    def log_message(self, format, *args):  # the request line holds the key
        pass

    def answer(self, status, text):
        body = (text + "\n").encode()
        self.send_response(status)
        self.send_header("Content-Type", "text/plain")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):
        if not self.path.startswith(PATH):
            return self.answer(404, "not found")
        if not hmac.compare_digest(
            self.path[len(PATH) :].encode(), self.server.key.encode()
        ):
            log("refused a note: wrong key")
            return self.answer(401, "wrong key")
        try:
            length = int(self.headers.get("Content-Length", ""))
        except ValueError:
            return self.answer(411, "length required")
        if not 0 < length <= MAX_BODY:
            return self.answer(413, "too large")
        note = parse(self.rfile.read(length))
        if note is None:
            return self.answer(400, "not a v2t note")
        note_id, date, text, is_test = note
        if is_test:
            log("a test note arrived")
            return self.answer(200, "test received")
        log(
            f"kept note {note_id}"
            if keep(self.server.folder, note_id, date, text)
            else f"note {note_id} again, already kept"
        )
        return self.answer(200, "kept")


def links(public: str, key: str) -> str:
    if not public.startswith("https://"):
        raise SystemExit("the public address starts with https://")
    link = f"{public.rstrip('/')}{PATH}{key}"
    return f"{link}\nv2t://send-notes?link={urllib.parse.quote(link, safe='')}"


def main(argv=None):
    parser = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter
    )
    parser.add_argument("command", choices=["serve", "link"])
    parser.add_argument(
        "public", nargs="?", help="link: the https address the receiver is reached at"
    )
    parser.add_argument("--port", type=int, default=8879)
    parser.add_argument("--dir", type=Path, default=Path.home() / ".v2t" / "notes")
    args = parser.parse_args(argv)
    folder = args.dir.expanduser()
    key = key_of(folder)
    if args.command == "link":
        if not args.public:
            parser.error("link needs the public https address")
        print(links(args.public, key))
        return
    server = Server(args.port, key, folder)
    log(f"keeping notes in {folder}, listening on 127.0.0.1:{server.server_address[1]}")
    server.serve_forever()


if __name__ == "__main__":
    sys.exit(main())
