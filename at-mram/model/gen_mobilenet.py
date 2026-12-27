#!/usr/bin/env python3
"""Turn the trained MobileNet-V2 and one image into a program and memory images for `make mobilenet`.

Same memory flow as gen_tiles.py. Residual additions run on N-EUREKA as 1x1 layers: both operands are stored side by
side, channel by channel, by leaving gaps when the layers that produce them write to L2. Wally does the average pooling.
The first convolution works on blocks of 2x2 pixels, see mobilenet.pixel_blocks. The image has four bytes per pixel.
"""
import argparse
import os

import numpy as np
from gen_layer import pack_weights
from mobilenet import CLASSES, load, pixel_blocks, read_image, run
from tiling import L2, MRAM, align, c_table, describe, dump, moved, tile_layer

ap = argparse.ArgumentParser()
ap.add_argument("--model", required=True, help="mobilenet_v2_1.0_224_quant.tflite")
ap.add_argument("--image", required=True)
ap.add_argument("--weights", choices=["mram", "dma"], default="mram")
ap.add_argument("--dma-ways", type=int, choices=[1, 2], default=1)
ap.add_argument("--pe", type=int, default=4)
ap.add_argument("--dir", required=True)
a = ap.parse_args()

layers = load(a.model)
values = run(layers, read_image(a.image))

# ---- L2: one buffer per tensor, or one for both operands of an addition; space is reused once a buffer is dead ----
place = {}                                        # tensor -> (buffer, offset of its first byte, bytes per pixel)
for l in layers:
    if l["op"] == "add":
        c = l["kout"]
        for k, t in enumerate(l["src"]): place[t] = (l["dst"] + " operands", k * c, 2 * c)
place["input"] = ("input", 0, 4)                  # red, green, blue, unused
for t, v in values.items(): place.setdefault(t, (t, 0, v.shape[2]))
size, life = {}, {}
for t, (b, _, step) in place.items(): size[b] = align(values[t].shape[0] * values[t].shape[1] * step)
for i, l in enumerate(layers):
    for t in l["src"] + [l["dst"]]:
        first, last = life.get(place[t][0], (-1 if t == "input" else i, i))
        life[place[t][0]] = min(first, i) if t != "input" else -1, max(last, i)
base, top = {}, 0
for b in sorted(size, key=lambda b: -size[b]):    # largest first, lowest free address
    busy = sorted((base[o], base[o] + size[o]) for o in base if life[o][0] <= life[b][1] and life[b][0] <= life[o][1])
    at = 0
    for lo, hi in busy:
        if at + size[b] <= lo: break
        at = max(at, hi)
    base[b], top = at, max(top, at + size[b])

l2 = np.frombuffer(np.random.default_rng(99).bytes(L2), dtype=np.uint8).copy()     # junk where nothing is stored
mram = np.zeros(MRAM, dtype=np.uint8)


def put(data):
    global top
    raw = np.frombuffer(data.tobytes(), dtype=np.uint8)
    at, top = top, top + align(raw.size)
    if top > L2: ap.error("second-level SRAM too small")
    l2[at : at + raw.size] = raw
    return at


def store(mem, t):
    b, off, step = place[t]
    v = values[t]
    idx = base[b] + off + step * np.arange(v.shape[0] * v.shape[1])[:, None] + np.arange(v.shape[2])
    mem[idx] = v.reshape(-1, v.shape[2])


program, info, wpos = [], [], 0x1000
for l in layers:
    x, y = [values[t] for t in l["src"]], values[l["dst"]]
    (b, off, step), (ob, ooff, ostep) = place[l["src"][0]], place[l["dst"]]
    if l["op"] == "pool":
        n = x[0].shape[0] * x[0].shape[1]
        assert off == ooff == 0 and step == y.shape[2]
        out = 0x1000 + align(x[0].size)
        cfg = [1, 1, x[0].shape[0], x[0].shape[1], step, step] + [0] * 5 + [0x1000, out] + [0] * 7
        program.append(dict(cfg=cfg, weights=0, flags="AVERAGE_POOL", first=1, moves=[(base[b], 0x1000, x[0].size, 0, 1, 1)],
                            out=(base[ob], out, y.size, 0, 1, 2)))
        info.append("average pooling on Wally")
        continue
    if l["op"] == "add": off = 0                  # both operands, starting with the first one
    size_in, pad = x[0].shape[0], None
    if l["src"] == ["input"]:                     # reference values come from the original layer
        assert size_in % 2 == 0
        l, size_in, pad = pixel_blocks(l), size_in // 2, 1
    raw = pack_weights(l["weight"].astype(np.int64), l["dw"], "stream", l["wz"]).reshape(-1)
    if wpos + raw.size > MRAM: ap.error("MRAM too small")
    mram[wpos : wpos + raw.size] = raw
    if pad is None: pad = max(0, (y.shape[0] - 1) * l["stride"] + l["fs"] - size_in) // 2
    l.update(h=y.shape[0], w=y.shape[1], hin=size_in, win=size_in, dw=int(l["dw"]), pad=pad, weight_at=wpos,
             in_at=base[b] + off, in_step=step, out_at=base[ob] + ooff, out_step=ostep,
             scale_at=put(l["scale"].astype(np.uint8)), bias_at=put(l["bias"].astype("<i4")))
    wpos += align(raw.size)
    program += tile_layer(l, a.pe, a.weights == "dma", a.dma_ways)["tiles"]
    info.append(("addition as " if l["op"] == "add" else "") + describe(l) + (" (2x2 pixel blocks)" if l.get("blocks") else ""))

result = values[layers[-1]["dst"]].reshape(-1)[:CLASSES].astype(int)
best = np.argsort(-result, kind="stable")[:5]
os.makedirs(a.dir, exist_ok=True)
dump(os.path.join(a.dir, "mram.hex"), mram, 32)
store(l2, "input")
dump(os.path.join(a.dir, "l2.hex"), l2, 8)
for l in layers: store(l2, l["dst"])
dump(os.path.join(a.dir, "l2_expect.hex"), l2, 8)
with open(os.path.join(a.dir, "tiles.h"), "w") as f:
    f.write("// generated by gen_mobilenet.py, do not edit\n#pragma once\n" + c_table(program))
    f.write(f"#define N_LAYERS {len(info)}\nstatic const char *const layer_names[N_LAYERS] = {{\n")
    f.write("".join(f'  "{n}",\n' for n in info) + "};\n")
    f.write(f"#define N_CLASSES {CLASSES}\n#define RESULT_AT {base[place[layers[-1]['dst']][0]]}\n")
print(f"MobileNet-V2, weights {a.weights}: {len(info)} layers, {len(program)} tiles, {wpos} bytes of MRAM, {top} bytes of L2; DMA moves "
      f"{moved(program, 1) + moved(program, 2)} bytes of activations and parameters, {moved(program, 0)} bytes of weights")
print("expected answer: class " + ", ".join(f"{c} ({result[c]})" for c in best))
