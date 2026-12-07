#!/usr/bin/env python3
"""Generate the image fixtures for the renderer: images.pdf and scan.pdf.

usage: make_images.py [OUTDIR]     (default: this directory)

images.pdf, one feature group per page, every block labelled:
  1  DeviceGray 1/2/4/8/16-bit, DeviceRGB 4/8/16-bit, DeviceCMYK, Indexed
     1/2/4/8-bit (RGB and CMYK base, hex string and stream lookup), /Decode
     arrays on grey, RGB, CMYK and Indexed images; odd widths pad rows
  2  filters: Flate with PNG predictors (None, Sub, Up, Average, Paeth,
     mixed rows; grey 4-bit and RGB 16-bit), TIFF predictor 2 (RGB 8-bit,
     grey 4-bit; not 16-bit, which poppler 26 decodes wrongly), LZW
     (EarlyChange 1 with 12-bit codes and a table reset, EarlyChange 0,
     with a PNG predictor), RunLength, ASCIIHex and ASCII85 alone and
     chained with Flate/RunLength
  3  DCTDecode (baseline 4:2:0 with and without restart markers, grey,
     progressive 4:4:4 and 4:2:0 with an odd size, Adobe YCCK/CMYK with
     /Decode [1 0 1 0 1 0 1 0]) and CCITTFaxDecode (G4, G4 with /BlackIs1,
     G3 1-D and 2-D (/K 4), both with /EndOfLine with and without
     /EncodedByteAlign, G4 as an image mask)
  4  masks over a checkerboard: stencil masks (/Decode [0 1] and [1 0],
     filled with a colour and with a shading pattern), colour-key /Mask
     arrays (RGB and Indexed), an explicit /Mask stream of a different size,
     /SMask (also smaller than the image, with /Matte, and on a JPEG), and
     inline images (BI/ID/EI with abbreviated keys and filters: AHx, A85+Fl,
     RL, Fl with a predictor, CCF, raw binary data containing "EI", /IM
     stencil, Indexed and a named colour space resource)
  5  scaling and transforms: a 4x3 image drawn 3 inches wide with
     /Interpolate false and true, a 1200x1200 image drawn 1 inch wide
     (large shapes plus a patch of 1-pixel stripes), rotated, skewed,
     mirrored and upside-down images
  6  JPXDecode (JP2 RGB with the colour space from the file; JP2 grey,
     lossy, with /ColorSpace) and JBIG2Decode (embedded stream: page
     information + immediate generic region segments, MMR coded; as an
     image and as a stencil mask). On their own page because pdftools draws
     these as grey boxes. (Raw J2K codestreams and JBIG2 end-of-page
     segments make gs or poppler warn, so neither is used.)

scan.pdf, a "scanned" letter document:
  1  a 2550x3300 (300 dpi) CCITT G4 page image of a text page (slightly
     rotated, with speckles and a dark scanner edge) under an invisible
     OCR text layer (Tr 3, Helvetica)
  2  the same page as a colour 100 dpi JPEG (4:2:0, quality 50) on tinted
     paper

How the data is made: every picture is computed here (no external input
except the JPEGs from tests/fixtures/images/jpeg/); the encoders for the
PNG/TIFF predictors, LZW, RunLength, ASCIIHex/85 and JBIG2 segments are
below. External tools turn some of it into codec data at build time, which
is deterministic for a given tool version:
  CCITT   an uncompressed bilevel TIFF (written here, MinIsWhite) is
          compressed by libtiff, `tiffcp -c g4|g3:1d|g3:2d[:fill] -r H`, and
          its single strip is extracted. libtiff writes an EOL before every
          G3 row (byte-aligned with :fill, hence /EncodedByteAlign), RTC or
          EOFB at the end, and with g3:2d a tag bit per row (a 1-D row every
          4th row at 200 dpi, hence /K 4).
  JBIG2   the G4 (T.6) strip doubles as the MMR data of a generic region
          (JBIG2 and MinIsWhite both code 1 = black).
  JPX     `opj_compress` (OpenJPEG) from a PPM/PGM written here.
  JPEG    `magick -quality Q -sampling-factor 2x2 [-interlace JPEG]` from a
          PPM written here (odd-size 4:2:0 images and the scan page).
  scan    the text page (labels drawn as Foxit Serif glyph outlines, BSD)
          is rasterised by Ghostscript (pbmraw at 300 dpi, pgmraw at 100).

Needs: fontTools (labels; see pdfw.py), Ghostscript, ImageMagick, libtiff
tools (tiffcp) and OpenJPEG (opj_compress). Temporary files go to a
temporary directory. Run with the fontTools venv, e.g.
  /path/to/venv/bin/python tests/fixtures/render/make_images.py
"""
import base64
import math
import os
import shutil
import struct
import subprocess
import sys
import tempfile
import zlib

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from pdfw import Doc, ROOT, checkerboard, label, num, rect  # noqa: E402

JPEG_DIR = os.path.join(ROOT, "tests", "fixtures", "images", "jpeg")
TMP = None


def tmp(name):
    return os.path.join(TMP, name)


def run(cmd):
    r = subprocess.run(cmd, capture_output=True)
    if r.returncode:
        raise SystemExit("%s failed:\n%s" % (" ".join(cmd), r.stderr.decode(errors="replace")))
    return r.stdout


# ------------------------------------------------------------- pictures

def picture(w, h, x, y):
    """The standard test picture: RGB ramps, a black marker at the top
    left (image space), a white disc right of centre."""
    if x < w * 0.2 and y < h * 0.3:
        return (0.0, 0.0, 0.0)
    dx = (x - w * 0.62) / (w * 0.22)
    dy = (y - h * 0.5) / (h * 0.32)
    if dx * dx + dy * dy < 1:
        return (1.0, 1.0, 1.0)
    fx = x / float(max(1, w - 1))
    fy = y / float(max(1, h - 1))
    return (fx, fy, 1 - 0.7 * fx)


def grey_picture(w, h, x, y):
    if x < w * 0.2 and y < h * 0.3:
        return 0.0
    dx = (x - w * 0.62) / (w * 0.22)
    dy = (y - h * 0.5) / (h * 0.32)
    if dx * dx + dy * dy < 1:
        return 1.0
    return 0.15 + 0.85 * x / float(max(1, w - 1))


def cmyk_picture(w, h, x, y):
    if x < w * 0.2 and y < h * 0.3:
        return (0.0, 0.0, 0.0, 1.0)
    dx = (x - w * 0.62) / (w * 0.22)
    dy = (y - h * 0.5) / (h * 0.32)
    if dx * dx + dy * dy < 1:
        return (0.0, 0.0, 0.0, 0.0)
    return (x / float(w - 1), y / float(h - 1), 0.25, 0.0)


def samples(w, h, fn, bpc):
    """Rows of integer samples quantised to bpc bits."""
    top = (1 << bpc) - 1
    rows = []
    for y in range(h):
        row = []
        for x in range(w):
            v = fn(w, h, x, y)
            if isinstance(v, tuple):
                row.extend(int(round(c * top)) for c in v)
            else:
                row.append(int(round(v * top)))
        rows.append(row)
    return rows


