#!/usr/bin/env python3
"""Turn the trained MobileNet-V2 and one image into a program for sw/fused.c that keeps data in the fast memory (L1).

gen_mobilenet.py moves every layer's input and output through the second-level SRAM (L2). Here
- the four groups of layers in FUSED run together, a few rows at a time. Their large tensors in the middle (six times as
  many channels as the ends) exist only in L1, as a window of rows that wanders through the memory. Only the small ends
  pass through L2.
- from then on all tensors stay in L1. A 3x3 depthwise layer overwrites its input, seven rows behind the last use.
- the average pooling runs on the accelerator, see mobilenet.pool_layers.

The program is a list of jobs. Everything that has to be decided is decided here: L1 addresses (addresses wrap around at
256 KiB), which transfer starts with which job, and what each job has to wait for. The rules:
- transfers that bring data for a later job start with an earlier job and own their buffer from then on
- a result on its way to L2 keeps its buffer during the next job; the job after that waits for the end of the transfer
"""
import argparse
import copy
import os

import numpy as np
from gen_layer import pack_weights
from mobilenet import CLASSES, load, pixel_blocks, read_image, run
from tiling import L1, L2, MRAM, align, ceil, describe, dump, weight_slice

FUSED = [3, 3, 4, 3]                              # layers per group
KEEP = 7                                          # rows between a depthwise layer's output and its input in the same buffer


