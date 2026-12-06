#!/usr/bin/env python3
"""Generate PNG test images covering every colour type, bit depth, palette,
tRNS variant and Adam7 interlacing, plus the expected RGBA pixels.

usage: gen_test_images.py OUTDIR

Writes OUTDIR/<name>.png and OUTDIR/<name>.rgba (16-bit big-endian RGBA
expected pixels, 8 bytes per pixel, after tRNS/palette expansion) and
OUTDIR/manifest.txt ("name width height dpi").
Python stdlib only.
"""
import os
import struct
import sys
import zlib

W, H = 37, 23  # odd sizes exercise Adam7 edge passes and row padding


def chunk(t, d):
    return struct.pack(">I", len(d)) + t + d + struct.pack(">I", zlib.crc32(t + d) & 0xFFFFFFFF)


def paeth(a, b, c):
    p = a + b - c
    pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
    if pa <= pb and pa <= pc:
        return a
    return b if pb <= pc else c


def filter_row(ftype, row, prev, bpp):
    out = bytearray(len(row))
    for i in range(len(row)):
        left = row[i - bpp] if i >= bpp else 0
        up = prev[i]
        ul = prev[i - bpp] if i >= bpp else 0
        pred = [0, left, up, (left + up) // 2, paeth(left, up, ul)][ftype]
        out[i] = (row[i] - pred) & 0xFF
    return bytes(out)


def pack_row(samples, depth):
    """samples: flat list of ints for one row."""
    if depth == 8:
        return bytes(samples)
    if depth == 16:
        return b"".join(struct.pack(">H", s) for s in samples)
    out = bytearray()
    acc, n = 0, 0
    for s in samples:
        acc = (acc << depth) | s
        n += depth
        if n == 8:
            out.append(acc)
            acc, n = 0, 0
    if n:
        out.append(acc << (8 - n))
    return bytes(out)


def encode_rows(rows, depth, channels, row_filter_seed=0):
    """rows: list of sample lists. Cycle through all filter types."""
    bpp = max(1, channels * depth // 8)
    out = bytearray()
    prev = None
    for y, r in enumerate(rows):
        raw = pack_row(r, depth)
        if prev is None:
            prev = bytes(len(raw))
        ft = (y + row_filter_seed) % 5
        out.append(ft)
        out += filter_row(ft, raw, prev, bpp)
        prev = raw
    return bytes(out)

ADAM7 = [(0, 0, 8, 8), (4, 0, 8, 8), (0, 4, 4, 8), (2, 0, 4, 4), (0, 2, 2, 4), (1, 0, 2, 2), (0, 1, 1, 2)]


def encode_image(pix, w, h, depth, channels, interlace):
    """pix[y][x] = tuple of channel samples."""
    if not interlace:
        rows = [[s for x in range(w) for s in pix[y][x]] for y in range(h)]
        return encode_rows(rows, depth, channels)
    out = b""
    for (x0, y0, dx, dy) in ADAM7:
        if x0 >= w or y0 >= h:
            continue
        rows = []
        for y in range(y0, h, dy):
            rows.append([s for x in range(x0, w, dx) for s in pix[y][x]])
        out += encode_rows(rows, depth, channels, row_filter_seed=x0 + y0)
    return out


def make_png(path, w, h, depth, ct, pix, plte=None, trns=None, interlace=False, phys=None, split_idat=False):
    channels = {0: 1, 2: 3, 3: 1, 4: 2, 6: 4}[ct]
    data = zlib.compress(encode_image(pix, w, h, depth, channels, interlace), 9)
    png = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, depth, ct, 0, 0, 1 if interlace else 0))
    if phys:
        png += chunk(b"pHYs", struct.pack(">IIB", phys, phys, 1))
    png += chunk(b"gAMA", struct.pack(">I", 45455))  # must be ignored
    if plte is not None:
        png += chunk(b"PLTE", bytes(c for rgb in plte for c in rgb))
    if trns is not None:
        png += chunk(b"tRNS", trns)
    if split_idat:
        for i in range(0, len(data), 7):
            png += chunk(b"IDAT", data[i:i + 7])
    else:
        png += chunk(b"IDAT", data)
    png += chunk(b"IEND", b"")
    with open(path, "wb") as f:
        f.write(png)


def base_rgba16(x, y):
    """A smooth-ish colourful pattern with an alpha ramp and some fully
    transparent / fully opaque areas."""
    r = (x * 65535) // (W - 1)
    g = (y * 65535) // (H - 1)
    b = ((x + y) * 1237 * 37) % 65536
    if x < 5:
        a = 65535
    elif x > W - 5:
        a = 0
    else:
        a = ((y * W + x) * 997) % 65536
    return r, g, b, a


def scale(v16, depth):
    return v16 >> (16 - depth)


def expand(v, depth):
    """sample of `depth` bits -> 16 bits."""
    return (v * 65535) // ((1 << depth) - 1)


