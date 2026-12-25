"""v2t — local, MLX-first voice-to-text with LLM cleanup."""

import os as _os
import time as _time

__version__ = "0.9.1"

# When Python began loading v2t, for the start-up timings in v2t.log (#207). The time
# before this (the interpreter itself) shows as the gap after the menu app's
# "started the engine" line.
LOADING_STARTED = _time.perf_counter()

# A traceback in v2t.log names the code, never the values its variables held: beside a
# paste that failed, loguru would write out the dictated text. It reads this on import.
_os.environ.setdefault("LOGURU_DIAGNOSE", "NO")
