# /// script
# requires-python = ">=3.11"
# dependencies = []
# ///
"""Read the v2t keyboard debug log (#162) and report where typing went wrong.

    uv run ios/tools/kb_log_report.py ~/.v2t/eval/kb-logs/<folder>   # a folder from fetch_kb_log.sh
    uv run ios/tools/kb_log_report.py keyboard.jsonl [--json]         # a file, e.g. from the app's Export

Reports:
- autocorrections applied, and how many were taken back (the original picked from the bar, undone as part of
  an address, deleted and typed again, or offered back after a delete and then left);
- likely misses: a word finished, deleted and retyped differently in the same place ("form" -> "from");
- swipes: decoded, typed, kept, replaced from the bar, deleted, and the ones that decoded to nothing;
- suggestion bar taps by slot (left, middle, right), and how many kept the word as typed;
- tap-vs-swipe misreads (#140): swipes made within 350 ms of a tap, or shorter than 300 ms, whose word was
  then deleted or replaced; and fingers typed early by rollover;
- keys per second while typing (bursts with no gap over 2 s);
- touch delivery: how long after the touch the keyboard acted on it, for touches within 30 pt of a screen edge
  (where iOS holds touches back for its own edge gestures) against the rest;
- bar time: from a character key to the suggestion bar it leads to, which is the keyboard's own work per key
  (the engine and the suggestions), against the 8 ms of one frame at 120 Hz;
- the frame trial (`drawn` lines, FrameTrial): the two kinds of opening side by side, for lag, late updates and lost taps;
- edit time (`kt` lines): the keyboard's own handling of each key, split into the engine and the document, the
  bar's words and the bold slot, by kind (key, delete, pick, swipe-apply, emoji);
- frame time (`frame` lines): from a finger's lift to the first frame showing what it typed, an estimate read
  from a display link (the host app draws the typed text itself, maybe a frame later); from the start of the
  keyboard's handling to that frame; and the display link's frame period, which says whether the keyboard's
  frames ran at 120 Hz or 60 Hz (#237);
- from touch to letter: fingers that landed on the keys, letters they should have typed, letters typed, letters
  sent to the app, and letters the app's text did not keep (each `key` line has the length of the text before the
  cursor), so a missing letter shows at the step that lost it. Counts only;
- dictation start: from the mic key to the keyboard showing the recording panel (`dictation-state` listening);
- exercises (the app's Debugging › Typing exercise, `exercise` lines): for the keyboard's events while each
  sentence was on screen, the words that ended up different from the sentence, whether autocorrect made the
  sentence's word or another, keys per second, and per letter where the finger landed against the key's centre
  and which neighbouring key it hit instead.

The log's events are described in ios/README.md ("Keyboard debug log").
"""

from __future__ import annotations

import argparse
import json
import bisect
import statistics
import sys
import unicodedata
from collections import Counter, defaultdict
from dataclasses import dataclass, field
from datetime import datetime
from pathlib import Path

SLOTS = ["left", "middle", "right"]
FAST_TYPING_MS = 350  # TouchArbiter.fastTypingWindow
SHORT_SWIPE_MS = 300
BURST_GAP_MS = 2000
CORRECTION_RETYPE_MS = 60_000  # deleting and retyping a corrected word at the same position within 60 s counts as taken back (#171)
FRAME_MS = 8  # one frame at 120 Hz: per-key work over this can hold up the next touch
LOST_GAP = 1.5  # a gap this many times the word's other gaps, where a letter is missing, has room for a tap
EDGE_PT = 30  # iOS's edge gestures hold back touches this close to the left and right screen edges
# actions that type or edit, as KeyboardViewController logs them; shift, pages and the globe do neither
TYPING_ACTS = {"space", "returnKey", "tab"}
EDITING_ACTS = TYPING_ACTS | {"delete", "deleteWord"}
CHARACTER_PAGES = ("letters", "numbers", "symbols")  # a character key's id is its page and character: "letters-a"
HOST_CHARS = 160  # host lines count the text before the cursor up to this many characters
APP_EDIT_MS = 1000  # a host line this long after our last edit is the user or the app, not our letter arriving
APP_SHORT = 3  # text shorter than expected by more than this is the app's own change, not lost letters
ZWJ = "\u200d"


def is_character_key(key: str | None) -> bool:
    """Not the keys that turn the page: "numbers" and "symbols", and the iPad's "numbers-right" and "symbols-right"."""
    page, _, character = str(key or "").partition("-")
    return page in CHARACTER_PAGES and character not in ("", "right")


class AppText:
    """How long the app's text before the cursor should be after our edits, against how long it was. An app can be a
    letter behind for a moment, so letters count as missing once two readings in a row are short, and stop counting
    if the text catches up."""

    def __init__(self) -> None:
        self.checks = self.missing = self.unclear = 0
        self.forget()

    def forget(self) -> None:
        self.expected: int | None = None
        self.short = self.counted = 0
        self.edited = float("-inf")

    def insert(self, ev: dict, t: float) -> None:
        text = ev.get("text", "")
        if any(unicodedata.category(c) in ("So", "Sk", "Mn", "Cf") for c in text):  # an emoji's length is not certain
            self.forget()
        elif self.expected is not None:
            self.expected += len(text) or ev.get("chars", 0)
        self.edited = t

    def delete(self, t: float) -> None:
        if self.expected is not None:
            self.expected -= 1
        self.edited = t

    def host(self, chars: int, t: float, moved: bool) -> None:
        if chars >= HOST_CHARS:
            return
        if self.expected is not None and chars != self.expected and (moved or t - self.edited > APP_EDIT_MS):
            # the cursor went back a letter or two right after we typed: a tap, or a letter the app did not keep
            self.unclear += t - self.edited <= APP_EDIT_MS and 0 < self.expected - chars <= APP_SHORT
            self.forget()
        self.read(chars)

    def key(self, before: int) -> None:
        if before < 0:  # the app did not say
            self.forget()
            return
        self.checks += self.expected is not None
        self.read(before)

    def read(self, chars: int) -> None:
        short = 0 if self.expected is None else self.expected - chars
        if short < 0 and -short <= self.counted:  # it was only late
            self.missing += short
            self.counted += short
            short = 0
        elif not 0 <= short <= APP_SHORT:
            self.counted = short = 0
        else:
            gone = min(short, self.short)
            self.missing += gone
            self.counted += gone
            short -= gone
        self.short = short
        self.expected = chars + short


def is_extender(ch: str) -> bool:
    """A code point that belongs to the character before it: combining marks, variation selectors, skin tones,
    the keycap mark."""
    return (unicodedata.category(ch) in ("Mn", "Me") or "\ufe00" <= ch <= "\ufe0f" or "\U0001f3fb" <= ch <= "\U0001f3ff"
            or ch == "\u20e3" or "\U000e0020" <= ch <= "\U000e007f")  # tags: the England, Scotland and Wales flags


def drop_last_character(text: str) -> str:
    """Removes the last user-perceived character, as UITextDocumentProxy.deleteBackward does (a Swift Character),
    near enough for emoji: a toned or joined emoji, a flag, an accented letter."""
    if not text:
        return text
    last = text[-1]
    text = text[:-1]
    while text and is_extender(last):
        last = text[-1]
        text = text[:-1]
    while len(text) >= 2 and text[-1] == ZWJ:  # a joined sequence goes as one: the joiner, its extenders, its base
        text = text[:-1]
        while text and is_extender(text[-1]):
            text = text[:-1]
        text = text[:-1]
    if "\U0001f1e6" <= last <= "\U0001f1ff" and text and "\U0001f1e6" <= text[-1] <= "\U0001f1ff":
        text = text[:-1]  # a flag is two regional indicators
    return text


def read_events(path: Path) -> list[dict]:
    """Every event in the file, or in a folder's keyboard.1.jsonl then keyboard.jsonl, oldest first, then the typing
    exercise's exercises.1.jsonl and exercises.jsonl (the app's Export appends them the same way)."""
    names = ("keyboard.1.jsonl", "keyboard.jsonl", "exercises.1.jsonl", "exercises.jsonl")
    files = [path] if path.is_file() else [p for p in (path / n for n in names) if p.exists()]
    if not files:
        files = sorted(path.glob("*.jsonl"))
    events = []
    for f in files:
        # lines end at LF only: a typed U+2028 stays inside its JSON string
        for raw in f.read_bytes().split(b"\n"):
            try:
                line = raw.decode("utf-8").strip()
                if line:
                    events.append(json.loads(line))
            except (UnicodeDecodeError, json.JSONDecodeError):
                pass  # a line cut short by the keyboard being killed mid-write
    return events


