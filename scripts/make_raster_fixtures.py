#!/usr/bin/env python3
"""Generate the GIF, BMP and TIFF fixtures in tests/fixtures/images/raster/
(python3 stdlib only) and the pixels each should decode to.

Writes NAME.gif / NAME.bmp / NAME.tif, NAME.rgba (the expected 8-bit RGBA
pixels, top row first; transparent pixels are 0,0,0,0) or, for bilevel
images, NAME.pbm (1 bits black), and manifest.txt
("NAME WIDTH HEIGHT TOLERANCE"). The TIFF CCITT and JPEG fixtures wrap
the streams of tests/fixtures/images/ccitt and tests/fixtures/images/jpeg
(whose reference pixels give the expected ones).

GIF   87a (global table), 89a (transparent index, local table, interlaced),
      a frame smaller than the screen, no colour table, and 256 colours
      of noise (codes grow to 12 bits, the table fills and is cleared).
BMP   1, 4 and 8 bits, RLE8, RLE4, 16 bits (5-5-5 and 5-6-5 bit fields),
      24 bits bottom-up and top-down, 32 bits BGRX and with alpha (V5),
      the core header, and a PNG inside (BI_PNG).
TIFF  RGB uncompressed (two strips), LZW with the predictor (big-endian),
      old-style LZW, 16-bit gray Deflate (also with FillOrder 2), a 4-bit
      palette in PackBits, tiles with unassociated alpha, planar RGB,
      CMYK, uncompressed YCbCr 2x2, gray with associated alpha,
      WhiteIsZero, Orientation 6, BigTIFF, CCITT G4 (one strip), G4
      turned by Orientation 3, Group 3 with fill bits and FillOrder 2,
      modified Huffman, JPEG (one strip with JPEGTables, YCbCr and RGB)
      and JPEG in two strips.

Usage: python3 scripts/make_raster_fixtures.py [out-dir]
"""
import os
import struct
import sys
import zlib

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
OUT = sys.argv[1] if len(sys.argv) > 1 else os.path.join(ROOT, "tests/fixtures/images/raster")
IMAGES = os.path.join(ROOT, "tests/fixtures/images")

W, H = 13, 7
manifest = []


def write(name, data, w, h, rgba, tol=0):
    """rgba: the expected pixels, or (for bilevel images) PBM bytes."""
    with open(os.path.join(OUT, name), "wb") as f:
        f.write(data)
    base = name.rsplit(".", 1)[0]
    if bytes(rgba).startswith(b"P4\n"):
        ext = ".pbm"
    else:
        assert len(rgba) == w * h * 4, name
        ext = ".rgba"
    with open(os.path.join(OUT, base + ext), "wb") as f:
        f.write(bytes(rgba))
    manifest.append("%s %d %d %d" % (name, w, h, tol))


def rgb_at(x, y):
    return ((x * 37 + y * 11) & 255, (x * 7 + y * 53 + 40) & 255, (x * y * 5 + 90) & 255)


def gray_at(x, y):
    return (x * 19 + y * 31) & 255


PAL16 = [(i * 16, 255 - i * 15, (i * 73) & 255) for i in range(16)]


def idx_at(x, y, n):
    return (x + 2 * y) % n


def rgba_of(pixels):
    out = bytearray()
    for p in pixels:
        out += bytes(p) if len(p) == 4 else bytes(p) + b"\xff"
    return out


# LZW ------------------------------------------------------------------------

class Bits:
    def __init__(self, lsb):
        self.lsb = lsb
        self.acc = 0
        self.n = 0
        self.out = bytearray()

    def put(self, code, width):
        if self.lsb:
            self.acc |= code << self.n
            self.n += width
            while self.n >= 8:
                self.out.append(self.acc & 255)
                self.acc >>= 8
                self.n -= 8
        else:
            self.acc = (self.acc << width) | code
            self.n += width
            while self.n >= 8:
                self.out.append((self.acc >> (self.n - 8)) & 255)
                self.n -= 8
                self.acc &= (1 << self.n) - 1

    def done(self):
        if self.n:
            self.out.append((self.acc & 255) if self.lsb else (self.acc << (8 - self.n)) & 255)
        return bytes(self.out)


