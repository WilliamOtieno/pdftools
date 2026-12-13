#!/usr/bin/env python3
"""Generate the JPEG 2000 fixtures.

usage: make_jpx_fixtures.py [--no-pdf]

Writes tests/fixtures/images/jpx/: codestreams (.j2k), JP2 files (.jp2)
and JPX files (.jpx), with the expected decoding of each in
references.txt (SHA-256 sums) or next to it (.pam: every channel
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

JPEG 2000 Part 2 codestreams (p2_*) come from j2kenc.py too, and one from
OpenJPH (a float picture with a non-linearity marker segment). Nothing
available decodes them, so the reference is the source picture when they
are lossless, and otherwise j2kenc.py's model of the decoding: the
quantised coefficients through the same dequantisation, inverse wavelets
and component transforms in Python. JPX files are put together here
(fragment tables, cross-references, codestream and compositing layer
headers, colour groups, opacity boxes, enumerated and parameterized
colour spaces) with references computed from the colour definitions.

Needs OpenJPEG 2.5 (opj_compress, opj_decompress) and OpenJPH 0.x
(ojph_compress). Output is deterministic for given versions of them.
"""
import hashlib
import math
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


def planes_ref(planes, bits):
    """The reference of full-size planes, interleaved."""
    h, w = len(planes[0]), len(planes[0][0])
    return w, h, len(planes), bits, [p[y][x] for y in range(h) for x in range(w) for p in planes]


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


# ------------------------------------------------- Part 2 codestreams

def rnd(v):
    """Rounding half away from zero, as jpx.zig rounds."""
    return int(math.floor(v + 0.5)) if v >= 0 else -int(math.floor(-v + 0.5))


def centred(planes, bits):
    return [[[v - (1 << (bits - 1)) for v in row] for row in p] for p in planes]


def shifted(model, bits, off=None):
    """Model samples (jpx.zig's before the DC level shift) as unsigned
    samples of `bits`."""
    top = (1 << bits) - 1
    off = 1 << (bits - 1) if off is None else off
    return [[[min(top, max(0, rnd(v + off))) for v in row] for row in p] for p in model]


def to16(planes, bits):
    """Samples deeper than 16 bits as jpx.zig returns them."""
    return [[[min(0xFFFF, (v + (1 << (bits - 17))) >> (bits - 16)) for v in row] for row in p] for p in planes]


def per_pixel(planes, fn):
    """Planes from fn(list of the samples at a position)."""
    h, w = len(planes[0]), len(planes[0][0])
    out = None
    for y in range(h):
        for x in range(w):
            v = fn([p[y][x] for p in planes])
            if out is None:
                out = [[[0] * w for _ in range(h)] for _ in v]
            for i, e in enumerate(v):
                out[i][y][x] = e
    return out


def solve3(m, v):
    """x with m x = v for a 3 × 3 matrix (rows of m)."""
    (a, b, c), (d, e, f), (g, h, i) = m
    det = a * (e * i - f * h) - b * (d * i - f * g) + c * (d * h - e * g)
    inv = [[(e * i - f * h), -(b * i - c * h), (b * f - c * e)],
           [-(d * i - f * g), (a * i - c * g), -(a * f - c * d)],
           [(d * h - e * g), -(a * h - b * g), (a * e - b * d)]]
    return [sum(inv[r][k] * v[k] for k in range(3)) / det for r in range(3)]


def f32(v):
    return struct.unpack(">f", struct.pack(">f", v))[0]


