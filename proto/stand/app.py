"""Stands in for v2t's engine where a Mac has no Apple silicon: no audio and no models, only the status the
menu reads, with whatever run/stand.json says laid over it."""
import json
import os
import signal
import sys
import time

from loguru import logger

from . import config


def check_and_request_permissions() -> bool:
    return False


class VoiceToText:
    def __init__(self, cfg) -> None:
        self.lock = config.acquire_instance_lock()

    def run(self) -> None:
        logger.info("the stand-in engine runs")
        signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))
        signal.signal(signal.SIGHUP, signal.SIG_IGN)
        over = config.run_dir() / "stand.json"
        try:
            while True:
                config.write_status({
                    "pid": os.getpid(), "state": "idle", "stt": "parakeet-v3-coreml", "cleanup": "off",
                    "streaming": False, "live_transcript": False, "reload": True, "restart_signal": "USR2",
                    "cleanup_loading": False, "stt_loading": False, "config": str(config.config_path()),
                    "error": "", "warning": "", **(json.loads(over.read_text()) if over.exists() else {}),
                })
                time.sleep(0.5)
        finally:
            config.clear_status()
