#!/usr/bin/env python3
"""Trained 8-bit MobileNet-V2 (TensorFlow, 1.0, 224x224) in N-EUREKA's number format, with a bit-exact numpy model.

The .tflite file has one scale and zero point per tensor. N-EUREKA computes
    y = clip((sum x * (w - wz) * scale + bias) >> shift, 0, 255)       scale: 8 bit, bias: 32 bit
so input zero points, output zero points and rounding all go into the bias. The only approximation is the 8-bit scale.
Residual additions become 1x1 layers whose input is both operands side by side, channel by channel.

Run directly to measure the accuracy on a folder of ImageNet images named n01440764_*.JPEG (needs `pip install tflite pillow`).
"""
import argparse
import glob
import os

import numpy as np

CLASSES = 1001                    # class 0 is "background"


def fixed(m):
    """m = scale / 2**shift with an 8-bit scale"""
    shift = int(np.floor(np.log2(255 / m)))
    scale = round(m * 2**shift)
    if scale > 255: shift, scale = shift - 1, round(m * 2 ** (shift - 1))
    assert 0 <= shift < 32
    return scale, shift


def conv_layer(name, w, bias, dw, stride, zx, wz, zy, m):
    """w: [out, in, k, k] (in = 1 for depthwise) as stored, unsigned"""
    scale, shift = fixed(m)
    total = bias.astype(np.int64) - zx * (w.astype(np.int64) - wz).sum(axis=(1, 2, 3))
    b = total * scale + (zy << shift) + (1 << shift >> 1)
    assert np.abs(b).max() < 2**31
    return dict(op="conv", name=name, weight=w, wz=wz, zx=zx, dw=dw, fs=w.shape[2], stride=stride, kout=w.shape[0],
                kin=w.shape[0] if dw else w.shape[1], scale=np.full(w.shape[0], scale), bias=b, shift=shift)


def add_layer(name, c, s1, z1, s2, z2, sy, zy):
    """y = x1 * s1/sy + x2 * s2/sy as a 1x1 layer from 2c to c channels"""
    m1, m2 = s1 / sy, s2 / sy
    best = None
    for shift in range(8, 24):
        for scale in range(1, 256):
            p1, p2 = round(m1 * 2**shift / scale), round(m2 * 2**shift / scale)
            if not (0 < p1 < 256 and 0 < p2 < 256): continue
            err = abs(p1 * scale / 2**shift / m1 - 1) + abs(p2 * scale / 2**shift / m2 - 1)
            if 510 * 255 * scale < 2**30 and (best is None or err < best[0]): best = err, p1, p2, scale, shift
    _, p1, p2, scale, shift = best
    w = np.zeros((c, 2 * c, 1, 1), dtype=np.uint8)
    w[np.arange(c), np.arange(c), 0, 0], w[np.arange(c), c + np.arange(c), 0, 0] = p1, p2
    b = np.full(c, -(p1 * z1 + p2 * z2) * scale + (zy << shift) + (1 << shift >> 1), dtype=np.int64)
    return dict(op="add", name=name, weight=w, wz=0, zx=0, dw=False, fs=1, stride=1, kout=c, kin=2 * c,
                scale=np.full(c, scale), bias=b, shift=shift)


def signed_weights(w, wz):
    """The same weights with zero point 128, so that N-EUREKA can read them as two's complement and skip its weight
    offset pass. TensorFlow uses all 256 steps around an arbitrary zero point, so w - wz can reach beyond -128..127 by a
    few steps; those weights (one to five per layer) are clipped. This is the only change to the network."""
    return (np.clip(w.astype(np.int64) - wz, -128, 127) + 128).astype(np.uint8), 128