@dataclass
class Swipe:
    t: float
    word: str | None
    candidates: list
    applied: bool
    ms: float | None = None  # how long the finger was down
    after_tap_ms: float | None = None  # since the last tap lifted
    outcome: str = "kept"  # kept, replaced, deleted, not typed, empty


@dataclass
class Report:
    events: int = 0
    span_s: float = 0
    sessions: int = 0
    skipped_fields: Counter = field(default_factory=Counter)
    corrections: int = 0
    corrections_reverted: Counter = field(default_factory=Counter)
    correction_examples: list = field(default_factory=list)
    reverted_examples: list = field(default_factory=list)
    misses: list = field(default_factory=list)
    swipes: list = field(default_factory=list)
    picks: Counter = field(default_factory=Counter)
    picks_as_typed: int = 0
    picks_emoji: int = 0
    rollovers: int = 0
    multi_finger_downs: int = 0
    taps: int = 0
    kps: list = field(default_factory=list)
    keys: int = 0
    # ms from the touch to the keyboard acting on it, by "edge" or "middle": a character key acts when the
    # finger lifts, delete when it lands
    key_delivery: dict = field(default_factory=lambda: {"edge": [], "middle": []})
    delete_delivery: dict = field(default_factory=lambda: {"edge": [], "middle": []})
    bar_ms: list = field(default_factory=list)  # from a character key to the bar it leads to
    # kt lines by kind: {"key": {"ms": [...], "engine": [...], "bar": [...], "bold": [...]}}
    edit_ms: dict = field(default_factory=lambda: defaultdict(lambda: defaultdict(list)))
    frame_ms: dict = field(default_factory=lambda: defaultdict(list))  # frame lines' fromLift by kind
    frame_late: Counter = field(default_factory=Counter)  # frame lines 1 s or more after their lift, by kind
    frame_edit_ms: dict = field(default_factory=lambda: defaultdict(list))  # frame lines' fromEdit by kind
    contacts: int = 0  # touch lines: fingers the keyboard's window saw lift
    contacts_cancelled: int = 0
    contact_radius: dict = field(default_factory=lambda: defaultdict(list))  # on the keys: "reached" them, or "not"
    # drawn lines: UIKit's updates while the frame trial (FrameTrial) watched them
    drawn_ms: list = field(default_factory=list)
    drawn_spare: list = field(default_factory=list)
    drawn_immediate: int = 0
    updates: int = 0
    updates_missed: int = 0
    frame_period_ms: list = field(default_factory=list)  # frame lines' period: the display link's frame length
    # the same periods by the phone's state then (appear and power lines): "Low Power Mode", "thermal fair", "normal"
    frame_period_by_state: dict = field(default_factory=lambda: defaultdict(list))
    mic_to_panel_ms: list = field(default_factory=list)
    decode_ms: list = field(default_factory=list)  # swipe lines' decodeMs: the decoder's own time per swipe
    # autocorrections that put back one letter: (typed, corrected, letter, the gap where it is missing over the
    # word's other gaps); a long gap there means the finger likely tapped and the touch never reached the keys
    dropped: list = field(default_factory=list)
    stray: Counter = field(default_factory=Counter)  # stray lines: touches that landed off the keys, by view
    lost: Counter = field(default_factory=Counter)  # lost lines: touches on the keys the keys never got, by recognisers
    lost_cancelled: int = 0  # of those, how many iOS cancelled
    # from touch to letter: fingers on the keys, those with no lift logged, letters they should have typed, key
    # lines, and key lines that sent the app nothing
    touches: int = 0
    touches_cancelled: int = 0
    touches_unfinished: int = 0
    letters_due: int = 0
    letters_typed: int = 0
    letters_unsent: int = 0
    app_checks: int = 0  # key lines whose text length could be compared with what was sent
    app_missing: int = 0  # letters sent that the app's text did not keep
    app_unclear: int = 0  # times the cursor went back right after a letter: a tap, or a letter not kept
    exercises: ExerciseReport | None = None


@dataclass
class TrackedCorrection:
    """An autocorrection placed in the current field, matched by position and time rather than over the whole log (#171)."""
    start: int
    t: float
    frm: str
    to: str
    finished: bool = False
    offered_left: bool = False
    reverted_by_kb: bool = False


class Document:
    """The text before the cursor as the keyboard's own edits and the host's reports leave it, with the words
    finished in it and any autocorrections at their positions, to find words deleted and retyped differently."""

    def __init__(self) -> None:
        self.text = ""
        self.finished: list[tuple[int, str]] = []  # (start, word) of words followed by a space
        self.deleted: dict[int, str] = {}  # start -> word deleted at that position, waiting to be retyped
        self.corrections: dict[int, TrackedCorrection] = {}  # start -> autocorrection at that position in this field
        self.pending_correction: TrackedCorrection | None = None
        self.last_correction: TrackedCorrection | None = None

    def reset(self, before: str) -> None:
        self.text = before
        self.finished = []
        self.deleted = {}
        self.corrections = {}
        self.pending_correction = None
        self.last_correction = None

    def record_correction(self, t: float, frm: str, to: str) -> TrackedCorrection:
        c = TrackedCorrection(start=-1, t=t, frm=frm, to=to)
        low_text, low_to = self.text.lower(), to.lower()
        if low_to and low_text.endswith(low_to):
            pos = len(self.text) - len(to)
            if pos == 0 or not (self.text[pos - 1].isalnum() or self.text[pos - 1] in "'’"):
                c.start = pos
                self.corrections[pos] = c
                self.last_correction = c
                self.pending_correction = None
                return c
        self.pending_correction = c
        self.last_correction = c
        return c

    def find_correction(self, frm: str, to: str) -> TrackedCorrection | None:
        key = (frm.lower(), to.lower())
        matches = [c for pos, c in self.corrections.items() if pos <= len(self.text) and (c.frm.lower(), c.to.lower()) == key]
        if matches:
            return max(matches, key=lambda c: (c.start, c.t))
        if self.last_correction is not None and (self.last_correction.frm.lower(), self.last_correction.to.lower()) == key:
            return self.last_correction
        return None

    def insert(self, s: str, t: float) -> list[tuple[str, str, TrackedCorrection | None]]:
        """Inserts `s` and returns each (old, new, matching_correction) where a deleted word was retyped differently
        at the same position."""
        replaced: list[tuple[str, str, TrackedCorrection | None]] = []
        for ch in s:
            if ch in " \n\t,.!?;:":
                start = len(self.text)
                while start > 0 and (self.text[start - 1].isalnum() or self.text[start - 1] in "'’"):
                    start -= 1
                word = self.text[start:]
                if word:
                    old = self.deleted.pop(start, None)
                    existing = self.corrections.get(start)
                    just_finished = existing is not None and not existing.finished and existing.to.lower() == word.lower()
                    if just_finished:
                        existing.finished = True
                        if old is not None and old.lower() != word.lower():
                            replaced.append((old, word, None))
                    elif old is not None:
                        c = self.corrections.pop(start, None)
                        if old.lower() != word.lower():
                            matched = (c if c is not None
                                       and c.finished
                                       and c.to.lower() == old.lower()
                                       and c.frm.lower() == word.lower()
                                       and (c.reverted_by_kb or 0 <= t - c.t <= CORRECTION_RETYPE_MS)
                                       else None)
                            replaced.append((old, word, matched))
                    if self.pending_correction is not None:
                        if word.lower() == self.pending_correction.to.lower():
                            self.pending_correction.start = start
                            self.pending_correction.finished = True
                            self.corrections[start] = self.pending_correction
                        self.pending_correction = None
                    elif not just_finished and old is None and existing is not None and existing.to.lower() != word.lower():
                        del self.corrections[start]
                    self.finished.append((start, word))
            self.text += ch
        return replaced

    def move(self, by: int) -> None:
        """The space-bar trackpad moved the cursor (the host sends no update for it). Left: the text before the
        cursor is known, it gets shorter. Right: the characters passed are unknown, so start again from nothing."""
        if by < 0:
            for _ in range(-by):
                self.text = drop_last_character(self.text)
            n = len(self.text)
            self.deleted = {k: v for k, v in self.deleted.items() if k <= n}
            self.corrections = {k: v for k, v in self.corrections.items() if k <= n}
            self.finished = [(st, w) for st, w in self.finished if st + len(w) <= n]
            self.pending_correction = None
        else:
            self.reset("")

    def delete(self) -> None:
        if not self.text:
            return
        self.text = drop_last_character(self.text)
        n = len(self.text)
        while self.finished and self.finished[-1][0] + len(self.finished[-1][1]) > n:
            start, word = self.finished.pop()
            if n <= start:  # the whole word went, not just its last letters
                self.deleted[start] = word
            else:
                self.deleted.setdefault(start, word)
        self.corrections = {k: v for k, v in self.corrections.items() if k <= n}


