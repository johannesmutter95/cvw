#!/usr/bin/env python3
"""Line coverage of the at-MRAM hardware: which lines of the hardware description the tests never run.

  scripts/coverage_report.py build/pe4_cov/annotated                         # print the report
  scripts/coverage_report.py build/pe4_cov/annotated results/coverage.txt    # and compare with the recorded state
  scripts/coverage_report.py build/pe4_cov/annotated results/coverage.txt --record   # write the recorded state

The directory comes from `verilator_coverage --annotate` (see `make coverage`): a copy of every source file in which
each line that Verilator counts starts with its count, and with '%' if the count is 0. The report covers our own
files (rtl/) line by line and N-EUREKA (deps/neureka/rtl/) as one number per file. Wally is left out: it has its
own coverage flow, and a neural-network program runs little of a processor.

With a recorded state the script fails when one of our files has a line that no test reaches and that the record
does not list. So a new line of hardware needs a test that runs it, or a deliberate entry in the record.
"""
import argparse
import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
COUNT = re.compile(r"^([ %~+-])(\d{6})\s(.*)$")


def read(annotated, name):
    """(number of counted lines, [(line number, text) of the lines never reached]) of one annotated file."""
    total, missed = 0, []
    path = Path(annotated) / name
    if not path.exists():
        return None
    for n, line in enumerate(path.read_text(errors="replace").splitlines(), 1):
        m = COUNT.match(line)
        if m:
            total += 1
            if m.group(1) == "%":
                missed.append((n, m.group(3).strip()))
    return total, missed


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("annotated")
    ap.add_argument("recorded", nargs="?")
    ap.add_argument("--record", action="store_true")
    a = ap.parse_args()
    ours = sorted(p.name for p in (ROOT / "rtl").glob("*.sv"))
    theirs = sorted({p.name for p in (ROOT / "deps/neureka/rtl").rglob("*.sv")})
    record, new = [], []
    known = set(Path(a.recorded).read_text().splitlines()) if a.recorded and not a.record and Path(a.recorded).exists() else set()
    print("our files (rtl/)                 lines  reached")
    for name in ours:
        r = read(a.annotated, name)
        if r is None or r[0] == 0:
            continue
        total, missed = r
        print(f"  {name:30s} {total:5d}  {100 * (total - len(missed)) / total:6.1f}%")
        for n, text in missed:
            entry = f"{name}: {text}"            # without the line number, so that an edit elsewhere does not move it
            record.append(entry)
            mark = " "
            if a.recorded and not a.record and entry not in known:
                new.append(f"{name}:{n}: {text}")
                mark = "!"
            print(f"     {mark} never reached, line {n}: {text[:100]}")
    print("N-EUREKA (deps/neureka/rtl/)     lines  reached")
    all_total = all_missed = 0
    for name in theirs:
        r = read(a.annotated, name)
        if r is None or r[0] == 0:
            continue
        total, missed = r
        all_total, all_missed = all_total + total, all_missed + len(missed)
        print(f"  {name:30s} {total:5d}  {100 * (total - len(missed)) / total:6.1f}%")
    if all_total:
        print(f"  {'all of N-EUREKA':30s} {all_total:5d}  {100 * (all_total - all_missed) / all_total:6.1f}%")
    if a.record:
        Path(a.recorded).write_text("\n".join(record) + "\n" if record else "")
        print(f"wrote {a.recorded}: {len(record)} lines of our files that no test reaches")
    elif new:
        print(f"coverage: {len(new)} lines of our files are reached by no test and are not in {a.recorded}:")
        for line in new:
            print("  " + line)
        sys.exit(1)
    elif a.recorded:
        print(f"coverage: no line of our files is unreached beyond the {len(known)} recorded")


if __name__ == "__main__":
    main()
