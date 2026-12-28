#!/usr/bin/env python3
"""Cycle model: how many cycles the accelerator is busy with one layer, worked out from the layer's shape.

N-EUREKA works through a layer in three nested loops: groups of 32 output channels, patches of PE x PE output
pixels, groups of 32 input channels. Per input group it loads the inputs of the patch and adds up the products
with the weights; per patch it scales the sums and writes them out. The model walks the same loops and counts
what each pass has to move (pixels in, weight words, pixels out). How many cycles each of these costs is not
derived from the hardware but fitted to simulated layers of random shape, one set of costs per kernel and per
weight source (results/cycle_model.json).

  model/cycles.py --kernel 3 --height 14 --width 14 --kin 96 --kout 96      # predict one layer
  model/cycles.py --fit data.txt        # fit the costs to recorded layers and write results/cycle_model.json
  model/cycles.py --check data.txt      # compare recorded layers with the model; exit 1 above --tolerance percent

data.txt comes from `scripts/random_layers.py --plain --record data.txt`. The model covers the default options
(weights in stream order, early input loading on, read-ahead 8) with and without signed weights.
"""
import argparse
import json
import sys
from pathlib import Path

import numpy as np

ROOT = Path(__file__).resolve().parent.parent
COSTS = ROOT / "results/cycle_model.json"
SOURCES = ["MRAM, prefetch", "MRAM, no prefetch", "SRAM port"]


