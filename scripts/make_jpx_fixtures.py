#!/usr/bin/env python3
"""Generate the JPEG 2000 fixtures.

usage: make_jpx_fixtures.py [--no-pdf]

Writes tests/fixtures/images/jpx/: codestreams (.j2k) and JP2 files (.jp2)
with the expected decoding of each next to it (.pam: every channel
interleaved, the way jpx.zig returns images), and tests/fixtures/render/
jpx.pdf, which draws them on PDF pages. The PDF needs fontTools for its
labels (see tests/fixtures/render/pdfw.py); --no-pdf skips it.

Every picture is computed here. OpenJPEG's opj_compress encodes them with
the options listed in FIXTURES, and the codestream editors below make what
it cannot: tile-parts in interleaved order, packed packet headers (PPM and
PPT, cut out of -SOP -EPH codestreams), derived quantisation, per-component
coding styles (COC/QCC, spliced from single-component codestreams), tile
header COD/QCD (tiles of two codestreams), and the JP2 boxes (colour
specifications, palettes, channel definitions, an ICC profile).

The references come from opj_decompress (PGX output, one file per
component, so its own colour conversions stay out of the way), mapped to
jpx.zig's output: sub-sampled components repeated over the reference grid,
signed samples offset to unsigned, channels of lower precision scaled to
the highest. Palette and channel-definition files are mapped here and
checked against opj_decompress's own handling of the JP2 file; the sYCC
file uses opj_decompress's colour conversion as it is.

HTJ2K codestreams come from OpenJPH's ojph_compress and from j2kenc.py
(next to this script), which makes what no available encoder does. Those
opj_decompress cannot decode either decode like a codestream it can
(several HT sets like the last one alone) or are lossless (the reference
is the source picture, and the encoder is checked on codestreams
opj_decompress does decode).

Needs OpenJPEG 2.5 (opj_compress, opj_decompress) and OpenJPH 0.x
(ojph_compress). Output is deterministic for given versions of them.
"""
import hashlib
import os
import shutil
import struct
import subprocess
import sys
import tempfile

import j2kenc

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
OUT = os.path.join(ROOT, "tests", "fixtures", "images", "jpx")
RENDER = os.path.join(ROOT, "tests", "fixtures", "render")
TMP = None


def tmp(name):
    return os.path.join(TMP, name)


def run(cmd):
    r = subprocess.run(cmd, capture_output=True)
    if r.returncode:
        raise SystemExit("%s failed:\n%s" % (" ".join(cmd), (r.stdout + r.stderr).decode(errors="replace")))
    return r.stdout


# ------------------------------------------------------------- pictures

def noise(x, y, k):
    """Deterministic noise in [-0.5, 0.5)."""
    v = (x * 73856093) ^ (y * 19349663) ^ (k * 83492791)
    v = (v ^ (v >> 13)) * 0x5BD1E995 & 0xFFFFFFFF
    return ((v >> 8) & 0xFFFF) / 65536.0 - 0.5


def picture(w, h, x, y):
    """RGB ramps, a black block at the top left, a white disc."""
    if x < w * 0.2 and y < h * 0.3:
        return (0.0, 0.0, 0.0)
    dx = (x - w * 0.62) / (w * 0.22)
    dy = (y - h * 0.5) / (h * 0.32)
    if dx * dx + dy * dy < 1:
        return (1.0, 1.0, 1.0)
    fx = x / float(max(1, w - 1))
    fy = y / float(max(1, h - 1))
    return (fx, fy, 1 - 0.7 * fx)


def opacity(w, h, x, y):
    """Opaque at the left, fading out to the right, with a clear hole."""
    dx = (x - w * 0.3) / (w * 0.12)
    dy = (y - h * 0.5) / (h * 0.2)
    if dx * dx + dy * dy < 1:
        return 0.0
    return min(1.0, max(0.0, 1.1 - x / float(max(1, w - 1))))


def quant(v, bits):
    top = (1 << bits) - 1
    return min(top, max(0, int(round(v * top))))


def planes_of(w, h, nc, bits, fn=None, amount=0.025):
    """Component planes (lists of rows) of the test picture with noise."""
    out = []
    for k in range(nc):
        rows = []
        for y in range(h):
            row = []
            for x in range(w):
                c = (fn or picture)(w, h, x, y)
                v = c[k % len(c)] if isinstance(c, tuple) else c
                row.append(quant(v + noise(x, y, k) * amount, bits))
            rows.append(row)
        out.append(rows)
    return out


def write_pnm(path, planes, bits):
    """PGM or PPM from 1 or 3 planes of equal size."""
    h, w = len(planes[0]), len(planes[0][0])
    top = (1 << bits) - 1
    data = bytearray()
    for y in range(h):
        for x in range(w):
            for p in planes:
                data += struct.pack(">H", p[y][x]) if bits > 8 else bytes([p[y][x]])
    magic = b"P5" if len(planes) == 1 else b"P6"
    with open(path, "wb") as fh:
        fh.write(b"%s\n%d %d\n%d\n" % (magic, w, h, top) + bytes(data))


def write_raw(path, planes, bits, signed=False):
    """Planar big-endian samples for opj_compress -F (any sub-sampling)."""
    data = bytearray()
    for p in planes:
        for row in p:
            for v in row:
                if bits > 8:
                    data += struct.pack(">h" if signed else ">H", v)
                else:
                    data += struct.pack(">b" if signed else ">B", v)
    with open(path, "wb") as fh:
        fh.write(bytes(data))


def write_pgx(path, plane, bits, signed):
    h, w = len(plane), len(plane[0])
    data = bytearray()
    for row in plane:
        for v in row:
            if bits > 8:
                data += struct.pack(">h" if signed else ">H", v)
            else:
                data += struct.pack(">b" if signed else ">B", v)
    with open(path, "wb") as fh:
        fh.write(b"PG ML %s %d %d %d\n" % (b"-" if signed else b"+", bits, w, h) + bytes(data))


# ------------------------------------------------------------ encoding