# The phone keyboard's letter rows, as KeyboardLayout.buildPhone lays them out (Layout.swift): side inset, key height,
# row pitch and top inset, upright (Metrics.phone) and on its side (.phoneLandscape). The top row starts at the inset;
# the middle and bottom rows of letters are centred.
PHONE_GAP = 6
PHONE_UPRIGHT, PHONE_SIDEWAYS = (3, 42, 54, 8), (4, 32, 40, 5)
WALL_SLACK_S = 120  # how far apart the keyboard's and the exercise's uptime anchors may be and still be one boot


def phone_letter_centres(width: float, language: str = "en") -> tuple[dict[str, tuple[float, float]], float]:
    """Each letter key's centre on the iPhone keyboard of this width, and the width of one letter key."""
    side, key_h, pitch, top = PHONE_SIDEWAYS if width > 500 else PHONE_UPRIGHT  # the widest iPhone is 440 pt upright
    u = (width - 2 * side - 9 * PHONE_GAP) / 10
    rows = ["qwertyuiop", "asdfghjklñ" if language == "es" else "asdfghjkl", "zxcvbnm"]
    centres = {}
    for r, letters in enumerate(rows):
        n = len(letters)
        x0 = side if r == 0 else (width - (n * u + (n - 1) * PHONE_GAP)) / 2
        for i, ch in enumerate(letters):
            centres[ch] = (x0 + i * (u + PHONE_GAP) + u / 2, top + r * pitch + key_h / 2)
    return centres, u


def words(s: str) -> list[str]:
    """A sentence's words without the punctuation around them, curly apostrophes made straight, as the app
    compares them (TypingExerciseLog.words)."""
    out = []
    for w in s.replace("’", "'").split():
        i, j = 0, len(w)
        while i < j and unicodedata.category(w[i])[0] in "PS":
            i += 1
        while j > i and unicodedata.category(w[j - 1])[0] in "PS":
            j -= 1
        if i < j:
            out.append(w[i:j])
    return out


def wrong_words(target: str, typed: str) -> list[tuple[str, str]]:
    """The sentence's words that ended up different, as (target, typed): paired in order when the counts match,
    otherwise the whole sentence as one pair (TypingExerciseLog.wrongWords)."""
    t, y = words(target), words(typed)
    if len(t) != len(y):
        return [] if t == y else [(target, typed)]
    return [(a, b) for a, b in zip(t, y) if a != b]


def epoch(iso: str | None) -> float | None:
    try:
        return datetime.fromisoformat(str(iso).replace("Z", "+00:00")).timestamp()
    except ValueError:
        return None


@dataclass
class ExerciseReport:
    sentences: int = 0
    words: int = 0
    wrong: list = field(default_factory=list)  # (target word, typed word)
    corrections: Counter = field(default_factory=Counter)  # "to target", "other word", "not placed"
    correction_examples: list = field(default_factory=list)
    offsets: dict = field(default_factory=lambda: defaultdict(list))  # letter -> [(dx, dy)] in key widths
    hits: Counter = field(default_factory=Counter)  # (meant, hit) for a tap that typed another letter
    kps: list = field(default_factory=list)  # one a sentence


class ExerciseWindow:
    """The keyboard's events while one sentence was on screen, lined up with the sentence. The field starts empty,
    so the text before the cursor is known from the keyboard's own edits, and a word's place in it says which of
    the sentence's words it is meant to be. A word continued after deleting back into it, or typed after the host
    moved the cursor, has no such place and is left out, and so is every word of a sentence that ended up with a
    different number of words (one left out or run together moves every word after it)."""

    def __init__(self, ex: dict, rep: ExerciseReport) -> None:
        self.target = words(ex.get("target", ""))
        self.rep = rep
        self.doc = ""
        self.known = len(words(ex.get("typed", ""))) == len(self.target)
        self.word: list[tuple[str, list | None]] = []
        self.word_at = 0
        self.word_clean = True
        self.downs: dict = {}
        self.taps: list[tuple[str, list]] = []  # letter keys tapped, with where the finger landed, until typed
        self.keys: list[float] = []

    def take_tap(self, letter: str) -> tuple:
        """The oldest tap on `letter`'s key not yet typed, with the keyboard it landed on; taps before it went
        without a key line (a slide to an accent, a swipe) and are dropped."""
        for i, tap in enumerate(self.taps):
            if tap[0] == letter:
                del self.taps[: i + 1]
                return tap[1:]
        return (None, None, 1.0)

    def finish_word(self) -> None:
        word, self.word = self.word, []
        if not word or not self.word_clean or not self.known or self.word_at >= len(self.target):
            self.word_clean = True
            return
        meant_word = self.target[self.word_at]
        if len(meant_word) == len(word):
            for meant, (hit, p, centres, u) in zip(meant_word.lower(), ((c.lower(), p, cs, u) for c, p, cs, u in word)):
                if meant == hit:
                    if centres and p and meant in centres:
                        cx, cy = centres[meant]
                        self.rep.offsets[meant].append(((p[0] - cx) / u, (p[1] - cy) / u))
                elif meant.isalpha() and hit.isalpha():
                    self.rep.hits[(meant, hit)] += 1

    def event(self, ev: dict, centres: dict | None, u: float) -> None:
        e = ev.get("e")
        if e == "down":
            # the landing point with the keys it landed on: the keyboard may be resized before the finger lifts
            self.downs[ev.get("n")] = (ev.get("p"), centres, u)
        elif (e == "up" and ev.get("verdict") == "tap") or e == "rollover":
            k = str(ev.get("key", ""))
            if k.startswith("letters-"):
                p, cs, w = self.downs.get(ev.get("n")) or (None, centres, u)
                self.taps.append((k.removeprefix("letters-"), *((p, cs, w) if p else (ev.get("p"), centres, u))))
        elif e == "key" and ev.get("search"):
            self.take_tap(str(ev.get("text", "")).lower())  # typed into emoji search: its touch is not the document's
        elif e == "key":
            text = str(ev.get("text", ""))
            self.keys.append(ev.get("t", 0))
            if len(text) == 1 and (text.isalpha() or text in "'’"):
                if not self.word:
                    self.word_at = len(words(self.doc))
                    # letters straight after a letter already in the field continue a word deleted back into
                    self.word_clean = not self.doc or self.doc[-1].isspace() or not self.doc[-1].isalnum()
                self.word.append((text, *self.take_tap(text.lower())))
            else:
                self.finish_word()
        elif e == "act" and not ev.get("search"):
            a = ev.get("a")
            if a in TYPING_ACTS:
                self.keys.append(ev.get("t", 0))
                self.finish_word()
            elif a in ("delete", "deleteWord"):
                self.keys.append(ev.get("t", 0))
                if self.word:
                    self.word.pop()
                    self.word_clean = False
        elif e in ("swiped", "pick", "emoji"):
            self.finish_word()
        elif e == "ins":
            self.doc += ev["text"] if "text" in ev else "█" * ev.get("chars", 0)
            if "text" not in ev:  # dictated text, logged by length only: where its words end is unknown
                self.known = False
        elif e == "del":
            self.doc = drop_last_character(self.doc)
        elif e == "host":
            self.doc = "█" * ev.get("chars", 0)
            if ev.get("chars", 0):  # the field changed some other way than the app clearing it
                self.known = False
        elif e == "cursor":
            self.known = False
        elif e == "autocorrect":
            # logged once the keyboard has put the correction in, before the space or mark that ended the word:
            # the correction is the last word in the field (hand-written logs may name it first: the word typed)
            frm, to = ev.get("from"), ev.get("to")
            done = words(self.doc)
            at = len(done) - 1
            if frm is None or to is None or not self.known or not done or [done[-1]] not in (words(to), words(frm)) or at >= len(self.target):
                how = "not placed"
            else:
                how = "to target" if words(to) == [self.target[at]] else "other word"
            self.rep.corrections[how] += 1
            if len(self.rep.correction_examples) < 20:
                self.rep.correction_examples.append(f"{frm} -> {to} ({how})")


