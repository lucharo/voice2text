extension Settings {
  /// v2t/config.py's DEFAULT_TOML, which a first change starts from.
  static let template = """
    # v2t config — every key is optional; delete what you don't override.

    [transcription]
    backend = "parakeet-coreml"  # parakeet-coreml (default: Parakeet v3 on the Neural Engine)
                           # | parakeet (Parakeet on MLX) | whisper (needs voice2text[whisper])
                           # | qwen3-asr (Qwen3-ASR 1.7B: more accurate, slower; needs voice2text[qwen])
    model = ""             # blank = backend default (Parakeet v3 Core ML files / parakeet-tdt-0.6b-v3
                           # / whisper-large-v3-turbo / Qwen3-ASR-1.7B-8bit); littlebearlabs/parakeet-unified-en-0.6b-mlx
                           # with backend = "parakeet" is English-only and more accurate;
                           # ConwayResearch/Underdog-Bark-3.0-Pro with parakeet-coreml is English-only,
                           # better on noisy speech (1.23 GB, compiled once into ~/.v2t/models)
    favour_dictionary = true  # the speech model writes a dictionary word where the sound fits it nearly
                           # as well as its own guess (parakeet-coreml only) | false: it never does
    live_transcript = false   # experimental: show the words in the pill while you speak
    preview = "backend"    # backend (default): those words come from the backend | nemotron: from
                           # Nemotron Unified ASR streaming, every 0.56 s (the pasted text is unchanged)
    preview_language = "auto"  # nemotron's language: auto | en | es | fr | de | ...

    [cleanup]
    enabled = true
    engine = "mlx"         # mlx (in-process via mlx-lm, default) | ollama | apple (Apple Intelligence,
                           # macOS 26 with it turned on; runs through the menu app)
    model = ""             # blank = engine default (lucharo/v2t-cleanup-0.8B-4bit / qwen3:4b-instruct-2507-q4_K_M)
    mode = "casual"        # casual (punctuation + fillers only, default) | strict (restructures)
    per_app = true         # pick processing mode by frontmost app (terminals/editors/agents default to raw)

    # Per-app processing mode overrides ("none" | "cleanup"), keyed by app name or bundle ID:
    # [cleanup.apps]
    # Ghostty = "cleanup"
    # Slack = "none"

    [hotkey]
    key = "fn"             # fn (🌐) | cmd_r | cmd_l | alt_r | alt_l | ctrl_r | ctrl_l | e.g. "cmd+u"

    [audio]
    sample_rate = 16000
    device = ""            # blank = the Mac's default input | a microphone's name, e.g. "MacBook Pro Microphone"

    [behavior]
    pause_music = false
    save_history = true    # one row per transcription in history/history.sqlite
    keep_last_audio = true # keep recent recordings in run/recordings/ and run/last-recording.wav (v2t transcribe any that came out cut)
    keep_audio_count = 10  # how many recent recordings to keep (0 keeps none)

    [ollama]
    url = "http://localhost:11434"

    [wake]
    enabled = false        # say the phrase and a hands-free dictation starts; listens through the Mac's own
                           # microphone only (macOS shows its orange dot), paused while another app records
    phrase = "dictate"     # any words; the dictation starts with what you say after it
    silence_s = 3          # a dictation the phrase started ends after this many seconds of silence (or the hotkey)

    """
}
