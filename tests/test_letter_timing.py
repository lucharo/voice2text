"""Exercise the public report with made-up touch and frame times, in seconds."""

import unittest

from utils.kb_letter_timing.report import report


def run_rows(apple_delay=30, v2t_delay=30, drift=0):
    # Both v2t blocks are 2, 4, 6, 8, 10 ms behind the neighbouring Apple average.
    rows = []
    for b, keyboard in enumerate(("apple", "v2t", "apple", "v2t", "apple", "v2t", "apple")):
        base = dict(block=b, keyboard=keyboard, delay=30 if b < 2 else 0)
        rows.append(dict(base, type="block", count=5, interval=0.25, frameMs=10, lowPower=False, thermal=1))
        for i in range(5):
            down = 100 + 10 * b + i * .250
            up = down + .060
            extra = (apple_delay, v2t_delay, 0, 0, 0, 0, drift)[b]
            latency = 20 + i + extra + (2 + 2 * i if keyboard == "v2t" else 0)
            rows.append(dict(base, type="letter", index=i, down=down, up=up,
                             changed=up + (latency - 8) / 1000, shown=up + latency / 1000,
                             updates=15, rate=60))
    return rows


class LetterTiming(unittest.TestCase):
    def test_paired_summary_and_bootstrap(self):
        text, ok = report(reversed(run_rows(apple_delay=21, v2t_delay=39)))
        self.assertTrue(ok, text)
        self.assertIn("2 apple 0 5 0 22.00 24.00 14.00 8.00 60.0 lowPower=False thermal=1", text)
        self.assertIn("all v2t 0 10 0 28.00 34.00 20.00 8.00 60.0", text)
        self.assertIn("v2t minus Apple: +6.00 ms (bootstrap 95% interval +2.00 to +10.00; 5 pairs)", text)

    def test_missing_and_late_changes_do_not_shift_the_pairing(self):
        rows = run_rows()
        rows[19]["changed"] = None  # block 3, index 0
        rows[20]["changed"] = rows[21]["changed"]
        rows[20]["shown"] = rows[21]["shown"]
        del rows[23]  # index 4 never arrived
        text, ok = report(rows)
        self.assertTrue(ok, text)
        self.assertIn("3 v2t 0 2 3 29.50 31.00 21.50 8.00", text)
        self.assertIn("v2t minus Apple: +7.00 ms (bootstrap 95% interval +6.00 to +8.00; 2 pairs)", text)

    def test_each_delay_is_required(self):
        for keyboard, delay in [("apple", 20), ("v2t", 40)]:
            with self.subTest(keyboard=keyboard):
                text, ok = report(run_rows(**{keyboard + "_delay": delay}))
                self.assertFalse(ok)
                self.assertIn(f"{keyboard} delay: fail", text)
                self.assertNotIn("v2t minus Apple", text)

    def test_one_frame_is_allowed_but_larger_drift_is_not(self):
        text, ok = report(run_rows(drift=10))
        self.assertTrue(ok, text)
        self.assertIn("v2t minus Apple: +3.50 ms", text)
        for drift in (-11, 11):
            with self.subTest(drift=drift):
                text, ok = report(run_rows(drift=drift))
                self.assertFalse(ok)
                self.assertIn("not comparable", text)
                self.assertNotIn("v2t minus Apple", text)

    def test_mixed_power_or_missing_frame_refuses_comparison(self):
        for key, value in [("lowPower", True), ("frameMs", None)]:
            with self.subTest(key=key):
                rows = run_rows()
                rows[12][key] = value
                text, ok = report(rows)
                self.assertFalse(ok)
                self.assertNotIn("v2t minus Apple", text)

    def test_disjoint_positions_are_not_a_comparison(self):
        rows = run_rows()
        for row in rows:
            if row["type"] == "letter" and (row["index"] < 2) == (row["keyboard"] == "apple"):
                row["shown"] = None
        text, ok = report(rows)
        self.assertIn("apple delay: pass", text)
        self.assertIn("v2t delay: pass", text)
        self.assertFalse(ok)
        self.assertIn("not comparable", text)
        self.assertNotIn("v2t minus Apple", text)

    def test_invalid_runs_are_rejected(self):
        rows = run_rows()
        for bad in [rows[:-6], rows + [rows[1]], [dict(rows[0], delay=0)] + rows[1:],
                    [dict(rows[0], count=6)] + rows[1:],
                    rows[:1] + [dict(rows[1], down=rows[2]["down"])] + rows[2:]]:
            with self.assertRaises(ValueError):
                report(bad)