def encode(name, planes, bits, opts, signed=False, sub=None):
    """Codestream bytes of planes encoded by opj_compress with opts. Planes
    that are not 8 or 16-bit grey or RGB go in as raw data, which
    opj_compress 2.5 refuses when both dimensions are odd."""
    out = tmp(name + ".j2k")
    if sub or signed or bits not in (8, 16) or len(planes) not in (1, 3):
        sub = sub or [(1, 1)] * len(planes)
        w = len(planes[0][0]) * sub[0][0]
        h = len(planes[0]) * sub[0][1]
        src = tmp(name + ".raw")
        write_raw(src, planes, bits, signed)
        spec = ":".join("%dx%d" % s for s in sub)
        fmt = ["-F", "%d,%d,%d,%d,%s@%s" % (w, h, len(planes), bits, "s" if signed else "u", spec)]
    else:
        src = tmp(name + (".pgm" if len(planes) == 1 else ".ppm"))
        write_pnm(src, planes, bits)
        fmt = []
    run(["opj_compress", "-i", src, "-o", out] + fmt + opts)
    with open(out, "rb") as fh:
        return fh.read()


def ojph(name, planes, bits, opts):
    """Codestream bytes of grey or RGB planes encoded by OpenJPH's
    ojph_compress (HTJ2K, one HT cleanup pass per code-block)."""
    src = tmp(name + (".pgm" if len(planes) == 1 else ".ppm"))
    write_pnm(src, planes, bits)
    out = tmp(name + ".j2c")
    run(["ojph_compress", "-i", src, "-o", out] + opts)
    with open(out, "rb") as fh:
        return fh.read()


# ---------------------------------------------------- codestream editing

def segments(cs):
    """Main header marker segments [(marker, bytes)] and the rest."""
    assert cs[:2] == b"\xff\x4f"
    pos = 2
    segs = []
    while True:
        m = cs[pos + 1]
        if m == 0x90:
            return segs, cs[pos:]
        n = struct.unpack(">H", cs[pos + 2:pos + 4])[0]
        segs.append((m, cs[pos:pos + 2 + n]))
        pos += 2 + n


def tile_parts(body):
    """Tile-parts [(isot, tpsot, header segments, data)] of the part after
    the main header, up to EOC."""
    parts = []
    pos = 0
    while body[pos:pos + 2] == b"\xff\x90":
        lsot, isot, psot, tpsot, tnsot = struct.unpack(">HHIBB", body[pos + 2:pos + 12])
        end = pos + psot if psot else len(body) - 2
        hp = pos + 12
        hdr = []
        while body[hp:hp + 2] != b"\xff\x93":
            n = struct.unpack(">H", body[hp + 2:hp + 4])[0]
            hdr.append((body[hp + 1], body[hp:hp + 2 + n]))
            hp += 2 + n
        parts.append([isot, tpsot, hdr, body[hp + 2:end], tnsot])
        pos = end
    assert body[pos:] == b"\xff\xd9", body[pos:pos + 4]
    return parts


def build(main, parts, psot0_last=False):
    out = bytearray(b"\xff\x4f")
    for _, seg in main:
        out += seg
    for i, (isot, tpsot, hdr, data, tnsot) in enumerate(parts):
        h = b"".join(seg for _, seg in hdr)
        psot = 12 + len(h) + 2 + len(data)
        if psot0_last and i == len(parts) - 1:
            psot = 0
        out += struct.pack(">HHHIBB", 0xFF90, 10, isot, psot, tpsot, tnsot) + h + b"\xff\x93" + data
    out += b"\xff\xd9"
    return bytes(out)


def marker(m, body):
    return struct.pack(">BBH", 0xFF, m, len(body) + 2) + body


def split_packets(data):
    """Packets of -SOP -EPH data as (header with EPH, SOP + body)."""
    pkts = []
    pos = 0
    while pos < len(data):
        assert data[pos:pos + 2] == b"\xff\x91", data[pos:pos + 2]
        sop = data[pos:pos + 6]
        eph = data.index(b"\xff\x92", pos + 6)
        hdr = data[pos + 6:eph + 2]
        nxt = data.find(b"\xff\x91", eph + 2)
        if nxt < 0:
            nxt = len(data)
        pkts.append((hdr, sop + data[eph + 2:nxt]))
        pos = nxt
    return pkts


def chunked(m, payload, size):
    """Marker segments of `payload` cut into pieces with an index byte."""
    out = []
    for i in range(0, len(payload), size):
        out.append((m, marker(m, bytes([len(out)]) + payload[i:i + size])))
    return out


def with_ppt(cs):
    main, rest = segments(cs)
    parts = tile_parts(rest)
    for p in parts:
        pkts = split_packets(p[3])
        p[2] = p[2] + chunked(0x61, b"".join(h for h, _ in pkts), 97)
        p[3] = b"".join(b for _, b in pkts)
    return build(main, parts)


def with_ppm(cs):
    main, rest = segments(cs)
    parts = tile_parts(rest)
    ppm = bytearray()
    for p in parts:
        pkts = split_packets(p[3])
        hdrs = b"".join(h for h, _ in pkts)
        ppm += struct.pack(">I", len(hdrs)) + hdrs
        p[3] = b"".join(b for _, b in pkts)
    # Pieces that end inside Nppm and Ippm fields.
    main = main + chunked(0x60, bytes(ppm), 61)
    return build(main, parts)


def reorder_tile_parts(cs):
    """Tile-parts interleaved: first parts of every tile, then second
    parts..., without the TLM marker, the last with Psot 0."""
    main, rest = segments(cs)
    parts = tile_parts(rest)
    parts.sort(key=lambda p: (p[1], -p[0]))
    main = [s for s in main if s[0] != 0x55]
    return build(main, parts, psot0_last=True)


def derived_quant(cs):
    """The QCD changed to scalar derived quantisation (the LL step only)."""
    main, rest = segments(cs)
    out = []
    for m, seg in main:
        if m == 0x5C:
            body = seg[4:]
            assert body[0] & 0x1F == 2
            seg = marker(0x5C, bytes([(body[0] & 0xE0) | 1]) + body[1:3])
        out.append((m, seg))
    return build(out, tile_parts(rest))


def main_seg(cs, m):
    return [seg for mm, seg in segments(cs)[0] if mm == m][0]


def coc_qcc(sources, siz_cs):
    """Components coded by single-component codestreams (CPRL, one tile,
    one tile-part each): the first one's COD and QCD, COC and QCC from the
    others, and the packets one component after the other."""
    main = [(0x51, main_seg(siz_cs, 0x51)), (0x52, main_seg(sources[0], 0x52)), (0x5C, main_seg(sources[0], 0x5C))]
    data = b""
    for c, src in enumerate(sources):
        cod = main_seg(src, 0x52)[4:]
        qcd = main_seg(src, 0x5C)[4:]
        if c > 0:
            main.append((0x53, marker(0x53, bytes([c, cod[0] & 1]) + cod[5:])))
            main.append((0x5D, marker(0x5D, bytes([c]) + qcd)))
        parts = tile_parts(segments(src)[1])
        assert len(parts) == 1
        data += parts[0][3]
    return build(main, [[0, 0, [], data, 1]])


