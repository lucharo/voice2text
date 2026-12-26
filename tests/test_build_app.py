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


if __name__ == "__main__":
    unittest.main()