def analyse_exercises(events: list[dict], exercises: list[dict]) -> ExerciseReport:
    """Lines each exercise sentence up with the keyboard events between its `t` and `end`."""
    rep = ExerciseReport()
    exercises = sorted(exercises, key=lambda x: x.get("t", 0))
    windows: dict[int, ExerciseWindow] = {}
    # the phone's boots: exercises grouped by their uptime anchor (the wall time at uptime 0), each group's windows
    # in uptime order, since two boots can have sentences at the same uptime
    boots: list[tuple[float | None, list[int]]] = []
    for i, x in enumerate(exercises):
        w = epoch(x.get("wall"))
        a = w - x.get("t", 0) / 1000 if w is not None else None
        same = next((b for b in boots if (a is None) == (b[0] is None) and (a is None or abs(b[0] - a) <= WALL_SLACK_S)), None)
        if same is None:
            boots.append((a, [i]))
        else:
            same[1].append(i)
    for x in exercises:
        rep.sentences += 1
        rep.words += len(words(x.get("target", "")))
        rep.wrong += wrong_words(x.get("target", ""), x.get("typed", ""))
    centres, u, anchor, language = None, 1.0, None, "en"
    for ev in events:
        t = ev.get("t", 0)
        if ev.get("e") == "appear":
            w = epoch(ev.get("wall"))
            anchor = w - t / 1000 if w is not None else None  # the wall time at uptime 0: one per boot
            language = ev.get("layout", "en")
        if ev.get("e") in ("appear", "page"):
            # the keyboard's letter centres, and one letter key's width: a page line carries the width and form
            # again when the keyboard is resized (an iPad's floating keyboard); iPad layouts get none
            phone = ev.get("form", "phone") == "phone" and ev.get("width")
            centres, u = phone_letter_centres(ev["width"], language) if phone else (None, 1.0)
        i = None
        for a, members in boots:
            if anchor is not None and a is not None and abs(a - anchor) > WALL_SLACK_S:
                continue  # the same uptime in another boot of the phone
            j = bisect.bisect_right([exercises[k].get("t", 0) for k in members], t) - 1
            if j >= 0 and t <= exercises[members[j]].get("end", 0):
                i = members[j]
                break
        if i is None:
            continue
        x = exercises[i]
        if i not in windows:
            windows[i] = ExerciseWindow(x, rep)
        windows[i].event(ev, centres, u)
    for win in windows.values():
        win.finish_word()  # the last word, ended by Next
        k = win.keys
        if len(k) >= 2 and k[-1] > k[0]:
            rep.kps.append((len(k) - 1) / ((k[-1] - k[0]) / 1000))
    return rep