class Schedule:
    """Jobs, the L1 objects they use and the transfers between them."""

    def __init__(self):
        self.jobs = [dict(start=[], end=[], pre=[], at={})]        # job 0 only starts transfers
        self.objects = []                                          # [size, first job, last job, fixed address or None]
        self.address = []
        self.inbound = []                                          # transfers from L2 or MRAM

    def job(self, **more):
        self.jobs.append(dict(start=[], end=[], pre=[], at={}, **more))
        return len(self.jobs) - 1

    def object(self, size, first, last, at=None):
        self.objects.append([align(size) if at is None else size, first, last, at])
        return len(self.objects) - 1

    def bring(self, obj, offset, moves, start, job, after=0):
        """moves: (far, L1 offset, row bytes, stride, rows, kind, gap); after: last job whose result is read from L2"""
        assert after < job and start <= job
        start = max(start, after + 1)
        for far, off, row, stride, n, kind, gap in moves:
            if row == stride: row, stride, n = row * n, 0, 1
            self.inbound.append(
                dict(start=start, far=far, obj=obj, off=offset + off, row=row, stride=stride, n=n, kind=kind, gap=gap, job=job, after=after))

    def store(self, obj, offset, far, row, stride, n, job):
        if row == stride: row, stride, n = row * n, 0, 1
        self.jobs[job]["end"].append(dict(far=far, obj=obj, off=offset, row=row, stride=stride, n=n, kind=2, gap=0))
        self.objects[obj][2] = max(self.objects[obj][2], job + 1)

    def place(self, tries=80):
        """L1 addresses. Largest objects first, each into the smallest gap that is free during its whole life. An object that
        does not find a gap gets its turn earlier in the next try. Returns None or an object that did not fit."""
        rng = np.random.default_rng(1)
        weight, high = [float(o[0]) for o in self.objects], [False] * len(self.objects)
        for _ in range(tries):
            i = self.place_once(weight, high)
            if i is None: return None
            weight[i] *= 1.6
            high[i] = bool(rng.integers(2))                        # and may move to the other end of the gap
        return self.objects[i]

    def place_once(self, weight, high):
        order = sorted(range(len(self.objects)), key=lambda i: (self.objects[i][3] is None, -weight[i]))
        done, self.address = np.zeros((0, 4), dtype=int), [None] * len(self.objects)
        for i in order:
            size, first, last, at = self.objects[i]
            live = done[(done[:, 1] <= last) & (first <= done[:, 2])]
            if at is not None:
                if any((at - a) % L1 < n or (a - at) % L1 < size for n, _, _, a in live): return i
            else:
                at = self.gap(live, size, high[i])
                if at is None: return i
            self.address[i] = at
            done = np.vstack([done, (size, first, last, at)])
        return None

    @staticmethod
    def gap(live, size, high):
        """address in the smallest free gap, at its low or high end; all in steps of 64 bytes"""
        if len(live) == 0: return 0
        parts = sorted((int(a) // 64, ceil(int(a) + int(n), 64)) for n, _, _, a in live)
        turn, best = L1 // 64, None
        end = max(parts[0][1], max(b for _, b in parts) - turn)    # one of them may wrap around
        for a, b in parts[1:] + [(parts[0][0] + turn, 0)]:
            if a - end >= size // 64 and (best is None or a - end < best[0]): best = (a - end, end, a)
            end = max(end, b)
        if best is None: return None
        return (best[2] - size // 64 if high else best[1]) % turn * 64


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--model", required=True, help="mobilenet_v2_1.0_224_quant.tflite")
    ap.add_argument("--image", required=True)
    ap.add_argument("--weights", choices=["mram", "dma"], default="mram")
    ap.add_argument("--dma-ways", type=int, choices=[1, 2], default=1)
    ap.add_argument("--pe", type=int, default=4)
    ap.add_argument("--check", default="", help="i/n: also store every n-th tensor that lives in L1, for tests")
    ap.add_argument("--signed", type=int, default=0, help="1: weights with zero point 128, stored as two's complement (mobilenet.signed_weights)")
    ap.add_argument("--dir", required=True)
    a = ap.parse_args()
    pe, dma = a.pe, a.weights == "dma"
    layers = load(a.model, pool_on_accelerator=True, signed=bool(a.signed))
    # how the accelerator treats the weights: two's complement if asked for; no offset pass where the zero point is 0 anyway
    for l in layers: l["wmode"] = "SIGNED_W" if a.signed and l["wz"] == 128 else "NO_OFFSET" if l["wz"] == 0 else ""
    values = run(layers, read_image(a.image))
    for i, l in enumerate(layers):
        if l["src"] == ["input"]: layers[i] = pixel_blocks(l)
    count = sum(FUSED)
    shape = {t: v.shape for t, v in values.items()}

    # ---- one buffer per tensor, or one for both operands of an addition ----
    where = {}                                    # tensor -> (buffer, offset of its first byte, bytes per pixel)
    for l in layers:
        if l["op"] == "add":
            for k, t in enumerate(l["src"]): where[t] = (l["dst"] + " operands", k * l["kout"], 2 * l["kout"])
    where["input"] = ("input", 0, 4)
    for t, s in shape.items(): where.setdefault(t, (t, 0, s[2]))
    bytes_of = {where[t][0]: s[0] * s[1] * where[t][2] for t, s in shape.items()}

    # ---- L2: the image, the ends of the fused groups, the answer, parameters ----
    ends, n = ["input"], 0
    for size in FUSED:
        n += size
        ends.append(layers[n - 1]["dst"])
    base, top = {}, 0
    for t in ends + [layers[-1]["dst"]]:
        base[where[t][0]], top = top, top + align(bytes_of[where[t][0]])
    l2 = np.frombuffer(np.random.default_rng(99).bytes(L2), dtype=np.uint8).copy()     # junk where nothing is stored
    mram, wpos, same = np.zeros(MRAM, dtype=np.uint8), 0x1000, {}
    for l in layers:
        for key, data in ("scale_at", l["scale"].astype(np.uint8)), ("bias_at", l["bias"].astype("<i4")):
            raw = np.frombuffer(data.tobytes(), dtype=np.uint8)
            l[key], top = top, top + align(raw.size)
            l2[l[key] : l[key] + raw.size] = raw
        raw = (pack_weights(l["weight"].astype(np.int64) ^ 128, l["dw"], "stream", 0) if l["wmode"] == "SIGNED_W" else
               pack_weights(l["weight"].astype(np.int64), l["dw"], "stream", l["wz"])).reshape(-1)
        if raw.tobytes() not in same:                              # both parts of the pooling use the same weights
            if wpos + raw.size > MRAM: ap.error("MRAM too small")
            mram[wpos : wpos + raw.size] = raw
            same[raw.tobytes()], wpos = wpos, wpos + align(raw.size)
        l["weight_at"], l["dw"] = same[raw.tobytes()], int(l["dw"])
    stored = []                                                    # (address, value) that the run leaves in L2

    def add_job(s, i, layer_rows, k0, k, src, dst, hin, pad_top, pad_bottom, lead=1):
        """One accelerator job. src, dst: (object, offset, bytes per pixel, bytes per row); returns its number"""
        l = layers[i]
        j = len(s.jobs)
        off, n = weight_slice(l, k0, k)
        scale, bias = s.object(k, j - 1, j), s.object(4 * k, j - 1, j)
        s.job(layer=i, h=layer_rows, k0=k0, k=k, src=src, dst=dst, hin=hin, pad_top=pad_top, pad_bottom=pad_bottom,
              scale=scale, bias=bias, weight=l["weight_at"] + off, weight_obj=None)
        s.bring(scale, 0, [(l["scale_at"] + k0, 0, k, k, 1, 1, 0)], j - 1, j)
        s.bring(bias, 0, [(l["bias_at"] + 4 * k0, 0, 4 * k, 4 * k, 1, 1, 0)], j - 1, j)
        if dma:
            start = max(0, j - lead)
            s.jobs[j]["weight_obj"] = o = s.object(n, start, j)
            s.bring(o, 0, [(l["weight_at"] + off, 0, n, n, 1, 0, 0)], start, j)
        return j

    def slices(l, limit):
        """output channels per job; more than one job only if copied weights do not fit"""
        group = weight_slice(l, 0, 32)[1]
        dk = max(1, limit // group) * 32 if dma else l["kout"]
        return [(k, min(dk, l["kout"] - k)) for k in range(0, l["kout"], dk)]

    # ---- groups of layers that run a few rows at a time ----
    written = {}                                                   # L2 tensor -> [(rows finished, job)]
    after = lambda t, rows: 0 if t == "input" else next(j for r, j in written[t] if r >= rows)

    def fused(s, first, size, step, early):
        """step: rows of the first layer per round, early: start loading the input this many jobs ahead"""
        e, d, q = first, first + 1, first + 2
        E, D, Q = layers[e], layers[d], layers[q]
        A = layers[q + 1] if size == 4 else None
        blocks = E.get("blocks")
        sb, soff, sstep = where[E["src"][0]]
        H, W, C = shape[E["dst"]]
        dh, dw, _ = shape[D["dst"]]
        row = W * C
        last = A["dst"] if A else Q["dst"]
        lb, loff, lstep = where[last]
        written[last] = []
        have = done = 0                                            # rows of the first and of the depthwise layer
        E["win"], D["win"], Q["win"] = W, W, dw
        if A: A["win"] = dw
        total = max(0, (dh - 1) * D["stride"] + 3 - H)
        pad = total // 2
        tape = {}
        while done < dh:
            new = min(H, have + step)
            # input rows of the first layer
            r0, r1 = (max(0, have - 1), min(H, new + 1)) if E["fs"] == 3 else (have, new)
            j = len(s.jobs)
            start = max(0, j - early)
            if blocks: ibytes = 16 * W                             # 2x2 image pixels, four bytes each
            else: ibytes = E["kin"] * W
            x = s.object((r1 - r0) * ibytes, start, j)
            if blocks:                                             # even image rows to bytes 0-7 of every block, odd ones to 8-15
                line = 8 * W
                moves = [(base[sb] + (2 * r0 + odd) * line, 8 * odd, line, 2 * line, r1 - r0, 1, 8) for odd in (0, 1)]
            else: moves = [(base[sb] + soff + r0 * W * sstep, 0, E["kin"], sstep, (r1 - r0) * W, 1, 0)]
            s.bring(x, 0, moves, start, j, after(E["src"][0], r1))
            t = add_job(s, e, new - have, 0, C, (x, 0, E["kin"] if not blocks else 16, ibytes), ("tape", have, C, row), r1 - r0,
                        1 if E["fs"] == 3 and have == 0 else 0, 1 if E["fs"] == 3 and new == H else 0)
            for r in range(have, new): tape[r] = [t, t]
            have = new
            # depthwise layer: as many rows as the window allows
            upto = dh if have == H else (have - 3 + pad) // D["stride"] + 1
            if upto <= done: continue
            rows = upto - done
            lo, hi = done * D["stride"] - pad, (upto - 1) * D["stride"] - pad + 3
            y = s.object(rows * dw * C, len(s.jobs), len(s.jobs) + 1)
            j = add_job(s, d, rows, 0, C, ("tape", max(0, lo), C, row), (y, 0, C, dw * C), min(H, hi) - max(0, lo), max(0, -lo), max(0, hi - H))
            for r in range(max(0, lo), min(H, hi)): tape[r][1] = j
            c = Q["kout"]
            if A:                                                  # one operand comes from L2, the other one goes next to it
                old = next(t for t in A["src"] if t != Q["dst"])
                b, _, both = where[old]
                j = len(s.jobs)
                z = s.object(rows * dw * both, j - 1, j + 1)
                s.bring(z, 0, [(base[b] + done * dw * both, 0, dw * both, dw * both, rows, 1, 0)], j - 1, j, after(old, upto))
                add_job(s, q, rows, 0, c, (y, 0, C, dw * C), (z, where[Q["dst"]][1], both, dw * both), rows, 0, 0)
                out = s.object(rows * dw * c, len(s.jobs), len(s.jobs) + 1)
                j = add_job(s, q + 1, rows, 0, c, (z, 0, both, dw * both), (out, 0, c, dw * c), rows, 0, 0)
            else:
                out = s.object(rows * dw * c, len(s.jobs), len(s.jobs) + 1)
                j = add_job(s, q, rows, 0, c, (y, 0, C, dw * C), (out, 0, c, dw * c), rows, 0, 0)
            s.store(out, 0, base[lb] + loff + done * dw * lstep, c, lstep, rows * dw, j)
            done = upto
            written[last].append((done, j))
        stored.append(last)
        # the window of rows: row r lives at r * row, wrapped around, from the job that writes it to the last one that reads it
        for r, (t, u) in tape.items(): s.object(row, t, u, (r * row) % L1)

    def try_fused(s, first, size):
        """the best of the options that fit; estimate: fewest jobs, then the earliest start of the transfers"""
        for step in (4 * pe, 3 * pe, 2 * pe, pe):
            for early in range(size, 0, -1):
                t, w, st = copy.deepcopy(s), dict(written), list(stored)
                fused(t, first, size, step, early)
                if t.place() is None:
                    print(f"layers {first + 1} to {first + size}: {step} rows at a time, input starts {early} jobs early")
                    return t
                written.clear(), written.update(w)
                stored[:] = st
        ap.error("a group of layers does not fit into L1")

    # ---- everything else: whole tensors in L1 ----
    # The operands of successive additions follow each other in memory. While one addition writes into the operands of the
    # next one both must be there, and in between there has to be one large gap for the tensors with six times the channels.
    chain, at = {}, 0
    for l in layers[count - 1 :]:
        b = where[l["dst"]][0]
        if b.endswith("operands") and b not in chain:
            chain[b], at = at, (at + align(bytes_of[b])) % L1

    def resident(s, limit):
        first = count
        objs = {}
        # objects whose life is extended while the jobs are added
        for i in range(first, len(layers)):
            l = layers[i]
            H, W = shape[l["dst"]][:2]
            src, dst = l["src"][0], l["dst"]
            b, _, step = where[src]
            soff = 0 if l["op"] == "add" else where[src][1]
            hin, win = shape[src][:2]
            j = len(s.jobs)
            if b not in objs:                                      # the first input comes from L2, as soon as it is complete
                objs[b] = (s.object(bytes_of[b], j, j, 0 if b in chain else None), 0)
                s.bring(objs[b][0], 0, [(base[b], 0, bytes_of[b], bytes_of[b], 1, 1, 0)], j, j, after(src, hin))
            db, doff, dstep = where[dst]
            nxt = layers[i + 1] if i + 1 < len(layers) else None
            jobs = slices(l, limit)
            if l["dw"] and l["stride"] == 1 and l["fs"] == 3 and not l.get("pick"):
                o, shift = objs[b]                                 # made with room for KEEP rows, see below
                assert shift == KEEP * W * step
                objs[db] = (o, 0)
            elif db not in objs:
                size, shift = bytes_of[db], 0
                if nxt and nxt["dw"] and nxt["stride"] == 1 and not nxt.get("pick"):
                    shift = KEEP * W * dstep
                    size += shift
                objs[db] = (s.object(size, j, j, chain.get(db)), shift)
            l["win"] = win
            for k0, k in jobs:
                so, sbase = objs[b]
                do, dbase = objs[db]
                pick = l.get("pick", 1)
                if pick > 1: l["win"], hin = W * 3, H * 3
                p = 1 if l["fs"] == 3 and pick == 1 else 0
                total = max(0, (H - 1) * l["stride"] + 3 - hin) if p else 0
                j = add_job(s, i, H, k0, k, (so, sbase + soff + (k0 if l["dw"] else 0), step * pick, win * step * pick),
                            (do, dbase + doff + k0, dstep, W * dstep), hin, total // 2, total - total // 2, lead=1)
                for o in (so, do): s.objects[o][2] = max(s.objects[o][2], j)
            if nxt is None:
                s.store(objs[db][0], 0, base[db], l["kout"], l["kout"], 1, j)
                stored.append(dst)
            elif a.check and i % int(a.check.split("/")[1]) == int(a.check.split("/")[0]):
                n = shape[dst][2]
                if dstep != n and layers[i + 1]["op"] != "add": continue     # first operand of an addition, checked with the second one
                tests.append((j, objs[db][0], objs[db][1] + doff, dst, n, dstep, H * W))

    s = Schedule()
    first = 0
    for size in FUSED:
        s = try_fused(s, first, size)
        first += size
    keep = copy.deepcopy(s)
    kept = list(stored)
    for limit in (96 << 10, 64 << 10, 48 << 10, 32 << 10, 24 << 10, 20 << 10, 16 << 10, 8 << 10, 4 << 10):
        s, tests, stored[:] = copy.deepcopy(keep), [], kept
        resident(s, limit)
        bad = s.place()
        if bad is None: break
        if not dma: break
    if bad is not None: ap.error(f"L1 too small, object (size, first job, last job) {bad[:3]}")

    # ---- tests: tensors that normally stay in L1 are stored as well, and the next job waits for that ----
    extra = []
    for j, obj, off, t, n, step, pixels in tests:
        if top + n * pixels > L2: ap.error("too many tensors to check, use a larger n")
        # packed in L2 needs packed in L1; other layouts are stored with their gaps' neighbours left out by the comparison
        s.jobs[j]["end"].append(dict(far=top, obj=obj, off=off - (where[t][1] if step != n else 0), row=pixels * step, stride=0, n=1, kind=2, gap=0))
        s.jobs[j]["sync"] = True
        extra.append((t, top + (where[t][1] if step != n else 0), step))
        top += align(pixels * step)

    write(a, s, layers, shape, where, base, stored, extra, values, l2, mram, wpos, top, dma)


def write(a, s, layers, shape, where, base, stored, extra, values, l2, mram, wpos, top, dma):
    address = lambda o, off: (s.address[o] + off) % L1
    ways, ticket, out_ticket = a.dma_ways, [0, 0], {}
    moves, rows = [], []
    for m in s.inbound: s.jobs[m["start"]]["pre" if m["start"] == m["job"] else "start"].append(m)
    need = {}                                                      # job -> ticket of its last inbound transfer

    def emit(m):
        ch = int(ways == 2 and m["kind"] == 2)
        ticket[ch] += 1
        moves.append((m["far"], address(m["obj"], m["off"]), m["row"], m["stride"], m["n"], m["kind"], m["gap"]))
        return ch

    for j, job in enumerate(s.jobs):
        first = len(moves)
        # transfers for the job itself, then those that start together with it
        lists = []
        for key in "pre", "start":
            wait = max([out_ticket[m["after"]] for m in job[key] if m["after"]] or [0])
            for m in sorted(job[key], key=lambda m: m["job"]):
                emit(m)
                need[m["job"]] = ticket[0]
            lists += [len(job[key]), wait if ways == 2 else 0]
        for m in job["end"]:
            out_ticket[j] = (emit(m), ticket[int(ways == 2)])[1]
        lists.append(len(job["end"]))
        old = [out_ticket[k] for k in out_ticket if k <= j - 2]
        if j and s.jobs[j - 1].get("sync"): old.append(out_ticket[j - 1])
        wait = [need.get(j, 0), 0]
        wait[int(ways == 2)] = max([wait[int(ways == 2)]] + old)
        if j == 0: cfg, weights, flags, layer = [0] * 24, 0, 0, -1
        else:
            l, layer = layers[job["layer"]], job["layer"]
            H, W = shape[l["dst"]][:2]

            def at(x):
                o, off, step, line = x
                return ((off * line) % L1 if o == "tape" else address(o, off)), step, line
            (i0, istep, iline), (o0, ostep, oline) = at(job["src"]), at(job["dst"])
            p = 1 if l["fs"] == 3 and not l.get("pick") else 0
            left = max(0, (W - 1) * l["stride"] + 3 - l["win"]) // 2 if p else 0
            cfg = [job["h"], W, job["hin"], l["win"], job["k"] if l["dw"] else l["kin"], job["k"], l["fs"], l["dw"], left, l["shift"], 1,
                   i0, o0, address(job["scale"], 0), address(job["bias"], 0), job["pad_top"], job["pad_bottom"], l["stride"],
                   l["wz"], l["zx"], istep, iline, ostep, oline]
            weights = address(job["weight_obj"], 0) if dma else job["weight"]
            flags = ("FROM_TCDM" if dma else "FROM_MRAM | PREFETCH") + (" | " + l["wmode"] if l["wmode"] else "")
        rows.append((cfg, weights, flags, layer, wait, first, lists))
    for l in layers: l.setdefault("win", 0)

    def put(target, at, step, v):
        idx = at + step * np.arange(v.shape[0] * v.shape[1])[:, None] + np.arange(v.shape[2])
        target[idx] = v.reshape(-1, v.shape[2])

    os.makedirs(a.dir, exist_ok=True)
    dump(os.path.join(a.dir, "mram.hex"), mram, 32)
    b, off, step = where["input"]
    put(l2, base[b] + off, step, values["input"])
    dump(os.path.join(a.dir, "l2.hex"), l2, 8)
    for t in stored:
        b, off, step = where[t]
        put(l2, base[b] + off, step, values[t])
    for t, at, step in extra:                                      # together with the other operand of an addition
        for u in where:
            if where[u][0] == where[t][0] and u != t: put(l2, at - where[t][1] + where[u][1], step, values[u])
        put(l2, at, step, values[t])
    dump(os.path.join(a.dir, "l2_expect.hex"), l2, 8)

    row = lambda v: "{" + ", ".join(map(str, v)) + "}"
    with open(os.path.join(a.dir, "tiles.h"), "w") as f:
        f.write(f"// generated by gen_fused.py, do not edit\n#pragma once\n#define N_JOBS {len(rows)}\n#define N_MOVES {len(moves)}\n")
        f.write("static const transfer_t moves_[N_MOVES] = {\n" + "".join(f"  {row(m)},\n" for m in moves) + "};\n")
        f.write("static const job_t jobs_[N_JOBS] = {\n" + "".join(
            f"  {{{row(c)}, {w}, {fl}, {ly}, {row(wt)}, {fm}, {', '.join(map(str, ls))}}},\n" for c, w, fl, ly, wt, fm, ls in rows) + "};\n")
        f.write(f"#define N_LAYERS {len(layers)}\nstatic const char *const layer_names[N_LAYERS] = {{\n")
        for l in layers:
            name = "average pooling as " if l.get("pool") else "addition as " if l["op"] == "add" else ""
            h, w, _ = shape[l["dst"]]
            f.write(f'  "{name}{describe(dict(l, h=h, w=w))}{" (2x2 pixel blocks)" if l.get("blocks") else ""}",\n')
        b, off, step = where[layers[-1]["dst"]]
        f.write(f"}};\n#define N_CLASSES {CLASSES}\n#define RESULT_AT {base[b]}\n")
    total = lambda kinds: sum(m[2] * m[4] for m in moves if m[5] in kinds)
    result = values[layers[-1]["dst"]].reshape(-1)[:CLASSES].astype(int)
    best = np.argsort(-result, kind="stable")[:5]
    print(f"MobileNet-V2, weights {a.weights}: {len(layers)} layers, {len(rows) - 1} jobs, {wpos} bytes of MRAM, {top} bytes of L2; "
          f"DMA moves {total((1, 2))} bytes of activations and parameters, {total((0,))} bytes of weights")
    print("expected answer: class " + ", ".join(f"{c} ({result[c]})" for c in best))


if __name__ == "__main__":
    main()
