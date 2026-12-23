# /// script
# requires-python = ">=3.11"
# dependencies = ["numpy"]
# ///
"""Record Apple's keyboard and v2t's typing the same words on a Simulator, and time what each one draws.

    uv run ios/tools/sim_kb_feel.py <simulator udid> --out DIR [--derived-data DIR] [--report-only]

KeyboardFeelUITests types "hello there friend " and then holds the E key for 30, 62, 120 and 250 ms on each keyboard,
while `simctl` records the screen. For each hold this prints how long after the key changed shade the letter and the end of
the balloon came, and for the words how many frames the letter keys took to go from capitals to small letters.
DIR keeps the recording (feel.mp4) and the logs. Compare the two keyboards within one run only: a busy Mac slows both.
Needs ffmpeg, xcodegen, and `ios/build` as ios/README.md's build steps leave it.
"""

import argparse
import re
import signal
import subprocess
from pathlib import Path

import numpy as np

IOS = Path(__file__).resolve().parents[1]
CHANGED = 1.0  # mean grey levels (of 255) a region moves by when something in it was redrawn


def record(udid: str, out: Path, derived: Path) -> None:
    def simctl(*args: str) -> None:
        subprocess.run(["xcrun", "simctl", *args], check=True, stdout=subprocess.DEVNULL)

    # a Simulator that has seen the Mac's keyboard hides its own (sim_soft_keyboard.sh clears
    # that on a device that is shut down), and Apple's keyboard first opens on a swipe-typing introduction
    for key in ("HardwareKeyboardLastSeen", "AutomaticMinimizationEnabled"):
        simctl("spawn", udid, "defaults", "write", "com.apple.keyboard.preferences", key, "-bool", "NO")
    simctl(
        "spawn", udid, "defaults", "write", "com.apple.Preferences", "DidShowContinuousPathIntroduction", "-bool", "YES"
    )
    subprocess.run(["xcodegen", "generate", "-q"], cwd=IOS, check=True)
    where = [
        "-project",
        "V2T.xcodeproj",
        "-scheme",
        "V2T",
        "-destination",
        f"id={udid}",
        "-derivedDataPath",
        str(derived),
    ]
    with (out / "build.log").open("w") as log:
        subprocess.run(
            ["xcodebuild", "build-for-testing", *where, "-quiet"], cwd=IOS, check=True, stdout=log, stderr=log
        )
    video = subprocess.Popen(
        ["xcrun", "simctl", "io", udid, "recordVideo", "--codec", "h264", "--force", str(out / "feel.mp4")],
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL
    )  # fmt: skip
    try:
        with (out / "test.log").open("w") as log:
            subprocess.run(
                ["env", "TEST_RUNNER_V2T_FEEL_RUN=1", "xcodebuild", "test-without-building", *where,
                 "-only-testing:V2TUITests/KeyboardFeelUITests"],
                cwd=IOS, check=True, stdout=log, stderr=log
            )  # fmt: skip
    finally:
        video.send_signal(signal.SIGINT)  # closes the file properly
        video.wait()


def probe(video: Path, entry: str) -> list[float]:
    """One figure of the recording, for each frame or for the whole of it."""
    asked = ["ffprobe", "-v", "quiet", "-select_streams", "v", "-show_entries", entry, "-of", "csv=p=0", str(video)]
    listed = subprocess.run(asked, capture_output=True, text=True, check=True).stdout.split()
    return [float(v.strip(",")) for v in listed]