def analyse(events: list[dict]) -> Report:
    r = Report(events=len(events))
    # the exercise's lines come after the keyboard's in an export, on the same clock: read apart
    exercises = [e for e in events if e.get("e") == "exercise"]
    events = [e for e in events if e.get("e") != "exercise"]
    if exercises:
        r.exercises = analyse_exercises(events, exercises)
    if not events:
        return r
    doc = Document()
    open_swipe: Swipe | None = None  # the last swipe's word, until it is kept or lost
    swipe_end = 0  # where the open swipe's word ends in the document
    pending_offer: tuple[dict, TrackedCorrection | None] | None = None
    last_bar: dict | None = None
    last_tap_up: float | None = None
    # lifted swipes waiting for their decode: matched by gesture number `n` when logged (#171), with a FIFO queue
    # kept for older logs whose `swipe` lines carry no `n`
    swipe_lifts: list[dict] = []
    swipe_lifts_by_n: dict[int, dict] = {}
    last_t: float | None = None
    segment_start = events[0].get("t", 0)
    key_times: list[float] = []
    width = 0.0  # the keyboard's width, from the session's appear line
    lifted: tuple[float, str] | None = None  # a tapped character key's lift, until its key line
    delete_down: tuple[float, str] | None = None  # delete's touch, until its first act line
    key_at: float | None = None  # a character key, until the bar line it leads to
    rolled = False  # a finger typed early by rollover: the keys that follow its lift are not one touch's
    mic_at: float | None = None  # the mic key, until the panel shows or the state moves on
    phone_state: str | None = None  # from appear and power lines that carry lowPower and thermal
    word_downs: list[tuple[float, str]] = []  # the letter keys touched since the last other key: (t, letter)
    last_word: list[tuple[float, str]] = []  # the word before, which autocorrect may be about
    down_now: set[int] = set()  # fingers whose lift is not logged yet
    unsent = False  # a key line with nothing sent to the app yet
    app = AppText()

    def zone(ev: dict) -> str | None:
        p = ev.get("p")
        if not width or not p:
            return None
        return "edge" if p[0] < EDGE_PT or p[0] > width - EDGE_PT else "middle"

    def settle_swipe(outcome: str) -> None:
        nonlocal open_swipe
        if open_swipe is not None:
            open_swipe.outcome = outcome
            open_swipe = None

    for ev in events:
        e, t = ev.get("e"), ev.get("t", 0)
        # Swipe decodes are logged at their original lift timestamp (`liftedAt`), so a slow decode or one returning
        # after a skipped field can sit >1 s behind `last_t` without indicating a reboot (#171, roborev #19563).
        backdated_swipe = e == "swipe" and last_t is not None and t < last_t
        if not backdated_swipe and last_t is not None and t < last_t - 1000:
            # uptime went back: the phone restarted. Times before and after cannot be compared
            r.span_s += (last_t - segment_start) / 1000
            segment_start = t
            key_times.append(float("nan"))  # ends the typing burst
            last_tap_up = None
            swipe_lifts.clear()
            swipe_lifts_by_n.clear()
            doc.reset("")
            pending_offer = None
        if not backdated_swipe:
            last_t = t
        if e in ("key", "act", "appear"):
            r.letters_unsent += unsent
            unsent = False
        if e == "ins":
            unsent = False
            app.insert(ev, t)
        elif e == "del":
            app.delete(t)
        elif e == "host":
            app.host(ev.get("chars", 0), t, moved=ev.get("kind") == "selection")
        elif e in ("appear", "field", "skip", "cursor"):
            app.forget()
        elif e == "key":
            r.letters_typed += 1
            if not ev.get("search"):  # emoji search types into the keyboard's own field
                unsent = True
                if "before" in ev:
                    app.key(ev["before"])
        if e == "appear" or (e == "power" and "lowPower" in ev):
            phone_state = phone_state_name(ev) if "lowPower" in ev else None
        if e == "appear":
            r.sessions += 1
            width = ev.get("width", 0.0)
            lifted = delete_down = key_at = None
            r.touches_unfinished += len(down_now)  # a new keyboard numbers its fingers afresh
            down_now.clear()
            doc.reset("")
            pending_offer = None
        elif e == "skip":
            r.skipped_fields[ev.get("reason", "?")] += 1
            swipe_lifts.clear()  # legacy FIFO: decodes without gesture ids land unrecorded while paused
            doc.reset("")
            pending_offer = None
        elif e == "host":
            # the keyboard logs only how much text is before the cursor: a placeholder keeps positions right
            doc.reset("█" * ev.get("chars", 0))
            settle_swipe("kept")
            key_at = None
            pending_offer = None
        elif e == "ins":
            # dictation is logged by length only: a placeholder keeps the positions right and forms no word
            for old, new, corr in doc.insert(ev["text"] if "text" in ev else "█" * ev.get("chars", 0), t):
                if corr is None:
                    r.misses.append((old, new))
                elif not corr.reverted_by_kb:
                    r.corrections_reverted["retyped"] += 1
                    if corr.offered_left:  # offered back, left, then typed again: one taking back, not two
                        r.corrections_reverted["offered, left"] -= 1
                        if r.corrections_reverted["offered, left"] == 0:
                            del r.corrections_reverted["offered, left"]
            if open_swipe is not None and "text" in ev and ev["text"] != open_swipe.word:
                # a letter or a space after the swiped word: it stays (a pick or delete settles it otherwise)
                if any(c.isalnum() or c.isspace() for c in ev["text"]):
                    settle_swipe("kept")
        elif e == "del":
            doc.delete()
            if open_swipe is not None and len(doc.text) < swipe_end:  # into the word, not just a mark after it
                settle_swipe("deleted")
        elif e == "cursor":
            doc.move(ev.get("by", 0))
            settle_swipe("kept")
            key_at = None
        elif e == "kt":
            for part in ("ms", "sent", "engine", "bar", "bold"):
                if isinstance(ev.get(part), (int, float)):
                    r.edit_ms[ev.get("kind", "key")][part].append(ev[part])
        elif e == "frame":
            if isinstance(ev.get("fromLift"), (int, float)) and ev["fromLift"] >= 0:
                # a second or more is a stall, not a frame: counted apart so it shows rather than skewing the spread
                if ev["fromLift"] < 1000:
                    r.frame_ms[ev.get("kind", "key")].append(ev["fromLift"])
                else:
                    r.frame_late[ev.get("kind", "key")] += 1
            if isinstance(ev.get("fromEdit"), (int, float)) and 0 <= ev["fromEdit"] < 1000:
                r.frame_edit_ms[ev.get("kind", "key")].append(ev["fromEdit"])
            if isinstance(ev.get("period"), (int, float)) and ev["period"] > 0:
                r.frame_period_ms.append(ev["period"])
                if phone_state:
                    r.frame_period_by_state[phone_state].append(ev["period"])
        elif e == "act" and ev.get("a") == "mic":
            mic_at = t
        elif e == "dictation-state":
            if mic_at is not None and ev.get("state") == "listening" and 0 <= t - mic_at < 10_000:
                r.mic_to_panel_ms.append(t - mic_at)
            if ev.get("state") != "idle":
                mic_at = None
        elif e == "key" or (e == "act" and ev.get("a") in TYPING_ACTS):
            r.keys += 1
            key_times.append(t)
            if e == "key" and lifted is not None and 0 <= t - lifted[0] < 500:
                r.key_delivery[lifted[1]].append(t - lifted[0])
            lifted = None
            key_at = t if e == "key" else None
        elif e == "act" and ev.get("a") == "delete":
            if delete_down is not None and 0 <= t - delete_down[0] < 500:  # the first delete, not a held one's repeats
                r.delete_delivery[delete_down[1]].append(t - delete_down[0])
            delete_down = None
            key_at = None  # the bar a delete brings back is not the last character's
        elif e == "stray":
            r.stray[ev.get("in", "?")] += 1
        elif e == "touch":
            r.contacts += 1
            r.contacts_cancelled += bool(ev.get("cancelled"))
            if ev.get("reached") is not None:  # it landed on the keys
                r.contact_radius["reached" if ev["reached"] else "not"].append(ev.get("radius", 0))
        elif e == "drawn":
            r.updates += ev.get("updates", 0)
            r.updates_missed += ev.get("missed", 0)
            r.drawn_immediate += bool(ev.get("immediate"))
            r.drawn_spare.append(ev.get("spare", 0))
            if isinstance(ev.get("fromLift"), (int, float)) and 0 <= ev["fromLift"] < 1000:
                r.drawn_ms.append(ev["fromLift"])
        elif e == "lost":
            r.lost[ev.get("by") or "none"] += 1
            r.lost_cancelled += bool(ev.get("cancelled"))
        elif e == "down":
            if ev.get("n") is not None:
                swipe_lifts_by_n.pop(ev["n"], None)  # a fresh keyboard process reusing gesture numbers drops any stale entry
                down_now.add(ev["n"])
            r.touches += 1
            letter = str(ev.get("key", "")).removeprefix("letters-")
            if len(letter) == 1 and letter.isalpha() and letter != ev.get("key"):  # iPad's "letters-." ends a word
                word_downs.append((t, letter))
            elif word_downs:
                last_word, word_downs = word_downs, []
            if ev.get("fingers", 0) > 1:  # counts the finger landing too
                r.multi_finger_downs += 1
            z = zone(ev)
            delete_down = (t, z) if ev.get("key") == "delete" and z else None
        elif e == "up":
            z = zone(ev)
            lifted = (t, z) if ev.get("verdict") == "tap" and is_character_key(ev.get("key")) and z and not rolled else None
            down_now.discard(ev.get("n"))
            r.touches_cancelled += ev.get("verdict") == "cancelled"
            if ev.get("verdict") in ("tap", "accent", "slide"):
                r.letters_due += is_character_key(ev.get("liftKey" if ev["verdict"] == "slide" else "key"))
            rolled = False
            if ev.get("verdict") == "tap":
                r.taps += 1
                last_tap_up = t
            elif ev.get("verdict") == "swipe":
                n = ev.get("n")
                lift = {"n": n, "ms": ev.get("ms"), "after_tap_ms": (t - ev.get("ms", 0) - last_tap_up) if last_tap_up is not None else None}
                swipe_lifts.append(lift)
                if n is not None:
                    swipe_lifts_by_n[n] = lift
        elif e == "rollover":
            r.rollovers += 1
            r.letters_due += is_character_key(ev.get("key"))
            last_tap_up = t
            # the newer finger's lift types the older finger's key first, then its own: neither is timed
            lifted = None
            rolled = True
        elif e == "swipe" and "ignored" in ev:
            if ev.get("n") is not None:
                lift = swipe_lifts_by_n.pop(ev["n"], None)
                if lift is not None and lift in swipe_lifts:
                    swipe_lifts.remove(lift)
            elif swipe_lifts:
                lift = swipe_lifts.pop(0)  # lifted in emoji search, never decoded
                if lift["n"] is not None and swipe_lifts_by_n.get(lift["n"]) is lift:
                    swipe_lifts_by_n.pop(lift["n"], None)
        elif e == "swipe":
            if ev.get("applied"):  # a swipe that typed nothing leaves the last one's word as it was
                settle_swipe("kept")
            if isinstance(ev.get("decodeMs"), (int, float)):
                r.decode_ms.append(ev["decodeMs"])
            cands = ev.get("candidates", [])
            s = Swipe(t=t, word=cands[0]["w"] if cands else None, candidates=cands, applied=bool(ev.get("applied")))
            if ev.get("n") is not None:
                lift = swipe_lifts_by_n.pop(ev["n"], None)
                if lift is not None:
                    s.ms, s.after_tap_ms = lift["ms"], lift["after_tap_ms"]
                    if lift in swipe_lifts:
                        swipe_lifts.remove(lift)
            elif swipe_lifts:
                lift = swipe_lifts.pop(0)
                s.ms, s.after_tap_ms = lift["ms"], lift["after_tap_ms"]
                if lift["n"] is not None and swipe_lifts_by_n.get(lift["n"]) is lift:
                    swipe_lifts_by_n.pop(lift["n"], None)
            if not cands:
                s.outcome = "empty"
            elif not s.applied:
                s.outcome = "not typed"
            r.swipes.append(s)
        elif e == "swiped":
            if r.swipes and r.swipes[-1].applied:
                r.swipes[-1].word = ev.get("word")
                open_swipe = r.swipes[-1]
                swipe_end = len(doc.text)
        elif e == "bar":
            last_bar = ev
            if key_at is not None and 0 <= t - key_at < 500:
                r.bar_ms.append(t - key_at)
            key_at = None
        elif e == "pick":
            slot = ev.get("slot", 0)
            r.picks[SLOTS[slot] if 0 <= slot < 3 else str(slot)] += 1
            if ev.get("emoji"):
                r.picks_emoji += 1
            kinds = (last_bar or {}).get("kinds", [])
            if 0 <= slot < len(kinds) and kinds[slot] == "typed":
                r.picks_as_typed += 1
        elif e == "picked":
            if open_swipe is not None and ev.get("replaced") == open_swipe.word:
                settle_swipe("replaced")
        elif e == "autocorrect":
            r.corrections += 1
            frm, to = ev.get("from"), ev.get("to")
            if frm is not None and to is not None:
                doc.record_correction(t, str(frm), str(to))
            if len(r.correction_examples) < 20:
                r.correction_examples.append(f"{frm} -> {to}")
            # the word just ended by a space, or by a key a quick finger landed before the space lifted
            gap = next(filter(None, (dropped_letter(str(ev.get("from", "")), str(ev.get("to", "")), w) for w in (last_word, word_downs))), None)
            if gap:
                r.dropped.append(gap)
        elif e == "revert-offer":
            frm, to = ev.get("from"), ev.get("to")
            corr = doc.find_correction(str(frm), str(to)) if frm is not None and to is not None else None
            pending_offer = (ev, corr)
        elif e == "revert":
            r.corrections_reverted[ev.get("how", "?")] += 1
            frm, to = ev.get("from"), ev.get("to")
            corr = pending_offer[1] if pending_offer is not None else None
            if corr is None and frm is not None and to is not None:
                corr = doc.find_correction(str(frm), str(to))
            if corr is not None:
                corr.reverted_by_kb = True
            if len(r.reverted_examples) < 20:
                r.reverted_examples.append(f"{frm} -> {to} ({ev.get('how')})")
            pending_offer = None
            continue
        edits = e in ("key", "emoji", "dictation") or (e == "act" and ev.get("a") in EDITING_ACTS) \
            or (e == "pick" and pending_offer is not None and ev.get("word") != pending_offer[0].get("from"))
        if pending_offer is not None and edits:
            # the original was offered back after a delete, and the next thing done was something else
            r.corrections_reverted["offered, left"] += 1
            if pending_offer[1] is not None:
                pending_offer[1].offered_left = True
            pending_offer = None
    settle_swipe("kept")
    if last_t is not None:
        r.span_s += (last_t - segment_start) / 1000

    # keys per second within bursts
    burst: list[float] = []
    for t in key_times + [float("inf")]:
        if burst and not (0 <= t - burst[-1] <= BURST_GAP_MS):  # a gap, or a restart (nan)
            if len(burst) >= 5 and burst[-1] > burst[0]:
                r.kps.append((len(burst) - 1) / ((burst[-1] - burst[0]) / 1000))
            burst = []
        if t == t and t != float("inf"):
            burst.append(t)
    r.touches_unfinished += len(down_now)
    r.letters_unsent += unsent
    r.app_checks, r.app_missing, r.app_unclear = app.checks, app.missing, app.unclear
    return r


