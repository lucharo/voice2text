"""Builds Voice2Text.app with its engine in it, and the PyPI package that holds the same engine.

    python3 scripts/build_app.py app build/Voice2Text.app
    python3 scripts/build_app.py wheel build/Voice2Text.app dist

It needs Xcode 26 and nothing from PyPI. `app` signs with the best identity in the keychain unless given one; the release
script (release-macos.sh) gives it the Developer ID one and the provisioning profile that lets the app use iCloud.
"""

from __future__ import annotations

import argparse
import base64
import hashlib
import platform
import plistlib
import re
import shutil
import subprocess
import tempfile
import tomllib
import zipfile
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
NATIVE = REPO / "v2t" / "native"
MLX = REPO / "engine" / "mlx"
BUNDLE_ID = "com.lucharo.voice2text"
# the iPhone app's iCloud container (ios/project.yml), where the dictionary syncs (#190)
ICLOUD_CONTAINER = "iCloud.es.luischav.v2t"
MINIMUM_MACOS = "14.0"  # also the target, which makes swiftc refuse newer APIs
MICROPHONE = "Voice2Text uses the microphone for fully local transcription."
FRAMEWORKS = [
    flag for name in ("AppKit", "AVFoundation", "ApplicationServices", "Carbon", "CloudKit", "CoreAudio", "Security", "ServiceManagement", "SwiftUI")
    for flag in ("-framework", name)
]


def version() -> str:
    return tomllib.loads((REPO / "pyproject.toml").read_text())["project"]["version"]


def identities_listed() -> str:
    return subprocess.run(["security", "find-identity", "-v", "-p", "codesigning"], capture_output=True, text=True, check=True).stdout


def signing_identity() -> str:
    """Prefer a Developer ID identity (runs on any Mac), then a local development one."""
    identities = re.findall(r'"([^"]+)"', identities_listed())
    for prefix in ("Developer ID Application:", "Apple Development:"):
        for identity in identities:
            if identity.startswith(prefix):
                return identity
    return "-"


def signing_flags(identity: str) -> list[str]:
    """Hardened runtime always (the audio-input entitlement is passed separately);
    a secure timestamp when the signature is Developer ID."""
    flags = ["--options", "runtime"]
    if identity.startswith("Developer ID Application:"):
        flags.append("--timestamp")
    return flags


def provisioning_profile(path: Path) -> dict:
    """A provisioning profile's contents, out of its signed envelope."""
    decoded = subprocess.run(["security", "cms", "-D", "-i", str(path)], capture_output=True, check=True)
    return plistlib.loads(decoded.stdout)


def resolve_identity(identity: str) -> dict[str, str]:
    """The keychain's code-signing certificates `identity` names, by name or by SHA-1
    hash, as `security find-identity` lists them: SHA-1 to name."""
    return {
        sha: name for sha, name in re.findall(r'\)\s+([0-9A-F]{40})\s+"([^"]+)"', identities_listed())
        if identity.upper() == sha or identity == name
    }


def icloud_entitlements(profile: dict, identity: str) -> dict:
    """The entitlements that let the app use the dictionary's iCloud container, as
    `profile` (a decoded provisioning profile for BUNDLE_ID) grants them. CloudKit is a
    restricted entitlement: macOS ends the process at launch unless the provisioning
    profile embedded in the bundle allows each one. A Developer ID build uses iCloud's
    production environment, any other its development one."""
    granted = profile.get("Entitlements", {})
    team = granted.get("com.apple.developer.team-identifier")
    app_id = granted.get("com.apple.application-identifier")
    if not team or app_id != f"{team}.{BUNDLE_ID}":
        raise SystemExit(f"the provisioning profile is for {app_id}, not {BUNDLE_ID}")
    listed = {hashlib.sha1(der).hexdigest().upper() for der in profile.get("DeveloperCertificates", [])}
    signing = {sha: name for sha, name in resolve_identity(identity).items() if sha in listed}
    if not signing:
        raise SystemExit(f"the provisioning profile does not list the certificate of {identity!r}")
    if ICLOUD_CONTAINER not in granted.get("com.apple.developer.icloud-container-identifiers", []):
        raise SystemExit(f"the provisioning profile does not grant the iCloud container {ICLOUD_CONTAINER}")
    services = granted.get("com.apple.developer.icloud-services", [])
    if services != "*" and "CloudKit" not in services:
        raise SystemExit("the provisioning profile does not grant CloudKit")
    # from the certificate's name, so an identity given as its hash gets the same environment
    developer_id = any(name.startswith("Developer ID Application:") for name in signing.values())
    environment = "Production" if developer_id else "Development"
    allowed = granted.get("com.apple.developer.icloud-container-environment", [])
    if environment not in ([allowed] if isinstance(allowed, str) else allowed):
        raise SystemExit(f"the provisioning profile does not allow iCloud's {environment} environment")
    return {
        "com.apple.application-identifier": app_id,
        "com.apple.developer.team-identifier": team,
        "com.apple.developer.icloud-container-identifiers": [ICLOUD_CONTAINER],
        "com.apple.developer.icloud-services": ["CloudKit"],
        "com.apple.developer.icloud-container-environment": environment,
    }


