"""Tests for scripts/build_app.py, with stand-ins for Xcode's and macOS's tools, and for the PyPI package it makes."""

from __future__ import annotations

import hashlib
import os
import plistlib
import subprocess
import sys
import tempfile
import tomllib
import unittest
import zipfile
from pathlib import Path
from unittest import mock

REPO = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(REPO / "scripts"))

import build_app  # noqa: E402

VERSION = tomllib.loads((REPO / "pyproject.toml").read_text())["project"]["version"]
MICROPHONE = {"com.apple.security.device.audio-input": True}
IDENTITY = "Developer ID Application: Someone (TEAMID)"
CERTIFICATE = b"developer id certificate"
PROFILE = {
    "com.apple.application-identifier": "TEAMID.com.lucharo.voice2text",
    "com.apple.developer.team-identifier": "TEAMID",
    "com.apple.developer.icloud-container-identifiers": ["iCloud.es.luischav.v2t"],
    "com.apple.developer.icloud-services": "*",
    "com.apple.developer.icloud-container-environment": ["Production"],
    "keychain-access-groups": ["TEAMID.*"],
}
ICLOUD = {
    "com.apple.application-identifier": "TEAMID.com.lucharo.voice2text",
    "com.apple.developer.team-identifier": "TEAMID",
    "com.apple.developer.icloud-container-identifiers": ["iCloud.es.luischav.v2t"],
    "com.apple.developer.icloud-services": ["CloudKit"],
    "com.apple.developer.icloud-container-environment": "Production",
}


def write(path: Path, text: str = "", mode: int = 0o644) -> Path:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text)
    path.chmod(mode)
    return path


class BuildAppTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.folder = Path(folder.name)
        self.app = self.folder / "out" / "Voice2Text.app"
        self.engine = self.folder / "engine"
        write(self.engine / "v2t", "engine", 0o755)
        write(self.engine / "mlx.bundle" / "Contents" / "default.metallib", "shaders")
        write(self.engine / "v2t.swiftmodule" / "arm64.swiftdoc")

    def build(self, *, identity: str | None = IDENTITY, granted: dict | None = None, certificates=(CERTIFICATE,), listed: str | None = None):
        """Builds the app and returns what was signed, in order: the path in the app, the command and the entitlements."""
        profile, signed = None, []
        if granted is not None:
            profile = write(self.folder / "Voice2Text.provisionprofile", "signed profile")
        sha = hashlib.sha1(CERTIFICATE).hexdigest().upper()

        def run(command, **_):
            if command[0] == "xcrun":
                write(Path(command[command.index("-o") + 1]), "menu", 0o755)
            elif command[:2] == ["security", "find-identity"]:
                return mock.Mock(stdout=listed or f'  1) {sha} "{IDENTITY}"\n')
            elif command[0] == "security":
                self.assertEqual(command, ["security", "cms", "-D", "-i", str(profile)])
                return mock.Mock(stdout=plistlib.dumps({"Entitlements": granted, "DeveloperCertificates": list(certificates)}))
            else:
                at = command.index("--entitlements")
                entitlements = plistlib.loads(Path(command[at + 1]).read_bytes())
                signed.append((Path(command[-1]).name, command[:at] + command[at + 2 : -1], entitlements))
                self.assertNotEqual(command[-1], str(self.app))  # staged, moved once signed
            return mock.Mock(stdout="")

        with mock.patch.object(build_app.subprocess, "run", side_effect=run):
            self.assertEqual(build_app.build(self.app, engine=self.engine, identity=identity, profile=profile), self.app)
        return signed

    def held(self) -> set[str]:
        contents = self.app / "Contents"
        return {str(path.relative_to(contents)) for path in contents.rglob("*") if path.is_file()}

    def test_the_app_holds_the_menu_the_engine_and_its_skills(self):
        signed = self.build()

        skills = {f"Resources/skills/{path.relative_to(REPO / 'v2t/skills')}" for path in (REPO / "v2t/skills").rglob("*") if path.is_file()}
        self.assertEqual(self.held() - skills, {
            "Info.plist", "MacOS/Voice2Text", "MacOS/v2t", "Resources/AppIcon.icns", "Resources/mlx.bundle/Contents/default.metallib",
        })
        self.assertIn("Resources/skills/v2t-transcribe/SKILL.md", self.held())
        self.assertTrue(os.access(self.app / "Contents/MacOS/v2t", os.X_OK))
        self.assertEqual(plistlib.loads((self.app / "Contents/Info.plist").read_bytes()), {
            "CFBundleDevelopmentRegion": "en",
            "CFBundleExecutable": "Voice2Text",
            "CFBundleIconFile": "AppIcon",
            "CFBundleIdentifier": "com.lucharo.voice2text",
            "CFBundleInfoDictionaryVersion": "6.0",
            "CFBundleName": "Voice2Text",
            "CFBundlePackageType": "APPL",
            "CFBundleShortVersionString": VERSION,
            "CFBundleVersion": "1",
            "LSMinimumSystemVersion": "14.0",
            "LSUIElement": True,
            "NSAppTransportSecurity": {"NSAllowsArbitraryLoads": True},
            "NSMicrophoneUsageDescription": "Voice2Text uses the microphone for fully local transcription.",
            "NSPrincipalClass": "NSApplication",
        })
        sign = ["codesign", "--force", "--options", "runtime", "--timestamp", "--sign", IDENTITY]
        self.assertEqual(signed, [("v2t", sign, MICROPHONE), ("Voice2Text.app", sign, MICROPHONE)])

    def test_a_profile_is_embedded_and_gives_the_app_alone_icloud(self):
        # by its name, or by its hash
        for identity in [IDENTITY, hashlib.sha1(CERTIFICATE).hexdigest()]:
            signed = self.build(identity=identity, granted=PROFILE)

            self.assertEqual((self.app / "Contents/embedded.provisionprofile").read_text(), "signed profile")
            # the engine is signed first, as signing the app seals it
            self.assertEqual([(name, entitlements) for name, _, entitlements in signed], [("v2t", MICROPHONE), ("Voice2Text.app", MICROPHONE | ICLOUD)])

    def test_a_profile_that_does_not_fit_is_refused(self):
        cases = {
            "not com.lucharo.voice2text": {"com.apple.application-identifier": "TEAMID.com.other"},
            "does not list the certificate": {},
            "container": {"com.apple.developer.icloud-container-identifiers": ["iCloud.other"]},
            "CloudKit": {"com.apple.developer.icloud-services": ["CloudDocuments"]},
            "Production": {"com.apple.developer.icloud-container-environment": ["Development"]},
        }
        for message, change in cases.items():
            certificates = [CERTIFICATE] if change else [b"another certificate"]
            with self.subTest(message), self.assertRaisesRegex(SystemExit, message):
                self.build(granted=PROFILE | change, certificates=certificates)
            self.assertFalse(self.app.exists())

    def test_a_failed_build_leaves_the_app_that_was_there(self):
        write(self.app / "Contents" / "marker", "previous build")
        failed = subprocess.CalledProcessError(1, "xcrun")
        with mock.patch.object(build_app.subprocess, "run", side_effect=failed), self.assertRaises(subprocess.CalledProcessError):
            build_app.build(self.app, engine=self.engine, identity="-")

        self.assertEqual(self.held(), {"marker"})
        self.assertEqual([path.name for path in self.app.parent.iterdir()], ["Voice2Text.app"])

    def test_it_signs_with_a_developer_id_then_a_development_identity_then_none(self):
        development, distribution = "Apple Development: Someone (TEAMID)", "Apple Distribution: Someone (TEAMID)"
        for names, wanted, flags in [
            ([development, IDENTITY], IDENTITY, ["--timestamp"]), ([distribution, development], development, []), ([distribution], "-", []),
        ]:
            signed = self.build(identity=None, listed="".join(f'  1) ABC "{name}"\n' for name in names))
            self.assertEqual(signed[0][1], ["codesign", "--force", "--options", "runtime", *flags, "--sign", wanted])

    def test_the_package_holds_the_engine_as_the_app_has_it(self):
        self.build()
        made = build_app.wheel(self.app, self.folder / "dist")

        self.assertEqual(made.name, f"voice2text-{VERSION}-py3-none-macosx_14_0_arm64.whl")
        with zipfile.ZipFile(made) as archive:
            names, contents = set(archive.namelist()), "v2t/Engine.app/Contents"
            meta = f"voice2text-{VERSION}.dist-info"
            self.assertEqual({name for name in names if "/skills/" not in name}, {
                "v2t/__init__.py", "v2t/__main__.py", f"{contents}/Info.plist", f"{contents}/MacOS/v2t",
                f"{contents}/Resources/mlx.bundle/Contents/default.metallib",
                *(f"{meta}/{name}" for name in ["METADATA", "WHEEL", "RECORD", "entry_points.txt", "licenses/LICENSE"]),
            })
            self.assertIn(b"Requires-Python: >=3.11\n", archive.read(f"{meta}/METADATA"))
            self.assertIn(f"{contents}/Resources/skills/v2t-transcribe/SKILL.md", names)
            self.assertEqual(archive.getinfo(f"{contents}/MacOS/v2t").external_attr >> 16, 0o100755)
            its = plistlib.loads(archive.read(f"{contents}/Info.plist"))
            self.assertEqual((its["CFBundleShortVersionString"], its["NSAppTransportSecurity"]), (VERSION, {"NSAllowsArbitraryLoads": True}))
            record = [line.split(",")[0] for line in archive.read(f"{meta}/RECORD").decode().splitlines()]
            self.assertEqual(sorted(record), sorted(names))


