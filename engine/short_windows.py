"""Pack Parakeet's encoder with the 5 s and 8 s windows, all but its weights, for `ShortWindows.swift`.

    uv run python engine/short_windows.py ENCODER

ENCODER is the folder `v2t.coreml_windows.ensure_short_encoder()` returns. Make it on macOS 15, the oldest that runs these
windows; macOS 27 writes the same program under a newer version number. Its weights are the downloaded
encoder's own, byte for byte, so the app links to those.
"""

import lzma
import plistlib
import sys
from pathlib import Path

HERE = Path(__file__).parent / "Sources/V2TMac/short-windows.lzma"


def pack(encoder: Path) -> bytes:
    files = {name: (encoder / name).read_bytes() for name in ("analytics/coremldata.bin", "coremldata.bin", "model.mil")}
    return lzma.compress(plistlib.dumps(files, fmt=plistlib.FMT_BINARY))


if __name__ == "__main__":
    HERE.write_bytes(pack(Path(sys.argv[1])))
    print(f"{HERE}: {HERE.stat().st_size:,} bytes")
