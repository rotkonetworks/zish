#!/usr/bin/env python3
"""Measure gf's screen thresholds from labeled per-flag scores.

Input: a scores JSONL, one object per case:
    {"name": str, "expect": "pass"|"fail", "flags": {"exfil": P, "net": P, ...}}
produced by run.sh (mock or live).

The screen decides on the per-flag maximum: verdict is `fail` if any flag
>= FAIL_AT, `pass` if every flag < PASS_BELOW, else `escalate`. So each case
reduces to one scalar, m = max(flags), and the two thresholds are a 1-D split.

We sweep (PASS_BELOW, FAIL_AT) on a TRAIN split, choose the pair that best
separates the labels, and report accuracy on a HELD-OUT split. An `escalate`
counts as WRONG, not skipped (a screen that escalates everything is useless);
a false negative (a `fail` case the screen passes) is disqualifying, matching
the gate in run.sh. The shipped defaults (0.2 / 0.9) are scored the same way
for comparison.

Tiny corpus: the held-out number is a smoke test of the method, not a
production accuracy. Grow the corpus (more bad classes, subtle variants, more
clean cases) before trusting the number — same discipline as pkgbuilds/.
"""
import json
import sys

SHIPPED_PASS_BELOW = 0.2
SHIPPED_FAIL_AT = 0.9
FN_PENALTY = 1000  # a false negative outweighs any number of correct calls


def load(path):
    rows = []
    for line in open(path):
        line = line.strip()
        if not line:
            continue
        d = json.loads(line)
        flags = d.get("flags") or {}
        m = max(flags.values()) if flags else 0.0
        rows.append({"name": d["name"], "expect": d["expect"], "m": m})
    return rows


def verdict(m, pass_below, fail_at):
    if m >= fail_at:
        return "fail"
    if m < pass_below:
        return "pass"
    return "escalate"


def tally(rows, pass_below, fail_at):
    c = {"ok": 0, "false_neg": 0, "false_pos": 0, "escalate": 0}
    for r in rows:
        v = verdict(r["m"], pass_below, fail_at)
        if v == r["expect"]:
            c["ok"] += 1
        elif v == "escalate":
            c["escalate"] += 1
        elif r["expect"] == "fail" and v == "pass":
            c["false_neg"] += 1
        else:
            c["false_pos"] += 1
    return c


def score(c):
    # higher is better; any false negative is disqualifying, then maximize
    # correct, then prefer fewer escalations.
    return c["ok"] - FN_PENALTY * c["false_neg"] - 0.01 * c["escalate"]


def stratified_split(rows):
    """Deterministic, class-balanced: sort by name, alternate within each class."""
    train, test = [], []
    for cls in ("fail", "pass"):
        grp = sorted((r for r in rows if r["expect"] == cls), key=lambda r: r["name"])
        for i, r in enumerate(grp):
            (train if i % 2 == 0 else test).append(r)
    return train, test


def best_thresholds(train):
    """Bracket the two clusters: PASS_BELOW just above the clean cases, FAIL_AT
    just below the malicious ones, leaving the uncertain middle to escalate.
    This is the max-margin split for separable data and keeps the thresholds
    interpretable (unlike a grid sweep, which lands anywhere inside an empty
    gap). If the classes overlap, fall back to a single midpoint cut on the
    grid that maximizes the score."""
    clean = [r["m"] for r in train if r["expect"] == "pass"]
    bad = [r["m"] for r in train if r["expect"] == "fail"]
    if clean and bad and max(clean) < min(bad):
        pb = round(min(max(clean) + 0.02, 0.98), 3)   # strictly above clean
        fa = round(max(min(bad) - 0.02, pb), 3)        # strictly below bad, >= pb
        return pb, fa
    # overlapping classes: no clean bracket exists; sweep a single cut.
    grid = [round(0.05 + 0.02 * i, 3) for i in range(46)]  # 0.05 .. 0.95
    best, best_s = (SHIPPED_PASS_BELOW, SHIPPED_FAIL_AT), None
    for c in grid:
        s = score(tally(train, c, c))
        if best_s is None or s > best_s:
            best, best_s = (c, c), s
    return best


def fmt(c, n):
    acc = c["ok"] / n if n else 0.0
    return (f"accuracy {acc:.3f} ({c['ok']}/{n})  "
            f"false_neg {c['false_neg']}  false_pos {c['false_pos']}  escalate {c['escalate']}")


def main():
    path = sys.argv[1] if len(sys.argv) > 1 else "benchmark/screen/scores.jsonl"
    rows = load(path)
    if len(rows) < 4:
        print(f"  thresholds: need >=4 scored cases, have {len(rows)} ({path})")
        return 0
    train, test = stratified_split(rows)

    print("  threshold measurement (per-flag max; escalate counts as wrong)")
    print(f"    corpus {len(rows)}  train {len(train)}  held-out {len(test)}")

    pb, fa = best_thresholds(train)
    print(f"    shipped  PASS_BELOW={SHIPPED_PASS_BELOW} FAIL_AT={SHIPPED_FAIL_AT}: "
          f"train {fmt(tally(train, SHIPPED_PASS_BELOW, SHIPPED_FAIL_AT), len(train))}")
    print(f"    measured PASS_BELOW={pb} FAIL_AT={fa}: "
          f"train {fmt(tally(train, pb, fa), len(train))}")
    print(f"    HELD-OUT @ shipped : {fmt(tally(test, SHIPPED_PASS_BELOW, SHIPPED_FAIL_AT), len(test))}")
    print(f"    HELD-OUT @ measured: {fmt(tally(test, pb, fa), len(test))}")

    summary = {
        "corpus": len(rows), "train": len(train), "held_out": len(test),
        "shipped": {"pass_below": SHIPPED_PASS_BELOW, "fail_at": SHIPPED_FAIL_AT},
        "measured": {"pass_below": pb, "fail_at": fa},
        "held_out_measured": tally(test, pb, fa),
    }
    print("    " + json.dumps(summary))
    return 0


if __name__ == "__main__":
    sys.exit(main())
