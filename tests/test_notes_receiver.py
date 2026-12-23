"""The v2t-notes-receiver skill's receiver: what v2t's Send notes posts is kept once, and only with the key."""

import http.client
import importlib.util
import io
import json
import tempfile
import threading
import unittest
from contextlib import redirect_stdout
from pathlib import Path

SCRIPT = (
    Path(__file__).parents[1]
    / "v2t"
    / "skills"
    / "v2t-notes-receiver"
    / "scripts"
    / "receive_notes.py"
)
spec = importlib.util.spec_from_file_location("receive_notes", SCRIPT)
assert spec and spec.loader
receive_notes = importlib.util.module_from_spec(spec)
spec.loader.exec_module(receive_notes)

NOTE_ID = "6F9619FF-8B86-4D01-B42D-00CF4FC964FF"


class NotesReceiverTests(unittest.TestCase):
    def setUp(self):
        tempdir = tempfile.TemporaryDirectory()
        self.addCleanup(tempdir.cleanup)
        self.folder = Path(tempdir.name) / "notes"
        self.key = receive_notes.key_of(self.folder)
        self.server = receive_notes.Server(0, self.key, self.folder)
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        self.addCleanup(self.server.server_close)
        self.addCleanup(self.server.shutdown)
        self.out = io.StringIO()
        quiet = redirect_stdout(self.out)
        quiet.__enter__()
        self.addCleanup(quiet.__exit__, None, None, None)

    def post(self, key=None, **changes):
        note = {
            "id": NOTE_ID,
            "date": "2026-12-17T08:13:09Z",
            "text": "Ask Sam about é 你好.",
            **changes,
        }
        link = http.client.HTTPConnection(*self.server.server_address, timeout=5)
        try:
            link.request(
                "POST",
                "/v2t/" + (self.key if key is None else key),
                json.dumps(note).encode(),
                {"Content-Type": "application/json"},
            )
            return link.getresponse().status
        finally:
            link.close()

    def kept(self):
        return sorted(p.name for p in self.folder.glob("*.json"))

    def test_a_note_is_kept_once_as_a_file(self):
        self.assertEqual([self.post(), self.post()], [200, 200])
        (name,) = self.kept()
        self.assertEqual(name, f"2026-12-17T081309Z-{NOTE_ID.lower()}.json")
        saved = json.loads((self.folder / name).read_text())
        self.assertEqual(saved["text"], "Ask Sam about é 你好.")

    def test_a_resend_overlapping_the_first_delivery_is_kept_once(self):
        write = receive_notes.write_private
        both_writing = threading.Barrier(2, timeout=0.5)

        def slow_write(path, text):
            write(path, text)
            try:  # hold both deliveries between the check and the rename
                both_writing.wait()
            except threading.BrokenBarrierError:
                pass

        receive_notes.write_private = slow_write
        self.addCleanup(setattr, receive_notes, "write_private", write)
        got = []
        deliveries = [
            threading.Thread(target=lambda: got.append(self.post())) for _ in range(2)
        ]
        for d in deliveries:
            d.start()
        for d in deliveries:
            d.join()
        self.assertEqual(got, [200, 200])
        self.assertEqual(len(self.kept()), 1)

    def test_a_test_note_is_answered_and_not_kept(self):
        self.assertEqual(self.post(test=True), 200)
        self.assertEqual(self.kept(), [])

    def test_a_wrong_key_or_shape_is_refused_and_the_key_never_logged(self):
        cases = {
            "wrong key": (401, {"key": "x" * 43}),
            "no key": (401, {"key": ""}),
            "a key cut short": (401, {"key": self.key[:-1]}),
            "an id that is a path": (400, {"id": "../../etc/passwd"}),
            "a date without a zone": (400, {"date": "2026-12-17T08:13:09"}),
            "no text": (400, {"text": None}),
        }
        got = {name: self.post(**how) for name, (_, how) in cases.items()}
        self.assertEqual(got, {name: status for name, (status, _) in cases.items()})
        self.assertEqual(self.kept(), [])
        self.assertIn("wrong key", self.out.getvalue())
        self.assertNotIn(self.key, self.out.getvalue())

    def test_the_key_is_made_once_and_private(self):
        self.assertEqual(receive_notes.key_of(self.folder), self.key)
        self.assertGreaterEqual(len(self.key), 40)
        self.assertEqual((self.folder / ".key").stat().st_mode & 0o777, 0o600)
        self.assertEqual(self.folder.stat().st_mode & 0o777, 0o700)

    def test_notes_are_this_users_only(self):
        self.assertEqual(self.post(), 200)
        (name,) = self.kept()
        self.assertEqual((self.folder / name).stat().st_mode & 0o777, 0o600)

    def test_an_empty_or_cut_key_stops_the_receiver(self):
        for text in ("", "\n", "short"):
            (self.folder / ".key").write_text(text)
            with self.assertRaises(SystemExit):
                receive_notes.key_of(self.folder)

    def test_the_setup_link_opens_v2t_with_the_link_inside(self):
        link, setup = receive_notes.links(
            "https://mac.example.ts.net/", "k3y"
        ).splitlines()
        self.assertEqual(link, "https://mac.example.ts.net/v2t/k3y")
        self.assertEqual(
            setup, "v2t://send-notes?link=https%3A%2F%2Fmac.example.ts.net%2Fv2t%2Fk3y"
        )
        with self.assertRaises(SystemExit):
            receive_notes.links("http://mac.example", "k3y")


if __name__ == "__main__":
    unittest.main()
