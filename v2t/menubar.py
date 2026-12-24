"""Build and launch the optional one-file macOS menu-bar app.

Two ways the bundle reaches a Mac. `v2t menubar install` compiles it on this Mac
into ~/Applications with this user's paths baked into Info.plist. `v2t menubar
build DIR` compiles a bundle for other Macs (the release script signs it with
Developer ID and notarises it): nothing user-specific is baked, and the Swift
shell falls back to ~/.v2t and the `uv tool` interpreter at launch.
"""

from __future__ import annotations

import fcntl
import hashlib
import os
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
from importlib.resources import as_file, files
from pathlib import Path

from . import __version__, config

APP_NAME = "Voice2Text.app"
BUNDLE_ID = "com.lucharo.voice2text"
# the iPhone app's iCloud container (ios/project.yml), where the dictionary syncs (#190)
ICLOUD_CONTAINER = "iCloud.es.luischav.v2t"
SYSTEM_APPLICATIONS = Path("/Applications")  # where `brew install --cask voice2text` puts the app


def user_app_path() -> Path:
    """Where `v2t menubar install` puts its locally compiled bundle."""
    return Path.home() / "Applications" / APP_NAME


def app_path() -> Path:
    """The bundle to open and to start at login: a Homebrew cask install in
    /Applications wins over the per-user build."""
    system = SYSTEM_APPLICATIONS / APP_NAME
    if (system / "Contents" / "MacOS" / "Voice2Text").is_file():
        return system
    return user_app_path()


def app_executable() -> Path:
    return app_path() / "Contents" / "MacOS" / "Voice2Text"


def installed() -> bool:
    return app_executable().is_file()


def running() -> bool:
    """Whether the menu app owns its single-instance lock."""
    path = config.run_dir() / "menubar.lock"
    if not path.exists():
        return False
    with path.open("a+") as handle:
        try:
            fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return True
        fcntl.flock(handle, fcntl.LOCK_UN)
    return False


def signing_identity() -> str:
    """Prefer a Developer ID identity (runs on any Mac), then a local development one."""
    result = subprocess.run(
        ["security", "find-identity", "-v", "-p", "codesigning"],
        capture_output=True,
        text=True,
    )
    identities = re.findall(r'"([^"]+)"', result.stdout)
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


# The menu app is every .swift file in v2t/native and v2t/native/dictionary, compiled
# as one module: the AppKit menu and pill (Voice2Text.swift), the SwiftUI window
# (AppWindow.swift), and the dictionary's iCloud sync (DictionarySync.swift, over the
# merge and CloudKit records in dictionary/, which the iPhone app compiles too).
SWIFT_FRAMEWORKS = [
    flag for name in ("AppKit", "AVFoundation", "ApplicationServices", "Carbon", "CloudKit", "CoreAudio", "Security", "ServiceManagement", "SwiftUI")
    for flag in ("-framework", name)
]
MINIMUM_MACOS = "13.0"  # LSMinimumSystemVersion; the target makes swiftc refuse newer APIs


def swift_sources(folder: Path) -> list[Path]:
    return sorted(folder.glob("*.swift")) + sorted((folder / "dictionary").glob("*.swift"))


def provisioning_profile(path: Path) -> dict:
    """A provisioning profile's contents, out of its signed envelope."""
    decoded = subprocess.run(
        ["security", "cms", "-D", "-i", str(path)], capture_output=True, check=True
    )
    return plistlib.loads(decoded.stdout)