def lzw(data, min_size, lsb, early):
    """GIF (lsb, late change), TIFF (msb, early change) or old-style TIFF
    (lsb, late change) LZW. The table is cleared when full."""
    clear = 1 << min_size
    eoi = clear + 1
    full = 4094 if early else 4096
    bits = Bits(lsb)

    def reset():
        return {bytes([i]): i for i in range(clear)}, eoi + 1, min_size + 1

    table, nxt, width = reset()
    bits.put(clear, width)
    w = b""
    for k in data:
        wk = w + bytes([k])
        if wk in table:
            w = wk
            continue
        bits.put(table[w], width)
        if nxt < full:
            table[wk] = nxt
            nxt += 1
            if (nxt >= (1 << width) if early else nxt > (1 << width)) and width < 12:
                width += 1
        else:
            bits.put(clear, width)
            table, nxt, width = reset()
        w = bytes([k])
    if w:
        bits.put(table[w], width)
        # The decoder adds an entry for that code too: widen as it does.
        if nxt < full:
            nxt += 1
            if (nxt >= (1 << width) if early else nxt > (1 << width)) and width < 12:
                width += 1
    bits.put(eoi, width)
    return bits.done()


def reverse_bits(data):
    return bytes(int("{:08b}".format(b)[::-1], 2) for b in data)


def packbits(data):
    out = bytearray()
    i = 0
    while i < len(data):
        j = i
        while j + 1 < len(data) and data[j + 1] == data[i] and j - i < 127:
            j += 1
        if j > i:
            out += bytes([257 - (j - i + 1), data[i]])
            i = j + 1
            continue
        j = i
        while j < len(data) and j - i < 128 and not (j + 1 < len(data) and data[j + 1] == data[j]):
            j += 1
        j = max(j, i + 1)
        out += bytes([j - i - 1]) + data[i:j]
        i = j
    return bytes(out)


# GIF ------------------------------------------------------------------------

def gif(version, sw, sh, frames_args, global_pal=None, bg=0):
    out = bytearray(b"GIF" + version + struct.pack("<HH", sw, sh))
    if global_pal:
        size = max(1, (len(global_pal) - 1).bit_length())
        flags = 0x80 | 0x70 | (size - 1)
        out += bytes([flags, bg, 0])
        pal = list(global_pal) + [(0, 0, 0)] * ((1 << size) - len(global_pal))
        out += b"".join(bytes(c) for c in pal)
    else:
        out += bytes([0, bg, 0])
    x, y, w, h, indices, local, interlace, transparent, min_size = frames_args
    if transparent is not None:
        out += b"\x21\xf9\x04" + bytes([1, 0, 0, transparent]) + b"\x00"
    out += b"\x21\xfe\x05hello\x00"  # a comment extension to skip
    flags = 0x40 if interlace else 0
    lt = b""
    if local:
        size = max(1, (len(local) - 1).bit_length())
        flags |= 0x80 | (size - 1)
        lt = b"".join(bytes(c) for c in list(local) + [(0, 0, 0)] * ((1 << size) - len(local)))
    out += b"\x2c" + struct.pack("<HHHH", x, y, w, h) + bytes([flags]) + lt
    rows = [indices[r * w:(r + 1) * w] for r in range(h)]
    if interlace:
        order = list(range(0, h, 8)) + list(range(4, h, 8)) + list(range(2, h, 4)) + list(range(1, h, 2))
        rows = [rows[r] for r in order]
    data = lzw(b"".join(bytes(r) for r in rows), min_size, True, False)
    out.append(min_size)
    for i in range(0, len(data), 255):
        chunk = data[i:i + 255]
        out += bytes([len(chunk)]) + chunk
    out += b"\x00\x3b"
    return bytes(out)


def gifs():
    pal4 = [(255, 0, 0), (0, 128, 0), (0, 0, 255), (250, 250, 250)]
    ix = [idx_at(x, y, 4) for y in range(H) for x in range(W)]
    write("g87.gif", gif(b"87a", W, H, (0, 0, W, H, ix, None, False, None, 2), pal4), W, H,
          rgba_of(pal4[i] for i in ix))
    # Interlaced, local table, transparent entry 2.
    hh = 19
    ix = [idx_at(x, y, 16) for y in range(hh) for x in range(W)]
    px = [(0, 0, 0, 0) if i == 2 else PAL16[i] for i in ix]
    write("g89_trans.gif", gif(b"89a", W, hh, (0, 0, W, hh, ix, PAL16, True, 2, 4), pal4), W, hh, rgba_of(px))
    # A 5x3 frame at (4, 2) on a 13x7 screen; outside it the transparent colour.
    ix = [idx_at(x, y, 4) for y in range(3) for x in range(5)]
    px = []
    for y in range(H):
        for x in range(W):
            if 4 <= x < 9 and 2 <= y < 5:
                i = ix[(y - 2) * 5 + (x - 4)]
                px.append((0, 0, 0, 0) if i == 3 else pal4[i])
            else:
                px.append((0, 0, 0, 0))
    write("g_offset.gif", gif(b"89a", W, H, (4, 2, 5, 3, ix, None, False, 3, 2), pal4, bg=1), W, H, rgba_of(px))
    # No colour table: indexes are gray levels.
    ix = [gray_at(x, y) for y in range(H) for x in range(W)]
    write("g_nopal.gif", gif(b"89a", W, H, (0, 0, W, H, ix, None, False, None, 8)), W, H,
          rgba_of((g, g, g) for g in ix))
    # 256 colours of noise, 64 x 64: the code table fills up.
    pal = [((i * 7) & 255, (i * 13 + 5) & 255, (255 - i) & 255) for i in range(256)]
    seed = 12345
    ix = []
    for _ in range(64 * 64):
        seed = (seed * 1103515245 + 12345) & 0x7FFFFFFF
        ix.append((seed >> 16) & 255)
    write("g_noise.gif", gif(b"89a", 64, 64, (0, 0, 64, 64, ix, None, False, None, 8), pal), 64, 64,
          rgba_of(pal[i] for i in ix))