def info(name: str, identifier: str) -> dict:
    return {
        "CFBundleDevelopmentRegion": "en",
        "CFBundleExecutable": name,
        "CFBundleIdentifier": identifier,
        "CFBundleInfoDictionaryVersion": "6.0",
        "CFBundleName": name,
        "CFBundlePackageType": "APPL",
        "CFBundleShortVersionString": version(),
        "CFBundleVersion": "1",
        "LSMinimumSystemVersion": MINIMUM_MACOS,
        "LSUIElement": True,
        # the user's Ollama may be on another computer, which has no certificate; v2t's own downloads all name https
        "NSAppTransportSecurity": {"NSAllowsArbitraryLoads": True},
        "NSMicrophoneUsageDescription": MICROPHONE,
    }


def build_engine() -> Path:
    """The folder with `v2t` and the resources it needs. xcodebuild, as only that compiles MLX's Metal shaders."""
    subprocess.run(
        ["xcodebuild", "build", "-scheme", "v2t", "-configuration", "Release", "-destination", "platform=macOS",
         "-derivedDataPath", ".build/xcode", "-skipMacroValidation", "-quiet"],
        cwd=MLX, check=True,
    )
    return MLX / ".build/xcode/Build/Products/Release"


def build(bundle: Path, *, engine: Path, identity: str | None = None, profile: Path | None = None) -> Path:
    """Puts the app at `bundle`. Anything already there is replaced only once the new one has compiled and signed.
    Without `profile` the app runs with iCloud sync unavailable."""
    bundle.parent.mkdir(parents=True, exist_ok=True)
    # Staged next to the destination so the final move is a rename.
    with tempfile.TemporaryDirectory(dir=bundle.parent) as temporary:
        staged = _build(Path(temporary) / bundle.name, engine, identity or signing_identity(), profile)
        if bundle.exists():
            shutil.rmtree(bundle)
        shutil.move(staged, bundle)
    return bundle


def _build(bundle: Path, engine: Path, identity: str, profile: Path | None) -> Path:
    contents = bundle / "Contents"
    programs, resources = contents / "MacOS", contents / "Resources"
    programs.mkdir(parents=True)
    resources.mkdir()
    its = info("Voice2Text", BUNDLE_ID) | {"CFBundleIconFile": "AppIcon", "NSPrincipalClass": "NSApplication"}
    (contents / "Info.plist").write_bytes(plistlib.dumps(its))
    shutil.copyfile(NATIVE / "AppIcon.icns", resources / "AppIcon.icns")
    # every .swift file is one module: the menu, the window, and the dictionary's sync, whose dictionary/ the iPhone app has too
    sources = [*sorted(NATIVE.glob("*.swift")), *sorted((NATIVE / "dictionary").glob("*.swift"))]
    subprocess.run(
        ["xcrun", "swiftc", "-parse-as-library", "-target", f"{platform.machine()}-apple-macos{MINIMUM_MACOS}",
         *map(str, sources), "-o", str(programs / "Voice2Text"), *FRAMEWORKS],
        check=True,
    )
    shutil.copy2(engine / "v2t", programs / "v2t")
    for folder in engine.glob("*.bundle"):
        shutil.copytree(folder, resources / folder.name)
    shutil.copytree(REPO / "v2t" / "skills", resources / "skills")

    entitlements = NATIVE / "Voice2Text.entitlements.plist"

    def sign(path: Path, entitlements: Path) -> None:
        subprocess.run(
            ["codesign", "--force", *signing_flags(identity), "--entitlements", str(entitlements), "--sign", identity, str(path)],
            check=True,
        )

    sign(programs / "v2t", entitlements)  # without the profile's entitlements, which macOS grants the app alone
    if profile is not None:
        granted = icloud_entitlements(provisioning_profile(profile), identity)
        shutil.copyfile(profile, contents / "embedded.provisionprofile")
        its_own = bundle.parent / "entitlements.plist"
        its_own.write_bytes(plistlib.dumps(plistlib.loads(entitlements.read_bytes()) | granted))
        entitlements = its_own
    sign(bundle, entitlements)
    return bundle