def tile_cod(a, b):
    """Tiles of codestream a, but tile 1 from codestream b with b's COD and
    QCD in its tile-part header."""
    main, rest = segments(a)
    pa = tile_parts(rest)
    pb = tile_parts(segments(b)[1])
    cod = (0x52, main_seg(b, 0x52))
    qcd = (0x5C, main_seg(b, 0x5C))
    parts = []
    for p in pa:
        if p[0] == 1:
            q = [x for x in pb if x[0] == 1 and x[1] == p[1]][0]
            p = [q[0], q[1], ([cod, qcd] if q[1] == 0 else []) + q[2], q[3], q[4]]
        parts.append(p)
    return build(main, parts)


def siz_info(cs):
    body = main_seg(cs, 0x51)[4:]
    _, x1, y1, x0, y0 = struct.unpack(">HIIII", body[:18])
    nc = struct.unpack(">H", body[34:36])[0]
    comps = []
    for i in range(nc):
        s, dx, dy = body[36 + 3 * i:39 + 3 * i]
        comps.append(((s & 0x7F) + 1, bool(s & 0x80), dx, dy))
    return x0, y0, x1, y1, comps


# ------------------------------------------------------------- JP2 boxes

def box(t, payload):
    return struct.pack(">I4s", 8 + len(payload), t) + payload


def jp2(cs, header_boxes, extra=b"", long_box=False, last_zero=False):
    x0, y0, x1, y1, comps = siz_info(cs)
    bits = {(p, s) for p, s, _, _ in comps}
    bpc = ((comps[0][0] - 1) | (0x80 if comps[0][1] else 0)) if len(bits) == 1 else 255
    ihdr = box(b"ihdr", struct.pack(">IIHBBBB", y1 - y0, x1 - x0, len(comps), bpc, 7, 0, 0))
    bpcc = b"" if len(bits) == 1 else box(b"bpcc", bytes((p - 1) | (0x80 if s else 0) for p, s, _, _ in comps))
    out = box(b"jP  ", b"\r\n\x87\n") + box(b"ftyp", b"jp2 " + struct.pack(">I", 0) + b"jp2 ")
    out += box(b"jp2h", ihdr + bpcc + b"".join(header_boxes)) + extra
    if long_box:
        out += struct.pack(">I4sQ", 1, b"jp2c", 16 + len(cs)) + cs
    elif last_zero:
        out += struct.pack(">I4s", 0, b"jp2c") + cs
    else:
        out += box(b"jp2c", cs)
    return out


def colr(enumcs):
    return box(b"colr", bytes([1, 0, 0]) + struct.pack(">I", enumcs))


def colr_icc(profile):
    return box(b"colr", bytes([2, 0, 0]) + profile)