# BMP ------------------------------------------------------------------------

def bmp(w, h, bpp, rows_bytes, palette=None, comp=0, header=40, masks=None, top_down=False, raw=None, ppm=2835):
    """rows_bytes: rows top first (padded here); raw: pixel data as is."""
    if raw is None:
        stride = (w * bpp + 31) // 32 * 4
        order = rows_bytes if top_down else list(reversed(rows_bytes))
        raw = b"".join(r + b"\0" * (stride - len(r)) for r in order)
    pal = b""
    if palette:
        pal = b"".join(bytes([b, g, r] + ([0] if header != 12 else [])) for r, g, b in palette)
    extra = b""
    if header == 12:
        dib = struct.pack("<IHHHH", 12, w, h, 1, bpp)
    else:
        hh = -h if top_down else h
        dib = struct.pack("<IiiHHIIiiII", header, w, hh, 1, bpp, comp, len(raw), ppm, ppm,
                          len(palette) if palette else 0, 0)
        if header == 40 and masks:
            extra = b"".join(struct.pack("<I", m) for m in masks)
        elif header > 40:
            m = (list(masks) if masks else [0, 0, 0, 0]) + [0] * 4
            dib += struct.pack("<IIII", *m[:4])
            dib += b"\0" * (header - len(dib))
    off = 14 + len(dib) + len(extra) + len(pal)
    return b"BM" + struct.pack("<IHHI", off + len(raw), 0, 0, off) + dib + extra + pal + raw


def pack_row(values, bits):
    out = bytearray()
    acc = 0
    n = 0
    for v in values:
        acc = (acc << bits) | v
        n += bits
        if n == 8:
            out.append(acc)
            acc = n = 0
    if n:
        out.append(acc << (8 - n))
    return bytes(out)


def rle8(rows):
    out = bytearray()
    for r in reversed(rows):
        i = 0
        while i < len(r):
            j = i
            while j < len(r) and r[j] == r[i] and j - i < 255:
                j += 1
            if j - i >= 2:
                out += bytes([j - i, r[i]])
                i = j
            else:
                # An absolute run of the next few pixels (at least 3).
                k = min(len(r), i + 5)
                if k - i >= 3:
                    lit = bytes(r[i:k])
                    out += bytes([0, len(lit)]) + lit + (b"\0" if len(lit) % 2 else b"")
                    i = k
                else:
                    out += bytes([1, r[i]])
                    i += 1
        out += b"\0\0"
    out += b"\0\1"
    return bytes(out)


def rle4(rows):
    out = bytearray()
    for r in reversed(rows):
        i = 0
        while i < len(r):
            if i + 1 < len(r) and i + 4 <= len(r):
                # An absolute run of 4 pixels.
                out += bytes([0, 4, (r[i] << 4) | r[i + 1], (r[i + 2] << 4) | r[i + 3]])
                i += 4
            else:
                out += bytes([1, r[i] << 4])
                i += 1
        out += b"\0\0"
    out += b"\0\1"
    return bytes(out)