def phone_state_name(ev: dict) -> str:
    """What may hold the screen at 60 Hz, from an appear or power line: Low Power Mode, then heat."""
    if ev.get("lowPower"):
        return "Low Power Mode"
    thermal = ev.get("thermal", "nominal")
    return "normal" if thermal == "nominal" else f"thermal {thermal}"


def dropped_letter(typed: str, corrected: str, downs: list[tuple[float, str]]) -> tuple | None:
    """An autocorrection that put back one letter inside the word, with the touches that typed it: (typed,
    corrected, the letter, the gap where it is missing over the median of the word's other gaps). A finger that
    skips a letter keeps its pace (about 1.0); a tap that never reached the keyboard leaves a gap near two."""
    a, b = typed.lower(), corrected.lower().replace("'", "")
    if len(b) != len(a) + 1 or len(a) < 3 or "".join(c for _, c in downs[-len(a):]) != a:
        return None
    # a doubled letter fits either side of its twin ("mesage", "agre"), so which gap it was lost in is unknown, and
    # a letter first or last has no gap to read: both left out rather than guessed
    places = [i for i in range(len(b)) if b[:i] + b[i + 1:] == a]
    if len(places) != 1 or not 0 < places[0] < len(a):
        return None
    at = places[0]
    times = [t for t, _ in downs[-len(a):]]
    gaps = [times[i + 1] - times[i] for i in range(len(a) - 1)]
    others = gaps[:at - 1] + gaps[at:]
    if not others or statistics.median(others) <= 0:
        return None
    return (typed, corrected, b[at], gaps[at - 1] / statistics.median(others))


def trial_sides(events: list[dict]) -> dict[str, list[dict]]:
    """The events of each side of the frame trial: `sooner` openings, which also ask UIKit for sooner frames, and `today`'s."""
    sides: dict[str, list[dict]] = {}
    side = None
    for ev in events:
        if ev.get("e") == "appear":
            side = {True: "sooner", False: "today"}.get(ev.get("sooner"))
        if side:
            sides.setdefault(side, []).append(ev)
    return sides


def trial_json(events: list[dict]) -> dict:
    out = {}
    for side, evs in trial_sides(events).items():
        r = analyse(evs)
        fast = sum(p < 10 for p in r.frame_period_ms)
        out[side] = {"openings": r.sessions, "letters": r.letters_typed, "touches": r.contacts, "never_reached_keys": sum(r.lost.values()),
                     "dropped_letters": len(r.dropped), "lift_to_screen_ms": spread_json(r.drawn_ms), "frames": len(r.frame_period_ms),
                     "frames_at_120": fast, "drawn": len(r.drawn_spare), "shown_at_once": r.drawn_immediate, "letters_late": sum(s < 0 for s in r.drawn_spare),
                     "updates": r.updates, "updates_missed": r.updates_missed}
    return out


def trial_lines(events: list[dict]) -> list[str]:
    t = trial_json(events)
    if not t:
        return []
    out = ["", "Frame trial (every other opening also asks UIKit for sooner frames)"]
    for side, s in sorted(t.items(), reverse=True):  # today's first
        ms = s["lift_to_screen_ms"]
        out += [f"  {side}: {s['openings']} openings, {s['letters']} letters; lift to screen "
                + (f"median {ms['median']:.1f} p95 {ms['p95']:.1f} ms" if ms else "not measured")
                + f"; at 120 Hz {pct(s['frames_at_120'], s['frames'])}, shown at once {pct(s['shown_at_once'], s['drawn'])}",
                f"    edits drawn late {pct(s['letters_late'], s['drawn'])}, updates late {pct(s['updates_missed'], s['updates'])}; "
                f"touches {s['touches']}, never reached the keys {s['never_reached_keys']}, letters autocorrect put back {s['dropped_letters']}"]
    return out


def storage_json(events: list[dict]) -> list[dict]:
    """The `storage` lines (#480): the speech models' space each time the app loaded the model or showed Storage, and the
    keyboard's own compiled copies."""
    out = []
    for ev in events:
        if ev.get("e") != "storage":
            continue
        copies = ev.get("copies", [])
        by_os: dict[str, dict] = {}
        for c in copies:
            o = by_os.setdefault(c.get("os", "?"), {"copies": 0, "mb": 0.0, "unfinished_mb": 0.0})
            o["copies"] += 1
            o["mb"] = round(o["mb"] + c.get("mb", 0), 1)
            o["unfinished_mb"] = round(o["unfinished_mb"] + c.get("unfinished_mb", 0), 1)
        out.append({k: v for k, v in ev.items() if k not in ("t", "e", "copies")} | {"copies_by_os": by_os, "copies": copies})
    return out


def storage_lines(events: list[dict]) -> list[str]:
    lines = storage_json(events)
    if not lines:
        return []
    out = ["", "Speech model storage (MB)"]
    for s in lines:
        load = f", loaded in {s['load_s']:.1f} s" + ("" if s.get("loaded_before") else " for the first time") if s.get("load_s") is not None else ""
        block = f", Delete off: {s['delete_block']}" if s.get("delete_block") else ""
        out.append(f"  {s.get('wall', '?')} build {s.get('version', '?')} ({s['why']}{load}{block}): {s.get('mb', '')}")
        out += [f"    {p['what']} {p['mb']}" + "".join(f"; {i['folder']} since {i.get('made', '?')[:10]}" for i in p.get("in", [])) for p in s.get("parts", [])]
        out += [f"    compiled on iOS {os}: {o['copies']} copies, {o['mb']}" + (f", unfinished {o['unfinished_mb']}" if o["unfinished_mb"] else "")
                for os, o in s["copies_by_os"].items()]
    newest = lines[-1]
    out.append("  the last line's copies, biggest first: id, MB, made, last read")
    out += [f"    {c.get('id')} {c.get('mb')} {c.get('made', '?')} {c.get('read', '?')}" for c in newest["copies"][:20]]
    return out