def pack(rows, bpc):
    """Pack sample rows into bytes, padding every row to a byte."""
    out = bytearray()
    for row in rows:
        if bpc == 8:
            out += bytes(row)
        elif bpc == 16:
            for v in row:
                out += struct.pack(">H", v)
        else:
            acc = nbits = 0
            for v in row:
                acc = (acc << bpc) | v
                nbits += bpc
                if nbits == 8:
                    out.append(acc)
                    acc = nbits = 0
            if nbits:
                out.append(acc << (8 - nbits))
    return bytes(out)


def bitmap(w, h, fn):
    """A 1-bit image, 1 = black (fn returns True for black)."""
    rows = []
    for y in range(h):
        rows.append([1 if fn(x, y) else 0 for x in range(w)])
    return rows


def ccitt_art(x, y, w=170, h=80):
    """Bilevel test art: frame, a ring, diagonals, bars and a marker."""
    if x < 2 or y < 2 or x >= w - 2 or y >= h - 2:
        return True
    if 6 <= x < 30 and 6 <= y < 24:  # marker at the top left
        return True
    d = math.hypot(x - 125, y - 40)
    if 22 <= d <= 30:
        return True
    if abs((x - 40) - (y - 10) * 1.6) < 1.5 and 10 <= y < 75:
        return True
    if abs((x - 40) + (y - 75) * 0.9) < 1.0 and 10 <= y < 75:
        return True
    if 60 <= y < 70 and x % 9 < 4 and 70 < x < 160:
        return True
    return False


def arrow_mask(x, y, w=48, h=32):
    """An arrow pointing right with a notch at the top (1 = shape)."""
    if y < 4 and x < 12:
        return True
    if 11 <= y < 21 and 4 <= x < 30:
        return True
    if 30 <= x < 46 and abs(y - 16) < (46 - x) * 0.9:
        return True
    return False


# ------------------------------------------------------------- encoders

