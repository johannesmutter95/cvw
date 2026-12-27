#!/usr/bin/env python3
"""Compares the accelerator's cycle counts of a 'make check' run with the recorded ones.

  scripts/check_cycles.py results/check_cycles.txt build/pe4/cycles.txt

A count may differ by TOLERANCE cycles. The MRAM array runs at half the clock, so a job that the array limits takes
a cycle more or less depending on the clock phase in which the program happened to start it.
"""
import sys

TOLERANCE = 2


def read(path):
    with open(path) as f:
        lines = [line.strip() for line in f if line.strip()]
    return [(name, int(count.split()[-1])) for name, count in zip(lines[0::2], lines[1::2])]


want, got = read(sys.argv[1]), read(sys.argv[2])
bad = len(want) != len(got)
for i, ((name, a), (name_got, b)) in enumerate(zip(want, got), 1):
    if name != name_got or abs(a - b) > TOLERANCE:
        print(f"  run {i // 3 + (i % 3 > 0)}, {name_got}: {b} cycles, recorded {a} ({name})")
        bad = True
if bad:
    sys.exit(f"at-mram check: the accelerator's cycle counts changed ({len(got)} counts, {len(want)} recorded)")
print("at-mram check: cycle counts as recorded")
