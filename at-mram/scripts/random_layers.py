#!/usr/bin/env python3
"""Random layer shapes: runs `make run` on layers whose shape and options are drawn at random.

`make check` runs seven fixed layers. The bugs found in N-EUREKA so far all depended on the shape (a last group
of 2 or 3 output channels, a layer larger than one patch), so this script draws shapes instead, the way the random
instruction generators of the RISC-V cores draw programs (riscv-dv in core-v-verif and CVA6, csmith in BOOM).
Sizes are drawn mostly from the edges: channel counts next to multiples of 32, image sizes next to multiples of
the patch size. Every draw is one `make run`, which compares every output byte with the numpy model.

  scripts/random_layers.py --count 40            # 40 layers from seed 1
  scripts/random_layers.py --seed 7 --count 100 --pe 6
  scripts/random_layers.py --jitter              # each layer also gets random memory timing
  scripts/random_layers.py --plain --record f    # shapes only, and write the cycle counts to f (for model/cycles.py)

A failing layer is printed as the `make run ...` line that repeats it. Exit status 1 if any layer failed.
"""
import argparse
import random
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
EDGES = [1, 2, 3, 4, 5, 7, 8, 15, 16, 17, 24, 30, 31, 32, 33, 34, 35, 40, 48, 62, 63, 64, 65, 66, 67, 95, 96, 97, 100, 127, 128, 129]


def near(rng, step, most):
    """A size from 1 to most, half of the time right next to a multiple of step."""
    if rng.random() < 0.5:
        v = step * rng.randint(0, most // step) + rng.choice([-1, 0, 1, 2])
        return min(max(v, 1), most)
    return rng.randint(1, most)


def draw(rng, pe):
    """One layer that fits the memory layout of sw/main.c, as a dict of make variables."""
    while True:
        kernel = rng.choice(["1", "1", "3", "3", "3dw", "3dw"])
        fs = 1 if kernel == "1" else 3
        pad = rng.randint(0, 1) if fs == 3 else 0
        stride = 2 if fs == 3 and pad and rng.random() < 0.3 else 1
        kout = rng.choice(EDGES) if rng.random() < 0.8 else rng.randint(1, 129)
        kin = kout if kernel == "3dw" else rng.choice(EDGES) if rng.random() < 0.8 else rng.randint(1, 129)
        if stride == 2 and kout % 2:
            continue
        h, w = near(rng, pe, 3 * pe + 1), near(rng, pe, 3 * pe + 1)
        hin, win = (2 * h, 2 * w) if stride == 2 else (h + fs - 1 - 2 * pad, w + fs - 1 - 2 * pad)
        if min(hin, win) < 1:
            continue
        groups = -(-kin // 32)
        weights = (-(-kout // 32) * 32 if kernel == "3dw" else -(-kout // 32) * 32 * groups) * (32 if fs == 1 else 288)
        if hin * win * kin > 0x7000 or h * w * kout > 0x4000 or weights > 0x30000 or pad * (win + 1) * kin > 0x1000:
            continue
        signed = int(rng.random() < 0.3)
        v = dict(H=h, W=w, KIN=kin, KOUT=kout, KERNEL=kernel, PAD=pad, STRIDE=stride, SEED=rng.randint(1, 10**6),
                 SIGNED=signed, LAYOUT=rng.choice(["stream", "stream", "vendor"]), EARLY=rng.choice([1, 1, 0]))
        if rng.random() < 0.4:
            v["AHEAD"] = rng.choice([0, 1, 2, 3, 7, 15, 16])
        return v


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--seed", type=int, default=1)
    ap.add_argument("--count", type=int, default=40)
    ap.add_argument("--pe", type=int, default=4, choices=[4, 6])
    ap.add_argument("--jitter", action="store_true", help="random memory timing as well, a new seed for every layer")
    ap.add_argument("--list", action="store_true", help="only print the layers")
    ap.add_argument("--plain", action="store_true", help="shapes only: default layout, read-ahead and early loading")
    ap.add_argument("--record", metavar="FILE", help="append each layer and its accelerator cycles (data for model/cycles.py)")
    a = ap.parse_args()
    rng = random.Random(a.seed)
    failed = []
    for n in range(a.count):
        v = draw(rng, a.pe)
        if a.plain:
            v.update(LAYOUT="stream", EARLY=1, QUICK=1)
            v.pop("AHEAD", None)
        if a.jitter:
            v["JITTER"] = rng.randint(1, 10**6)
        line = f"make run PE={a.pe} " + " ".join(f"{k}={x}" for k, x in v.items())
        if a.list:
            print(line)
            continue
        r = subprocess.run(line.split(), cwd=ROOT, capture_output=True, text=True)
        ok = r.returncode == 0
        print(f"{n + 1:3d} {'ok  ' if ok else 'FAIL'} {line}", flush=True)
        if ok and a.record:                        # the three counts: MRAM with prefetch, MRAM without, SRAM port
            log = (ROOT / f"build/pe{a.pe}/run.log").read_text().splitlines()
            counts = [l.split()[-1] for l in log if "accelerator cycles" in l]
            with open(a.record, "a") as f:
                f.write(f"PE={a.pe} " + " ".join(f"{k}={x}" for k, x in v.items()) + " : " + " ".join(counts) + "\n")
        if not ok:
            failed.append(line)
            tail = [l for l in (r.stdout + r.stderr).splitlines() if l.strip()][-12:]
            print("\n".join("      " + l for l in tail), flush=True)
    if a.list:
        return
    print(f"random layers: {a.count - len(failed)} of {a.count} matched (seed {a.seed}, {a.pe}x{a.pe})")
    for line in failed:
        print("  repeat with: " + line)
    sys.exit(1 if failed else 0)


if __name__ == "__main__":
    main()
