#!/usr/bin/env python3
"""Builds the JBIG2 fixtures (T.88 as embedded in PDF, ISO 32000 7.4.7).

usage: make_jbig2_fixtures.py               regenerate the committed fixtures
       make_jbig2_fixtures.py --perf OUT.pdf write a large performance PDF

Everything is encoded here: an MQ arithmetic encoder (T.88 E.2, as jbig2enc
writes it), integer and symbol ID coding (A.2, A.3), generic and generic
refinement region coding (6.2, 6.3, with typical prediction, and the
extended template of amendment 2), MMR (T.6,
with the Group 4 encoder of tests/fixtures/images/ccitt/make.py), the
standard Huffman tables B.1-B.15 and table segments (B.2), symbol
dictionaries (6.5), text regions (6.4), pattern dictionaries and halftone
regions (6.6, 6.7), colour palettes and coloured regions (amendment 3). A
model of the decoder composes the page from what was encoded (a coloured
region as a PDF filter delivers it: one bit per pixel, see colour below). Each stream is then decoded with jbig2dec (the decoder in
Ghostscript) or, where jbig2dec gets the feature wrong, with poppler's
pdfimages from a one-image PDF; the result must equal the model's page.
Missing tools are skipped with a notice. Random content uses fixed seeds,
so the outputs are the same on every run.

Outputs, in tests/fixtures/images/jbig2/:
  NAME.jb2        a PDF-embedded page stream: the segments of one page, in
                  sequential order, without file header, end-of-page or
                  end-of-file segments
  NAME.glob.jb2   its /JBIG2Globals stream (only some fixtures)
  NAME.pbm        the expected page, P4, 1 = black, the size of the page
                  information segment (for the striped page of unknown
                  height, up to the last end-of-stripe row)
  ints.jb2        raw MQ data, see below
and tests/fixtures/render/jbig2.pdf for scripts/render-compare.py.

Fixtures; generic regions are immediate (38) unless noted, and the page
information flags say whether a page has refinements, intermediate regions
or regions overriding its combination operator. Checked with jbig2dec
unless noted.
  generic-t0          template 0, nominal AT pixels, no TPGDON
  generic-t0-tpgdon   template 0, TPGDON, noise with repeated and blank rows
  generic-t0-at       template 0, AT (-5,0) (4,-1) (-3,-3) (6,-2), TPGDON
  generic-t1          template 1, AT (-2,-3), TPGDON
  generic-t2          template 2, AT (-4,-1), TPGDON
  generic-t3          template 3, AT (-6,0), TPGDON
  generic-nominal     templates 1, 2 and 3 with nominal AT pixels and TPGDON,
                      three regions on one page
  generic-mmr         MMR ending with EOFB
  generic-mmr-noeofb  MMR without EOFB
  generic-unknown     data length 0xFFFFFFFF: arithmetic data (template 1,
                      TPGDON) ending 0xFF 0xAC, then the row count
  generic-unknown-mmr the same with MMR data (with EOFB), 0x00 0x00, row count
  generic-lossless    immediate lossless generic region (39), template 2
  generic-ext         checked by no decoder (jbig2dec does not implement
                      it): the extended template (EXTTEMPLATE, 12 AT
                      pixels) on a halftone screen, TPGDON, the AT pixels
                      at the screen's period, at the ends of their range
                      (-128,0) (127,-1) (0,-128), on the fixed pixel
                      (-1,-1) and two on the same place
  generic-ext-regions checked by no decoder: the extended template in an
                      intermediate region (36) refined by a refinement
                      region, in a lossless region (39) at the nominal
                      places, and in a region of unknown length whose AT
                      pixel (-1,-84) is coded 0xFF 0xAC like the end
                      marker; a template 0 region of unknown length with
                      the same AT pixel
  page-combine        page default pixel 1 and combination operator
                      overridden; REPLACE, OR, AND, XOR, XNOR regions (one
                      MMR) at offsets, some partly outside the page
  page-striped        page height 0xFFFFFFFF, striped (at most 32 rows), a
                      region per stripe, end-of-stripe rows 31, 63 and 79
  refine-t0           intermediate text region (4) refined by an immediate
                      refinement region (42), template 0, AT (-2,-1) (1,-2),
                      TPGRON (jbig2dec does not implement intermediate
                      generic regions, 36)
  refine-t1           the same with template 1, no TPGRON
  refine-page         refinement regions with no referred segment refine the
                      page (template 0 with AT (-1,-2) (2,1) and TPGRON,
                      then template 1); they cover the page from (0,0), as
                      jbig2dec takes the whole page as the reference at the
                      region's origin
  refine-intermediate intermediate refinement region (40) of the page,
                      template 0, refined by an immediate one, template 1
  text-arith          arithmetic dictionary (template 2) in the globals and
                      eight arithmetic text regions: every REFCORNER with
                      TRANSPOSED 0 and 1, LOG2SBSTRIPS 0-3, SBDSOFFSET -16..15,
                      SBCOMBOP OR/XOR/AND, SBDEFPIXEL 1, a lossless text
                      region (7), symbols partly outside the regions
  text-refine         arithmetic text regions with refined instances (RDW,
                      RDH, RDX, RDY of both signs), templates 0 with AT and
                      1, symbols coded with template 0 and four AT pixels
  text-huffman        Huffman dictionary (B.4, B.2, B.1, uncompressed
                      collective bitmaps) in the globals and three Huffman
                      text regions with FS/DS/DT tables B.6/B.8/B.11,
                      B.7/B.9/B.12 and B.6/B.10/B.13, a value on every line
                      of each table (instances far outside the region for
                      the range lines), symbol ID tables using run codes
                      32, 33 and 34
  text-huffman-refine checked with poppler: Huffman text regions with
                      refined instances (BMSIZE, then arithmetic data):
                      template 0 with AT (-1,-2) (2,1) and B.14, template 1
                      and B.15, RSIZE B.1
  symdict-huffman     two Huffman dictionaries: B.4/B.2 with MMR collective
                      bitmaps (with EOFB), every line of both tables used;
                      B.5/B.3 with MMR without EOFB, input symbols from the
                      first, heights and widths decreasing (negative DH and
                      DW, the range lines), BMSIZE over 271, exporting some
                      input and some new symbols; a Huffman text region
                      (B.7, B.9, B.12) referring to both
  huffman-custom      table segments (53) for a dictionary's DH, DW and
                      BMSIZE (two dictionaries, uncompressed and MMR, the
                      second exporting the first's symbols too) and a text
                      region's FS, DS and DT: a line with PREFLEN 0, DT 0,
                      lower and upper range lines, HTPS and HTRS wider than
                      needed
  symdict-refagg      arithmetic refinement/aggregate dictionary (SDREFAGG,
                      refinement template 0 with AT): refinements of input
                      symbols and of its own (REFAGGNINST 1), aggregates of
                      input letters and of its own symbols; no refined
                      instance in an aggregate, as jbig2dec does not pass
                      SDRAT on to them
  symdict-refagg-huff checked with poppler: Huffman refinement/aggregate
                      dictionary (B.5, B.3, a table segment for REFAGGNINST)
                      with refined instances in aggregates, and a Huffman
                      text region with refinement (template 0) using table
                      segments for RDW, RDH, RDX, RDY and RSIZE; the region
                      refers to six segments (long form)
  symdict-chain       letters in the globals; a refinement/aggregate
                      dictionary (template 1, refined instances in
                      aggregates) exporting half its input; a generic
                      dictionary (template 3, AT (-3,-1)) exporting some
                      input symbols (export runs of length 0); a dictionary
                      of two input dictionaries with no new symbols
  symdict-context     checked by no decoder (jbig2dec does not implement
                      it, poppler never reuses the contexts): dictionaries
                      retaining and using bitmap coding contexts
  segments            an ASCII comment and an unknown non-necessary
                      extension (62), a profiles segment (52), a dictionary
                      with page association 0 in the page stream, 4-byte
                      page association fields, segment numbers above 256
                      and 65536 (2- and 4-byte referred-to numbers), a text
                      region referring to seven dictionaries (long form,
                      one byte of retention flags) and last a colour
                      palette (54; jbig2dec stops there)
  segments-long       checked with poppler: a text region referring to nine
                      dictionaries (two bytes of retention flags; jbig2dec
                      reads floor((n + 1) / 8) bytes)
  halftone-arith      pattern dictionaries (arithmetic, templates 0 and 1)
                      and halftone regions: a grid rotated by 30 degrees
                      with HENABLESKIP (template 0, HCOMBOP OR) and an
                      axis-aligned one with overlapping patterns (template
                      2, HCOMBOP REPLACE) in a lossless region (23)
  halftone-defpixel   checked with poppler (jbig2dec fills HDEFPIXEL 1 with
                      bytes of value 1): HDEFPIXEL 1 with HCOMBOP XOR, XNOR
  halftone-mmr        MMR pattern dictionary and halftone region (each bit
                      plane ends with EOFB), HCOMBOP XOR, region XOR onto
                      a generic region
  halftone-refine     checked with poppler (jbig2dec draws intermediate
                      halftone regions on the page): an intermediate
                      halftone region (20) refined by a refinement region
  colour              checked by no decoder (jbig2dec gives up on coloured
                      pages, poppler ignores the colour extension): a page
                      that may hold coloured regions (default pixel 1,
                      ignored), colour palettes (54), coloured generic
                      regions (arithmetic and MMR, their colour ID last)
                      and a coloured arithmetic text region (overlapping
                      instances, its colour section last) over and under
                      plain regions. The arithmetic data of the coloured
                      regions ends without the end marker, as low as a
                      decoder reading 1 bits past the end allows, so that
                      a decoder reading the colour ID or section as data
                      goes wrong. The model: colours are dropped, a
                      coloured region's 1 pixels go onto the page (its
                      background is transparent), a coloured text region
                      draws its instances with REPLACE.

ints.jb2 is raw MQ data (no segments). One IAx context table (512 contexts,
all starting at index 0, MPS 0) codes the integers
  0, 1, -1, 2, 3, -3, 4, 19, -19, 20, 83, -83, 84, 339, -339, 340, 4435,
  -4435, 4436, 65535, -65535, 1000000, -1000000, 2147483647, -2147483647,
  OOB, 7, OOB
then, continuing the same MQ data, a fresh IAID table for SBSYMCODELEN 5
(64 contexts) codes the symbol IDs 0, 31, 17, 1, 30, and a fresh IAID table
for SBSYMCODELEN 1 (4 contexts) codes 1, 0, 1; then the encoder is flushed
(ending 0xFF 0xAC). The script decodes it back with a separate MQ decoder.

jbig2.pdf (render fixture, no fonts): every image is drawn at 0.72 pt per
pixel at multiples of 0.72 pt, so at 100 dpi it maps 1:1 to device pixels,
in a thin gray frame. JBIG2 1 pixels are black. Page 1: the generic
fixtures (templates 0-3 with TPGDON, MMR, unknown length, lossless) and
generic-t0 with /Decode [1 0]. Page 2: symdict-chain (globals) plain, with
/Filter [/FlateDecode /JBIG2Decode] and /DecodeParms [null <<..>>], and as
an /ImageMask filled blue; huffman-custom with its globals' segments in the
page stream (no /JBIG2Globals) and with /JBIG2Globals; text-refine;
symdict-refagg. Page 3: halftone-mmr, refine-t1, refine-intermediate,
page-striped. Only streams that both jbig2dec and poppler decode exactly
are used. The script renders it with gs (every image must match its
model) and pdftoppm (no messages; it smooths images, so pixels differ).

--perf OUT.pdf writes two 2550x3300 pages (300 dpi letter) of text set
from 260 symbols of 25-36 pixels (four noisy variants of each character),
about 4000 instances: a symbol dictionary in /JBIG2Globals and one
arithmetic text region, then the same page as one generic region
(template 0, TPGDON). Not committed.

Needs Python 3 (standard library only); jbig2dec, gs, pdftoppm and
pdfimages for the checks. Run: python3 scripts/make_jbig2_fixtures.py
"""

import argparse
import importlib.util
import math
import os
import random
import shutil
import struct
import subprocess
import tempfile
import time
import zlib

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
OUT_DIR = os.path.join(ROOT, "tests", "fixtures", "images", "jbig2")
PDF_PATH = os.path.join(ROOT, "tests", "fixtures", "render", "jbig2.pdf")


