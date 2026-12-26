"""Split layers into tiles that fit the 256 KiB activation SRAM (L1), with two sets of buffers and DMA transfers.

A layer is a dict: h, w, hin, win, kin, kout, fs, dw, pad, stride, shift, and the addresses in_at, out_at, scale_at,
bias_at (L2) and weight_at (MRAM). Optional: in_step and out_step, the bytes from one pixel to the next in L2 if other
data lies in between; blocks, for an input in the layout of mobilenet.pixel_blocks; wz, the zero point of the weights (default 128); zx, the value of padded pixels (default 0).
"""
L1, L2, MRAM = 256 * 1024, 2 * 1024 * 1024, 4 * 1024 * 1024
align = lambda n: -(-n // 64) * 64
ceil = lambda n, d: -(-n // d)


def weight_slice(l, k0, k):
    """offset and size of the weights for output channels k0 .. k0+k (k0 is a multiple of 32)"""
    group = 288 if l["dw"] else 32 * ceil(l["kin"], 32) * (32 if l["fs"] == 1 else 288)        # bytes for 32 output channels
    return k0 // 32 * group, ceil(k, 32) * group


def plan(l, dh, dk, pe, dma_weights, dma_ways):
    """Tiles of dh output rows and dk output channels: buffers, transfers, estimated cycles. None if L1 is too small."""
    hs = [(h, min(dh, l["h"] - h)) for h in range(0, l["h"], dh)]
    ks = [(k, min(dk, l["kout"] - k)) for k in range(0, l["kout"], dk)]
    p, st = l["pad"], l["stride"]                                  # p: padding at the top and on the left
    ips, ops = l.get("in_step", l["kin"]), l.get("out_step", l["kout"])       # bytes from one pixel to the next in L2
    end = lambda h, n: (h + n - 1) * st - p + l["fs"]              # input rows needed, including padding at the bottom
    rows = lambda h, n: (max(0, h * st - p), min(l["hin"], end(h, n)))
    one_k = len(ks) == 1
    one_in = len(hs) == 1 and (one_k or not l["dw"])               # every tile uses the same input
    shared = dict(w=one_k, s=one_k, b=one_k, i=one_in, o=False)
    kin = lambda k: k if l["dw"] else l["kin"]
    need = dict(i=max(rows(h, n)[1] - rows(h, n)[0] for h, n in hs) * l["win"] * kin(ks[0][1]),
                o=hs[0][1] * l["w"] * ks[0][1], s=ks[0][1], b=4 * ks[0][1], w=weight_slice(l, 0, ks[0][1])[1] if dma_weights else 0)
    at, buf = 0x1000, {}                                           # room below the first padded input
    for key, n in need.items():
        first_buf = at
        at += align(n)
        buf[key] = (first_buf, first_buf if shared[key] or len(hs) * len(ks) == 1 else at)
        if buf[key][0] != buf[key][1]: at += align(n)
    if at > L1: return None

    tiles, content = [], {}
    for k0, k in ks:
        for h0, h in hs:
            s = len(tiles) % 2
            r0, r1 = rows(h0, h)
            moves = []

            def bring(key, tag, far, row, stride, n, kind):
                if content.get(buf[key][s]) == tag: return
                content[buf[key][s]] = tag
                if row == stride: row, stride, n = row * n, 0, 1
                moves.append((far, buf[key][s], row, stride, n, kind))

            ck, ck0 = (k, k0) if l["dw"] else (l["kin"], 0)
            if l.get("blocks"):                    # even image rows to bytes 0-7 of every block, odd rows to bytes 8-15
                line = 8 * l["win"]                # bytes per image row, two 4-byte pixels per block
                if content.get(buf["i"][s]) != (r0, r1):
                    content[buf["i"][s]] = (r0, r1)
                    moves += [(l["in_at"] + (2 * r0 + odd) * line, buf["i"][s] + 8 * odd, line, 2 * line, r1 - r0, 1, 8) for odd in (0, 1)]
            else: bring("i", (r0, r1, ck0), l["in_at"] + r0 * l["win"] * ips + ck0, ck, ips, (r1 - r0) * l["win"], 1)
            bring("s", k0, l["scale_at"] + k0, k, k, 1, 1)
            bring("b", k0, l["bias_at"] + 4 * k0, 4 * k, 4 * k, 1, 1)
            off, n = weight_slice(l, k0, k)
            if dma_weights: bring("w", k0, l["weight_at"] + off, n, n, 1, 0)
            out = (l["out_at"] + h0 * l["w"] * ops + k0, buf["o"][s], k, ops, h * l["w"], 2)
            if k == ops: out = out[:2] + (k * h * l["w"], 0, 1, 2)
            cfg = [h, l["w"], r1 - r0, l["win"], ck, k, l["fs"], l["dw"], p, l["shift"], 1,
                   buf["i"][s], buf["o"][s], buf["s"][s], buf["b"][s], p if h0 == 0 else 0, end(h0, h) - r1, st,
                   l.get("wz", 128), l.get("zx", 0)]
            flags = "FROM_TCDM" if dma_weights else "FROM_MRAM | PREFETCH"
            tiles.append(dict(cfg=cfg, weights=buf["w"][s] if dma_weights else l["weight_at"] + off, flags=flags, moves=moves, out=out))

    # Estimate, only used to choose the tile size. Cycles per 4x4 or 6x6 patch and 32 output channels are fitted to
    # earlier runs of single layers at 6x6.
    def compute(t):
        h, w, ck, k = t["cfg"][0], t["cfg"][1], t["cfg"][4], t["cfg"][5]
        h, w = (h - 1) * st + 1, (w - 1) * st + 1
        per = (170 if dma_weights else 130) if l["dw"] else 330 * ceil(ck, 32) if l["fs"] == 3 else (87 * ceil(ck, 32) + 50 if dma_weights else 51 * ceil(ck, 32) + 78)
        return ceil(h, pe) * ceil(w, pe) * ceil(k, 32) * per + 900
    dma = lambda m: sum(q[2] * q[4] // 8 + 15 for q in m)
    est = dma(tiles[0]["moves"]) + dma([tiles[-1]["out"]])
    for i, t in enumerate(tiles):
        store = dma([tiles[i - 1]["out"]]) if i else 0
        fetch = dma(tiles[i + 1]["moves"]) if i + 1 < len(tiles) else 0
        est += max(compute(t), store + fetch if dma_ways == 1 else max(store, fetch))
    return dict(tiles=tiles, est=est, l1=at, dh=dh, dk=dk)


def tile_layer(l, pe, dma_weights, dma_ways):
    """the fastest tiling according to the estimate"""
    step = pe // l["stride"]                         # output rows of one pass through the PE array
    plans = [plan(l, min(dh, l["h"]), min(dk, l["kout"]), pe, dma_weights, dma_ways)
             for dh in range(step, l["h"] + step, step) for dk in range(32, l["kout"] + 32, 32)]
    best = min((q for q in plans if q), key=lambda q: q["est"])
    for i, t in enumerate(best["tiles"]): t["first"] = int(i == 0)
    return best


def describe(l):
    return f"{'3x3 depthwise' if l['dw'] else '1x1' if l['fs'] == 1 else '3x3'} stride {l['stride']}, {l['h']}x{l['w']}, {l['kin']} to {l['kout']}"


def dump(path, data, word):
    """memory image for $readmemh, `word` bytes per line"""
    d = data.reshape(-1, word)[:, ::-1]
    with open(path, "w") as f: f.write("\n".join(r.tobytes().hex() for r in d) + "\n")


def c_table(program):
    row = lambda v: "{" + ", ".join(map(str, v)) + "}"
    return f"#define N_TILES {len(program)}\nstatic const tile_t tiles_[N_TILES] = {{\n" + "".join(
        f"  {{{row(t['cfg'])}, {t['weights']}, {t['flags']}, {t['first']}, {len(t['moves'])},\n"
        f"   {{{', '.join(row(m) for m in t['moves']) or '{0}'}}}, {row(t['out'])}}},\n" for t in program) + "};\n"


def moved(program, kind):
    return sum(m[2] * m[4] for t in program for m in t["moves"] + [t["out"]] if m[5] == kind)