def levels(
    video: Path, regions: dict[str, list[float]], scale: float, start: float, end: float
) -> tuple[np.ndarray, dict[str, np.ndarray]]:
    """The time of each frame from `start` to `end` (seconds into the video), and each region's pixels in it."""
    times = np.array(sorted(probe(video, "packet=pts_time")))
    chosen = np.flatnonzero((times >= start) & (times <= end))
    px = {n: [round(v * scale) for v in r] for n, r in regions.items()}
    x0, y0 = min(r[0] for r in px.values()), min(r[1] for r in px.values())
    w = (max(r[0] + r[2] for r in px.values()) - x0) // 2 * 2
    h = (max(r[1] + r[3] for r in px.values()) - y0) // 2 * 2
    pick = f"select='between(n,{chosen[0]},{chosen[-1]})',crop={w}:{h}:{x0}:{y0}"
    decode = [
        "ffmpeg",
        "-v",
        "quiet",
        "-i",
        str(video),
        "-vf",
        pick,
        "-fps_mode",
        "passthrough",
        "-pix_fmt",
        "gray",
        "-f",
        "rawvideo",
        "-",
    ]
    kept = {n: [] for n in px}
    with subprocess.Popen(decode, stdout=subprocess.PIPE) as ffmpeg:
        while len(raw := ffmpeg.stdout.read(w * h)) == w * h:
            frame = np.frombuffer(raw, np.uint8).reshape(h, w)
            for n, (x, y, a, b) in px.items():
                kept[n].append(frame[y - y0 : y - y0 + b, x - x0 : x - x0 + a].astype(np.int16))
    n = len(kept["key"])
    return times[chosen[:n]], {name: np.stack(f) for name, f in kept.items()}


def report(out: Path) -> None:
    log, video = (out / "test.log").read_text(), out / "feel.mp4"
    zero = video.stat().st_birthtime
    scale = probe(video, "stream=width")[0] / float(re.search(r"FEEL screen ([\d.]+)", log)[1])  # pixels a point
    for kb in ("apple", "v2t"):
        regions = {n: [float(v) for v in r.split()] for n, r in re.findall(rf"FEEL region {kb} (\w+) ([\d. ]+)", log)}
        began, ended = (float(re.search(rf"FEEL {w} {kb} ([\d.]+)", log)[1]) for w in ("start", "end"))
        # the first frame comes up to 2 s after the file is made: the test keeps still that long on either side
        t, px = levels(video, regions, scale, began - zero - 2, ended - zero)
        moved = {n: np.abs(np.diff(p, axis=0)).mean(axis=(1, 2)) for n, p in px.items()}
        t = t[1:]
        typed = t[moved["text"] > CHANGED]  # the caret's blink is too small to count
        # the biggest redraw of the letter keys around the first letter, with the frames that run into it
        first = np.flatnonzero((t > typed[0] - 0.3) & (t < typed[0] + 0.6) & (moved["letters"] > 0.2))
        run = np.split(t[first], np.flatnonzero(np.diff(t[first]) > 0.05) + 1)
        fade = max(run, key=lambda r: moved["letters"][np.isin(t, r)].sum())
        print(f"{kb}: capitals to small letters in {len(fade)} frame(s), {np.ptp(fade) * 1000:.0f} ms")
        # the key under a balloon is a different grey from the others; E's last four presses are the holds
        grey = np.median(px["key"], axis=(1, 2))
        up = grey[1:] != grey[0]
        turns = np.flatnonzero(np.diff(up.astype(int)))
        shown = [t[i + 1] for i in turns if up[i + 1]][-4:]
        for held, on in zip((30, 62, 120, 250), shown, strict=True):
            off = next((t[i + 1] for i in turns if t[i + 1] > on), np.nan)
            letter = next((x for x in typed if on < x < on + 1), np.nan)
            print(
                f"  E held {held} ms: letter after {(letter - on) * 1000:.0f} ms, balloon gone after {(off - on) * 1000:.0f} ms"
            )


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("udid")
    p.add_argument("--out", type=Path, required=True)
    p.add_argument("--derived-data", type=Path)
    p.add_argument("--report-only", action="store_true", help="read the recording DIR already holds")
    a = p.parse_args()
    a.out = a.out.resolve()  # xcodebuild runs in ios/
    a.out.mkdir(parents=True, exist_ok=True)
    if not a.report_only:
        record(a.udid, a.out, (a.derived_data or a.out / "derived-data").resolve())
    report(a.out)
