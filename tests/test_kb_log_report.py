"""ios/tools/kb_log_report.py on a hand-written log with one of each thing it counts."""
import importlib.util
import json
import sys
import tempfile
import unittest
from pathlib import Path

spec = importlib.util.spec_from_file_location("kb_log_report", Path(__file__).resolve().parents[1] / "ios/tools/kb_log_report.py")
rep = importlib.util.module_from_spec(spec)
sys.modules["kb_log_report"] = rep  # dataclasses look their module up
spec.loader.exec_module(rep)


def typed(t, word):
    """A word typed key by key, as the keyboard logs it: key then ins per letter."""
    out = []
    for ch in word:
        out += [{"t": t, "e": "down", "n": 1, "key": f"letters-{ch}", "fingers": 1},
                {"t": t + 40, "e": "up", "n": 1, "verdict": "tap", "ms": 40},
                {"t": t + 40, "e": "key", "text": ch}, {"t": t + 41, "e": "ins", "text": ch}]
        t += 150
    return out, t


class ReportTests(unittest.TestCase):
    def events(self):
        ev = [{"t": 0, "e": "appear"}, {"t": 1, "e": "host", "kind": "text", "chars": 0}]
        # "teh " autocorrected to "The ", delete, original picked back
        e, t = typed(10, "teh")
        ev += e
        ev += [{"t": t, "e": "act", "a": "space"}, {"t": t, "e": "autocorrect", "from": "teh", "to": "The"},
               {"t": t, "e": "del"}, {"t": t, "e": "del"}, {"t": t, "e": "del"}, {"t": t, "e": "ins", "text": "The"}, {"t": t, "e": "ins", "text": " "},
               {"t": t + 300, "e": "act", "a": "delete"}, {"t": t + 300, "e": "revert-offer", "from": "teh", "to": "The"}, {"t": t + 300, "e": "del"},
               {"t": t + 600, "e": "bar", "words": ["teh", "the"], "kinds": ["typed", "correction"], "bold": None},
               {"t": t + 700, "e": "pick", "slot": 0, "word": "teh", "emoji": False},
               {"t": t + 700, "e": "revert", "from": "teh", "to": "The", "how": "bar"}]
        for _ in "The":
            ev.append({"t": t + 700, "e": "del"})
        ev += [{"t": t + 700, "e": "ins", "text": "teh "}]
        # "form " finished, deleted, retyped as "from "
        e, t = typed(t + 1000, "form")
        ev += e
        ev.append({"t": t, "e": "ins", "text": " "})
        ev += [{"t": t + 100 + i, "e": "del"} for i in range(5)]
        e, t = typed(t + 400, "from")
        ev += e
        ev.append({"t": t, "e": "ins", "text": " "})
        # a swipe 200 ms after a tap, deleted at once: a likely misread
        ev += [{"t": t + 300, "e": "up", "n": 9, "verdict": "swipe", "ms": 100},
               {"t": t + 301, "e": "swipe", "candidates": [{"w": "to", "s": -1.5}, {"w": "too", "s": -3}], "applied": True},
               {"t": t + 302, "e": "ins", "text": "to"}, {"t": t + 302, "e": "swiped", "word": "to", "alternatives": ["too"]},
               {"t": t + 900, "e": "del"}, {"t": t + 900, "e": "del"}]
        # a deliberate swipe, kept, then a middle-slot pick, an emoji pick, and a rollover
        ev += [{"t": t + 2000, "e": "up", "n": 10, "verdict": "swipe", "ms": 600},
               {"t": t + 2001, "e": "swipe", "candidates": [{"w": "hello", "s": -0.5}], "applied": True},
               {"t": t + 2002, "e": "ins", "text": "hello"}, {"t": t + 2002, "e": "swiped", "word": "hello", "alternatives": []},
               {"t": t + 2500, "e": "ins", "text": " "},
               {"t": t + 2600, "e": "bar", "words": ["a", "the", "😀"], "kinds": ["prediction", "prediction", "emoji"], "bold": None},
               {"t": t + 2700, "e": "pick", "slot": 1, "word": "the", "emoji": False},
               {"t": t + 2800, "e": "pick", "slot": 2, "word": "😀", "emoji": True},
               {"t": t + 2900, "e": "down", "n": 11, "fingers": 1}, {"t": t + 2950, "e": "down", "n": 12, "fingers": 2},
               {"t": t + 3000, "e": "rollover", "n": 11, "by": 12},
               {"t": t + 3100, "e": "dictation", "chars": 12, "words": 2}, {"t": t + 3100, "e": "ins", "chars": 12},
               {"t": t + 3200, "e": "skip", "reason": "password"}]
        return ev

    def test_counts(self):
        r = rep.analyse(self.events())
        self.assertEqual(r.corrections, 1)
        self.assertEqual(dict(r.corrections_reverted), {"bar": 1})
        self.assertEqual(r.misses, [("form", "from")])
        self.assertEqual([s.outcome for s in r.swipes], ["deleted", "kept"])
        self.assertEqual([s.word for s in rep.misreads(r)], ["to"])
        self.assertEqual(dict(r.picks), {"left": 1, "middle": 1, "right": 1})
        self.assertEqual((r.picks_as_typed, r.picks_emoji), (1, 1))
        self.assertEqual((r.rollovers, r.multi_finger_downs), (1, 1))
        self.assertEqual(dict(r.skipped_fields), {"password": 1})
        self.assertEqual(r.keys, 12)
        self.assertEqual(len(r.kps), 1)  # no gap over 2 s

    def test_correction_deleted_and_typed_again_is_retyped_not_a_miss(self):
        ev = [{"t": 0, "e": "host", "chars": 0}, {"t": 1, "e": "autocorrect", "from": "marimo", "to": "merino"},
              {"t": 1, "e": "ins", "text": "merino "}] + [{"t": 2, "e": "del"}] * 7 + [{"t": 3, "e": "ins", "text": "marimo "}]
        r = rep.analyse(ev)
        self.assertEqual((dict(r.corrections_reverted), r.misses), ({"retyped": 1}, []))

    def test_trackpad_move_left_then_retype_is_the_right_word(self):
        # "form word ", cursor back over " word " (6), delete "form" and type "from": a miss of form, not of word
        ev = [{"t": 0, "e": "host", "chars": 0}, {"t": 1, "e": "ins", "text": "form word "}, {"t": 2, "e": "cursor", "by": -6}]
        ev += [{"t": 3, "e": "del"}] * 4 + [{"t": 4, "e": "ins", "text": "from "}]
        self.assertEqual(rep.analyse(ev).misses, [("form", "from")])

    def test_deleting_a_joined_emoji_takes_it_whole(self):
        ev = [{"t": 0, "e": "host", "chars": 0}, {"t": 1, "e": "ins", "text": "form 👩🏽‍💻"}]
        ev += [{"t": 2, "e": "del"}] * 6 + [{"t": 3, "e": "ins", "text": "from "}]  # the emoji, space and "form"
        self.assertEqual(rep.analyse(ev).misses, [("form", "from")])

    def test_deleting_a_tag_flag_takes_it_whole(self):
        flag = "\U0001f3f4\U000e0067\U000e0062\U000e0065\U000e006e\U000e0067\U000e007f"  # England
        self.assertEqual(rep.drop_last_character("a " + flag), "a ")

    def test_shift_between_offer_and_pick_is_one_revert(self):
        ev = [{"t": 0, "e": "autocorrect", "from": "teh", "to": "The"},
              {"t": 1, "e": "act", "a": "delete"}, {"t": 1, "e": "revert-offer", "from": "teh", "to": "The"},
              {"t": 2, "e": "act", "a": "shift"}, {"t": 3, "e": "pick", "slot": 0, "word": "teh"},
              {"t": 3, "e": "revert", "from": "teh", "to": "The", "how": "bar"}]
        self.assertEqual(dict(rep.analyse(ev).corrections_reverted), {"bar": 1})

    def test_deleting_a_full_stop_after_a_swipe_keeps_the_swipe(self):
        ev = [{"t": 0, "e": "host", "chars": 0}, {"t": 1, "e": "swipe", "candidates": [{"w": "hello", "s": 0}], "applied": True},
              {"t": 2, "e": "ins", "text": "hello"}, {"t": 2, "e": "swiped", "word": "hello", "alternatives": []},
              {"t": 3, "e": "ins", "text": "."}, {"t": 4, "e": "del"}]
        self.assertEqual([s.outcome for s in rep.analyse(ev).swipes], ["kept"])

    def test_two_swipes_before_the_first_decode_keep_their_own_timings(self):
        ev = [{"t": 0, "e": "up", "verdict": "swipe", "ms": 500}, {"t": 600, "e": "up", "verdict": "swipe", "ms": 100},
              {"t": 700, "e": "swipe", "candidates": [{"w": "a", "s": 0}], "applied": False},
              {"t": 800, "e": "swipe", "candidates": [{"w": "b", "s": 0}], "applied": False}]
        self.assertEqual([s.ms for s in rep.analyse(ev).swipes], [500, 100])

    def test_a_phone_restart_splits_the_clock(self):
        keys = lambda t0: [{"t": t0 + 200 * i, "e": "key", "text": "a"} for i in range(6)]  # noqa: E731
        r = rep.analyse(keys(5_000_000) + keys(1_000))
        self.assertEqual(len(r.kps), 2)
        self.assertTrue(all(k > 0 for k in r.kps))
        self.assertAlmostEqual(r.span_s, 2.0)

    def test_a_restart_forgets_the_last_tap_and_waiting_lifts(self):
        ev = [{"t": 9_000_000, "e": "up", "verdict": "tap", "ms": 40}, {"t": 9_000_100, "e": "up", "verdict": "swipe", "ms": 50},
              {"t": 1_000, "e": "up", "verdict": "swipe", "ms": 600},
              {"t": 1_100, "e": "swipe", "candidates": [{"w": "a", "s": 0}], "applied": False}]
        s = rep.analyse(ev).swipes
        self.assertEqual((s[0].ms, s[0].after_tap_ms), (600, None))

    def test_a_typed_line_separator_and_a_torn_character(self):
        with tempfile.TemporaryDirectory() as d:
            Path(d, "keyboard.jsonl").write_bytes('{"t":1,"e":"key","text":"\u2028"}\n'.encode() + b'{"t":2,"e":"key","text":"\xc3')
            self.assertEqual([e["text"] for e in rep.read_events(Path(d))], ["\u2028"])

    def test_offer_left_then_original_retyped_is_one_taking_back(self):
        ev = [{"t": 0, "e": "host", "chars": 0}, {"t": 1, "e": "autocorrect", "from": "teh", "to": "The"},
              {"t": 1, "e": "ins", "text": "The "}, {"t": 2, "e": "act", "a": "delete"},
              {"t": 2, "e": "revert-offer", "from": "teh", "to": "The"}, {"t": 2, "e": "del"}]
        ev += [{"t": 3, "e": "act", "a": "delete"}, {"t": 3, "e": "del"}] * 3 + [{"t": 4, "e": "key", "text": "T"}, {"t": 4, "e": "ins", "text": "Teh "}]
        r = rep.analyse(ev)
        self.assertEqual((dict(r.corrections_reverted), r.misses), ({"retyped": 1}, []))

    def test_a_swipe_in_emoji_search_does_not_shift_the_next_swipes_timing(self):
        ev = [{"t": 0, "e": "up", "verdict": "swipe", "ms": 90}, {"t": 1, "e": "swipe", "ignored": "emoji search"},
              {"t": 900, "e": "up", "verdict": "swipe", "ms": 700},
              {"t": 1000, "e": "swipe", "candidates": [{"w": "b", "s": 0}], "applied": False}]
        self.assertEqual([s.ms for s in rep.analyse(ev).swipes], [700])

    def test_a_later_independent_change_after_a_bar_revert_is_a_miss(self):
        ev = [{"t": 0, "e": "host", "chars": 0}, {"t": 1, "e": "autocorrect", "from": "teh", "to": "The"}, {"t": 1, "e": "ins", "text": "The "},
              {"t": 2, "e": "revert", "from": "teh", "to": "The", "how": "bar"}] + [{"t": 2, "e": "del"}] * 4 + [{"t": 2, "e": "ins", "text": "teh "}]
        ev += [{"t": 3, "e": "ins", "text": "The "}] + [{"t": 4, "e": "del"}] * 4 + [{"t": 5, "e": "ins", "text": "Teh "}]
        r = rep.analyse(ev)
        self.assertEqual((dict(r.corrections_reverted), r.misses), ({"bar": 1}, [("The", "Teh")]))

    def test_a_skip_drops_lifts_whose_decode_went_unrecorded(self):
        ev = [{"t": 0, "e": "up", "verdict": "swipe", "ms": 90}, {"t": 1, "e": "skip", "reason": "card"}, {"t": 2, "e": "resume"},
              {"t": 900, "e": "up", "verdict": "swipe", "ms": 700}, {"t": 1000, "e": "swipe", "candidates": [{"w": "b", "s": 0}], "applied": False}]
        self.assertEqual([s.ms for s in rep.analyse(ev).swipes], [700])

    def test_swipe_decode_outliving_a_skip_keeps_its_own_timing_by_gesture_id(self):
        # swipe 1 lifted before skip; its decode returns >1 s later stamped at its original liftedAt (300) (#171)
        ev = [
            {"t": 100, "e": "up", "n": 1, "verdict": "tap", "ms": 40},
            {"t": 300, "e": "up", "n": 2, "verdict": "swipe", "ms": 90},
            {"t": 310, "e": "skip", "reason": "card"},
            {"t": 1500, "e": "resume"},
            {"t": 1900, "e": "up", "n": 3, "verdict": "swipe", "ms": 700},
            {"t": 300, "e": "swipe", "n": 2, "candidates": [{"w": "a", "s": 0}], "applied": False},
            {"t": 1900, "e": "swipe", "n": 3, "candidates": [{"w": "b", "s": 0}], "applied": True},
        ]
        swipes = rep.analyse(ev).swipes
        self.assertEqual([(s.word, s.ms, s.after_tap_ms) for s in swipes], [("a", 90, 110), ("b", 700, 1100)])

    def test_backdated_swipe_decode_over_one_second_late_preserves_document_and_corrections(self):
        # a backdated swipe arriving >1 s after its lift must not trigger the restart reset (roborev #19563)
        ev = [
            {"t": 0, "e": "host", "chars": 0},
            {"t": 300, "e": "up", "n": 2, "verdict": "swipe", "ms": 90},
            {"t": 1800, "e": "ins", "text": "The"},
            {"t": 1800, "e": "autocorrect", "from": "teh", "to": "The"},
            {"t": 1801, "e": "ins", "text": " "},
            {"t": 1900, "e": "up", "n": 3, "verdict": "swipe", "ms": 700},
            {"t": 300, "e": "swipe", "n": 2, "candidates": [{"w": "a", "s": 0}], "applied": False},
            {"t": 1900, "e": "swipe", "n": 3, "candidates": [{"w": "b", "s": 0}], "applied": False},
            {"t": 2000, "e": "del"}, {"t": 2001, "e": "del"}, {"t": 2002, "e": "del"}, {"t": 2003, "e": "del"},
            {"t": 2100, "e": "ins", "text": "teh "},
        ]
        r = rep.analyse(ev)
        self.assertEqual([(s.word, s.ms) for s in r.swipes], [("a", 90), ("b", 700)])
        self.assertEqual((dict(r.corrections_reverted), r.misses), ({"retyped": 1}, []))
        self.assertAlmostEqual(r.span_s, 2.1, places=3)

    def test_swipe_with_unknown_gesture_id_does_not_steal_next_swipes_timing(self):
        # a late decode whose lift was never recorded must not take the timing of a later swipe (#171)
        ev = [
            {"t": 900, "e": "up", "n": 5, "verdict": "swipe", "ms": 700},
            {"t": 950, "e": "swipe", "n": 4, "candidates": [{"w": "stale", "s": 0}], "applied": False},
            {"t": 1000, "e": "swipe", "n": 5, "candidates": [{"w": "fresh", "s": 0}], "applied": True},
        ]
        swipes = rep.analyse(ev).swipes
        self.assertEqual([(s.word, s.ms) for s in swipes], [("stale", None), ("fresh", 700)])

    def test_manual_change_in_one_field_does_not_match_a_correction_in_another_field(self):
        # manual The->Teh in field 1 and a later kept teh->The correction in field 2 (#171)
        ev = [
            {"t": 0, "e": "host", "chars": 0},
            {"t": 10, "e": "ins", "text": "The "},
            {"t": 20, "e": "del"}, {"t": 21, "e": "del"}, {"t": 22, "e": "del"}, {"t": 23, "e": "del"},
            {"t": 30, "e": "ins", "text": "Teh "},
            {"t": 1000, "e": "host", "chars": 0},
            {"t": 1010, "e": "ins", "text": "The"},
            {"t": 1010, "e": "autocorrect", "from": "teh", "to": "The"},
            {"t": 1011, "e": "ins", "text": " "},
        ]
        r = rep.analyse(ev)
        self.assertEqual((r.corrections, dict(r.corrections_reverted), r.misses), (1, {}, [("The", "Teh")]))

    def test_manual_change_at_another_position_in_the_same_field_is_a_miss(self):
        # kept teh->The at position 0, then a manual The->Teh later in the same field (#171)
        ev = [
            {"t": 0, "e": "host", "chars": 0},
            {"t": 10, "e": "ins", "text": "The"},
            {"t": 10, "e": "autocorrect", "from": "teh", "to": "The"},
            {"t": 11, "e": "ins", "text": " "},
            {"t": 100, "e": "ins", "text": "cat The "},
            {"t": 200, "e": "del"}, {"t": 201, "e": "del"}, {"t": 202, "e": "del"}, {"t": 203, "e": "del"},
            {"t": 300, "e": "ins", "text": "Teh "},
        ]
        r = rep.analyse(ev)
        self.assertEqual((r.corrections, dict(r.corrections_reverted), r.misses), (1, {}, [("The", "Teh")]))

    def test_retype_at_same_position_after_time_window_is_a_miss(self):
        # teh->The at position 0, then edited at the same position past CORRECTION_RETYPE_MS (#171)
        ev = [
            {"t": 0, "e": "host", "chars": 0},
            {"t": 1000, "e": "ins", "text": "The"},
            {"t": 1000, "e": "autocorrect", "from": "teh", "to": "The"},
            {"t": 1001, "e": "ins", "text": " "},
            {"t": 1000 + rep.CORRECTION_RETYPE_MS + 1000, "e": "del"},
            {"t": 1000 + rep.CORRECTION_RETYPE_MS + 1001, "e": "del"},
            {"t": 1000 + rep.CORRECTION_RETYPE_MS + 1002, "e": "del"},
            {"t": 1000 + rep.CORRECTION_RETYPE_MS + 1003, "e": "del"},
            {"t": 1000 + rep.CORRECTION_RETYPE_MS + 1100, "e": "ins", "text": "Teh "},
        ]
        r = rep.analyse(ev)
        self.assertEqual((r.corrections, dict(r.corrections_reverted), r.misses), (1, {}, [("The", "Teh")]))

    def test_retype_at_same_position_via_trackpad_within_window_counts_as_retyped(self):
        # teh->The at position 0, another word typed, cursor moved back to position 0 within window (#171)
        ev = [
            {"t": 0, "e": "host", "chars": 0},
            {"t": 1000, "e": "ins", "text": "The"},
            {"t": 1000, "e": "autocorrect", "from": "teh", "to": "The"},
            {"t": 1001, "e": "ins", "text": " word "},
            {"t": 3000, "e": "cursor", "by": -6},
            {"t": 3100, "e": "del"}, {"t": 3101, "e": "del"}, {"t": 3102, "e": "del"},
            {"t": 3500, "e": "ins", "text": "Teh "},
        ]
        r = rep.analyse(ev)
        self.assertEqual((r.corrections, dict(r.corrections_reverted), r.misses), (1, {"retyped": 1}, []))

    def test_real_order_autocorrect_after_earlier_delete_at_same_position_keeps_correction(self):
        # "The " deleted, then "teh" autocorrected to "The " in real keyboard order, then deleted and retyped "teh "
        ev = [
            {"t": 0, "e": "host", "chars": 0},
            {"t": 10, "e": "ins", "text": "The "},
            {"t": 20, "e": "del"}, {"t": 21, "e": "del"}, {"t": 22, "e": "del"}, {"t": 23, "e": "del"},
            {"t": 100, "e": "ins", "text": "teh"},
            {"t": 110, "e": "del"}, {"t": 111, "e": "del"}, {"t": 112, "e": "del"},
            {"t": 113, "e": "ins", "text": "The"},
            {"t": 113, "e": "autocorrect", "from": "teh", "to": "The"},
            {"t": 114, "e": "ins", "text": " "},
            {"t": 200, "e": "del"}, {"t": 201, "e": "del"}, {"t": 202, "e": "del"}, {"t": 203, "e": "del"},
            {"t": 300, "e": "ins", "text": "teh "},
        ]
        r = rep.analyse(ev)
        self.assertEqual((r.corrections, dict(r.corrections_reverted), r.misses), (1, {"retyped": 1}, []))

    def test_an_empty_swipe_leaves_the_last_swipe_open(self):
        ev = [{"t": 0, "e": "host", "chars": 0}, {"t": 1, "e": "swipe", "candidates": [{"w": "hello", "s": 0}], "applied": True},
              {"t": 2, "e": "ins", "text": "hello"}, {"t": 2, "e": "swiped", "word": "hello", "alternatives": []},
              {"t": 3, "e": "swipe", "candidates": [], "applied": False}, {"t": 4, "e": "del"}]
        self.assertEqual([s.outcome for s in rep.analyse(ev).swipes], ["deleted", "empty"])

    def test_offer_left_alone_counts_as_not_taken(self):
        ev = [{"t": 0, "e": "autocorrect", "from": "fo", "to": "for"},
              {"t": 1, "e": "act", "a": "delete"}, {"t": 1, "e": "revert-offer", "from": "fo", "to": "for"},
              {"t": 2, "e": "key", "text": "m"}]
        self.assertEqual(dict(rep.analyse(ev).corrections_reverted), {"offered, left": 1})

    def test_touches_near_a_screen_edge_are_timed_apart_from_the_rest(self):
        # a 402 pt keyboard: "a" at x 25 and delete at x 380 are within 30 pt of an edge, "t" and a delete at x 365 are not
        ev = [{"t": 0, "e": "appear", "width": 402},
              {"t": 100, "e": "down", "n": 1, "key": "letters-t", "p": [170, 30], "fingers": 1},
              {"t": 160, "e": "up", "n": 1, "key": "letters-t", "p": [170, 30], "verdict": "tap", "ms": 60},
              {"t": 180, "e": "key", "text": "t"},
              {"t": 300, "e": "down", "n": 2, "key": "letters-a", "p": [25, 80], "fingers": 1},
              {"t": 360, "e": "up", "n": 2, "key": "letters-a", "p": [25, 80], "verdict": "tap", "ms": 60},
              {"t": 398, "e": "key", "text": "a"},
              {"t": 500, "e": "down", "n": 3, "key": "delete", "p": [365, 130], "fingers": 1},
              {"t": 519, "e": "act", "a": "delete"},
              {"t": 560, "e": "up", "n": 3, "key": "delete", "p": [365, 130], "verdict": "tap", "ms": 60},
              # held near the edge: the first delete is timed, its repeats are not
              {"t": 700, "e": "down", "n": 4, "key": "delete", "p": [380, 130], "fingers": 1},
              {"t": 796, "e": "act", "a": "delete"}, {"t": 900, "e": "act", "a": "delete"},
              {"t": 950, "e": "up", "n": 4, "key": "delete", "p": [380, 130], "verdict": "tap", "ms": 250},
              # space is not a character key
              {"t": 1000, "e": "down", "n": 5, "key": "space", "p": [240, 190], "fingers": 1},
              {"t": 1060, "e": "up", "n": 5, "key": "space", "p": [240, 190], "verdict": "tap", "ms": 60},
              {"t": 1080, "e": "act", "a": "space"}]
        r = rep.analyse(ev)
        self.assertEqual(r.key_delivery, {"edge": [38], "middle": [20]})
        self.assertEqual(r.delete_delivery, {"edge": [96], "middle": [19]})
        self.assertEqual(rep.json_report(r)["touch_delivery_ms"],
                         {"keys": {"middle": {"median": 20, "n": 1}, "edge": {"median": 38, "n": 1}},
                          "delete": {"middle": {"median": 19, "n": 1}, "edge": {"median": 96, "n": 1}}})
        self.assertIn("delete, touch to delete: elsewhere median 19 ms (1), within 30 pt of a screen edge median 96 ms (1)", rep.text_report(r))

    def test_keys_typed_by_a_rollover_are_not_timed(self):
        # finger 2 lifts first: its lift types finger 1's "t" (the rollover), then its own "h"
        for order in (("rollover", "up"), ("up", "rollover")):
            lines = {"rollover": {"t": 150, "e": "rollover", "n": 1, "key": "letters-t", "p": [170, 30], "by": 2},
                     "up": {"t": 150, "e": "up", "n": 2, "key": "letters-h", "p": [240, 90], "verdict": "tap", "ms": 30}}
            ev = [{"t": 0, "e": "appear", "width": 402},
                  {"t": 100, "e": "down", "n": 1, "key": "letters-t", "p": [170, 30], "fingers": 1},
                  {"t": 120, "e": "down", "n": 2, "key": "letters-h", "p": [240, 90], "fingers": 2},
                  lines[order[0]], lines[order[1]],
                  {"t": 170, "e": "key", "text": "t"}, {"t": 185, "e": "key", "text": "h"},
                  {"t": 300, "e": "up", "n": 1, "key": "letters-t", "p": [170, 30], "verdict": "rolled", "ms": 200},
                  # the next plain tap is timed again
                  {"t": 400, "e": "down", "n": 3, "key": "letters-e", "p": [95, 40], "fingers": 1},
                  {"t": 460, "e": "up", "n": 3, "key": "letters-e", "p": [95, 40], "verdict": "tap", "ms": 60},
                  {"t": 481, "e": "key", "text": "e"}]
            self.assertEqual(rep.analyse(ev).key_delivery, {"edge": [], "middle": [21]}, order)

    def test_touches_are_not_timed_without_the_keyboards_width(self):
        ev = [{"t": 300, "e": "down", "n": 2, "key": "letters-a", "p": [25, 80], "fingers": 1},
              {"t": 360, "e": "up", "n": 2, "key": "letters-a", "p": [25, 80], "verdict": "tap", "ms": 60},
              {"t": 398, "e": "key", "text": "a"}]
        r = rep.analyse(ev)
        self.assertEqual((r.key_delivery, r.delete_delivery), ({"edge": [], "middle": []}, {"edge": [], "middle": []}))
        self.assertNotIn("Touch delivery", rep.text_report(r))

    def test_bar_time_is_from_a_character_key_to_its_bar(self):
        ev = [{"t": 0, "e": "appear", "width": 402},
              {"t": 100, "e": "key", "text": "t"}, {"t": 100, "e": "ins", "text": "t"},
              {"t": 103, "e": "bar", "words": ["t", "the", "to"], "kinds": ["typed", "completion", "completion"], "bold": None},
              {"t": 200, "e": "key", "text": "h"}, {"t": 200, "e": "ins", "text": "h"},
              {"t": 212, "e": "bar", "words": ["th", "the", "this"], "kinds": ["typed", "completion", "completion"], "bold": None},
              # a bar that follows a space, not a character key, is not timed
              {"t": 300, "e": "act", "a": "space"}, {"t": 300, "e": "ins", "text": " "},
              {"t": 340, "e": "bar", "words": ["a", "the", "my"], "kinds": ["prediction"] * 3, "bold": None}]
        r = rep.analyse(ev)
        self.assertEqual(r.bar_ms, [3, 12])
        self.assertEqual(rep.json_report(r)["bar_ms"], {"median": 7.5, "p95": 3, "over_frame": 1, "n": 2})
        self.assertIn("over 8 ms 1 of 2 (50%)", rep.text_report(r))

    def test_a_bar_after_a_delete_is_not_timed_as_the_last_characters(self):
        # two full stops leave the bar as it was (no bar line); the delete that follows brings predictions back
        ev = [{"t": 0, "e": "appear", "width": 402},
              {"t": 100, "e": "key", "text": "."}, {"t": 100, "e": "ins", "text": "."},
              {"t": 250, "e": "act", "a": "delete"}, {"t": 250, "e": "del"},
              {"t": 252, "e": "bar", "words": ["a", "the", "my"], "kinds": ["prediction"] * 3, "bold": None}]
        self.assertEqual(rep.analyse(ev).bar_ms, [])

    def test_reads_a_folder_oldest_file_first_and_skips_a_torn_line(self):
        with tempfile.TemporaryDirectory() as d:
            Path(d, "keyboard.1.jsonl").write_text('{"t":1,"e":"key","text":"a"}\n')
            Path(d, "keyboard.jsonl").write_text('{"t":2,"e":"key","text":"b"}\n{"t":3,"e":"ke')
            self.assertEqual([e["text"] for e in rep.read_events(Path(d))], ["a", "b"])

    def test_text_and_json_reports_run(self):
        r = rep.analyse(self.events())
        self.assertIn("likely taps read as a swipe: 1", rep.text_report(r))
        self.assertEqual(json.loads(json.dumps(rep.json_report(r)))["tap_vs_swipe"]["likely_misreads"], 1)