def window(events: list[dict], after: str | None = None, before: str | None = None) -> list[dict]:
    """The keyboard sessions opened at or after `after` and before `before` (ISO 8601, as an appear line's wall), and
    the exercise lines written in that time: a timing run's own, in a log that holds the phone's earlier typing too.
    The keyboard's lines are cut by position, which is their order in the files, since uptime starts again at each
    boot of the phone."""
    lo, hi = epoch(after) if after else float("-inf"), epoch(before) if before else float("inf")
    keyboard = [e for e in events if e.get("e") != "exercise"]
    opened = [i for i, e in enumerate(keyboard) if e.get("e") == "appear"]
    def first_at(cut: float) -> int:
        return next((i for i in opened if (epoch(keyboard[i].get("wall")) or float("-inf")) >= cut), len(keyboard))
    start = first_at(lo) if after else 0
    end = first_at(hi) if before else len(keyboard)
    exercises = [e for e in events if e.get("e") == "exercise" and lo <= (epoch(e.get("wall")) or lo) < hi]
    return keyboard[start:end] + exercises


def misreads(r: Report) -> list[Swipe]:
    """Swipes whose word was lost and that look like fast taps: right after a tap, or very short."""
    return [s for s in r.swipes if s.outcome in ("deleted", "replaced", "empty")
            and ((s.after_tap_ms is not None and s.after_tap_ms < FAST_TYPING_MS) or (s.ms is not None and s.ms < SHORT_SWIPE_MS))]


def pct(a: int, n: int) -> str:
    return f"{a} of {n} ({100 * a / n:.0f}%)" if n else "0"


def text_report(r: Report) -> str:
    out = [f"{r.events} events over {r.span_s / 60:.1f} min, {r.sessions} keyboard sessions"]
    if r.skipped_fields:
        out.append("fields not recorded: " + ", ".join(f"{k} {v}" for k, v in r.skipped_fields.items()))
    reverted = sum(r.corrections_reverted.values())
    out += ["", "Autocorrect", f"  applied {r.corrections}, taken back {pct(reverted, r.corrections)}"]
    for how, n in r.corrections_reverted.most_common():
        out.append(f"    {how}: {n}")
    out += [f"    {x}" for x in r.reverted_examples[:10]]
    out += ["", "Likely misses (finished, deleted, retyped differently)", f"  {len(r.misses)}"]
    out += [f"    {a} -> {b}" for a, b in r.misses[:20]]
    outcomes = Counter(s.outcome for s in r.swipes)
    if r.dropped:
        long = [d for d in r.dropped if d[3] >= LOST_GAP]
        out += ["", "Dropped letters (autocorrect put one back)",
                f"  {len(r.dropped)}, with a gap of {LOST_GAP}x the word's pace or more where the letter is missing "
                f"(a tap that likely never reached the keys) {pct(len(long), len(r.dropped))}; "
                f"median {statistics.median(d[3] for d in r.dropped):.1f}x, against about 1.0x for any gap in a word"]
        out += [f"    {a} -> {b} ({c}, {x:.1f}x)" for a, b, c, x in r.dropped[:10]]
    if r.stray:
        out += ["", "Touches off the keys", "  " + ", ".join(f"{k} {n}" for k, n in r.stray.most_common())]
    if r.lost:
        n = sum(r.lost.values())
        out += ["", "Touches on the keys that never reached them",
                f"  {n}, cancelled by iOS {r.lost_cancelled}; the recognisers each went to (class:state):"]
        out += [f"    {by}: {k}" for by, k in r.lost.most_common()]
    if r.contacts:
        out += ["", "Touches at the keyboard's window", f"  {r.contacts}, cancelled {r.contacts_cancelled}"]
        for name, v in sorted(r.contact_radius.items(), reverse=True):
            out.append(f"    {'reached the keys' if name == 'reached' else 'never reached the keys'} {len(v)}: contact radius {spread(v)} pt, smallest {min(v):.1f}")
    if r.touches:
        app = f"{r.app_missing} not in the app's text (looked {r.app_checks} times, {r.app_unclear} unclear)" if r.app_checks else "the app's text was not logged"
        out += ["", "From touch to letter",
                f"  {r.touches} touches reached the keys, {sum(r.lost.values())} did not; "
                f"iOS cancelled {r.touches_cancelled}, {r.touches_unfinished} have no lift",
                f"  {r.letters_due} letters due, {r.letters_typed} typed, {r.letters_unsent} of those not sent to the app; {app}"]
    out += ["", "Swipes", f"  {len(r.swipes)} decoded: " + ", ".join(f"{k} {v}" for k, v in outcomes.most_common())]
    typed = [s for s in r.swipes if s.applied]
    if typed:
        out.append(f"  kept {pct(outcomes['kept'], len(typed))} of those typed")
    for s in [s for s in r.swipes if s.outcome != "kept"][:10]:
        cands = ", ".join(f"{c['w']} {c['s']:.1f}" for c in s.candidates[:4]) or "nothing"
        out.append(f"    {s.outcome}: {cands}")
    total = sum(r.picks.values())
    out += ["", "Suggestion bar taps", f"  {total}: " + ", ".join(f"{k} {r.picks[k]}" for k in SLOTS if r.picks[k])
            + (f"; as typed {r.picks_as_typed}" if r.picks_as_typed else "") + (f"; emoji {r.picks_emoji}" if r.picks_emoji else "")]
    m = misreads(r)
    out += ["", "Tap vs swipe (#140)",
            f"  taps {r.taps}, typed early by rollover {r.rollovers}, landed with another finger down {r.multi_finger_downs}",
            f"  likely taps read as a swipe: {len(m)}"]
    for s in m[:10]:
        when = f"{s.after_tap_ms:.0f} ms after a tap" if s.after_tap_ms is not None else ""
        out.append(f"    {s.word or 'nothing'} ({s.outcome}; {s.ms or 0:.0f} ms down{', ' + when if when else ''})")
    out += ["", "Speed", f"  {r.keys} keys"]
    if r.kps:
        out.append(f"  keys per second while typing: median {statistics.median(r.kps):.1f}, best {max(r.kps):.1f} ({len(r.kps)} bursts)")
    delivery = [f"  {name}: " + ", ".join(
        f"{'within 30 pt of a screen edge' if z == 'edge' else 'elsewhere'} median {statistics.median(d[z]):.0f} ms ({len(d[z])})"
        for z in ("middle", "edge") if d[z])
        for name, d in (("character keys, lift to key", r.key_delivery), ("delete, touch to delete", r.delete_delivery)) if d["edge"] or d["middle"]]
    if delivery:
        out += ["", "Touch delivery"] + delivery
    if r.bar_ms:
        ms = sorted(r.bar_ms)
        out += ["", "Bar time (character key to suggestions)",
                f"  median {statistics.median(ms):.1f} ms, 95th percentile {ms[int(0.95 * (len(ms) - 1))]:.1f} ms, "
                f"over {FRAME_MS} ms {pct(sum(m > FRAME_MS for m in ms), len(ms))}"]
    if r.edit_ms:
        out += ["", "Edit time (the keyboard's own handling, ms: whole, before the letter is sent, engine, bar words, bold slot)"]
        for kind, parts in sorted(r.edit_ms.items(), key=lambda kv: -len(kv[1]["ms"])):
            out.append(f"  {kind} ({len(parts['ms'])}): " + ", ".join(f"{part} {spread(parts[part])}" for part in ("ms", "sent", "engine", "bar", "bold") if parts[part]))
    if r.frame_ms:
        out += ["", "Lift to frame (estimate, ms)"] + [f"  {kind} ({len(v)}): {spread(v)}" for kind, v in sorted(r.frame_ms.items())]
    if r.frame_late:
        out += ["  1 s or more after the lift: " + ", ".join(f"{k} {n}" for k, n in sorted(r.frame_late.items()))]
    if r.frame_edit_ms:
        out += ["", "Edit to frame (start of the keyboard's handling to the frame showing it, ms)"]
        out += [f"  {kind} ({len(v)}): {spread(v)}" for kind, v in sorted(r.frame_edit_ms.items())]
    if r.frame_period_ms:
        period = statistics.median(r.frame_period_ms)
        out += [f"  frame period: median {period:.1f} ms ({1000 / period:.0f} Hz; {len(r.frame_period_ms)} frames)"]
        for state, v in sorted(r.frame_period_by_state.items(), key=lambda kv: -len(kv[1])):
            out.append(f"    {state}: median {statistics.median(v):.1f} ms ({1000 / statistics.median(v):.0f} Hz; {len(v)} frames)")
    if r.decode_ms:
        out += ["", f"Swipe decode (the decoder's own time, ms; {len(r.decode_ms)}): {spread(r.decode_ms)}"]
    if r.mic_to_panel_ms:
        out += ["", f"Dictation start (mic key to recording panel, ms; {len(r.mic_to_panel_ms)}): {spread(r.mic_to_panel_ms)}"]
    if r.exercises:
        out += ["", "Exercises"] + exercise_lines(r.exercises)
    return "\n".join(out)