def main():
    out = sys.argv[1] if len(sys.argv) > 1 else "."
    os.makedirs(out, exist_ok=True)
    manifest = []

    def emit(name, w, h, depth, ct, pix, expected, dpi=72, **kw):
        make_png(os.path.join(out, name + ".png"), w, h, depth, ct, pix, **kw)
        with open(os.path.join(out, name + ".rgba"), "wb") as f:
            for y in range(h):
                for x in range(w):
                    f.write(struct.pack(">HHHH", *expected[y][x]))
        manifest.append("%s %d %d %g" % (name, w, h, dpi))

    grid = [[base_rgba16(x, y) for x in range(W)] for y in range(H)]

    for interlace in (False, True):
        sfx = "_i" if interlace else ""
        # Gray 1..16
        for depth in (1, 2, 4, 8, 16):
            pix = [[(scale((p[0] + p[1]) // 2, depth),) for p in row] for row in grid]
            exp = [[(expand(s[0], depth),) * 3 + (65535,) for s in row] for row in pix]
            emit("gray%d%s" % (depth, sfx), W, H, depth, 0, pix, exp, interlace=interlace)
            # with tRNS: key = value of pixel (7, 3)
            key = pix[3][7][0]
            exp_t = [[(expand(s[0], depth),) * 3 + (0 if s[0] == key else 65535,) for s in row] for row in pix]
            emit("gray%d_trns%s" % (depth, sfx), W, H, depth, 0, pix, exp_t, trns=struct.pack(">H", key), interlace=interlace)
        # RGB 8, 16
        for depth in (8, 16):
            pix = [[tuple(scale(c, depth) for c in p[:3]) for p in row] for row in grid]
            exp = [[tuple(expand(c, depth) for c in s) + (65535,) for s in row] for row in pix]
            emit("rgb%d%s" % (depth, sfx), W, H, depth, 2, pix, exp, interlace=interlace)
            key = pix[5][9]
            exp_t = [[tuple(expand(c, depth) for c in s) + (0 if s == key else 65535,) for s in row] for row in pix]
            emit("rgb%d_trns%s" % (depth, sfx), W, H, depth, 2, pix, exp_t,
                 trns=struct.pack(">HHH", *key), interlace=interlace)
        # Palette 1, 2, 4, 8
        for depth in (1, 2, 4, 8):
            n = 1 << depth
            plte = [((i * 255) // max(1, n - 1), (i * 97) % 256, 255 - (i * 255) // max(1, n - 1)) for i in range(n)]
            pix = [[(((x * 3 + y * 5) % n),) for x in range(W)] for y in range(H)]

            def exp_pal(alpha):
                return [[tuple(c * 257 for c in plte[s[0]]) + (alpha[s[0]] * 257,) for s in row] for row in pix]

            emit("pal%d%s" % (depth, sfx), W, H, depth, 3, pix, exp_pal([255] * n), plte=plte, interlace=interlace)
            # binary contiguous transparency -> colour key mask
            alpha = [255] * n
            alpha[n // 2] = 0
            emit("pal%d_key%s" % (depth, sfx), W, H, depth, 3, pix, exp_pal(alpha), plte=plte,
                 trns=bytes(alpha[: n // 2 + 1]), interlace=interlace)
            # partial alpha -> SMask
            alpha = [(i * 255) // max(1, n - 1) for i in range(n)]
            emit("pal%d_alpha%s" % (depth, sfx), W, H, depth, 3, pix, exp_pal(alpha), plte=plte,
                 trns=bytes(alpha), interlace=interlace)
        # Gray+alpha, RGBA 8/16
        for depth in (8, 16):
            pix = [[(scale((p[0] + p[1]) // 2, depth), scale(p[3], depth)) for p in row] for row in grid]
            exp = [[(expand(s[0], depth),) * 3 + (expand(s[1], depth),) for s in row] for row in pix]
            emit("graya%d%s" % (depth, sfx), W, H, depth, 4, pix, exp, interlace=interlace)
            pix = [[tuple(scale(c, depth) for c in p) for p in row] for row in grid]
            exp = [[tuple(expand(c, depth) for c in s) for s in row] for row in pix]
            emit("rgba%d%s" % (depth, sfx), W, H, depth, 6, pix, exp, interlace=interlace)

    # pHYs 300 dpi, split IDAT, palette with only 3 entries.
    pix = [[tuple(scale(c, 8) for c in p[:3]) for p in row] for row in grid]
    exp = [[tuple(expand(c, 8) for c in s) + (65535,) for s in row] for row in pix]
    emit("rgb8_300dpi", W, H, 8, 2, pix, exp, dpi=300, phys=11811)
    emit("rgb8_split", W, H, 8, 2, pix, exp, split_idat=True)
    plte = [(255, 0, 0), (0, 255, 0), (0, 0, 255)]
    pix = [[((x + y) % 3,) for x in range(W)] for y in range(H)]
    exp = [[tuple(c * 257 for c in plte[s[0]]) + (65535,) for s in row] for row in pix]
    emit("pal8_short", W, H, 8, 3, pix, exp, plte=plte)
    # Go-style signature: RGBA with transparent black background and dark strokes.
    sw, sh = 120, 40
    pix = []
    for y in range(sh):
        row = []
        for x in range(sw):
            on = abs((y - 20) - int(12 * __import__("math").sin(x / 9.0))) < 2
            row.append((10, 20, 120, 255) if on else (0, 0, 0, 0))
        pix.append(row)
    exp = [[tuple(c * 257 for c in p) for p in row] for row in pix]
    emit("signature_rgba", sw, sh, 8, 6, pix, exp)

    with open(os.path.join(out, "manifest.txt"), "w") as f:
        f.write("\n".join(manifest) + "\n")
    print("wrote %d images to %s" % (len(manifest), out))


if __name__ == "__main__":
    main()