def load(path, pool_on_accelerator=False, signed=False):
    """Layers in execution order. "src" lists the tensors a layer reads, "dst" the one it writes ("input" is the image)."""
    import tflite
    model = tflite.Model.GetRootAsModel(open(path, "rb").read(), 0)
    g, B = model.Subgraphs(0), tflite.BuiltinOperator

    def quant(i):
        q = g.Tensors(i).Quantization()
        return float(q.Scale(0)), int(q.ZeroPoint(0))

    def data(i, dtype):
        t = g.Tensors(i)
        return model.Buffers(t.Buffer()).DataAsNumpy().view(dtype).reshape(t.ShapeAsNumpy())

    layers, names = [], {g.Inputs(0): "input"}
    for n in range(g.OperatorsLength()):
        o = g.Operators(n)
        code = model.OperatorCodes(o.OpcodeIndex()).DeprecatedBuiltinCode()
        i, out = o.InputsAsNumpy(), int(o.Outputs(0))
        sy, zy = quant(out)
        names[out] = f"t{out}"
        if code in (B.CONV_2D, B.DEPTHWISE_CONV_2D):
            dw = code == B.DEPTHWISE_CONV_2D
            opt = tflite.DepthwiseConv2DOptions() if dw else tflite.Conv2DOptions()
            opt.Init(o.BuiltinOptions().Bytes, o.BuiltinOptions().Pos)
            assert opt.Padding() == tflite.Padding.SAME or data(i[1], np.uint8).shape[1] == 1
            w = data(i[1], np.uint8)
            w = w.transpose(3, 0, 1, 2) if dw else w.transpose(0, 3, 1, 2)
            (sx, zx), (sw, wz) = quant(i[0]), quant(i[1])
            if signed: w, wz = signed_weights(w, wz)
            l = conv_layer(f"{'depthwise' if dw else 'conv'} {w.shape[2]}x{w.shape[2]}", w, data(i[2], np.int32), dw, opt.StrideH(),
                           zx, wz, zy, sx * sw / sy)
        elif code == B.ADD:
            l = add_layer("addition", int(g.Tensors(out).Shape(3)), *quant(i[0]), *quant(i[1]), sy, zy)
        elif code == B.AVERAGE_POOL_2D:
            l = dict(op="pool", name="average pooling")
            assert quant(i[0]) == (sy, zy)
        else:
            assert code == B.RESHAPE
            continue
        l["src"] = [names[int(t)] for t in (i if l["op"] == "add" else i[:1])]
        l["dst"] = names[out]
        if l["op"] == "pool" and pool_on_accelerator: layers += pool_layers(l, int(g.Tensors(i[0]).Shape(1)), int(g.Tensors(out).Shape(3)))
        else: layers.append(l)
    # The classifier has 1001 outputs. Add seven unused ones, because the DMA moves multiples of eight bytes.
    c = layers[-1]
    assert c["kout"] == CLASSES
    c["weight"] = np.concatenate([c["weight"], np.full((7, *c["weight"].shape[1:]), c["wz"], dtype=np.uint8)])
    c["scale"], c["bias"], c["kout"] = np.append(c["scale"], [1] * 7), np.append(c["bias"], [0] * 7), CLASSES + 7
    return layers


def pool_layers(l, n, c):
    """Average over n x n pixels (n = 7) as two depthwise 3x3 layers, so that the accelerator can do it.

    The first adds up 3x3 windows with padding 1. The windows around the pixels 0, 3 and 6 cover every pixel once; the
    second layer adds up these nine ("pick"). Scales have 8 bits as in all layers, so the result can differ from the exact
    average by one step.
    """
    assert n == 7
    pairs = ((a, b) for a in range(128, 228) for b in range(128, 256))         # 2295 * 227 >> 11 still fits into 8 bits
    a, b = min(pairs, key=lambda p: abs(p[0] * p[1] / 2**21 * 49 - 1))
    layer = lambda src, dst, scale, shift, **more: dict(
        op="conv", name="average pooling", weight=np.ones((c, 1, 3, 3), dtype=np.uint8), wz=0, zx=0, dw=True, fs=3, stride=1, kout=c,
        kin=c, scale=np.full(c, scale), bias=np.full(c, 1 << shift >> 1, dtype=np.int64), shift=shift, src=src, dst=dst, pool=True, **more)
    return [layer(l["src"], l["dst"] + " windows", a, 11), layer([l["dst"] + " windows"], l["dst"], b, 10, pick=3)]