def png_predict(data, width, ncomp, bpc, ftype):
    """PNG predictor encoding; ftype(y) gives the filter of row y."""
    stride = (width * ncomp * bpc + 7) // 8
    bpp = max(1, ncomp * bpc // 8)
    out = bytearray()
    prior = bytes(stride)
    for y in range(len(data) // stride):
        row = data[y * stride:(y + 1) * stride]
        t = ftype(y)
        f = bytearray(stride)
        for i in range(stride):
            a = row[i - bpp] if i >= bpp else 0
            b = prior[i]
            c = prior[i - bpp] if i >= bpp else 0
            if t == 0:
                p = 0
            elif t == 1:
                p = a
            elif t == 2:
                p = b
            elif t == 3:
                p = (a + b) >> 1
            else:
                pa, pb, pc = abs(b - c), abs(a - c), abs(a + b - 2 * c)
                p = a if pa <= pb and pa <= pc else (b if pb <= pc else c)
            f[i] = (row[i] - p) & 255
        out.append(t)
        out += f
        prior = row
    return bytes(out)


def tiff_predict(rows, ncomp, bpc):
    """TIFF predictor 2: every sample minus the same component to its left."""
    mod = 1 << bpc
    out = []
    for row in rows:
        d = list(row)
        for i in range(len(row) - 1, ncomp - 1, -1):
            d[i] = (row[i] - row[i - ncomp]) % mod
        out.append(d)
    return pack(out, bpc)


class BitWriter:
    def __init__(self):
        self.acc = 0
        self.n = 0
        self.out = bytearray()

    def put(self, value, bits):
        self.acc = (self.acc << bits) | value
        self.n += bits
        while self.n >= 8:
            self.n -= 8
            self.out.append((self.acc >> self.n) & 255)
        self.acc &= (1 << self.n) - 1

    def flush(self):
        if self.n:
            self.out.append((self.acc << (8 - self.n)) & 255)
            self.acc = self.n = 0
        return bytes(self.out)


def lzw_encode(data, early=1):
    """LZWDecode data; the code width follows the decoder (which adds a
    table entry for every code but the first after a clear)."""
    def width(next_code):
        v = next_code - 1 + early  # the decoder's next code, plus EarlyChange
        return 9 if v < 512 else 10 if v < 1024 else 11 if v < 2048 else 12

    bw = BitWriter()
    bw.put(256, 9)
    table = {bytes([i]): i for i in range(256)}
    next_code = 258
    w = b""
    for c in data:
        wc = w + bytes([c])
        if wc in table:
            w = wc
            continue
        bw.put(table[w], width(next_code))
        table[wc] = next_code
        next_code += 1
        w = bytes([c])
        if next_code >= 4090:
            bw.put(256, width(next_code))
            table = {bytes([i]): i for i in range(256)}
            next_code = 258
    if w:
        bw.put(table[w], width(next_code))
        next_code += 1
    bw.put(257, width(next_code))
    return bw.flush()


def runlength(data):
    out = bytearray()
    i, n = 0, len(data)
    while i < n:
        j = i
        while j + 1 < n and data[j + 1] == data[i] and j - i < 127:
            j += 1
        if j > i:
            out += bytes([257 - (j - i + 1), data[i]])
            i = j + 1
            continue
        start = i
        i += 1
        while i < n and i - start < 128 and not (i + 1 < n and data[i + 1] == data[i]):
            i += 1
        out.append(i - start - 1)
        out += data[start:i]
    out.append(128)
    return bytes(out)


def ascii85(data):
    return base64.a85encode(data, wrapcol=72) + b"~>"


def asciihex(data):
    h = data.hex().upper()
    return ("\n".join(h[i:i + 72] for i in range(0, len(h), 72)) + ">").encode()


# ------------------------------------------------------------ TIFF/CCITT

def write_bilevel_tiff(path, rows, dpi=200):
    """Uncompressed MinIsWhite bilevel TIFF (big-endian), one strip."""
    h = len(rows)
    w = len(rows[0])
    data = pack(rows, 1)
    entries = [(256, 4, w), (257, 4, h), (258, 3, 1), (259, 3, 1), (262, 3, 0), (273, 4, 0), (277, 3, 1),
               (278, 4, h), (279, 4, len(data)), (282, 5, 0), (283, 5, 0), (296, 3, 2)]
    ifd_off = 8
    ifd_len = 2 + 12 * len(entries) + 4
    rat_off = ifd_off + ifd_len
    data_off = rat_off + 16
    out = bytearray(b"MM\x00\x2a" + struct.pack(">I", ifd_off))
    out += struct.pack(">H", len(entries))
    for tag, typ, val in entries:
        if tag == 273:
            val = data_off
        if tag in (282, 283):
            val = rat_off + (0 if tag == 282 else 8)
        if typ == 3:
            out += struct.pack(">HHIHH", tag, typ, 1, val, 0)
        else:
            out += struct.pack(">HHII", tag, typ, 1, val)
    out += struct.pack(">I", 0)
    out += struct.pack(">IIII", dpi, 1, dpi, 1)
    out += data
    with open(path, "wb") as fh:
        fh.write(out)


def tiff_strip(path):
    """The only strip of a TIFF file, and its tags."""
    with open(path, "rb") as fh:
        d = fh.read()
    e = "<" if d[:2] == b"II" else ">"
    (off,) = struct.unpack(e + "I", d[4:8])
    (n,) = struct.unpack(e + "H", d[off:off + 2])
    tags = {}
    sizes = {1: 1, 3: 2, 4: 4, 5: 8}
    for k in range(n):
        tag, typ, count = struct.unpack(e + "HHI", d[off + 2 + 12 * k:off + 10 + 12 * k])
        raw = d[off + 10 + 12 * k:off + 14 + 12 * k]
        size = sizes.get(typ, 1) * count
        if size > 4:
            (p,) = struct.unpack(e + "I", raw)
            raw = d[p:p + size]
        fmt = {1: "B", 3: "H", 4: "I"}.get(typ)
        if fmt:
            tags[tag] = struct.unpack(e + fmt * count, raw[:sizes[typ] * count])
    if len(tags[273]) != 1:
        raise SystemExit("%s: expected one strip" % path)
    return d[tags[273][0]:tags[273][0] + tags[279][0]], tags


def ccitt(rows, mode, dpi=200):
    """Compress a bitmap with libtiff; mode is a tiffcp -c argument."""
    src = tmp("ccitt-src.tif")
    dst = tmp("ccitt-%s.tif" % mode.replace(":", "-"))
    write_bilevel_tiff(src, rows, dpi)
    run(["tiffcp", "-c", mode, "-r", str(len(rows)), src, dst])
    data, tags = tiff_strip(dst)
    if tags.get(266, (1,))[0] != 1:
        raise SystemExit("%s: unexpected FillOrder" % dst)
    return data


# ------------------------------------------------------------- JBIG2

def jbig2_segment(number, kind, data, page=1):
    # Segment number, flags (type; 1-byte page association), no referred-to
    # segments, page association, data length.
    return struct.pack(">IBBBI", number, kind, 0, page, len(data)) + data


def jbig2_generic_mmr(w, h, mmr):
    page_info = struct.pack(">IIIIBH", w, h, 0, 0, 0, 0)
    region = struct.pack(">IIIIB", w, h, 0, 0, 0) + b"\x01" + mmr  # flags: MMR=1
    # PDF embedded streams have no file header, end-of-page or end-of-file segments.
    return jbig2_segment(0, 48, page_info) + jbig2_segment(1, 38, region)


# ------------------------------------------------------------- PPM/JPEG

def write_ppm(path, w, h, rgb, grey=False):
    with open(path, "wb") as fh:
        fh.write(b"P%d\n%d %d\n255\n" % (5 if grey else 6, w, h))
        fh.write(rgb)


def make_jpeg(name, w, h, fn, *opts):
    data = pack(samples(w, h, fn, 8), 8)
    src = tmp(name + ".ppm")
    write_ppm(src, w, h, data)
    out = tmp(name + ".jpg")
    run(["magick", src] + list(opts) + ["-strip", out])
    with open(out, "rb") as fh:
        return fh.read()


def jpeg_info(data):
    """(width, height, components) from the SOF marker."""
    i = 2
    while i < len(data):
        marker = data[i + 1]
        length = struct.unpack(">H", data[i + 2:i + 4])[0]
        if marker in (0xC0, 0xC1, 0xC2):
            h, w = struct.unpack(">HH", data[i + 5:i + 9])
            return w, h, data[i + 9]
        i += 2 + length
    raise SystemExit("no SOF marker")


def read_jpeg(name):
    with open(os.path.join(JPEG_DIR, name), "rb") as fh:
        return fh.read()


# ------------------------------------------------------------- layout

class Page:
    """Collects content and XObject resources of one page."""

    def __init__(self, doc, title):
        self.doc = doc
        self.content = [label(36, 762, title, 14)]
        self.xobjects = {}
        self.extra_res = {}

    def xobject(self, ref):
        name = "Im%d" % (len(self.xobjects) + 1)
        self.xobjects[name] = ref
        return name

    def draw(self, ref, x, y, w, h):
        name = self.xobject(ref)
        self.content.append("q %s 0 0 %s %s %s cm /%s Do Q\n" % (num(w), num(h), num(x), num(y), name))

    def add(self, s):
        self.content.append(s)

    def finish(self, **extra):
        res = {"XObject": self.xobjects} if self.xobjects else {}
        res.update(self.extra_res)
        return self.doc.page("".join(self.content), res, **extra)


def grid(i, cols=3, top=640, pitch=120, w=170, h=80, x0=36, gap=17):
    """Image rectangle of block i, label goes 5pt above it."""
    col, row = i % cols, i // cols
    return x0 + col * (w + gap), top - row * pitch, w, h


def caption(page, x, y, h, text, size=9):
    page.add(label(x, y + h + 5, text, size))


def frame(x, y, w, h):
    return "q 0.6 G 0.5 w %s S Q\n" % rect(x - 1, y - 1, w + 2, h + 2).strip()


def image(doc, w, h, cs, bpc, data, filters=None, parms=None, compress=True, **extra):
    """An image XObject; data is used as is when filters are given."""
    d = {"Type": "/XObject", "Subtype": "/Image", "Width": w, "Height": h}
    if cs is not None:
        d["ColorSpace"] = cs
    if bpc is not None:
        d["BitsPerComponent"] = bpc
    if filters:
        d["Filter"] = filters
    if parms is not None:
        d["DecodeParms"] = parms
    d.update(extra)
    return doc.stream(data, d, compress=compress and not filters)


# ---------------------------------------------------------- images.pdf

def page_depths(doc):
    p = Page(doc, "images.pdf 1/6: colour spaces, bit depths and /Decode")
    W, H = 48, 30
    blocks = []

    def add(text, ref):
        blocks.append((text, ref))

    g = lambda w, h, x, y: grey_picture(w, h, x, y)  # noqa: E731
    add("DeviceGray 1-bit (width 47)", image(doc, 47, H, "/DeviceGray", 1,
                                             pack(samples(47, H, lambda w, h, x, y: 1.0 if (x // 5 + y // 5) % 2 and
                                                          not (x < 10 and y < 9) else 0.0, 1), 1)))
    add("DeviceGray 2-bit (width 29)", image(doc, 29, H, "/DeviceGray", 2, pack(samples(29, H, g, 2), 2)))
    add("DeviceGray 4-bit (width 35)", image(doc, 35, H, "/DeviceGray", 4, pack(samples(35, H, g, 4), 4)))
    add("DeviceGray 8-bit", image(doc, W, H, "/DeviceGray", 8, pack(samples(W, H, g, 8), 8)))
    add("DeviceGray 16-bit", image(doc, W, H, "/DeviceGray", 16, pack(samples(W, H, g, 16), 16)))
    add("DeviceRGB 4-bit (width 47)", image(doc, 47, H, "/DeviceRGB", 4, pack(samples(47, H, picture, 4), 4)))
    rgb8 = pack(samples(W, H, picture, 8), 8)
    add("DeviceRGB 8-bit", image(doc, W, H, "/DeviceRGB", 8, rgb8))
    add("DeviceRGB 16-bit", image(doc, W, H, "/DeviceRGB", 16, pack(samples(W, H, picture, 16), 16)))
    cmyk8 = pack(samples(W, H, cmyk_picture, 8), 8)
    add("DeviceCMYK 8-bit", image(doc, W, H, "/DeviceCMYK", 8, cmyk8))

    # Indexed images: index = function of position.
    def idx_rows(w, h, n, fn):
        return [[fn(x, y) % n for x in range(w)] for y in range(h)]

    pal2 = bytes([255, 140, 0, 20, 30, 120])
    i1 = idx_rows(W, H, 2, lambda x, y: 1 if x < 13 and y < 12 else ((x // 8 + y // 8) % 2))
    add("Indexed 1-bit, RGB base, hex lookup",
        image(doc, W, H, ["/Indexed", "/DeviceRGB", 1, pal2], 1, pack(i1, 1)))
    pal4 = doc.stream(bytes([200, 30, 30, 30, 160, 60, 40, 60, 200, 240, 220, 40]))
    i2 = idx_rows(W, H, 4, lambda x, y: x * 4 // W if not (x < 13 and y < 12) else 2)
    add("Indexed 2-bit, RGB base, stream lookup",
        image(doc, W, H, ["/Indexed", "/DeviceRGB", 3, pal4], 2, pack(i2, 2)))
    pal16 = b"".join(bytes([int(255 * (k / 15.0)), int(255 * (1 - k / 15.0)), 60 if k % 2 else 0, 0])
                     for k in range(16))
    i4 = idx_rows(35, H, 16, lambda x, y: 15 if x < 7 and y < 9 else x * 16 // 35)
    add("Indexed 4-bit, CMYK base, hex (width 35)",
        image(doc, 35, H, ["/Indexed", "/DeviceCMYK", 15, pal16], 4, pack(i4, 4)))
    pal256 = b"".join(bytes([int(127.5 + 127.5 * math.cos(2 * math.pi * (k / 256.0 + s / 3.0))) for s in range(3)])
                      for k in range(256))
    i8 = idx_rows(W, H, 256, lambda x, y: int(math.hypot(x - W / 2, y - H / 2) * 9))
    add("Indexed 8-bit, RGB base, stream lookup",
        image(doc, W, H, ["/Indexed", "/DeviceRGB", 255, doc.stream(pal256)], 8, pack(i8, 8)))
    add("DeviceRGB 8-bit, /Decode [1 0 1 0 1 0]",
        image(doc, W, H, "/DeviceRGB", 8, rgb8, Decode=[1, 0, 1, 0, 1, 0]))
    add("DeviceGray 8-bit, /Decode [0.25 0.75]",
        image(doc, W, H, "/DeviceGray", 8, pack(samples(W, H, g, 8), 8), Decode=[0.25, 0.75]))
    add("DeviceCMYK, /Decode [1 0 1 0 1 0 0 1]",
        image(doc, W, H, "/DeviceCMYK", 8, cmyk8, Decode=[1, 0, 1, 0, 1, 0, 0, 1]))
    add("Indexed 4-bit, /Decode [15 0]",
        image(doc, 35, H, ["/Indexed", "/DeviceCMYK", 15, pal16], 4, pack(i4, 4), Decode=[15, 0]))
    add("DeviceGray 1-bit, /Decode [1 0]",
        image(doc, 47, H, "/DeviceGray", 1, pack(samples(47, H, lambda w, h, x, y: 1.0 if (x // 5 + y // 5) % 2 and
                                                           not (x < 10 and y < 9) else 0.0, 1), 1),
              Decode=[1, 0]))
    for i, (text, ref) in enumerate(blocks):
        x, y, w, h = grid(i)
        caption(p, x, y, h, text)
        p.draw(ref, x, y, w, h)
        p.add(frame(x, y, w, h))
    return p.finish()


def page_filters(doc):
    p = Page(doc, "images.pdf 2/6: filters and predictors")
    W, H = 48, 30
    rgb_rows = samples(W, H, picture, 8)
    rgb8 = pack(rgb_rows, 8)
    blocks = []

    def png(data, w, ncomp, bpc, ftype, predictor):
        return zlib.compress(png_predict(data, w, ncomp, bpc, ftype), 9), \
            {"Predictor": predictor, "Colors": ncomp, "BitsPerComponent": bpc, "Columns": w}

    for name, t, pred in (("None", 0, 10), ("Sub", 1, 11), ("Up", 2, 12), ("Average", 3, 13), ("Paeth", 4, 14)):
        data, parms = png(rgb8, W, 3, 8, lambda y, t=t: t, pred)
        blocks.append(("Flate + PNG predictor %d, %s rows" % (pred, name),
                       image(doc, W, H, "/DeviceRGB", 8, data, "/FlateDecode", parms)))
    data, parms = png(rgb8, W, 3, 8, lambda y: (y * 7 + y // 3) % 5, 15)
    blocks.append(("Flate + PNG predictor 15, mixed rows", image(doc, W, H, "/DeviceRGB", 8, data, "/FlateDecode", parms)))
    g4 = pack(samples(35, H, grey_picture, 4), 4)
    data, parms = png(g4, 35, 1, 4, lambda y: (y % 4) + 1, 15)
    blocks.append(("Flate + PNG, Gray 4-bit, width 35", image(doc, 35, H, "/DeviceGray", 4, data, "/FlateDecode", parms)))
    rgb16 = pack(samples(W, H, picture, 16), 16)
    data, parms = png(rgb16, W, 3, 16, lambda y: (y % 4) + 1, 15)
    blocks.append(("Flate + PNG, RGB 16-bit", image(doc, W, H, "/DeviceRGB", 16, data, "/FlateDecode", parms)))
    blocks.append(("Flate + TIFF predictor 2, RGB 8-bit",
                   image(doc, W, H, "/DeviceRGB", 8, zlib.compress(tiff_predict(rgb_rows, 3, 8), 9), "/FlateDecode",
                         {"Predictor": 2, "Colors": 3, "BitsPerComponent": 8, "Columns": W})))
    # (poppler 26 decodes 16-bit TIFF-predicted data wrongly; Ghostscript is right)
    blocks.append(("Flate + TIFF predictor 2, Gray 4-bit, width 35",
                   image(doc, 35, H, "/DeviceGray", 4, zlib.compress(tiff_predict(samples(35, H, grey_picture, 4), 1, 4), 9),
                         "/FlateDecode", {"Predictor": 2, "Colors": 1, "BitsPerComponent": 4, "Columns": 35})))

    # Noisy pictures: 64x40 needs ~5600 codes (12-bit codes and a table
    # reset), 48x30 ~3200 (every code width, no reset).
    seed = [12345]

    def noisy(w, h, x, y):
        seed[0] = (seed[0] * 1103515245 + 12345) & 0x7FFFFFFF
        n = ((seed[0] >> 16) % 13) / 255.0
        return tuple(min(1.0, c * 0.9 + n) for c in picture(w, h, x, y))

    blocks.append(("LZW (EarlyChange 1), 64x40, table reset",
                   image(doc, 64, 40, "/DeviceRGB", 8, lzw_encode(pack(samples(64, 40, noisy, 8), 8), 1), "/LZWDecode")))
    blocks.append(("LZW, /EarlyChange 0",
                   image(doc, W, H, "/DeviceRGB", 8, lzw_encode(pack(samples(W, H, noisy, 8), 8), 0), "/LZWDecode",
                         {"EarlyChange": 0})))
    blocks.append(("LZW + PNG predictor (Paeth)",
                   image(doc, W, H, "/DeviceRGB", 8, lzw_encode(png_predict(rgb8, W, 3, 8, lambda y: 4)), "/LZWDecode",
                         {"Predictor": 14, "Colors": 3, "Columns": W})))
    blocks.append(("RunLengthDecode, RGB", image(doc, W, H, "/DeviceRGB", 8, runlength(rgb8), "/RunLengthDecode")))
    blocks.append(("ASCIIHex + Flate", image(doc, W, H, "/DeviceRGB", 8, asciihex(zlib.compress(rgb8, 9)),
                                             ["/ASCIIHexDecode", "/FlateDecode"])))
    blocks.append(("ASCII85 + Flate + PNG predictor",
                   image(doc, W, H, "/DeviceRGB", 8, ascii85(zlib.compress(png_predict(rgb8, W, 3, 8, lambda y: 2), 9)),
                         ["/ASCII85Decode", "/FlateDecode"], [None, {"Predictor": 12, "Colors": 3, "Columns": W}])))
    blocks.append(("ASCII85 + RunLength, Gray 8-bit",
                   image(doc, W, H, "/DeviceGray", 8, ascii85(runlength(pack(samples(W, H, grey_picture, 8), 8))),
                         ["/ASCII85Decode", "/RunLengthDecode"])))
    blocks.append(("ASCIIHex alone, CMYK 32x20", image(doc, 32, 20, "/DeviceCMYK", 8,
                                                       asciihex(pack(samples(32, 20, cmyk_picture, 8), 8)),
                                                       "/ASCIIHexDecode")))
    for i, (text, ref) in enumerate(blocks):
        x, y, w, h = grid(i)
        caption(p, x, y, h, text)
        p.draw(ref, x, y, w, h)
        p.add(frame(x, y, w, h))
    return p.finish()


def page_dct_ccitt(doc):
    p = Page(doc, "images.pdf 3/6: DCTDecode and CCITTFaxDecode")
    blocks = []

    def dct(text, data, **extra):
        w, h, nc = jpeg_info(data)
        cs = {1: "/DeviceGray", 3: "/DeviceRGB", 4: "/DeviceCMYK"}[nc]
        blocks.append((text, image(doc, w, h, cs, 8, data, "/DCTDecode", **extra)))

    dct("DCT baseline RGB 4:2:0 (37x23)", read_jpeg("gs_rgb.jpg"))
    dct("DCT 4:2:0 with restart markers", read_jpeg("sips_rgb.jpg"))
    dct("DCT grey", read_jpeg("gs_gray.jpg"))
    dct("DCT progressive 4:4:4", read_jpeg("im_progressive_150dpi.jpg"))
    dct("DCT Adobe YCCK, /Decode [1 0 ...]", read_jpeg("im_cmyk.jpg"), Decode=[1, 0, 1, 0, 1, 0, 1, 0])
    dct("DCT baseline 4:2:0, 101x67", make_jpeg("odd-base", 101, 67, picture, "-quality", "80",
                                                "-sampling-factor", "2x2"))
    dct("DCT progressive 4:2:0, 101x67", make_jpeg("odd-prog", 101, 67, picture, "-quality", "80",
                                                   "-sampling-factor", "2x2", "-interlace", "JPEG"))
    CW, CH = 170, 80
    art = bitmap(CW, CH, ccitt_art)
    g4 = ccitt(art, "g4")

    def fax(text, data, parms, **extra):
        parms = dict(parms, Columns=CW, Rows=CH)
        extra.setdefault("ColorSpace", "/DeviceGray")
        cs = extra.pop("ColorSpace")
        blocks.append((text, image(doc, CW, CH, cs, 1, data, "/CCITTFaxDecode", parms, **extra)))

    fax("CCITT G4 (K -1)", g4, {"K": -1})
    fax("CCITT G4, /BlackIs1 true, /Decode [1 0]", g4, {"K": -1, "BlackIs1": True}, Decode=[1, 0])
    fax("CCITT G3 1-D (K 0), /EndOfLine", ccitt(art, "g3:1d"), {"K": 0, "EndOfLine": True})
    fax("CCITT G3 1-D, /EncodedByteAlign", ccitt(art, "g3:1d:fill"),
        {"K": 0, "EndOfLine": True, "EncodedByteAlign": True})
    fax("CCITT G3 2-D (K 4), /EndOfLine", ccitt(art, "g3:2d"), {"K": 4, "EndOfLine": True})
    fax("CCITT G3 2-D, /EncodedByteAlign", ccitt(art, "g3:2d:fill"),
        {"K": 4, "EndOfLine": True, "EncodedByteAlign": True})
    fax("CCITT G4 as /ImageMask, red", g4, {"K": -1}, ColorSpace=None, ImageMask=True)
    for i, (text, ref) in enumerate(blocks):
        x, y, w, h = grid(i)
        caption(p, x, y, h, text)
        if "ImageMask" in text:
            p.add("q 0.85 0.1 0.1 rg\n")
            p.draw(ref, x, y, w, h)
            p.add("Q\n")
        else:
            p.draw(ref, x, y, w, h)
        p.add(frame(x, y, w, h))
    return p.finish()


def page_masks(doc):
    p = Page(doc, "images.pdf 4/6: masks and inline images")
    W, H = 48, 30
    rgb8 = pack(samples(W, H, picture, 8), 8)
    arrow = pack(bitmap(48, 32, arrow_mask), 1)
    blocks = []  # (text, draw function(x, y, w, h))

    def xo(ref, pre="", post=""):
        def fn(x, y, w, h):
            p.add(pre)
            p.draw(ref, x, y, w, h)
            p.add(post)
        return fn

    def mask(bits_w, bits_h, data, decode=None):
        extra = {"Decode": decode} if decode else {}
        return image(doc, bits_w, bits_h, None, 1, data, ImageMask=True, **extra)

    # Stencil masks: with the default Decode a 0 sample paints.
    inv_arrow = bytes(b ^ 0xFF for b in arrow)
    blocks.append(("Stencil /ImageMask, red", xo(mask(48, 32, inv_arrow), "q 0.85 0.1 0.1 rg\n", "Q\n")))
    blocks.append(("Stencil, /Decode [1 0], blue", xo(mask(48, 32, arrow, [1, 0]), "q 0.1 0.2 0.9 rg\n", "Q\n")))
    p.extra_res["Pattern"] = {"P0": doc.add({
        "PatternType": 2,
        "Shading": {"ShadingType": 2, "ColorSpace": "/DeviceRGB", "Coords": [grid(2)[0], 0, grid(2)[0] + 170, 0],
                    "Extend": [True, True],
                    "Function": {"FunctionType": 2, "Domain": [0, 1], "C0": [1, 0.6, 0], "C1": [0.5, 0, 0.8], "N": 1}}})}
    blocks.append(("Stencil filled with a shading pattern",
                   xo(mask(48, 32, arrow, [1, 0]), "q /Pattern cs /P0 scn\n", "Q\n")))

    # Colour key masking: the white disc and the dark marker drop out.
    blocks.append(("Colour-key /Mask [250 255 250 255 250 255]",
                   xo(image(doc, W, H, "/DeviceRGB", 8, rgb8, Mask=[250, 255, 250, 255, 250, 255]))))
    pal = bytes([230, 60, 40, 255, 255, 255, 40, 140, 60, 30, 60, 200])
    idx = pack([[1 if (x // 8 + y // 8) % 3 == 0 else (x * 4 // W) for x in range(W)] for y in range(H)], 2)
    blocks.append(("Colour-key /Mask [1 1] on Indexed",
                   xo(image(doc, W, H, ["/Indexed", "/DeviceRGB", 3, pal], 2, idx, Mask=[1, 1]))))
    # Explicit stencil /Mask at twice the image resolution: a ring.
    mk = pack(bitmap(2 * W, 2 * H, lambda x, y: not (13 < math.hypot((x - W) / 1.6, y - H) < 28)), 1)
    blocks.append(("Explicit /Mask stream at 2x resolution, a ring",
                   xo(image(doc, W, H, "/DeviceRGB", 8, rgb8, Mask=mask(2 * W, 2 * H, mk)))))

    def alpha(w, h, x, y):
        return min(1.0, max(0.0, 1.5 * (1 - math.hypot((x - w / 2.0) / (w / 2.0), (y - h / 2.0) / (h / 2.0)))))

    sm = image(doc, W, H, "/DeviceGray", 8, pack(samples(W, H, alpha, 8), 8))
    blocks.append(("/SMask, radial alpha", xo(image(doc, W, H, "/DeviceRGB", 8, rgb8, SMask=sm))))
    sm_small = image(doc, 16, 10, "/DeviceGray", 8, pack(samples(16, 10, alpha, 8), 8))
    blocks.append(("/SMask 16x10 on a 48x30 image", xo(image(doc, W, H, "/DeviceRGB", 8, rgb8, SMask=sm_small))))
    # Matte: colours are premultiplied with the matte colour (black here).
    a_rows = samples(W, H, alpha, 8)
    pre = bytearray(rgb8)
    for y in range(H):
        for x in range(W):
            a = a_rows[y][x] / 255.0
            for k in range(3):
                i = (y * W + x) * 3 + k
                pre[i] = int(round(rgb8[i] * a))
    sm_matte = image(doc, W, H, "/DeviceGray", 8, pack(a_rows, 8), Matte=[0, 0, 0])
    blocks.append(("/SMask with /Matte [0 0 0]", xo(image(doc, W, H, "/DeviceRGB", 8, bytes(pre), SMask=sm_matte))))
    jpg = read_jpeg("gs_rgb.jpg")
    jw, jh, _ = jpeg_info(jpg)
    sm_j = image(doc, jw, jh, "/DeviceGray", 8, pack(samples(jw, jh, alpha, 8), 8))
    blocks.append(("JPEG with a Flate /SMask", xo(image(doc, jw, jh, "/DeviceRGB", 8, jpg, "/DCTDecode", SMask=sm_j))))

    # Inline images.
    def inline(text, header, data, colour=""):
        def fn(x, y, w, h):
            p.add("q %s %s 0 0 %s %s %s cm\nBI %s ID\n" % (colour, num(w), num(h), num(x), num(y), header))
            p.add(data)
            p.add("\nEI Q\n")
        blocks.append((text, fn))

    small = pack(samples(16, 10, picture, 8), 8)
    inline("Inline RGB, /F /AHx", "/W 16 /H 10 /CS /RGB /BPC 8 /F /AHx", asciihex(small).decode())
    g4bit = pack(samples(24, 12, grey_picture, 4), 4)
    inline("Inline Gray 4-bit, /F [/A85 /Fl]", "/W 24 /H 12 /CS /G /BPC 4 /F [/A85 /Fl]",
           ascii85(zlib.compress(g4bit, 9)).decode())
    raw = bytearray(pack(samples(20, 10, grey_picture, 8), 8))
    raw[60:66] = b"EI \nEI"  # an "EI" inside binary data must not end the image
    inline('Inline raw Gray 8-bit with "EI" in data', "/W 20 /H 10 /CS /DeviceGray /BPC 8", bytes(raw).decode("latin-1"))
    inline("Inline /IM true, raw, /D [1 0], green", "/IM true /W 48 /H 32 /D [1 0]", arrow.decode("latin-1"),
           "0.1 0.6 0.2 rg")
    pal_hex = "<E63C28 FFFFFF 288C3C 1E3CC8>"
    inline("Inline [/I /RGB 3 <..>] 2-bit, /F /RL", "/W %d /H %d /CS [/I /RGB 3 %s] /BPC 2 /F /RL" % (W, H, pal_hex),
           runlength(idx).decode("latin-1"))
    p.extra_res["ColorSpace"] = {"CS0": ["/Indexed", "/DeviceRGB", 3, bytes([250, 200, 0, 0, 120, 200, 200, 0, 90,
                                                                             20, 20, 20])]}
    i8 = pack([[(x // 5 + y // 4) % 4 for x in range(32)] for y in range(16)], 8)
    inline("Inline /CS /CS0 (resource), /Fl + predictor",
           "/W 32 /H 16 /CS /CS0 /BPC 8 /F /Fl /DP << /Predictor 15 /Columns 32 >>",
           zlib.compress(png_predict(i8, 32, 1, 8, lambda y: y % 5), 9).decode("latin-1"))
    art = bitmap(170, 80, ccitt_art)
    inline("Inline /F /CCF G4", "/W 170 /H 80 /BPC 1 /CS /G /F /CCF /DP << /K -1 /Columns 170 /Rows 80 >>",
           ccitt(art, "g4").decode("latin-1"))
    board = doc.stream(checkerboard(0, 0, 170, 80, 10), {"Type": "/XObject", "Subtype": "/Form", "BBox": [0, 0, 170, 80]})
    board_name = p.xobject(board)
    for i, (text, fn) in enumerate(blocks):
        x, y, w, h = grid(i)
        caption(p, x, y, h, text)
        p.add("q 1 0 0 1 %s %s cm /%s Do Q\n" % (num(x), num(y), board_name))
        # The frame goes first: poppler leaks the unit-square path of a
        # pattern-filled stencil mask into the next path (a dot at 0 0).
        p.add(frame(x, y, w, h))
        fn(x, y, w, h)
    return p.finish()


def page_transforms(doc):
    p = Page(doc, "images.pdf 5/6: interpolation, downsampling and transforms")
    tiny = bytes([220, 40, 40, 250, 200, 40, 40, 160, 60, 30, 60, 200,
                  250, 250, 250, 0, 0, 0, 120, 120, 120, 200, 80, 200,
                  40, 200, 220, 160, 100, 40, 255, 255, 255, 90, 30, 30])
    for k, interp in enumerate((False, True)):
        x, y = 50 + k * 290, 520
        p.add(label(x, y + 172, "4x3 RGB drawn 3in wide, /Interpolate %s" % ("true" if interp else "false"), 9))
        p.draw(image(doc, 4, 3, "/DeviceRGB", 8, tiny, Interpolate=interp), x, y, 216, 162)
        p.add(frame(x, y, 216, 162))

    # 1200x1200 grey: a 4x4 checker of big cells, a disc, and one cell of
    # 1-pixel stripes (downsampling filters show there).
    N = 1200
    rows = []
    for yy in range(N):
        row = bytearray(N)
        for cx in range(4):
            val = 60 if (cx + yy // 300) % 2 else 200
            row[cx * 300:(cx + 1) * 300] = bytes([val]) * 300
        dy = yy - 600
        if abs(dy) < 360:
            half = int(math.sqrt(360 * 360 - dy * dy))
            row[600 - half:600 + half] = bytes([120]) * (2 * half)
        if 0 <= yy < 300:
            row[900:1200] = bytes([0, 255]) * 150
        rows.append(bytes(row))
    big = b"".join(rows)
    data = zlib.compress(png_predict(big, N, 1, 8, lambda y: 2), 9)
    x, y = 50, 330
    p.add(label(x, y + 130, "1200x1200 Gray drawn 1in wide (72pt)", 9))
    p.draw(image(doc, N, N, "/DeviceGray", 8, data, "/FlateDecode", {"Predictor": 12, "Columns": N}), x, y + 20, 72, 72)
    p.add(frame(x, y + 20, 72, 72))

    W, H = 48, 30
    ref = image(doc, W, H, "/DeviceRGB", 8, pack(samples(W, H, picture, 8), 8))
    name = p.xobject(ref)
    # Rotated 30 degrees about the block's centre.
    c, s = math.cos(math.radians(30)), math.sin(math.radians(30))
    w, h = 150, 94
    cx, cy = 300, 375
    p.add(label(235, 460, "rotated 30 degrees (cm)", 9))
    p.add("q %s %s %s %s %s %s cm /%s Do Q\n" % (
        num(w * c), num(w * s), num(-h * s), num(h * c),
        num(cx - (w * c - h * s) / 2), num(cy - (w * s + h * c) / 2), name))
    p.add(label(420, 460, "skewed (cm with shear)", 9))
    p.add("q 150 0 40 94 420 340 cm /%s Do Q\n" % name)
    p.add(label(50, 290, "mirrored (negative x scale)", 9))
    p.add("q -170 0 0 100 220 170 cm /%s Do Q\n" % name)
    p.add(frame(50, 170, 170, 100))
    p.add(label(250, 290, "upside down (negative y scale)", 9))
    p.add("q 170 0 0 -100 250 270 cm /%s Do Q\n" % name)
    p.add(frame(250, 170, 170, 100))
    p.add(label(450, 290, "unrotated reference", 9))
    p.add("q 120 0 0 75 450 195 cm /%s Do Q\n" % name)
    p.add(frame(450, 195, 120, 75))
    p.add(label(50, 140, "tiny: 48x30 drawn 32x20pt and 16x10pt", 9))
    p.add("q 32 0 0 20 50 100 cm /%s Do Q\n" % name)
    p.add("q 16 0 0 10 100 100 cm /%s Do Q\n" % name)
    return p.finish()


def page_jpx_jbig2(doc):
    p = Page(doc, "images.pdf 6/6: JPXDecode and JBIG2Decode")
    W, H = 48, 30
    rgb = pack(samples(W, H, picture, 8), 8)
    write_ppm(tmp("jpx.ppm"), W, H, rgb)
    run(["opj_compress", "-i", tmp("jpx.ppm"), "-o", tmp("jpx.jp2"), "-n", "3"])
    grey = pack(samples(W, H, grey_picture, 8), 8)
    write_ppm(tmp("jpx.pgm"), W, H, grey, grey=True)
    run(["opj_compress", "-i", tmp("jpx.pgm"), "-o", tmp("jpx-grey.jp2"), "-n", "3", "-r", "4"])
    with open(tmp("jpx.jp2"), "rb") as fh:
        jp2 = fh.read()
    with open(tmp("jpx-grey.jp2"), "rb") as fh:
        jp2_grey = fh.read()
    blocks = [("JPXDecode, JP2 file, RGB (colour space from the file)", image(doc, W, H, None, None, jp2, "/JPXDecode")),
              ("JPXDecode, JP2 grey, lossy, /ColorSpace /DeviceGray",
               image(doc, W, H, "/DeviceGray", 8, jp2_grey, "/JPXDecode"))]
    art = bitmap(170, 80, ccitt_art)
    jb = jbig2_generic_mmr(170, 80, ccitt(art, "g4"))
    blocks.append(("JBIG2Decode, generic region, MMR", image(doc, 170, 80, "/DeviceGray", 1, jb, "/JBIG2Decode")))
    blocks.append(("JBIG2Decode as /ImageMask, blue",
                   image(doc, 170, 80, None, 1, jb, "/JBIG2Decode", ImageMask=True)))
    for i, (text, ref) in enumerate(blocks):
        x, y, w, h = grid(i, cols=2, w=250, h=150, gap=40, pitch=200, top=560)
        caption(p, x, y, h, text, 10)
        if "ImageMask" in text:
            p.add("q 0.1 0.2 0.9 rg\n")
            p.draw(ref, x, y, w, h)
            p.add("Q\n")
        else:
            p.draw(ref, x, y, w, h)
        p.add(frame(x, y, w, h))
    return p.finish()


# ------------------------------------------------------------ scan.pdf

SCAN_TEXT = """\
Rendering notes

A page description is a program: the renderer interprets operators that
paint shapes, text and images onto the page in order. Every image is
mapped from its own unit square into user space by the current
transformation matrix, so rotated, mirrored and skewed images all use
the same code path. Bilevel scans are usually compressed with CCITT
Group 4 or JBIG2, photographs with DCT, and screenshots with Flate.

A scanned page like this one is a single large image. The text layer
behind it is invisible (render mode 3) and only serves search and
copying. Speckles, a slight skew and a dark edge where the scanner lid
did not cover the glass are typical of real scans; they make the
compressed data larger and exercise the decoder on irregular runs.

1. Decode the image data through every filter in the chain.
2. Apply the Decode array and the colour space to get colours.
3. Map the image to device space and sample it, interpolating or not.
4. Composite through masks, soft masks and the clipping path.

The quick brown fox jumps over the lazy dog. 0123456789 (12.5%)
THE QUICK BROWN FOX JUMPS OVER THE LAZY DOG; [brackets] & {braces}
"""


def scan_text_pdf(path, rotate):
    doc = Doc()
    lines = SCAN_TEXT.splitlines()
    out = []
    y = 720
    for k, line in enumerate(lines):
        size = 20 if k == 0 else 11.5
        out.append(label(72, y, line, size))
        y -= 30 if k == 0 else 17
    out.append(label(306, 60, "- 1 -", 10, anchor="center"))
    body = "".join(out)
    c, s = math.cos(math.radians(rotate)), math.sin(math.radians(rotate))
    content = "q %s %s %s %s 0 0 cm\n%s Q\n" % (num(c), num(s), num(-s), num(c), body)
    doc.page(content)
    doc.write(path)
    return lines


def read_pnm(path):
    """(width, height, pixels) of a binary PBM/PGM/PPM (comments allowed)."""
    with open(path, "rb") as fh:
        data = fh.read()
    fields = []
    pos = 0
    while len(fields) < (3 if data[:2] == b"P4" else 4):
        while data[pos:pos + 1].isspace():
            pos += 1
        if data[pos:pos + 1] == b"#":
            pos = data.index(b"\n", pos)
            continue
        end = pos
        while not data[end:end + 1].isspace():
            end += 1
        fields.append(data[pos:end])
        pos = end
    w, h = int(fields[1]), int(fields[2])
    return w, h, data[pos + 1:]


def scan_bitmap():
    pdf = tmp("scan-text.pdf")
    scan_text_pdf(pdf, 0.35)
    pbm = tmp("scan.pbm")
    run(["gs", "-q", "-dNOPAUSE", "-dBATCH", "-dSAFER", "-sDEVICE=pbmraw", "-r300", "-sOutputFile=" + pbm, pdf])
    w, h, bits = read_pnm(pbm)
    stride = (w + 7) // 8
    rows = bytearray(bits)
    # Dark scanner edge along the left side, of irregular width.
    seed = 987654321
    edge = 18
    for y in range(h):
        seed = (seed * 1103515245 + 12345) & 0x7FFFFFFF
        if seed % 7 == 0:
            edge = max(10, min(30, edge + (seed >> 8) % 5 - 2))
        full, rem = divmod(edge, 8)
        o = y * stride
        rows[o:o + full] = b"\xff" * full
        if rem:
            rows[o + full] |= (0xFF << (8 - rem)) & 0xFF
    # Speckles: small 2x2 to 3x3 dots.
    for k in range(400):
        seed = (seed * 1103515245 + 12345) & 0x7FFFFFFF
        x = 60 + (seed >> 4) % (w - 120)
        seed = (seed * 1103515245 + 12345) & 0x7FFFFFFF
        y = 60 + (seed >> 4) % (h - 120)
        size = 2 + seed % 2
        for dy in range(size):
            for dx in range(size):
                xx = x + dx
                rows[(y + dy) * stride + xx // 8] |= 0x80 >> (xx % 8)
    return w, h, bytes(rows)


def build_scan(path):
    doc = Doc()
    w, h, bits = scan_bitmap()
    stride = (w + 7) // 8
    rows = [[(bits[y * stride + x // 8] >> (7 - x % 8)) & 1 for x in range(w)] for y in range(h)]
    g4 = ccitt(rows, "g4", 300)
    img = image(doc, w, h, "/DeviceGray", 1, g4, "/CCITTFaxDecode", {"K": -1, "Columns": w, "Rows": h})
    font = doc.add({"Type": "/Font", "Subtype": "/Type1", "BaseFont": "/Helvetica", "Encoding": "/WinAnsiEncoding"})
    # Invisible OCR layer, roughly where the lines are.
    ocr = ["BT 3 Tr"]
    y = 720
    for k, line in enumerate(SCAN_TEXT.splitlines()):
        size = 20 if k == 0 else 11.5
        if line:
            esc = line.replace("\\", "\\\\").replace("(", "\\(").replace(")", "\\)")
            ocr.append("/F1 %s Tf 1 0 0 1 72 %s Tm (%s) Tj" % (num(size), num(y), esc))
        y -= 30 if k == 0 else 17
    ocr.append("ET")
    doc.page("q 612 0 0 792 0 0 cm /Scan Do Q\n" + "\n".join(ocr) + "\n",
             {"XObject": {"Scan": img}, "Font": {"F1": font}})

    # Page 2: the same text as a 100 dpi colour JPEG on tinted paper.
    pdf = tmp("scan-text2.pdf")
    scan_text_pdf(pdf, -0.25)
    pgm = tmp("scan.pgm")
    run(["gs", "-q", "-dNOPAUSE", "-dBATCH", "-dSAFER", "-sDEVICE=pgmraw", "-r100", "-dTextAlphaBits=4",
         "-dGraphicsAlphaBits=4", "-sOutputFile=" + pgm, pdf])
    gw, gh, grey = read_pnm(pgm)
    paper = [(int(30 + v * 0.86), int(28 + v * 0.83), int(20 + v * 0.70)) for v in range(256)]
    rgb = bytearray(3 * gw * gh)
    for k in range(3):
        rgb[k::3] = grey.translate(bytes(c[k] for c in paper))
    write_ppm(tmp("scan2.ppm"), gw, gh, bytes(rgb))
    run(["magick", tmp("scan2.ppm"), "-quality", "50", "-sampling-factor", "2x2", "-strip", tmp("scan2.jpg")])
    with open(tmp("scan2.jpg"), "rb") as fh:
        jpg = fh.read()
    img2 = image(doc, gw, gh, "/DeviceRGB", 8, jpg, "/DCTDecode")
    doc.page("q 612 0 0 792 0 0 cm /Scan Do Q\n", {"XObject": {"Scan": img2}})
    doc.write(path)
    return path


# ---------------------------------------------------------------- main

def build(outdir):
    global TMP
    TMP = tempfile.mkdtemp(prefix="render-images-")
    try:
        doc = Doc()
        for fn in (page_depths, page_filters, page_dct_ccitt, page_masks, page_transforms, page_jpx_jbig2):
            fn(doc)
        out = [doc.write(os.path.join(outdir, "images.pdf"))]
        out.append(build_scan(os.path.join(outdir, "scan.pdf")))
        return out
    finally:
        shutil.rmtree(TMP, ignore_errors=True)


if __name__ == "__main__":
    for path in build(sys.argv[1] if len(sys.argv) > 1 else os.path.dirname(os.path.abspath(__file__))):
        print(path, os.path.getsize(path))
