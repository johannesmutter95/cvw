#!/usr/bin/env python3
"""Estimates the energy per photo from the output of two `make mobilenet PE=6` runs.

    python3 model/energy.py mram.log dma.log

mram.log is a run with WEIGHTS=mram, dma.log the same run with WEIGHTS=dma. The counts are simulated, the energy
figures are published ones for other chips, and two shares are assumptions. See "Energy estimate" in README.md.
"""
import itertools
import re
import sys

FREQ_MHZ = 360            # Siracusa at 0.8 V
MRAM_WORD_BITS = 256
SRAM_WORD_BYTES = 36      # 288-bit accelerator port, counted as fully used

# name: (low, high)
PARAMETERS = {
    # Power of the cluster without the MRAM while the accelerator computes, in mW. High: Siracusa, table I, 332 mW
    # minus 69 mW of MRAM. Low: Siracusa's average over MobileNet-V2, 1.4 mJ in 7.3 ms.
    "busy_mw": (192, 263),
    # Share of that power left when the accelerator does not compute. Assumption.
    "idle_share": (0.3, 0.7),
    # Accelerator cycles that only exist because weights arrive more slowly: 0 costs idle power, 1 costs full power.
    # Assumption-free bounds.
    "stall_share": (0.0, 1.0),
    # Siracusa: 69 mW (table I) or 25% of 330 mW (text), at 512 bits x 180 MHz.
    "mram_pj_bit": (0.75, 0.90),
    # Vega (22 nm), table VI: 0.9 pJ/B for L1, 1.4 pJ/B for L2 to L1. High: three times as much.
    "sram_pj_byte": (0.9, 2.7),
    "dma_pj_byte": (1.4, 4.2),
}


def read_log(path):
    text = open(path).read()

    def number(pattern):
        found = re.search(pattern, text)
        if not found:
            sys.exit(f"{path}: no match for '{pattern}', is this the output of a complete run?")
        return int(found.group(1))

    if "[tb] PASS" not in text:
        sys.exit(f"{path}: the run did not pass")
    weights = number(r"parameters, (\d+) bytes of weights")
    return {
        "cycles": number(r"block cycles +(\d+)"),
        "busy": number(r"of which accelerator +(\d+)"),
        "sram": number(r"accelerator SRAM accesses +(\d+)"),
        "dma_bytes": number(r"DMA moves (\d+) bytes") + weights,
        # Weights copied by the DMA are read from the MRAM once per copy.
        "mram_bits": number(r"256-bit reads from MRAM +(\d+)") * MRAM_WORD_BITS + 8 * weights,
    }


def energy(run, useful_cycles, p):
    """Energy in microjoules by part. `useful_cycles` is the accelerator time the computation itself needs."""
    ms = 1 / (FREQ_MHZ * 1e3)
    idle_mw = p["busy_mw"] * p["idle_share"]
    active = useful_cycles + p["stall_share"] * (run["busy"] - useful_cycles)
    return {
        "computing": active * ms * (p["busy_mw"] - idle_mw),
        "time": run["cycles"] * ms * idle_mw,
        "MRAM reads": run["mram_bits"] * p["mram_pj_bit"] * 1e-6,
        "SRAM port": run["sram"] * SRAM_WORD_BYTES * p["sram_pj_byte"] * 1e-6,
        "DMA": run["dma_bytes"] * p["dma_pj_byte"] * 1e-6,
    }


def main():
    if len(sys.argv) != 3:
        sys.exit(__doc__)
    mram, dma = read_log(sys.argv[1]), read_log(sys.argv[2])
    if mram["mram_bits"] <= dma["mram_bits"]:
        sys.exit("expected the WEIGHTS=mram run first and the WEIGHTS=dma run second")
    useful = mram["busy"]

    def both(p):
        return energy(mram, useful, p), energy(dma, useful, p)

    def saving(p):
        a, b = (sum(e.values()) for e in both(p))
        return 100 * (1 - a / b)

    middle = {k: (low + high) / 2 for k, (low, high) in PARAMETERS.items()}
    corners = [dict(zip(PARAMETERS, c)) for c in itertools.product(*PARAMETERS.values())]

    a, b = both(middle)
    print(f"{'mJ per photo, middle values':30}{'in MRAM':>10}{'copied':>10}")
    for part in a:
        print(f"  {part:28}{a[part] / 1000:10.3f}{b[part] / 1000:10.3f}")
    print(f"  {'total':28}{sum(a.values()) / 1000:10.3f}{sum(b.values()) / 1000:10.3f}")
    for name, i in (("in MRAM", 0), ("copied", 1)):
        totals = [sum(both(p)[i].values()) / 1000 for p in corners]
        print(f"range, {name}: {min(totals):.2f} to {max(totals):.2f} mJ")
    savings = [saving(p) for p in corners]
    print(f"saved: {saving(middle):.0f}%, range {min(savings):.0f} to {max(savings):.0f}%")

    print("saved when one value changes and the others stay in the middle")
    for name, (low, high) in PARAMETERS.items():
        print(f"  {name:14}{low:6} to {high:<6}{saving({**middle, name: low}):4.0f}% to {saving({**middle, name: high}):.0f}%")

    # The MRAM energy per bit at which both variants need the same energy.
    def break_even(p):
        a, b = (sum(e.values()) for e in both({**p, "mram_pj_bit": 0}))
        return (b - a) * 1e6 / (mram["mram_bits"] - dma["mram_bits"])

    limits = [break_even(p) for p in corners]
    print(f"computing from MRAM saves energy below {break_even(middle):.1f} pJ per MRAM bit "
          f"(range {min(limits):.1f} to {max(limits):.1f})")
    print(f"MRAM data read: {mram['mram_bits'] / 8e6:.1f} MB in place, {dma['mram_bits'] / 8e6:.1f} MB when copied")


if __name__ == "__main__":
    main()