def make_part2():
    """JPEG 2000 Part 2 codestreams from j2kenc.py, which no other
    available encoder writes, and one from OpenJPH (a 32-bit float picture
    with an NLT marker segment). name -> (codestream, [(reduce, planes,
    bits, exact)]): lossless ones decode to their source; lossy ones to
    j2kenc.py's model of jpx.zig's dequantisation and inverse transforms."""
    E = j2kenc
    W, H = 23, 19
    g = grey(W, H)
    p = rgb(W, H)
    gc = centred(g, 8)
    out = {}

    def lossless(name, res, planes, bits=8, reduce=None):
        out[name] = (res[0], [(0, planes, bits, True)] + (reduce or []))

    def lossy(name, res, planes, bits=8):
        out[name] = (res[0], [(0, planes, bits, False)])

    # Wavelet kernels from ATK marker segments, arbitrary decompositions
    # (DFS, and ADS in a tile-part header) and code-block anchor points.
    seg, k = E.atk(2, [{"coefs": [1], "eps": 2, "beta": 2}, {"coefs": [-9, 1], "eps": 4, "beta": 7}], True)
    cs, m, red = E.encode_p2(gc, [8], 3, kernel=k, transform=2, main_extra=[seg], dfs_d=[1, 2, 3], zxy=(1, 1),
                             origin=(3, 5), cblk=0, reduce=(1,))
    lossless("p2_atk", (cs,), g, reduce=[(1, shifted(red[1], 8), 8, True)])
    seg, k = E.atk(3, [{"coefs": [-1, -1], "off": -1, "eps": 1, "beta": 1}, {"coefs": [1, 2], "off": -1, "eps": 3, "beta": 4}],
                   True, minit=1, ws=False, ext_ws=False)
    lossless("p2_atk_arb", E.encode_p2(gc, [8], 2, kernel=k, transform=3, main_extra=[seg], ads_td=([2, 1], [1, 2, 3, 0, 1]),
                                       cblk=0x40), g)
    s97 = [{"coefs": [c]} for c in (0.443506852043971, 0.882911075530934, -0.052980118572961, -1.586134342059924)]
    seg, k = E.atk(4, s97, False, k=1.230174104914001, typ=2)
    res = E.encode_p2(gc, [8], 4, kernel=k, transform=4, main_extra=[seg], dfs_d=[3, 2], cblk=0x40)
    lossy("p2_atk_irr", res, shifted(res[1], 8))
    seg, k = E.atk(5, [{"coefs": [0.25, 0.25], "off": 0}, {"coefs": [-0.5, -0.5], "off": 0}], False, k=1.1, ws=False,
                   ext_ws=False, typ=3)
    res = E.encode_p2(gc, [8], 3, kernel=k, transform=5, main_extra=[seg], dfs_d=[1, 3], ads_td=([2], [2, 3, 1]),
                      zxy=(0, 1), origin=(0, 2), cblk=0)
    lossy("p2_arb_irr", res, shifted(res[1], 8))
    # Single sample overlap, within tiles and across them.
    lossless("p2_sso", E.encode_p2(gc, [8], 3, sso=(2, 3), cblk=0), g)
    lossless("p2_tsso", E.encode_p2(gc, [8], 2, sso=(1, 2), tsso=(0, 1), tile=(12, 8), cblk=0x40), g)
    res = E.encode_p2(gc, [8], 3, sso=(3, 2), tsso=(1, 0), tile=(12, 8), kernel=E.K97, cblk=0)
    lossy("p2_sso_irr", res, shifted(res[1], 8))
    # Quantisation: deadzones, trellis coding (with every bit-plane, and
    # approximated for HT code-blocks), visual masking, precinct steps
    # (QPD with the wider SOT of the PQ capability).
    for name, kw in (("p2_vsq", dict(steps=-2, vsq=9000, cblk=0)),
                     ("p2_tcq", dict(steps=-1, tcq=True, cblk=0)),
                     ("p2_tcq_ht", dict(steps=-1, tcq=True, cblk=0x40)),
                     ("p2_vms", dict(steps=0, vms=(1, True, 2, 3, 0.75, 0.5), cblk=0)),
                     ("p2_vms_ht", dict(steps=0, vms=(2, False, 1, 9, 0.6, 0.3), cblk=0x40)),
                     ("p2_qpd", dict(steps=3, qpd=2, cblk=0, sot12=True))):
        res = E.encode_p2(gc, [8], 3, kernel=E.K97, **kw)
        lossy(name, res, shifted(res[1], 8))
    # Arbitrary regions of interest.
    lossless("p2_roi", E.encode_p2(gc, [8], 3, rois=[(3, False, 4, 3, 9, 7), (5, True, 15, 11, 6, 5)], cblk=0), g)
    # Block coder extensions (Annex P): selective arithmetic coding bypass
    # from the second and the fourth bit-plane, signalled by SXcod in COD
    # with Ccap2 in a CAP marker segment (Rsiz 11xx).
    cap2 = struct.pack(">BBHIH", 0xFF, 0x50, 8, 1 << (32 - 2), 0x8000)
    lossless("p2_fast1", E.encode_p2(centred(p, 8), [8] * 3, 3, cblk=1, sxcod=1, rsiz_bits=0x4000, main_extra=[cap2]), p)
    lossless("p2_fast3", E.encode_p2(gc, [8], 3, cblk=1, sxcod=3, rsiz_bits=0x4000, main_extra=[cap2]), g)
    res = E.encode_p2(gc, [8], 2, rois=[(4, True, 10, 8, 7, 6)], kernel=E.K97, cblk=0x40)
    lossy("p2_roi_irr", res, shifted(res[1], 8))
    # Deep and many components.
    d30 = grey(W, H, 30)
    lossless("p2_deep30", E.encode_p2(centred(d30, 30), [30], 3, guard=5, cblk=0), to16(d30, 30), 16)
    res = E.encode_p2(centred(grey(W, H, 38), 38), [38], 3, kernel=E.K97, steps=-10, cblk=0x40)
    lossy("p2_deep38", res, to16(shifted(res[1], 38), 38), 16)
    many = [[[(v + 13 * i) % 256 for v in row] for row in grey(9, 7, 8, k=i % 3)[0]] for i in range(70)]
    lossless("p2_many", E.encode_p2(centred(many, 8), [8] * 70, 1, cblk=0x40), many)

    # Multiple component transforms (Annex J): reversible and irreversible
    # decorrelation and dependency, wavelet-based, two stages, and three
    # outputs from two components; with DC offsets; non-linearities (Annex
    # K).
    pc = centred(p, 8)
    T = [0, 1, 1, -1, 1, 2, 1, 1, 1, 1, 0, -1]
    off = [3, -5, 7]
    C = per_pixel(pc, lambda w: E.rev_decorrelation_fwd([w[i] - off[i] for i in range(3)], T, 3))
    extra = [E.mct(1, 1, T, typ=0), E.mct(2, 2, off, typ=1),
             E.mcc(1, [{"kind": 1, "inputs": [0, 1, 2], "outputs": [0, 1, 2], "matrix": 1, "offset": 2, "reversible": True}]),
             E.mco([1]), E.cbd([(8, False)] * 3)]
    lossless("p2_mct", E.encode_p2(C, [11] * 3, 3, mct=2, main_extra=extra, rsiz_bits=0x100, cblk=0), p)
    Ti = [1.0, 0.0, 1.402, 1.0, -0.344136, -0.714136, 1.0, 1.772, 0.0]
    offi = [0.5, -1.25, 2.0]
    Tm = [Ti[0:3], Ti[3:6], Ti[6:9]]
    C = per_pixel(pc, lambda w: solve3(Tm, [w[i] - offi[i] for i in range(3)]))
    extra = [E.mct(1, 1, Ti, typ=2), E.mct(2, 2, offi, typ=3),
             E.mcc(1, [{"kind": 1, "inputs": [0, 1, 2], "outputs": [0, 1, 2], "matrix": 1, "offset": 2}]), E.mco([1])]
    res = E.encode_p2(C, [8] * 3, 3, kernel=E.K97, mct=2, main_extra=extra, rsiz_bits=0x100, cblk=0x40)
    T32 = [f32(v) for v in Ti]
    ref = per_pixel(res[1], lambda c: [sum(T32[i * 3 + j] * c[j] for j in range(3)) + offi[i] for i in range(3)])
    lossy("p2_mct_irr", res, shifted(ref, 8))
    Td = [4, 4, 2, 2, 4]
    offd = [1, 2, -3]
    C = per_pixel(pc, lambda w: E.rev_dependency_fwd(w, Td, offd))
    extra = [E.mct(3, 0, Td, typ=1), E.mct(4, 2, offd, typ=0),
             E.mcc(2, [{"kind": 0, "inputs": [0, 1, 2], "outputs": [0, 1, 2], "matrix": 3, "offset": 4, "reversible": True}]),
             E.mco([2]), E.cbd([(8, False)] * 3)]
    lossless("p2_dep", E.encode_p2(C, [10] * 3, 2, mct=2, main_extra=extra, rsiz_bits=0x100, cblk=0x40), p)
    Tdi = [0.75, -0.5, 0.25]
    C = per_pixel(pc, lambda w: E.irr_dependency_fwd(w, Tdi, [0, 0, 0]))
    extra = [E.mct(3, 0, Tdi, typ=3), E.mcc(2, [{"kind": 0, "inputs": [0, 1, 2], "outputs": [0, 1, 2], "matrix": 3}]),
             E.mco([2]), E.cbd([(8, False)] * 3)]
    res = E.encode_p2(C, [9] * 3, 2, kernel=E.K97, mct=2, main_extra=extra, rsiz_bits=0x100, cblk=0)
    lossy("p2_dep_irr", res, shifted(per_pixel(res[1], lambda c: E.irr_dependency_inv(c, Tdi, [0, 0, 0])), 8))
    # Five components: the RGB picture and two more planes.
    five = p + [grey(W, H, 8, k=0)[0], [[(x * 11 + y * 7) % 256 for x in range(W)] for y in range(H)]]
    C = per_pixel(centred(five, 8), lambda w: E.wavelet_mct_fwd(w, E.K53, 2, 1))
    extra = [E.mcc(3, [{"kind": 3, "inputs": list(range(5)), "outputs": list(range(5)), "matrix": 1, "levels": 2, "origin": 1}]),
             E.mco([3]), E.cbd([(8, False)] * 5)]
    lossless("p2_wmct", E.encode_p2(C, [10] * 5, 2, mct=4, main_extra=extra, rsiz_bits=0x100, cblk=0x40), five)
    seg, k = E.atk(2, [{"coefs": [0.25]}, {"coefs": [-0.5]}], False, k=1.0, typ=3)
    Tw = [0.5, 0.25, 0.0, 0.0, 1.0, 0.5, 0.25, 0.0, 1.0]
    Twm = [Tw[0:3], Tw[3:6], Tw[6:9]]
    C = per_pixel(centred(five[:4], 8), lambda w: E.wavelet_mct_fwd(solve3(Twm, w[:3]) + [w[3]], k, 1, 0))
    extra = [seg, E.mcc(1, [{"kind": 3, "inputs": [0, 1, 2, 3], "outputs": [0, 1, 2, 3], "matrix": 2, "levels": 1}]),
             E.mct(5, 1, Tw, typ=3),
             E.mcc(2, [{"kind": 1, "inputs": [0, 1, 2], "outputs": [0, 1, 2], "matrix": 5}, {"kind": 1, "inputs": [3], "outputs": [3]}]),
             E.mco([1, 2]), E.cbd([(8, False)] * 4)]
    res = E.encode_p2(C, [9] * 4, 2, kernel=E.K97, mct=6, main_extra=extra, rsiz_bits=0x140, cblk=0)

    def two_stages(c):
        w = E.wavelet_mct_inv(c, k, 1, 0)
        return [sum(Tw[i * 3 + j] * w[j] for j in range(3)) for i in range(3)] + [w[3]]
    lossy("p2_mct2", res, shifted(per_pixel(res[1], two_stages), 8))
    T32b = [1.0, 0.0, 0.0, 1.0, 0.5, 0.5]
    extra = [E.mct(1, 1, T32b, typ=3), E.mcc(1, [{"kind": 1, "inputs": [0, 1], "outputs": [0, 1, 2], "matrix": 1}]), E.mco([1]),
             E.cbd([(8, False)] * 3)]
    res = E.encode_p2(pc[:2], [8, 8], 2, mct=2, main_extra=extra, rsiz_bits=0x100, cblk=0x40)
    lossy("p2_cbd", res, shifted(per_pixel(res[1], lambda c: [c[0], c[1], 0.5 * c[0] + 0.5 * c[1]]), 8))
    # DC offsets, with Part 1's RCT and alone.
    dco_off = [100, -20, 50]
    C = j2kenc.rct([[[v - o for v in row] for row in q] for q, o in zip(p, dco_off)])
    lossless("p2_dco", E.encode_p2(C, [8] * 3, 3, mct=1, headroom=2, main_extra=[E.dco(dco_off, 1)], rsiz_bits=0x1, cblk=0x40), p)
    res = E.encode_p2([[[v - 127.25 for v in row] for row in g[0]]], [8], 3, kernel=E.K97, main_extra=[E.dco([127.25], 3)],
                      rsiz_bits=0x1, cblk=0)
    lossy("p2_dco_float", res, shifted(res[1], 8, 127.25))
    # Non-linearities: gamma and a look-up table on 10-bit samples, and
    # the binary complement of signed ones.
    q16 = lambda v: int(v) + round((v - int(v)) * 65535) / 65535.0
    prm = (2.2, 4.5, 0.081, 1.099, 0.099)
    e_, s_, t_, a_, b_ = [q16(v) for v in prm]

    def gamma_inv(yv):
        if yv > t_:
            return ((yv + b_) / a_) ** (1 / e_)
        if yv < -t_:
            return -((-yv + b_) / a_) ** (1 / e_)
        return yv / s_
    y10 = [[[max(0, min(1023, rnd((v / 255.0) ** 2 * 1023))) for v in row] for row in g[0]]]
    cs = E.encode_p2(centred(y10, 10), [10], 3, main_extra=[E.nlt(65535, (8, False), 1, E.nlt_gamma(*prm))],
                     rsiz_bits=0x200, cblk=0x40)[0]
    out["p2_nlt_gamma"] = (cs, [(0, [[[max(0, min(255, rnd(gamma_inv(v / 1023.0) * 255))) for v in row] for row in y10[0]]], 8, False)])
    pts = [int(4095 * (i / 16.0) ** 0.5) for i in range(17)]
    lut = [v / 4095.0 for v in pts]

    def lut_at(v):
        yn = min(1.0, max(0.0, v / 1023.0))
        k_ = min(15, max(0, int(math.floor(yn * 16))))
        return lut[k_] + (yn - k_ / 16.0) * 16 * (lut[k_ + 1] - lut[k_])
    cs = E.encode_p2(centred(y10, 10), [10], 3, main_extra=[E.nlt(0, (8, False), 2, E.nlt_lut(0.0, 1.0, 12, pts))],
                     rsiz_bits=0x200, cblk=0)[0]
    out["p2_nlt_lut"] = (cs, [(0, [[[max(0, min(255, rnd(lut_at(v) * 255))) for v in row] for row in y10[0]]], 8, False)])
    sg = [[v * 2 - 256 for v in row] for row in g[0]]
    coded = [[[(-v - 257 if v < 0 else v) for v in row] for row in sg]]
    lossless("p2_nlt_cmpl", E.encode_p2(coded, [9], 3, signed=True, main_extra=[E.nlt(0, (9, True), 3)], rsiz_bits=0x200,
                                        cblk=0x40), [[[v + 256 for v in row] for row in sg]], 9)
    # OpenJPH: a float picture coded losslessly as 32-bit signed integers
    # with the binary complement non-linearity.
    fl = [[math.sin(x * 0.7) * (y - 4) * 3.5 + (0.25 if (x + y) % 3 else -0.125) for x in range(13)] for y in range(9)]
    src = tmp("float.pfm")
    with open(src, "wb") as fh:
        fh.write(b"Pf\n13 9\n-1.0\n")
        for row in reversed(fl):
            fh.write(struct.pack("<13f", *row))
    run(["ojph_compress", "-i", src, "-o", tmp("float.j2c"), "-reversible", "true", "-num_decomps", "2"])
    with open(tmp("float.j2c"), "rb") as fh:
        cs = fh.read()
    bits32 = [[struct.unpack("<i", struct.pack("<f", v))[0] + (1 << 31) for v in row] for row in fl]
    lossless("p2_ojph_float", (cs,), to16([bits32], 32), 16)
    return out


