#!/usr/bin/env python3
"""Builds the CCITTFaxDecode fixtures used by src/pdf/render/ccitt.zig.

Each bitmap is drawn here and saved as NAME.pbm (P4, 1 bits are black).
Its encodings are raw CCITT bit streams, MSB first, coded black = PBM black:

  NAME.g4          Group 4 + EOFB                        libtiff (magick)
  NAME.fill.g3     Group 3 1D, EOL before each line,
                   EOLs end on a byte boundary            libtiff (magick)
  NAME.im.g3       Group 3 1D, EOLs, RTC, lines 1728      ImageMagick FAX:
                   pixels wide (bitmaps up to that width)
  NAME.2d.g3       Group 3 2D (K = 4), EOLs, RTC          this script
  NAME.2dfill.g3   Group 3 2D (K = 2), byte-aligned EOLs  this script
  NAME.mh.g3       Group 3 1D, no EOLs                    this script
  NAME.rle.g3      Group 3 1D, no EOLs, lines byte-aligned this script
  NAME.align.g4    Group 4, lines byte-aligned, EOFB      this script

The encoder in this script is first checked to give byte-identical output to
libtiff for .g4 and .fill.g3. The .2d.g3, .2dfill.g3 and .rle.g3 streams are
then wrapped in TIFF files and decoded by libtiff (through magick) to check
they give back the bitmap.

Needs Python 3 (standard library only) and ImageMagick 7 (`magick`).
Run: python3 tests/fixtures/images/ccitt/make.py
"""

import os
import random
import struct
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))

# --- bitmaps ---------------------------------------------------------------


class Bitmap:
    def __init__(self, width, height):
        self.width = width
        self.height = height
        self.rows = [[0] * width for _ in range(height)]

    def set(self, x, y, v=1):
        if 0 <= x < self.width and 0 <= y < self.height:
            self.rows[y][x] = v

    def rect(self, x0, y0, x1, y1):
        for y in range(y0, y1):
            for x in range(x0, x1):
                self.set(x, y)

    def pbm(self):
        out = bytearray(b"P4\n%d %d\n" % (self.width, self.height))
        for row in self.rows:
            out += pack_row(row)
        return bytes(out)


