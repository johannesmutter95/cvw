#!/usr/bin/env python3
"""Generate one random convolution layer (1x1, 3x3 or depthwise 3x3) and its reference output.

The reference is computed here with plain integer numpy, independently of the hardware and of the
vendor's tools:  y = clip((sum x * (w - 128) * scale + bias) >> shift, 0, 255)
"""
import argparse

import numpy as np

SUB = 32                       # channels per weight word


def make_layer(rng, x, kout, kernel, pad, layout="stream", stride=1):
    """Random weights and quantisation for input x[h, w, channels]; returns the layer as a dict."""
    dw = kernel == "3dw"
    fs = 1 if kernel == "1" else 3
    h_in, w_in, kin = x.shape
    h, w_out = h_in - fs + 1 + 2 * pad, w_in - fs + 1 + 2 * pad
    w = rng.integers(0, 256, (kout, 1 if dw else kin, fs, fs), dtype=np.int64)   # stored unsigned, real value w-128
    scale = rng.integers(64, 256, kout, dtype=np.int64)
    xp = np.pad(x, ((pad, pad), (pad, pad), (0, 0)))
    acc = np.zeros((h, w_out, kout), dtype=np.int64)
    for i in range(fs):
        for j in range(fs):
            xs = xp[i : i + h, j : j + w_out]
            acc += xs * (w[:, 0, i, j] - 128) if dw else np.einsum("hwi,oi->hwo", xs, w[:, :, i, j] - 128)
    acc = acc[::stride, ::stride]
    h, w_out = acc.shape[:2]
    prod = acc * scale
    # shift/bias chosen so that outputs use the whole 8-bit range
    shift = max(0, int(np.ceil(np.log2(np.abs(prod).max() / 512))))
    bias = rng.integers(32 << shift, 224 << shift, kout, dtype=np.int64)
    tot = prod + bias
    assert np.abs(prod).max() < 2**31 and np.abs(tot).max() < 2**31
    y = np.clip(tot >> shift, 0, 255)
    return dict(h=h, w=w_out, hin=h_in, win=w_in, kin=kin, kout=kout, fs=fs, dw=int(dw), pad=pad, stride=stride, shift=shift,
                stream=int(layout == "stream"), x=x, weight=w, packed=pack_weights(w, dw, layout),
                scale=scale, bias=bias, y=y)


def pack_weights(w, dw, layout, zero=128):
    # N-EUREKA reads weights as bit-planes. One plane holds one bit of 32 channels for every kernel position:
    # 32 bits for 1x1, 288 bits for 3x3. A "unit" is the 8 planes of one output channel and one group of 32
    # input channels (32 or 288 bytes). For depthwise layers a unit covers 32 channels.
    wp = w.transpose(1, 0, 2, 3) if dw else w                      # (outer, channels in the plane, 3, 3)
    outer, inner = wp.shape[:2]
    nki = -(-inner // SUB)
    wp = np.pad(wp, ((0, 0), (0, nki * SUB - inner), (0, 0), (0, 0)), constant_values=zero)  # real value 0
    bits = np.unpackbits(wp.astype(np.uint8).reshape(outer, nki, SUB, w.shape[2] * w.shape[3], 1), axis=4, bitorder="little")
    units = np.packbits(bits.transpose(0, 1, 4, 3, 2).reshape(outer, nki, -1), axis=2, bitorder="little")
    # Order of the units:
    #   vendor: output channel, then input group. The accelerator reads all output channels of one input group
    #           first, so it skips through memory.
    #   stream: exactly the order in which they are read, so every read is consecutive.
    if layout == "stream" and not dw:
        nko = -(-outer // SUB)
        units = np.pad(units, ((0, nko * SUB - outer), (0, 0), (0, 0)))
        units = units.reshape(nko, SUB, nki, -1).transpose(0, 2, 1, 3)
    return units


def arr(name, data, ctype):
    flat = np.asarray(data).reshape(-1)
    body = ",".join(str(int(v)) for v in flat)
    return f"static const {ctype} {name}[{flat.size}] __attribute__((aligned(32))) = {{{body}}};\n"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--height", type=int, default=8, help="output height")
    ap.add_argument("--width", type=int, default=8, help="output width")
    ap.add_argument("--kin", type=int, default=64)
    ap.add_argument("--kout", type=int, default=64)
    ap.add_argument("--seed", type=int, default=1)
    ap.add_argument("--kernel", choices=["1", "3", "3dw"], default="1")
    ap.add_argument("--pad", type=int, choices=[0, 1], default=0, help="zero padding on all sides (3x3 only)")
    ap.add_argument("--stride", type=int, choices=[1, 2], default=1, help="2 needs a 3x3 kernel and an even input size")
    ap.add_argument("--layout", choices=["stream", "vendor"], default="stream",
                    help="weight order in memory, see below")
    ap.add_argument("--signed", type=int, default=0, help="1: store weights as two's complement, for the mode without offset pass")
    ap.add_argument("--out", required=True)
    a = ap.parse_args()
    fs = 1 if a.kernel == "1" else 3
    if a.kernel == "3dw" and a.kin != a.kout: ap.error("a depthwise layer needs --kin equal to --kout")
    if fs == 1 and a.pad: ap.error("--pad needs a 3x3 kernel")
    if a.stride == 2 and (fs == 1 or not a.pad or a.kout % 2): ap.error("--stride 2 needs a 3x3 kernel, --pad 1 and an even --kout")
    h_in, w_in = a.height + fs - 1 - 2 * a.pad, a.width + fs - 1 - 2 * a.pad
    if a.stride == 2: h_in, w_in = 2 * a.height, 2 * a.width
    if min(h_in, w_in) < 1: ap.error("layer too small")
    rng = np.random.default_rng(a.seed)
    x = rng.integers(0, 256, (h_in, w_in, a.kin), dtype=np.int64)
    l = make_layer(rng, x, a.kout, a.kernel, a.pad, a.layout, a.stride)
    y = l["y"]
    if a.signed:   # real value w - 128 as two's complement = w with the top bit flipped; padding channels are 0
        l["packed"] = pack_weights(l["weight"] ^ 128, a.kernel == "3dw", a.layout, 0)
    with open(a.out, "w") as f:
        f.write("// generated by gen_layer.py, do not edit\n#pragma once\n#include <stdint.h>\n")
        for k in ("h", "w", "hin", "win", "kin", "kout", "fs", "dw", "pad", "stride", "shift", "stream"):
            f.write(f"#define L_{k.upper()} {l[k]}\n")
        f.write(f"#define L_SIGNED {a.signed}\n")
        f.write(arr("l_input", x, "uint8_t") + arr("l_weight", l["packed"], "uint8_t"))
        f.write(arr("l_scale", l["scale"], "uint8_t") + arr("l_bias", l["bias"], "int32_t"))
        f.write(arr("l_golden", y, "uint8_t"))
        f.write("#ifdef CPU_REFERENCE\n" + arr("l_weight_plain", l["weight"], "uint8_t") + "#endif\n")
    kind = {"1": "1x1", "3": "3x3", "3dw": "3x3 depthwise"}[a.kernel]
    print(f"{kind} layer, {a.layout} weight layout, pad {a.pad}, stride {a.stride}, output {a.height}x{a.width}x{a.kin}->{a.kout}: "
          f"shift={l['shift']}, {np.unique(y).size} distinct outputs, {(y==0).mean():.1%} zero, {(y==255).mean():.1%} saturated")


if __name__ == "__main__":
    main()