# ------------------------------------------------------------ JPX files

def jpx_file(boxes, brand=b"jpx "):
    """A JPX file: signature, file type (JPX baseline compatible) and
    reader requirements boxes, then `boxes`."""
    compat = brand + b"jp2 " + (b"jpxb" if brand == b"jpx " else b"")
    rreq = box(b"rreq", bytes([1, 0x80, 0x80]) + struct.pack(">H", 2) + struct.pack(">HB", 1, 0x80) + struct.pack(">HB", 2, 0x80)
               + struct.pack(">H", 0))
    return box(b"jP  ", b"\r\n\x87\n") + box(b"ftyp", brand + struct.pack(">I", 0) + compat) + rreq + b"".join(boxes)


def ihdr_of(cs):
    x0, y0, x1, y1, comps = siz_info(cs)
    return box(b"ihdr", struct.pack(">IIHBBBB", y1 - y0, x1 - x0, len(comps), (comps[0][0] - 1) | (0x80 if comps[0][1] else 0), 7, 0, 0))


def colr_x(meth, prec, approx, data):
    return box(b"colr", bytes([meth, prec & 0xFF, approx]) + data)


def enum(cs_, ep=b""):
    return struct.pack(">I", cs_) + ep


def flst(frags):
    return box(b"flst", struct.pack(">H", len(frags)) + b"".join(struct.pack(">QIH", o, n, 0) for o, n in frags))