# the iPhone keyboard 402 pt wide (Layout.swift, checked against KeyboardLayout on 12 Nov 2026): letter keys
# 34.2 pt wide, centres as printed by KeyboardLayout(width: 402)
CENTRES = {"q": (20.1, 29), "a": (40.2, 83), "h": (241.2, 83), "g": (201.0, 83), "t": (180.9, 29), "e": (100.5, 29)}
APPEAR = {"t": 0, "e": "appear", "width": 402, "form": "phone", "layout": "en", "wall": "2026-11-12T10:00:00Z"}


def exercise(t, end, target, typed, wall="2026-11-12T10:00:10Z"):
    return {"t": t, "e": "exercise", "end": end, "wall": wall, "id": "en-01", "target": target, "typed": typed}


def tapped(t, word, at=None, n0=1):
    """A word tapped key by key: down where the finger landed (`at`: letter -> point, else the key's centre),
    the tap, the key and its insertion."""
    out = []
    for i, ch in enumerate(word):
        p = list((at or {}).get(i, CENTRES.get(ch.lower(), (200, 100))))
        out += [{"t": t, "e": "down", "n": n0 + i, "key": f"letters-{ch.lower()}", "p": p, "fingers": 1},
                {"t": t + 40, "e": "up", "n": n0 + i, "key": f"letters-{ch.lower()}", "p": [p[0] + 1, p[1] + 1], "verdict": "tap", "ms": 40},
                {"t": t + 41, "e": "key", "text": ch, "p": [p[0] + 1, p[1] + 1]}, {"t": t + 42, "e": "ins", "text": ch}]
        t += 150
    return out, t


