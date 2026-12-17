"""An https address for NoteWebhookUITests: prints what v2t posts, one JSON line each.

    python3 note_server.py <cert.pem> <key.pem> [port]

/notes answers 200, /once-503 fails the first time, /slow takes 8 s and refuses a note it has, /moved redirects to /notes.
"""
import json
import ssl
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

failed = set()
slow = set()


class Handler(BaseHTTPRequestHandler):
    def answer(self, status, **headers):
        self.send_response(status)
        for name, value in headers.items():
            self.send_header(name, value)
        self.send_header("Content-Length", "0")
        self.end_headers()

    def note(self, status):
        body = self.rfile.read(int(self.headers.get("Content-Length", 0))).decode()
        print(json.dumps({"at": time.strftime("%H:%M:%S"), "method": self.command, "path": self.path, "status": status,
                          "authorization": self.headers.get("Authorization"), "body": body}), flush=True)
        return json.loads(body) if body else {}

    def do_GET(self):
        self.note(200)
        self.answer(200)

    def do_POST(self):
        status = 200
        if self.path == "/moved":
            status = 302
        elif self.path == "/once-503" and self.path not in failed:
            failed.add(self.path)
            status = 503
        note = self.note(status)
        if self.path == "/slow":
            if note["id"] in slow:
                status = 409
            slow.add(note["id"])
            time.sleep(8)
        self.answer(status, **({"Location": "/notes"} if status == 302 else {}))

    def log_message(self, *args):
        pass


port = int(sys.argv[3]) if len(sys.argv) > 3 else 8443
server = ThreadingHTTPServer(("127.0.0.1", port), Handler)
context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
context.load_cert_chain(sys.argv[1], sys.argv[2])
server.socket = context.wrap_socket(server.socket, server_side=True)
server.serve_forever()