def scattered(prefix, data, pieces, then=b""):
    """The file `prefix` + Media Data boxes holding `data` in `pieces`
    fragments, stored last to first, + `then`: (file, fragment list)."""
    size = -(-len(data) // pieces)
    chunks = [data[i:i + size] for i in range(0, len(data), size)]
    out = bytearray(prefix)
    where = {}
    for i in reversed(range(len(chunks))):
        where[i] = len(out) + 8
        out += box(b"mdat", chunks[i])
    return bytes(out) + then, [(where[i], len(chunks[i])) for i in range(len(chunks))]


# Forward colour encodings for the colour space fixtures, written from the
# published definitions (cited at each). jpxcolour.zig inverts them; the
# references are the source pictures.

def mat(m, v):
    return [sum(m[i][k] * v[k] for k in range(3)) for i in range(3)]


def matmul(a, b):
    return [[sum(a[i][k] * b[k][j] for k in range(3)) for j in range(3)] for i in range(3)]


def inv3(m):
    (a, b, c), (d, e, f), (g, h, i) = m
    det = a * (e * i - f * h) - b * (d * i - f * g) + c * (d * h - e * g)
    return [[(e * i - f * h) / det, -(b * i - c * h) / det, (b * f - c * e) / det],
            [-(d * i - f * g) / det, (a * i - c * g) / det, -(a * f - c * d) / det],
            [(d * h - e * g) / det, -(a * h - b * g) / det, (a * e - b * d) / det]]


def odd(f, v):
    """f extended to negative values, odd symmetric."""
    return -f(-v) if v < 0 else f(v)


def srgb_eotf(v):
    """IEC 61966-2-1: encoded to linear."""
    return odd(lambda a: a / 12.92 if a <= 0.04045 else ((a + 0.055) / 1.055) ** 2.4, v)


def srgb_oetf(v):
    return odd(lambda a: 12.92 * a if a <= 0.0031308 else 1.055 * a ** (1 / 2.4) - 0.055, v)


A709, B709 = 1.099296826809442, 0.018053968510807


def bt709_oetf(v):
    """Rec. ITU-R BT.709 (BT.2020 at 12 bits), odd symmetric as xvYCC."""
    return odd(lambda a: 4.5 * a if a < B709 else A709 * a ** 0.45 - (A709 - 1), v)


def pq_oetf(v):
    """SMPTE ST 2084 inverse EOTF of linear light in units of 10000 cd/m²."""
    m1, m2, c1, c2, c3 = 2610 / 16384, 2523 / 4096 * 128, 3424 / 4096, 2413 / 4096 * 32, 2392 / 4096 * 32
    p = max(v, 0) ** m1
    return ((c1 + c2 * p) / (1 + c3 * p)) ** m2


def hlg_oetf(v):
    """ARIB STD-B67 (BT.2100 HLG) OETF of scene light 0-1."""
    a = 0.17883277
    b, c = 1 - 4 * a, 0.5 - a * math.log(4 * a)
    v = max(v, 0)
    return math.sqrt(3 * v) if v <= 1 / 12 else a * math.log(12 * v - b) + c


def xy_xyz(xy):
    x, y = xy
    return [x / y, 1.0, (1 - x - y) / y]


# H.273 Table 2 colour primaries (x, y of R, G, B, white).
D65_XY = (0.3127, 0.3290)
PRIMARIES = {
    1: ((0.64, 0.33), (0.30, 0.60), (0.15, 0.06), D65_XY),
    5: ((0.64, 0.33), (0.29, 0.60), (0.15, 0.06), D65_XY),
    9: ((0.708, 0.292), (0.170, 0.797), (0.131, 0.046), D65_XY),
    10: ((1, 0), (0, 1), (0, 0), (1 / 3, 1 / 3)),
    12: ((0.680, 0.320), (0.265, 0.690), (0.150, 0.060), D65_XY),
}


def rgb_to_xyz(code):
    p = PRIMARIES[code]
    cols = [xy_xyz(p[j]) for j in range(3)]
    m = [[cols[j][i] for j in range(3)] for i in range(3)]
    s = mat(inv3(m), xy_xyz(p[3]))
    return [[m[i][j] * s[j] for j in range(3)] for i in range(3)]


BRADFORD = [[0.8951, 0.2664, -0.1614], [-0.7502, 1.7135, 0.0367], [0.0389, -0.0685, 1.0296]]
D65 = [0.95047, 1.0, 1.08883]
D50 = [0.9642, 1.0, 0.8249]
SRGB_XYZ = [[0.4124564, 0.3575761, 0.1804375], [0.2126729, 0.7151522, 0.0721750], [0.0193339, 0.1191920, 0.9503041]]


def bradford(src, dst):
    """Bradford chromatic adaptation from white `src` to `dst`."""
    cs_, cd = mat(BRADFORD, src), mat(BRADFORD, dst)
    return matmul(inv3(BRADFORD), matmul([[cd[i] / cs_[i] if i == j else 0 for j in range(3)] for i in range(3)], BRADFORD))


def linear(c):
    """Linear sRGB of 8-bit sRGB samples."""
    return [srgb_eotf(v / 255.0) for v in c]


def xyz65(c):
    """CIE XYZ (D65, white Y = 1) of 8-bit sRGB samples."""
    return mat(SRGB_XYZ, linear(c))


def in_primaries(c, code):
    """Linear RGB in H.273 colour primaries `code` of 8-bit sRGB samples
    (all D65 but 10, CIE XYZ itself)."""
    return mat(inv3(rgb_to_xyz(code)), xyz65(c))


def clip(v, bits):
    return min((1 << bits) - 1, max(0, rnd(v)))


def ycc_of(e, kr, kb):
    """Y′, Cb, Cr of R′G′B′ (H.273 equations 45 to 47)."""
    r, g_, b = e
    y = kr * r + (1 - kr - kb) * g_ + kb * b
    return y, (b - y) / (2 * (1 - kb)), (r - y) / (2 * (1 - kr))


def ycc_codes(e, kr, kb, bits, full):
    """Y′CbCr samples of R′G′B′ at full or video range (H.273 30 to 38)."""
    return range_codes(ycc_of(e, kr, kb), bits, full)


def range_codes(yc, bits, full):
    y, cb, cr = yc
    if full:
        top, half = (1 << bits) - 1, 1 << (bits - 1)
        return [clip(top * y, bits), clip(top * cb + half, bits), clip(top * cr + half, bits)]
    s = 1 << (bits - 8) if bits >= 8 else 1 / (1 << (8 - bits))
    return [clip(s * (219 * y + 16), bits), clip(s * (224 * cb + 128), bits), clip(s * (224 * cr + 128), bits)]


def lab_of(xyz, white):
    """CIE 1976 L*a*b*."""
    f = [t ** (1 / 3) if t > 216 / 24389 else (24389 / 27 * t + 16) / 116 for t in (xyz[i] / white[i] for i in range(3))]
    return 116 * f[1] - 16, 500 * (f[0] - f[1]), 200 * (f[1] - f[2])


CAM_MB = BRADFORD
CAM_MB_INV = [[0.98699, -0.14705, 0.15996], [0.43231, 0.51836, 0.04929], [-0.00853, 0.04004, 0.96849]]
CAM_MH = [[0.38971, 0.68898, -0.07868], [-0.22981, 1.18340, 0.04641], [0, 0, 1]]


def cam97s(xyz):
    """CIECAM97s (CIE 131-1998) J, C and h of XYZ (white Y = 100) under
    the viewing conditions jpxcolour.zig assumes: D65 white, LA = 16
    cd/m², Yb = 20, average surround."""
    la, yb, f_, c_, fll, nc = 16.0, 20.0, 1.0, 0.69, 1.0, 1.0
    w = [95.047, 100.0, 108.883]
    k = 1 / (5 * la + 1)
    fl = 0.2 * k ** 4 * (5 * la) + 0.1 * (1 - k ** 4) ** 2 * (5 * la) ** (1 / 3)
    d = f_ - f_ / (1 + 2 * la ** 0.25 + la ** 2 / 300)
    rgbw = mat(CAM_MB, [v / w[1] for v in w])
    p = rgbw[2] ** 0.0834
    n = yb / w[1]
    z = 1 + fll * n ** 0.5
    nbb = 0.725 * (1 / n) ** 0.2

    def adapt(rgb, y):
        out = [(d / rgbw[0] + 1 - d) * rgb[0], (d / rgbw[1] + 1 - d) * rgb[1],
               math.copysign((d / rgbw[2] ** p + 1 - d) * abs(rgb[2]) ** p, rgb[2])]
        return mat(matmul(CAM_MH, CAM_MB_INV), [v * y for v in out])

    def post(x):
        t = (fl * abs(x) / 100) ** 0.73
        return math.copysign(40 * t / (t + 2), x) + 1

    aw_ = [post(v) for v in adapt(rgbw, w[1])]
    aw = nbb * (2 * aw_[0] + aw_[1] + aw_[2] / 20 - 2.05)
    if xyz[1] <= 0:
        return 0.0, 0.0, 0.0
    ra = [post(v) for v in adapt(mat(CAM_MB, [v / xyz[1] for v in xyz]), xyz[1])]
    a = ra[0] - 12 * ra[1] / 11 + ra[2] / 11
    b = (ra[0] + ra[1] - 2 * ra[2]) / 9
    h = math.degrees(math.atan2(b, a)) % 360
    hs, es = [20.14, 90.0, 164.25, 237.53, 380.14], [0.8, 0.7, 1.0, 1.2, 0.8]
    hh = h + 360 if h < 20.14 else h
    i = max(j for j in range(4) if hs[j] <= hh)
    e = es[i] + (es[i + 1] - es[i]) * (hh - hs[i]) / (hs[i + 1] - hs[i])
    a_ = nbb * (2 * ra[0] + ra[1] + ra[2] / 20 - 2.05)
    j_ = 100 * (a_ / aw) ** (c_ * z)
    s = 50 * math.hypot(a, b) * 100 * e * (10 / 13) * nc * nbb / (ra[0] + ra[1] + 1.05 * ra[2])
    c = 2.44 * s ** 0.69 * (j_ / 100) ** (0.67 * n) * (1.64 - 0.29 ** n)
    return j_, c, h


def make_jpx_files():
    """JPX files: fragmented codestreams, compositing layers, codestream
    and layer headers, cross-references, colour groups with precedences,
    opacity boxes, and the enumerated and parameterized colour spaces
    jpx.zig converts. name -> (file, [(reduce, planes, bits, exact)],
    expected space and alpha for jpx.zig's test)."""
    E = j2kenc
    W, H = 17, 13
    p = rgb(W, H)
    g = grey(W, H)
    out = {}
    rev = lambda planes, bits=8, **kw: E.encode_p2(centred(planes, bits), [bits] * len(planes), 2, rsiz_bits=0, **kw)[0]
    # A fragmented codestream with a precedence choice: the ICC profile
    # outranks sRGB, and a vendor colour, a reserved enumerated space and
    # a reserved H.273 matrix are skipped.
    cs = rev(p, cblk=0)
    hdr = box(b"jp2h", ihdr_of(cs) + colr_x(1, 0, 1, enum(16)) + colr_x(4, 9, 1, b"\0" * 16) +
              colr_x(1, 5, 1, enum(10)) + colr_x(5, 4, 1, struct.pack(">HHHB", 1, 13, 3, 0x80)) +
              colr_x(2, 3, 2, icc_profile()))
    head = jpx_file([hdr])
    # The fragment table goes before the data: its size is known.
    table_len = 8 + 8 + 2 + 3 * 14
    body, frags = scattered(head + b"\0" * table_len, cs, 3)
    data = head + box(b"ftbl", flst(frags)) + body[len(head) + table_len:]
    out["frag"] = (data, [(0, p, 8, True)], ("icc", "none"))
    # Two codestreams and two compositing layers with a composition box:
    # PDF renders the first layer only (ISO 32000-2 7.4.9, JPX baseline),
    # which has the first codestream (T.801 M.9.2.2) with its own header (a
    # palette), a colour group and an opacity box. The second layer, with
    # the second codestream, is not composited over it.
    idx = [[(x * 3 // 4 + y // 2) % 20 for x in range(W)] for y in range(H)]
    a = [[255 if (x + y) % 5 else 0 for x in range(W)] for y in range(H)]
    cs1 = rev([idx, a], cblk=0x40)
    pal = [((i * 37) % 256, (i * 91) % 256, 255 - i * 9) for i in range(20)]
    jpch0 = box(b"jpch", ihdr_of(cs1) + pclr(pal, [8, 8, 8]) + cmap([(0, 1, 0), (0, 1, 1), (0, 1, 2), (1, 0, 0)]))
    jpch1 = box(b"jpch", ihdr_of(cs))
    layer0 = box(b"jplh", box(b"cgrp", colr_x(1, 0, 1, enum(17)) + colr_x(1, 1, 1, enum(16))) + box(b"opct", b"\0") +
                 box(b"creg", struct.pack(">HHHBBBB", 1, 1, 0, 1, 1, 0, 0)))
    layer1 = box(b"jplh", box(b"cgrp", colr_x(1, 0, 1, enum(16))) + box(b"creg", struct.pack(">HHHBBBB", 1, 1, 1, 1, 1, 0, 0)))
    # Composition: both layers, the second over the first, then an
    # animation frame; options header (height, width, no loop) and one
    # instruction set (Ityp 1: offsets; Rept 0, Tick 0; XO, YO).
    comp = box(b"comp", box(b"copt", struct.pack(">IIB", H, W, 0)) +
               box(b"inst", struct.pack(">HHI", 1, 0, 0) + struct.pack(">II", 3, 2)))
    data = jpx_file([box(b"jp2h", ihdr_of(cs1) + colr_x(1, 0, 1, enum(17))), jpch0, jpch1, layer0, layer1, comp,
                     box(b"jp2c", cs1), box(b"jp2c", cs)])
    planes = [[[pal[v][c] for v in row] for row in idx] for c in range(3)] + [a]
    out["layer"] = (data, [(0, planes, 8, True)], ("srgb", "straight"))
    # A chroma key, and a premultiplied opacity channel through an Opacity
    # box; header boxes through cross-references.
    keyed = [[list(row) for row in q] for q in p]
    for y in range(H):
        for x in range(W):
            if (x // 3 + y // 3) % 4 == 0:
                for c, v in enumerate((10, 200, 30)):
                    keyed[c][y][x] = v
    cs = rev(keyed, cblk=0)
    layer = box(b"jplh", box(b"opct", bytes([2, 3, 10, 200, 30])))
    alpha = [[0 if (x // 3 + y // 3) % 4 == 0 else 255 for x in range(W)] for y in range(H)]
    out["key"] = (jpx_file([box(b"jp2h", ihdr_of(cs) + colr_x(1, 0, 1, enum(16))), layer, box(b"jp2c", cs)]),
                  [(0, keyed + [alpha], 8, True)], ("srgb", "straight"))
    # Cross-references: the colour group (an ICC profile in two fragments)
    # and the palette are stored elsewhere in the file.
    cs = rev([idx], cblk=0)
    pal_box = pclr(pal, [8, 8, 8])
    cgrp_body = colr_x(2, 0, 1, icc_profile())
    head = jpx_file([])
    store = box(b"free", pal_box[8:] + cgrp_body)
    base = len(head) + 8
    pal_frag = [(base, len(pal_box) - 8)]
    half = len(cgrp_body) // 2
    cg_frags = [(base + len(pal_box) - 8, half), (base + len(pal_box) - 8 + half, len(cgrp_body) - half)]
    cref = lambda typ, frags: box(b"cref", typ + flst(frags))
    data = head + store + box(b"jp2h", ihdr_of(cs) + colr_x(1, 0, 1, enum(17))) + \
        box(b"jpch", cref(b"pclr", pal_frag) + cmap([(0, 1, 0), (0, 1, 1), (0, 1, 2)])) + \
        box(b"jplh", cref(b"cgrp", cg_frags)) + box(b"jp2c", cs)
    out["cref"] = (data, [(0, [[[pal[v][c] for v in row] for row in idx] for c in range(3)], 8, True)], ("icc", "none"))

    # Colour spaces: each picture is the sRGB source `p` (or grey `g`)
    # encoded by the colour space's definition, and the reference is the
    # source itself, at the precision of the decoded image. The tolerance
    # (largest and mean difference) allows for the quantisation of the
    # encoding, which the sRGB transfer magnifies where a channel is near
    # 0 and the others bright (cyan at the left), and for colours that
    # quantise just outside sRGB, which jpx.zig maps to the nearest sRGB
    # colour (CIELAB) rather than clipping.
    def scaled(planes, bits):
        top = (1 << bits) - 1
        return [[[rnd(v * top / 255) for v in row] for row in q] for q in planes]

    def space_file(name, planes, ref, space, tol, methdat, bits=8, meth=1, brand=b"jpx "):
        cs_ = E.encode_p2(centred(planes, bits), [bits] * len(planes), 1, rsiz_bits=0, cblk=0x40 if brand == b"jph " else 0)[0]
        f = jpx_file([box(b"jp2h", ihdr_of(cs_) + colr_x(meth, 0, 1, methdat)), box(b"jp2c", cs_)], brand)
        out[name] = (f, [(0, ref, bits, tol is None, tol)], (space, "none"))

    def h273(prim, tc, mc, full):
        return struct.pack(">HHHB", prim, tc, mc, 0x80 if full else 0)

    srgb_e = lambda c: [v / 255.0 for v in c]
    # YCbCr: of sRGB's R′G′B′ (YCbCr(2) and (3)), or of BT.709's transfer in
    # BT.709 or EBU primaries (YCbCr(1), YPbPr).
    for name, enumcs, kr, kb, full, prims, tol in (("ycc601", 3, 0.299, 0.114, True, None, (2, 0.5)),
                                                   ("ycc601v", 4, 0.299, 0.114, False, None, (2, 0.6)),
                                                   ("ycc1", 1, 0.299, 0.114, False, 1, (3, 0.6)),
                                                   ("ypbpr709", 22, 0.2126, 0.0722, False, 1, (3, 0.6)),
                                                   ("ypbpr50", 23, 0.299, 0.114, False, 5, (4, 0.6))):
        def codes(c, kr=kr, kb=kb, full=full, prims=prims):
            e = srgb_e(c) if prims is None else [bt709_oetf(v) for v in in_primaries(c, prims)]
            return ycc_codes(e, kr, kb, 8, full)
        space_file(name, per_pixel(p, codes), p, "srgb", tol, enum(enumcs))
    space_file("cicp709", per_pixel(p, lambda c: ycc_codes(srgb_e(c), 0.2126, 0.0722, 8, False)), p, "srgb", (2, 0.6),
               h273(1, 13, 1, False), meth=5, brand=b"jph ")
    space_file("cmy", [[[255 - v for v in row] for row in q] for q in p], p, "srgb", None, enum(11))
    space_file("bilevel", [[[1 if v > 127 else 0 for v in row] for row in g[0]]], [[[0 if v > 127 else 1 for v in row] for row in g[0]]],
               "gray", None, enum(0), bits=1)

    # YCCK (T.801 Table M.25): CMYK with all the grey in K (C = 1 - R - K,
    # which PDF's DeviceCMYK to DeviceRGB rule, R = 1 - min(1, C + K),
    # inverts), its inverted CMY through YCbCr(2), K unchanged; the
    # reference is the CMYK.
    def to_cmyk(c):
        cmy = [1 - v / 255.0 for v in c]
        k = min(cmy)
        return [clip(255 * (v - k), 8) for v in cmy] + [clip(255 * k, 8)]
    cmyk = per_pixel(p, to_cmyk)
    space_file("ycck", per_pixel(cmyk, lambda q: ycc_codes([1 - v / 255.0 for v in q[:3]], 0.299, 0.114, 8, True) + [q[3]]),
               cmyk, "cmyk", (2, 0.5), enum(13))

    # PhotoYCC (Kodak Photo CD): BT.709 R′G′B′, Y = 255/1.402·Y′,
    # C1 = 111.40·(B′ − Y′) + 156, C2 = 135.64·(R′ − Y′) + 137.
    def photo(c):
        r, g_, b = [bt709_oetf(v) for v in linear(c)]
        y = 0.299 * r + 0.587 * g_ + 0.114 * b
        return [clip(255 / 1.402 * y, 8), clip(111.40 * (b - y) + 156, 8), clip(135.64 * (r - y) + 137, 8)]
    space_file("photoycc", per_pixel(p, photo), p, "srgb", (3, 0.8), enum(9))

    # CIELab (M.11.7.4.1): the defaults (D50, ranges 100, 170, 200, offsets
    # 0, 128, 96); EP ranges 100, 255, 255 under D65; 12 bits under a
    # colour temperature of 5000 K (CIE daylight).
    def lab_codes(c, white, rng, off, bits):
        lab = lab_of(mat(bradford(D65, white), xyz65(c)), white)
        top = (1 << bits) - 1
        return [clip(top * lab[i] / rng[i] + off[i], bits) for i in range(3)]

    def lab_ref(c, white, rng, off, bits):
        """The source colour, or where the ranges cannot hold it (the
        defaults stop at b* = −75, short of sRGB blue), the colour of the
        clipped samples (in sRGB: CIE 1976 inverse, Bradford to D65)."""
        top = (1 << bits) - 1
        lab = lab_of(mat(bradford(D65, white), xyz65(c)), white)
        if all(0 <= top * lab[i] / rng[i] + off[i] <= top for i in range(3)):
            return c
        lab = [(v - off[i]) * rng[i] / top for i, v in enumerate(lab_codes(c, white, rng, off, bits))]
        fy = (lab[0] + 16) / 116
        f = [fy + lab[1] / 500, fy, fy - lab[2] / 200]
        xyz = [white[i] * (t ** 3 if t > 6 / 29 else 3 * (6 / 29) ** 2 * (t - 4 / 29)) for i, t in enumerate(f)]
        lin = mat(inv3(SRGB_XYZ), mat(bradford(white, D65), xyz))
        return [clip(255 * srgb_oetf(min(1.0, max(0.0, v))), 8) for v in lin]
    space_file("lab", per_pixel(p, lambda c: lab_codes(c, D50, (100, 170, 200), (0, 128, 96), 8)),
               per_pixel(p, lambda c: lab_ref(c, D50, (100, 170, 200), (0, 128, 96), 8)), "srgb", (20, 1), enum(14))
    ep = struct.pack(">7I", 100, 0, 255, 128, 255, 128, 0x00443635)
    space_file("lab_ep", per_pixel(p, lambda c: lab_codes(c, D65, (100, 255, 255), (0, 128, 128), 8)), p, "srgb", (20, 1), enum(14, ep))
    t = 5000.0
    xd = -4.6070e9 / t ** 3 + 2.9678e6 / t ** 2 + 0.09911e3 / t + 0.244063
    ct = xy_xyz((xd, -3 * xd * xd + 2.870 * xd - 0.275))
    ep = struct.pack(">6I", 100, 0, 200, 2048, 200, 2048) + b"CT" + struct.pack(">H", 5000)
    space_file("lab_ct", per_pixel(p, lambda c: lab_codes(c, ct, (100, 200, 200), (0, 2048, 2048), 12)), scaled(p, 12), "srgb",
               (20, 1.5), enum(14, ep), bits=12)

    # CIEJab (M.11.7.4.2), the defaults (ranges 100, 255, 255; offsets 0,
    # 128, 128): J, a = C·cos h and b = C·sin h of CIECAM97s.
    def jab_codes(c):
        j_, ch, h = cam97s([100 * v for v in xyz65(c)])
        hr = math.radians(h)
        return [clip(255 * j_ / 100, 8), clip(ch * math.cos(hr) + 128, 8), clip(ch * math.sin(hr) + 128, 8)]
    space_file("jab", per_pixel(p, jab_codes), p, "srgb", (20, 1), enum(19))

    # ROMM-RGB (ISO 22028-2): XYZ under D50 through the standard's matrix,
    # gamma 1.8 with a linear segment below 1/512.
    romm_xyz = [[0.7977, 0.1352, 0.0313], [0.2880, 0.7119, 0.0001], [0.0, 0.0, 0.8249]]

    def romm(c):
        lin = mat(inv3(romm_xyz), mat(bradford(D65, D50), xyz65(c)))
        return [clip(255 * (16 * v if v < 1 / 512 else max(v, 0) ** (1 / 1.8)), 8) for v in lin]
    space_file("romm", per_pixel(p, romm), p, "srgb", (20, 1), enum(21))

    # e-sRGB (PIMA 7667): 255·2^(n−9)·R′ + 2^(n−2) + 2^(n−3) at 10 bits;
    # e-sYCC (Annex B): Y′ = 0.299R′ + 0.587G′ + 0.114B′,
    # Cb′ = (B′ − Y′)/3.544, Cr′ = (R′ − Y′)/2.804, (2^m − 1)·x + 2^(m−1).
    space_file("esrgb", per_pixel(p, lambda c: [2 * v + 384 for v in c]), scaled(p, 10), "srgb", None, enum(20), bits=10)

    def esycc(c):
        r, g_, b = srgb_e(c)
        y = 0.299 * r + 0.587 * g_ + 0.114 * b
        return [clip(255 * y, 8), clip(255 * (b - y) / 3.544 + 128, 8), clip(255 * (r - y) / 2.804 + 128, 8)]
    space_file("esycc", per_pixel(p, esycc), p, "srgb", (3, 0.8), enum(24))
    # scRGB (IEC 61966-2-2): 8192·x + 4096 at 16 bits, linear; scRGB grey,
    # the non-linear 1280·x′ + 1024 at 12 bits.
    space_file("scrgb", per_pixel(p, lambda c: [clip(8192 * v + 4096, 16) for v in linear(c)]), scaled(p, 16), "srgb", (300, 60),
               enum(25), bits=16)
    space_file("scrgb_grey", [[[rnd(1280 * v / 255 + 1024) for v in row] for row in g[0]]], scaled(g, 12), "gray", (2, 0.6),
               enum(26), bits=12)

    # Parameterized colour spaces (H.273).
    space_file("h273_gbr", [p[1], p[2], p[0]], p, "srgb", None, h273(1, 13, 0, True), meth=5)

    def ycgco(c):
        r, g_, b = c
        return [clip(0.5 * g_ + 0.25 * (r + b), 8), clip(0.5 * g_ - 0.25 * (r + b) + 128, 8), clip(0.5 * (r - b) + 128, 8)]
    space_file("h273_ycgco", per_pixel(p, ycgco), p, "srgb", (2, 0.6), h273(1, 13, 8, True), meth=5)

    def ycgco_re(c):
        r, g_, b = c
        co = r - b + 512
        t_ = b + ((co - 512) >> 1)
        cg = g_ - t_ + 512
        return [t_ + ((cg - 512) >> 1), cg, co]
    space_file("h273_ycgco_re", per_pixel(p, ycgco_re), scaled(p, 10), "srgb", None, h273(1, 13, 16, True), meth=5, bits=10)
    kr20, kb20 = 0.2627, 0.0593

    def cl2020(c):
        r, g_, b = in_primaries(c, 9)
        y = bt709_oetf(kr20 * r + (1 - kr20 - kb20) * g_ + kb20 * b)
        nb, pb, nr, pr = bt709_oetf(1 - kb20), 1 - bt709_oetf(kb20), bt709_oetf(1 - kr20), 1 - bt709_oetf(kr20)
        db, dr = bt709_oetf(b) - y, bt709_oetf(r) - y
        return range_codes((y, db / (2 * (nb if db <= 0 else pb)), dr / (2 * (nr if dr <= 0 else pr))), 10, False)
    space_file("h273_cl", per_pixel(p, cl2020), scaled(p, 10), "srgb", (24, 1.5), h273(9, 14, 10, False), meth=5, bits=10)
    nits = 203.0 / 10000

    def lms_codes(c, to_lms, from_lms):
        lms = mat(to_lms, [v * nits for v in in_primaries(c, 9)])
        e = mat(from_lms, [pq_oetf(v) for v in lms])
        return range_codes(e, 12, True)
    ictcp_lms = [[1688 / 4096, 2146 / 4096, 262 / 4096], [683 / 4096, 2951 / 4096, 462 / 4096], [99 / 4096, 309 / 4096, 3688 / 4096]]
    ictcp = [[0.5, 0.5, 0], [6610 / 4096, -13613 / 4096, 7003 / 4096], [17933 / 4096, -17390 / 4096, -543 / 4096]]
    space_file("h273_ictcp", per_pixel(p, lambda c: lms_codes(c, ictcp_lms, ictcp)), scaled(p, 12), "srgb", (48, 2),
               h273(9, 16, 14, True), meth=5, bits=12)
    ipt_lms = [[1747 / 4096, 2169 / 4096, 180 / 4096], [673 / 4096, 3029 / 4096, 394 / 4096], [50 / 4096, 207 / 4096, 3839 / 4096]]
    ipt = [[1638 / 4096, 1638 / 4096, 820 / 4096], [18248 / 4096, -19870 / 4096, 1622 / 4096], [3300 / 4096, 1463 / 4096, -4763 / 4096]]
    space_file("h273_ipt", per_pixel(p, lambda c: lms_codes(c, ipt_lms, ipt)), scaled(p, 12), "srgb", (40, 2),
               h273(9, 16, 15, True), meth=5, bits=12)

    def hlg(c):
        # BT.2100: display light (203 cd/m² white) through the inverse OOTF
        # of a 1000 cd/m² display (gamma 1.2) to scene light, then the OETF.
        fd = [203 * v for v in in_primaries(c, 9)]
        yd = kr20 * fd[0] + (1 - kr20 - kb20) * fd[1] + kb20 * fd[2]
        k = 0 if yd <= 0 else 1 / (1000 * (yd / 1000) ** (0.2 / 1.2))
        return ycc_codes([hlg_oetf(v * k) for v in fd], kr20, kb20, 10, False)
    space_file("h273_hlg", per_pixel(p, hlg), scaled(p, 10), "srgb", (28, 1.5), h273(9, 18, 9, False), meth=5, bits=10)
    space_file("h273_p3", per_pixel(p, lambda c: ycc_codes([srgb_oetf(v) for v in in_primaries(c, 12)], 0.2126, 0.0722, 8, True)),
               p, "srgb", (12, 0.8), h273(12, 13, 1, True), meth=5)

    def ydzdx(c):
        x, y, z = [pq_oetf(v * nits) for v in xyz65(c)]
        return range_codes((y, (0.986566 * z - y) / 2, (x - 0.991902 * y) / 2), 12, True)
    space_file("h273_ydzdx", per_pixel(p, ydzdx), scaled(p, 12), "srgb", (200, 6), h273(10, 16, 11, True), meth=5, bits=12)
    space_file("h273_grey", [[[clip(255 * bt709_oetf(srgb_eotf(v / 255)), 8) for v in row] for row in g[0]]], g, "gray", (2, 0.6),
               h273(1, 1, 2, True), meth=5)
    return out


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
            if f.endswith((".j2k", ".jp2", ".jpx", ".pam", ".txt")):
                os.remove(os.path.join(OUT, f))
        cs = make_codestreams()
        refs = []

        def save(file, reduce, ref, exact, tol=None):
            """Exact references go in references.txt as SHA-256 sums of the
            decoded samples; irreversible ones need a tolerance, so the
            samples are stored (file.pam, or file.rN.pam when reduced).
            `tol`: the largest and mean difference allowed, when not the
            default."""
            digest = hashlib.sha256(ref_bytes(ref)).hexdigest()
            if not exact:
                write_pam(os.path.join(OUT, file + (".r%d" % reduce if reduce else "") + ".pam"), ref)
                digest = "-"
            line = "%-14s %d %3d %3d %d %2d %s" % (file, reduce, ref[0], ref[1], ref[2], ref[3], digest)
            if tol == "inner":
                line += " inner"
            elif tol is not None:
                line += " max=%d mean=%g" % tol
            refs.append(line)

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
            # opj_decompress clips sYCC colours outside sRGB, which jpx.zig
            # maps to the nearest sRGB colour.
            save(name + ".jp2", 0, jp2_reference(name, data, kind, inner), kind != "opj" and not irreversible(inner),
                 "inner" if name == "sycc" else None)
        for name, (data, checks) in sorted(make_part2().items()):
            with open(os.path.join(OUT, name + ".j2k"), "wb") as fh:
                fh.write(data)
            for reduce, planes, bits, exact in checks:
                save(name + ".j2k", reduce, planes_ref(planes, bits), exact)
        for name, (data, checks, _) in sorted(make_jpx_files().items()):
            with open(os.path.join(OUT, name + ".jpx"), "wb") as fh:
                fh.write(data)
            for check in checks:
                reduce, planes, bits, exact = check[:4]
                save(name + ".jpx", reduce, planes_ref(planes, bits), exact, check[4] if len(check) > 4 else None)
        with open(os.path.join(OUT, "references.txt"), "w") as fh:
            fh.write("# Written by scripts/make_jpx_fixtures.py. The decoding of each file,\n"
                     "# reduced by some resolution levels: width, height, channels, bits per\n"
                     "# sample and the SHA-256 of the samples (16-bit big-endian above 8 bits),\n"
                     "# or '-' for the irreversible ones, stored in FILE.pam or FILE.rN.pam,\n"
                     "# then the largest and mean difference allowed when not 2 and 0.1, or\n"
                     "# 'inner' to compare only pixels the reference does not clip.\n")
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
      5  a 600x400 image drawn at several sizes (reduced resolutions)
      6  HTJ2K: OpenJPH's lossless and lossy codestreams, 16-bit grey,
         tiles and precincts, and j2kenc.py's SigProp and MagRef passes
      7  what neither reference decodes: Part 2 codestreams (kernels and
         decompositions, single sample overlap, multiple component
         transforms, 38-bit samples, non-linearities) and JPX files
         (fragment tables, compositing layers, opacity boxes, a chroma
         key PDF ignores)
      8  JPX colour spaces, enumerated and parameterized (H.273): each
         tile should look like the sRGB source picture (YCCK as CMYK;
         grey ones in grey)"""
    sys.path.insert(0, RENDER)
    from pdfw import Doc, label
    doc = Doc()

    def page(title, blocks, cols=3, w=170, h=110, pitch=150, top=600):
        p = Page(doc, title)
        for i, b in enumerate(blocks):
            text, ref = b[0], b[1]
            p.block(i, text, ref, cols=cols, w=w, h=h, pitch=pitch, top=top, backdrop=len(b) > 2)
        p.finish()

    page("jpx.pdf 1/8: JPEG 2000 codestream features", [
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
    page("jpx.pdf 2/8: JP2 colour and PDF overrides", [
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

    page("jpx.pdf 3/8: 4:2:0 components and /SMaskInData (not in poppler)", [
        ("sYCC, 4:2:0", jpx_image(doc, fixture("sycc.jp2"))),
        ("RGB, 4:2:0 components", jpx_image(doc, fixture("sub420.j2k"))),
        ("opacity, /SMaskInData 1", jpx_image(doc, rgba, SMaskInData=1), True),
        ("premultiplied, /SMaskInData 2", jpx_image(doc, fixture("premul.jp2"), SMaskInData=2), True),
    ], cols=2, w=250, h=170, pitch=250, top=500)

    page("jpx.pdf 4/8: 12-bit palette, 5-bit samples, /Indexed (not in Ghostscript)", [
        ("palette, 12-bit grey", jpx_image(doc, fixture("palette12.jp2"))),
        ("5-bit RGB", jpx_image(doc, fixture("bits5.j2k"))),
        ("/Indexed over palette indices", jpx_image(doc, pal_cs, ["/Indexed", "/DeviceRGB", 63, lut])),
    ], cols=2, w=250, h=170, pitch=250, top=500)

    p = Page(doc, "jpx.pdf 5/8: a 600x400 image at reduced resolutions")
    big = encode("big", rgb(600, 400), 8, ["-n", "6", "-I", "-r", "100", "-b", "32,32"])
    ref = jpx_image(doc, jp2(big, [colr(16)]))
    p.content.append(label(36, 735, "540x360pt, 216x144pt, 108x72pt, 54x36pt and 27x18pt", 9))
    p.draw(ref, 36, 360, 540, 360)
    x = 36
    for w in (216, 108, 54, 27):
        p.draw(ref, x, 200, w, w * 2 / 3)
        x += w + 20
    p.finish()

    page("jpx.pdf 6/8: HTJ2K", [
        ("HT, 5/3, RGB (OpenJPH)", jpx_image(doc, fixture("ht_rev.j2k"))),
        ("HT, 9/7 (OpenJPH)", jpx_image(doc, fixture("ht_irr.j2k"))),
        ("HT, 16-bit grey", jpx_image(doc, fixture("ht_grey16.j2k"))),
        ("HT, tiles, precincts, PCRL", jpx_image(doc, fixture("ht_tiles.j2k"))),
        ("HT SigProp and MagRef passes", jpx_image(doc, fixture("ht_refine.j2k"))),
        ("HT, vertically causal", jpx_image(doc, fixture("ht_vsc.j2k"))),
    ])

    page("jpx.pdf 7/8: Part 2 and JPX files (no reference decodes them)", [
        ("ATK kernel, DFS, anchor points", jpx_image(doc, fixture("p2_atk.j2k"))),
        ("ATK 9/7, DFS", jpx_image(doc, fixture("p2_atk_irr.j2k"))),
        ("SSO and TSSO, 9/7", jpx_image(doc, fixture("p2_sso_irr.j2k"))),
        ("TCQ, HT code-blocks", jpx_image(doc, fixture("p2_tcq_ht.j2k"))),
        ("visual masking", jpx_image(doc, fixture("p2_vms.j2k"))),
        ("elliptic ROI, 9/7", jpx_image(doc, fixture("p2_roi_irr.j2k"))),
        ("bypass from bit-plane 2", jpx_image(doc, fixture("p2_fast1.j2k"))),
        ("38-bit samples", jpx_image(doc, fixture("p2_deep38.j2k"))),
        ("NLT gamma", jpx_image(doc, fixture("p2_nlt_gamma.j2k"))),
        ("MCT decorrelation, CBD", jpx_image(doc, fixture("p2_mct.j2k"))),
        ("MCT, irreversible", jpx_image(doc, fixture("p2_mct_irr.j2k"))),
        ("MCT dependency", jpx_image(doc, fixture("p2_dep.j2k"))),
        ("wavelet MCT, RGB + 2 more", jpx_image(doc, fixture("p2_wmct.j2k"))),
        ("DCO with RCT", jpx_image(doc, fixture("p2_dco.j2k"))),
        ("JPX fragment table, ICC", jpx_image(doc, fixture("frag.jpx"))),
        ("JPX layer: palette, opacity", jpx_image(doc, fixture("layer.jpx"), SMaskInData=1), True),
        ("chroma key, ignored in PDF", jpx_image(doc, fixture("key.jpx"), SMaskInData=1), True),
        ("cross-references", jpx_image(doc, fixture("cref.jpx"))),
    ], cols=4, w=125, h=95, pitch=112, top=640)

    page("jpx.pdf 8/8: JPX colour spaces (each like the sRGB source)", [
        ("YCbCr(2), full", jpx_image(doc, fixture("ycc601.jpx"))),
        ("YCbCr(3), video", jpx_image(doc, fixture("ycc601v.jpx"))),
        ("YCbCr(1), BT.709", jpx_image(doc, fixture("ycc1.jpx"))),
        ("YPbPr(1125/60)", jpx_image(doc, fixture("ypbpr709.jpx"))),
        ("YPbPr(1250/50)", jpx_image(doc, fixture("ypbpr50.jpx"))),
        ("CMY", jpx_image(doc, fixture("cmy.jpx"))),
        ("YCCK (to CMYK)", jpx_image(doc, fixture("ycck.jpx"))),
        ("PhotoYCC", jpx_image(doc, fixture("photoycc.jpx"))),
        ("CIELab, D50", jpx_image(doc, fixture("lab.jpx"))),
        ("CIELab, D65", jpx_image(doc, fixture("lab_ep.jpx"))),
        ("CIELab, 5000 K", jpx_image(doc, fixture("lab_ct.jpx"))),
        ("CIEJab (CIECAM97s)", jpx_image(doc, fixture("jab.jpx"))),
        ("ROMM-RGB", jpx_image(doc, fixture("romm.jpx"))),
        ("e-sRGB, 10-bit", jpx_image(doc, fixture("esrgb.jpx"))),
        ("e-sYCC", jpx_image(doc, fixture("esycc.jpx"))),
        ("scRGB, linear", jpx_image(doc, fixture("scrgb.jpx"))),
        ("scRGB grey, 12-bit", jpx_image(doc, fixture("scrgb_grey.jpx"))),
        ("H.273 BT.709 (JPH)", jpx_image(doc, fixture("cicp709.jpx"))),
        ("H.273 GBR", jpx_image(doc, fixture("h273_gbr.jpx"))),
        ("H.273 YCgCo", jpx_image(doc, fixture("h273_ycgco.jpx"))),
        ("H.273 YCgCo-Re", jpx_image(doc, fixture("h273_ycgco_re.jpx"))),
        ("H.273 BT.2020 CL", jpx_image(doc, fixture("h273_cl.jpx"))),
        ("H.273 ICtCp, PQ", jpx_image(doc, fixture("h273_ictcp.jpx"))),
        ("H.273 BT.2100 HLG", jpx_image(doc, fixture("h273_hlg.jpx"))),
        ("H.273 IPT-C2, PQ", jpx_image(doc, fixture("h273_ipt.jpx"))),
        ("H.273 Display P3", jpx_image(doc, fixture("h273_p3.jpx"))),
        ("H.273 XYZ, PQ", jpx_image(doc, fixture("h273_ydzdx.jpx"))),
        ("H.273 grey, BT.709", jpx_image(doc, fixture("h273_grey.jpx"))),
    ], cols=5, w=96, h=72, pitch=96, top=640)
    doc.write(os.path.join(RENDER, "jpx.pdf"))


if __name__ == "__main__":
    main()
