"""Sign only the two prebuilt letter timing apps and their nested code."""

import argparse
import datetime
import plistlib
import shutil
import subprocess
import tempfile
from pathlib import Path


PRODUCTS = Path(__file__).resolve().parent / "build/device/Build/Products/Release-iphoneos"
HOST = "es.luischav.v2t.lettertiming"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("profile", type=Path)
    parser.add_argument("--identity", default="Apple Development")
    args = parser.parse_args()
    # Extract the supplied development profile, without enumerating local identities.
    profile = plistlib.loads(subprocess.check_output([
        "openssl", "smime", "-verify", "-inform", "DER", "-noverify", "-in", str(args.profile),
    ]))
    grants = profile["Entitlements"]
    pattern = grants["application-identifier"]
    prefix = profile["ApplicationIdentifierPrefix"][0] + "."
    if (not pattern.endswith("*") or not grants.get("get-task-allow")
            or profile["ExpirationDate"] <= datetime.datetime.now(datetime.timezone.utc).replace(tzinfo=None)):
        parser.error("expected an unexpired wildcard development profile")

    for name, expected in [("LetterTiming", HOST), ("LetterTimingTests-Runner", HOST + ".tests.xctrunner")]:
        app = PRODUCTS / (name + ".app")
        bundle = plistlib.loads((app / "Info.plist").read_bytes())["CFBundleIdentifier"]
        app_id = prefix + bundle
        if bundle != expected or not app_id.startswith(pattern[:-1]):
            parser.error(f"unexpected bundle or incompatible profile for {name}")
        entitlements = {
            "application-identifier": app_id,
            "com.apple.developer.team-identifier": grants["com.apple.developer.team-identifier"],
            "get-task-allow": True,
            "keychain-access-groups": [app_id],
        }
        shutil.copyfile(args.profile, app / "embedded.mobileprovision")
        sign = ["codesign", "--force", "--sign", args.identity, "--timestamp=none"]
        nested = (p for p in app.rglob("*") if p.suffix in {".dylib", ".framework", ".xctest"} and not p.is_symlink())
        for code in sorted(nested, key=lambda p: -len(p.parts)):
            subprocess.run([*sign, code], check=True)
        with tempfile.NamedTemporaryFile() as file:
            plistlib.dump(entitlements, file)
            file.flush()
            subprocess.run([*sign, "--entitlements", file.name, app], check=True)
        subprocess.run(["codesign", "--verify", "--strict", "--deep", app], check=True)


if __name__ == "__main__":
    main()
