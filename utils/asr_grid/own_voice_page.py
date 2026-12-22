"""The page the maintainer corrects his own dictations on (own_voice.py), served to him alone.

    python own_voice_page.py --port 8892                                    # this Mac
    python own_voice_page.py --port 8892 --host max.<tailnet>.ts.net:10492 --owner <his Tailscale login>
    tailscale serve --bg --https=10492 http://127.0.0.1:8892                # his phone too; never `funnel`

It listens on 127.0.0.1 only and needs nothing beyond Python. Every request must name a host it
serves (so a web page elsewhere cannot reach it by DNS rebinding), a request another site makes is
refused, and one that came through `tailscale serve` must carry his own Tailscale login, which
`tailscale serve` sets and strips from anything a client sends.

Every save adds one line to corrections.log.jsonl and reaches the disk before the page is told so.
Nothing is ever rewritten there; the last line for a clip is its text.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import threading
import time
from collections.abc import Iterable
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import urlsplit

HOME = Path(os.environ.get("V2T_OWN_VOICE", Path.home() / ".v2t/eval/own-voice")).expanduser()
PAGE = Path(__file__).with_name("own_voice_page.html")
STATES = {"editing", "done", "skipped"}
MAX_BODY = 200_000
FIRST = 30  # this many corrected clips already give a usable result


def read_jsonl(path: Path) -> list[dict]:
    rows = []
    for line in path.read_text().splitlines() if path.exists() else []:
        try:
            rows.append(json.loads(line))
        except ValueError:  # cut short by a power loss; the lines around it stand
            continue
    return rows


def write_jsonl(path: Path, rows: list[dict]) -> None:
    """Replace `path` whole, readable by its owner only."""
    tmp = path.with_name(f".{path.name}.{os.getpid()}.tmp")
    with os.fdopen(os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w") as f:
        f.writelines(json.dumps(r, ensure_ascii=False) + "\n" for r in rows)
    tmp.replace(path)


def latest(home: Path) -> dict[str, dict]:
    """The last save of each clip, from the page's log."""
    return {r["id"]: r for r in read_jsonl(home / "corrections.log.jsonl")}


def references(home: Path, clips: Iterable[dict], said: dict[str, dict], split: str) -> list[dict]:
    """The corrected clips of one half, in the grid's set format plus what he meant."""
    out = []
    for c in clips:
        r = said.get(c["id"])
        if c["split"] == split and r and r["state"] == "done" and r["text"]:
            out.append({"id": c["id"], "path": str(home / c["path"]), "duration_s": c["duration_s"], "lang": c["lang"],
                        "text": r["text"], "intended": r["text"] if r["as_is"] else None, "corrected_at": r["at"]})
    return out


class Store:
    """The clips, their drafts and what he has corrected so far."""

    def __init__(self, home: Path):
        self.home = home
        self.log = home / "corrections.log.jsonl"
        self.lock = threading.Lock()
        self.clips = {c["id"]: c for c in sorted(read_jsonl(home / "clips.jsonl"), key=lambda c: c["order"])}
        self.drafts = {d["id"]: d["parts"] for d in read_jsonl(home / "drafts.jsonl")}
        self.said = latest(home)
        if missing := set(self.clips) - set(self.drafts):
            raise SystemExit(f"{len(missing)} clips have no draft: run own_voice.py drafts first")

    def overview(self) -> dict:
        """What the page needs to place him: no text, and not which half a clip is in."""
        return {
            "first": FIRST,
            "clips": [
                {"id": cid, "seconds": c["duration_s"], "state": self.said.get(cid, {}).get("state", "new"),
                 "spent": self.said.get(cid, {}).get("spent", 0)}
                for cid, c in self.clips.items()
            ],
        }

    def clip(self, cid: str) -> dict:
        said = self.said.get(cid)
        parts = said["parts"] or [{"t": said["text"]}] if said else self.drafts[cid]
        return {"id": cid, "parts": parts,
                "as_is": bool(said and said.get("as_is")), "state": said["state"] if said else "new",
                "spent": said.get("spent", 0) if said else 0, "rev": said.get("rev", 0) if said else 0}

    def save(self, cid: str, body: dict) -> dict:
        """Append one save. `rev` is the save it was made from: an older page left open on another
        device is refused rather than allowed to undo newer work."""
        text, state = body.get("text"), body.get("state")
        if not isinstance(text, str) or state not in STATES:
            raise ValueError("a save needs text and a state")
        with self.lock:
            rev = self.said.get(cid, {}).get("rev", 0)
            parts = body.get("parts")  # the text again, with the marks he has not settled yet
            row = {
                "id": cid, "text": " ".join(text.split()), "state": state, "as_is": body.get("as_is") is True,
                "spent": round(min(max(float(body.get("spent") or 0), 0), 36_000), 1), "rev": rev + 1,
                "at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
                "parts": parts if isinstance(parts, list) and all(isinstance(p, dict) for p in parts) else None,
            }
            if body.get("rev") != rev:
                append(self.home / "refused.log.jsonl", {**row, "rev": body.get("rev")})  # nothing he typed is lost
                raise Stale(rev)
            append(self.log, row)
            self.said[cid] = row
            self.export()
        return {"rev": row["rev"]}

    def export(self) -> None:
        """tune.jsonl, the half other work may read, kept current as he goes."""
        rows = references(self.home, self.clips.values(), self.said, "tune")
        write_jsonl(self.home / "tune.jsonl", rows)


class Stale(Exception):
    pass


