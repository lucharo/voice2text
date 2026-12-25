"""Is a newer v2t out, and how would this Mac upgrade to it?

The menu app's "Version X.Y.Z available" row reads `v2t update --check --json`. It knows
the two halves v2t ships as:

- the engine: `uv tool install voice2text`, upgraded with `uv tool upgrade
  voice2text`, or installed again when it was installed at a fixed version, which
  that never moves. An editable or path install (a source checkout) and anything
  not installed by uv (pip, uvx, `uv run`) is left to whoever installed it.
- the menu app: the Homebrew cask in /Applications (`brew upgrade --cask
  voice2text`), a direct notarised release download in /Applications or
  ~/Applications (downloaded from GitHub Releases, signature-verified against
  Team ID 7V3HZUL435, and swapped on relaunch), or the copy `v2t menubar
  install` compiled into ~/Applications, which is rebuilt from the upgraded
  engine once the app has quit.

The latest release is read from PyPI, where every release is published first, at
most once a day; a failed read is retried after an hour and never replaces the
last good answer.
"""

from __future__ import annotations

import fcntl
import json
import os
import plistlib
import shutil
import subprocess
import sys
import tempfile
import time
import tomllib
import urllib.request
from pathlib import Path
from typing import Callable

from . import __version__, config

PYPI_URL = "https://pypi.org/pypi/voice2text/json"
RELEASE_DOWNLOAD_BASE = "https://github.com/lucharo/voice2text/releases/download"
TEAM_ID = "7V3HZUL435"
CHECK_EVERY_S = 24 * 3600
RETRY_AFTER_S = 3600
SYSTEM_APP = Path("/Applications/Voice2Text.app")
CASKROOMS = (Path("/opt/homebrew/Caskroom/voice2text"), Path("/usr/local/Caskroom/voice2text"))


def cache_path() -> Path:
    return config.run_dir() / "update-check.json"


def parse_version(text: str | None) -> tuple[int, ...] | None:
    """`0.5.16` as (0, 5, 16); None for anything else, pre-releases included."""
    parts = (text or "").split(".")
    if not parts or not all(part.isdigit() for part in parts):
        return None
    return tuple(int(part) for part in parts)


def newer(latest: str | None, current: str | None) -> bool:
    a, b = parse_version(latest), parse_version(current)
    return a is not None and b is not None and a > b


def fetch_pypi(timeout: float = 5.0) -> str:
    with urllib.request.urlopen(PYPI_URL, timeout=timeout) as response:
        return json.load(response)["info"]["version"]


def _read_cache() -> dict:
    try:
        data = json.loads(cache_path().read_text())
    except (OSError, ValueError):
        return {}
    return data if isinstance(data, dict) else {}


def _write_cache(data: dict) -> None:
    path = cache_path()
    fd, temporary = tempfile.mkstemp(dir=path.parent)
    try:
        os.fchmod(fd, 0o600)
        with os.fdopen(fd, "w") as stream:
            json.dump(data, stream)
        os.replace(temporary, path)
    finally:
        Path(temporary).unlink(missing_ok=True)


