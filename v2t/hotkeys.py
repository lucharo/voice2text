"""Config syntax and event state for macOS modifier-plus-key shortcuts."""

from __future__ import annotations

from dataclasses import dataclass

PRESETS = ("fn", "cmd_r", "cmd_l", "alt_r", "alt_l", "ctrl_r", "ctrl_l")
# Only compare the four configurable, device-independent CGEvent flags.
# Ignore Caps Lock and flags macOS may attach to arrows and function keys.
MODIFIERS = {"ctrl": 1 << 18, "alt": 1 << 19, "shift": 1 << 17, "cmd": 1 << 20}
MATCH_FLAGS = sum(MODIFIERS.values())
_ALIASES = {"command": "cmd", "control": "ctrl", "option": "alt"}
# Apple virtual key codes (Carbon Events.h). The names are ANSI positions,
# not the characters produced by the active layout or by Control/Option.
KEY_CODES = {
    "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
    "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17,
    "o": 31, "u": 32, "i": 34, "p": 35, "l": 37, "j": 38, "k": 40, "n": 45, "m": 46,
    "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "9": 25, "7": 26, "8": 28, "0": 29,
    **{f"f{i}": code for i, code in enumerate((
        122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111, 105, 107,
        113, 106, 64, 79, 80, 90,
    ), 1)},
    "space": 49, "tab": 48, "return": 36, "delete": 51,
    "left": 123, "right": 124, "down": 125, "up": 126,
}
_RESERVED = {"cmd+v": "paste", "cmd+z": "undo", "ctrl+alt+v": "Voice2Text history"}


@dataclass(frozen=True)
class Shortcut:
    name: str
    keycode: int
    modifiers: int


def parse_shortcut(value: object) -> str | Shortcut:
    """Return a preset name or a validated chord with a canonical spelling."""
    if isinstance(value, str):
        parts = [part.strip() for part in value.lower().split("+")]
        if len(parts) == 1 and parts[0] in PRESETS:
            return parts[0]
        mods = [_ALIASES.get(part, part) for part in parts[:-1]]
        key = parts[-1]
        if (
            mods and all(mod in MODIFIERS for mod in mods) and len(set(mods)) == len(mods)
            and any(mod != "shift" for mod in mods) and key in KEY_CODES
        ):
            name = "+".join([*(mod for mod in MODIFIERS if mod in mods), key])
            if name in _RESERVED:
                raise ValueError(f"invalid hotkey {value!r}; {name} is reserved for {_RESERVED[name]}")
            return Shortcut(name, KEY_CODES[key], sum(MODIFIERS[mod] for mod in mods))
    raise ValueError(
        f"invalid hotkey {value!r}; choose {', '.join(PRESETS)}, or use cmd, ctrl, or alt "
        "(optionally with shift) plus a letter, digit, F1–F20, Space, Tab, Return, Delete, or arrow key "
        "(e.g. cmd+u or ctrl+m)"
    )


class ShortcutPress:
    """Balance the selected chord's press/release while capturing only its base key.

    Releasing any required modifier ends the hold immediately. The matching
    key-up (and any repeats before it) still belongs to us because the front
    app never got the key-down. Modifier events themselves are not swallowed.
    """

    def __init__(self) -> None:
        self.active: Shortcut | None = None
        self.captured_key: int | None = None

    def key_down(self, shortcut: Shortcut | None, keycode: int, flags: int, repeat: bool) -> bool:
        if repeat and keycode == self.captured_key:
            return True
        if self.captured_key is not None or repeat or shortcut is None:
            return False
        if keycode != shortcut.keycode or flags & MATCH_FLAGS != shortcut.modifiers:
            return False
        self.captured_key = keycode
        self.active = shortcut
        return True

    def release(self, flags: int, *, key_down: bool = True) -> Shortcut | None:
        """Return the binding once the key or any required modifier is released."""
        if not key_down:
            self.captured_key = None
        active = self.active
        if active is not None and (not key_down or flags & active.modifiers != active.modifiers):
            self.active = None
            return active
        return None