def split(n, step):
    """The sizes of the pieces when n is cut into pieces of step: all full except perhaps the last."""
    return [step] * ((n - 1) // step) + [(n - 1) % step + 1]


def up(n, step):
    return -(-n // step)


def terms(pe, h, w, kin, kout, kernel, stride=1, signed=0):
    """What a layer has to move, summed over the accelerator's loops: a dict from the name of a term to its amount.

    The terms are the quantities the control of N-EUREKA counts with (rows and columns of a patch, channels of a
    group, in steps of 2, 4 and 8 where the hardware works in such steps). The 'few' terms are there for groups of
    few output channels: there the sums are finished before the next inputs are loaded, and the loading sets the time.
    """
    edge = 0 if kernel == "1" else 2
    dw = kernel == "3dw"
    # stride 2: the accelerator walks the image as with stride 1 and switches every second PE off (sw/driver.h)
    rows, cols = split((h - 1) * stride + 1, pe), split((w - 1) * stride + 1, pe)
    t = {}

    def add(name, amount):
        t[name] = t.get(name, 0) + amount

    add("job", 1)
    for ko in split(kout, 32):
        add("output group", 1)
        add("signed: output group", signed)
        for ho in rows:
            for wo in cols:
                add("patch", 1)
                add("patch: rows", ho)
                add("patch: columns", wo)
                add("patch: pixels", ho * wo)
                add("patch: channels", ko)
                for step in (2, 4, 8):
                    add(f"patch: channels in {step}s", up(ko, step))
                add("patch: stride 2", stride == 2)
                add("patch: stride 2, rows", (stride == 2) * ho)
                add("patch: stride 2, columns", (stride == 2) * wo)
                if dw:                            # one pass per patch; the weight offset pass takes a cycle per channel
                    add("patch: input pixels", (ho + 2) * (wo + 2))
                    add("patch: full group", ko == 32)
                    add("signed: patch", signed)
                    add("signed: channels", signed * ko)
                    add("signed: channels in 4s", signed * up(ko, 4))
                    add("signed: channels in 8s", signed * up(ko, 8))
                    for few in (8, 16):
                        add(f"patch: fewer than {few} channels", max(0, few - ko))
                    continue
                for n, ki in enumerate(split(kin, 32)):
                    add("input group", 1)
                    add("input group: first of its patch", n == 0)
                    add("input group: weight words", ko)
                    for step in (2, 4, 8):
                        add(f"input group: weight words in {step}s", up(ko, step))
                    add("input group: input channels", ki)
                    add("input group: input channels in 8s", up(ki, 8))
                    add("input group: rows", ho + edge)
                    add("input group: columns", wo + edge)
                    add("input group: input pixels", (ho + edge) * (wo + edge))
                    add("signed: input group", signed)
                    add("signed: weight words", signed * ko)
                    for few in (2, 4, 8, 16, 24):
                        add(f"input group: fewer than {few} channels", max(0, few - ko))
                        add(f"input group: fewer than {few} channels, per row", max(0, few - ko) * (ho + edge))
                        add(f"first input group: fewer than {few} channels", max(0, few - ko) * (n == 0))
    return t


def predict(costs, pe, h, w, kin, kout, kernel, stride=1, signed=0, source=0):
    c = costs[f"pe{pe}"][kernel][SOURCES[source]]
    return sum(c[name] * amount for name, amount in terms(pe, h, w, kin, kout, kernel, stride, signed).items())


def read(path):
    """Recorded layers: 'PE=4 H=8 ... : 1147 1464 1449' per line."""
    layers = []
    for line in Path(path).read_text().splitlines():
        left, right = line.split(":")
        v = dict(item.split("=") for item in left.split())
        layers.append((int(v["PE"]), int(v["H"]), int(v["W"]), int(v["KIN"]), int(v["KOUT"]), v["KERNEL"], int(v["STRIDE"]),
                       int(v["SIGNED"]), [int(x) for x in right.split()]))
    return layers


def fit(layers):
    costs = {}
    for pe in sorted({l[0] for l in layers}):
        for kernel in ["1", "3", "3dw"]:
            rows = [l for l in layers if l[0] == pe and l[5] == kernel]
            if not rows:
                continue
            t = [terms(*l[:8]) for l in rows]
            names = sorted(t[0])
            a = np.array([[x[n] for n in names] for x in t], dtype=float)
            for s, source in enumerate(SOURCES):
                x = np.linalg.lstsq(a, np.array([l[8][s] for l in rows], dtype=float), rcond=None)[0]
                costs.setdefault(f"pe{pe}", {}).setdefault(kernel, {})[source] = {n: round(float(v), 4) for n, v in zip(names, x)}
    return costs


def check(costs, layers, tolerance, show):
    worst, total_sim, total_model, errors = 0.0, 0, 0.0, []
    for l in layers:
        for s, source in enumerate(SOURCES):
            sim, model = l[8][s], predict(costs, *l[:8], source=s)
            err = 100 * (model - sim) / sim
            errors.append(abs(err))
            total_sim, total_model = total_sim + sim, total_model + model
            if abs(err) > tolerance or show:
                print(f"  PE={l[0]} H={l[1]} W={l[2]} KIN={l[3]} KOUT={l[4]} KERNEL={l[5]} STRIDE={l[6]} SIGNED={l[7]}, "
                      f"{source}: simulated {sim}, model {model:.0f} ({err:+.1f}%)")
            worst = max(worst, abs(err))
    errors.sort()
    print(f"cycle model: {len(layers)} layers, {len(errors)} counts; error median {errors[len(errors) // 2]:.2f}%, "
          f"9 of 10 within {errors[len(errors) * 9 // 10]:.2f}%, worst {worst:.2f}%; "
          f"all cycles together {100 * (total_model - total_sim) / total_sim:+.2f}%")
    return worst <= tolerance


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--fit", metavar="DATA")
    ap.add_argument("--check", metavar="DATA")
    ap.add_argument("--tolerance", type=float, default=5.0, help="largest error --check accepts, in percent")
    ap.add_argument("--show", action="store_true", help="--check prints every layer")
    ap.add_argument("--costs", default=str(COSTS))
    ap.add_argument("--pe", type=int, default=4)
    ap.add_argument("--height", type=int, default=8)
    ap.add_argument("--width", type=int, default=8)
    ap.add_argument("--kin", type=int, default=64)
    ap.add_argument("--kout", type=int, default=64)
    ap.add_argument("--kernel", default="1", choices=["1", "3", "3dw"])
    ap.add_argument("--stride", type=int, default=1)
    ap.add_argument("--signed", type=int, default=0)
    a = ap.parse_args()
    if a.fit:
        layers = read(a.fit)
        costs = fit(layers)
        Path(a.costs).write_text(json.dumps(costs, indent=1) + "\n")
        print(f"wrote {a.costs} from {len(layers)} layers")
        return
    costs = json.loads(Path(a.costs).read_text())
    if a.check:
        sys.exit(0 if check(costs, read(a.check), a.tolerance, a.show) else 1)
    kin = a.kout if a.kernel == "3dw" else a.kin
    for s, source in enumerate(SOURCES):
        print(f"  weights from {source + ':':20s} {predict(costs, a.pe, a.height, a.width, kin, a.kout, a.kernel, a.stride, a.signed, s):9.0f} cycles")


if __name__ == "__main__":
    main()