def latest_release(now: float | None = None, fetch: Callable[[], str] | None = None) -> dict:
    """{"latest", "checked_at", and "error" after a failed read}, asking PyPI only
    when the last good answer is a day old and no failure happened in the last hour."""
    now = time.time() if now is None else now
    config.ensure_dirs()
    # The menu and a terminal may ask at once: one asks PyPI, the other reads its answer.
    with open(config.run_dir() / "update-check.lock", "a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        return _latest_release(now, fetch)


def _latest_release(now: float, fetch: Callable[[], str] | None) -> dict:
    cached = _read_cache()
    checked_at, failed_at = cached.get("checked_at"), cached.get("failed_at")
    fresh = isinstance(checked_at, (int, float)) and now - checked_at < CHECK_EVERY_S
    resting = isinstance(failed_at, (int, float)) and now - failed_at < RETRY_AFTER_S
    if fresh or resting:
        return cached
    try:
        latest = (fetch or fetch_pypi)()
        if parse_version(latest) is None:
            raise ValueError(f"unexpected version {latest!r}")
    except Exception as error:  # offline, proxy, PyPI down: keep the last good answer
        cached.update(failed_at=now, error=str(error) or type(error).__name__)
        _write_cache(cached)
        return cached
    answer = {"latest": latest, "checked_at": now}
    _write_cache(answer)
    return answer


def _which(name: str) -> str | None:
    """`name` on PATH, or where uv's installer and Homebrew put it (the menu app's PATH is short)."""
    extra = [str(Path.home() / ".local" / "bin"), str(Path.home() / ".cargo" / "bin"),
             "/opt/homebrew/bin", "/usr/local/bin"]
    path = os.pathsep.join([os.environ.get("PATH", ""), *extra])
    return shutil.which(name, path=path)


def _requirements(prefix: Path | None) -> list[dict]:
    """What uv was asked to install in this engine's tool folder; [] when uv did not install it."""
    receipt = (prefix or Path(sys.prefix)) / "uv-receipt.toml"
    try:
        return tomllib.loads(receipt.read_text())["tool"]["requirements"]
    except (OSError, KeyError, tomllib.TOMLDecodeError):
        return []


def engine_route(prefix: Path | None = None) -> str:
    """`uv` for a uv tool install from an index, `uv-source` for one from a path,
    git URL or editable checkout, else `other`."""
    for requirement in _requirements(prefix):
        if requirement.get("name") == "voice2text":
            sourced = {"editable", "path", "directory", "git", "url"} & requirement.keys()
            return "uv-source" if sourced else "uv"
    return "other"


def _uv_upgrade(prefix: Path | None) -> list[str]:
    """uv's arguments that bring the engine to the newest version.

    `uv tool upgrade` keeps to the version asked for at install (`voice2text==0.8.2`), says
    "Nothing to upgrade" and exits 0, so such an engine is installed again without it, with
    the same extras, added packages and Python. One with a package added from a folder, git
    or URL is only upgraded, since installing it again could take that package from PyPI.
    """
    upgrade = ["tool", "upgrade", "--compile-bytecode", "voice2text"]
    engine, added = "", []
    for requirement in _requirements(prefix):
        extras = ",".join(requirement.get("extras", []))
        named = requirement["name"] + (f"[{extras}]" if extras else "")
        if requirement["name"] == "voice2text":
            engine = named if "specifier" in requirement else ""
        elif requirement.keys() <= {"name", "extras", "specifier"}:
            added += ["--with", named + requirement.get("specifier", "")]
        else:
            return upgrade
    if not engine:
        return upgrade
    python = f"{sys.version_info.major}.{sys.version_info.minor}"
    return ["tool", "install", "--upgrade", "--python", python, "--compile-bytecode", *added, engine]


def _is_direct_release_bundle(bundle: Path) -> bool:
    """Release bundles never bake user paths; `v2t menubar install` always bakes V2TPythonExecutable."""
    plist = bundle / "Contents" / "Info.plist"
    try:
        info = plistlib.loads(plist.read_bytes())
    except (OSError, plistlib.InvalidFileException):
        return False
    return isinstance(info, dict) and "V2TPythonExecutable" not in info


def app_route(bundle: Path | None, caskrooms: tuple[Path, ...] = CASKROOMS) -> str | None:
    """`cask`, `direct` (signed release zip/dmg), `local` (`v2t menubar install`), `other`
    (a build folder, or a second copy beside /Applications), or None when no app asked."""
    if bundle is None:
        return None
    resolved = bundle.expanduser().resolve()
    if resolved == SYSTEM_APP.resolve():
        return "cask" if any(room.is_dir() for room in caskrooms) else "direct"
    if resolved == (Path.home() / "Applications" / "Voice2Text.app").resolve():
        # `v2t menubar install` refuses to rebuild beside the /Applications copy, so a
        # rebuild or swap there would quit the app and leave two competing copies
        system_copy = (SYSTEM_APP / "Contents" / "MacOS" / "Voice2Text").is_file()
        if system_copy:
            return "other"
        return "direct" if _is_direct_release_bundle(resolved) else "local"
    return "other"


def staged_app_path(version: str) -> Path:
    if parse_version(version) is None:
        raise ValueError(f"invalid release version: {version!r}")
    return config.run_dir() / "staged-app" / f"Voice2Text-{version}.app"


def verify_signed_app(bundle: Path, *, team_id: str = TEAM_ID) -> None:
    """Verify Developer ID signature and Team ID before replacing any installed app."""
    if not bundle.is_dir():
        raise RuntimeError(f"missing app bundle: {bundle}")
    verify = subprocess.run(
        ["/usr/bin/codesign", "--verify", "--deep", "--strict", str(bundle)],
        capture_output=True,
        text=True,
        check=False,
    )
    if verify.returncode != 0:
        detail = verify.stderr.strip() or verify.stdout.strip() or f"exit {verify.returncode}"
        raise RuntimeError(f"signature verification failed: {detail}")
    info = subprocess.run(
        ["/usr/bin/codesign", "-dvv", str(bundle)],
        capture_output=True,
        text=True,
        check=False,
    )
    lines = (info.stderr + "\n" + info.stdout).splitlines()
    if f"TeamIdentifier={team_id}" not in lines:
        raise RuntimeError(f"unexpected signing team on {bundle.name} (expected {team_id})")


def _download_file(url: str, destination: Path, timeout: float = 120.0) -> None:
    with urllib.request.urlopen(url, timeout=timeout) as response, open(destination, "wb") as out:
        shutil.copyfileobj(response, out)


def _unpack_zip(archive: Path, destination: Path) -> None:
    if shutil.which("ditto"):
        subprocess.run(["/usr/bin/ditto", "-x", "-k", str(archive), str(destination)], check=True)
    else:
        import zipfile

        with zipfile.ZipFile(archive) as zf:
            zf.extractall(destination)


def _copy_bundle(source: Path, destination: Path) -> None:
    if shutil.which("ditto"):
        subprocess.run(["/usr/bin/ditto", str(source), str(destination)], check=True)
    else:
        shutil.copytree(source, destination, symlinks=True)


def stage_app(
    version: str,
    *,
    download: Callable[[str, Path], None] | None = None,
    verify: Callable[[Path], None] | None = None,
) -> Path:
    """Download and verify `Voice2Text-<version>.zip` while the running app stays open."""
    if parse_version(version) is None:
        raise ValueError(f"invalid release version: {version!r}")
    config.ensure_dirs()
    stage_root = config.run_dir() / "staged-app"
    stage_root.mkdir(parents=True, exist_ok=True)
    url = f"{RELEASE_DOWNLOAD_BASE}/v{version}/Voice2Text-{version}.zip"
    with tempfile.TemporaryDirectory(prefix="v2t-stage-", dir=stage_root) as work:
        work_path = Path(work)
        archive = work_path / f"Voice2Text-{version}.zip"
        (download or _download_file)(url, archive)
        unpacked = work_path / "unpacked"
        unpacked.mkdir()
        _unpack_zip(archive, unpacked)
        candidate = unpacked / "Voice2Text.app"
        (verify or verify_signed_app)(candidate)
        target = staged_app_path(version)
        if target.exists():
            shutil.rmtree(target)
        os.replace(candidate, target)
    return target


def _open_app(bundle: Path) -> None:
    subprocess.run(["/usr/bin/open", str(bundle)], check=True)  # a refusal is the app's to try again (Relaunch.swift)


def swap_app(
    version: str,
    bundle: Path,
    *,
    verify: Callable[[Path], None] | None = None,
    launch: Callable[[Path], None] | None = None,
) -> Path:
    """Atomically replace `bundle` with the previously staged release and reopen it."""
    if parse_version(version) is None:
        raise ValueError(f"invalid release version: {version!r}")
    target = bundle.expanduser().resolve()
    if target.name != "Voice2Text.app":
        raise ValueError(f"refusing to replace non-Voice2Text bundle: {target}")
    staged = staged_app_path(version)
    (verify or verify_signed_app)(staged)
    temp_new = target.parent / f".Voice2Text.app.new.{os.getpid()}"
    backup = target.parent / f".Voice2Text.app.old.{os.getpid()}"
    for leftover in (temp_new, backup):
        if leftover.exists():
            shutil.rmtree(leftover)
    _copy_bundle(staged, temp_new)
    moved_old = False
    try:
        if target.exists():
            os.replace(target, backup)
            moved_old = True
        os.replace(temp_new, target)
    except Exception:
        if temp_new.exists():
            shutil.rmtree(temp_new, ignore_errors=True)
        if moved_old and backup.exists() and not target.exists():
            os.replace(backup, target)
        raise
    if moved_old and backup.exists():
        shutil.rmtree(backup, ignore_errors=True)
    shutil.rmtree(staged, ignore_errors=True)
    (launch or _open_app)(target)
    return target


def installed_app() -> tuple[Path | None, str | None]:
    """The installed menu app and its version, as `v2t menubar open` finds it."""
    import plistlib

    from . import menubar

    if not menubar.installed():
        return None, None
    try:
        info = plistlib.loads((menubar.app_path() / "Contents" / "Info.plist").read_bytes())
    except (OSError, plistlib.InvalidFileException):
        return menubar.app_path(), None
    return menubar.app_path(), info.get("CFBundleShortVersionString")


def check(
    app: Path | None = None,
    app_version: str | None = None,
    *,
    now: float | None = None,
    fetch: Callable[[], str] | None = None,
    prefix: Path | None = None,
    caskrooms: tuple[Path, ...] = CASKROOMS,
) -> dict:
    """What `v2t update --check --json` prints.

    `update` is true only when the commands bring something to `latest`:
    `commands` run in order while the app keeps running, then `restart` says
    what to restart: `engine` (SIGUSR2, or SIGHUP for an older engine), or `app`, which quits and runs
    `relaunch` once it has gone (it reopens or rebuilds the app).
    """
    release = latest_release(now, fetch)
    latest = release.get("latest")
    engine, menu = engine_route(prefix), app_route(app, caskrooms)
    uv, brew = _which("uv"), _which("brew")
    commands: list[list[str]] = []
    relaunch: list[str] = []
    engine_behind = newer(latest, __version__)
    app_behind = menu in ("cask", "local", "direct") and newer(latest, app_version)
    if engine == "uv" and uv and (engine_behind or (app_behind and menu == "local")):
        # the tool folder this engine lives in, which a bundle may have baked from a
        # custom UV_TOOL_DIR the app's environment no longer sets
        tools = str((prefix or Path(sys.prefix)).parent)
        commands.append(["/usr/bin/env", f"UV_TOOL_DIR={tools}", uv, *_uv_upgrade(prefix)])
        if menu == "local" and app is not None:
            # compiled from the engine's package, so rebuilt from the new one; a failed
            # build leaves the old bundle in place (menubar.build swaps only on success),
            # so reopen that rather than leave dictation stopped
            relaunch = ["/bin/sh", "-c", '"$1" -m v2t menubar install || /usr/bin/open "$2"',
                        "sh", sys.executable, str(app)]
    if menu == "cask" and app_behind and brew:
        commands.append([brew, "upgrade", "--cask", "voice2text"])
        relaunch = ["/usr/bin/open", str(SYSTEM_APP)]
    if menu == "direct" and app_behind and app is not None and latest is not None:
        # Stage and verify while the running app stays open; swap only once it exits.
        commands.append([sys.executable, "-m", "v2t", "update", "--stage-app", latest])
        relaunch = [
            "/bin/sh",
            "-c",
            '"$1" -m v2t update --swap-app "$2" --bundle "$3" || /usr/bin/open "$3"',
            "sh",
            sys.executable,
            latest,
            str(app),
        ]
    return {
        "engine_version": __version__,
        "app_version": app_version,
        "latest": latest,
        "checked_at": release.get("checked_at"),
        "error": release.get("error"),
        "engine_route": engine,
        "app_route": menu,
        "update": bool(commands),
        "commands": commands,
        "restart": "app" if relaunch else "engine",
        "relaunch": relaunch,
    }