def wheel(app: Path, folder: Path) -> Path:
    """The engine of a built `app` as the PyPI package, for `uv tool install voice2text` and for updating from 0.9.1 and older,
    which ask PyPI. Its tag and its missing source package keep a Mac older than macOS 14 on 0.9.1."""
    contents = app / "Contents"
    its = plistlib.loads((contents / "Info.plist").read_bytes())
    number, tag = its["CFBundleShortVersionString"], f"py3-none-macosx_{MINIMUM_MACOS.replace('.', '_')}_arm64"
    engine, meta = "v2t/Engine.app/Contents", f"voice2text-{number}.dist-info"
    files = {f"v2t/{path.name}": path.read_bytes() for path in sorted((REPO / "pypi").glob("*.py"))}
    files[f"{engine}/Info.plist"] = plistlib.dumps(info("v2t", f"{BUNDLE_ID}.engine"))
    files[f"{engine}/MacOS/v2t"] = (contents / "MacOS/v2t").read_bytes()
    for path in sorted((contents / "Resources").rglob("*")):
        if path.is_symlink():
            raise SystemExit(f"a wheel holds no links: {path}")
        if path.is_file() and path.name != "AppIcon.icns":
            files[f"{engine}/{path.relative_to(contents)}"] = path.read_bytes()
    files |= {
        f"{meta}/METADATA": "\n".join([
            "Metadata-Version: 2.4", "Name: voice2text", f"Version: {number}", "Summary: Local push-to-talk dictation for the Mac",
            "License-Expression: GPL-2.0-only", "License-File: LICENSE", "Requires-Python: >=3.11",
            "Project-URL: Homepage, https://v2t.luischav.es", "Project-URL: Source, https://github.com/lucharo/voice2text",
            "Description-Content-Type: text/markdown", "", (REPO / "pypi" / "README.md").read_text(),
        ]).encode(),
        f"{meta}/WHEEL": f"Wheel-Version: 1.0\nGenerator: build_app.py\nRoot-Is-Purelib: false\nTag: {tag}\n".encode(),
        f"{meta}/entry_points.txt": b"[console_scripts]\nv2t = v2t.__main__:main\n",
        f"{meta}/licenses/LICENSE": (REPO / "LICENSE").read_bytes(),
    }

    def digest(data: bytes) -> str:
        return base64.urlsafe_b64encode(hashlib.sha256(data).digest()).rstrip(b"=").decode()

    record = "".join(f"{name},sha256={digest(data)},{len(data)}\n" for name, data in files.items())
    files[f"{meta}/RECORD"] = f"{record}{meta}/RECORD,,\n".encode()
    folder.mkdir(parents=True, exist_ok=True)
    made = folder / f"voice2text-{number}-{tag}.whl"
    with zipfile.ZipFile(made, "w", zipfile.ZIP_DEFLATED, compresslevel=9) as archive:
        for name, data in files.items():
            entry = zipfile.ZipInfo(name, (1980, 1, 1, 0, 0, 0))
            entry.compress_type = zipfile.ZIP_DEFLATED
            entry.external_attr = (0o100755 if name.endswith("/MacOS/v2t") else 0o100644) << 16
            archive.writestr(entry, data)
    return made


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True)
    app = commands.add_parser("app", help="build the app")
    app.add_argument("bundle", type=Path, help="where to put it, a .app path")
    app.add_argument("--engine", type=Path, help="a folder with v2t and its .bundle folders, instead of building them")
    app.add_argument("--identity", help="codesign identity (default: the best one in the keychain)")
    app.add_argument("--provisioning-profile", type=Path, help="one that grants iCloud, so that the dictionary syncs with the iPhone")
    package = commands.add_parser("wheel", help="make the PyPI package from a built app")
    package.add_argument("bundle", type=Path)
    package.add_argument("folder", type=Path)
    given = parser.parse_args()
    if given.command == "wheel":
        print(wheel(given.bundle, given.folder))
    elif given.bundle.suffix != ".app":
        parser.error(f"{given.bundle} is not a .app path")
    else:
        print(build(given.bundle, engine=given.engine or build_engine(), identity=given.identity, profile=given.provisioning_profile))


if __name__ == "__main__":
    main()