def bmps():
    pal2 = [(0, 0, 0), (255, 255, 255)]
    ix = [[(x + y) % 2 for x in range(W)] for y in range(H)]
    write("b1.bmp", bmp(W, H, 1, [pack_row(r, 1) for r in ix], pal2), W, H, rgba_of(pal2[i] for r in ix for i in r))
    ix = [[idx_at(x, y, 16) for x in range(W)] for y in range(H)]
    write("b4.bmp", bmp(W, H, 4, [pack_row(r, 4) for r in ix], PAL16), W, H, rgba_of(PAL16[i] for r in ix for i in r))
    write("b4_rle.bmp", bmp(W, H, 4, None, PAL16, comp=2, raw=rle4(ix)), W, H, rgba_of(PAL16[i] for r in ix for i in r))
    pal = [((i * 7) & 255, (i * 13 + 5) & 255, (255 - i) & 255) for i in range(256)]
    ix = [[(x // 3 + y * 40) & 255 for x in range(W)] for y in range(H)]
    write("b8.bmp", bmp(W, H, 8, [bytes(r) for r in ix], pal), W, H, rgba_of(pal[i] for r in ix for i in r))
    write("b8_rle.bmp", bmp(W, H, 8, None, pal, comp=1, raw=rle8(ix)), W, H, rgba_of(pal[i] for r in ix for i in r))
    write("b8_core.bmp", bmp(W, H, 8, [bytes(r) for r in ix], pal, header=12), W, H, rgba_of(pal[i] for r in ix for i in r))

    def e5(v):
        return (v * 255 + 15) // 31

    def e6(v):
        return (v * 255 + 31) // 63
    rows = []
    px = []
    for y in range(H):
        r = b""
        for x in range(W):
            c = rgb_at(x, y)
            q = (c[0] >> 3, c[1] >> 3, c[2] >> 3)
            r += struct.pack("<H", (q[0] << 10) | (q[1] << 5) | q[2])
            px.append((e5(q[0]), e5(q[1]), e5(q[2])))
        rows.append(r)
    write("b16.bmp", bmp(W, H, 16, rows), W, H, rgba_of(px))
    rows = []
    px = []
    for y in range(H):
        r = b""
        for x in range(W):
            c = rgb_at(x, y)
            q = (c[0] >> 3, c[1] >> 2, c[2] >> 3)
            r += struct.pack("<H", (q[0] << 11) | (q[1] << 5) | q[2])
            px.append((e5(q[0]), e6(q[1]), e5(q[2])))
        rows.append(r)
    write("b16_565.bmp", bmp(W, H, 16, rows, comp=3, masks=(0xF800, 0x07E0, 0x001F)), W, H, rgba_of(px))
    rows = [b"".join(bytes(reversed(rgb_at(x, y))) for x in range(W)) for y in range(H)]
    px = [rgb_at(x, y) for y in range(H) for x in range(W)]
    write("b24.bmp", bmp(W, H, 24, rows), W, H, rgba_of(px))
    write("b24_topdown.bmp", bmp(W, H, 24, rows, top_down=True, ppm=11811), W, H, rgba_of(px))
    rows = [b"".join(bytes(reversed(rgb_at(x, y))) + b"\x00" for x in range(W)) for y in range(H)]
    write("b32_bgrx.bmp", bmp(W, H, 32, rows), W, H, rgba_of(px))
    rows = []
    px = []
    for y in range(H):
        r = b""
        for x in range(W):
            c = rgb_at(x, y)
            al = (x * 20) & 255
            r += bytes([c[2], c[1], c[0], al])
            px.append(c + (al,) if al else (0, 0, 0, 0))
        rows.append(r)
    write("b32_alpha.bmp", bmp(W, H, 32, rows, comp=3, header=124, masks=(0xFF0000, 0xFF00, 0xFF, 0xFF000000)), W, H, rgba_of(px))
    # BI_PNG: a PNG inside.
    raw = b"".join(b"\0" + bytes(c for x in range(W) for c in rgb_at(x, y)) for y in range(H))
    png = (b"\x89PNG\r\n\x1a\n" + png_chunk(b"IHDR", struct.pack(">IIBBBBB", W, H, 8, 2, 0, 0, 0))
           + png_chunk(b"IDAT", zlib.compress(raw)) + png_chunk(b"IEND", b""))
    write("b_png.bmp", bmp(W, H, 0, None, comp=5, header=124, raw=png), W, H, rgba_of(px))


def png_chunk(kind, data):
    return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data) & 0xFFFFFFFF)


# TIFF -----------------------------------------------------------------------

SHORT, LONG, RATIONAL, UNDEFINED, LONG8 = 3, 4, 5, 7, 16


def tiff(w, h, chunks, tags, big_endian=False, bigtiff=False, tiled=None):
    """chunks: compressed strips (or tiles); tags: {tag: (type, [values])}."""
    e = ">" if big_endian else "<"
    head = (b"MM" if big_endian else b"II") + (struct.pack(e + "HHHQ", 43, 8, 0, 16) if bigtiff else struct.pack(e + "HI", 42, 8))
    body = bytearray(head)
    offsets = []
    for c in chunks:
        offsets.append(len(body))
        body += c
        if len(body) % 2:
            body += b"\0"
    tags = dict(tags)
    tags[256] = (LONG, [w])
    tags[257] = (LONG, [h])
    if tiled:
        tags[322] = (SHORT, [tiled[0]])
        tags[323] = (SHORT, [tiled[1]])
        tags[324] = (LONG8 if bigtiff else LONG, offsets)
        tags[325] = (LONG, [len(c) for c in chunks])
    else:
        tags[273] = (LONG8 if bigtiff else LONG, offsets)
        tags[279] = (LONG, [len(c) for c in chunks])
    tags.setdefault(282, (RATIONAL, [(150, 1)]))
    tags.setdefault(283, (RATIONAL, [(150, 1)]))
    tags.setdefault(296, (SHORT, [2]))
    sizes = {1: 1, 2: 1, 3: 2, 4: 4, 5: 8, 7: 1, 16: 8}
    fmt = {3: "H", 4: "I", 16: "Q"}
    entry = 20 if bigtiff else 12
    inline = 8 if bigtiff else 4
    ifd_at = len(body)
    extra_at = ifd_at + (8 if bigtiff else 2) + entry * len(tags) + (8 if bigtiff else 4)
    entries = b""
    extra = bytearray()
    for tag in sorted(tags):
        typ, vals = tags[tag]
        if typ == RATIONAL:
            data = b"".join(struct.pack(e + "II", n, d) for n, d in vals)
            count = len(vals)
        elif typ in (UNDEFINED, 1, 2):
            data = bytes(vals)
            count = len(data)
        else:
            data = b"".join(struct.pack(e + fmt[typ], v) for v in vals)
            count = len(vals)
        if len(data) <= inline:
            value = data + b"\0" * (inline - len(data))
        else:
            value = struct.pack(e + ("Q" if bigtiff else "I"), extra_at + len(extra))
            extra += data
            if len(extra) % 2:
                extra += b"\0"
        entries += struct.pack(e + "HH", tag, typ) + struct.pack(e + ("Q" if bigtiff else "I"), count) + value
    body += struct.pack(e + ("Q" if bigtiff else "H"), len(tags)) + entries + struct.pack(e + ("Q" if bigtiff else "I"), 0)
    body += extra
    if bigtiff:
        body[8:16] = struct.pack(e + "Q", ifd_at)
    else:
        body[4:8] = struct.pack(e + "I", ifd_at)
    return bytes(body)


def merge(a, b):
    out = dict(a)
    out.update(b)
    return out


def rgb_bytes(w, h, f=rgb_at):
    return b"".join(bytes(f(x, y)) for y in range(h) for x in range(w))


def predict(data, row_len, spp, bits16=False, big_endian=False):
    out = bytearray(data)
    for r in range(0, len(data), row_len):
        if bits16:
            e = ">" if big_endian else "<"
            vals = list(struct.unpack(e + "%dH" % (row_len // 2), data[r:r + row_len]))
            for i in range(len(vals) - 1, spp - 1, -1):
                vals[i] = (vals[i] - vals[i - spp]) & 0xFFFF
            out[r:r + row_len] = struct.pack(e + "%dH" % len(vals), *vals)
        else:
            for i in range(row_len - 1, spp - 1, -1):
                out[r + i] = (data[r + i] - data[r + i - spp]) & 255
    return bytes(out)


def pbm(path):
    with open(path, "rb") as f:
        data = f.read()
    parts = data.split(b"\n", 2)
    w, h = map(int, parts[1].split())
    return w, h, parts[2]


def bilevel_rgba(w, h, bits, black_is_1=True, orient=1):
    """The expected picture as PBM (1 bits black)."""
    row = (w + 7) // 8
    rows = []
    for y in range(h):
        r = [(bits[y * row + x // 8] >> (7 - x % 8)) & 1 for x in range(w)]
        if not black_is_1:
            r = [1 - b for b in r]
        rows.append(r)
    if orient == 3:
        rows = [list(reversed(r)) for r in reversed(rows)]
    return b"P4\n%d %d\n" % (w, h) + b"".join(pack_row(r, 1) for r in rows)


def jpeg_split(data):
    """A JPEG's tables (SOI, DQT, DHT, EOI) and the rest without them (and
    without APPn markers, as libtiff writes strips)."""
    tables = bytearray(b"\xff\xd8")
    rest = bytearray(b"\xff\xd8")
    pos = 2
    while pos < len(data):
        m = data[pos + 1]
        if m == 0xDA:
            rest += data[pos:]
            break
        n = struct.unpack(">H", data[pos + 2:pos + 4])[0]
        seg = data[pos:pos + 2 + n]
        if m in (0xDB, 0xC4):
            tables.extend(seg)
        elif not 0xE0 <= m <= 0xEF:
            rest.extend(seg)
        pos += 2 + n
    tables += b"\xff\xd9"
    return bytes(tables), bytes(rest)


def tiffs():
    w, h = W, H
    rgb = rgb_bytes(w, h)
    px = [rgb_at(x, y) for y in range(h) for x in range(w)]
    base = {258: (SHORT, [8, 8, 8]), 259: (SHORT, [1]), 262: (SHORT, [2]), 277: (SHORT, [3]), 278: (LONG, [4])}
    write("t_rgb.tif", tiff(w, h, [rgb[:4 * w * 3], rgb[4 * w * 3:]], base), w, h, rgba_of(px))
    t = merge(base, {259: (SHORT, [5]), 278: (LONG, [h]), 317: (SHORT, [2])})
    write("t_rgb_lzw_be.tif", tiff(w, h, [lzw(predict(rgb, w * 3, 3), 8, False, True)], t, big_endian=True), w, h, rgba_of(px))
    t = merge(base, {259: (SHORT, [5]), 278: (LONG, [h])})
    write("t_rgb_lzw_old.tif", tiff(w, h, [lzw(rgb, 8, True, False)], t), w, h, rgba_of(px))
    # Noise big enough for 12-bit codes and table clears.
    nw, nh = 64, 48
    seed = 99
    noise = bytearray()
    for _ in range(nw * nh * 3):
        seed = (seed * 1103515245 + 12345) & 0x7FFFFFFF
        noise.append((seed >> 16) & 255)
    t = merge(base, {259: (SHORT, [5]), 278: (LONG, [nh])})
    write("t_noise_lzw.tif", tiff(nw, nh, [lzw(bytes(noise), 8, False, True)], t), nw, nh,
          rgba_of(tuple(noise[i:i + 3]) for i in range(0, len(noise), 3)))
    # 16-bit gray, Deflate, predictor.
    g16 = [((x * 4000 + y * 9000) & 0xFFFF) for y in range(h) for x in range(w)]
    raw = struct.pack("<%dH" % len(g16), *g16)
    t = {258: (SHORT, [16]), 259: (SHORT, [8]), 262: (SHORT, [1]), 277: (SHORT, [1]), 278: (LONG, [h]), 317: (SHORT, [2])}
    write("t_gray16.tif", tiff(w, h, [zlib.compress(predict(raw, w * 2, 1, True))], t), w, h, rgba_of((v >> 8,) * 3 for v in g16))
    # FillOrder 2 applies to Deflate data too (as libtiff reads it).
    t = merge(t, {266: (SHORT, [2])})
    write("t_gray16_fill2.tif", tiff(w, h, [reverse_bits(zlib.compress(predict(raw, w * 2, 1, True)))], t), w, h,
          rgba_of((v >> 8,) * 3 for v in g16))
    # 4-bit palette, PackBits.
    ix = [[idx_at(x, y, 16) for x in range(w)] for y in range(h)]
    cmap = [c[0] * 257 for c in PAL16] + [c[1] * 257 for c in PAL16] + [c[2] * 257 for c in PAL16]
    t = {258: (SHORT, [4]), 259: (SHORT, [32773]), 262: (SHORT, [3]), 277: (SHORT, [1]), 278: (LONG, [h]), 320: (SHORT, cmap)}
    write("t_pal4.tif", tiff(w, h, [packbits(b"".join(pack_row(r, 4) for r in ix))], t), w, h,
          rgba_of(PAL16[i] for r in ix for i in r))
    # Tiles of 16 x 16, RGBA with unassociated alpha, Deflate.
    tw, th = 40, 20
    tiles = []
    for ty in range(0, th, 16):
        for tx in range(0, tw, 16):
            data = bytearray()
            for y in range(16):
                for x in range(16):
                    X, Y = tx + x, ty + y
                    if X < tw and Y < th:
                        data += bytes(rgb_at(X, Y)) + bytes([(X * 6) & 255])
                    else:
                        data += b"\x11\x22\x33\x44"
            tiles.append(zlib.compress(bytes(data)))
    px_a = []
    for y in range(th):
        for x in range(tw):
            al = (x * 6) & 255
            px_a.append(rgb_at(x, y) + (al,) if al else (0, 0, 0, 0))
    t = {258: (SHORT, [8] * 4), 259: (SHORT, [8]), 262: (SHORT, [2]), 277: (SHORT, [4]), 338: (SHORT, [2])}
    write("t_tiles_rgba.tif", tiff(tw, th, tiles, t, tiled=(16, 16)), tw, th, rgba_of(px_a))
    # Planar RGB, PackBits, three strips per plane.
    planes = []
    for c in range(3):
        plane = bytes(rgb_at(x, y)[c] for y in range(h) for x in range(w))
        for s in range(0, h, 3):
            planes.append(packbits(plane[s * w:(s + 3) * w]))
    t = merge(base, {259: (SHORT, [32773]), 278: (LONG, [3]), 284: (SHORT, [2])})
    write("t_planar.tif", tiff(w, h, planes, t), w, h, rgba_of(px))
    # CMYK.
    cmyk = bytearray()
    px_c = []
    for y in range(h):
        for x in range(w):
            c, m, yy, k = (x * 20) & 255, (y * 30) & 255, ((x + y) * 9) & 255, (x * y) & 63
            cmyk += bytes([c, m, yy, k])
            px_c.append(tuple(255 - min(255, v + k) for v in (c, m, yy)))
    t = {258: (SHORT, [8] * 4), 259: (SHORT, [1]), 262: (SHORT, [5]), 277: (SHORT, [4]), 278: (LONG, [h])}
    write("t_cmyk.tif", tiff(w, h, [bytes(cmyk)], t), w, h, rgba_of(px_c))
    # Uncompressed YCbCr, 2 x 2 subsampling (w, h even).
    yw, yh = 12, 8
    data = bytearray()
    px_y = [None] * (yw * yh)

    def clamp(v):
        return 0 if v < 0 else 255 if v > 255 else int(round(v))
    for by in range(0, yh, 2):
        for bx in range(0, yw, 2):
            ys = []
            cbs = []
            crs = []
            for j in range(2):
                for i in range(2):
                    r, g, b = rgb_at(bx + i, by + j)
                    yv = 0.299 * r + 0.587 * g + 0.114 * b
                    ys.append(clamp(yv))
                    cbs.append((b - yv) / 1.772 + 128)
                    crs.append((r - yv) / 1.402 + 128)
            cb = clamp(sum(cbs) / 4)
            cr = clamp(sum(crs) / 4)
            data += bytes(ys) + bytes([cb, cr])
            for j in range(2):
                for i in range(2):
                    yv = ys[j * 2 + i]
                    r = yv + 1.402 * (cr - 128)
                    b = yv + 1.772 * (cb - 128)
                    g = (yv - 0.114 * b - 0.299 * r) / 0.587
                    px_y[(by + j) * yw + bx + i] = (clamp(r), clamp(g), clamp(b))
    t = {258: (SHORT, [8] * 3), 259: (SHORT, [1]), 262: (SHORT, [6]), 277: (SHORT, [3]), 278: (LONG, [yh]), 530: (SHORT, [2, 2])}
    write("t_ycbcr.tif", tiff(yw, yh, [bytes(data)], t), yw, yh, rgba_of(px_y), tol=1)
    # Gray with associated (premultiplied) alpha.
    data = bytearray()
    px_g = []
    for y in range(h):
        for x in range(w):
            g = gray_at(x, y)
            al = 255 if x < 4 else (x * 20) & 255
            data += bytes([g * al // 255, al])
            gg = min(255, (g * al // 255) * 255 // al) if al else 0
            px_g.append((gg, gg, gg, al) if al else (0, 0, 0, 0))
    t = {258: (SHORT, [8, 8]), 259: (SHORT, [1]), 262: (SHORT, [1]), 277: (SHORT, [2]), 278: (LONG, [h]), 338: (SHORT, [1])}
    write("t_gray_assoc.tif", tiff(w, h, [bytes(data)], t), w, h, rgba_of(px_g))
    # WhiteIsZero 8-bit gray, BigTIFF.
    gray = bytes(gray_at(x, y) for y in range(h) for x in range(w))
    t = {258: (SHORT, [8]), 259: (SHORT, [1]), 262: (SHORT, [0]), 277: (SHORT, [1]), 278: (LONG, [h])}
    write("t_wiz_big.tif", tiff(w, h, [gray], t, bigtiff=True), w, h, rgba_of((255 - g,) * 3 for g in gray))
    # Orientation 6 (the stored rows are the picture's columns, bottom up).
    t = merge(base, {274: (SHORT, [6]), 278: (LONG, [h])})
    px_o = []
    for y in range(w):
        for x in range(h):
            px_o.append(rgb_at(y, h - 1 - x))
    write("t_orient6.tif", tiff(w, h, [rgb], t), h, w, rgba_of(px_o))
    # CCITT, from the ccitt fixtures (coded black = PBM 1 bits).
    cdir = os.path.join(IMAGES, "ccitt")
    cw, ch, bits = pbm(os.path.join(cdir, "text.pbm"))
    with open(os.path.join(cdir, "text.g4"), "rb") as f:
        g4 = f.read()
    t = {258: (SHORT, [1]), 259: (SHORT, [4]), 262: (SHORT, [0]), 277: (SHORT, [1]), 278: (LONG, [ch])}
    write("t_g4.tif", tiff(cw, ch, [g4], t), cw, ch, bilevel_rgba(cw, ch, bits))
    t = merge(t, {274: (SHORT, [3])})
    write("t_g4_rot180.tif", tiff(cw, ch, [g4], t), cw, ch, bilevel_rgba(cw, ch, bits, orient=3))
    with open(os.path.join(cdir, "text.fill.g3"), "rb") as f:
        g3 = reverse_bits(f.read())
    t = {258: (SHORT, [1]), 259: (SHORT, [3]), 262: (SHORT, [1]), 266: (SHORT, [2]), 277: (SHORT, [1]), 278: (LONG, [ch]), 292: (LONG, [4])}
    write("t_g3_fill2.tif", tiff(cw, ch, [g3], t), cw, ch, bilevel_rgba(cw, ch, bits, black_is_1=False))
    with open(os.path.join(cdir, "text.rle.g3"), "rb") as f:
        mh = f.read()
    t = {258: (SHORT, [1]), 259: (SHORT, [2]), 262: (SHORT, [0]), 277: (SHORT, [1]), 278: (LONG, [ch])}
    write("t_mh.tif", tiff(cw, ch, [mh], t), cw, ch, bilevel_rgba(cw, ch, bits))
    # JPEG, from the jpeg fixtures: one strip with JPEGTables (YCbCr).
    jdir = os.path.join(IMAGES, "jpeg")
    with open(os.path.join(jdir, "cj_420_rst.jpg"), "rb") as f:
        j = f.read()
    with open(os.path.join(jdir, "cj_420_rst.rgb"), "rb") as f:
        ref = f.read()
    tables, strip = jpeg_split(j)
    t = {258: (SHORT, [8] * 3), 259: (SHORT, [7]), 262: (SHORT, [6]), 277: (SHORT, [3]), 278: (LONG, [17]), 347: (UNDEFINED, tables)}
    write("t_jpeg.tif", tiff(33, 17, [strip], t), 33, 17, rgba_of(tuple(ref[i:i + 3]) for i in range(0, len(ref), 3)), tol=1)
    # RGB stored untransformed (photometric RGB): no Adobe marker in the
    # strip, as libtiff writes it.
    with open(os.path.join(jdir, "cj_rgb.jpg"), "rb") as f:
        j = f.read()
    with open(os.path.join(jdir, "cj_rgb.rgb"), "rb") as f:
        ref = f.read()
    tables, strip = jpeg_split(j)
    t = {258: (SHORT, [8] * 3), 259: (SHORT, [7]), 262: (SHORT, [2]), 277: (SHORT, [3]), 278: (LONG, [22]), 347: (UNDEFINED, tables)}
    write("t_jpeg_rgb.tif", tiff(30, 22, [strip], t), 30, 22, rgba_of(tuple(ref[i:i + 3]) for i in range(0, len(ref), 3)), tol=1)
    # Two strips, each a whole gray JPEG.
    with open(os.path.join(jdir, "gs_gray.jpg"), "rb") as f:
        j = f.read()
    with open(os.path.join(jdir, "gs_gray.gray"), "rb") as f:
        ref = f.read()
    t = {258: (SHORT, [8]), 259: (SHORT, [7]), 262: (SHORT, [1]), 277: (SHORT, [1]), 278: (LONG, [23])}
    write("t_jpeg_strips.tif", tiff(37, 46, [j, j], t), 37, 46, rgba_of((g,) * 3 for g in ref + ref), tol=1)


os.makedirs(OUT, exist_ok=True)
gifs()
bmps()
tiffs()
with open(os.path.join(OUT, "manifest.txt"), "w") as f:
    f.write("\n".join(manifest) + "\n")
print("wrote %d fixtures to %s" % (len(manifest), OUT))
