"""Report a single seven-block timing.jsonl. All durations below are in ms."""

import json
import math
import random
import sys
from statistics import mean, median


SCHEDULE = [("apple", 30), ("v2t", 30), ("apple", 0), ("v2t", 0), ("apple", 0), ("v2t", 0), ("apple", 0)]


def read_blocks(rows):
    states = {}
    taps = [{} for _ in SCHEDULE]
    for row in rows:
        b = row["block"]
        if b not in range(len(SCHEDULE)) or (row["keyboard"], row["delay"]) != SCHEDULE[b]:
            raise ValueError("wrong block order, keyboard or delay")
        if row["type"] == "block" and b not in states:
            states[b] = row
        elif row["type"] == "letter" and row["index"] not in taps[b]:
            taps[b][row["index"]] = row
        else:
            raise ValueError("duplicate or unknown record")
    if len(states) != len(SCHEDULE):
        raise ValueError("incomplete run")
    count = states[0]["count"]
    for b, block in enumerate(taps):
        if states[b]["count"] != count or count <= 0 or not block.keys() <= set(range(count)):
            raise ValueError("inconsistent letter indices")
        times = [row["down"] for _, row in sorted(block.items()) if row.get("down") is not None]
        if any(right <= left for left, right in zip(times, times[1:])):
            raise ValueError("touch times disagree with indices")
    return states, taps, count


def measure(block, interval):
    samples = {}
    for i, row in block.items():
        down, up, changed, shown = (row.get(k) for k in ("down", "up", "changed", "shown"))
        if any(t is None or not math.isfinite(t) for t in (down, up, changed, shown)):
            continue
        # A missing touch must not extend the window by a whole extra key.
        following = block.get(i + 1, {}).get("down")
        end = min(down + interval, following if following is not None else math.inf)
        if down < up < end and down <= changed < end and shown >= changed:
            samples[i] = tuple(round(ms * 1000, 6) for ms in (shown - up, changed - up, shown - changed))
    return samples


def summary(label, blocks, samples, taps, count):
    values = [v for b in blocks for v in samples[b].values()]
    rates = [r["rate"] for b in blocks for r in taps[b].values() if r.get("rate") is not None]
    n = len(values)
    stats = "- - - -"
    if n:
        total, change, draw = zip(*values)
        p95 = sorted(total)[math.ceil(n * 0.95) - 1]
        stats = f"{median(total):.2f} {p95:.2f} {median(change):.2f} {median(draw):.2f}"
    hz = f"{mean(rates):.1f}" if rates else "-"
    return f"{label} {n} {len(blocks) * count - n} {stats} {hz}"


def interval(deltas):
    # Resample sentence positions, keeping all repeats of a position together.
    rng = random.Random(0)
    draws = sorted(median(rng.choices(deltas, k=len(deltas))) for _ in range(10_000))
    return draws[250], draws[9749]


def report(rows):
    states, taps, count = read_blocks(rows)
    samples = [measure(block, states[b]["interval"]) for b, block in enumerate(taps)]
    lines = ["block keyboard delay_ms n missing up-shown_ms p95_ms up-changed_ms changed-shown_ms updates/s"]
    for b, (keyboard, delay) in enumerate(SCHEDULE):
        state = states[b]
        lines.append(summary(f"{b} {keyboard} {delay}", [b], samples, taps, count)
                     + f" lowPower={state['lowPower']} thermal={state['thermal']}")

    def common(*blocks):
        return sorted(set.intersection(*(set(samples[b]) for b in blocks)))

    def total(b, i):
        return samples[b][i][0]

    frames = [s["frameMs"] for s in states.values()]
    if not all(f and math.isfinite(f) and f > 0 for f in frames):
        return "\n".join(lines + ["no frame interval", "not comparable"]), False
    frame = round(min(frames), 6)
    valid = True
    for check, blocks in [(0, (2, 4, 6)), (1, (3, 5))]:
        keyboard, delay = SCHEDULE[check]
        lines.append(summary(f"all {keyboard} 0", blocks, samples, taps, count))
        indices = common(check, *blocks)
        shift = median(total(check, i) - median(total(b, i) for b in blocks) for i in indices) if indices else None
        # A letter shows on a whole frame, so a real delay can read up to one frame short or long.
        passed = shift is not None and abs(round(shift, 6) - delay) < frame
        valid &= passed
        value = f"{shift:+.2f} ms" if indices else "no pairs"
        lines.append(f"{keyboard} delay: {'pass' if passed else 'fail'} ({value})")

    anchors = common(2, 6)
    if anchors:
        drift = median(total(6, i) for i in anchors) - median(total(2, i) for i in anchors)
        lines.append(f"Apple last minus first: {drift:+.2f} ms (one frame {frame:.2f} ms)")
        valid &= abs(round(drift, 6)) <= frame
    else:
        lines.append("Apple first/last: missing pairs")
        valid = False
    if len({s['lowPower'] for s in states.values()}) != 1:
        lines.append("Low Power Mode changed")
        valid = False
    indices = common(2, 3, 4, 5, 6)
    if not valid or not indices:
        return "\n".join(lines + ["not comparable"]), False
    # Each v2t observation sits between two Apple observations of the same letter.
    deltas = [mean(total(b, i) - (total(b - 1, i) + total(b + 1, i)) / 2 for b in (3, 5)) for i in indices]
    low, high = interval(deltas)
    lines.append(f"v2t minus Apple: {median(deltas):+.2f} ms (bootstrap 95% interval {low:+.2f} to {high:+.2f}; {len(indices)} pairs)")
    return "\n".join(lines), True


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit("usage: report.py timing.jsonl")
    try:
        with open(sys.argv[1], encoding="utf-8") as file:
            text, comparable = report(json.loads(line) for line in file)
    except (ValueError, KeyError, TypeError, OSError) as error:
        sys.exit(f"not comparable: {error}")
    print(text)
    sys.exit(0 if comparable else 1)