class PackageTests(unittest.TestCase):
    """`python -m v2t`, as uv installs it, beside apps in another home folder."""

    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.home = Path(folder.name) / "home"
        self.package = Path(folder.name) / "v2t"
        for name in ["__init__.py", "__main__.py"]:
            write(self.package / name, (REPO / "pypi" / name).read_text())
        self.hold(self.package / "Engine.app", "0.10.0")

    def hold(self, app: Path, version: str, *, engine: bool = True) -> None:
        (app / "Contents").mkdir(parents=True, exist_ok=True)
        (app / "Contents/Info.plist").write_bytes(plistlib.dumps({"CFBundleShortVersionString": version}))
        if engine:
            write(app / "Contents/MacOS/v2t", f'#!/bin/sh\necho {app.name} {version} "$@"\n', 0o755)

    def runs(self) -> str:
        app = self.home / "Applications" / "Voice2Text.app"
        code = f"import sys, pathlib, v2t.__main__ as it; it.APPS = [pathlib.Path({str(app)!r})]; sys.argv[1:] = ['transcribe', 'a b.wav']; it.main()"
        return subprocess.run([sys.executable, "-c", code], cwd=self.package.parent, capture_output=True, text=True, check=True).stdout.strip()

    def test_the_newer_of_the_package_and_the_app_runs(self):
        app = self.home / "Applications" / "Voice2Text.app"
        self.assertEqual(self.runs(), "Engine.app 0.10.0 transcribe a b.wav")
        self.hold(app, "0.11.0", engine=False)
        self.assertEqual(self.runs(), "Engine.app 0.10.0 transcribe a b.wav", "an app without an engine")
        for version, wanted in [("0.9.1", "Engine.app 0.10.0"), ("0.10.0", "Voice2Text.app 0.10.0"), ("0.11.0", "Voice2Text.app 0.11.0"), ("dev", "Engine.app 0.10.0")]:
            self.hold(app, version)
            self.assertEqual(self.runs(), f"{wanted} transcribe a b.wav")


# Speak the same multipart protocol as ServeCommand.swift, with no model or audio device.
SERVER = r'''
import json, signal, sys
from email.parser import BytesParser
from email.policy import default
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path

with open("starts", "a") as log:
    print(json.dumps(sys.argv[1:]), file=log)
if "unknown" in sys.argv:
    sys.exit("Error: v2t has no speech model unknown. It has cohere-nano.\nUsage: v2t serve [<options>]\n  See 'v2t serve --help'.")

def stop(*_):
    Path("stopped").touch()
    sys.exit()

class Handler(BaseHTTPRequestHandler):
    def do_POST(self):
        assert self.path == "/v1/audio/transcriptions"
        assert self.headers["Host"] == "127.0.0.1:" + str(self.server.server_port)
        body = self.rfile.read(int(self.headers["Content-Length"]))
        message = BytesParser(policy=default).parsebytes(("Content-Type: " + self.headers["Content-Type"] + "\r\n\r\n").encode() + body)
        parts = {part.get_param("name", header="content-disposition"): part for part in message.iter_parts()}
        data = parts["file"].get_payload(decode=True)
        clean = parts["cleanup"].get_payload()
        if data == b"bad":
            self.send_response(400)
            reply = {"error": {"message": "could not decode the audio"}}
        else:
            self.send_response(200)
            reply = {"text": f'{parts["file"].get_filename()} {data.hex()} {clean}'}
        self.end_headers()
        self.wfile.write(json.dumps(reply).encode())

signal.signal(signal.SIGTERM, stop)
with HTTPServer(("127.0.0.1", 0), Handler) as server:
    print("v2t serve · loading speech · http://127.0.0.1:1/v1", file=sys.stderr)
    if "stall" in sys.argv:
        signal.pause()
    print(f"v2t serve · speech ready · http://127.0.0.1:{server.server_port}/v1", file=sys.stderr)
    server.serve_forever()
'''


class PythonClientTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        for name in ["__init__.py", "__main__.py"]:
            write(self.root / "v2t" / name, (REPO / "pypi" / name).read_text())
        self.program = write(self.root / "v2t/Engine.app/Contents/MacOS/v2t", f"#!{sys.executable}\n" + SERVER, 0o755)
        (self.root / "one.wav").write_bytes(b"\x00\xff")
        write(self.root / "two.m4a", "two")

    def run_client(self, code: str) -> str:
        # Only the stand-in may run, even on a Mac with Voice2Text installed.
        imports = "import v2t, v2t.__main__; v2t.__main__.APPS = []\nfrom v2t import Engine, EngineError, transcribe\n"
        result = subprocess.run([sys.executable, "-c", imports + code], cwd=self.root, timeout=15,
                                env={"HOME": str(self.root), "PATH": str(self.root), "PYTHONUTF8": "1"}, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        return result.stdout

    def test_one_file_stops_the_server(self):
        result = self.run_client('print(transcribe("one.wav", model="cohere-nano"))')
        self.assertEqual(result, "one.wav 00ff false\n")
        self.assertEqual((self.root / "starts").read_text(), '["serve", "--port", "0", "--model", "cohere-nano"]\n')
        self.assertTrue((self.root / "stopped").exists())

    def test_reuses_one_engine_and_cleans_only_when_asked(self):
        result = self.run_client('from pathlib import Path\nwith Engine() as engine:\n'
                                 '    print(engine.transcribe(Path("one.wav")))\n    print(engine.transcribe("two.m4a", clean=True))')
        self.assertEqual(result, "one.wav 00ff false\ntwo.m4a 74776f true\n")
        self.assertEqual((self.root / "starts").read_text(), '["serve", "--port", "0"]\n')
        self.assertTrue((self.root / "stopped").exists())

    def test_an_open_engine_stops_at_interpreter_exit(self):
        self.run_client('engine = Engine()')
        self.assertTrue((self.root / "stopped").exists())

    def test_startup_error_uses_the_engines_words(self):
        result = self.run_client('try: Engine(model="unknown")\nexcept EngineError as error: print(error)')
        self.assertIn("v2t has no speech model unknown. It has cohere-nano.", result)

    def test_a_server_that_never_gets_ready_is_stopped(self):
        result = self.run_client('v2t._START_TIMEOUT = 2\ntry: Engine(model="stall")\nexcept EngineError as error: print(error)')
        self.assertIn("timed out", result)
        self.assertTrue((self.root / "stopped").exists())

    def test_request_error_uses_the_engines_words_and_stops_the_server(self):
        write(self.root / "broken.mp3", "bad")
        result = self.run_client('try: transcribe("broken.mp3")\nexcept EngineError as error: print(error)')
        self.assertEqual(result, "could not decode the audio\n")
        self.assertTrue((self.root / "stopped").exists())

    def test_file_errors_use_the_same_exception(self):
        result = self.run_client('try: transcribe("absent.wav")\nexcept EngineError as error: print(error)')
        self.assertIn("absent.wav", result)

    def test_a_missing_engine_does_not_leak_a_lookup_error(self):
        self.program.chmod(0o644)
        result = self.run_client('try: Engine()\nexcept EngineError as error: print(error)')
        self.assertIn("not installed", result)


if __name__ == "__main__":
    unittest.main()
