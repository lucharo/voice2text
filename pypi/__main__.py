"""Runs v2t's engine: the one in the installed app, so that both are one version, or this package's where that is newer or
there is no app."""

import os
import plistlib
import sys
from pathlib import Path

OWN = Path(__file__).resolve().parent / "Engine.app"
APPS = [Path("/Applications/Voice2Text.app"), Path.home() / "Applications" / "Voice2Text.app"]


def version(app: Path) -> tuple:
    try:
        info = plistlib.loads((app / "Contents" / "Info.plist").read_bytes())
        return tuple(int(part) for part in info["CFBundleShortVersionString"].split("."))
    except (OSError, KeyError, ValueError, plistlib.InvalidFileException):
        return ()


def program() -> str:
    # up to 0.9.1 the app holds no engine: this one then runs in it until the app has been updated too
    held = [app for app in [*APPS, OWN] if os.access(app / "Contents" / "MacOS" / "v2t", os.X_OK)]
    return str(max(held, key=version) / "Contents" / "MacOS" / "v2t")


def main() -> None:
    engine = program()
    os.execv(engine, [engine, *sys.argv[1:]])


if __name__ == "__main__":
    main()