def resolve_identity(identity: str) -> dict[str, str]:
    """The keychain's code-signing certificates `identity` names, by name or by SHA-1
    hash, as `security find-identity` lists them: SHA-1 to name."""
    listing = subprocess.run(
        ["security", "find-identity", "-v", "-p", "codesigning"], capture_output=True, text=True
    ).stdout
    return {
        sha: name for sha, name in re.findall(r'\)\s+([0-9A-F]{40})\s+"([^"]+)"', listing)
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


def swift_target() -> str:
    import platform

    return f"{platform.machine()}-apple-macos{MINIMUM_MACOS}"


def build(
    bundle: Path,
    *,
    bake_paths: bool = True,
    identity: str | None = None,
    profile: Path | None = None,
    engine: Path | None = None,
) -> Path:
    """Compile the bundled Swift source into a small, grantable app bundle at
    `bundle` (a `.app` path; anything already there is replaced only once the
    new bundle has compiled and signed, so a failure leaves no half-built app).

    With `bake_paths`, Info.plist carries this user's v2t home, interpreter and
    config so the shell needs no discovery. Without it the bundle is portable:
    the shell falls back to ~/.v2t and the `uv tool` interpreter of whoever
    launches it. `identity` defaults to the best one in the keychain. With `profile`, a
    provisioning profile for BUNDLE_ID and that identity's team, the bundle embeds it
    and is signed with the iCloud entitlements it grants, so the dictionary syncs
    with the iPhone; without one the app runs with iCloud sync unavailable. `engine` is a
    folder with the built Swift engine (engine/README.md), which the app then holds and its
    menu can switch to."""
    if sys.platform != "darwin":
        raise SystemExit("the Voice2Text menu app is macOS-only")
    bundle.parent.mkdir(parents=True, exist_ok=True)
    # Staged next to the destination so the final move is a rename.
    with tempfile.TemporaryDirectory(dir=bundle.parent) as temporary:
        staged = _compile(
            Path(temporary) / bundle.name, bake_paths=bake_paths, identity=identity, profile=profile, engine=engine
        )
        if bundle.exists():
            shutil.rmtree(bundle)
        shutil.move(staged, bundle)
    return bundle


def _compile(
    bundle: Path, *, bake_paths: bool, identity: str | None, profile: Path | None, engine: Path | None
) -> Path:
    native = files("v2t").joinpath("native")
    entitlements = files("v2t").joinpath("native", "Voice2Text.entitlements.plist")
    icon = files("v2t").joinpath("native", "AppIcon.icns")
    contents = bundle / "Contents"
    executable = contents / "MacOS" / "Voice2Text"
    executable.parent.mkdir(parents=True)
    info = {
        "CFBundleDevelopmentRegion": "en",
        "CFBundleExecutable": "Voice2Text",
        "CFBundleIconFile": "AppIcon",
        "CFBundleIdentifier": BUNDLE_ID,
        "CFBundleInfoDictionaryVersion": "6.0",
        "CFBundleName": "Voice2Text",
        "CFBundlePackageType": "APPL",
        "CFBundleShortVersionString": __version__,
        "CFBundleVersion": "1",
        "LSMinimumSystemVersion": MINIMUM_MACOS,
        "LSUIElement": True,
        "NSMicrophoneUsageDescription": "Voice2Text uses the microphone for fully local transcription.",
        "NSPrincipalClass": "NSApplication",
    }
    if bake_paths:
        info["V2THome"] = str(config.home())
        info["V2TPythonExecutable"] = sys.executable
        if custom_config := os.environ.get("V2T_CONFIG"):
            info["V2TConfig"] = str(Path(custom_config).expanduser())
    (contents / "Info.plist").write_bytes(plistlib.dumps(info))
    (contents / "Resources").mkdir()
    (contents / "Resources" / "AppIcon.icns").write_bytes(icon.read_bytes())
    with as_file(native) as native_path, as_file(entitlements) as entitlements_path:
        subprocess.run(
            ["xcrun", "swiftc", "-parse-as-library", "-target", swift_target(),
             *map(str, swift_sources(Path(native_path))), "-o", str(executable), *SWIFT_FRAMEWORKS],
            check=True,
        )
        executable.chmod(0o755)
        if identity is None:
            identity = signing_identity()

        def sign(path: Path) -> None:
            subprocess.run(
                ["codesign", "--force", *signing_flags(identity), "--entitlements", str(entitlements_path), "--sign", identity, str(path)],
                check=True,
            )

        if engine is not None:
            shutil.copy2(engine / "v2t", contents / "MacOS" / "v2t")
            for resources in [*engine.glob("*.bundle"), engine / "skills"]:
                shutil.copytree(resources, contents / "Resources" / resources.name)
            sign(contents / "MacOS" / "v2t")  # before the profile's entitlements, which macOS grants the app alone
        if profile is not None:
            granted = icloud_entitlements(provisioning_profile(profile), identity)
            shutil.copyfile(profile, contents / "embedded.provisionprofile")
            signed = plistlib.loads(Path(entitlements_path).read_bytes()) | granted
            entitlements_path = bundle.parent / "entitlements.plist"
            entitlements_path.write_bytes(plistlib.dumps(signed))
        sign(bundle)
    return bundle


def install(engine: Path | None = None) -> Path:
    """Compile the menu app for this user into ~/Applications, with `engine` in it as `build` puts it."""
    if sys.platform != "darwin":
        raise SystemExit("the Voice2Text menu app is macOS-only")
    if running():
        raise SystemExit("quit Voice2Text before updating the menu app")
    # Both copies share one bundle ID, and macOS pins each permission grant to
    # one signature, so a second copy revokes the cask's grants whenever it runs.
    if (SYSTEM_APPLICATIONS / APP_NAME / "Contents" / "MacOS" / "Voice2Text").is_file():
        raise SystemExit(
            f"Voice2Text is already installed in {SYSTEM_APPLICATIONS}; a second copy "
            "would take its Microphone and Accessibility permissions. Update it from the menu bar "
            "or with `v2t update`, or remove the /Applications copy first."
        )
    return build(user_app_path(), bake_paths=True, engine=engine)


def open_app(bundle: Path | None = None) -> None:
    bundle = bundle or app_path()
    if not (bundle / "Contents" / "MacOS" / "Voice2Text").is_file():
        raise SystemExit("menu app is not installed; run: v2t menubar install")
    subprocess.run(["open", str(bundle)], check=True)