def _load_ccitt():
    path = os.path.join(ROOT, "tests", "fixtures", "images", "ccitt", "make.py")
    spec = importlib.util.spec_from_file_location("ccitt_make", path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


ccitt = _load_ccitt()

# ------------------------------------------------------------------ bitmaps


class Bitmap:
    """Rows of 0/1 ints, 1 = black."""

    def __init__(self, w, h, fill=0):
        self.w = w
        self.h = h
        self.rows = [[fill] * w for _ in range(h)]

    @classmethod
    def from_rows(cls, rows, w=None):
        bm = cls(w if w is not None else (len(rows[0]) if rows else 0), len(rows))
        bm.rows = [list(r) for r in rows]
        return bm

    def get(self, x, y):
        if 0 <= x < self.w and 0 <= y < self.h:
            return self.rows[y][x]
        return 0

    def set(self, x, y, v=1):
        if 0 <= x < self.w and 0 <= y < self.h:
            self.rows[y][x] = v

    def rect(self, x0, y0, x1, y1, v=1):
        for y in range(max(0, y0), min(self.h, y1)):
            row = self.rows[y]
            for x in range(max(0, x0), min(self.w, x1)):
                row[x] = v

    def copy(self):
        return Bitmap.from_rows(self.rows, self.w)

    def crop(self, x, y, w, h):
        out = Bitmap(w, h)
        for j in range(h):
            for i in range(w):
                out.rows[j][i] = self.get(x + i, y + j)
        return out

    def __eq__(self, other):
        return self.w == other.w and self.h == other.h and self.rows == other.rows

    def pbm(self):
        out = bytearray(b"P4\n%d %d\n" % (self.w, self.h))
        for row in self.rows:
            out += pack_row(row)
        return bytes(out)

    def packed(self):
        return b"".join(pack_row(r) for r in self.rows)

    def black(self):
        return sum(sum(r) for r in self.rows)


def pack_row(row):
    out = bytearray((len(row) + 7) // 8)
    for x, v in enumerate(row):
        if v:
            out[x >> 3] |= 0x80 >> (x & 7)
    return bytes(out)


def read_pbm(data):
    w, h, rows = ccitt.read_pbm(data)
    bm = Bitmap(w, h)
    bm.rows = rows
    return bm


OP_OR, OP_AND, OP_XOR, OP_XNOR, OP_REPLACE = range(5)


def combine(d, s, op):
    if op == OP_OR:
        return d | s
    if op == OP_AND:
        return d & s
    if op == OP_XOR:
        return d ^ s
    if op == OP_XNOR:
        return 1 - (d ^ s)
    return s


def compose(dst, src, x, y, op):
    """Draws src onto dst at (x, y), clipped, with a combination operator."""
    for j in range(src.h):
        dy = y + j
        if not 0 <= dy < dst.h:
            continue
        drow = dst.rows[dy]
        srow = src.rows[j]
        for i in range(src.w):
            dx = x + i
            if 0 <= dx < dst.w:
                drow[dx] = combine(drow[dx], srow[i], op)


# --------------------------------------------------------------------- font

UPPER = {
    "A": "01110 10001 10001 11111 10001 10001 10001",
    "B": "11110 10001 10001 11110 10001 10001 11110",
    "C": "01110 10001 10000 10000 10000 10001 01110",
    "D": "11110 10001 10001 10001 10001 10001 11110",
    "E": "11111 10000 10000 11110 10000 10000 11111",
    "F": "11111 10000 10000 11110 10000 10000 10000",
    "G": "01110 10001 10000 10111 10001 10001 01111",
    "H": "10001 10001 10001 11111 10001 10001 10001",
    "I": "01110 00100 00100 00100 00100 00100 01110",
    "J": "00111 00010 00010 00010 00010 10010 01100",
    "K": "10001 10010 10100 11000 10100 10010 10001",
    "L": "10000 10000 10000 10000 10000 10000 11111",
    "M": "10001 11011 10101 10101 10001 10001 10001",
    "N": "10001 10001 11001 10101 10011 10001 10001",
    "O": "01110 10001 10001 10001 10001 10001 01110",
    "P": "11110 10001 10001 11110 10000 10000 10000",
    "Q": "01110 10001 10001 10001 10101 10010 01101",
    "R": "11110 10001 10001 11110 10100 10010 10001",
    "S": "01111 10000 10000 01110 00001 00001 11110",
    "T": "11111 00100 00100 00100 00100 00100 00100",
    "U": "10001 10001 10001 10001 10001 10001 01110",
    "V": "10001 10001 10001 10001 10001 01010 00100",
    "W": "10001 10001 10001 10101 10101 10101 01010",
    "X": "10001 10001 01010 00100 01010 10001 10001",
    "Y": "10001 10001 01010 00100 00100 00100 00100",
    "Z": "11111 00001 00010 00100 01000 10000 11111",
    "0": "01110 10001 10011 10101 11001 10001 01110",
    "1": "00100 01100 00100 00100 00100 00100 01110",
    "2": "01110 10001 00001 00010 00100 01000 11111",
    "3": "11110 00001 00001 01110 00001 00001 11110",
    "4": "00010 00110 01010 10010 11111 00010 00010",
    "5": "11111 10000 11110 00001 00001 10001 01110",
    "6": "00110 01000 10000 11110 10001 10001 01110",
    "7": "11111 00001 00010 00100 01000 01000 01000",
    "8": "01110 10001 10001 01110 10001 10001 01110",
    "9": "01110 10001 10001 01111 00001 00010 01100",
}

# Lower case: (first row, rows) on a 9-row grid whose baseline is row 6.
LOWER = {
    "a": (2, "01110 00001 01111 10001 01111"),
    "b": (0, "10000 10000 10110 11001 10001 10001 11110"),
    "c": (2, "01110 10000 10000 10001 01110"),
    "d": (0, "00001 00001 01101 10011 10001 10001 01111"),
    "e": (2, "01110 10001 11111 10000 01110"),
    "f": (0, "00110 01001 01000 11100 01000 01000 01000"),
    "g": (2, "01111 10001 10001 01111 00001 10001 01110"),
    "h": (0, "10000 10000 10110 11001 10001 10001 10001"),
    "i": (0, "00100 00000 01100 00100 00100 00100 01110"),
    "j": (0, "00010 00000 00110 00010 00010 00010 00010 10010 01100"),
    "k": (0, "10000 10000 10010 10100 11000 10100 10010"),
    "l": (0, "01100 00100 00100 00100 00100 00100 01110"),
    "m": (2, "11010 10101 10101 10001 10001"),
    "n": (2, "10110 11001 10001 10001 10001"),
    "o": (2, "01110 10001 10001 10001 01110"),
    "p": (2, "11110 10001 10001 11110 10000 10000 10000"),
    "q": (2, "01101 10011 10001 01111 00001 00001 00001"),
    "r": (2, "10110 11001 10000 10000 10000"),
    "s": (2, "01111 10000 01110 00001 11110"),
    "t": (0, "01000 01000 11100 01000 01000 01001 00110"),
    "u": (2, "10001 10001 10001 10011 01101"),
    "v": (2, "10001 10001 10001 01010 00100"),
    "w": (2, "10001 10001 10101 10101 01010"),
    "x": (2, "10001 01010 00100 01010 10001"),
    "y": (2, "10001 10001 10001 01111 00001 10001 01110"),
    "z": (2, "11111 00010 00100 01000 11111"),
    ".": (5, "11 11"),
    ",": (5, "11 11 01 10"),
    "-": (3, "1111"),
}


def glyph_rows(ch):
    """(first row on the 9-row grid, rows of the glyph)."""
    if ch in UPPER:
        return 0, UPPER[ch].split()
    top, rows = LOWER[ch]
    return top, rows.split()


def glyph(ch, scale=1, bold=False):
    """The glyph's bitmap scaled up, and its first row (baseline grid)."""
    top, rows = glyph_rows(ch)
    w = len(rows[0]) * scale + (1 if bold else 0)
    bm = Bitmap(w, len(rows) * scale)
    for gy, line in enumerate(rows):
        for gx, bit in enumerate(line):
            if bit == "1":
                bm.rect(gx * scale, gy * scale, (gx + 1) * scale + (1 if bold else 0), (gy + 1) * scale)
    return bm, top * scale


def noisy(bm, rng, flips):
    """Flips a few pixels next to edges (scanner noise)."""
    out = bm.copy()
    for _ in range(flips):
        for _ in range(20):
            x, y = rng.randrange(bm.w), rng.randrange(bm.h)
            v = bm.rows[y][x]
            if any(bm.get(x + dx, y + dy) != v for dx, dy in ((1, 0), (-1, 0), (0, 1), (0, -1))):
                out.rows[y][x] ^= 1
                break
    return out


def draw_text(bm, x, y, text, scale, bold=False):
    """Draws text with its top-of-capitals line at y; returns the end x."""
    for ch in text:
        if ch == " ":
            x += 4 * scale
            continue
        g, top = glyph(ch, scale, bold)
        compose(bm, g, x, y + top, OP_OR)
        x += g.w + scale
    return x


def text_picture(w, h, lines, scale, seed=1, extra=True):
    """Text-like content: lines of text plus a few rules and a disc."""
    bm = Bitmap(w, h)
    y = 2
    for line in lines:
        draw_text(bm, 3, y, line, scale)
        y += 11 * scale
    if extra:
        rng = random.Random(seed)
        for x in range(w):
            bm.set(x, h - 4 + (x * 3 // w))
        cx, cy, r = w - 18, h - 16, 9
        for yy in range(cy - r, cy + r + 1):
            for xx in range(cx - r, cx + r + 1):
                if (xx - cx) ** 2 + (yy - cy) ** 2 <= r * r:
                    bm.set(xx, yy)
        for _ in range(w * h // 300):
            bm.set(rng.randrange(w), rng.randrange(h))
    return bm


def noise_picture(w, h, seed):
    """Noise with repeated rows and blank rows (for typical prediction)."""
    rng = random.Random(seed)
    bm = Bitmap(w, h)
    y = 0
    while y < h:
        kind = rng.randrange(4)
        n = rng.randrange(1, 6)
        p = rng.choice((0.05, 0.2, 0.5))
        row = [int(rng.random() < p) for _ in range(w)] if kind else [0] * w
        for _ in range(n):
            if y < h:
                bm.rows[y] = list(row)
                y += 1
    return bm


def screen_picture(w, h, period, seed):
    """A clustered-dot halftone screen at 45 degrees of a smooth gray
    image, with a little noise: what the extended template is for."""
    rng = random.Random(seed)
    bm = Bitmap(w, h)
    for y in range(h):
        for x in range(w):
            g = 0.1 + 0.8 * x / w * (0.75 + 0.25 * math.sin(y / 7.0 + seed))
            u = (x + y) % period - (period - 1) / 2
            v = (x - y) % period - (period - 1) / 2
            if (u * u + v * v) / 2 <= g * period * period / 2 / math.pi or rng.random() < 0.01:
                bm.rows[y][x] = 1
    return bm


def shapes_picture(w, h, seed):
    """Discs, rings and diagonals."""
    rng = random.Random(seed)
    bm = Bitmap(w, h)
    for _ in range(6):
        cx, cy, r = rng.randrange(w), rng.randrange(h), rng.randrange(4, 20)
        ring = rng.random() < 0.5
        for y in range(cy - r, cy + r + 1):
            for x in range(cx - r, cx + r + 1):
                d = (x - cx) ** 2 + (y - cy) ** 2
                if d <= r * r and (not ring or d >= (r - 3) ** 2):
                    bm.set(x, y)
    for k in range(0, w + h, 23):
        for t in range(min(w, h)):
            bm.set(k - t, t)
    return bm


# ------------------------------------------------------------- MQ encoder

# Qe, NMPS, NLPS, SWITCH (T.88 Table E.1).
QE = [
    (0x5601, 1, 1, 1), (0x3401, 2, 6, 0), (0x1801, 3, 9, 0), (0x0AC1, 4, 12, 0),
    (0x0521, 5, 29, 0), (0x0221, 38, 33, 0), (0x5601, 7, 6, 1), (0x5401, 8, 14, 0),
    (0x4801, 9, 14, 0), (0x3801, 10, 14, 0), (0x3001, 11, 17, 0), (0x2401, 12, 18, 0),
    (0x1C01, 13, 20, 0), (0x1601, 29, 21, 0), (0x5601, 15, 14, 1), (0x5401, 16, 14, 0),
    (0x5101, 17, 15, 0), (0x4801, 18, 16, 0), (0x3801, 19, 17, 0), (0x3401, 20, 18, 0),
    (0x3001, 21, 19, 0), (0x2801, 22, 19, 0), (0x2401, 23, 20, 0), (0x2201, 24, 21, 0),
    (0x1C01, 25, 22, 0), (0x1801, 26, 23, 0), (0x1601, 27, 24, 0), (0x1401, 28, 25, 0),
    (0x1201, 29, 26, 0), (0x1101, 30, 27, 0), (0x0AC1, 31, 28, 0), (0x09C1, 32, 29, 0),
    (0x08A1, 33, 30, 0), (0x0521, 34, 31, 0), (0x0441, 35, 32, 0), (0x02A1, 36, 33, 0),
    (0x0221, 37, 34, 0), (0x0141, 38, 35, 0), (0x0111, 39, 36, 0), (0x0085, 40, 37, 0),
    (0x0049, 41, 38, 0), (0x0025, 42, 39, 0), (0x0015, 43, 40, 0), (0x0009, 44, 41, 0),
    (0x0005, 45, 42, 0), (0x0001, 45, 43, 0), (0x5601, 46, 46, 0),
]


class Contexts:
    """Adaptive probability states: index into QE and the MPS per context."""

    def __init__(self, n):
        self.i = bytearray(n)
        self.mps = bytearray(n)


class MQ:
    """The MQ encoder of T.88 E.2 (software conventions, as in jbig2enc)."""

    def __init__(self, log=False):
        self.a = 0x8000
        self.c = 0
        self.ct = 12
        self.bp = -1
        self.b = 0
        self.out = bytearray()
        # The decisions coded, for short_flush.
        self.log = [] if log else None

    def encode(self, cx, i, d):
        if self.log is not None:
            self.log.append((cx, i, d))
        st = cx.i[i]
        qe, nmps, nlps, switch = QE[st]
        if d == cx.mps[i]:
            self.a -= qe
            if self.a & 0x8000:
                self.c += qe
                return
            if self.a < qe:
                self.a = qe
            else:
                self.c += qe
            cx.i[i] = nmps
        else:
            self.a -= qe
            if self.a < qe:
                self.c += qe
            else:
                self.a = qe
            if switch:
                cx.mps[i] ^= 1
            cx.i[i] = nlps
        # RENORME
        while True:
            self.a <<= 1
            self.c <<= 1
            self.ct -= 1
            if self.ct == 0:
                self._byteout()
            if self.a & 0x8000:
                break

    def _emit(self):
        if self.bp >= 0:
            self.out.append(self.b)

    def _byteout(self):
        if self.b != 0xFF:
            if self.c < 0x8000000:
                self._lblock()
                return
            # Carry into B; the carry bit leaves C either way.
            self.b += 1
            self.c &= 0x7FFFFFF
            if self.b != 0xFF:
                self._lblock()
                return
        self._emit()
        self.b = self.c >> 20
        self.bp += 1
        self.c &= 0xFFFFF
        self.ct = 7

    def _lblock(self):
        self._emit()
        self.b = self.c >> 19
        self.bp += 1
        self.c &= 0x7FFFF
        self.ct = 8

    def flush(self, marker=True):
        """Ends the data: SETBITS, two byte-outs, then 0xFF 0xAC. Without
        the marker a decoder reads 1 bits past the end, as at a marker."""
        tempc = self.c + self.a
        self.c |= 0xFFFF
        if self.c >= tempc:
            self.c -= 0x8000
        self.c <<= self.ct
        self._byteout()
        self.c <<= self.ct
        self._byteout()
        self._emit()
        if marker:
            if self.b != 0xFF:
                self.out.append(0xFF)
            self.out.append(0xAC)
        return bytes(self.out)


def mq_self_test():
    """Codes random decisions in a few contexts (with long runs, carries
    and 0xFF bytes) and decodes them with MQDecoder."""
    rng = random.Random(88)
    for n, p in ((3000, 0.5), (5000, 0.02), (5000, 0.98), (2000, 0.2)):
        bits = [(k % 4, 1 if rng.random() < p else 0) for k in range(n)]
        for marker in (True, False):
            mq = MQ()
            cx = Contexts(4)
            for i, d in bits:
                mq.encode(cx, i, d)
            dec = MQDecoder(mq.flush(marker))
            cx = Contexts(4)
            if [dec.decode(cx, i) for i, _ in bits] != [d for _, d in bits]:
                raise SystemExit("MQ self-test failed (n=%d, p=%r, marker %r)" % (n, p, marker))


def decodes_as_coded(mq, data):
    """Whether the MQ decoder, reading 1 bits past the end of data, makes
    the decisions mq coded."""
    dec = MQDecoder(data)
    fresh = {}
    for cx, i, d in mq.log:
        if dec.decode(fresh.setdefault(id(cx), Contexts(len(cx.i))), i) != d:
            return False
    return True


def short_flush(mq, tail):
    """The data of mq (made with log=True) ending as low in the final
    interval as a decoder that reads 1 bits past the end of the data (as at
    a marker) allows: no end marker, no bytes it can do without, and the
    last byte as small as it can be. What follows the data, `tail`, then
    changes the last decisions of a decoder that reads it as data; checks
    that it does."""
    data = mq.flush(marker=False)
    while data and decodes_as_coded(mq, data[:-1]):
        data = data[:-1]
    # The smallest last byte (larger ones decode as coded up to a point).
    lo, hi = 0, data[-1]
    while lo < hi:
        mid = (lo + hi) // 2
        if decodes_as_coded(mq, data[:-1] + bytes([mid])):
            hi = mid
        else:
            lo = mid + 1
    data = data[:-1] + bytes([hi])
    assert decodes_as_coded(mq, data) and not decodes_as_coded(mq, data + tail), "the tail changes nothing"
    return data


def ext_self_test():
    """The extended template with its AT pixels at their nominal places
    codes exactly as template 0 does (the context bits are the same)."""
    bm = mixed_picture(70, 40, 5)
    out = []
    for ext in (False, True):
        mq = MQ()
        encode_generic(mq, gb_ctx(0), bm, 0, tpgdon=True, ext=ext)
        out.append(mq.flush())
    if out[0] != out[1]:
        raise SystemExit("extended template self-test failed")


# --------------------------------------------- integer and symbol-ID coding

INT_RANGES = [(0, 2, (0,)), (4, 4, (1, 0)), (20, 6, (1, 1, 0)), (84, 8, (1, 1, 1, 0)),
              (340, 12, (1, 1, 1, 1, 0)), (4436, 32, (1, 1, 1, 1, 1))]


def ia_ctx():
    return Contexts(512)


def encode_int(mq, cx, v):
    """Integer arithmetic coding (A.2); None is OOB."""
    prev = 1

    def bit(d):
        nonlocal prev
        mq.encode(cx, prev, d)
        prev = ((prev << 1) | d) if prev < 256 else ((((prev << 1) | d) & 511) | 256)

    if v is None:
        s, mag = 1, 0
    elif v < 0:
        s, mag = 1, -v
    else:
        s, mag = 0, v
    bit(s)
    for lo, nbits, prefix in reversed(INT_RANGES):
        if mag >= lo:
            break
    assert mag - lo < (1 << nbits)
    for d in prefix:
        bit(d)
    for k in range(nbits - 1, -1, -1):
        bit(((mag - lo) >> k) & 1)


def iaid_ctx(codelen):
    return Contexts(1 << (codelen + 1))


def encode_iaid(mq, cx, codelen, v):
    prev = 1
    for k in range(codelen - 1, -1, -1):
        d = (v >> k) & 1
        mq.encode(cx, prev, d)
        prev = (prev << 1) | d


def ceil_log2(n):
    k = 0
    while (1 << k) < n:
        k += 1
    return k


# ------------------------------------------------------ generic regions

# Template pixels (dx, dy) by context bit; None marks the AT pixels, which
# fill those bits in order A1, A2, ... (jbig2dec's unoptimised decoders).
GEN_TEMPLATES = {
    0: [(-1, 0), (-2, 0), (-3, 0), (-4, 0), None, (2, -1), (1, -1), (0, -1), (-1, -1), (-2, -1),
        None, None, (1, -2), (0, -2), (-1, -2), None],
    1: [(-1, 0), (-2, 0), (-3, 0), None, (2, -1), (1, -1), (0, -1), (-1, -1), (-2, -1),
        (2, -2), (1, -2), (0, -2), (-1, -2)],
    2: [(-1, 0), (-2, 0), None, (1, -1), (0, -1), (-1, -1), (-2, -1), (1, -2), (0, -2), (-1, -2)],
    3: [(-1, 0), (-2, 0), (-3, 0), (-4, 0), None, (1, -1), (0, -1), (-1, -1), (-2, -1), (-3, -1)],
}
NOMINAL_AT = {0: [(3, -1), (-3, -1), (2, -2), (-2, -2)], 1: [(3, -1)], 2: [(2, -1)], 3: [(2, -1)]}
SLTP_CX = {0: 0x9B25, 1: 0x0795, 2: 0x00E5, 3: 0x0195}

# The extended template (EXTTEMPLATE, T.88 Amd.2 Figure 3(b)): template 0's
# sixteen pixels with twelve of them adaptive, by context bit in raster
# order as for template 0 (so SLTP's context is 0x9B25 here too); k is the
# AT pixel Ak. With A1-A12 at their nominal places (Table 5) the context
# is template 0's.
EXT_TEMPLATE = [(-1, 0), 1, 7, 8, 10, 6, (1, -1), (0, -1), (-1, -1), 3, 12, 9, 5, 2, 4, 11]
NOMINAL_EXT_AT = [(-2, 0), (0, -2), (-2, -1), (-1, -2), (1, -2), (2, -1), (-3, 0), (-4, 0), (2, -2), (3, -1),
                  (-2, -2), (-3, -1)]


def template_pixels(template, at, ext=False):
    at = list(at)
    for dx, dy in at:
        assert -128 <= dx <= 127 and -128 <= dy <= 0 and (dy < 0 or dx < 0), (dx, dy)
    if ext:
        assert template == 0 and len(at) == 12
        return [(p if isinstance(p, tuple) else at[p - 1]) + (bit,) for bit, p in enumerate(EXT_TEMPLATE)]
    assert len(at) == len(NOMINAL_AT[template])
    out = []
    for bit, p in enumerate(GEN_TEMPLATES[template]):
        out.append((at.pop(0) if p is None else p) + (bit,))
    return out


def gb_ctx(template):
    return Contexts(1 << 16)


def at_bytes(at):
    return b"".join(struct.pack(">bb", dx, dy) for dx, dy in at)


def encode_generic(mq, cx, bm, template, at=None, tpgdon=False, skip=None, ext=False):
    """Generic region coding (6.2.5); `skip` marks pixels that are not coded
    (they must be 0); `ext` is the extended template."""
    if at is None:
        at = NOMINAL_EXT_AT if ext else NOMINAL_AT[template]
    if template == 0 and not ext and list(at) == NOMINAL_AT[0] and skip is None:
        return _encode_generic_t0(mq, cx, bm, tpgdon)
    pix = template_pixels(template, at, ext)
    w, h = bm.w, bm.h
    pad = 132
    zero = [0] * (w + 2 * pad)
    padded = [[0] * pad + r + [0] * pad for r in bm.rows]
    ltp = 0
    prev_row = [0] * w
    for y in range(h):
        row = bm.rows[y]
        if tpgdon:
            same = int(row == prev_row)
            mq.encode(cx, SLTP_CX[template], same ^ ltp)
            ltp = same
            prev_row = row
            if ltp:
                continue
        refs = [(padded[y + dy] if y + dy >= 0 else zero, dx + pad, bit) for dx, dy, bit in pix]
        srow = skip[y] if skip is not None else None
        for x in range(w):
            if srow is not None and srow[x]:
                assert row[x] == 0
                continue
            c = 0
            for r, off, bit in refs:
                c |= r[x + off] << bit
            mq.encode(cx, c, row[x])


def _encode_generic_t0(mq, cx, bm, tpgdon):
    """Template 0 with nominal AT pixels, with sliding windows (fast)."""
    w, h = bm.w, bm.h
    zero = [0] * (w + 8)
    padded = [r + [0] * 8 for r in bm.rows]
    enc = mq.encode
    ltp = 0
    prev_row = [0] * w
    for y in range(h):
        row = bm.rows[y]
        if tpgdon:
            same = int(row == prev_row)
            enc(cx, 0x9B25, same ^ ltp)
            ltp = same
            prev_row = row
            if ltp:
                continue
        r1 = padded[y - 1] if y >= 1 else zero
        r2 = padded[y - 2] if y >= 2 else zero
        # m1: (x-3..x+3, y-1), bit 0 = x+3; m2: (x-2..x+2, y-2), bit 0 = x+2;
        # c0: (x-4..x-1, y), bit 0 = x-1.
        m1 = (r1[0] << 3) | (r1[1] << 2) | (r1[2] << 1) | r1[3]
        m2 = (r2[0] << 2) | (r2[1] << 1) | r2[2]
        c0 = 0
        for x in range(w):
            d = row[x]
            enc(cx, c0 | (m1 << 4) | (m2 << 11), d)
            c0 = ((c0 << 1) | d) & 0xF
            m1 = ((m1 << 1) | r1[x + 4]) & 0x7F
            m2 = ((m2 << 1) | r2[x + 3]) & 0x1F


# ------------------------------------------------------ refinement

REF_TEMPLATES = {
    # (in region: dx, dy) then (in reference: dx, dy), by context bit; None = AT.
    0: ([(-1, 0), (1, -1), (0, -1), None],
        [(1, 1), (0, 1), (-1, 1), (1, 0), (0, 0), (-1, 0), (1, -1), (0, -1), None]),
    1: ([(-1, 0), (1, -1), (0, -1), (-1, -1)],
        [(1, 1), (0, 1), (1, 0), (0, 0), (-1, 0), (0, -1)]),
}
NOMINAL_RAT = [(-1, -1), (-1, -1)]
# TPGRON's SLTP context: only the reference pixel at the centre is set.
TPGRON_CX = {0: 0x100, 1: 0x80}


def gr_ctx():
    return Contexts(1 << 13)


def encode_refinement(mq, cx, bm, ref, dx, dy, template, at=None, tpgron=False, tpgron_cx=None):
    """Generic refinement region coding (6.3.5)."""
    if at is None:
        at = NOMINAL_RAT
    cur_t, ref_t = REF_TEMPLATES[template]
    ats = list(at)
    cur_p, ref_p = [], []
    bit = 0
    for p in cur_t:
        cur_p.append((ats[0] if p is None else p) + (bit,))
        bit += 1
    for p in ref_t:
        ref_p.append((ats[1] if p is None else p) + (bit,))
        bit += 1
    if template == 0:
        assert ats[0][1] < 0 or ats[0][0] < 0
    sltp = (tpgron_cx or TPGRON_CX)[template]
    ltp = 0
    for y in range(bm.h):
        row = bm.rows[y]
        if tpgron:
            ok = 1
            for x in range(bm.w):
                u = _uniform(ref, x - dx, y - dy)
                if u is not None and u != row[x]:
                    ok = 0
                    break
            mq.encode(cx, sltp, ok ^ ltp)
            ltp = ok
        for x in range(bm.w):
            if ltp and _uniform(ref, x - dx, y - dy) is not None:
                continue
            c = 0
            for px, py, b in cur_p:
                c |= bm.get(x + px, y + py) << b
            for px, py, b in ref_p:
                c |= ref.get(x - dx + px, y - dy + py) << b
            mq.encode(cx, c, row[x])


def _uniform(ref, i, j):
    m = ref.get(i, j)
    for a in (-1, 0, 1):
        for b in (-1, 0, 1):
            if ref.get(i + a, j + b) != m:
                return None
    return m


# ----------------------------------------------------------------- Huffman


class BitWriter:
    def __init__(self):
        self.bits = []

    def put(self, v, n):
        for k in range(n - 1, -1, -1):
            self.bits.append((v >> k) & 1)

    def align(self):
        while len(self.bits) % 8:
            self.bits.append(0)

    def put_bytes(self, data):
        assert len(self.bits) % 8 == 0
        for b in data:
            self.put(b, 8)

    def getvalue(self):
        self.align()
        out = bytearray()
        for i in range(0, len(self.bits), 8):
            v = 0
            for b in self.bits[i:i + 8]:
                v = (v << 1) | b
            out.append(v)
        return bytes(out)


def assign_codes(preflens):
    """Canonical prefix codes (T.88 B.3) in line order."""
    lenmax = max(preflens) if preflens else 0
    count = [0] * (lenmax + 2)
    for p in preflens:
        count[p] += 1
    count[0] = 0
    codes = [None] * len(preflens)
    first = 0
    for curlen in range(1, lenmax + 1):
        first = (first + count[curlen - 1]) << 1
        cur = first
        for i, p in enumerate(preflens):
            if p == curlen:
                codes[i] = cur
                cur += 1
    return codes


# Lines of each named Huffman table used so far: {name: {line index}}.
COVERAGE = {}


class HuffTable:
    """Lines (RANGELOW, PREFLEN, RANGELEN), then the lower-range, upper-range
    and OOB lines, in this order."""

    def __init__(self, lines, lower=None, upper=None, oob=None, name=""):
        self.name = name
        self.entries = [("n", lo, pl, rl) for lo, pl, rl in lines]
        if lower:
            self.entries.append(("lower", lower[0], lower[1], 32))
        if upper:
            self.entries.append(("upper", upper[0], upper[1], 32))
        if oob:
            self.entries.append(("oob", 0, oob, 0))
        self.codes = assign_codes([e[2] for e in self.entries])

    def kraft(self):
        return sum(2.0 ** -e[2] for e in self.entries if e[2])

    def encode(self, bw, v):
        for k, (kind, lo, pl, rl) in enumerate(self.entries):
            if not pl:
                continue
            if kind == "oob":
                ok = v is None
                off = 0
            elif v is None:
                continue
            elif kind == "n":
                ok = lo <= v < lo + (1 << rl)
                off = v - lo
            elif kind == "lower":
                ok = v <= lo
                off = lo - v
            else:
                ok = v >= lo
                off = v - lo
            if ok:
                bw.put(self.codes[k], pl)
                bw.put(off, rl)
                COVERAGE.setdefault(self.name, set()).add(k)
                return
        raise ValueError("%s: value %r not in table" % (self.name, v))


def std(n, lines, lower=None, upper=None, oob=None):
    return HuffTable(lines, lower, upper, oob, name="B.%d" % n)


def standard_tables():
    return {
        1: std(1, [(0, 1, 4), (16, 2, 8), (272, 3, 16)], upper=(65808, 3)),
        2: std(2, [(0, 1, 0), (1, 2, 0), (2, 3, 0), (3, 4, 3), (11, 5, 6)], upper=(75, 6), oob=6),
        3: std(3, [(-256, 8, 8), (0, 1, 0), (1, 2, 0), (2, 3, 0), (3, 4, 3), (11, 5, 6)],
               lower=(-257, 8), upper=(75, 7), oob=6),
        4: std(4, [(1, 1, 0), (2, 2, 0), (3, 3, 0), (4, 4, 3), (12, 5, 6)], upper=(76, 5)),
        5: std(5, [(-255, 7, 8), (1, 1, 0), (2, 2, 0), (3, 3, 0), (4, 4, 3), (12, 5, 6)],
               lower=(-256, 7), upper=(76, 6)),
        6: std(6, [(-2048, 5, 10), (-1024, 4, 9), (-512, 4, 8), (-256, 4, 7), (-128, 5, 6), (-64, 5, 5),
                   (-32, 4, 5), (0, 2, 7), (128, 3, 7), (256, 3, 8), (512, 4, 9), (1024, 4, 10)],
               lower=(-2049, 6), upper=(2048, 6)),
        7: std(7, [(-1024, 4, 9), (-512, 3, 8), (-256, 4, 7), (-128, 5, 6), (-64, 5, 5), (-32, 4, 5),
                   (0, 4, 5), (32, 5, 5), (64, 5, 6), (128, 4, 7), (256, 3, 8), (512, 3, 9), (1024, 3, 10)],
               lower=(-1025, 5), upper=(2048, 5)),
        8: std(8, [(-15, 8, 3), (-7, 9, 1), (-5, 8, 1), (-3, 9, 0), (-2, 7, 0), (-1, 4, 0), (0, 2, 1),
                   (2, 5, 0), (3, 6, 0), (4, 3, 4), (20, 6, 1), (22, 4, 4), (38, 4, 5), (70, 5, 6),
                   (134, 5, 7), (262, 6, 7), (390, 7, 8), (646, 6, 10)],
               lower=(-16, 9), upper=(1670, 9), oob=2),
        9: std(9, [(-31, 8, 4), (-15, 9, 2), (-11, 8, 2), (-7, 9, 1), (-5, 7, 1), (-3, 4, 1), (-1, 3, 1),
                   (1, 3, 1), (3, 5, 1), (5, 6, 1), (7, 3, 5), (39, 6, 2), (43, 4, 5), (75, 4, 6),
                   (139, 5, 7), (267, 5, 8), (523, 6, 8), (779, 7, 9), (1291, 6, 11)],
               lower=(-32, 9), upper=(3339, 9), oob=2),
        10: std(10, [(-21, 7, 4), (-5, 8, 0), (-4, 7, 0), (-3, 5, 0), (-2, 2, 2), (2, 5, 0), (3, 6, 0),
                     (4, 7, 0), (5, 8, 0), (6, 2, 6), (70, 5, 5), (102, 6, 5), (134, 6, 6), (198, 6, 7),
                     (326, 6, 8), (582, 6, 9), (1094, 6, 10), (2118, 7, 11)],
                lower=(-22, 8), upper=(4166, 8), oob=2),
        11: std(11, [(1, 1, 0), (2, 2, 1), (4, 4, 0), (5, 4, 1), (7, 5, 1), (9, 5, 2), (13, 6, 2),
                     (17, 7, 2), (21, 7, 3), (29, 7, 4), (45, 7, 5), (77, 7, 6)], upper=(141, 7)),
        12: std(12, [(1, 1, 0), (2, 2, 0), (3, 3, 1), (5, 5, 0), (6, 5, 1), (8, 6, 1), (10, 7, 0),
                     (11, 7, 1), (13, 7, 2), (17, 7, 3), (25, 7, 4), (41, 8, 5)], upper=(73, 8)),
        13: std(13, [(1, 1, 0), (2, 3, 0), (3, 4, 0), (4, 5, 0), (5, 4, 1), (7, 3, 3), (15, 6, 1),
                     (17, 6, 2), (21, 6, 3), (29, 6, 4), (45, 6, 5), (77, 7, 6)], upper=(141, 7)),
        14: std(14, [(-2, 3, 0), (-1, 3, 0), (0, 1, 0), (1, 3, 0), (2, 3, 0)]),
        15: std(15, [(-24, 7, 4), (-8, 6, 2), (-4, 5, 1), (-2, 4, 0), (-1, 3, 0), (0, 1, 0), (1, 3, 0),
                     (2, 4, 0), (3, 5, 1), (5, 6, 2), (9, 7, 4)], lower=(-25, 7), upper=(25, 7)),
    }


def check_standard_tables():
    for n, t in standard_tables().items():
        if abs(t.kraft() - 1.0) > 1e-12:
            raise SystemExit("standard table B.%d: Kraft sum %r" % (n, t.kraft()))
        # Normal lines are contiguous.
        lines = [e for e in t.entries if e[0] == "n"]
        for a, b in zip(lines, lines[1:]):
            assert a[1] + (1 << a[3]) == b[1], (n, a, b)


class CustomTable:
    """A table segment (B.2) and the table it describes."""

    def __init__(self, htlow, lines, lower_pl, upper_pl, oob_pl=None, htps=None, htrs=None):
        # lines: (PREFLEN, RANGELEN) from HTLOW upwards.
        self.htlow = htlow
        cur = htlow
        tl = []
        for pl, rl in lines:
            tl.append((cur, pl, rl))
            cur += 1 << rl
        self.hthigh = cur
        self.htps = htps or max(1, max([pl for pl, _ in lines] + [lower_pl, upper_pl, oob_pl or 0]).bit_length())
        self.htrs = htrs or max(1, max(rl for _, rl in lines).bit_length())
        self.lines = lines
        self.lower_pl, self.upper_pl, self.oob_pl = lower_pl, upper_pl, oob_pl
        self.table = HuffTable(tl, (htlow - 1, lower_pl), (self.hthigh, upper_pl), oob_pl, name="custom")

    def segment_data(self):
        flags = (1 if self.oob_pl is not None else 0) | ((self.htps - 1) << 1) | ((self.htrs - 1) << 4)
        bw = BitWriter()
        for pl, rl in self.lines:
            bw.put(pl, self.htps)
            bw.put(rl, self.htrs)
        bw.put(self.lower_pl, self.htps)
        bw.put(self.upper_pl, self.htps)
        if self.oob_pl is not None:
            bw.put(self.oob_pl, self.htps)
        # jbig2dec rejects tables whose lines end on a byte boundary.
        assert len(bw.bits) % 8, "table lines fill whole bytes"
        return bytes([flags]) + struct.pack(">ii", self.htlow, self.hthigh) + bw.getvalue()


def huffman_lengths(freqs, maxlen):
    """Huffman code lengths for the symbols with freqs > 0 (0 for the
    others), at most maxlen (falls back to a flat code)."""
    import heapq
    used = [i for i, f in enumerate(freqs) if f > 0]
    lens = [0] * len(freqs)
    if len(used) == 1:
        lens[used[0]] = 1
        return lens
    heap = [(freqs[i], k, [i]) for k, i in enumerate(used)]
    heapq.heapify(heap)
    k = len(heap)
    while len(heap) > 1:
        f1, _, a = heapq.heappop(heap)
        f2, _, b = heapq.heappop(heap)
        for i in a + b:
            lens[i] += 1
        heapq.heappush(heap, (f1 + f2, k, a + b))
        k += 1
    if max(lens) > maxlen:
        n = ceil_log2(len(used))
        for i in used:
            lens[i] = n
    return lens


# --------------------------------------------------------------------- MMR


def encode_mmr(bm, eofb=True):
    bits = []
    ref = []
    for row in bm.rows:
        cur = ccitt.changes(row)
        bits.append(ccitt.encode_2d(cur, ref, bm.w))
        ref = cur
    if eofb:
        bits.append(ccitt.EOL + ccitt.EOL)
    return ccitt.to_bytes("".join(bits))


# ---------------------------------------------------------------- segments

T_SYMDICT, T_TEXT_INTERMEDIATE, T_TEXT, T_TEXT_LOSSLESS = 0, 4, 6, 7
T_PATTERN = 16
T_HALFTONE_INTERMEDIATE, T_HALFTONE, T_HALFTONE_LOSSLESS = 20, 22, 23
T_GENERIC_INTERMEDIATE, T_GENERIC, T_GENERIC_LOSSLESS = 36, 38, 39
T_REFINE_INTERMEDIATE, T_REFINE, T_REFINE_LOSSLESS = 40, 42, 43
T_PAGE, T_END_PAGE, T_END_STRIPE, T_END_FILE, T_PROFILES, T_TABLES = 48, 49, 50, 51, 52, 53
T_PALETTE, T_EXTENSION = 54, 62
INTERMEDIATE_TYPES = (T_TEXT_INTERMEDIATE, T_HALFTONE_INTERMEDIATE, T_GENERIC_INTERMEDIATE, T_REFINE_INTERMEDIATE)
REGION_TYPES = INTERMEDIATE_TYPES + (T_TEXT, T_TEXT_LOSSLESS, T_HALFTONE, T_HALFTONE_LOSSLESS, T_GENERIC,
                                     T_GENERIC_LOSSLESS, T_REFINE, T_REFINE_LOSSLESS)


def segment(number, stype, data, refs=(), page=1, page4=False, unknown_length=False):
    flags = stype | (0x40 if page4 else 0)
    out = bytearray(struct.pack(">IB", number, flags))
    n = len(refs)
    if n <= 4:
        out.append(n << 5)
    else:
        out += struct.pack(">I", (7 << 29) | n)
        out += bytes((n + 1 + 7) // 8)
    size = 1 if number <= 256 else 2 if number <= 65536 else 4
    for r in refs:
        assert r < number
        out += r.to_bytes(size, "big")
    out += page.to_bytes(4 if page4 else 1, "big")
    out += struct.pack(">I", 0xFFFFFFFF if unknown_length else len(data))
    return bytes(out) + data


def region_info(w, h, x=0, y=0, op=OP_OR, colour=False):
    """The region segment information field; `colour` is COLEXTFLAG (T.88
    Amd.3 7.4.1.5)."""
    return struct.pack(">IIIIB", w, h, x, y, op | (8 if colour else 0))


def page_info(w, h, default_pixel=0, default_op=OP_OR, override=False, refinements=False,
              striped=False, max_stripe=0, lossless=True, coloured=False):
    flags = (1 if lossless else 0) | (2 if refinements else 0) | (default_pixel << 2) \
        | (default_op << 3) | (0x40 if override else 0) | (0x80 if coloured else 0)
    stripe = (0x8000 | max_stripe) if striped else 0
    return struct.pack(">IIIIBH", w, h, 0, 0, flags, stripe)


def palette_data(colours, space=1, complen=1, more_flags=0):
    """A colour palette segment (T.88 Amd.3 7.4.16): the flags (bit 0: a
    flags byte follows; bits 1-4: the colour space, 0 RGB, 1 sRGB, 2 Adobe
    RGB), CPNCOMP, CPCOMPLEN, CPNVALS, then the values."""
    flags = bytes([(space << 1) | (1 if more_flags else 0)])
    flags += bytes([1] * (more_flags - 1) + [0]) if more_flags else b""
    ncomp = len(colours[0])
    out = flags + struct.pack(">BBI", ncomp, complen, len(colours))
    for c in colours:
        assert len(c) == ncomp
        out += b"".join(v.to_bytes(complen, "big") for v in c)
    return out


class Stream:
    """Segments of a page (and of its globals) with a model of the page."""

    def __init__(self):
        self.glob = bytearray()
        self.page = bytearray()
        self.number = 0
        self.model = None  # Bitmap of the page
        self.default_pixel = 0
        self.results = {}  # segment number -> intermediate bitmap or dictionary
        # Why the stream cannot be checked with jbig2dec, if it cannot.
        self.unverified = None
        # Expected jbig2dec warnings.
        self.allow = ()
        # Whether to check the stream with poppler when not with jbig2dec.
        self.poppler = False
        self.flags_at = None  # offset of the page information flags

    def next_number(self, at_least=None):
        if at_least is not None:
            self.number = max(self.number, at_least)
        n = self.number
        self.number += 1
        return n

    def add(self, stype, data, refs=(), glob=False, number=None, page4=False, unknown_length=False, page=None):
        n = self.next_number(number)
        if page is None:
            page = 0 if glob else 1
        seg = segment(n, stype, data, refs, page=page, page4=page4, unknown_length=unknown_length)
        (self.glob if glob else self.page).extend(seg)
        if self.flags_at is not None and stype in REGION_TYPES:
            # Keep the page information flags true to the page (7.4.8.5):
            # refinements, auxiliary buffers for intermediate regions, and
            # the combination operator overridden by a direct region.
            if stype in (T_REFINE_INTERMEDIATE, T_REFINE, T_REFINE_LOSSLESS):
                self.page[self.flags_at] |= 0x02
            if stype in INTERMEDIATE_TYPES:
                self.page[self.flags_at] |= 0x20
            elif data[16] & 7 != (self.page[self.flags_at] >> 3) & 3:
                self.page[self.flags_at] |= 0x40
            if data[16] & 8:
                assert self.page[self.flags_at] & 0x80, "a coloured region on a page not marked coloured"
        return n

    def page_info(self, w, h, **kw):
        self.add(T_PAGE, page_info(w, h, **kw))
        self.flags_at = len(self.page) - 3
        # A page that may hold coloured regions has a transparent
        # background whatever its default pixel (T.88 Amd.3 7.4.8.5).
        self.default_pixel = 0 if kw.get("coloured") else kw.get("default_pixel", 0)
        self.model = Bitmap(w, h if h != 0xFFFFFFFF else 0, self.default_pixel)

    def grow(self, rows):
        while self.model.h < rows:
            self.model.rows.append([self.default_pixel] * self.model.w)
            self.model.h += 1

    def place(self, bm, x, y, op, striped=False):
        if striped:
            self.grow(y + bm.h)
        compose(self.model, bm, x, y, op)

    def end_stripe(self, row):
        self.add(T_END_STRIPE, struct.pack(">I", row))
        self.grow(row + 1)


# ------------------------------------------------------ region encoders


def generic_data(bm, template=0, at=None, tpgdon=False, mmr=False, eofb=True, ext=False, tail=None):
    """Generic region segment data after the region info: flags, AT, data.
    `ext` sets EXTTEMPLATE (template 0, twelve AT pixels); with `tail`, the
    bytes after the data, arithmetic data ends short (short_flush)."""
    if mmr:
        return bytes([1]), encode_mmr(bm, eofb)
    if at is None:
        at = NOMINAL_EXT_AT if ext else NOMINAL_AT[template]
    flags = (template << 1) | (8 if tpgdon else 0) | (0x10 if ext else 0)
    mq = MQ(log=tail is not None)
    encode_generic(mq, gb_ctx(template), bm, template, at, tpgdon, ext=ext)
    return bytes([flags]) + at_bytes(at), mq.flush() if tail is None else short_flush(mq, tail)


def add_generic(st, bm, x=0, y=0, op=OP_OR, stype=T_GENERIC, place=True, striped=False, colour=None, refs=(),
                **kw):
    """A generic region; `colour` is the colour ID of a coloured region
    (T.88 Amd.3 6.2.7), which ends its data. A coloured region's background
    is transparent: only its 1 pixels go onto the page."""
    if colour is not None:
        if not kw.get("mmr"):
            kw["tail"] = struct.pack(">I", colour)
        head, body = generic_data(bm, **kw)
        body += struct.pack(">I", colour)
    else:
        head, body = generic_data(bm, **kw)
    n = st.add(stype, region_info(bm.w, bm.h, x, y, op, colour is not None) + head + body, refs)
    if stype == T_GENERIC_INTERMEDIATE:
        st.results[n] = bm
    elif place:
        st.place(bm, x, y, OP_OR if colour is not None else op, striped)
    return n


def add_unknown(st, bm, x=0, y=0, op=OP_OR, **kw):
    """An immediate generic region of unknown data length (7.2.7): the
    data ends with the end marker (arithmetic data has it already), then
    the row count."""
    head, body = generic_data(bm, **kw)
    mmr = kw.get("mmr", False)
    end = b"\x00\x00" if mmr else b""
    if not mmr:
        assert body.endswith(b"\xff\xac")
    st.add(T_GENERIC, region_info(bm.w, bm.h, x, y, op) + head + body + end + struct.pack(">I", bm.h),
           unknown_length=True)
    st.place(bm, x, y, op)


def add_refinement(st, target, x, y, op, ref_seg=None, template=0, at=None, tpgron=False,
                   stype=T_REFINE, tpgron_cx=None):
    """A refinement region: of an intermediate region, or of the page."""
    if ref_seg is not None:
        ref = st.results.pop(ref_seg)
        assert (ref.w, ref.h) == (target.w, target.h)
    else:
        ref = st.model.crop(x, y, target.w, target.h)
    if at is None:
        at = NOMINAL_RAT
    flags = template | (2 if tpgron else 0)
    head = bytes([flags]) + (at_bytes(at) if template == 0 else b"")
    mq = MQ()
    encode_refinement(mq, gr_ctx(), target, ref, 0, 0, template, at, tpgron, tpgron_cx)
    n = st.add(stype, region_info(target.w, target.h, x, y, op) + head + mq.flush(),
               refs=() if ref_seg is None else (ref_seg,))
    if stype == T_REFINE_INTERMEDIATE:
        st.results[n] = target
    else:
        st.place(target, x, y, op)
    return n


# ------------------------------------------------------------ text regions

CORNER_BL, CORNER_TL, CORNER_BR, CORNER_TR = 0, 1, 2, 3


class TextParams:
    def __init__(self, huff=False, refine=False, log2strips=0, refcorner=CORNER_TL,
                 transposed=False, combop=OP_OR, defpixel=0, dsoffset=0, rtemplate=0, rat=None,
                 tables=None, table_flags=(0, 0, 0, 0, 0, 0, 0, 0), initial_dt=0, colour=None):
        self.huff = huff
        # The colour section of a coloured region (T.88 Amd.3 6.4.12):
        # (colour palette IDs, as T.45 data, which no decoder here reads).
        self.colour = colour
        self.refine = refine
        self.log2strips = log2strips
        self.refcorner = refcorner
        self.transposed = transposed
        self.combop = combop
        self.defpixel = defpixel
        self.dsoffset = dsoffset
        self.rtemplate = rtemplate
        self.rat = rat if rat is not None else NOMINAL_RAT
        # Huffman tables by field: fs ds dt rdw rdh rdx rdy rsize.
        self.tables = tables
        self.table_flags = table_flags
        self.initial_dt = initial_dt

    def flags(self):
        f = (1 if self.huff else 0) | (2 if self.refine else 0) | (self.log2strips << 2) \
            | (self.refcorner << 4) | (0x40 if self.transposed else 0) | (self.combop << 7) \
            | (self.defpixel << 9) | ((self.dsoffset & 0x1F) << 10) | (self.rtemplate << 15)
        out = struct.pack(">H", f)
        if self.huff:
            fs, ds, dt, rdw, rdh, rdx, rdy, rsize = self.table_flags
            out += struct.pack(">H", fs | (ds << 2) | (dt << 4) | (rdw << 6) | (rdh << 8) | (rdx << 10)
                               | (rdy << 12) | (rsize << 14))
        if self.refine and self.rtemplate == 0:
            out += at_bytes(self.rat)
        return out


def std_text_tables(fs=0, ds=0, dt=0, rdw=0, rdh=0, rdx=0, rdy=0, rsize=0):
    """Standard tables by the text region's Huffman flags."""
    t = standard_tables()
    return {"fs": t[6 + fs], "ds": t[8 + ds], "dt": t[11 + dt], "rdw": t[14 + rdw],
            "rdh": t[14 + rdh], "rdx": t[14 + rdx], "rdy": t[14 + rdy], "rsize": t[1]}


class Inst:
    """A symbol instance: symbol `sid` at the decoder's S coordinate SI
    (after the reference corner adjustment), strip offset CURT, optionally
    refined to `target` with RDX, RDY."""

    def __init__(self, sid, s, curt=0, target=None, rdx=0, rdy=0):
        self.sid, self.s, self.curt = sid, s, curt
        self.target, self.rdx, self.rdy = target, rdx, rdy


class ArithText:
    NAMES = ("IADT", "IAFS", "IADS", "IAIT", "IARI", "IARDW", "IARDH", "IARDX", "IARDY")

    def __init__(self, mq, codelen, cx=None):
        self.mq = mq
        self.codelen = codelen
        if cx is None:
            cx = {n: ia_ctx() for n in self.NAMES}
            cx["IAID"] = iaid_ctx(codelen)
            cx["GR"] = gr_ctx()
        self.cx = cx

    def int(self, name, v):
        encode_int(self.mq, self.cx[name], v)

    def dt(self, v):
        self.int("IADT", v)

    def fs(self, v):
        self.int("IAFS", v)

    def ds(self, v):
        self.int("IADS", v)

    def it(self, v, log2strips):
        self.int("IAIT", v)

    def sym(self, v):
        encode_iaid(self.mq, self.cx["IAID"], self.codelen, v)

    def ri(self, v):
        self.int("IARI", v)

    def refine(self, p, rdw, rdh, rdx, rdy, target, ref):
        for n, v in (("IARDW", rdw), ("IARDH", rdh), ("IARDX", rdx), ("IARDY", rdy)):
            self.int(n, v)
        encode_refinement(self.mq, self.cx["GR"], target, ref, (rdw >> 1) + rdx, (rdh >> 1) + rdy,
                          p.rtemplate, p.rat)


class HuffText:
    def __init__(self, bw, tables, symtable=None, codelen=None, gr=None):
        self.bw = bw
        self.t = tables
        self.symtable = symtable
        self.codelen = codelen
        self.gr = gr or gr_ctx()

    def dt(self, v):
        self.t["dt"].encode(self.bw, v)

    def fs(self, v):
        self.t["fs"].encode(self.bw, v)

    def ds(self, v):
        self.t["ds"].encode(self.bw, v)

    def it(self, v, log2strips):
        self.bw.put(v, log2strips)

    def sym(self, v):
        if self.symtable is not None:
            self.symtable.encode(self.bw, v)
        else:
            self.bw.put(v, self.codelen)

    def ri(self, v):
        self.bw.put(v, 1)

    def refine(self, p, rdw, rdh, rdx, rdy, target, ref):
        for n, v in (("rdw", rdw), ("rdh", rdh), ("rdx", rdx), ("rdy", rdy)):
            self.t[n].encode(self.bw, v)
        mq = MQ()
        encode_refinement(mq, self.gr, target, ref, (rdw >> 1) + rdx, (rdh >> 1) + rdy, p.rtemplate, p.rat)
        data = mq.flush()
        self.t["rsize"].encode(self.bw, len(data))
        self.bw.align()
        self.bw.put_bytes(data)


def _adjust(p, ib):
    """CURS adjustments before and after placing an instance (6.4.5)."""
    pre = post = 0
    if not p.transposed:
        if p.refcorner in (CORNER_TR, CORNER_BR):
            pre = ib.w - 1
        else:
            post = ib.w - 1
    else:
        if p.refcorner in (CORNER_BL, CORNER_BR):
            pre = ib.h - 1
        else:
            post = ib.h - 1
    return pre, post


def _location(p, si, ti, ib):
    if not p.transposed:
        x, y = si, ti
    else:
        x, y = ti, si
    if p.refcorner in (CORNER_TR, CORNER_BR):
        x -= ib.w - 1
    if p.refcorner in (CORNER_BL, CORNER_BR):
        y -= ib.h - 1
    return x, y


def encode_text(coder, p, syms, strips, sbw, sbh):
    """Codes the strips (stript, [Inst]) of a text region; returns the
    region bitmap the decoder produces."""
    region = Bitmap(sbw, sbh, p.defpixel)
    sbstrips = 1 << p.log2strips
    stript = -p.initial_dt * sbstrips
    coder.dt(p.initial_dt)
    firsts = 0
    for t, insts in strips:
        assert insts and (t - stript) % sbstrips == 0
        coder.dt((t - stript) // sbstrips)
        stript = t
        curs = 0
        for k, inst in enumerate(insts):
            sym = syms[inst.sid]
            ib = inst.target if inst.target is not None else sym
            pre, post = _adjust(p, ib)
            before = inst.s - pre
            if k == 0:
                coder.fs(before - firsts)
                firsts = before
            else:
                coder.ds(before - curs - p.dsoffset)
            assert 0 <= inst.curt < sbstrips
            if sbstrips > 1:
                coder.it(inst.curt, p.log2strips)
            coder.sym(inst.sid)
            if p.refine:
                coder.ri(1 if inst.target is not None else 0)
                if inst.target is not None:
                    coder.refine(p, ib.w - sym.w, ib.h - sym.h, inst.rdx, inst.rdy, ib, sym)
            else:
                assert inst.target is None
            x, y = _location(p, inst.s, t + inst.curt, ib)
            # A coloured region draws its instances with REPLACE (Amd.3
            # 6.4.2), whatever its SBCOMBOP field.
            compose(region, ib, x, y, OP_REPLACE if p.colour is not None else p.combop)
            curs = inst.s + post
        coder.ds(None)
    return region


def symid_table(bw, lens):
    """Writes the text region's symbol ID Huffman table (7.4.3.1.7) and
    returns the table of the symbol IDs."""
    runs = []  # (runcode, extra bits, nbits)
    i = 0
    n = len(lens)
    while i < n:
        v = lens[i]
        j = i
        while j < n and lens[j] == v:
            j += 1
        run = j - i
        if v == 0 and run >= 11:
            k = min(run, 138)
            runs.append((34, k - 11, 7))
        elif v == 0 and run >= 3:
            k = min(run, 10)
            runs.append((33, k - 3, 3))
        elif v != 0 and i > 0 and lens[i - 1] == v and run >= 3:
            k = min(run, 6)
            runs.append((32, k - 3, 2))
        else:
            k = 1
            runs.append((v, 0, 0))
        i += k
    freqs = [0] * 35
    for code, _, _ in runs:
        freqs[code] += 1
    rlens = huffman_lengths(freqs, 15)
    for v in rlens:
        bw.put(v, 4)
    rtable = HuffTable([(k, rlens[k], 0) for k in range(35)], name="runcodes")
    for code, extra, nbits in runs:
        rtable.encode(bw, code)
        bw.put(extra, nbits)
    bw.align()
    used = {c for c, _, _ in runs}
    return HuffTable([(k, lens[k], 0) for k in range(n)], name="symbol ids"), used


def text_region_data(p, syms, strips, sbw, sbh, x=0, y=0, op=OP_OR, symlens=None):
    """Segment data of a text region and the region bitmap."""
    ninst = sum(len(s[1]) for s in strips)
    head = region_info(sbw, sbh, x, y, op, p.colour is not None) + p.flags() + struct.pack(">I", ninst)
    if p.huff:
        bw = BitWriter()
        if symlens is None:
            freqs = [0] * len(syms)
            for _, insts in strips:
                for inst in insts:
                    freqs[inst.sid] += 1
            symlens = huffman_lengths(freqs, 31)
        table, used = symid_table(bw, symlens)
        region = encode_text(HuffText(bw, p.tables, table), p, syms, strips, sbw, sbh)
        body = bw.getvalue()
        p.used_runcodes = used
    else:
        # A coloured region's data ends short, so that its colour section
        # matters.
        section = None if p.colour is None else p.colour + struct.pack(">I", len(p.colour) + 4)
        mq = MQ(log=section is not None)
        region = encode_text(ArithText(mq, ceil_log2(len(syms))), p, syms, strips, sbw, sbh)
        body = mq.flush() if section is None else short_flush(mq, section)
    if p.colour is not None:
        # The colour section: the IDs, then its length, itself included.
        body += p.colour + struct.pack(">I", len(p.colour) + 4)
    return head + body, region


def add_text(st, p, syms, strips, sbw, sbh, x=0, y=0, op=OP_OR, refs=(), stype=T_TEXT, symlens=None,
             number=None, page4=False):
    data, region = text_region_data(p, syms, strips, sbw, sbh, x, y, op, symlens)
    n = st.add(stype, data, refs, number=number, page4=page4)
    if stype == T_TEXT_INTERMEDIATE:
        st.results[n] = region
    else:
        # A coloured region's background is transparent (Amd.3 6.4.5).
        st.place(region, x, y, OP_OR if p.colour is not None else op)
    return n, region


# ------------------------------------------------------- symbol dictionaries


class SymSpec:
    """A new symbol: coded directly, refined from symbol `refine` = (id, rdx,
    rdy) (REFAGGNINST = 1), or an aggregate of instances `agg` = strips of a
    text region over the symbols so far (REFAGGNINST > 1)."""

    def __init__(self, bm, refine=None, agg=None):
        self.bm, self.refine, self.agg = bm, refine, agg


class DictParams:
    def __init__(self, huff=False, refagg=False, template=0, at=None, rtemplate=0, rat=None,
                 tables=None, table_flags=(0, 0, 0, 0), collective="raw", eofb=True,
                 ctx_used=False, ctx_retained=False, gb=None, gr=None):
        self.huff, self.refagg = huff, refagg
        self.template = template
        self.at = at if at is not None else NOMINAL_AT[template]
        self.rtemplate = rtemplate
        self.rat = rat if rat is not None else NOMINAL_RAT
        t = standard_tables()
        dh, dw, bmsize, agginst = table_flags
        self.table_flags = table_flags
        self.tables = tables or {}
        self.tables.setdefault("dh", t[4 + dh] if dh < 2 else None)
        self.tables.setdefault("dw", t[2 + dw] if dw < 2 else None)
        self.tables.setdefault("bmsize", t[1])
        self.tables.setdefault("agginst", t[1])
        self.collective = collective
        self.eofb = eofb
        self.ctx_used, self.ctx_retained = ctx_used, ctx_retained
        self.gb = gb or gb_ctx(template)
        self.gr = gr or gr_ctx()


class Dict:
    """An encoded symbol dictionary: its data and exported symbols."""

    def __init__(self, data, exported, new, p):
        self.data, self.exported, self.new, self.p = data, exported, new, p


def encode_symdict(p, insyms, classes, export=None):
    new = [s.bm for _, specs in classes for s in specs]
    allsyms = list(insyms) + new
    total = len(allsyms)
    if export is None:
        export = [False] * len(insyms) + [True] * len(new)
    assert len(export) == total
    # SBSYMCODELEN (6.5.8.2.3): at least 1 bit when Huffman coded.
    codelen = max(1, ceil_log2(total)) if p.huff else ceil_log2(total)
    t = p.tables
    if not p.huff:
        mq = MQ()
        cx = {n: ia_ctx() for n in ("IADH", "IADW", "IAEX", "IAAI")}
        text_cx = {n: ia_ctx() for n in ArithText.NAMES}
        text_cx["IAID"] = iaid_ctx(codelen)
        text_cx["GR"] = p.gr

        def enc(name, v):
            encode_int(mq, cx[name], v)
    else:
        bw = BitWriter()
        tab = {"IADH": t["dh"], "IADW": t["dw"], "IAEX": standard_tables()[1], "IAAI": t["agginst"]}

        def enc(name, v):
            tab[name].encode(bw, v)
    height = 0
    done = len(insyms)
    for h, specs in classes:
        enc("IADH", h - height)
        height = h
        width = 0
        for spec in specs:
            bm = spec.bm
            assert bm.h == h
            enc("IADW", bm.w - width)
            width = bm.w
            if p.refagg:
                if spec.agg is not None:
                    n = sum(len(s[1]) for s in spec.agg)
                    assert n > 1
                    enc("IAAI", n)
                    # Table 17; B.11 has no DT 0, so a Huffman coded
                    # aggregate's first strip DT is 1.
                    tp = TextParams(huff=p.huff, refine=True, rtemplate=p.rtemplate, rat=p.rat,
                                    tables=std_text_tables(rdw=1, rdh=1, rdx=1, rdy=1),
                                    initial_dt=1 if p.huff else 0)
                    if p.huff:
                        coder = HuffText(bw, tp.tables, codelen=codelen, gr=p.gr)
                    else:
                        coder = ArithText(mq, codelen, text_cx)
                    region = encode_text(coder, tp, allsyms[:done], spec.agg, bm.w, h)
                    assert region == bm, "aggregate does not give the symbol"
                elif spec.refine is not None:
                    sid, rdx, rdy = spec.refine
                    assert sid < done
                    enc("IAAI", 1)
                    ref = allsyms[sid]
                    if p.huff:
                        bw.put(sid, codelen)
                        std15 = standard_tables()[15]
                        std15.encode(bw, rdx)
                        std15.encode(bw, rdy)
                        mq2 = MQ()
                        encode_refinement(mq2, p.gr, bm, ref, rdx, rdy, p.rtemplate, p.rat)
                        data = mq2.flush()
                        standard_tables()[1].encode(bw, len(data))
                        bw.align()
                        bw.put_bytes(data)
                    else:
                        encode_iaid(mq, text_cx["IAID"], codelen, sid)
                        encode_int(mq, text_cx["IARDX"], rdx)
                        encode_int(mq, text_cx["IARDY"], rdy)
                        encode_refinement(mq, p.gr, bm, ref, rdx, rdy, p.rtemplate, p.rat)
                else:
                    raise ValueError("SDREFAGG symbols are refined or aggregated")
            elif not p.huff:
                encode_generic(mq, p.gb, bm, p.template, p.at, False)
            done += 1
        enc("IADW", None)
        if p.huff and not p.refagg:
            coll = Bitmap(sum(s.bm.w for s in specs), h)
            x = 0
            for s in specs:
                compose(coll, s.bm, x, 0, OP_REPLACE)
                x += s.bm.w
            if p.collective == "raw":
                t["bmsize"].encode(bw, 0)
                bw.align()
                bw.put_bytes(coll.packed())
            else:
                data = encode_mmr(coll, p.eofb)
                t["bmsize"].encode(bw, len(data))
                bw.align()
                bw.put_bytes(data)
    # Export flags: runs of alternating flags, starting with "not exported".
    i, cur = 0, False
    while i < total:
        j = i
        while j < total and export[j] == cur:
            j += 1
        enc("IAEX", j - i)
        i, cur = j, not cur
    body = mq.flush() if not p.huff else bw.getvalue()
    dh, dw, bmsize, agginst = p.table_flags
    flags = (1 if p.huff else 0) | (2 if p.refagg else 0) | (dh << 2) | (dw << 4) | (bmsize << 6) \
        | (agginst << 7) | (0x100 if p.ctx_used else 0) | (0x200 if p.ctx_retained else 0) \
        | (p.template << 10) | (p.rtemplate << 12)
    head = struct.pack(">H", flags)
    if not p.huff:
        head += at_bytes(p.at)
    if p.refagg and p.rtemplate == 0:
        head += at_bytes(p.rat)
    exported = [s for s, e in zip(allsyms, export) if e]
    head += struct.pack(">II", len(exported), len(new))
    return Dict(head + body, exported, new, p)


def add_dict(st, d, refs=(), glob=False, number=None, page4=False, page=None):
    n = st.add(T_SYMDICT, d.data, refs, glob=glob, number=number, page4=page4, page=page)
    st.results[n] = d
    return n


def height_classes(syms, by_width=False):
    """Groups symbols (in order, or by width) into height classes of
    increasing height."""
    classes = {}
    for s in syms:
        classes.setdefault(s.bm.h, []).append(s)
    if by_width:
        for specs in classes.values():
            specs.sort(key=lambda s: s.bm.w)
    return sorted(classes.items())


# ----------------------------------------------------- halftone regions


def pattern_dict_data(patterns, template=0, mmr=False):
    hdpw, hdph = patterns[0].w, patterns[0].h
    coll = Bitmap(len(patterns) * hdpw, hdph)
    for i, pat in enumerate(patterns):
        compose(coll, pat, i * hdpw, 0, OP_REPLACE)
    head = bytes([(1 if mmr else 0) | (template << 1), hdpw, hdph]) + struct.pack(">I", len(patterns) - 1)
    if mmr:
        return head + encode_mmr(coll)
    at = [(-hdpw, 0), (-3, -1), (2, -2), (-2, -2)] if template == 0 else [(-hdpw, 0)]
    mq = MQ()
    encode_generic(mq, gb_ctx(template), coll, template, at, False)
    return head + mq.flush()


def halftone_data(w, h, patterns, gray, hgx, hgy, hrx, hry, template=0, mmr=False, skip=False,
                  combop=OP_OR, defpixel=0, x=0, y=0, op=OP_OR):
    """Segment data of a halftone region and the region bitmap. `gray` is
    a list of grid rows (mg) of pattern indices (ng)."""
    hgh, hgw = len(gray), len(gray[0])
    hpw, hph = patterns[0].w, patterns[0].h
    hbpp = ceil_log2(len(patterns))
    gray = [list(r) for r in gray]

    def pos(mg, ng):
        return (hgx + mg * hry + ng * hrx) >> 8, (hgy + mg * hrx - ng * hry) >> 8

    skipmap = None
    if skip:
        skipmap = [[0] * hgw for _ in range(hgh)]
        for mg in range(hgh):
            for ng in range(hgw):
                px, py = pos(mg, ng)
                if px + hpw <= 0 or px >= w or py + hph <= 0 or py >= h:
                    skipmap[mg][ng] = 1
                    gray[mg][ng] = 0
    planes = []
    for j in range(hbpp - 1, -1, -1):
        pl = Bitmap(hgw, hgh)
        for mg in range(hgh):
            for ng in range(hgw):
                v = gray[mg][ng]
                pl.rows[mg][ng] = ((v ^ (v >> 1)) >> j) & 1
        planes.append(pl)
    if mmr:
        body = b"".join(encode_mmr(pl, True) for pl in planes)
    else:
        mq = MQ()
        cx = gb_ctx(template)
        for pl in planes:
            encode_generic(mq, cx, pl, template, NOMINAL_AT[template], False, skipmap)
        body = mq.flush()
    region = Bitmap(w, h, defpixel)
    for mg in range(hgh):
        for ng in range(hgw):
            px, py = pos(mg, ng)
            compose(region, patterns[gray[mg][ng]], px, py, combop)
    flags = (1 if mmr else 0) | (template << 1) | (8 if skip else 0) | (combop << 4) | (defpixel << 7)
    data = region_info(w, h, x, y, op) + bytes([flags]) \
        + struct.pack(">IIiiHH", hgw, hgh, hgx, hgy, hrx, hry) + body
    return data, region


# ------------------------------------------------------------ verification

HAVE_JBIG2DEC = None


def jbig2dec(page, glob=None):
    """Decodes an embedded page stream with jbig2dec: (Bitmap, messages)."""
    with tempfile.TemporaryDirectory() as d:
        pp = os.path.join(d, "page.jb2")
        out = os.path.join(d, "out.pbm")
        with open(pp, "wb") as fh:
            fh.write(page)
        if glob:
            gp = os.path.join(d, "glob.jb2")
            with open(gp, "wb") as fh:
                fh.write(glob)
            cmd = ["jbig2dec", "-t", "pbm", "-o", out, gp, pp]
        else:
            cmd = ["jbig2dec", "-e", "-t", "pbm", "-o", out, pp]
        r = subprocess.run(cmd, capture_output=True, text=True)
        msgs = (r.stdout + r.stderr).strip()
        if r.returncode != 0 or not os.path.exists(out):
            raise SystemExit("jbig2dec failed (%d): %s" % (r.returncode, msgs))
        with open(out, "rb") as fh:
            return read_pbm(fh.read()), msgs


def verify(name, page, glob, model, allow=()):
    """Checks the stream against the model page with jbig2dec. Messages
    containing one of `allow` are expected."""
    if not HAVE_JBIG2DEC:
        return
    got, msgs = jbig2dec(page, glob)
    bad = [m for m in msgs.splitlines() if ("WARNING" in m or "FATAL" in m or "error" in m.lower())
           and not any(a in m for a in allow)]
    if got != model:
        diff = "size %dx%d vs %dx%d" % (got.w, got.h, model.w, model.h)
        if (got.w, got.h) == (model.w, model.h):
            pix = [(x, y) for y in range(got.h) for x in range(got.w) if got.rows[y][x] != model.rows[y][x]]
            diff = "%d pixels differ, first at %r" % (len(pix), pix[:5])
        raise SystemExit("%s: jbig2dec disagrees with the model: %s\n%s" % (name, diff, msgs))
    if bad:
        raise SystemExit("%s: jbig2dec complains:\n%s" % (name, "\n".join(bad)))


# --------------------------------------------------------------- fixtures

FIXTURES = []


def fixture(fn):
    FIXTURES.append(fn)
    return fn


def text_lines(seed, n, length):
    rng = random.Random(seed)
    chars = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789"
    return ["".join(rng.choice(chars + "   ") for _ in range(length)).strip() for _ in range(n)]


def mixed_picture(w, h, seed):
    """Text over noise and shapes."""
    bm = shapes_picture(w, h, seed)
    compose(bm, text_picture(w, h, text_lines(seed, 3, 14), 1, seed, extra=False), 0, 0, OP_XOR)
    rng = random.Random(seed)
    for y in range(h):
        if rng.random() < 0.2 and y > 0:
            bm.rows[y] = list(bm.rows[y - 1])
    return bm


def single(bm, **kw):
    st = Stream()
    st.page_info(bm.w, bm.h)
    add_generic(st, bm, **kw)
    return st


@fixture
def generic_t0():
    return single(text_picture(150, 60, ["JBIG2 generic", "Template 0 abc"], 2), template=0)


@fixture
def generic_t0_tpgdon():
    return single(noise_picture(120, 80, 7), template=0, tpgdon=True)


@fixture
def generic_t0_at():
    return single(mixed_picture(128, 72, 11), template=0, tpgdon=True,
                  at=[(-5, 0), (4, -1), (-3, -3), (6, -2)])


@fixture
def generic_t1():
    return single(mixed_picture(100, 64, 12), template=1, tpgdon=True, at=[(-2, -3)])


@fixture
def generic_t2():
    return single(mixed_picture(90, 70, 13), template=2, tpgdon=True, at=[(-4, -1)])


@fixture
def generic_t3():
    return single(mixed_picture(110, 50, 14), template=3, tpgdon=True, at=[(-6, 0)])


@fixture
def generic_nominal():
    st = Stream()
    st.page_info(160, 120)
    add_generic(st, mixed_picture(80, 50, 21), 0, 0, template=1, tpgdon=True)
    add_generic(st, mixed_picture(70, 60, 22), 85, 5, template=2, tpgdon=True)
    add_generic(st, noise_picture(150, 50, 23), 5, 66, template=3, tpgdon=True)
    return st


@fixture
def generic_mmr():
    return single(text_picture(140, 50, ["MMR coded", "Group 4 xyz"], 2), mmr=True)


@fixture
def generic_mmr_noeofb():
    return single(mixed_picture(77, 41, 31), mmr=True, eofb=False)


def unknown_length(bm, mmr):
    st = Stream()
    st.page_info(bm.w, bm.h)
    add_unknown(st, bm, template=1, tpgdon=True, mmr=mmr)
    return st


@fixture
def generic_unknown():
    return unknown_length(mixed_picture(96, 48, 41), False)


@fixture
def generic_unknown_mmr():
    return unknown_length(text_picture(96, 40, ["Unknown", "length"], 2), True)


@fixture
def generic_lossless():
    return single(text_picture(70, 30, ["Lossless"], 1), template=2, stype=T_GENERIC_LOSSLESS)


@fixture
def generic_ext():
    """The extended template (T.88 Amd.2) on a halftone screen, with
    TPGDON and the twelve AT pixels moved: to the screen's period, to the
    ends of their range (x -128 and 127, y -128), onto a fixed pixel, and
    two onto the same place."""
    st = single(screen_picture(132, 132, 6, 1), template=0, ext=True, tpgdon=True,
                at=[(-6, 0), (0, -6), (-3, -3), (3, -3), (-6, -6), (6, -6), (-128, 0), (127, -1), (0, -128),
                    (-1, -1), (-12, 0), (-12, 0)])
    st.unverified = "jbig2dec does not implement the extended template"
    return st


@fixture
def generic_ext_regions():
    """The extended template in the other generic region types: an
    intermediate region (36), AT pixels moved, refined by an immediate
    refinement region; an immediate lossless region (39) with the AT pixels
    at their nominal places; then immediate regions of unknown length
    whose AT pixel (-1, -84) is coded 0xFF 0xAC, the end marker: one with
    the extended template, one with template 0 and four AT pixels, and a
    region after them."""
    st = Stream()
    st.unverified = "jbig2dec does not implement the extended template"
    st.page_info(180, 130)
    rng = random.Random(3)
    src = screen_picture(80, 56, 5, 2)
    n = add_generic(st, src, 2, 2, stype=T_GENERIC_INTERMEDIATE, template=0, ext=True, tpgdon=True,
                    at=[(-5, 0), (0, -5), (-5, -5), (5, -5), (-2, -1), (2, -1), (-3, 0), (-10, 0), (0, -10),
                        (3, -2), (-3, -2), (-4, -1)])
    add_refinement(st, noisy(src, rng, 40), 2, 2, OP_OR, ref_seg=n, template=1)
    add_generic(st, screen_picture(90, 56, 7, 3), 88, 2, stype=T_GENERIC_LOSSLESS, template=0, ext=True,
                tpgdon=True)
    marker_at = [(-1, -84) if k == 3 else a for k, a in enumerate(NOMINAL_EXT_AT)]
    add_unknown(st, screen_picture(84, 30, 6, 4), 2, 64, template=0, ext=True, tpgdon=True, at=marker_at)
    add_unknown(st, mixed_picture(84, 30, 5), 92, 64, template=0, tpgdon=True,
                at=[(3, -1), (-1, -84), (2, -2), (-2, -2)])
    add_generic(st, text_picture(170, 30, ["After the end markers"], 1, extra=False), 4, 98, OP_XOR, template=2)
    return st


@fixture
def page_combine():
    st = Stream()
    st.page_info(120, 80, default_pixel=1, override=True)
    add_generic(st, text_picture(60, 30, ["REPLACE"], 1), 8, 6, OP_REPLACE)
    add_generic(st, shapes_picture(50, 40, 51), 50, 20, OP_OR, template=1)
    add_generic(st, noise_picture(80, 30, 52), 0, 40, OP_AND, template=2)
    add_generic(st, mixed_picture(64, 40, 53), 70, 50, OP_XOR, template=3)
    add_generic(st, shapes_picture(40, 40, 54), 20, 10, OP_XNOR, mmr=True)
    return st


@fixture
def page_striped():
    st = Stream()
    st.page_info(100, 0xFFFFFFFF, striped=True, max_stripe=32)
    add_generic(st, mixed_picture(100, 30, 61), 0, 0, striped=True)
    st.end_stripe(31)
    add_generic(st, text_picture(90, 32, ["Stripe 2"], 2), 5, 32, striped=True, template=2)
    st.end_stripe(63)
    add_generic(st, noise_picture(60, 16, 62), 20, 64, striped=True, template=3, tpgdon=True)
    st.end_stripe(79)
    return st


def place_strips(p, syms, placements):
    """Strips for instances whose bitmaps go at given top-left positions:
    placements are (sid, x, y) or (sid, x, y, target, rdx, rdy)."""
    sbstrips = 1 << p.log2strips
    strips = {}
    for pl in placements:
        sid, x, y = pl[:3]
        target, rdx, rdy = (pl[3:] + (None, 0, 0))[:3] if len(pl) > 3 else (None, 0, 0)
        ib = target if target is not None else syms[sid]
        if not p.transposed:
            s = x + (ib.w - 1 if p.refcorner in (CORNER_TR, CORNER_BR) else 0)
            t = y + (ib.h - 1 if p.refcorner in (CORNER_BL, CORNER_BR) else 0)
        else:
            s = y + (ib.h - 1 if p.refcorner in (CORNER_BL, CORNER_BR) else 0)
            t = x + (ib.w - 1 if p.refcorner in (CORNER_TR, CORNER_BR) else 0)
        stript = (t // sbstrips) * sbstrips
        inst = Inst(sid, s, t - stript, target, rdx, rdy)
        assert _location(p, s, t, ib) == (x, y)
        strips.setdefault(stript, []).append(inst)
    return [(t, sorted(insts, key=lambda i: i.s)) for t, insts in sorted(strips.items())]


def chain_strips(p, syms, specs):
    """Strips given by their coded deltas: specs are (DT, FS, items) with
    items (sid, CURT, DS) or (sid, CURT, DS, target, RDX, RDY); the first
    item's DS is not used."""
    sbstrips = 1 << p.log2strips
    stript = -p.initial_dt * sbstrips
    firsts = 0
    strips = []
    for dt, fs, items in specs:
        stript += dt * sbstrips
        insts = []
        curs = 0
        for k, item in enumerate(items):
            sid, curt, ds = item[:3]
            target, rdx, rdy = item[3:] if len(item) > 3 else (None, 0, 0)
            ib = target if target is not None else syms[sid]
            pre, post = _adjust(p, ib)
            if k == 0:
                firsts += fs
                before = firsts
            else:
                before = curs + ds + p.dsoffset
            si = before + pre
            insts.append(Inst(sid, si, curt, target, rdx, rdy))
            curs = si + post
        strips.append((stript, insts))
    return strips


def aggregate_bitmap(syms, strips, w, h, rtemplate=0, rat=None):
    """The symbol an aggregate (REFAGGNINST > 1) decodes to."""
    tp = TextParams(refine=True, rtemplate=rtemplate, rat=rat)
    return encode_text(ArithText(MQ(), ceil_log2(max(2, len(syms)))), tp, syms, strips, w, h)


def letter_syms(chars, scale=1, bold=False):
    return [SymSpec(glyph(c, scale, bold)[0]) for c in chars]


def word_placements(text, index, syms, x, y, gap=1, scale=1):
    """Placements for a line of text whose capitals' top is at y."""
    out = []
    for ch in text:
        if ch == " ":
            x += 4 * scale
            continue
        sid = index[ch]
        _, top = glyph(ch, scale)
        out.append((sid, x, y + top))
        x += syms[sid].w + gap
    return out


def ordered(classes):
    """The symbols of height classes in coding order."""
    return [s for _, specs in classes for s in specs]


@fixture
def refine_t0():
    return refine_text(0, [(-2, -1), (1, -2)], True)


@fixture
def refine_t1():
    return refine_text(1, None, False)


def refine_text(template, at, tpgron):
    """An intermediate text region refined by an immediate refinement
    region (jbig2dec does not implement intermediate generic regions)."""
    st = Stream()
    chars = sorted(set("Refinement JBIG2".replace(" ", "")))
    classes = height_classes(letter_syms(chars, 2))
    syms = [s.bm for s in ordered(classes)]
    index = {ch: syms.index(glyph(ch, 2)[0]) for ch in chars}
    st.page_info(130, 60)
    add_generic(st, noise_picture(130, 60, 90 + template), template=3)
    d = encode_symdict(DictParams(template=1), [], classes)
    dn = add_dict(st, d)
    tp = TextParams(refcorner=CORNER_TL)
    pl = word_placements("Refinement", index, syms, 2, 2, scale=2) + \
        word_placements("JBIG2", index, syms, 20, 22, scale=2)
    tn, region = add_text(st, tp, syms, place_strips(tp, syms, pl), 110, 40, 8, 10, refs=(dn,),
                          stype=T_TEXT_INTERMEDIATE)
    target = noisy(region, random.Random(template), 120)
    add_refinement(st, target, 8, 10, OP_REPLACE, ref_seg=tn, template=template, at=at, tpgron=tpgron)
    return st


@fixture
def refine_page():
    """Refinement regions without a referred segment refine the page; they
    cover the whole page (jbig2dec uses the page origin as the reference's
    origin whatever the region's position)."""
    st = Stream()
    st.page_info(100, 56)
    base = mixed_picture(100, 56, 95)
    add_generic(st, base, template=1, tpgdon=True)
    t1 = noisy(base, random.Random(1), 200)
    add_refinement(st, t1, 0, 0, OP_REPLACE, template=0, at=[(-1, -2), (2, 1)], tpgron=True)
    t2 = noisy(t1, random.Random(2), 200)
    add_refinement(st, t2, 0, 0, OP_REPLACE, template=1)
    return st


@fixture
def refine_intermediate():
    """An intermediate refinement region (type 40) of the page (template
    0), refined again by an immediate one (template 1, REPLACE)."""
    st = Stream()
    st.page_info(90, 50)
    base = text_picture(90, 50, ["Twice", "refined"], 2)
    add_generic(st, base, mmr=True)
    mid = noisy(base, random.Random(3), 150)
    n = add_refinement(st, mid, 0, 0, OP_OR, template=0, stype=T_REFINE_INTERMEDIATE)
    final = noisy(mid, random.Random(4), 150)
    add_refinement(st, final, 0, 0, OP_REPLACE, ref_seg=n, template=1)
    return st


def glyph_set(chars, scales=(1,), variants=0, seed=0):
    """Symbols for the characters at the given scales, plus noisy variants."""
    rng = random.Random(seed)
    out = []
    seen = []
    for scale in scales:
        for ch in chars:
            g = glyph(ch, scale)[0]
            for v in range(variants + 1):
                bm = g if v == 0 else noisy(g, rng, 2 + v)
                if bm not in seen:
                    seen.append(bm)
                    out.append(SymSpec(bm))
    return out


def random_placements(rng, nsyms, n, w, h, syms, margin=4):
    out = []
    for _ in range(n):
        sid = rng.randrange(nsyms)
        b = syms[sid]
        out.append((sid, rng.randrange(-margin, w - b.w + margin), rng.randrange(-margin, h - b.h + margin)))
    return out


@fixture
def text_arith():
    st = Stream()
    classes = height_classes(glyph_set("AJbgkpqxy.,-27", (1, 2)))
    d = encode_symdict(DictParams(template=2), [], classes)
    dn = add_dict(st, d, glob=True)
    syms = d.exported
    st.page_info(300, 100)
    rng = random.Random(100)
    configs = [  # refcorner, transposed, log2strips, dsoffset, combop, defpixel, page op
        (CORNER_TL, False, 0, 0, OP_OR, 0, OP_OR),
        (CORNER_TR, False, 1, 3, OP_OR, 0, OP_OR),
        (CORNER_BL, False, 2, -2, OP_XOR, 1, OP_OR),
        (CORNER_BR, False, 3, 15, OP_AND, 1, OP_OR),
        (CORNER_TL, True, 1, -16, OP_OR, 0, OP_OR),
        (CORNER_TR, True, 0, 7, OP_XOR, 0, OP_OR),
        (CORNER_BL, True, 3, -9, OP_OR, 0, OP_OR),
        (CORNER_BR, True, 2, 1, OP_OR, 0, OP_XOR),
    ]
    for k, (corner, tr, l2, dso, combop, defpx, op) in enumerate(configs):
        tp = TextParams(refcorner=corner, transposed=tr, log2strips=l2, dsoffset=dso, combop=combop,
                        defpixel=defpx, initial_dt=rng.randrange(-3, 4))
        pl = random_placements(rng, len(syms), 12, 70, 44, syms)
        add_text(st, tp, syms, place_strips(tp, syms, pl), 70, 44, 2 + 74 * (k % 4), 4 + 50 * (k // 4), op,
                 refs=(dn,), stype=T_TEXT_LOSSLESS if k == 5 else T_TEXT)
    return st


def refined(sym, rng, grow=(0, 0), shift=(0, 0), flips=4):
    """A target for refining `sym`: resized by grow = (RDW, RDH) and noisy."""
    w, h = sym.w + grow[0], sym.h + grow[1]
    out = Bitmap(w, h)
    compose(out, sym, shift[0], shift[1], OP_REPLACE)
    return noisy(out, rng, flips)


@fixture
def text_refine():
    st = Stream()
    st.page_info(180, 64)
    classes = height_classes(glyph_set("ABCDEFGHabcdefgh", (2,)))
    d = encode_symdict(DictParams(template=0, at=[(4, -1), (-4, -1), (3, -2), (-3, -2)]), [], classes)
    dn = add_dict(st, d)
    syms = d.exported
    rng = random.Random(101)
    for k, (rt, rat, corner, tr) in enumerate([(0, [(-2, -1), (1, 2)], CORNER_TL, False),
                                               (1, None, CORNER_BR, True)]):
        tp = TextParams(refine=True, rtemplate=rt, rat=rat, refcorner=corner, transposed=tr, log2strips=1)
        pl = []
        for i in range(14):
            sid = rng.randrange(len(syms))
            x, y = rng.randrange(-2, 80), rng.randrange(-2, 50)
            if i % 2:
                grow = (rng.randrange(-1, 3), rng.randrange(-1, 3))
                target = refined(syms[sid], rng, grow, (rng.randrange(0, 2), rng.randrange(0, 2)))
                pl.append((sid, x, y, target, rng.randrange(-2, 3), rng.randrange(-2, 3)))
            else:
                pl.append((sid, x, y))
        add_text(st, tp, syms, place_strips(tp, syms, pl), 86, 60, 2 + 90 * k, 2, refs=(dn,))
    return st


def huffman_strips(p, syms, rng, dts, fss, dss, refine=None, curt=True, nsyms=None):
    """Strips coding the given DT, FS and DS values in order, with symbols
    from the first nsyms. `refine` is a list of (RDW, RDH, RDX, RDY) for
    some instances."""
    specs = []
    ds = list(dss)
    ref = list(refine or [])
    big = [i for i, b in enumerate(syms) if b.w >= 6 and b.h >= 6]
    nstrips = len(dts)
    picked = set(rng.sample(range(len(ds) + nstrips), len(ref)))
    count = 0
    for k, (dt, fs) in enumerate(zip(dts, fss)):
        n = 1 + (len(ds) + nstrips - k - 1) // (nstrips - k) if ds else 1
        items = []
        for i in range(n):
            d = ds.pop(0) if i > 0 else 0
            c = rng.randrange(1 << p.log2strips) if curt else 0
            count += 1
            if count - 1 in picked:
                rdw, rdh, rdx, rdy = ref.pop(0)
                sid = rng.choice(big)
                target = refined(syms[sid], rng, (rdw, rdh), (max(0, rdw // 2), max(0, rdh // 2)))
                items.append((sid, c, d, target, rdx, rdy))
            else:
                items.append((rng.randrange(nsyms or len(syms)), c, d))
        specs.append((dt, fs, items))
    assert not ds and not ref, (ds, ref)
    return chain_strips(p, syms, specs)


def pm(mags):
    """Each magnitude, then its negation."""
    return [v for m in mags for v in (m, -m)]


def huffman_dict(st):
    """A Huffman coded symbol dictionary in the globals with letters of
    three sizes and one large symbol."""
    specs = glyph_set("ACIJXbdgijlo.,-", (1, 2, 3)) + [SymSpec(glyph("W", 12)[0])]
    d = encode_symdict(DictParams(huff=True), [], height_classes(specs, by_width=True))
    return add_dict(st, d, glob=True), d.exported


@fixture
def text_huffman():
    st = Stream()
    dn, syms = huffman_dict(st)
    st.page_info(260, 120)
    rng = random.Random(102)
    regions = [
        # (FS, DS, DT) table selectors, DT values, FS values, DS values
        ((0, 0, 0), [1, 2, 4, 1, 5, 7, 9, 2, 13, 17, 21, 29, 45, 77, 141, 500, 1],
         [3] + pm([20, 50, 100, 200, 300, 700, 1500, 3000]),
         [-20, -10, -7, -5, -3, -2, -1, 0, 1, 2, 3, 10, 20, 30, 50, 100, 200, 300, 500, 1000, 2000]),
        ((1, 1, 1), [1, 2, 3, 1, 5, 6, 2, 8, 10, 11, 13, 17, 25, 41, 73, 200, 9],
         [3] + pm([10, 40, 100, 200, 300, 700, 1500]) + [3000, -3000],
         [-40, -20, -13, -9, -7, -5, -3, -1, 0, 1, 3, 5, 10, 40, 50, 100, 200, 300, 600, 1000, 2000, 4000]),
        ((0, 2, 2), [1, 2, 3, 4, 5, 7, 15, 17, 21, 29, 45, 77, 141, 300, 2],
         [3] + pm([20, 50, 100, 200, 300, 700, 1500, 3000]),
         [-30, -10, -5, -4, -3, -2, 0, 1, 2, 3, 4, 5, 10, 80, 110, 150, 250, 400, 800, 1500, 3000, 5000]),
    ]
    for k, (sel, dts, fss, dss) in enumerate(regions):
        fs, ds, dt = sel
        n = min(len(dts), len(fss))
        tp = TextParams(huff=True, log2strips=k, refcorner=(CORNER_TL, CORNER_BL, CORNER_TR)[k],
                        dsoffset=(0, -3, 5)[k], initial_dt=1,
                        tables=std_text_tables(fs, ds, dt), table_flags=(fs, ds, dt, 0, 0, 0, 0, 0))
        # The last region leaves the last 16 symbols unused (run code 34).
        strips = huffman_strips(tp, syms, rng, dts[:n], fss[:n], dss, nsyms=len(syms) - 16 if k == 2 else None)
        add_text(st, tp, syms, strips, 84, 116, 2 + 86 * k, 2, refs=(dn,))
    return st


@fixture
def text_huffman_refine():
    """Checked with poppler instead of jbig2dec, which decodes the
    refinement data of Huffman coded regions with an arithmetic decoder
    started at the beginning of the region's data: refinement with
    template 0 (whose AT bytes jbig2dec also skips in Huffman regions) and
    B.14, then template 1 and B.15."""
    st = Stream()
    st.unverified = "jbig2dec does not decode refinements in Huffman coded regions"
    st.poppler = True
    dn, syms = huffman_dict(st)
    st.page_info(176, 80)
    rng = random.Random(103)
    refs = [[(-2, 2, -2, 1), (-1, 1, 2, -1), (0, 0, 0, 2), (1, -1, -1, -2), (2, -2, 1, 0)],
            [(-5, 12, -30, 40), (6, 3, 20, -10), (10, -1, 7, -6), (3, 0, 4, 2), (1, 2, -3, 0), (0, 0, 0, -4),
             (-12, 2, -2, 1)]]
    for k, (sel, rt, rat) in enumerate([(0, 0, [(-1, -2), (2, 1)]), (1, 1, None)]):
        tp = TextParams(huff=True, refine=True, rtemplate=rt, rat=rat, log2strips=1, initial_dt=1,
                        tables=std_text_tables(0, 0, 0, sel, sel, sel, sel),
                        table_flags=(0, 0, 0, sel, sel, sel, sel, 0))
        n = len(refs[k]) + 4
        strips = huffman_strips(tp, syms, rng, [3 + 9 * i for i in range(4)], [3, 5, -2, 4],
                                [rng.randrange(1, 4) for _ in range(n - 4)], refs[k])
        add_text(st, tp, syms, strips, 84, 76, 2 + 88 * k, 2, refs=(dn,))
    return st


def blob(w, h, rng, density=0.04):
    """A symbol-like shape: a frame with random dots inside."""
    bm = Bitmap(w, h)
    for x in range(w):
        bm.set(x, 0)
        bm.set(x, h - 1)
    for y in range(h):
        bm.set(0, y)
        bm.set(w - 1, y)
    for y in range(1, h - 1):
        for x in range(1, w - 1):
            if rng.random() < density:
                bm.set(x, y)
    return bm


def sized_classes(spec, rng):
    """Height classes in coding order from [(height, [widths])]."""
    return [(h, [SymSpec(blob(w, h, rng)) for w in widths]) for h, widths in spec]


@fixture
def symdict_huffman():
    """Two Huffman coded dictionaries using the standard tables: the first
    (B.4, B.2, MMR collective bitmaps with EOFB) has height and width
    differences on every line of its tables; the second (B.5, B.3, MMR
    without EOFB) takes the first's symbols as input, has decreasing
    heights and widths, and exports some of the input and new symbols."""
    st = Stream()
    rng = random.Random(104)
    # DH 1, 2, 3, 5, 20, 80; DW: 0, 1, 2, 5, 20, 80 and OOB.
    a = sized_classes([(1, [3, 5]), (3, [4, 4, 5, 7, 12, 32, 112]), (6, [20, 21]), (11, [8, 10, 15]),
                       (31, [6, 26]), (111, [2, 3])], rng)
    da = encode_symdict(DictParams(huff=True, collective="mmr"), [], a)
    na = add_dict(st, da)
    # DH 300, -260, -10, 0, 1, 2, 3, 6, 20; DW 300, -290, 0, 1, 2, 5, 22, -5.
    b = sized_classes([(300, [2]), (40, [300, 10, 10, 11, 13, 18, 40, 35]), (30, [3]), (30, [4]),
                       (31, [5]), (33, [6]), (36, [7]), (42, [8]), (62, [9])], rng)
    nin = len(da.exported)
    nnew = sum(len(s) for _, s in b)
    export = [i % 3 == 0 for i in range(nin)] + [i not in (2, 3, 4, 9, 10) for i in range(nnew)]
    db = encode_symdict(DictParams(huff=True, collective="mmr", eofb=False, table_flags=(1, 1, 0, 0)),
                        da.exported, b, export)
    nb = add_dict(st, db, refs=(na,))
    st.page_info(400, 330)
    syms = da.exported + db.exported
    tp = TextParams(huff=True, refcorner=CORNER_BL, log2strips=2, tables=std_text_tables(1, 1, 1),
                    table_flags=(1, 1, 1, 0, 0, 0, 0, 0), initial_dt=1)
    pl = []
    x, y = 2, 2
    for sid in list(range(len(syms))) * 2:
        b = syms[sid]
        if x + b.w > 398:
            x, y = 2, y + 40
        if b.h > 100:
            pl.append((sid, 396 - (sid % 4) * 4, 4 + (sid % 2) * 4))
            continue
        pl.append((sid, x, y))
        x += b.w + 2
    strips = place_strips(tp, syms, [p for p in pl if p[2] < 330])
    add_text(st, tp, syms, strips, 400, 330, refs=(na, nb))
    return st


def add_table(st, table, glob=False, number=None):
    return st.add(T_TABLES, table.segment_data(), glob=glob, number=number)


@fixture
def huffman_custom():
    """Huffman coded dictionaries and text region using table segments
    (type 53): DH, DW and BMSIZE tables for the dictionaries, FS, DS and DT
    tables for the text region. The FS table has a line with PREFLEN 0, DT
    can be 0 and the DS table is written with wider HTPS and HTRS fields
    than needed."""
    st = Stream()
    dh = CustomTable(1, [(1, 1), (2, 3)], 3, 3)
    dw = CustomTable(0, [(2, 0), (2, 2), (3, 4)], 4, 4, 2)
    bmsize = CustomTable(0, [(1, 0), (2, 8)], 3, 3, htrs=5)
    fs = CustomTable(-8, [(2, 3), (0, 2), (1, 4), (3, 6)], 4, 4)
    ds = CustomTable(-2, [(2, 2), (2, 3), (3, 5)], 4, 4, 2, htps=5, htrs=7)
    dt = CustomTable(0, [(1, 0), (2, 2), (3, 4)], 4, 4, htrs=4)
    for t in (dh, dw, bmsize, fs, ds, dt):
        assert t.table.kraft() == 1.0
    td = [add_table(st, t, glob=True) for t in (dh, dw, bmsize)]
    rng = random.Random(105)
    # DH: 1, 2, 3, 10, 11 and below 1; DW: 0, 1..4, 5..20, 21 and more, below 0.
    c1 = sized_classes([(3, [2, 2, 3, 7, 30, 3]), (5, [4, 5]), (8, [6, 26, 27]), (18, [9]), (29, [12]),
                        (20, [8, 8])], rng)
    tables = {"dh": dh.table, "dw": dw.table, "bmsize": bmsize.table}
    d1 = encode_symdict(DictParams(huff=True, tables=dict(tables), table_flags=(3, 3, 1, 0)), [], c1)
    n1 = add_dict(st, d1, refs=td, glob=True)
    c2 = sized_classes([(4, [5, 9, 9]), (6, [3, 4, 22])], rng)
    # The second dictionary exports the first's symbols too, so the text
    # region refers to four segments (the long form of the referred-to
    # segments field is tested by "segments").
    d2 = encode_symdict(DictParams(huff=True, tables=dict(tables), table_flags=(3, 3, 1, 0), collective="mmr"),
                        d1.exported, c2, [True] * (len(d1.exported) + sum(len(c) for _, c in c2)))
    n2 = add_dict(st, d2, refs=td + [n1])
    st.page_info(160, 100)
    tt = [add_table(st, t) for t in (fs, ds, dt)]
    syms = d2.exported
    tp = TextParams(huff=True, log2strips=1, initial_dt=-2,
                    tables={"fs": fs.table, "ds": ds.table, "dt": dt.table},
                    table_flags=(3, 3, 3, 0, 0, 0, 0, 0))
    # FS: -8..-1, 4..19, 20..83, below -8, 84 and more (never 0..3);
    # DS: -2..1, 2..9, 10..41, below -2, 42 and more; DT: 0, 1..4,
    # 5..20, 21 and more (never below 0).
    specs = [(0, 5, [(0, 0, 0), (3, 1, 1), (5, 0, -2), (7, 1, 3)]),
             (4, 8, [(1, 0, 0), (12, 1, 12), (14, 0, -6)]),
             (0, -5, [(2, 1, 0), (9, 0, 45), (4, 1, 1)]),
             (13, 30, [(6, 0, 0), (8, 0, 0), (10, 1, 7)]),
             (3, -12, [(11, 0, 0), (13, 1, 2)]),
             (25, 90, [(15, 0, 0), (17, 1, 40)]),
             (2, -100, [(16, 0, 0), (18, 0, -1), (19, 1, 50)])]
    strips = chain_strips(tp, syms, specs)
    add_text(st, tp, syms, strips, 156, 96, 2, 2, refs=[n2] + tt)
    return st


def word_aggregate(text, allsyms, index, rng=None, refine_every=0, rtemplate=0, rat=None):
    """A SymSpec of a word aggregated from letter symbols (REFAGGNINST > 1);
    every `refine_every`-th letter is refined."""
    pl = []
    x = 0
    for k, ch in enumerate(text):
        sid = index[ch]
        top = glyph(ch, 2)[1]
        b = allsyms[sid]
        if refine_every and k % refine_every == refine_every - 1:
            target = refined(b, rng, (rng.randrange(0, 2), rng.randrange(0, 2)), (0, 0), 3)
            pl.append((sid, x, top, target, rng.randrange(-1, 2), rng.randrange(-1, 2)))
            x += target.w + 1
        else:
            pl.append((sid, x, top))
            x += b.w + 1
    w = x - 1
    h = max(p[2] + (p[3] if len(p) > 3 else allsyms[p[0]]).h for p in pl)
    tp = TextParams(refine=True)
    strips = place_strips(tp, allsyms, pl)
    bm = aggregate_bitmap(allsyms, strips, w, h, rtemplate, rat)
    return SymSpec(bm, agg=strips)


def refagg_dicts(st, huff, rng, rtemplate, rat, tables=None, table_flags=(0, 0, 0, 0), glob=False,
                 agg_refine=True):
    """A dictionary of letters and a refinement/aggregate dictionary using
    it: refinements of input symbols and of its own symbols, words
    aggregated from letters (some refined if agg_refine) and from its own
    symbols."""
    every = (lambda n: n) if agg_refine else (lambda n: 0)
    letters = "aehilnorst"
    base = letter_syms(letters, 2)
    d1 = encode_symdict(DictParams(huff=huff, template=1), [], height_classes(base))
    n1 = add_dict(st, d1, glob=glob)
    insyms = d1.exported
    index = {ch: insyms.index(glyph(ch, 2)[0]) for ch in letters}
    new = []

    def allsyms():
        return insyms + [s.bm for s in new]
    # Created in coding order (non-decreasing height): refinements of
    # input symbols and of a new symbol (REFAGGNINST 1), aggregates of
    # letters, some refined, and of new symbols.
    for ch, rdx, rdy in (("a", 0, 0), ("e", 1, -1)):
        sid = index[ch]
        new.append(SymSpec(noisy(insyms[sid], rng, 5), refine=(sid, rdx, rdy)))
    new.append(SymSpec(noisy(new[1].bm, rng, 4), refine=(len(insyms) + 1, 0, 1)))
    new.append(word_aggregate("rose", allsyms(), index, rng, every(3), rtemplate, rat))
    new.append(SymSpec(noisy(insyms[index["t"]], rng, 5), refine=(index["t"], -1, 1)))
    for word in ("the", "tin"):
        new.append(word_aggregate(word, allsyms(), index, rtemplate=rtemplate, rat=rat))
    the, small = len(insyms) + 5, len(insyms) + 2
    tp = TextParams(refine=True)
    syms = allsyms()
    pair = [(the, 0, 0), (small, syms[the].w + 3, syms[the].h - syms[small].h)]
    w = syms[the].w + 3 + syms[small].w
    new.append(SymSpec(aggregate_bitmap(syms, place_strips(tp, syms, pair), w, syms[the].h, rtemplate, rat),
                       agg=place_strips(tp, syms, pair)))
    new.append(word_aggregate("listen", allsyms(), index, rng, every(2), rtemplate, rat))
    heights = [s.bm.h for s in new]
    assert heights == sorted(heights), heights
    classes = height_classes(new)
    total = len(insyms) + len(new)
    export = [i % 2 == 0 for i in range(len(insyms))] + [True] * len(new)
    p = DictParams(huff=huff, refagg=True, template=2, rtemplate=rtemplate, rat=rat, tables=tables,
                   table_flags=table_flags)
    return n1, d1, p, classes, export, total


@fixture
def symdict_refagg():
    """Arithmetic refinement/aggregate symbol dictionary (SDREFAGG 1) with
    refinement template 0. No instance in the aggregates is refined:
    jbig2dec does not pass SDRAT on to them."""
    st = Stream()
    rng = random.Random(106)
    n1, d1, p, classes, export, _ = refagg_dicts(st, False, rng, 0, [(-1, -1), (1, -2)], agg_refine=False)
    d2 = encode_symdict(p, d1.exported, classes, export)
    n2 = add_dict(st, d2, refs=(n1,))
    st.page_info(200, 60)
    syms = d2.exported
    tp = TextParams(log2strips=3, refcorner=CORNER_TL)
    pl = []
    x, y = 2, 2
    for sid in range(len(syms)):
        if x + syms[sid].w > 196:
            x, y = 2, y + 26
        pl.append((sid, x, y))
        x += syms[sid].w + 4
    add_text(st, tp, syms, place_strips(tp, syms, pl), 200, 60, refs=(n2,))
    return st


def grid_text(st, syms, refs, w, h, p=None, order=None, x0=2, y0=2, gap=3, line=None):
    """A text region showing the symbols in rows."""
    p = p or TextParams(log2strips=2)
    order = list(range(len(syms))) if order is None else order
    line = line or max(syms[i].h for i in order) + 3
    pl = []
    x, y = x0, y0
    for sid in order:
        b = syms[sid]
        if x + b.w > w - 2:
            x, y = x0, y + line
        pl.append((sid, x, y))
        x += b.w + gap
    assert y + line <= h + 3, "text does not fit"
    return add_text(st, p, syms, place_strips(p, syms, pl), w, h, refs=refs)


@fixture
def symdict_chain():
    """Chained arithmetic dictionaries: letters in the globals; a
    refinement/aggregate dictionary (refinement template 1, refined
    instances in aggregates) exporting some of its input symbols; a generic
    dictionary (template 3, AT pixel) exporting input symbols from its
    first one; a dictionary of two input dictionaries with no new symbols."""
    st = Stream()
    rng = random.Random(107)
    na, da, p, classes, export, _ = refagg_dicts(st, False, rng, 1, None, glob=True)
    db = encode_symdict(p, da.exported, classes, export)
    nb = add_dict(st, db, refs=(na,))
    new = letter_syms("ABC123", 2)
    ninput = len(db.exported)
    export = [i < 3 or i in (7, 8) for i in range(ninput)] + [k != 2 for k in range(len(new))]
    dc = encode_symdict(DictParams(template=3, at=[(-3, -1)]), db.exported, height_classes(new), export)
    nc = add_dict(st, dc, refs=(nb,))
    dd = encode_symdict(DictParams(), da.exported + dc.exported, [],
                        [i % 3 == 1 for i in range(len(da.exported) + len(dc.exported))])
    nd = add_dict(st, dd, refs=(na, nc))
    st.page_info(240, 110)
    syms = dc.exported + dd.exported
    grid_text(st, syms, (nc, nd), 240, 110, TextParams(log2strips=1, refcorner=CORNER_BR, transposed=False))
    return st


@fixture
def symdict_refagg_huff():
    """Checked with poppler instead of jbig2dec (see text-huffman-refine):
    a Huffman coded
    refinement/aggregate dictionary (B.5, B.3, widths decreasing within
    height classes) with a table segment for REFAGGNINST,
    and a Huffman coded text region with refinement (template 0) using
    table segments for RDW, RDH, RDX, RDY and RSIZE; the region refers to
    six segments (long form)."""
    st = Stream()
    st.unverified = "jbig2dec does not decode refinements in Huffman coded regions"
    st.poppler = True
    rng = random.Random(108)
    agginst = CustomTable(1, [(2, 0), (1, 2), (3, 3)], 4, 4)
    ta = add_table(st, agginst)
    _, da, p, classes, export, _ = refagg_dicts(st, True, rng, 0, [(-2, -1), (0, 1)],
                                                tables={"agginst": agginst.table}, table_flags=(1, 1, 0, 1))
    na = st.number - 1
    db = encode_symdict(p, da.exported, classes, export)
    nb = add_dict(st, db, refs=(na, ta))
    rdw = CustomTable(-2, [(2, 1), (1, 0), (3, 1)], 4, 4)
    rdh = CustomTable(-1, [(2, 0), (1, 0), (3, 0)], 4, 4)
    rdx = CustomTable(-3, [(2, 1), (2, 1), (2, 1)], 3, 3)
    rdy = CustomTable(-1, [(2, 0), (1, 0), (3, 0)], 4, 4, htps=4)
    rsize = CustomTable(0, [(1, 5), (2, 7)], 3, 3)
    tabs = [rdw, rdh, rdx, rdy, rsize]
    tt = [add_table(st, t) for t in tabs]
    st.page_info(200, 64)
    syms = db.exported
    tables = std_text_tables()
    tables.update(zip(("rdw", "rdh", "rdx", "rdy", "rsize"), (t.table for t in tabs)))
    tp = TextParams(huff=True, refine=True, rat=[(-1, -1), (-1, 1)], log2strips=1, initial_dt=1,
                    tables=tables, table_flags=(0, 0, 0, 3, 3, 3, 3, 1))
    pl = []
    x, y = 2, 2
    for k, sid in enumerate(list(range(len(syms))) * 2):
        b = syms[sid]
        if x + b.w > 196:
            x, y = 2, y + 20
        if k % 3 == 1:
            rw, rh = rng.randrange(-2, 3), rng.randrange(-1, 2)
            target = refined(b, rng, (rw, rh), (max(0, rw), max(0, rh)), 4)
            pl.append((sid, x, y, target, rng.randrange(-3, 3), rng.randrange(-1, 2)))
            x += target.w + 3
        else:
            pl.append((sid, x, y))
            x += b.w + 3
    add_text(st, tp, syms, place_strips(tp, syms, pl), 200, 64, refs=[nb] + tt)
    return st


@fixture
def symdict_context():
    """Not checked by any decoder (jbig2dec does not implement it; poppler
    compares the context count with the template's context bits and never
    reuses them): a dictionary retaining its bitmap coding contexts, one
    using and retaining them (same template and AT pixels), and one using
    those."""
    st = Stream()
    st.unverified = "neither jbig2dec nor poppler reuses bitmap coding contexts"
    p1 = DictParams(template=0, at=[(2, -1), (-3, -1), (1, -2), (-2, -2)], ctx_retained=True)
    d1 = encode_symdict(p1, [], height_classes(letter_syms("abcdefg", 2)))
    n1 = add_dict(st, d1, glob=True)
    p2 = DictParams(template=0, at=p1.at, ctx_used=True, ctx_retained=True, gb=p1.gb)
    d2 = encode_symdict(p2, d1.exported, height_classes(letter_syms("abcdefg", 3)),
                        [True] * 14)
    n2 = add_dict(st, d2, refs=(n1,))
    p3 = DictParams(template=0, at=p1.at, ctx_used=True, gb=p2.gb)
    d3 = encode_symdict(p3, d2.exported, height_classes(letter_syms("hijk", 3)), [True] * 18)
    n3 = add_dict(st, d3, refs=(n2,))
    st.page_info(180, 64)
    grid_text(st, d3.exported, (n3,), 180, 64)
    return st


@fixture
def segments():
    """Segment header forms and segments to skip: an ASCII comment and an
    unknown non-necessary extension (62), a profiles segment (52) and a
    colour palette (54, last as jbig2dec stops there); a dictionary with page association 0 in the page
    stream; a 4-byte page association field; segment numbers above 256
    and 65536 (2- and 4-byte referred-to segment numbers); a text region
    referring to seven dictionaries (long form of the referred-to
    segment count, with one byte of retention flags)."""
    st = Stream()
    st.add(T_EXTENSION, struct.pack(">I", 0x20000000) + b"Fixture\0segments\0\0")
    st.add(T_PROFILES, struct.pack(">II", 1, 1))
    st.page_info(200, 72)
    st.add(T_EXTENSION, struct.pack(">I", 0x00000007) + b"skip me")
    words = ["Seg", "ment", "num", "bers", "ref", "er", "red"]
    dicts = []
    numbers = [(5, {"page": 0}), (6, {"page4": True}), (300, {}), (65537, {}), (65538, {"page4": True}),
               (65539, {}), (70000, {})]
    for word, (number, kw) in zip(words, numbers):
        d = encode_symdict(DictParams(template=2), [], height_classes(letter_syms(word, 2)))
        dicts.append((add_dict(st, d, number=number, **kw), d))
        if number == 300:
            syms = [x for _, dd in dicts for x in dd.exported]
            grid_text(st, syms, [n for n, _ in dicts], 196, 24, x0=2, y0=2)
    syms = [x for _, d in dicts for x in d.exported]
    grid_text(st, syms, [n for n, _ in dicts], 200, 72, TextParams(log2strips=3), y0=26)
    # Last: jbig2dec stops decoding at a colour palette segment.
    st.add(T_PALETTE, bytes(range(12)))
    st.allow = ("color palette", "non-necessary extension", "treating as end of file", "jbig2 page stream")
    return st


@fixture
def segments_long():
    """Checked with poppler instead of jbig2dec: a text region referring
    to nine dictionaries, so that the retention flags of the long form
    take two bytes; jbig2dec reads floor((count + 1) / 8) bytes instead of
    ceil((count + 1) / 8) (poppler reads floor((count + 9) / 8), wrong for
    counts of 7 modulo 8, as in "segments")."""
    st = Stream()
    st.unverified = "jbig2dec reads too few retention flag bytes"
    st.poppler = True
    st.page_info(120, 20)
    refs, syms = [], []
    for ch in "ABCDEFGHI":
        d = encode_symdict(DictParams(template=1), [], height_classes(letter_syms(ch, 2)))
        refs.append(add_dict(st, d))
        syms += d.exported
    grid_text(st, syms, refs, 120, 20)
    return st


@fixture
def colour():
    """The colour extension (T.88 Amd.3) as a PDF filter delivers it (one
    bit per pixel, colours dropped): a page that may hold coloured
    segments, its default pixel 1 ignored (transparent); two colour
    palettes (54: sRGB with a second flags byte, three 1-byte components;
    RGB with 2-byte components); plain text; over it coloured generic
    regions (COLEXTFLAG, REPLACE, the colour ID last), arithmetic coded
    and ending short (short_flush), so that a decoder reading the ID as
    data goes wrong, and MMR; a coloured text region whose overlapping
    instances go in with REPLACE (its SBCOMBOP field says OR), ending
    short, its colour section last (read as data, it spoils the last
    strip's OOB); the coloured regions' backgrounds transparent; then a
    plain region XORed over everything."""
    st = Stream()
    st.unverified = "jbig2dec gives up on coloured pages, poppler ignores the colour extension"
    st.page_info(160, 100, default_pixel=1, coloured=True)
    pal1 = st.add(T_PALETTE, palette_data([(204, 0, 0), (0, 102, 204), (0, 153, 0)], space=1, more_flags=1))
    pal2 = st.add(T_PALETTE, palette_data([(0x1234, 0x5678, 0x9ABC)], space=0, complen=2))
    add_generic(st, text_picture(156, 46, ["Colour", "regions"], 2, extra=False), 2, 2)
    add_generic(st, shapes_picture(90, 56, 71), 50, 10, OP_REPLACE, template=1, tpgdon=True, colour=32,
                refs=(pal1,))
    add_generic(st, noise_picture(40, 30, 72), 6, 30, OP_REPLACE, mmr=True, eofb=False, colour=4)
    d = encode_symdict(DictParams(template=2), [], height_classes(letter_syms("ABOX", 3)))
    n = add_dict(st, d)
    syms = d.exported
    pl = [(k % len(syms), 4 + 9 * k, 4 + (k % 3) * 5) for k in range(10)]
    tp = TextParams(log2strips=1, colour=bytes([0x00, 0x01, 0x20, 0x21, 0x04]))
    add_text(st, tp, syms, place_strips(tp, syms, pl), 110, 34, 40, 62, OP_REPLACE, refs=(n, pal1, pal2))
    add_generic(st, shapes_picture(60, 40, 73), 96, 54, OP_XOR, template=3)
    return st


BAYER4 = [[0, 8, 2, 10], [12, 4, 14, 6], [3, 11, 1, 9], [15, 7, 13, 5]]


def dither_patterns(size=4, levels=16):
    """Patterns of increasing darkness from an ordered dither matrix."""
    pats = []
    for v in range(levels):
        bm = Bitmap(size, size)
        for y in range(size):
            for x in range(size):
                if BAYER4[y % 4][x % 4] * levels < v * 16:
                    bm.set(x, y)
        pats.append(bm)
    return pats


def radial_gray(hgw, hgh, levels, cx, cy):
    return [[min(levels - 1, int(((mg - cy) ** 2 + (ng - cx) ** 2) ** 0.5 * levels / max(hgw, hgh) * 1.4))
             for ng in range(hgw)] for mg in range(hgh)]


def add_pattern_dict(st, patterns, template=0, mmr=False, glob=False):
    n = st.add(T_PATTERN, pattern_dict_data(patterns, template, mmr), glob=glob)
    st.results[n] = patterns
    return n


def add_halftone(st, pdict, w, h, gray, hgx, hgy, hrx, hry, x=0, y=0, op=OP_OR, stype=T_HALFTONE, **kw):
    data, region = halftone_data(w, h, st.results[pdict], gray, hgx, hgy, hrx, hry, x=x, y=y, op=op, **kw)
    n = st.add(stype, data, (pdict,))
    if stype == T_HALFTONE_INTERMEDIATE:
        st.results[n] = region
    else:
        st.place(region, x, y, op)
    return n, region


@fixture
def halftone_arith():
    """Arithmetic pattern dictionaries (templates 0 and 1) and halftone
    regions: a grid rotated by about 30 degrees with skipping (template
    0, HCOMBOP OR) and an axis-aligned one with overlapping patterns
    (template 2, HCOMBOP REPLACE) at an offset, in a lossless region
    (23)."""
    st = Stream()
    pats = dither_patterns()
    p0 = add_pattern_dict(st, pats, template=0, glob=True)
    st.page_info(220, 100)
    gray = radial_gray(36, 36, 16, 18, 18)
    import math
    r = 4 * 256
    hrx, hry = int(r * math.cos(math.radians(30))), int(r * math.sin(math.radians(30)))
    add_halftone(st, p0, 100, 96, gray, -60 * 256, 20 * 256, hrx, hry, 2, 2, template=0, skip=True)
    pats1 = dither_patterns(6, 9)
    p1 = add_pattern_dict(st, pats1, template=1)
    gray1 = [[(mg + ng) % 9 for ng in range(18)] for mg in range(15)]
    add_halftone(st, p1, 108, 90, gray1, 0, 0, 5 * 256, 0, 108, 4, template=2, combop=OP_REPLACE,
                 stype=T_HALFTONE_LOSSLESS)
    return st


@fixture
def halftone_defpixel():
    """Checked with poppler instead of jbig2dec, which fills the region
    with bytes of value 1 instead of 1 bits: halftone regions with
    HDEFPIXEL 1 and HCOMBOP XOR and XNOR (poppler gets AND wrong)."""
    st = Stream()
    st.unverified = "jbig2dec fills HDEFPIXEL 1 regions wrongly"
    st.poppler = True
    pats = dither_patterns(6, 9)
    p = add_pattern_dict(st, pats, template=2)
    st.page_info(120, 64)
    gray = [[(mg * ng) % 9 for ng in range(11)] for mg in range(10)]
    # Patterns 6 wide 7 apart leave a column of HDEFPIXEL between them.
    add_halftone(st, p, 60, 60, gray, 0, 0, 7 * 256, 0, 0, 2, combop=OP_XOR, defpixel=1)
    add_halftone(st, p, 56, 60, gray, 3 * 256, 256, 6 * 256, 0, 62, 2, combop=OP_XNOR, defpixel=1, template=1)
    return st


@fixture
def halftone_mmr():
    """MMR pattern dictionary and MMR halftone region with HCOMBOP XOR over
    a generic region."""
    st = Stream()
    pats = dither_patterns(5, 12)
    st.page_info(120, 80)
    add_generic(st, text_picture(120, 80, ["XOR", "halftone"], 2), template=1)
    p = add_pattern_dict(st, pats, mmr=True)
    gray = radial_gray(22, 14, 12, 4, 7)
    add_halftone(st, p, 112, 72, gray, 256, 2 * 256, 5 * 256, 0, 4, 4, mmr=True, combop=OP_XOR, op=OP_XOR)
    return st


@fixture
def halftone_refine():
    """Checked with poppler instead of jbig2dec, which puts intermediate
    halftone regions on the page: an intermediate halftone region (20)
    refined by a refinement region (42, template 0)."""
    st = Stream()
    st.unverified = "jbig2dec does not keep intermediate halftone regions"
    st.poppler = True
    pats = dither_patterns()
    p = add_pattern_dict(st, pats, template=3)
    st.page_info(90, 70)
    gray = radial_gray(20, 16, 16, 10, 8)
    n, region = add_halftone(st, p, 80, 64, gray, 0, 0, 4 * 256, 0, 5, 3, stype=T_HALFTONE_INTERMEDIATE,
                             template=1)
    target = noisy(region, random.Random(9), 120)
    add_refinement(st, target, 5, 3, OP_OR, ref_seg=n, template=0)
    return st


# ----------------------------------------------------------------- ints.jb2

INTS = [0, 1, -1, 2, 3, -3, 4, 19, -19, 20, 83, -83, 84, 339, -339, 340, 4435, -4435, 4436, 65535, -65535,
        1000000, -1000000, 2147483647, -2147483647, None, 7, None]
IDS5 = [0, 31, 17, 1, 30]
IDS1 = [1, 0, 1]


def ints_data():
    mq = MQ()
    cx = ia_ctx()
    for v in INTS:
        encode_int(mq, cx, v)
    cx = iaid_ctx(5)
    for v in IDS5:
        encode_iaid(mq, cx, 5, v)
    cx = iaid_ctx(1)
    for v in IDS1:
        encode_iaid(mq, cx, 1, v)
    return mq.flush()


class MQDecoder:
    """The MQ decoder as T.800 C.3 describes it (a different formulation
    from the encoder's), to check ints.jb2."""

    def __init__(self, data):
        self.data = data
        self.bp = 0
        self.c = self.byte(0) << 16
        self.bytein()
        self.c = (self.c << 7) & 0xFFFFFFFF
        self.ct -= 7
        self.a = 0x8000

    def byte(self, i):
        return self.data[i] if i < len(self.data) else 0xFF

    def bytein(self):
        if self.byte(self.bp) == 0xFF:
            if self.byte(self.bp + 1) > 0x8F:
                self.c += 0xFF00
                self.ct = 8
            else:
                self.bp += 1
                self.c += self.byte(self.bp) << 9
                self.ct = 7
        else:
            self.bp += 1
            self.c += self.byte(self.bp) << 8
            self.ct = 8

    def decode(self, cx, i):
        qe, nmps, nlps, switch = QE[cx.i[i]]
        mps = cx.mps[i]
        self.a -= qe
        if (self.c >> 16) < qe:
            if self.a < qe:
                d = mps
                cx.i[i] = nmps
            else:
                d = 1 - mps
                if switch:
                    cx.mps[i] = 1 - mps
                cx.i[i] = nlps
            self.a = qe
        else:
            self.c -= qe << 16
            if self.a & 0x8000:
                return mps
            if self.a < qe:
                d = 1 - mps
                if switch:
                    cx.mps[i] = 1 - mps
                cx.i[i] = nlps
            else:
                d = mps
                cx.i[i] = nmps
        while True:
            if self.ct == 0:
                self.bytein()
            self.a <<= 1
            self.c = (self.c << 1) & 0xFFFFFFFF
            self.ct -= 1
            if self.a & 0x8000:
                return d


def decode_int(dec, cx):
    prev = 1

    def bit():
        nonlocal prev
        d = dec.decode(cx, prev)
        prev = ((prev << 1) | d) if prev < 256 else ((((prev << 1) | d) & 511) | 256)
        return d

    s = bit()
    k = 0  # the prefix: k 1 bits, then a 0 bit unless k is 5
    while k < 5 and bit():
        k += 1
    lo, nbits, _ = INT_RANGES[k]
    v = 0
    for _ in range(nbits):
        v = (v << 1) | bit()
    v += lo
    if s and v == 0:
        return None
    return -v if s else v


def decode_iaid(dec, cx, codelen):
    prev = 1
    for _ in range(codelen):
        prev = (prev << 1) | dec.decode(cx, prev)
    return prev - (1 << codelen)


def check_ints(data):
    dec = MQDecoder(data)
    cx = ia_ctx()
    got = [decode_int(dec, cx) for _ in INTS]
    cx = iaid_ctx(5)
    got5 = [decode_iaid(dec, cx, 5) for _ in IDS5]
    cx = iaid_ctx(1)
    got1 = [decode_iaid(dec, cx, 1) for _ in IDS1]
    if (got, got5, got1) != (INTS, IDS5, IDS1):
        raise SystemExit("ints.jb2 does not decode: %r %r %r" % (got, got5, got1))


# ---------------------------------------------------------------------- PDF


class PDF:
    """A minimal PDF writer: numbered objects, then the xref table."""

    def __init__(self):
        self.objs = []

    def add(self, body):
        self.objs.append(body if isinstance(body, bytes) else body.encode())
        return len(self.objs)

    def reserve(self):
        self.objs.append(None)
        return len(self.objs)

    def set(self, num, body):
        self.objs[num - 1] = body if isinstance(body, bytes) else body.encode()

    def stream(self, entries, data):
        return self.add(b"<< %s /Length %d >>\nstream\n" % (entries.encode(), len(data)) + data
                        + b"\nendstream")

    def write(self, root):
        out = bytearray(b"%PDF-1.5\n%\xe2\xe3\xcf\xd3\n")
        offsets = []
        for i, body in enumerate(self.objs, 1):
            offsets.append(len(out))
            out += b"%d 0 obj\n" % i + body + b"\nendobj\n"
        xref = len(out)
        out += b"xref\n0 %d\n0000000000 65535 f \n" % (len(self.objs) + 1)
        for off in offsets:
            out += b"%010d 00000 n \n" % off
        out += b"trailer\n<< /Size %d /Root %d 0 R >>\nstartxref\n%d\n%%%%EOF\n" % (len(self.objs) + 1, root, xref)
        return bytes(out)


PT = 0.72  # points per pixel: 1:1 at 100 dpi


def layout(sizes, width, gap=14, margin=20):
    """Top-left pixel positions flowing the sizes into rows."""
    out = []
    x, y, row = margin, margin, 0
    for w, h in sizes:
        if x + w > width - margin and x > margin:
            x, y, row = margin, y + row + gap, 0
        out.append((x, y))
        x += w + gap
        row = max(row, h)
    return out, y + row + margin


def build_pdf(pages, streams, page_w=850, page_h=1100):
    """A PDF of pages of images: each page is a list of (name, mode) where
    mode is "gray", "flate" (FlateDecode then JBIG2Decode), "mask" (an
    /ImageMask filled blue), "inverted" (/Decode [1 0]) or "inline" (the
    globals' segments put before the page's, no /JBIG2Globals). Returns the
    PDF and the placements (page index, name, mode, x, y, w, h) in pixels
    from the top left."""
    pdf = PDF()
    pages_num = pdf.reserve()
    kids = []
    placements = []
    globs = {}
    for pi, items in enumerate(pages):
        sizes = [(streams[n].model.w, streams[n].model.h) for n, _ in items]
        pos, used = layout(sizes, page_w)
        assert used <= page_h, "page %d overflows" % (pi + 1)
        content = []
        xobjs = []
        for k, ((name, mode), (x, y), (w, h)) in enumerate(zip(items, pos, sizes)):
            st = streams[name]
            entries = "/Type /XObject /Subtype /Image /Width %d /Height %d" % (w, h)
            if mode == "mask":
                entries += " /ImageMask true"
            else:
                entries += " /ColorSpace /DeviceGray /BitsPerComponent 1"
            if mode == "inverted":
                entries += " /Decode [1 0]"
            parms = ""
            data = bytes(st.page)
            if mode == "inline":
                data = bytes(st.glob) + data
            elif st.glob:
                if name not in globs:
                    globs[name] = pdf.stream("", bytes(st.glob))
                parms = "<< /JBIG2Globals %d 0 R >>" % globs[name]
            if mode == "flate":
                entries += " /Filter [/FlateDecode /JBIG2Decode] /DecodeParms [null %s]" % (parms or "null")
                data = zlib.compress(data, 9)
            else:
                entries += " /Filter /JBIG2Decode"
                if parms:
                    entries += " /DecodeParms " + parms
            xobjs.append("/Im%d %d 0 R" % (k, pdf.stream(entries, data)))
            bottom = page_h - y - h

            def f(v):
                return ("%.2f" % (v * PT)).rstrip("0").rstrip(".")
            # The frame's 1-pixel line runs 2 pixels outside the image.
            content.append("%s %s %s %s re S" % (f(x - 1.5), f(bottom - 1.5), f(w + 3), f(h + 3)))
            fill = "0 0 1 rg " if mode == "mask" else ""
            content.append("q %s%s 0 0 %s %s %s cm /Im%d Do Q" % (fill, f(w), f(h), f(x), f(bottom), k))
            placements.append((pi, name, mode, x, y, w, h))
        body = ("0.72 w 0.6 G\n" + "\n".join(content) + "\n").encode()
        cnum = pdf.stream("", body)
        kids.append(pdf.add("<< /Type /Page /Parent %d 0 R /MediaBox [0 0 %s %s] /Resources << /XObject << %s >> >> "
                            "/Contents %d 0 R >>" % (pages_num, ("%.2f" % (page_w * PT)).rstrip("0").rstrip("."),
                                                     ("%.2f" % (page_h * PT)).rstrip("0").rstrip("."),
                                                     " ".join(xobjs), cnum)))
    pdf.set(pages_num, "<< /Type /Pages /Kids [%s] /Count %d >>" % (" ".join("%d 0 R" % k for k in kids), len(kids)))
    root = pdf.add("<< /Type /Catalog /Pages %d 0 R >>" % pages_num)
    return pdf.write(root), placements


# The render fixture: which streams are drawn how, page by page. Only
# streams that Ghostscript (jbig2dec) and poppler both decode exactly.
PDF_PAGES = [
    [("generic-t0", "gray"), ("generic-t0-tpgdon", "gray"), ("generic-t0-at", "gray"), ("generic-t1", "gray"),
     ("generic-t2", "gray"), ("generic-t3", "gray"), ("generic-nominal", "gray"), ("generic-mmr-noeofb", "gray"),
     ("generic-unknown", "gray"), ("generic-unknown-mmr", "gray"), ("generic-lossless", "gray"),
     ("generic-t0", "inverted")],
    [("symdict-chain", "gray"), ("symdict-chain", "flate"), ("symdict-chain", "mask"),
     ("huffman-custom", "inline"), ("huffman-custom", "gray"), ("text-refine", "gray"), ("symdict-refagg", "gray")],
    [("halftone-mmr", "gray"), ("refine-t1", "gray"), ("refine-intermediate", "gray"), ("page-striped", "gray")],
]


# ------------------------------------------------------------------- checks


def run_tool(args):
    r = subprocess.run(args, capture_output=True)
    return r.returncode, (r.stdout + r.stderr).decode("latin-1").strip()


def poppler_decode(name, st):
    """The page as poppler's pdfimages decodes it from a one-image PDF."""
    with tempfile.TemporaryDirectory() as d:
        pdf, _ = build_pdf([[(name, "gray")]], {name: st}, max(st.model.w + 40, 100), max(st.model.h + 40, 100))
        path = os.path.join(d, "t.pdf")
        with open(path, "wb") as f:
            f.write(pdf)
        code, msgs = run_tool(["pdfimages", path, os.path.join(d, "img")])
        out = os.path.join(d, "img-000.pbm")
        if code or not os.path.exists(out):
            raise SystemExit("%s: pdfimages failed (%d): %s" % (name, code, msgs))
        with open(out, "rb") as f:
            return read_pbm(f.read()), msgs


def compare(name, tool, got, model, msgs=""):
    if (got.w, got.h) != (model.w, model.h):
        raise SystemExit("%s: %s gives %dx%d, the model %dx%d\n%s" % (name, tool, got.w, got.h, model.w, model.h,
                                                                     msgs))
    if got != model:
        diff = [(x, y) for y in range(model.h) for x in range(model.w) if got.get(x, y) != model.get(x, y)]
        raise SystemExit("%s: %s disagrees with the model: %d pixels differ, first at %s\n%s"
                         % (name, tool, len(diff), diff[:5], msgs))


def check_pdf(path, pages, streams):
    """Renders the PDF with gs and pdftoppm (where installed): no messages,
    and every image except the blue mask and the inverted one exactly as
    the model in gs's rendering (pdftoppm smooths images, so only its
    messages are checked)."""
    with tempfile.TemporaryDirectory() as d:
        if HAVE["gs"]:
            code, msgs = run_tool(["gs", "-q", "-dNOPAUSE", "-dBATCH", "-sDEVICE=pbmraw", "-r100",
                                   "-sOutputFile=" + os.path.join(d, "gs-%d.pbm"), path])
            if code or msgs:
                raise SystemExit("jbig2.pdf: gs (%d): %s" % (code, msgs))
            _, placements = build_pdf(pages, streams)
            for pi, name, mode, x, y, w, h in placements:
                if mode in ("mask", "inverted"):
                    continue
                with open(os.path.join(d, "gs-%d.pbm" % (pi + 1)), "rb") as f:
                    page = read_pbm(f.read())
                compare("jbig2.pdf page %d %s" % (pi + 1, name), "gs", page.crop(x, y, w, h), streams[name].model)
        if HAVE["pdftoppm"]:
            code, msgs = run_tool(["pdftoppm", "-r", "100", "-png", path, os.path.join(d, "pp")])
            if code or msgs:
                raise SystemExit("jbig2.pdf: pdftoppm (%d): %s" % (code, msgs))
        if HAVE["pdfimages"]:
            # Each drawing of a stream decodes to its model in poppler.
            with tempfile.TemporaryDirectory() as d2:
                code, msgs = run_tool(["pdfimages", path, os.path.join(d2, "img")])
                if code or msgs:
                    raise SystemExit("jbig2.pdf: pdfimages (%d): %s" % (code, msgs))
                files = sorted(os.listdir(d2))
                items = [it for page in pages for it in page]
                assert len(files) == len(items), files
                for fname, (name, mode) in zip(files, items):
                    with open(os.path.join(d2, fname), "rb") as f:
                        got = read_pbm(f.read())
                    model = streams[name].model
                    if mode == "inverted":
                        model = Bitmap(model.w, model.h)
                        model.rows = [[1 - v for v in row] for row in streams[name].model.rows]
                    if mode != "mask":
                        compare("jbig2.pdf %s (%s)" % (name, mode), "pdfimages", got, model)


# --------------------------------------------------------------------- perf


def perf_streams():
    """A 300 dpi letter page of text-like content: the text region stream
    (dictionary in the globals) and the same page as a generic region."""
    rng = random.Random(2550)
    chars = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789.,-"
    variants = {}
    specs = []
    for ch in chars:
        g, top = glyph(ch, 4, bold=ch.isupper())
        variants[ch] = []
        for v in range(4):
            bm = g if v == 0 else noisy(g, rng, 6 + 3 * v)
            variants[ch].append((len(specs), top))
            specs.append(SymSpec(bm))
    order = [s for _, cl in height_classes(specs) for s in cl]
    index = {id(s): i for i, s in enumerate(order)}
    d = encode_symdict(DictParams(template=0), [], height_classes(specs))
    syms = d.exported
    sid_of = {k: index[id(specs[k])] for k in range(len(specs))}
    words = ["".join(rng.choice(chars[:62]) for _ in range(rng.randrange(2, 9))) for _ in range(400)]
    placements = []
    y = 150
    while y + 50 < 3300 - 150:
        x = 150
        while True:
            word = rng.choice(words)
            if rng.random() < 0.1:
                word += rng.choice(".,-")
            wpx = sum(syms[sid_of[variants[c][0][0]]].w + 3 for c in word)
            if x + wpx > 2550 - 150:
                break
            for c in word:
                k, top = rng.choice(variants[c])
                sid = sid_of[k]
                placements.append((sid, x, y + top))
                x += syms[sid].w + 3
            x += 18
        y += 60
    st = Stream()
    n = add_dict(st, d, glob=True)
    st.page_info(2550, 3300)
    tp = TextParams(log2strips=2, refcorner=CORNER_TL)
    add_text(st, tp, syms, place_strips(tp, syms, placements), 2550, 3300, refs=(n,))
    gen = Stream()
    gen.page_info(2550, 3300)
    add_generic(gen, st.model, tpgdon=True)
    return st, gen, len(placements), len(syms)


def write_perf(path):
    st, gen, ninst, nsyms = perf_streams()
    pdf = PDF()
    pages = pdf.reserve()
    glob = pdf.stream("", bytes(st.glob))
    kids = []
    for data, parms in ((bytes(st.page), " /DecodeParms << /JBIG2Globals %d 0 R >>" % glob), (bytes(gen.page), "")):
        im = pdf.stream("/Type /XObject /Subtype /Image /Width 2550 /Height 3300 /ColorSpace /DeviceGray "
                        "/BitsPerComponent 1 /Filter /JBIG2Decode" + parms, data)
        c = pdf.stream("", b"q 612 0 0 792 0 0 cm /Im0 Do Q")
        kids.append(pdf.add("<< /Type /Page /Parent %d 0 R /MediaBox [0 0 612 792] /Resources << /XObject << "
                            "/Im0 %d 0 R >> >> /Contents %d 0 R >>" % (pages, im, c)))
    pdf.set(pages, "<< /Type /Pages /Kids [%s] /Count 2 >>" % " ".join("%d 0 R" % k for k in kids))
    out = pdf.write(pdf.add("<< /Type /Catalog /Pages %d 0 R >>" % pages))
    with open(path, "wb") as f:
        f.write(out)
    print("%d symbol instances of %d symbols; text region page %d bytes (globals %d), generic region page %d bytes"
          % (ninst, nsyms, len(st.page), len(st.glob), len(gen.page)))
    if HAVE_JBIG2DEC:
        verify("perf text", bytes(st.page), bytes(st.glob), st.model)
        verify("perf generic", bytes(gen.page), None, gen.model)


# --------------------------------------------------------------------- main

HAVE = {}


def main():
    ap = argparse.ArgumentParser(description="Builds the JBIG2 fixtures.")
    ap.add_argument("--perf", metavar="PATH", help="write the performance PDF to PATH instead")
    args = ap.parse_args()
    global HAVE_JBIG2DEC
    for tool in ("jbig2dec", "gs", "pdftoppm", "pdfimages"):
        HAVE[tool] = shutil.which(tool) is not None
        if not HAVE[tool]:
            print("note: %s not found, skipping its checks" % tool)
    HAVE_JBIG2DEC = HAVE["jbig2dec"]
    mq_self_test()
    ext_self_test()
    check_standard_tables()
    start = time.time()
    if args.perf:
        write_perf(args.perf)
        print("wrote %s in %.1fs" % (args.perf, time.time() - start))
        return
    os.makedirs(OUT_DIR, exist_ok=True)
    written = set()
    streams = {}

    def write(fname, data):
        with open(os.path.join(OUT_DIR, fname), "wb") as f:
            f.write(data)
        written.add(fname)
    for fn in FIXTURES:
        name = fn.__name__.replace("_", "-")
        st = fn()
        streams[name] = st
        page, glob = bytes(st.page), bytes(st.glob)
        if not st.unverified:
            verify(name, page, glob or None, st.model, st.allow)
        elif st.poppler and HAVE["pdfimages"]:
            got, msgs = poppler_decode(name, st)
            compare(name, "poppler", got, st.model, msgs)
        else:
            print("note: %s is not checked by a decoder (%s)" % (name, st.unverified))
        write(name + ".jb2", page)
        if glob:
            write(name + ".glob.jb2", glob)
        write(name + ".pbm", st.model.pbm())
    # Every line of the standard tables is used, except B.1's upper range
    # line (a value of 65808 or more).
    for t in standard_tables().values():
        unused = set(range(len(t.entries))) - COVERAGE.get(t.name, set())
        if t.name == "B.1":
            unused.discard(3)
        if unused:
            raise SystemExit("%s: lines %s are not used by any fixture" % (t.name, sorted(unused)))
    ints = ints_data()
    check_ints(ints)
    write("ints.jb2", ints)
    for fname in sorted(os.listdir(OUT_DIR)):
        if fname not in written and fname.endswith((".jb2", ".pbm")):
            os.remove(os.path.join(OUT_DIR, fname))
            print("removed stale %s" % fname)
    pdf, _ = build_pdf(PDF_PAGES, streams)
    with open(PDF_PATH, "wb") as f:
        f.write(pdf)
    check_pdf(PDF_PATH, PDF_PAGES, streams)
    total = sum(os.path.getsize(os.path.join(OUT_DIR, f)) for f in written) + len(pdf)
    print("wrote %d files in %s and %s (%d bytes) in %.1fs"
          % (len(written), os.path.relpath(OUT_DIR, ROOT), os.path.relpath(PDF_PATH, ROOT), total,
             time.time() - start))


if __name__ == "__main__":
    main()