def run_layer(l, x):
    """x: list of [h, w, c] uint8 arrays; returns the output, bit for bit what the hardware has to produce"""
    if l["op"] == "pool":
        n = x[0].shape[0] * x[0].shape[1]
        return ((x[0].astype(np.int64).sum(axis=(0, 1), keepdims=True) + n // 2) // n).astype(np.uint8)
    x = np.concatenate(x, axis=2)
    if l.get("pick"): x = x[:: l["pick"], :: l["pick"]]                                 # no padding
    elif l["fs"] == 3:
        size = x.shape[0]
        total = (-(-size // l["stride"]) - 1) * l["stride"] + 3 - size                  # TensorFlow's "SAME" padding
        before = total // 2
        x = np.pad(x, ((before, total - before),) * 2 + ((0, 0),), constant_values=l["zx"])
    w = l["weight"].astype(np.float64) - l["wz"]                                       # exact: all sums are below 2**53
    x, s, fs = x.astype(np.float64), l["stride"], l["fs"]
    h = (x.shape[0] - fs) // s + 1
    acc = 0
    for i in range(fs):
        for j in range(fs):
            part = x[i : i + (h - 1) * s + 1 : s, j : j + (h - 1) * s + 1 : s]
            acc = acc + (part * w[:, 0, i, j] if l["dw"] else part @ w[:, :, i, j].T)
    total = acc.astype(np.int64) * l["scale"] + l["bias"]
    assert np.abs(total).max() < 2**31 and np.abs(acc * l["scale"]).max() < 2**31      # the accumulators have 32 bits
    return np.clip(total >> l["shift"], 0, 255).astype(np.uint8)


def pixel_blocks(l):
    """The same 3x3 convolution with stride 2 on an RGB image, as one with stride 1 on blocks of 2x2 pixels.

    N-EUREKA handles 32 input channels at once and switches off three of four processing elements for stride 2. The
    image has only 3 channels, so a block of 2x2 pixels fits into one input pixel with 16 channels, four bytes per
    image pixel (the fourth is unused). The 3x3 window at (2y, 2x) lies within blocks y..y+1, x..x+1. These are the
    middle and last positions of a 3x3 kernel with padding 1; all other weights are zero.
    """
    assert l["fs"] == 3 and l["stride"] == 2 and l["kin"] == 3 and not l["dw"]
    w = np.full((l["kout"], 16, 3, 3), l["wz"], dtype=np.uint8)
    for i in range(3):
        for j in range(3):
            first = i % 2 * 8 + j % 2 * 4
            w[:, first : first + 3, 1 + i // 2, 1 + j // 2] = l["weight"][:, :, i, j]
    return dict(l, weight=w, kin=16, stride=1, blocks=True)


def run(layers, image):
    t = {"input": image}
    for l in layers: t[l["dst"]] = run_layer(l, [t[s] for s in l["src"]])
    return t


def read_image(path):
    """TensorFlow's usual evaluation input: the central 87.5%, scaled to 224x224"""
    from PIL import Image
    im = Image.open(path).convert("RGB")
    dw, dh = round(im.width * 0.0625), round(im.height * 0.0625)
    im = im.crop((dw, dh, im.width - dw, im.height - dh)).resize((224, 224), Image.BILINEAR)
    return np.asarray(im, dtype=np.uint8)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--model", required=True, help="mobilenet_v2_1.0_224_quant.tflite")
    ap.add_argument("--images", required=True)
    ap.add_argument("--part", default="0/1", help="only every n-th image: i/n")
    ap.add_argument("--pool", choices=["wally", "accelerator"], default="wally")
    ap.add_argument("--signed", action="store_true", help="weights with zero point 128, see signed_weights()")
    ap.add_argument("--reference", action="store_true", help="also run the original model (pip install ai-edge-litert)")
    a = ap.parse_args()
    layers = load(a.model, a.pool == "accelerator", a.signed)
    if a.reference:
        from ai_edge_litert.interpreter import Interpreter
        ref = Interpreter(a.model)
        ref.allocate_tensors()
    files = sorted(glob.glob(os.path.join(a.images, "n*.JPEG")))
    label = {f: i + 1 for i, f in enumerate(files)}               # one image per class, in the order of the classes
    assert len(files) == CLASSES - 1
    part, parts = map(int, a.part.split("/"))
    n = top1 = top5 = r1 = r5 = same = 0
    for f in files[part::parts]:
        im = read_image(f)
        y = run(layers, im)[layers[-1]["dst"]].reshape(-1)[:CLASSES]
        best = np.argsort(-y.astype(int), kind="stable")[:5]
        n, top1, top5 = n + 1, top1 + (best[0] == label[f]), top5 + (label[f] in best)
        if a.reference:
            ref.set_tensor(ref.get_input_details()[0]["index"], im[None])
            ref.invoke()
            r = np.argsort(-ref.get_tensor(ref.get_output_details()[0]["index"])[0].astype(int), kind="stable")[:5]
            r1, r5, same = r1 + (r[0] == label[f]), r5 + (label[f] in r), same + (r[0] == best[0])
    print(f"images {n} top1 {top1} top5 {top5}" + (f" original_top1 {r1} original_top5 {r5} same_first_answer {same}" if a.reference else ""))


if __name__ == "__main__":
    main()