def append(path: Path, row: dict) -> None:
    line = (json.dumps(row, ensure_ascii=False) + "\n").encode()
    fd = os.open(path, os.O_RDWR | os.O_CREAT | os.O_APPEND, 0o600)
    try:
        size = os.fstat(fd).st_size
        if size and os.pread(fd, 1, size - 1) != b"\n":  # a line cut short: do not join onto it
            line = b"\n" + line
        os.write(fd, line)
        os.fsync(fd)
    finally:
        os.close(fd)


def refusal(method: str, headers, port: int, hosts: set[str], owner: str | None) -> str | None:
    """Why a request may not be served, or None. Every route asks this first."""
    host = (headers.get("Host") or "").lower()
    local = {f"127.0.0.1:{port}", f"localhost:{port}"}
    if host in local:
        origins = {f"http://{h}" for h in local}
    elif host in hosts:
        origins = {f"https://{host}"}
        if not owner or (headers.get("Tailscale-User-Login") or "").lower() != owner.lower():
            return "not signed in as the owner"
    else:
        return "unknown host"
    origin = headers.get("Origin")
    if origin is not None and origin.lower() not in origins:
        return "another site's request"
    if method != "GET" and origin is None:
        return "a save without its origin"
    # a link from elsewhere may open the page itself; nothing else may be fetched from another site
    if headers.get("Sec-Fetch-Site") in ("cross-site", "same-site") and headers.get("Sec-Fetch-Mode") != "navigate":
        return "another site's request"
    return None


def byte_range(header: str | None, size: int) -> tuple[int, int] | None:
    """(first, last) for a single `bytes=` range, None to send it all. Safari plays nothing without it."""
    m = re.fullmatch(r"bytes=(\d*)-(\d*)", (header or "").strip())
    if not m or m.group(1) == m.group(2) == "":
        return None
    if m.group(1) == "":
        return max(0, size - int(m.group(2))), size - 1
    first = int(m.group(1))
    last = min(int(m.group(2) or size - 1), size - 1)
    if first > last:
        raise ValueError("range")
    return first, last


def handler(store: Store, port: int, hosts: set[str], owner: str | None) -> type[BaseHTTPRequestHandler]:
    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"
        server_version, sys_version = "own-voice", ""

        def log_message(self, format, *args) -> None:  # clip ids and times stay out of any log
            pass

        def answer(self, status: int, body: bytes, kind: str, **extra: str) -> None:
            self.send_response(status)
            self.send_header("Content-Type", kind)
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", "no-store")
            self.send_header("X-Content-Type-Options", "nosniff")
            self.send_header("Referrer-Policy", "no-referrer")
            self.send_header("Content-Security-Policy",
                             "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; "
                             "connect-src 'self'; media-src 'self' blob:; img-src data:; frame-ancestors 'none'; base-uri 'none'")
            for name, value in extra.items():
                self.send_header(name.replace("_", "-"), value)
            self.end_headers()
            self.wfile.write(body)

        def answer_json(self, status: int, body: dict) -> None:
            self.answer(status, json.dumps(body, ensure_ascii=False).encode(), "application/json; charset=utf-8")

        def allowed(self) -> bool:
            why = refusal(self.command, self.headers, port, hosts, owner)
            if why:
                self.close_connection = True  # a refused save's body is left unread
                self.answer_json(403, {"error": why})
            return why is None

        def do_GET(self) -> None:
            if not self.allowed():
                return
            path = urlsplit(self.path).path
            what, _, cid = path.lstrip("/").partition("/")
            if path == "/":
                self.answer(200, PAGE.read_bytes(), "text/html; charset=utf-8")
            elif path == "/clips":
                self.answer_json(200, store.overview())
            elif what == "clip" and cid in store.clips:
                self.answer_json(200, store.clip(cid))
            elif what == "audio" and cid in store.clips:
                self.audio(store.home / store.clips[cid]["path"])
            else:
                self.answer_json(404, {"error": "not found"})

        def audio(self, path: Path) -> None:
            data = path.read_bytes()
            try:
                part = byte_range(self.headers.get("Range"), len(data))
            except ValueError:
                self.answer(416, b"", "audio/wav", Content_Range=f"bytes */{len(data)}")
                return
            if part is None:
                self.answer(200, data, "audio/wav", Accept_Ranges="bytes")
            else:
                first, last = part
                self.answer(206, data[first : last + 1], "audio/wav", Accept_Ranges="bytes",
                            Content_Range=f"bytes {first}-{last}/{len(data)}")

        def do_POST(self) -> None:
            if not self.allowed():
                return
            what, _, cid = urlsplit(self.path).path.lstrip("/").partition("/")
            size = self.headers.get("Content-Length") or ""
            if what != "clip" or cid not in store.clips or not size.isdigit() or int(size) > MAX_BODY:
                self.close_connection = True
                self.answer_json(404, {"error": "not found"})
                return
            try:
                body = json.loads(self.rfile.read(int(size)))
                self.answer_json(200, store.save(cid, body if isinstance(body, dict) else {}))
            except Stale:
                self.answer_json(409, {"error": "newer", **store.clip(cid)})
            except (ValueError, TypeError) as error:
                self.answer_json(400, {"error": str(error)})

    return Handler


def main() -> None:
    p = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    p.add_argument("--port", type=int, default=8892)
    p.add_argument("--host", action="append", default=[], help="a `tailscale serve` name and port it also answers to")
    p.add_argument("--owner", help="the Tailscale login allowed through --host")
    a = p.parse_args()
    if a.host and not a.owner:
        p.error("--host needs --owner, or anyone on the tailnet could read his dictations")
    store = Store(HOME)
    server = ThreadingHTTPServer(("127.0.0.1", a.port), handler(store, a.port, {h.lower() for h in a.host}, a.owner))
    print(f"{len(store.clips)} clips, {len(store.said)} started: http://127.0.0.1:{a.port}", flush=True)
    server.serve_forever()


if __name__ == "__main__":
    main()