def space(t):
    return [{"t": t, "e": "act", "a": "space"}, {"t": t + 1, "e": "ins", "text": " "}]


class ExerciseTests(unittest.TestCase):
    def test_words_that_ended_up_different_are_listed_target_then_typed(self):
        x = rep.analyse([exercise(0, 1, "She's back from Lisbon.", "She’s back form lisbon")]).exercises
        self.assertEqual((x.sentences, x.words, x.wrong), (1, 4, [("from", "form"), ("Lisbon", "lisbon")]))

    def test_a_sentence_with_a_word_missing_is_one_pair(self):
        x = rep.analyse([exercise(0, 1, "Sit by the window.", "Sit bythe window")]).exercises
        self.assertEqual(x.wrong, [("Sit by the window.", "Sit bythe window")])

    def test_autocorrections_are_placed_on_the_sentences_words(self):
        ev = [APPEAR, {"t": 900, "e": "host", "kind": "text", "chars": 0}]
        # as the keyboard logs a correction: the space, the word replaced, the autocorrect line, then the space put in
        e, t = tapped(1000, "teh")
        ev += e + [{"t": t, "e": "act", "a": "space"}] + [{"t": t, "e": "del"}] * 3 + [{"t": t, "e": "ins", "text": "the"},
                                                                                     {"t": t, "e": "autocorrect", "from": "teh", "to": "the"}, {"t": t, "e": "ins", "text": " "}]
        e, t = tapped(t + 100, "fox")
        ev += e + [{"t": t, "e": "act", "a": "space"}] + [{"t": t, "e": "del"}] * 3 + [{"t": t, "e": "ins", "text": "for"},
                                                                                     {"t": t, "e": "autocorrect", "from": "fox", "to": "for"}, {"t": t, "e": "ins", "text": " "}]
        x = rep.analyse(ev + [exercise(950, t + 500, "the fox", "the for ")]).exercises
        self.assertEqual(dict(x.corrections), {"to target": 1, "other word": 1})

    def test_an_autocorrection_after_the_cursor_moved_is_not_placed(self):
        ev = [APPEAR, {"t": 900, "e": "host", "kind": "text", "chars": 0}, {"t": 950, "e": "cursor", "by": -1}]
        e, t = tapped(1000, "teh")
        ev += e + [{"t": t, "e": "act", "a": "space"}, {"t": t, "e": "autocorrect", "from": "teh", "to": "the"}]
        x = rep.analyse(ev + [exercise(900, t + 500, "the", "the ")]).exercises
        self.assertEqual(dict(x.corrections), {"not placed": 1})

    def test_events_after_the_sentences_time_are_left_out(self):
        ev = [APPEAR]
        e, t = tapped(100, "teh")
        ev += e + [{"t": t, "e": "act", "a": "space"}, {"t": t, "e": "autocorrect", "from": "teh", "to": "the"}]
        x = rep.analyse(ev + [exercise(10, 50, "the", "the")]).exercises
        self.assertEqual((dict(x.corrections), dict(x.offsets)), ({}, {}))

    def test_taps_on_the_right_letter_give_the_offset_from_the_keys_centre_in_key_widths(self):
        # "hat": h landed 17.1 pt right of its centre (half a key) and 6.84 pt up; a and t on their centres
        e, t = tapped(1000, "hat", at={0: (241.2 + 17.1, 83 - 6.84)})
        x = rep.analyse([APPEAR] + e + space(t) + [exercise(900, t + 500, "hat", "hat ")]).exercises
        got = {k: [(round(dx, 6), round(dy, 6)) for dx, dy in v] for k, v in x.offsets.items()}
        self.assertEqual(got, {"h": [(0.5, -0.2)], "a": [(0, 0)], "t": [(0, 0)]})

    def test_a_tap_that_typed_another_letter_is_counted_by_meant_and_hit(self):
        e, t = tapped(1000, "tge")
        x = rep.analyse([APPEAR] + e + space(t) + [exercise(900, t + 500, "the", "the ")]).exercises
        self.assertEqual((dict(x.hits), sorted(x.offsets)), ({("h", "g"): 1}, ["e", "t"]))

    def test_a_word_with_a_delete_gives_no_offsets_or_hits(self):
        e, t = tapped(1000, "tg")
        e2, t = tapped(t + 200, "he", n0=10)
        ev = [APPEAR] + e + [{"t": t - 300, "e": "act", "a": "delete"}, {"t": t - 300, "e": "del"}] + e2
        x = rep.analyse(ev + space(t) + [exercise(900, t + 500, "the", "the ")]).exercises
        self.assertEqual((dict(x.hits), dict(x.offsets)), ({}, {}))

    def test_a_word_continued_after_deleting_back_into_it_is_left_out(self):
        # "tge " then delete the space, e and g, and type "he ": the letters belong to the first word, not to "at"
        e, t = tapped(1000, "tge")
        ev = [APPEAR] + e + space(t) + [{"t": t + 10, "e": "act", "a": "delete"}, {"t": t + 10, "e": "del"}] * 3
        e2, t = tapped(t + 200, "he", n0=10)
        e3, t = tapped(t + 200, "at", n0=20)
        ev += e2 + space(t - 300) + e3 + space(t)
        x = rep.analyse(ev + [exercise(900, t + 500, "the at", "the at ")]).exercises
        offsets = {k: [(round(dx, 6), round(dy, 6)) for dx, dy in v] for k, v in x.offsets.items()}
        self.assertEqual((dict(x.hits), offsets), ({("h", "g"): 1}, {"t": [(0, 0), (0, 0)], "e": [(0, 0)], "a": [(0, 0)]}))

    def test_the_same_uptime_in_another_boot_is_left_out(self):
        e, t = tapped(1000, "tge")
        x = rep.analyse([APPEAR] + e + space(t) + [exercise(900, t + 500, "the", "the ", wall="2026-11-14T08:00:00Z")]).exercises
        self.assertEqual(dict(x.hits), {})

    def test_a_sentence_typed_with_a_word_left_out_attributes_no_taps(self):
        # "mind we" for "mind if we": "we" sits where "if" was meant, and is the same length
        e, t = tapped(1000, "mind")
        e2, t = tapped(t + 100, "we", n0=10)
        ev = [APPEAR] + e + space(t - 200) + e2 + space(t)
        x = rep.analyse(ev + [exercise(900, t + 500, "mind if we", "mind we ")]).exercises
        self.assertEqual((dict(x.hits), dict(x.offsets)), ({}, {}))

    def test_a_window_is_matched_within_its_own_boot(self):
        # two boots whose uptime windows overlap: the other boot's second sentence started later in uptime than
        # this boot's, and its first one earlier
        e, t = tapped(1000, "tge")
        ev = [APPEAR] + e + space(t)
        other = [exercise(100, 200, "cat", "cat", wall="2026-11-14T07:58:20Z"), exercise(950, t + 500, "dog", "dog", wall="2026-11-14T07:58:20.85Z")]
        x = rep.analyse(ev + [exercise(900, t + 500, "the", "the ")] + other).exercises
        self.assertEqual(dict(x.hits), {("h", "g"): 1})

    def test_a_letter_typed_into_emoji_search_does_not_lend_its_touch_to_the_document(self):
        # "t" typed into emoji search at (0, 0), then "the" typed in the field on its keys' centres
        search = [{"t": 950, "e": "down", "n": 90, "key": "letters-t", "p": [0, 0], "fingers": 1},
                  {"t": 960, "e": "up", "n": 90, "key": "letters-t", "p": [0, 0], "verdict": "tap", "ms": 10},
                  {"t": 961, "e": "key", "text": "t", "p": [0, 0], "search": True}]
        e, t = tapped(1000, "the")
        x = rep.analyse([APPEAR] + search + e + space(t) + [exercise(900, t + 500, "the", "the ")]).exercises
        self.assertEqual(x.offsets["t"], [(0, 0)])

    def test_text_dictated_into_the_sentence_leaves_the_typed_words_unplaced(self):
        # "Did you see " dictated (logged by length only), then "the" typed and "teh" corrected
        dictated = [{"t": 950, "e": "dictation", "chars": 12, "words": 3}, {"t": 951, "e": "ins", "chars": 12}]
        e, t = tapped(1000, "tge")
        ev = [APPEAR] + dictated + e + [{"t": t, "e": "act", "a": "space"}] + [{"t": t, "e": "del"}] * 3 + [
            {"t": t, "e": "ins", "text": "the"}, {"t": t, "e": "autocorrect", "from": "tge", "to": "the"}, {"t": t, "e": "ins", "text": " "}]
        x = rep.analyse(ev + [exercise(900, t + 500, "Did you see the", "Did you see the ")]).exercises
        self.assertEqual((dict(x.hits), dict(x.offsets), dict(x.corrections)), ({}, {}, {"not placed": 1}))

    def test_a_keyboard_resized_mid_sentence_measures_taps_on_its_new_keys(self):
        # the keyboard narrows to 375 pt: t, h and e centred on its keys there
        narrow = {"t": 950, "e": "page", "page": "letters", "form": "phone", "width": 375}
        c, _ = rep.phone_letter_centres(375)
        e, t = tapped(1000, "the", at={i: c[ch] for i, ch in enumerate("the")})
        x = rep.analyse([APPEAR, narrow] + e + space(t) + [exercise(900, t + 500, "the", "the ")]).exercises
        got = {k: [(round(dx, 6), round(dy, 6)) for dx, dy in v] for k, v in x.offsets.items()}
        self.assertEqual(got, {"t": [(0, 0)], "h": [(0, 0)], "e": [(0, 0)]})

    def test_an_iphone_on_its_side_has_lower_keys(self):
        c, u = rep.phone_letter_centres(724)  # keys 32 pt high on rows 40 pt apart, 5 pt from the top
        self.assertEqual((round(u, 1), [round(v, 1) for v in c["t"]], round(c["b"][1], 1)), (66.2, [325.9, 21.0], 101.0))

    def test_taps_on_an_ipad_keyboard_give_no_offsets(self):
        pad = {"t": 950, "e": "page", "page": "letters", "form": "pad", "width": 820}
        e, t = tapped(1000, "the")
        x = rep.analyse([APPEAR, pad] + e + space(t) + [exercise(900, t + 500, "the", "the ")]).exercises
        self.assertEqual(dict(x.offsets), {})

    def test_a_tap_keeps_the_keyboard_it_landed_on(self):
        # "t" tapped on the 402 pt keyboard, which then narrows before "he": t is measured on the keyboard it hit
        e, t = tapped(1000, "t")
        c, _ = rep.phone_letter_centres(375)
        e2, t = tapped(t + 50, "he", at={0: c["h"], 1: c["e"]}, n0=10)
        narrow = {"t": t - 400, "e": "page", "page": "letters", "form": "phone", "width": 375}
        x = rep.analyse([APPEAR] + e + [narrow] + e2 + space(t) + [exercise(900, t + 500, "the", "the ")]).exercises
        got = {k: [(round(dx, 6), round(dy, 6)) for dx, dy in v] for k, v in x.offsets.items()}
        self.assertEqual(got, {"t": [(0, 0)], "h": [(0, 0)], "e": [(0, 0)]})

    def test_a_keyboard_resized_while_a_finger_is_down_measures_the_tap_where_it_landed(self):
        # the keyboard narrows between "t" going down and lifting: its landing point is on the 402 pt keys
        e, t = tapped(1000, "t")
        narrow = {"t": 1020, "e": "page", "page": "letters", "form": "phone", "width": 375}
        x = rep.analyse([APPEAR, e[0], narrow] + e[1:] + space(t) + [exercise(900, t + 500, "t", "t ")]).exercises
        self.assertEqual({k: [(round(dx, 6), round(dy, 6)) for dx, dy in v] for k, v in x.offsets.items()}, {"t": [(0, 0)]})

    def test_exercise_lines_after_the_keyboards_do_not_read_as_a_restart(self):
        keys = [{"t": 5_000_000 + 200 * i, "e": "key", "text": "a"} for i in range(6)]
        r = rep.analyse(keys + [exercise(1_000, 2_000, "a", "a"), exercise(3_000, 4_000, "b", "b")])
        self.assertEqual((len(r.kps), r.span_s, r.exercises.sentences), (1, 1.0, 2))

    def test_a_folder_holds_the_exercise_files_too(self):
        with tempfile.TemporaryDirectory() as d:
            Path(d, "keyboard.jsonl").write_text('{"t":2,"e":"key","text":"b"}\n')
            Path(d, "exercises.1.jsonl").write_text(json.dumps(exercise(1, 3, "a", "a")) + "\n")
            Path(d, "exercises.jsonl").write_text(json.dumps(exercise(4, 5, "b", "b")) + "\n")
            self.assertEqual([e["t"] for e in rep.read_events(Path(d))], [2, 1, 4])

    def test_text_and_json_reports_carry_the_exercise(self):
        e, t = tapped(1000, "tge", at={0: (180.9 - 3.42, 29)})
        r = rep.analyse([APPEAR] + e + space(t) + [exercise(900, t + 500, "the", "tge ")])
        self.assertIn("    t  -0.10  +0.00  (1)\n", rep.text_report(r) + "\n")
        self.assertIn("    h  g  1", rep.text_report(r))
        self.assertEqual(json.loads(json.dumps(rep.json_report(r)))["exercises"], {
            "sentences": 1, "words": 1, "wrong_words": [{"target": "the", "typed": "tge"}],
            "autocorrect": {"to_target": 0, "other_word": 0, "not_placed": 0}, "kps_median": 7.33,  # 4 keys (t g e, space) from 1041 to 1450 ms
            "offsets": {"e": {"dx": 0.0, "dy": 0.0, "n": 1}, "t": {"dx": -0.1, "dy": 0.0, "n": 1}},
            "hits": [{"meant": "h", "hit": "g", "n": 1}]})
        self.assertIsNone(rep.json_report(rep.analyse([APPEAR]))["exercises"])

    def test_edit_times_by_kind_and_part(self):
        ev = [{"t": 0, "e": "appear"},
              {"t": 10, "e": "kt", "kind": "key", "engine": 1.0, "bar": 2.0, "bold": 0.5, "ms": 4.0},
              {"t": 20, "e": "kt", "kind": "key", "engine": 3.0, "bar": 4.0, "bold": 1.5, "ms": 9.0},
              {"t": 30, "e": "kt", "kind": "delete", "engine": 0.2, "bar": 0.3, "bold": 0.1, "ms": 0.8}]
        r = rep.analyse(ev)
        self.assertEqual(rep.json_report(r)["edit_ms"],
            {"key": {"ms": {"median": 6.5, "p95": 9.0, "n": 2}, "engine": {"median": 2.0, "p95": 3.0, "n": 2},
                     "bar": {"median": 3.0, "p95": 4.0, "n": 2}, "bold": {"median": 1.0, "p95": 1.5, "n": 2}},
             "delete": {"ms": {"median": 0.8, "p95": 0.8, "n": 1}, "engine": {"median": 0.2, "p95": 0.2, "n": 1},
                        "bar": {"median": 0.3, "p95": 0.3, "n": 1}, "bold": {"median": 0.1, "p95": 0.1, "n": 1}}})
        self.assertIn("  key (2): ms median 6.5 p95 9.0, engine median 2.0 p95 3.0", rep.text_report(r))

    def test_dictation_start_needs_a_mic_key(self):
        ev = [{"t": 1000, "e": "act", "a": "mic"}, {"t": 1000, "e": "dictation-state", "state": "idle"},
              {"t": 1180, "e": "dictation-state", "state": "listening"},
              {"t": 4000, "e": "dictation-state", "state": "transcribing"},
              {"t": 5000, "e": "dictation-state", "state": "listening"}]
        r = rep.analyse(ev)
        self.assertEqual(rep.json_report(r)["mic_to_panel_ms"], {"median": 180, "p95": 180, "n": 1})
        self.assertIn("Dictation start (mic key to recording panel, ms; 1): median 180.0 p95 180.0", rep.text_report(r))

    def test_older_drawn_lines_still_give_lift_times_by_kind(self):
        ev = [{"t": 10, "e": "drawn", "kind": "key", "fromLift": 40, "immediate": False},
              {"t": 20, "e": "drawn", "kind": "key", "fromLift": 44},
              {"t": 30, "e": "drawn", "kind": "delete", "fromLift": None},
              {"t": 40, "e": "drawn", "kind": "swipe-apply", "fromLift": 60}]
        r = rep.analyse(ev)
        j = rep.json_report(r)
        self.assertEqual((j["lift_to_screen_ms"], j["edit_to_screen_ms"]), (
            {"key": {"median": 42, "p95": 44, "n": 2}, "swipe-apply": {"median": 60, "p95": 60, "n": 1}}, {}))
        self.assertEqual(rep.text_report(r).splitlines()[-3:], ["Lift to screen (iOS's own estimate, ms)",
            "  key (2): median 42.0 p95 44.0", "  swipe-apply (1): median 60.0 p95 60.0"])

    def test_edit_to_screen_by_kind_needs_no_lift(self):
        r = rep.analyse([{"t": 10, "e": "drawn", "kind": "key", "fromLift": 44, "fromEdit": 25},
                         {"t": 20, "e": "drawn", "kind": "delete", "fromLift": None, "fromEdit": 21}])
        self.assertEqual(rep.json_report(r)["edit_to_screen_ms"], {"key": {"median": 25, "p95": 25, "n": 1},
                                                                  "delete": {"median": 21, "p95": 21, "n": 1}})
        self.assertEqual(rep.text_report(r).splitlines()[-3:], ["Edit to screen (iOS's own estimate, ms)",
            "  delete (1): median 21.0 p95 21.0", "  key (1): median 25.0 p95 25.0"])

    def test_a_second_or_more_after_lift_is_counted_apart(self):
        r = rep.analyse([{"t": i, "e": "drawn", "kind": "swipe-apply", "fromLift": ms} for i, ms in enumerate([-1, 999, 1000, 1500])])
        j = rep.json_report(r)
        self.assertEqual((j["lift_to_screen_ms"], j["lift_to_screen_stalls"]), ({"swipe-apply": {"median": 999, "p95": 999, "n": 1}}, {"swipe-apply": 2}))
        self.assertIn("  1 s or more after the lift: swipe-apply 2", rep.text_report(r))

    def test_swipe_decode_times(self):
        ev = [{"t": 0, "e": "appear"},
              {"t": 10, "e": "swipe", "candidates": [{"w": "to", "s": -1}], "applied": True, "decodeMs": 3.0},
              {"t": 20, "e": "swipe", "candidates": [], "applied": False, "decodeMs": 9.0},
              {"t": 30, "e": "swipe", "ignored": "emoji search"},
              {"t": 40, "e": "swipe", "candidates": [{"w": "he", "s": -1}], "applied": True}]  # an older build's line
        self.assertEqual(rep.json_report(rep.analyse(ev))["decode_ms"], {"median": 6.0, "p95": 9.0, "n": 2})
        self.assertIn("Swipe decode (the decoder's own time, ms; 2): median 6.0 p95 9.0", rep.text_report(rep.analyse(ev)))

    def test_window_keeps_the_sessions_opened_in_it_across_a_reboot(self):
        # a boot whose uptime ran past the next boot's: cut by position, not by t
        ev = [{"t": 9_000_000, "e": "appear", "wall": "2026-11-12T10:00:00Z"}, {"t": 9_000_010, "e": "key", "text": "x"},
              {"t": 10, "e": "appear", "wall": "2026-11-29T10:00:00Z"}, {"t": 20, "e": "key", "text": "a"},
              {"t": 30, "e": "appear", "wall": "2026-11-29T18:00:00Z"}, {"t": 40, "e": "key", "text": "b"},
              exercise(5, 6, "a", "a", wall="2026-11-29T10:00:05Z"), exercise(35, 36, "b", "b", wall="2026-11-29T18:00:05Z")]
        self.assertEqual([e["t"] for e in rep.window(ev, after="2026-11-29T17:00:00Z")], [30, 40, 35])
        self.assertEqual([e["t"] for e in rep.window(ev, after="2026-11-29T09:00:00Z", before="2026-11-29T17:00:00Z")], [10, 20, 5])
        self.assertEqual([e["t"] for e in rep.window(ev, before="2026-11-29T09:00:00Z")], [9_000_000, 9_000_010])
        self.assertEqual([e["e"] for e in rep.window(ev, after="2026-11-30T00:00:00Z")], [])


    def test_a_dropped_letter_reads_the_gap_where_it_belongs(self):
        def word(t, letters, gaps):
            out = []
            for ch, gap in zip(letters, gaps + [150]):
                out += [{"t": t, "e": "down", "n": 1, "key": f"letters-{ch}", "fingers": 1}, {"t": t + 40, "e": "key", "text": ch}]
                t += gap
            return out + [{"t": t, "e": "down", "n": 1, "key": "space", "fingers": 1}, {"t": t + 40, "e": "act", "a": "space"}], t + 100
        ev = [{"t": 0, "e": "appear", "width": 402}]
        # "mssage": a 300 ms gap from m to s, where the e belongs, against 150 ms elsewhere
        e, t = word(10, "mssage", [300, 150, 150, 150, 150])
        ev += e + [{"t": t, "e": "autocorrect", "from": "mssage", "to": "message"}]
        # "frm": the next word's first key lands before the autocorrect line, and the pace never changes
        e, t = word(t, "frm", [150, 150])
        ev += e + [{"t": t, "e": "down", "n": 2, "key": "letters-t", "fingers": 2}, {"t": t + 1, "e": "autocorrect", "from": "frm", "to": "from"}]
        # a doubled letter could be lost on either side of its twin: no gap is read
        e, t = word(t + 100, "mesage", [150, 300, 150, 150, 150])
        ev += e + [{"t": t, "e": "autocorrect", "from": "mesage", "to": "message"}]
        # "agre": the second e may be the last letter, which has no gap, so the long gap before the e is not read
        e, t = word(t + 100, "agre", [150, 150, 300])
        ev += e + [{"t": t, "e": "autocorrect", "from": "agre", "to": "agree"}]
        # iPad: a full stop ends the word, and the correction it brings reads this word's taps, not an earlier one's
        e, t = word(t + 100, "thik", [150, 150, 150])
        ev += e[:-2] + [{"t": t, "e": "down", "n": 1, "key": "letters-.", "fingers": 1}, {"t": t + 1, "e": "autocorrect", "from": "thik", "to": "think"}]
        e, t = word(t + 100, "thik", [150, 150, 450])
        ev += e[:-2] + [{"t": t, "e": "down", "n": 1, "key": "letters-.", "fingers": 1}, {"t": t + 1, "e": "autocorrect", "from": "thik", "to": "think"}]
        # a correction of another kind, and one with the letter at the end, read no gap
        ev += [{"t": t + 10, "e": "autocorrect", "from": "i", "to": "I"}, {"t": t + 11, "e": "autocorrect", "from": "dont", "to": "don't"}]
        ev += [{"t": t + 20, "e": "stray", "p": [200, -12], "in": "SuggestionBar"}, {"t": t + 30, "e": "stray", "p": [10, -3], "in": "SuggestionBar"}]
        r = rep.analyse(ev)
        self.assertEqual([(a, b, c, round(x, 2)) for a, b, c, x in r.dropped], [("mssage", "message", "e", 2.0), ("frm", "from", "o", 1.0),
                                                                                      ("thik", "think", "n", 1.0), ("thik", "think", "n", 3.0)])
        self.assertEqual(r.stray, {"SuggestionBar": 2})
        text = rep.text_report(r)
        self.assertIn("Dropped letters (autocorrect put one back)\n  4, with a gap of 1.5x", text)
        self.assertIn("2 of 4 (50%)", text)
        self.assertIn("    mssage -> message (e, 2.0x)", text)
        self.assertIn("Touches off the keys\n  SuggestionBar 2", text)
        j = rep.json_report(r)
        self.assertEqual(j["dropped_letters"][0], {"typed": "mssage", "corrected": "message", "letter": "e", "gap_ratio": 2.0})
        self.assertEqual(j["stray_touches"], {"SuggestionBar": 2})


    def test_window_touches_are_counted_with_their_size(self):
        ev = [{"t": 0, "e": "touch", "ms": 60, "radius": 20.0, "cancelled": False, "reached": True},
              {"t": 10, "e": "touch", "ms": 9, "radius": 6.0, "cancelled": True, "reached": False},
              {"t": 20, "e": "touch", "ms": 50, "radius": 12.0, "cancelled": False, "reached": None}]
        r = rep.analyse(ev)
        self.assertEqual(rep.json_report(r)["window_touches"], {"touches": 3, "cancelled": 1, "radius_pt": {
            "reached": {"median": 20.0, "p95": 20.0, "n": 1}, "not": {"median": 6.0, "p95": 6.0, "n": 1}}})
        self.assertIn("Touches at the keyboard's window\n  3, cancelled 1\n    reached the keys 1: contact radius median 20.0 p95 20.0 pt, "
                      "smallest 20.0\n    never reached the keys 1: contact radius median 6.0 p95 6.0 pt, smallest 6.0", rep.text_report(r))

    def test_storage_lines_say_what_takes_the_space(self):
        ev = [{"t": 1, "e": "key", "text": "a"},
              {"t": 2, "e": "storage", "why": "loaded", "model": "cohereNano", "wall": "2026-12-26T17:00:00Z", "version": "185",
               "load_s": 21.34, "loaded_before": True, "mb": 3640.0,
               "parts": [{"what": "cohereNano", "mb": 454.0, "in": [{"folder": "shared", "made": "2026-12-18T09:00:00Z", "files": []}]},
                         {"what": "compiled", "mb": 2559.0}],
               "copies": [{"os": "24B1", "id": "AAAA", "mb": 2000.0, "unfinished_mb": 100.5, "made": "2026-12-20T09:00:00Z", "read": "2026-12-21T09:00:00Z"},
                          {"os": "24B1", "id": "BBBB", "mb": 500.0}, {"os": "24A9", "id": "CCCC", "mb": 59.0}],
               "copies_n": 3, "copies_rest_mb": 0.0}]
        report = rep.storage_json(ev)
        self.assertEqual([r["copies_by_os"] for r in report],
                         [{"24B1": {"copies": 2, "mb": 2500.0, "unfinished_mb": 100.5}, "24A9": {"copies": 1, "mb": 59.0, "unfinished_mb": 0.0}}])
        self.assertEqual(rep.storage_lines(ev), [
            "", "Speech model storage (MB)",
            "  2026-12-26T17:00:00Z build 185 (loaded, loaded in 21.3 s): 3640.0",
            "    cohereNano 454.0; shared since 2026-12-18", "    compiled 2559.0",
            "    compiled on iOS 24B1: 2 copies, 2500.0, unfinished 100.5", "    compiled on iOS 24A9: 1 copies, 59.0",
            "  the last line's copies, biggest first: id, MB, made, last read",
            "    AAAA 2000.0 2026-12-20T09:00:00Z 2026-12-21T09:00:00Z", "    BBBB 500.0 ? ?", "    CCCC 59.0 ? ?"])
        self.assertEqual(rep.storage_lines(ev[:1]), [])

    def test_storage_says_why_delete_was_off(self):
        lines = rep.storage_lines([{"t": 1, "e": "storage", "why": "shown", "delete_block": "loading", "mb": 1.0}])
        self.assertEqual(lines[2], "  ? build ? (shown, Delete off: loading): 1.0")

    def test_edits_drawn_late_are_distinct_from_all_late_updates(self):
        ev = [{"t": 10, "e": "drawn", "spare": 4, "updates": 8, "missed": 1},
              {"t": 20, "e": "drawn", "spare": -2, "updates": 9, "missed": 2},
              {"t": 30, "e": "drawn", "spare": 0, "updates": 3, "missed": 0}]
        r = rep.analyse(ev)
        self.assertEqual(rep.json_report(r)["drawn"], {"spare_ms": {"median": 0, "p95": 4, "n": 3}, "edits_late": 1,
                                                       "updates": 20, "updates_missed": 3})
        self.assertEqual(rep.text_report(r).splitlines()[-3:], ["Keyboard updates",
            "  spare (ms): median 0.0 p95 4.0; edits drawn late 1 of 3 (33%)", "  updates late 3 of 20 (15%)"])

    def test_touches_lost_before_the_keys_are_counted_by_recogniser(self):
        gate = "_UISystemGestureGateGestureRecognizer:5:delays"
        ev = [{"t": 0, "e": "lost", "p": [40, 90], "cancelled": True, "by": gate},
              {"t": 10, "e": "lost", "p": [210, 80], "cancelled": True, "by": gate},
              {"t": 20, "e": "lost", "p": [160, 120], "cancelled": False, "by": ""}]
        r = rep.analyse(ev)
        self.assertEqual(r.lost, {gate: 2, "none": 1})
        self.assertEqual(r.lost_cancelled, 2)
        text = rep.text_report(r)
        self.assertIn("Touches on the keys that never reached them\n  3, cancelled by iOS 2;", text)
        self.assertIn(f"    {gate}: 2\n    none: 1", text)
        self.assertEqual(rep.json_report(r)["lost_touches"], {"by": {gate: 2, "none": 1}, "cancelled": 2})

    def letters(self, word, before, t=0, n0=1, sent=None):
        """A word typed with the app's text length on each key line; `before` is one length per letter."""
        ev = []
        for i, (ch, had) in enumerate(zip(word, before)):
            ev += [{"t": t, "e": "down", "n": n0 + i, "key": f"letters-{ch}", "fingers": 1},
                   {"t": t + 40, "e": "up", "n": n0 + i, "verdict": "tap", "key": f"letters-{ch}", "liftKey": f"letters-{ch}"},
                   {"t": t + 40, "e": "key", "text": ch, "search": False, "before": had}]
            if sent is None or i in sent:
                ev.append({"t": t + 41, "e": "ins", "text": ch})
            t += 150
        return ev

    def funnel(self, ev):
        return rep.json_report(rep.analyse(ev))["touch_to_letter"]

    def test_letters_are_followed_from_the_touch_to_the_app(self):
        ev = [{"t": 0, "e": "appear"}] + self.letters("ab", [0, 1])
        ev += [{"t": 400, "e": "down", "n": 3, "key": "letters-c"}, {"t": 410, "e": "down", "n": 4, "key": "letters-d"},
               {"t": 420, "e": "rollover", "n": 3, "key": "letters-c", "by": 4}, {"t": 420, "e": "up", "n": 4, "verdict": "tap", "key": "letters-d"},
               {"t": 420, "e": "key", "text": "c", "before": 2}, {"t": 420, "e": "ins", "text": "c"},
               {"t": 420, "e": "key", "text": "d", "before": 3}, {"t": 420, "e": "ins", "text": "d"},
               {"t": 430, "e": "up", "n": 3, "verdict": "rolled", "key": "letters-c"},
               # slid onto a letter that is then never typed; a key that types nothing in the app; iOS takes one away
               {"t": 500, "e": "down", "n": 5, "key": "shift"}, {"t": 540, "e": "up", "n": 5, "verdict": "slide", "key": "shift", "liftKey": "letters-e"},
               {"t": 600, "e": "down", "n": 6, "key": "letters-f"}, {"t": 640, "e": "up", "n": 6, "verdict": "accent", "key": "letters-f"},
               {"t": 640, "e": "key", "text": "f", "before": 4},
               {"t": 700, "e": "down", "n": 7, "key": "letters-g"}, {"t": 720, "e": "up", "n": 7, "verdict": "cancelled", "key": "letters-g"},
               {"t": 800, "e": "down", "n": 8, "key": "space"}, {"t": 840, "e": "up", "n": 8, "verdict": "tap", "key": "space"},
               {"t": 840, "e": "act", "a": "space"}, {"t": 840, "e": "ins", "text": " "},
               {"t": 850, "e": "lost", "p": [1, 1], "cancelled": True, "by": ""},
               {"t": 900, "e": "down", "n": 9, "key": "letters-h"}, {"t": 2000, "e": "appear"}]
        self.assertEqual(self.funnel(ev), {"touches": 9, "never_reached_keys": 1, "cancelled": 1, "no_lift": 1, "letters_due": 6,
                                           "letters_typed": 5, "not_sent": 1, "app_checks": 4, "not_in_app": 0, "app_unclear": 0})
        self.assertIn("From touch to letter\n  9 touches reached the keys, 1 did not; iOS cancelled 1, 1 have no lift\n"
                      "  6 letters due, 5 typed, 1 of those not sent to the app; 0 not in the app's text (looked 4 times, 0 unclear)",
                      rep.text_report(rep.analyse(ev)))

    def test_the_keys_that_turn_the_page_owe_no_letter(self):
        ev = []
        for i, key in enumerate(("numbers", "symbols", "numbers-right", "symbols-right", "page", "shift", "numbers-5", "letters-.com", "symbols--")):
            ev += [{"t": i * 100, "e": "down", "n": i, "key": key}, {"t": i * 100 + 40, "e": "up", "n": i, "verdict": "tap", "key": key}]
        self.assertEqual(self.funnel(ev)["letters_due"], 3)

    def test_the_last_touch_and_letter_of_a_log_count_too(self):
        ev = self.letters("ab", [0, 1], sent={0}) + [{"t": 400, "e": "down", "n": 3, "key": "letters-c"}]
        f = self.funnel(ev)
        self.assertEqual((f["not_sent"], f["no_lift"]), (1, 1))
        f = self.funnel(ev + [{"t": 900, "e": "appear"}, {"t": 950, "e": "disappear"}])  # counted once
        self.assertEqual((f["not_sent"], f["no_lift"]), (1, 1))

    def test_the_cursor_moved_back_right_after_a_letter_is_unclear_not_missing(self):
        ev = self.letters("ab", [0, 1]) + [{"t": 300, "e": "host", "kind": "selection", "chars": 1}]
        f = self.funnel(ev + self.letters("cd", [1, 2], t=400, n0=3))
        self.assertEqual((f["not_in_app"], f["app_unclear"]), (0, 1))
        ev[-1]["kind"] = "text"  # the app's own text is a letter short, and stays so
        f = self.funnel(ev + self.letters("cd", [1, 2], t=400, n0=3))
        self.assertEqual((f["not_in_app"], f["app_unclear"]), (1, 0))

    def missing(self, ev):
        f = self.funnel(ev)
        return f["not_in_app"], f["app_checks"]

    def test_a_letter_the_app_did_not_keep_is_counted_once(self):
        self.assertEqual(self.missing(self.letters("hello", [10, 11, 11, 12, 13])), (1, 4))
        self.assertEqual(self.missing(self.letters("hello", [10, 11, 12, 13, 14])), (0, 4))

    def test_an_app_that_is_a_letter_behind_loses_nothing(self):
        self.assertEqual(self.missing(self.letters("hello", [10, 11, 11, 13, 14])), (0, 4))
        self.assertEqual(self.missing(self.letters("hellos", [10, 11, 11, 12, 13, 15])), (0, 5))  # behind for longer, then caught up

    def test_the_apps_own_changes_are_not_missing_letters(self):
        typed = self.letters("ab", [50, 51])
        for name, between, before in (
            ("the user moves the cursor back", [{"t": 5000, "e": "host", "kind": "selection", "chars": 50}], [50, 51]),
            ("the app sends the message", [{"t": 400, "e": "host", "kind": "text", "chars": 0}], [0, 1]),
            ("our own cursor drag", [{"t": 400, "e": "cursor", "by": -2}], [50, 51]),
            ("another field", [{"t": 400, "e": "field"}], [50, 51]),
            ("a delete", [{"t": 400, "e": "act", "a": "delete"}, {"t": 400, "e": "del"}], [51, 52]),
            ("an emoji", [{"t": 400, "e": "ins", "text": "👍🏽"}], [53, 54]),
            ("a long text's capped count", [{"t": 400, "e": "host", "kind": "text", "chars": 160}], [52, 53]),
            ("an app that does not say", [{"t": 400, "e": "key", "text": "x", "before": -1}, {"t": 400, "e": "ins", "text": "x"}], [52, 53]),
        ):
            with self.subTest(name):
                self.assertEqual(self.missing(typed + between + self.letters("cde", before + [before[1] + 1], t=6000, n0=3))[0], 0)

    def test_a_log_from_before_the_lengths_says_so(self):
        e, _ = typed(0, "teh")
        r = rep.analyse(e)
        self.assertEqual(rep.json_report(r)["touch_to_letter"]["app_checks"], 0)
        self.assertIn("the app's text was not logged", rep.text_report(r))

    def test_update_rate_uses_the_later_count_and_the_gap_between_draws(self):
        ev = [{"t": 0, "e": "appear"}, {"t": 10, "e": "drawn", "updates": 50}, {"t": 90, "e": "key"},
              {"t": 110.1, "e": "drawn", "updates": 12}, {"t": 310.1, "e": "drawn", "updates": 16},
              {"t": 410.1, "e": "drawn", "updates": 6}]
        r = rep.analyse(ev)
        self.assertEqual(rep.json_report(r)["updates_per_second"], {"median": 80, "p95": 119.88, "n": 3})
        self.assertEqual(rep.text_report(r).splitlines()[-1], "  updates per second: median 80.0 (n=3)")

    def test_update_rate_excludes_gaps_of_40_and_450_ms(self):
        ev = [{"t": t, "e": "drawn", "updates": 5} for t in (0, 40, 81, 530, 980)]
        self.assertEqual(rep.analyse(ev).updates_per_second, [5000 / 41, 5000 / 449])

    def test_update_rate_does_not_span_openings(self):
        ev = [{"t": 0, "e": "drawn", "updates": 2}, {"t": 50, "e": "appear"}, {"t": 100, "e": "drawn", "updates": 4},
              {"t": 200, "e": "drawn", "updates": 12}, {"t": 220, "e": "disappear"}, {"t": 300, "e": "drawn", "updates": 2}]
        self.assertEqual(rep.analyse(ev).updates_per_second, [120])

    def test_update_rate_follows_the_phone_state(self):
        ev = [{"t": 0, "e": "appear", "lowPower": False, "thermal": "nominal"},
              {"t": 10, "e": "drawn", "updates": 2}, {"t": 110, "e": "drawn", "updates": 12},
              {"t": 120, "e": "power", "lowPower": False, "thermal": "serious"}, {"t": 210, "e": "drawn", "updates": 11},
              {"t": 310, "e": "drawn", "updates": 8},
              {"t": 320, "e": "power", "lowPower": True, "thermal": "serious"}, {"t": 410, "e": "drawn", "updates": 7},
              {"t": 510, "e": "drawn", "updates": 6},
              {"t": 520, "e": "appear"}, {"t": 610, "e": "drawn", "updates": 1}, {"t": 710, "e": "drawn", "updates": 9}]
        r = rep.analyse(ev)
        self.assertEqual(r.updates_per_second, [120, 110, 80, 70, 60, 90])  # those across a change count here only
        self.assertEqual(rep.json_report(r)["updates_per_second_by_state"], {
            "normal": {"median": 120, "p95": 120, "n": 1}, "thermal serious": {"median": 80, "p95": 80, "n": 1},
            "Low Power Mode": {"median": 60, "p95": 60, "n": 1}})
        self.assertEqual(rep.text_report(r).splitlines()[-3:], ["    normal: median 120.0 (n=1)",
            "    thermal serious: median 80.0 (n=1)", "    Low Power Mode: median 60.0 (n=1)"])


if __name__ == "__main__":
    unittest.main()