def pclr(entries, bits):
    out = struct.pack(">HB", len(entries), len(bits)) + bytes(b - 1 for b in bits)
    for e in entries:
        for v, b in zip(e, bits):
            out += v.to_bytes((b + 7) // 8, "big")
    return box(b"pclr", out)


def cmap(entries):
    return box(b"cmap", b"".join(struct.pack(">HBB", c, t, p) for c, t, p in entries))


def cdef(entries):
    return box(b"cdef", struct.pack(">H", len(entries)) + b"".join(struct.pack(">HHH", *e) for e in entries))


def s15(v):
    return struct.pack(">i", int(round(v * 65536)))


def icc_profile():
    """A small matrix/TRC RGB profile: sRGB primaries (D50), gamma 2.2."""
    tags = [
        (b"wtpt", b"XYZ \0\0\0\0" + s15(0.9642) + s15(1.0) + s15(0.8249)),
        (b"rXYZ", b"XYZ \0\0\0\0" + s15(0.4361) + s15(0.2225) + s15(0.0139)),
        (b"gXYZ", b"XYZ \0\0\0\0" + s15(0.3851) + s15(0.7169) + s15(0.0971)),
        (b"bXYZ", b"XYZ \0\0\0\0" + s15(0.1431) + s15(0.0606) + s15(0.7141)),
        (b"rTRC", b"curv\0\0\0\0" + struct.pack(">IH", 1, int(2.2 * 256)) + b"\0\0"),
        (b"desc", b"desc\0\0\0\0" + struct.pack(">I", 5) + b"test\0" + b"\0" * 79),
        (b"cprt", b"text\0\0\0\0" + b"none\0\0\0\0"),
    ]
    tags.append((b"gTRC", tags[4][1]))
    tags.append((b"bTRC", tags[4][1]))
    table = struct.pack(">I", len(tags))
    data = b""
    off = 128 + 4 + 12 * len(tags)
    for sig, body in tags:
        table += struct.pack(">4sII", sig, off + len(data), len(body))
        data += body
        while len(data) % 4:
            data += b"\0"
    size = off + len(data)
    header = struct.pack(">I4sI4s4s4s", size, b"none", 0x02100000, b"mntr", b"RGB ", b"XYZ ")
    header += b"\0" * 12 + b"acsp" + b"\0" * 4 + struct.pack(">I", 0) + b"\0" * 8 + b"\0" * 8 + struct.pack(">I", 0)
    header += s15(0.9642) + s15(1.0) + s15(0.8249) + b"\0" * 4 + b"\0" * 16 + b"\0" * 28
    assert len(header) == 128, len(header)
    return header + table + data


# ----------------------------------------------------------- references

def read_pgx(path):
    with open(path, "rb") as fh:
        d = fh.read()
    nl = d.index(b"\n")
    f = d[:nl].split()
    signed = f[2] == b"-"
    bits, w, h = int(f[3]), int(f[4]), int(f[5])
    nb = 1 if bits <= 8 else 2
    vals = struct.unpack(">%d%s" % (w * h, ("b" if signed else "B") if nb == 1 else ("h" if signed else "H")),
                         d[nl + 1:nl + 1 + w * h * nb])
    if signed:
        vals = [v + (1 << (bits - 1)) for v in vals]
    return w, h, bits, list(vals)


def opj_planes(path, reduce=0, components=None, split=False):
    """opj_decompress's planes: [(w, h, bits, values)]."""
    base = tmp("ref")
    for f in os.listdir(TMP):
        if f.startswith("ref"):
            os.remove(tmp(f))
    extra = ["-r", str(reduce)] if reduce else []
    if split:
        out = []
        for c in range(components):
            run(["opj_decompress", "-i", path, "-o", base + ".pgx", "-c", str(c)] + extra)
            out.append(read_pgx(base + "_0.pgx"))
        return out
    run(["opj_decompress", "-i", path, "-o", base + ".pgx"] + extra)
    out = []
    i = 0
    while os.path.exists("%s_%d.pgx" % (base, i)):
        out.append(read_pgx("%s_%d.pgx" % (base, i)))
        i += 1
    return out


def ceil_div(a, b):
    return -(-a // b)


def layout(cs, chans, reduce=0):
    """jpx.zig's output from channel planes [(w, h, bits, values, comp)]:
    each channel sampled at floor(x / dx) of its component (or 1:1 if it
    is already full size), at the highest precision of all."""
    x0, y0, x1, y1, comps = siz_info(cs)
    x0r, y0r = ceil_div(x0, 1 << reduce), ceil_div(y0, 1 << reduce)
    w = ceil_div(x1, 1 << reduce) - x0r
    h = ceil_div(y1, 1 << reduce) - y0r
    bits = max(c[2] for c in chans)
    out_max = (1 << bits) - 1
    maps = []
    for pw, ph, pbits, vals, comp in chans:
        if (pw, ph) == (w, h):
            dx = dy = 1
            cx0 = cy0 = 0
            ox, oy = 0, 0
        else:
            dx, dy = comps[comp][2], comps[comp][3]
            cx0 = ceil_div(ceil_div(x0, dx), 1 << reduce)
            cy0 = ceil_div(ceil_div(y0, dy), 1 << reduce)
            ox, oy = x0r, y0r
        xs = [min(pw - 1, max(0, (ox + x) // dx - cx0)) for x in range(w)]
        ys = [min(ph - 1, max(0, (oy + y) // dy - cy0)) for y in range(h)]
        in_max = (1 << pbits) - 1
        maps.append((xs, ys, pw, vals, in_max))
    data = []
    for y in range(h):
        for x in range(w):
            for xs, ys, pw, vals, in_max in maps:
                v = vals[ys[y] * pw + xs[x]]
                if in_max != out_max:
                    v = (v * out_max + in_max // 2) // in_max
                data.append(v)
    return w, h, len(chans), bits, data


def ref_bytes(ref):
    w, h, n, bits, data = ref
    return b"".join(struct.pack(">H", v) for v in data) if bits > 8 else bytes(data)


def write_pam(path, ref):
    w, h, n, bits, data = ref
    with open(path, "wb") as fh:
        fh.write(b"P7\nWIDTH %d\nHEIGHT %d\nDEPTH %d\nMAXVAL %d\nENDHDR\n" % (w, h, n, (1 << bits) - 1) + ref_bytes(ref))


def irreversible(cs):
    """Whether any COD or COC (main or tile-part header) selects the 9/7
    wavelet."""
    main, rest = segments(cs)
    segs = main + [seg for p in tile_parts(rest) for seg in p[2]]
    for m, seg in segs:
        body = seg[4:]
        if m == 0x52 and body[9] == 0:
            return True
        if m == 0x53 and body[6] == 0:
            return True
    return False


def component_ref(cs, path, reduce=0):
    """Reference of a codestream (or a JP2 without colour conversions)."""
    comps = siz_info(cs)[4]
    sub = any(c[2] != 1 or c[3] != 1 for c in comps)
    # opj_decompress takes three sub-sampled components for sYCC and
    # converts them unless they are decoded one at a time.
    split = sub and len(comps) == 3
    planes = opj_planes(path, reduce, len(comps), split)
    assert len(planes) == len(comps), (path, len(planes))
    return layout(cs, [p + (i,) for i, p in enumerate(planes)], reduce)


def same(a, b, tol=0):
    assert a[:4] == b[:4], (a[:4], b[:4])
    worst = max(abs(x - y) for x, y in zip(a[4], b[4]))
    assert worst <= tol, worst
    return worst


# -------------------------------------------------------------- fixtures

def rgb(w, h, bits=8):
    return planes_of(w, h, 3, bits)


def grey(w, h, bits=8, k=1):
    return planes_of(w, h, 1, bits, fn=lambda w, h, x, y: picture(w, h, x, y)[k])


def ycc(w, h):
    """sYCC planes: full-size Y, Cb and Cr sub-sampled 2x2."""
    p = rgb(w, h)
    Y, Cb, Cr = [], [], []
    for y in range(h):
        Y.append([])
        for x in range(w):
            r, g, b = p[0][y][x], p[1][y][x], p[2][y][x]
            Y[-1].append(min(255, max(0, int(round(0.299 * r + 0.587 * g + 0.114 * b)))))
    for y in range(0, h, 2):
        Cb.append([])
        Cr.append([])
        for x in range(0, w, 2):
            r, g, b = p[0][y][x], p[1][y][x], p[2][y][x]
            Cb[-1].append(min(255, max(0, int(round(-0.168736 * r - 0.331264 * g + 0.5 * b + 128)))))
            Cr[-1].append(min(255, max(0, int(round(0.5 * r - 0.418688 * g - 0.081312 * b + 128)))))
    return [Y, Cb, Cr]


def sub_planes(planes, sub):
    """Planes decimated by their (dx, dy)."""
    out = []
    for p, (dx, dy) in zip(planes, sub):
        out.append([row[::dx] for row in p[::dy]])
    return out


def make_codestreams():
    """name -> (codestream bytes, reduce levels to make references for)."""
    W, H = 37, 29
    p = rgb(W, H)
    big = rgb(45, 37)
    cs = {}
    cs["rev53"] = encode("rev53", p, 8, ["-n", "4"])
    cs["irr97"] = encode("irr97", p, 8, ["-I", "-n", "4", "-r", "6"])
    cs["layers"] = encode("layers", p, 8, ["-n", "3", "-r", "30,10,1", "-p", "RLCP"])
    cs["tiles"] = encode("tiles", big, 8, ["-n", "2", "-t", "16,12", "-T", "3,2", "-d", "5,4", "-r", "3"])
    pos = ["-n", "3", "-c", "[16,16],[8,8]", "-b", "4,4", "-r", "30,10,3", "-d", "3,1", "-t", "30,24", "-T", "1,0"]
    cs["rpcl"] = encode("rpcl", big, 8, pos + ["-p", "RPCL"])
    cs["pcrl"] = encode("pcrl", big, 8, pos + ["-p", "PCRL"])
    cs["cprl"] = encode("cprl", big, 8, pos + ["-p", "CPRL", "-I"])
    cs["styles"] = encode("styles", p, 8, ["-n", "3", "-M", "63", "-r", "12,3,1"])
    cs["styles97"] = encode("styles97", p, 8, ["-n", "3", "-M", "63", "-I", "-r", "8,1"])
    cs["bypass"] = encode("bypass", p, 8, ["-n", "2", "-M", "1", "-r", "10,1", "-b", "8,16"])
    cs["vsc"] = encode("vsc", p, 8, ["-n", "2", "-M", "8", "-b", "16,4"])
    cs["sop_eph"] = encode("sop_eph", big, 8, ["-n", "3", "-SOP", "-EPH", "-r", "20,8,3", "-t", "24,20"])
    cs["ppt"] = with_ppt(cs["sop_eph"])
    cs["ppm"] = with_ppm(cs["sop_eph"])
    cs["poc"] = encode("poc", p, 8, ["-n", "3", "-r", "10,4,1", "-POC", "T0=0,0,2,3,2,CPRL/T0=0,0,3,4,3,LRCP"])
    cs["tlm_plt"] = encode("tlm_plt", big, 8, ["-n", "3", "-TP", "R", "-TLM", "-PLT", "-t", "24,20", "-r", "12,3"])
    cs["tp_order"] = reorder_tile_parts(cs["tlm_plt"])
    cs["derived"] = derived_quant(encode("derived", p, 8, ["-n", "3", "-I", "-r", "4"]))
    g = grey(W, H)
    comps = [
        encode("coc0", g, 8, ["-n", "3", "-p", "CPRL", "-b", "16,16"]),
        encode("coc1", grey(W, H, k=0), 8, ["-n", "5", "-p", "CPRL", "-I", "-r", "3"]),
        encode("coc2", grey(W, H, k=2), 8, ["-n", "1", "-p", "CPRL", "-M", "63"]),
    ]
    cs["coc_qcc"] = coc_qcc(comps, encode("coc_siz", p, 8, ["-n", "3", "-mct", "0"]))
    cs["tile_cod"] = tile_cod(encode("tca", big, 8, ["-n", "3", "-t", "24,37"]),
                              encode("tcb", big, 8, ["-n", "2", "-t", "24,37", "-I", "-mct", "0", "-r", "5"]))
    cs["roi"] = encode("roi", p, 8, ["-n", "3", "-ROI", "c=0,U=4", "-r", "8,1"])
    cs["guard"] = encode("guard", p, 8, ["-n", "3", "-I", "-GuardBits", "4"])
    cs["grey16"] = encode("grey16", grey(W, H, 16), 16, ["-n", "3"])
    # 36 magnitude bit-planes, more than opj_decompress decodes (30): the
    # reference is the source image.
    cs["roi_deep"] = encode("roi_deep", grey(W, H, 16), 16, ["-n", "3", "-ROI", "c=0,U=20"])
    SOURCES["roi_deep"] = grey(W, H, 16)
    cs["grey16_97"] = encode("grey16_97", grey(W, H, 16), 16, ["-n", "3", "-I"])
    RH = 30
    s12 = [[[v - 2048 for v in row] for row in grey(W, RH, 12)[0]]]
    cs["signed12"] = encode("signed12", s12, 12, ["-n", "3"], signed=True)
    cs["bits5"] = encode("bits5", rgb(W, RH, 5), 5, ["-n", "2"])
    cs["bilevel"] = encode("bilevel", planes_of(W, RH, 1, 1, fn=lambda w, h, x, y: float((x // 4 + y // 3) % 2)), 1, ["-n", "2"])
    sub = [(1, 1), (2, 2), (2, 2)]
    cs["sub420"] = encode("sub420", sub_planes(rgb(38, 30), sub), 8, ["-n", "3"], sub=sub)
    sub = [(1, 1), (1, 2), (3, 1)]
    cs["sub_mixed"] = encode("sub_mixed", sub_planes(rgb(39, 30), sub), 8, ["-n", "2"], sub=sub)
    cs["cmyk"] = encode("cmyk", planes_of(W, RH, 4, 8), 8, ["-n", "3"])
    cs["cblk4"] = encode("cblk4", p, 8, ["-n", "5", "-b", "4,4"])
    cs["cblk_wide"] = encode("cblk_wide", rgb(70, 9), 8, ["-n", "2", "-b", "64,4"])
    make_ht(cs, p, big)
    return cs


def ht_sets_plan(c, r, b, k):
    """Placeholder passes, HT sets and passes in the last set, varied by
    code-block, each set in a layer of its own (from layer k % 2)."""
    v = 3 * r + b + 2 * k + c
    p0 = v % 3
    plan = {"p0": p0, "sets": 1 + (v // 3) % 3, "z": 1 + (v // 2) % 3, "refine_all": v % 2 == 0}
    plan["layers"] = j2kenc.set_layers(p0, k % 2)
    return plan


def make_ht(cs, p, big):
    """HTJ2K codestreams (Part 15). OpenJPH codes one HT cleanup pass per
    code-block; j2kenc.py makes the rest: HT SigProp and MagRef passes,
    placeholder passes, several HT sets over quality layers, and HT and
    Part 1 code-blocks mixed in a tile-component."""
    W, H = 37, 29
    cs["ht_rev"] = ojph("ht_rev", p, 8, ["-reversible", "true", "-num_decomps", "4"])
    cs["ht_irr"] = ojph("ht_irr", p, 8, ["-qstep", "0.01", "-num_decomps", "4"])
    cs["ht_grey16"] = ojph("ht_grey16", grey(W, H, 16), 16, ["-reversible", "true", "-num_decomps", "3"])
    cs["ht_tiles"] = ojph("ht_tiles", big, 8, ["-reversible", "true", "-num_decomps", "3", "-tile_size", "{24,20}",
                                               "-precincts", "{16,16},{8,8}", "-block_size", "{8,16}",
                                               "-prog_order", "PCRL", "-tileparts", "R"])
    g = grey(40, 33)
    cs["ht_refine"] = j2kenc.reversible(g, 8, 3, plan=lambda *a: {"z": 3})
    cs["ht_vsc"] = j2kenc.reversible(g, 8, 3, cblk=0x48, xcb=4, ycb=4, plan=lambda *a: {"z": 2})
    # Several HT sets and placeholder passes decode like the last HT set
    # alone, which opj_decompress decodes (it takes at most 3 passes).
    cs["ht_sets"] = j2kenc.reversible(p, 8, 3, mct=True, xcb=4, ycb=4, layers=5, plan=ht_sets_plan, ccap=1 << 13)
    EQUIVALENT["ht_sets"] = j2kenc.reversible(p, 8, 3, mct=True, xcb=4, ycb=4, plan=lambda *a: {"z": ht_sets_plan(*a)["z"]})
    # HT and Part 1 code-blocks: lossless, so the reference is the source.
    mixed = lambda c, r, b, k: (c + r + k) % 2 == 1
    cs["ht_mixed"] = j2kenc.reversible(p, 8, 3, cblk=0xC0, mct=True, xcb=3, ycb=3, part1=mixed, ccap=3 << 14)
    SOURCES["ht_mixed"] = p
    # The encoder's two block coders, checked with opj_decompress.
    LOSSLESS["ht_mixed/ht"] = (j2kenc.reversible(p, 8, 3, mct=True, xcb=3, ycb=3), p)
    LOSSLESS["ht_mixed/part1"] = (j2kenc.reversible(p, 8, 3, cblk=0, mct=True, xcb=3, ycb=3, part1=lambda *a: True), p)


# Codestreams opj_decompress cannot decode: their (lossless) source planes,
# or codestreams it can decode that decode the same.
SOURCES = {}
EQUIVALENT = {}
# Codestreams (and their source planes) that opj_decompress must decode
# losslessly: checks of j2kenc.py.
LOSSLESS = {}

REDUCED = {"tiles": [1], "irr97": [1, 2], "rpcl": [1], "sub420": [1], "cprl": [2], "ht_rev": [1], "ht_tiles": [2]}


def make_jp2s(cs):
    """name -> (JP2 bytes, how to make the reference)."""
    W, H = 37, 30
    out = {}
    out["rgb"] = (jp2(cs["rev53"], [colr(16), box(b"res ", box(b"resc", struct.pack(">HHHHBB", 1, 1, 1, 1, 0, 0)))],
                      extra=box(b"xml ", b"<x/>") + box(b"uuid", b"\0" * 20)), None)
    out["grey"] = (jp2(encode("grey8", grey(W, H), 8, ["-n", "3", "-I", "-r", "5"]), [colr(17)], long_box=True), None)
    # RGB with an opacity channel, straight and premultiplied.
    p = rgb(W, H)
    a = planes_of(W, H, 1, 8, fn=opacity, amount=0)[0]
    rgba = encode("rgba", p + [a], 8, ["-n", "3"])
    out["rgba"] = (jp2(rgba, [colr(16), cdef([(0, 0, 1), (1, 0, 2), (2, 0, 3), (3, 1, 0)])]), None)
    pm = [[[(row[x] * a[y][x] + 127) // 255 for x in range(W)] for y, row in enumerate(c)] for c in p]
    premul = encode("premul", pm + [a], 8, ["-n", "3", "-I", "-r", "2"])
    out["premul"] = (jp2(premul, [colr(16), cdef([(0, 0, 1), (1, 0, 2), (2, 0, 3), (3, 2, 0)])], last_zero=True), None)
    # Channels stored as alpha, B, G, R.
    abgr = encode("abgr", [a, p[2], p[1], p[0]], 8, ["-n", "2"])
    out["abgr"] = (jp2(abgr, [colr(16), cdef([(0, 1, 0), (1, 0, 3), (2, 0, 2), (3, 0, 1)])]), "abgr")
    # Palettes: 6-bit indices into 40 entries of 8-bit RGB, and of 12-bit
    # grey. (OpenJPEG wants every palette column mapped.)
    idx = [[(x * 3 // 4 + y // 2) % 40 for x in range(W)] for y in range(H)]
    pcs = encode("palette", [idx], 6, ["-n", "2"])
    pal = [((i * 37) % 256, (i * 91) % 256, 255 - i * 6) for i in range(40)]
    out["palette"] = (jp2(pcs, [colr(16), pclr(pal, [8, 8, 8]), cmap([(0, 1, 0), (0, 1, 1), (0, 1, 2)])]), (pal, 8, idx))
    pal = [(i * 100,) for i in range(40)]
    out["palette12"] = (jp2(pcs, [colr(17), pclr(pal, [12]), cmap([(0, 1, 0)])]), (pal, 12, idx))
    sub = [(1, 1), (2, 2), (2, 2)]
    out["sycc"] = (jp2(encode("sycc", ycc(38, 30), 8, ["-n", "3"], sub=sub), [colr(18)]), "opj")
    out["icc"] = (jp2(encode("icc", p, 8, ["-n", "3", "-I", "-r", "3"]), [colr_icc(icc_profile())]), None)
    out["cmyk"] = (jp2(cs["cmyk"], [colr(12)]), None)
    return out


def jp2_reference(name, data, kind, cs):
    path = tmp(name + ".jp2")
    with open(path, "wb") as fh:
        fh.write(data)
    bare = tmp(name + ".j2k")
    with open(bare, "wb") as fh:
        fh.write(cs)
    if kind is None:
        # The components as they are (opj_decompress would convert CMYK).
        return component_ref(cs, bare)
    if kind == "opj":
        planes = opj_planes(path)
        return layout(cs, [p + (i,) for i, p in enumerate(planes)])
    if kind == "abgr":
        # The components reordered by the channel definitions: R, G, B,
        # then opacity, as opj_decompress has them too.
        w, h, n, bits, d = component_ref(cs, bare)
        planes = opj_planes(path)
        reordered = []
        for i in range(0, len(d), 4):
            reordered += [d[i + 3], d[i + 2], d[i + 1], d[i]]
        ref = (w, h, n, bits, reordered)
        same(ref, layout(cs, [planes[i] + (i,) for i in range(4)]))
        return ref
    pal, bits, idx = kind
    chans = []
    for c in range(len(pal[0])):
        vals = [pal[v][c] for row in idx for v in row]
        chans.append((len(idx[0]), len(idx), bits, vals, 0))
    ref = layout(cs, chans)
    planes = opj_planes(path)
    same(ref, layout(cs, [p + (0,) for p in planes]))
    return ref


def main():
    global TMP
    make_pdf = "--no-pdf" not in sys.argv[1:]
    for tool, project in (("opj_compress", "OpenJPEG"), ("opj_decompress", "OpenJPEG"), ("ojph_compress", "OpenJPH")):
        if not shutil.which(tool):
            raise SystemExit("%s (%s) is needed" % (tool, project))
    TMP = tempfile.mkdtemp(prefix="jpx-fixtures-")
    try:
        os.makedirs(OUT, exist_ok=True)
        for f in os.listdir(OUT):
            if f.endswith((".j2k", ".jp2", ".pam", ".txt")):
                os.remove(os.path.join(OUT, f))
        cs = make_codestreams()
        refs = []

        def save(file, reduce, ref, exact):
            """Exact references go in references.txt as SHA-256 sums of the
            decoded samples; irreversible ones need a tolerance, so the
            samples are stored (file.pam, or file.rN.pam when reduced)."""
            digest = hashlib.sha256(ref_bytes(ref)).hexdigest()
            if not exact:
                write_pam(os.path.join(OUT, file + (".r%d" % reduce if reduce else "") + ".pam"), ref)
                digest = "-"
            refs.append("%-14s %d %3d %3d %d %2d %s" % (file, reduce, ref[0], ref[1], ref[2], ref[3], digest))

        for name, data in sorted(cs.items()):
            path = os.path.join(OUT, name + ".j2k")
            with open(path, "wb") as fh:
                fh.write(data)
            exact = not irreversible(data)
            if name in EQUIVALENT:
                eq = tmp(name + ".eq.j2k")
                with open(eq, "wb") as fh:
                    fh.write(EQUIVALENT[name])
                save(name + ".j2k", 0, component_ref(EQUIVALENT[name], eq), exact)
                continue
            if name in SOURCES:
                planes = SOURCES[name]
                bits = siz_info(data)[4][0][0]
                ref = layout(data, [(len(p[0]), len(p), bits, [v for row in p for v in row], i) for i, p in enumerate(planes)])
                save(name + ".j2k", 0, ref, True)
                continue
            save(name + ".j2k", 0, component_ref(data, path), exact)
            for r in REDUCED.get(name, []):
                save(name + ".j2k", r, component_ref(data, path, r), exact)
        for name, (data, planes) in sorted(LOSSLESS.items()):
            path = tmp(name.replace("/", "_") + ".j2k")
            with open(path, "wb") as fh:
                fh.write(data)
            bits = siz_info(data)[4][0][0]
            same(component_ref(data, path), layout(data, [(len(q[0]), len(q), bits, [v for row in q for v in row], i) for i, q in enumerate(planes)]))
        # The edited codestreams decode like the originals.
        same(component_ref(cs["ppt"], os.path.join(OUT, "ppt.j2k")), component_ref(cs["sop_eph"], os.path.join(OUT, "sop_eph.j2k")))
        same(component_ref(cs["ppm"], os.path.join(OUT, "ppm.j2k")), component_ref(cs["sop_eph"], os.path.join(OUT, "sop_eph.j2k")))
        same(component_ref(cs["tp_order"], os.path.join(OUT, "tp_order.j2k")), component_ref(cs["tlm_plt"], os.path.join(OUT, "tlm_plt.j2k")))
        for name, (data, kind) in sorted(make_jp2s(cs).items()):
            inner = data[data.index(b"\xff\x4f\xff\x51"):]
            with open(os.path.join(OUT, name + ".jp2"), "wb") as fh:
                fh.write(data)
            save(name + ".jp2", 0, jp2_reference(name, data, kind, inner), kind != "opj" and not irreversible(inner))
        with open(os.path.join(OUT, "references.txt"), "w") as fh:
            fh.write("# Written by scripts/make_jpx_fixtures.py. The decoding of each file,\n"
                     "# reduced by some resolution levels: width, height, channels, bits per\n"
                     "# sample and the SHA-256 of the samples (16-bit big-endian above 8 bits),\n"
                     "# or '-' for the irreversible ones, stored in FILE.pam or FILE.rN.pam.\n")
            fh.write("\n".join(refs) + "\n")
        if make_pdf:
            make_render_pdf()
    finally:
        shutil.rmtree(TMP)


# ------------------------------------------------------------- jpx.pdf

class Page:
    """Content and XObjects of one page of jpx.pdf (as in make_images.py)."""

    def __init__(self, doc, title):
        from pdfw import label
        self.doc = doc
        self.content = [label(36, 762, title, 14)]
        self.xobjects = {}

    def draw(self, ref, x, y, w, h):
        from pdfw import num
        name = "Im%d" % (len(self.xobjects) + 1)
        self.xobjects[name] = ref
        self.content.append("q %s 0 0 %s %s %s cm /%s Do Q\n" % (num(w), num(h), num(x), num(y), name))

    def block(self, i, text, ref, cols=3, w=170, h=110, pitch=150, top=600, backdrop=False):
        """Image i of a grid, captioned and framed, on a checkerboard if
        it is transparent."""
        from pdfw import checkerboard, label, rect
        col, row = i % cols, i // cols
        x, y = 36 + col * (w + 17), top - row * pitch
        self.content.append(label(x, y + h + 5, text, 9))
        if backdrop:
            self.content.append(checkerboard(x, y, w, h, 10))
        self.draw(ref, x, y, w, h)
        self.content.append("q 0.6 G 0.5 w %s S Q\n" % rect(x - 1, y - 1, w + 2, h + 2).strip())

    def finish(self):
        return self.doc.page("".join(self.content), {"XObject": self.xobjects})


def jpx_image(doc, data, cs=None, **extra):
    """A JPXDecode image XObject; Width and Height from the codestream."""
    cs_data = data[data.index(b"\xff\x4f\xff\x51"):]
    x0, y0, x1, y1, _ = siz_info(cs_data)
    d = {"Type": "/XObject", "Subtype": "/Image", "Width": x1 - x0, "Height": y1 - y0, "Filter": "/JPXDecode"}
    if cs is not None:
        d["ColorSpace"] = cs
    d.update(extra)
    return doc.stream(data, d)


def fixture(name):
    """A fixture file; codestreams come wrapped in JP2 with the colour
    space their components suggest (Ghostscript 10 draws nothing for raw
    codestreams)."""
    with open(os.path.join(OUT, name), "rb") as fh:
        data = fh.read()
    if name.endswith(".j2k"):
        n = len(siz_info(data)[4])
        data = jp2(data, [colr({1: 17, 4: 12}.get(n, 16))])
    return data


def make_render_pdf():
    """tests/fixtures/render/jpx.pdf:
      1  codestream features: 5/3 and 9/7 wavelets, tiles with offsets,
         precincts in RPCL order, every code-block style, packed headers
         (PPM), interleaved tile-parts, per-component and per-tile coding
         styles, 16-bit grey, ROI, CMYK components
      2  JP2 colour and PDF overrides: enumerated sRGB, greyscale and CMYK,
         an ICC profile, an RGB palette, channel definitions (reordered;
         opacity ignored without /SMaskInData), /ColorSpace /DeviceGray
         overriding the file, an /SMask, a colour-key /Mask and a /Decode
         array (both references apply it)
      3  what poppler 26 gets wrong: sYCC and RGB with 4:2:0 components
         (drawn blank) and /SMaskInData 1 and 2 (opacity read as colour)
      4  what Ghostscript 10 gets wrong: a palette with a 12-bit column,
         5-bit samples and /Indexed over palette indices (drawn blank)
      5  a 600x400 image drawn at several sizes (reduced resolutions)"""
    sys.path.insert(0, RENDER)
    from pdfw import Doc, label
    doc = Doc()

    def page(title, blocks, cols=3, w=170, h=110, pitch=150, top=600):
        p = Page(doc, title)
        for i, b in enumerate(blocks):
            text, ref = b[0], b[1]
            p.block(i, text, ref, cols=cols, w=w, h=h, pitch=pitch, top=top, backdrop=len(b) > 2)
        p.finish()

    page("jpx.pdf 1/5: JPEG 2000 codestream features", [
        ("5/3 wavelet, RGB, lossless", jpx_image(doc, fixture("rev53.j2k"))),
        ("9/7 wavelet, lossy", jpx_image(doc, fixture("irr97.j2k"))),
        ("tiles, image and tile offsets", jpx_image(doc, fixture("tiles.j2k"))),
        ("precincts, RPCL, three layers", jpx_image(doc, fixture("rpcl.j2k"))),
        ("all code-block styles, 9/7", jpx_image(doc, fixture("styles97.j2k"))),
        ("packed packet headers (PPM)", jpx_image(doc, fixture("ppm.j2k"))),
        ("tile-parts interleaved, PLT", jpx_image(doc, fixture("tp_order.j2k"))),
        ("COC and QCC per component", jpx_image(doc, fixture("coc_qcc.j2k"))),
        ("COD and QCD in a tile header", jpx_image(doc, fixture("tile_cod.j2k"))),
        ("16-bit grey", jpx_image(doc, fixture("grey16.j2k"))),
        ("ROI (maxshift)", jpx_image(doc, fixture("roi.j2k"))),
        ("CMYK components", jpx_image(doc, fixture("cmyk.j2k"))),
    ])

    rgba = fixture("rgba.jp2")
    pal_cs = fixture("palette.jp2")
    pal_cs = jp2(pal_cs[pal_cs.index(b"\xff\x4f\xff\x51"):], [colr(17)])
    lut = bytes(v for i in range(64) for v in ((i * 37) % 256, (i * 91) % 256, max(0, 255 - i * 6)))
    smask = doc.stream(bytes(int(255 * x / 36) for y in range(30) for x in range(37)),
                       {"Type": "/XObject", "Subtype": "/Image", "Width": 37, "Height": 30,
                        "ColorSpace": "/DeviceGray", "BitsPerComponent": 8})
    page("jpx.pdf 2/5: JP2 colour and PDF overrides", [
        ("sRGB", jpx_image(doc, fixture("rgb.jp2"))),
        ("greyscale, 9/7", jpx_image(doc, fixture("grey.jp2"))),
        ("ICC profile (RGB)", jpx_image(doc, fixture("icc.jp2"))),
        ("CMYK", jpx_image(doc, fixture("cmyk.jp2"))),
        ("palette, RGB", jpx_image(doc, fixture("palette.jp2"))),
        ("cdef: alpha, B, G, R stored", jpx_image(doc, fixture("abgr.jp2"))),
        ("opacity, no /SMaskInData", jpx_image(doc, rgba), True),
        ("/SMask image", jpx_image(doc, fixture("rgb.jp2"), SMask=smask), True),
        ("/DeviceGray over 1 channel", jpx_image(doc, fixture("grey.jp2"), "/DeviceGray")),
        ("colour-key /Mask", jpx_image(doc, fixture("rev53.j2k"), Mask=[0, 40, 0, 40, 0, 40]), True),
        ("/Decode [1 0 1 0 1 0]", jpx_image(doc, fixture("rgb.jp2"), "/DeviceRGB", Decode=[1, 0, 1, 0, 1, 0])),
    ], cols=4, w=125, h=95, pitch=150, top=600)

    page("jpx.pdf 3/5: 4:2:0 components and /SMaskInData (not in poppler)", [
        ("sYCC, 4:2:0", jpx_image(doc, fixture("sycc.jp2"))),
        ("RGB, 4:2:0 components", jpx_image(doc, fixture("sub420.j2k"))),
        ("opacity, /SMaskInData 1", jpx_image(doc, rgba, SMaskInData=1), True),
        ("premultiplied, /SMaskInData 2", jpx_image(doc, fixture("premul.jp2"), SMaskInData=2), True),
    ], cols=2, w=250, h=170, pitch=250, top=500)

    page("jpx.pdf 4/5: 12-bit palette, 5-bit samples, /Indexed (not in Ghostscript)", [
        ("palette, 12-bit grey", jpx_image(doc, fixture("palette12.jp2"))),
        ("5-bit RGB", jpx_image(doc, fixture("bits5.j2k"))),
        ("/Indexed over palette indices", jpx_image(doc, pal_cs, ["/Indexed", "/DeviceRGB", 63, lut])),
    ], cols=2, w=250, h=170, pitch=250, top=500)

    p = Page(doc, "jpx.pdf 5/5: a 600x400 image at reduced resolutions")
    big = encode("big", rgb(600, 400), 8, ["-n", "6", "-I", "-r", "100", "-b", "32,32"])
    ref = jpx_image(doc, jp2(big, [colr(16)]))
    p.content.append(label(36, 735, "540x360pt, 216x144pt, 108x72pt, 54x36pt and 27x18pt", 9))
    p.draw(ref, 36, 360, 540, 360)
    x = 36
    for w in (216, 108, 54, 27):
        p.draw(ref, x, 200, w, w * 2 / 3)
        x += w + 20
    p.finish()
    doc.write(os.path.join(RENDER, "jpx.pdf"))


if __name__ == "__main__":
    main()