def pack_row(row):
    out = bytearray((len(row) + 7) // 8)
    for x, v in enumerate(row):
        if v:
            out[x >> 3] |= 0x80 >> (x & 7)
    return out


def read_pbm(data):
    """Parses a P4 file written by magick (header fields may have comments)."""
    fields = []
    i = 0
    while len(fields) < 3:
        while data[i:i + 1].isspace():
            i += 1
        if data[i:i + 1] == b"#":
            while data[i:i + 1] not in (b"\n", b""):
                i += 1
            continue
        j = i
        while not data[j:j + 1].isspace():
            j += 1
        fields.append(data[i:j])
        i = j
    if fields[0] != b"P4":
        raise ValueError("not a P4 bitmap")
    width, height = int(fields[1]), int(fields[2])
    raster = data[i + 1:]
    stride = (width + 7) // 8
    rows = []
    for y in range(height):
        line = raster[y * stride:(y + 1) * stride]
        rows.append([(line[x >> 3] >> (7 - (x & 7))) & 1 for x in range(width)])
    return width, height, rows


FONT = {
    "A": ["01110", "10001", "10001", "11111", "10001", "10001", "10001"],
    "C": ["01110", "10001", "10000", "10000", "10000", "10001", "01110"],
    "E": ["11111", "10000", "10000", "11110", "10000", "10000", "11111"],
    "F": ["11111", "10000", "10000", "11110", "10000", "10000", "10000"],
    "G": ["01110", "10001", "10000", "10111", "10001", "10001", "01111"],
    "I": ["01110", "00100", "00100", "00100", "00100", "00100", "01110"],
    "S": ["01111", "10000", "10000", "01110", "00001", "00001", "11110"],
    "T": ["11111", "00100", "00100", "00100", "00100", "00100", "00100"],
    "X": ["10001", "10001", "01010", "00100", "01010", "10001", "10001"],
    "0": ["01110", "10001", "10011", "10101", "11001", "10001", "01110"],
    "1": ["00100", "01100", "00100", "00100", "00100", "00100", "01110"],
    "2": ["01110", "10001", "00001", "00010", "00100", "01000", "11111"],
    "3": ["11110", "00001", "00001", "01110", "00001", "00001", "11110"],
    "4": ["00010", "00110", "01010", "10010", "11111", "00010", "00010"],
    " ": ["00000"] * 7,
}


def draw_text(bm, x, y, text, scale):
    for ch in text:
        for gy, line in enumerate(FONT[ch]):
            for gx, bit in enumerate(line):
                if bit == "1":
                    bm.rect(x + gx * scale, y + gy * scale,
                            x + (gx + 1) * scale, y + (gy + 1) * scale)
        x += 6 * scale


def text_image():
    """Text-like content, 203 x 61 (not a multiple of 8 wide)."""
    bm = Bitmap(203, 61)
    draw_text(bm, 3, 2, "CCITT FAX TEST", 2)
    draw_text(bm, 3, 20, "G3 G4 2041", 3)
    for x in range(203):  # a shallow diagonal: vertical modes
        bm.set(x, 44 + x * 16 // 203)
    for y in range(43, 61):  # a disc: runs that grow and shrink
        for x in range(150, 203):
            if (x - 176) ** 2 + (y - 52) ** 2 <= 81:
                bm.set(x, y)
    bm.rect(0, 59, 120, 61)
    for x in range(0, 120, 3):  # a dotted line of single pixels
        bm.set(x, 57)
    return bm


def runs_image():
    """Long runs, 2700 wide: every make-up code of both colours, runs of
    2624 and more (several make-up codes) and every terminating code."""
    w = 2700
    bm = Bitmap(w, 46)
    rows = [[w], [0, w]]  # all white, all black
    for k in range(1, 41):
        white = 64 * k + k % 38
        black = 64 * (41 - k) + (3 * k) % 38
        rows.append([white, black])
    rows.append([n for i in range(1, 52) for n in (i, i)])
    rows.append([n for i in range(52, 64) for n in (i, i)] + [0, 64, 128, 0])
    rows.append([0, 2560, 64, 0, 0, 1728])
    rows.append([140, 2560])
    for y, runs in enumerate(rows):
        x = 0
        black = False
        for n in runs:
            for i in range(x, min(x + n, w)):
                bm.rows[y][i] = int(black)
            x += n
            black = not black
        for i in range(x, w):
            bm.rows[y][i] = int(black)
    assert len(rows) == bm.height
    return bm


def solid_image(width, height, v):
    bm = Bitmap(width, height)
    for row in bm.rows:
        row[:] = [v] * width
    return bm


def noise_image():
    """Random pixels, 96 x 40: every mode in short order."""
    rng = random.Random(1234)
    bm = Bitmap(96, 40)
    for y in range(40):
        p = 0.08 + 0.4 * y / 40
        for x in range(96):
            bm.rows[y][x] = int(rng.random() < p)
    return bm


# --- encoder ---------------------------------------------------------------

WHITE_TERM = (
    "00110101 000111 0111 1000 1011 1100 1110 1111 10011 10100 00111 01000 "
    "001000 000011 110100 110101 101010 101011 0100111 0001100 0001000 "
    "0010111 0000011 0000100 0101000 0101011 0010011 0100100 0011000 "
    "00000010 00000011 00011010 00011011 00010010 00010011 00010100 "
    "00010101 00010110 00010111 00101000 00101001 00101010 00101011 "
    "00101100 00101101 00000100 00000101 00001010 00001011 01010010 "
    "01010011 01010100 01010101 00100100 00100101 01011000 01011001 "
    "01011010 01011011 01001010 01001011 00110010 00110011 00110100").split()
WHITE_MAKEUP = (
    "11011 10010 010111 0110111 00110110 00110111 01100100 01100101 "
    "01101000 01100111 011001100 011001101 011010010 011010011 011010100 "
    "011010101 011010110 011010111 011011000 011011001 011011010 011011011 "
    "010011000 010011001 010011010 011000 010011011").split()
BLACK_TERM = (
    "0000110111 010 11 10 011 0011 0010 00011 000101 000100 0000100 "
    "0000101 0000111 00000100 00000111 000011000 0000010111 0000011000 "
    "0000001000 00001100111 00001101000 00001101100 00000110111 "
    "00000101000 00000010111 00000011000 000011001010 000011001011 "
    "000011001100 000011001101 000001101000 000001101001 000001101010 "
    "000001101011 000011010010 000011010011 000011010100 000011010101 "
    "000011010110 000011010111 000001101100 000001101101 000011011010 "
    "000011011011 000001010100 000001010101 000001010110 000001010111 "
    "000001100100 000001100101 000001010010 000001010011 000000100100 "
    "000000110111 000000111000 000000100111 000000101000 000001011000 "
    "000001011001 000000101011 000000101100 000001011010 000001100110 "
    "000001100111").split()
BLACK_MAKEUP = (
    "0000001111 000011001000 000011001001 000001011011 000000110011 "
    "000000110100 000000110101 0000001101100 0000001101101 0000001001010 "
    "0000001001011 0000001001100 0000001001101 0000001110010 0000001110011 "
    "0000001110100 0000001110101 0000001110110 0000001110111 0000001010010 "
    "0000001010011 0000001010100 0000001010101 0000001011010 0000001011011 "
    "0000001100100 0000001100101").split()
EXT_MAKEUP = (
    "00000001000 00000001100 00000001101 000000010010 000000010011 "
    "000000010100 000000010101 000000010110 000000010111 000000011100 "
    "000000011101 000000011110 000000011111").split()
EOL = "000000000001"
PASS = "0001"
HORIZ = "001"
VERT = {0: "1", 1: "011", 2: "000011", 3: "0000011",
        -1: "010", -2: "000010", -3: "0000010"}

assert len(WHITE_TERM) == 64 and len(BLACK_TERM) == 64
assert len(WHITE_MAKEUP) == 27 and len(BLACK_MAKEUP) == 27
assert len(EXT_MAKEUP) == 13


def run_code(n, black):
    """Make-up codes and terminating code for a run (as libtiff splits it)."""
    term = BLACK_TERM if black else WHITE_TERM
    makeup = BLACK_MAKEUP if black else WHITE_MAKEUP
    out = []
    while n >= 2624:
        out.append(EXT_MAKEUP[-1])
        n -= 2560
    if n >= 64:
        m = n // 64
        out.append(makeup[m - 1] if m <= 27 else EXT_MAKEUP[m - 28])
        n -= 64 * m
    out.append(term[n])
    return "".join(out)


def changes(row):
    """Columns where the colour differs from the pixel to the left (white
    left of the line)."""
    out = []
    prev = 0
    for x, v in enumerate(row):
        if v != prev:
            out.append(x)
            prev = v
    return out


def encode_1d(cur, width):
    out = []
    pos = 0
    black = False
    for c in cur + [width]:
        out.append(run_code(c - pos, black))
        pos = c
        black = not black
    return "".join(out)


def encode_2d(cur, ref, width):
    def after(lst, x):
        for v in lst:
            if v > x:
                return v
        return width

    out = []
    a0 = -1
    color = 0  # of a0
    while True:
        a1 = after(cur, a0)
        b1 = width
        for i, v in enumerate(ref):
            # Changes at even indices turn black; b1 turns to the colour
            # opposite a0's.
            if v > a0 and (i % 2 == 0) == (color == 0):
                b1 = v
                break
        b2 = after(ref, b1)
        if b2 < a1:
            out.append(PASS)
            a0 = b2
        elif abs(a1 - b1) <= 3:
            out.append(VERT[a1 - b1])
            a0 = a1
            color ^= 1
        else:
            a2 = after(cur, a1)
            out.append(HORIZ + run_code(a1 - max(a0, 0), color == 1)
                       + run_code(a2 - a1, color == 0))
            a0 = a2
        if a0 >= width:
            return "".join(out)


def pad_to_byte(bits):
    return bits + "0" * (-len(bits) % 8)


def to_bytes(bits):
    bits = pad_to_byte(bits)
    return bytes(int(bits[i:i + 8], 2) for i in range(0, len(bits), 8))


def encode(bm, kind):
    lines = [changes(row) for row in bm.rows]
    w = bm.width
    bits = []
    n = 0  # bits so far

    def put(s):
        nonlocal n
        bits.append(s)
        n += len(s)

    if kind == "g4":
        ref = []
        for cur in lines:
            put(encode_2d(cur, ref, w))
            ref = cur
        put(EOL + EOL)
    elif kind == "align.g4":
        ref = []
        for cur in lines:
            put(encode_2d(cur, ref, w))
            put("0" * (-n % 8))
            ref = cur
        put(EOL + EOL)
    elif kind == "fill.g3":
        for cur in lines:
            put("0" * ((4 - n) % 8))
            put(EOL)
            put(encode_1d(cur, w))
    elif kind in ("2d.g3", "2dfill.g3"):
        k, fill = (4, False) if kind == "2d.g3" else (2, True)
        ref = []
        for y, cur in enumerate(lines):
            one_d = y % k == 0
            if fill:
                put("0" * ((4 - n) % 8))
            put(EOL + ("1" if one_d else "0"))
            put(encode_1d(cur, w) if one_d else encode_2d(cur, ref, w))
            ref = cur
        if not fill:
            put((EOL + "1") * 6)
    elif kind == "mh.g3":
        for cur in lines:
            put(encode_1d(cur, w))
    elif kind == "rle.g3":
        for cur in lines:
            put(encode_1d(cur, w))
            put("0" * (-n % 8))
    else:
        raise ValueError(kind)
    return to_bytes("".join(bits))


# --- TIFF ------------------------------------------------------------------


def tiff_strip(path):
    """Returns (strip bytes, tags) of a single-strip TIFF."""
    with open(path, "rb") as f:
        data = f.read()
    endian = {b"II": "<", b"MM": ">"}[data[:2]]
    (ifd,) = struct.unpack(endian + "I", data[4:8])
    (count,) = struct.unpack(endian + "H", data[ifd:ifd + 2])
    sizes = {1: 1, 3: 2, 4: 4}
    formats = {1: "B", 3: "H", 4: "I"}
    tags = {}
    for i in range(count):
        entry = data[ifd + 2 + 12 * i:ifd + 14 + 12 * i]
        tag, typ, n = struct.unpack(endian + "HHI", entry[:8])
        if typ not in sizes:
            continue
        size = sizes[typ] * n
        raw = entry[8:8 + size] if size <= 4 else data[
            struct.unpack(endian + "I", entry[8:12])[0]:][:size]
        tags[tag] = list(struct.unpack(endian + formats[typ] * n, raw))
    offsets, counts = tags[273], tags[279]
    if len(offsets) != 1:
        raise ValueError("%s: expected one strip" % path)
    strip = data[offsets[0]:offsets[0] + counts[0]]
    if tags.get(266, [1])[0] == 2:  # FillOrder LSB first
        strip = bytes(int("{:08b}".format(b)[::-1], 2) for b in strip)
    if tags.get(262, [0])[0] != 0:
        raise ValueError("%s: expected min-is-white" % path)
    return strip, tags


def write_tiff(path, width, height, compression, strip, t4options=None):
    """A little-endian single-strip bilevel min-is-white TIFF."""
    entries = [
        (256, 4, width), (257, 4, height), (258, 3, 1),
        (259, 3, compression), (262, 3, 0), (273, 4, 8), (277, 3, 1),
        (278, 4, height), (279, 4, len(strip)),
    ]
    if t4options is not None:
        entries.append((292, 4, t4options))
    ifd = 8 + len(strip) + (len(strip) & 1)
    out = bytearray(b"II*\x00" + struct.pack("<I", ifd))
    out += strip + b"\x00" * (len(strip) & 1)
    out += struct.pack("<H", len(entries))
    for tag, typ, value in entries:
        fmt = "<HHIHH" if typ == 3 else "<HHII"
        out += struct.pack(fmt, tag, typ, 1, value, 0) if typ == 3 else \
            struct.pack(fmt, tag, typ, 1, value)
    out += struct.pack("<I", 0)
    with open(path, "wb") as f:
        f.write(out)


def magick(*args):
    subprocess.run(["magick"] + list(args), check=True)


# --- main ------------------------------------------------------------------


def main():
    images = {
        "text": text_image(),
        "runs": runs_image(),
        "white": solid_image(100, 20, 0),
        "black": solid_image(77, 9, 1),
        "noise": noise_image(),
    }
    with tempfile.TemporaryDirectory() as tmp:
        for name, bm in images.items():
            pbm = os.path.join(HERE, name + ".pbm")
            with open(pbm, "wb") as f:
                f.write(bm.pbm())
            outputs = {}

            # libtiff encodings, through magick.
            for kind, compress in (("g4", "Group4"), ("fill.g3", "Fax")):
                tif = os.path.join(tmp, "%s.%s.tif" % (name, kind))
                magick(pbm, "-define", "quantum:polarity=min-is-white",
                       "-define", "tiff:rows-per-strip=%d" % bm.height,
                       "-compress", compress, tif)
                strip, _ = tiff_strip(tif)
                ours = encode(bm, kind)
                if strip != ours:
                    sys.exit("%s.%s: encoder differs from libtiff" % (name, kind))
                outputs[kind] = strip

            # ImageMagick's own Group 3 encoder. It codes every line 1728
            # pixels wide, white right of the bitmap (and gets lines with
            # runs over 2560 pixels wrong), so only narrower bitmaps get one.
            if bm.width <= 1728:
                fax = os.path.join(tmp, name + ".fax")
                magick(pbm, "FAX:" + fax)
                with open(fax, "rb") as f:
                    outputs["im.g3"] = f.read()

            for kind in ("2d.g3", "2dfill.g3", "mh.g3", "rle.g3", "align.g4"):
                outputs[kind] = encode(bm, kind)

            # Check what libtiff can decode gives back the bitmap.
            checks = (("2d.g3", 3, 1), ("2dfill.g3", 3, 5), ("rle.g3", 2, None))
            for kind, compression, t4 in checks:
                tif = os.path.join(tmp, "%s.%s.check.tif" % (name, kind))
                back = os.path.join(tmp, "%s.%s.check.pbm" % (name, kind))
                write_tiff(tif, bm.width, bm.height, compression,
                           outputs[kind], t4)
                magick(tif, back)
                with open(back, "rb") as f:
                    width, height, rows = read_pbm(f.read())
                if (width, height, rows) != (bm.width, bm.height, bm.rows):
                    sys.exit("%s.%s: libtiff decodes it differently" % (name, kind))

            for kind, data in outputs.items():
                with open(os.path.join(HERE, "%s.%s" % (name, kind)), "wb") as f:
                    f.write(data)
            print("%s: %dx%d, %s" % (name, bm.width, bm.height, ", ".join(
                "%s %d" % (k, len(v)) for k, v in outputs.items())))


if __name__ == "__main__":
    main()