def p95(v: list) -> float:
    """Nearest rank: of two values, the larger."""
    s = sorted(v)
    return s[max(0, -(-95 * len(s) // 100) - 1)]


def spread(v: list) -> str:
    """"median 1.2 p95 3.4"."""
    return f"median {statistics.median(v):.1f} p95 {p95(v):.1f}"


def spread_json(v: list) -> dict | None:
    return {"median": round(statistics.median(v), 2), "p95": round(p95(v), 2), "n": len(v)} if v else None


def mean_offsets(x: ExerciseReport) -> dict[str, tuple[float, float, int]]:
    """Per letter: the mean horizontal and vertical offset from the key's centre, in key widths, and the taps."""
    return {k: (statistics.fmean(d for d, _ in v), statistics.fmean(d for _, d in v), len(v)) for k, v in sorted(x.offsets.items())}


def ranked_hits(x: ExerciseReport) -> list[tuple[str, str, int]]:
    return [(m, h, n) for (m, h), n in sorted(x.hits.items(), key=lambda kv: (-kv[1], kv[0]))]


def exercise_lines(x: ExerciseReport) -> list[str]:
    c = x.corrections
    out = [f"  sentences {x.sentences} ({x.words} words); words different from the sentence {len(x.wrong)}"]
    out += [f"    {a} -> {b}" for a, b in x.wrong[:20]]
    out.append(f"  autocorrections {sum(c.values())}: made the sentence's word {c['to target']}, another word {c['other word']}, "
               f"not placed {c['not placed']}")
    out += [f"    {e}" for e in x.correction_examples[:10]]
    if x.kps:
        out.append(f"  keys per second: median {statistics.median(x.kps):.1f} ({len(x.kps)} sentences)")
    offsets = mean_offsets(x)
    if offsets:
        out.append("  where taps landed from the key's centre, in key widths (+ right, + down), letters typed right in words with no delete:")
        out += [f"    {k}  {dx:+.2f}  {dy:+.2f}  ({n})" for k, (dx, dy, n) in offsets.items()]
    if x.hits:
        out.append("  taps that typed another letter (meant, hit, count):")
        out += [f"    {m}  {h}  {n}" for m, h, n in ranked_hits(x)]
    return out


def json_report(r: Report) -> dict:
    outcomes = Counter(s.outcome for s in r.swipes)
    return {
        "events": r.events, "span_s": round(r.span_s, 1), "sessions": r.sessions, "skipped_fields": dict(r.skipped_fields),
        "autocorrect": {"applied": r.corrections, "reverted": dict(r.corrections_reverted)},
        "misses": [{"typed": a, "retyped": b} for a, b in r.misses],
        "swipes": {"decoded": len(r.swipes), "outcomes": dict(outcomes)},
        "bar_taps": dict(r.picks), "bar_taps_as_typed": r.picks_as_typed, "bar_taps_emoji": r.picks_emoji,
        "tap_vs_swipe": {"taps": r.taps, "rollovers": r.rollovers, "multi_finger_downs": r.multi_finger_downs,
                         "likely_misreads": len(misreads(r))},
        "keys": r.keys, "kps_median": round(statistics.median(r.kps), 2) if r.kps else None,
        "touch_delivery_ms": {name: {z: {"median": round(statistics.median(d[z]), 1), "n": len(d[z])} for z in ("middle", "edge") if d[z]}
                              for name, d in (("keys", r.key_delivery), ("delete", r.delete_delivery))},
        "bar_ms": {"median": round(statistics.median(r.bar_ms), 1), "p95": round(sorted(r.bar_ms)[int(0.95 * (len(r.bar_ms) - 1))], 1),
                   "over_frame": sum(m > FRAME_MS for m in r.bar_ms), "n": len(r.bar_ms)} if r.bar_ms else None,
        "edit_ms": {kind: {part: spread_json(v) for part, v in parts.items()} for kind, parts in r.edit_ms.items()},
        "frame_ms": {kind: spread_json(v) for kind, v in r.frame_ms.items()},
        "frame_late": dict(r.frame_late),
        "frame_edit_ms": {kind: spread_json(v) for kind, v in r.frame_edit_ms.items()},
        "frame_period_ms": spread_json(r.frame_period_ms),
        "frame_period_by_state": {state: spread_json(v) for state, v in r.frame_period_by_state.items()},
        "mic_to_panel_ms": spread_json(r.mic_to_panel_ms),
        "decode_ms": spread_json(r.decode_ms),
        "dropped_letters": [{"typed": a, "corrected": b, "letter": c, "gap_ratio": round(x, 2)} for a, b, c, x in r.dropped],
        "stray_touches": dict(r.stray),
        "window_touches": {"touches": r.contacts, "cancelled": r.contacts_cancelled, "radius_pt": {k: spread_json(v) for k, v in r.contact_radius.items()}},
        "lost_touches": {"by": dict(r.lost), "cancelled": r.lost_cancelled},
        "touch_to_letter": {"touches": r.touches, "never_reached_keys": sum(r.lost.values()), "cancelled": r.touches_cancelled,
                            "no_lift": r.touches_unfinished, "letters_due": r.letters_due, "letters_typed": r.letters_typed,
                            "not_sent": r.letters_unsent, "app_checks": r.app_checks, "not_in_app": r.app_missing, "app_unclear": r.app_unclear},
        "exercises": exercise_json(r.exercises) if r.exercises else None,
    }


def exercise_json(x: ExerciseReport) -> dict:
    c = x.corrections
    return {
        "sentences": x.sentences, "words": x.words, "wrong_words": [{"target": a, "typed": b} for a, b in x.wrong],
        "autocorrect": {"to_target": c["to target"], "other_word": c["other word"], "not_placed": c["not placed"]},
        "kps_median": round(statistics.median(x.kps), 2) if x.kps else None,
        "offsets": {k: {"dx": round(dx, 3), "dy": round(dy, 3), "n": n} for k, (dx, dy, n) in mean_offsets(x).items()},
        "hits": [{"meant": m, "hit": h, "n": n} for m, h, n in ranked_hits(x)],
    }


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("log", type=Path, help="keyboard.jsonl, an export, or a folder from fetch_kb_log.sh")
    ap.add_argument("--json", action="store_true", help="print the numbers as JSON")
    ap.add_argument("--after", help="only the keyboard sessions opened at or after this time (ISO 8601, as an appear line's wall)")
    ap.add_argument("--before", help="only the keyboard sessions opened before this time")
    a = ap.parse_args(argv)
    events = read_events(a.log)
    if a.after or a.before:
        events = window(events, a.after, a.before)
    if not events:
        print(f"no events in {a.log}", file=sys.stderr)
        return 1
    r = analyse(events)
    if a.json:
        print(json.dumps(json_report(r) | {"frame_trial": trial_json(events) or None, "storage": storage_json(events)}, indent=2))
    else:
        print("\n".join([text_report(r), *trial_lines(events), *storage_lines(events)]))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
