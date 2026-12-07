#!/usr/bin/env python3
"""Generate the renderer test PDFs in tests/fixtures/render/.

usage: make.py [NAME...]      (default: all; NAME is e.g. vector or fonts)

Every file is written from raw PDF syntax (pdfw.py), so each feature is
controlled exactly; the output is reproducible (fixed /ID, no dates). Each
page exercises one area with large shapes and labels drawn as paths.

  vector.pdf        fills (f/f*/B/B*/b/s/S/n), curves (c/v/y); caps, joins,
                    miter limit, dashes, zero-width and thin lines, strokes
                    under scaled/skewed CTMs; clipping (W, W*, nested under
                    q/Q), form XObjects (/Matrix, /BBox clip, own /Resources,
                    nested, none), marked content, optional content (OCGs ON
                    and OFF, OCMD, /OC on an XObject)
  color.pdf         Device, Cal, Lab and ICCBased (N 1/3/4, profiles built
                    here) colours; Indexed, Separation and DeviceN with
                    function types 0, 2, 3 and 4, /None and /All; tiling and
                    shading patterns; sh with shading types 1-3; mesh
                    shadings 4-7
  transparency.pdf  constant alpha, the 16 blend modes, luminosity and alpha
                    soft masks (/BC, /TR), isolated/knockout groups, group
                    /CS, group opacity, an image with /SMask
  pages.pdf         /Rotate 90/180/270 (one inherited), CropBox, a MediaBox
                    with a non-zero origin, /UserUnit 2
  annots.pdf        form widgets and annotations with appearance streams,
                    /AS states, /Matrix + offset /BBox, hidden flags, a
                    rotated page
  images.pdf, scan.pdf             see make_images.py
  text.pdf, fonts.pdf, report.pdf  see make_fonts.py

Labels are glyph outlines from the BSD-licensed Foxit Serif font in
src/server/assets/pdfjs/standard_fonts, so the generators need a Python
with fontTools (python3 -m venv VENV && VENV/bin/pip install fonttools). The
generated PDFs are committed; the tests don't need fontTools.
"""
import math
import os
import struct
import sys

sys.dont_write_bytecode = True
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)

from pdfw import Doc, checkerboard, circle, label, num, polygon, rect, star  # noqa: E402


def title(text):
    return label(36, 760, text, 13)


# =================================================================== vector

def vector(path):
    doc = Doc()

    # ---- page 1: fill rules, paint operators, curves
    c = [title("vector 1: fill rules, paint operators, Bezier curves")]
    c.append("1 0 0 rg 0 g\n")
    for i, (op, lab) in enumerate((("f", "f (non-zero)"), ("f*", "f* (even-odd)"), ("B*", "B* (even-odd + stroke)"))):
        x = 110 + 195 * i
        c.append("q 0.85 0.1 0.1 rg 0 0 0.6 RG 4 w 1 j %s%s Q\n" % (star(x, 640, 80), op))
        c.append(label(x, 545, lab, 10, anchor="center"))
    # Nested rectangles: same winding vs reversed inner rectangle.
    for i, (inner, op, lab) in enumerate(((rect(85, 420, 80, 60), "f", "same winding, f"),
                                          (rect(280, 420, 80, 60), "f*", "same winding, f*"),
                                          (rect(555, 420, -80, 60), "f", "reversed inner, f"))):
        x = 45 + 195 * i
        c.append("q 0.1 0.45 0.85 rg %s%s%s Q\n" % (rect(x, 390, 160, 120), inner, op))
        c.append(label(x + 80, 372, lab, 10, anchor="center"))
    # Paint operators on the same open path (a "V" with a tail).
    ops = (("S", "S"), ("s", "s (close)"), ("f", "f"), ("B", "B"), ("b", "b (close)"), ("n", "n (nothing)"))
    for i, (op, lab) in enumerate(ops):
        x = 30 + 95 * i
        p = "%s %s m %s %s l %s %s l %s %s l\n" % (num(x), 340, num(x + 40), 240, num(x + 80), 340, num(x + 60), 340)
        c.append("q 1 0.8 0.2 rg 0.1 0.1 0.5 RG 5 w 0 j %s%s Q\n" % (p, op))
        c.append(label(x + 40, 222, lab, 10, anchor="center"))
    # Bezier curves with their control polygons.
    curves = (("c", (40, 60), [(70, 180), (170, 180), (190, 60)]),
              ("v", (230, 60), [(360, 200), (380, 60)]),
              ("y", (420, 60), [(440, 200), (570, 60)]))
    for op, (x0, y0), pts in curves:
        ctrl = [(x0, y0)] + pts
        c.append("q 0.6 G 0.75 w [4 3] 0 d %s S Q\n" % " ".join(
            ("%s %s %s" % (num(x), num(y), "m" if k == 0 else "l")) for k, (x, y) in enumerate(ctrl)))
        coords = " ".join("%s %s" % (num(x), num(y)) for x, y in pts)
        c.append("q 0 0.3 0.8 RG 6 w 1 J %s %s m %s %s S Q\n" % (num(x0), num(y0), coords, op))
        c.append(label(x0 + 75, 36, op, 12, anchor="center"))
    doc.page("".join(c))

    # ---- page 2: strokes
    c = [title("vector 2: caps, joins, miter limit, dashes, thin lines, transformed pens")]
    for i, cap in enumerate((0, 1, 2)):
        y = 700 - 45 * i
        c.append("q 0.2 0.5 0.2 RG 24 w %d J 70 %d m 230 %d l S Q\n" % (cap, y, y))
        c.append("q 1 0 0 RG 0.75 w 70 %d m 230 %d l S Q\n" % (y, y))
        c.append(label(40, y - 4, "%dJ" % cap, 10, anchor="center"))
    for i, join in enumerate((0, 1, 2)):
        x = 320 + 95 * i
        c.append("q 0.2 0.2 0.6 RG 20 w %d j %d 600 m %d 700 l %d 600 l S Q\n" % (join, x, x + 35, x + 70))
        c.append("q 1 0 0 RG 0.75 w %d 600 m %d 700 l %d 600 l S Q\n" % (x, x + 35, x + 70))
        c.append(label(x + 35, 582, "%dj" % join, 10, anchor="center"))
    for i, ml in enumerate((10, 2)):
        x = 60 + 150 * i
        c.append("q 0.5 0.1 0.4 RG 14 w 0 j %d M %d 435 m %d 545 l %d 435 l S Q\n" % (ml, x, x + 20, x + 40))
        c.append(label(x + 20, 418, "miter limit %d" % ml, 10, anchor="center"))
    c.append("q 0.5 0.1 0.4 RG 10 w 0 j 360 470 m 390 540 l 420 470 l 450 540 l 480 470 l 510 540 l 540 470 l S Q\n")
    c.append(label(450, 445, "zigzag, default limit", 10, anchor="center"))
    dashes = (("[] 0 d", "solid"), ("[30 10] 0 d", "[30 10] 0"), ("[30 10] 20 d", "[30 10] 20"),
              ("[5 5 20 5] 0 d", "[5 5 20 5] 0"), ("1 J [0 14] 0 d", "[0 14] 0, round caps"),
              ("2 J [20 16] 3 d", "[20 16] 3, square caps"))
    for i, (d, lab) in enumerate(dashes):
        y = 400 - 22 * i
        c.append("q 0 0 0 RG 6 w %s 40 %d m 330 %d l S Q\n" % (d, y, y))
        c.append(label(340, y - 4, lab, 10))
    c.append("q 0.8 0.3 0 RG 4 w [18 8] 5 d %s S Q\n" % circle(520, 340, 50))
    c.append("q 0 0.4 0.8 RG 3 w 0 j [25 10] 0 d %s S Q\n" % rect(470, 210, 100, 60))
    c.append(label(520, 190, "dashed curve and rectangle", 9, anchor="center"))
    for i, w in enumerate((0, 0.1, 0.25, 0.5, 1, 2)):
        x = 50 + 60 * i
        c.append("q %s w 0 G %d 60 m %d 160 l %d 60 m %d 160 l %d 165 m %d 185 l S Q\n" % (
            num(w), x, x, x + 5, x + 45, x, x + 45))
        c.append(label(x + 22, 40, "%s w" % num(w), 9, anchor="center"))
    c.append("q 1 0 0 0.35 430 120 cm 0 0.5 0.5 RG 8 w %s S Q\n" % circle(0, 0, 60))
    c.append("q 1 0 0.6 1 500 60 cm 0.6 0 0.3 RG 6 w %s S Q\n" % rect(0, 0, 50, 40))
    c.append(label(470, 40, "scaled and skewed pens", 9, anchor="center"))
    doc.page("".join(c))

    # ---- page 3: clipping, form XObjects, marked and optional content
    off_ocg = doc.add({"Type": "/OCG", "Name": "(Hidden layer)"})
    on_ocg = doc.add({"Type": "/OCG", "Name": "(Visible layer)"})
    ocmd = doc.add({"Type": "/OCMD", "OCGs": [off_ocg], "P": "/AnyOn"})
    doc.catalog["OCProperties"] = {"OCGs": [off_ocg, on_ocg],
                                   "D": {"Order": [off_ocg, on_ocg], "ON": [on_ocg], "OFF": [off_ocg]}}
    form_a = doc.stream(
        "/GSa gs /CSa cs 1 0.6 0 sc -30 -30 160 160 re f\n"
        "0.2 0.3 0.9 sc " + circle(50, 50, 62) + "f\n"
        "0 G 100 0 m 0 100 l S\n",
        {"Type": "/XObject", "Subtype": "/Form", "BBox": [0, 0, 100, 100], "Matrix": [0.866, 0.5, -0.5, 0.866, 0, 0],
         "Resources": {"ExtGState": {"GSa": {"LW": 6}},
                       "ColorSpace": {"CSa": ["/CalRGB", {"WhitePoint": [0.9505, 1, 1.089]}]}}})
    form_b = doc.stream(
        "0.9 g 0 0 120 120 re f 0 0 0 RG 1 w 0.5 0.5 119 119 re S\n"
        "q 0.5 0 0 0.5 60 10 cm /Fa Do Q\n",
        {"Type": "/XObject", "Subtype": "/Form", "BBox": [0, 0, 120, 120],
         "Resources": {"XObject": {"Fa": form_a}}})
    form_inherit = doc.stream("/CSpage cs 0.1 0.7 0.3 sc 0 0 60 60 re f\n",
                              {"Type": "/XObject", "Subtype": "/Form", "BBox": [0, 0, 60, 60]})
    form_hidden = doc.stream("1 0 0 rg 0 0 60 60 re f\n",
                             {"Type": "/XObject", "Subtype": "/Form", "BBox": [0, 0, 60, 60], "OC": off_ocg})
    c = [title("vector 3: clipping, form XObjects, marked content, optional content")]
    # W n: rectangle clips a circle.
    c.append("q %sW n 0.9 0.2 0.2 rg %sf Q\n" % (rect(40, 580, 110, 110), circle(95, 635, 75)))
    c.append(label(95, 560, "W n: rect clips circle", 9, anchor="center"))
    # W* n with a star, then a big fill.
    c.append("q %sW* n 0.1 0.5 0.9 rg %sf Q\n" % (star(260, 635, 80), rect(170, 550, 180, 170)))
    c.append(label(260, 545, "W* n: even-odd star clip", 9, anchor="center"))
    # Nested clips under q/Q.
    c.append("q %sW n 0.75 0.85 1 rg %sf\n" % (rect(380, 575, 100, 140), rect(360, 560, 220, 170)))
    c.append("q %sW n 0.9 0.3 0.1 rg %sf Q\n" % (circle(480, 645, 60), rect(360, 560, 220, 170)))
    c.append("0 0.4 0 RG 3 w 360 560 m 580 730 l 360 730 m 580 560 l S Q\n")
    c.append("0.5 G 1 w 360 645 m 580 645 l S\n")
    c.append(label(470, 545, "nested clips: rect, then circle in q/Q", 9, anchor="center"))
    # W S: clip and stroke the same path, then fill.
    c.append("q 0 0 0 RG 4 w %sW S 0.95 0.75 0.1 rg %sf Q\n" % (circle(95, 450, 55), rect(40, 395, 60, 110)))
    c.append(label(95, 375, "W S, then fill", 9, anchor="center"))
    # Form XObjects.
    c.append("q 1 0 0 1 230 400 cm /Fa Do Q\n")
    c.append("q 0.6 0 0 0.6 340 420 cm /Fa Do Q\n")
    c.append("q 1 0 0 1 400 395 cm /Fb Do Q\n")
    c.append("q 1 0 0 1 535 420 cm /Fc Do Q\n")
    c.append("q 0.5 G 0.5 w [3 3] 0 d 230 400 m 330 400 l 230 400 m 230 500 l S Q\n")
    c.append(label(260, 375, "/Matrix + /BBox clip (x1, x0.6)", 9, anchor="center"))
    c.append(label(490, 375, "nested form; form without", 9, anchor="center"))
    c.append(label(490, 364, "/Resources (page's used)", 9, anchor="center"))
    # Marked content: everything here must be drawn.
    c.append("/Artifact BMC 0.2 0.6 0.2 rg %sf EMC\n" % rect(40, 230, 60, 60))
    c.append("/Span << /MCID 0 /ActualText (box) >> BDC 0.2 0.2 0.7 rg %sf EMC\n" % rect(110, 230, 60, 60))
    c.append("/P0 MP /P1 << /X 1 >> DP /Tag /Props1 BDC /Inner BMC 0.7 0.4 0.1 rg %sf EMC EMC\n" % rect(180, 230, 60, 60))
    c.append(label(140, 210, "BMC / BDC / MP / DP: all visible", 9, anchor="center"))
    # Optional content: outlined boxes that must stay empty, and visible ones.
    boxes = [(290, "/OC /oc_off BDC 1 0 0 rg %sf EMC", "OFF: empty", True),
             (360, "/OC /oc_on BDC 0 0.6 0 rg %sf EMC", "ON: green", False),
             (430, "/OC /ocmd BDC 1 0 0 rg %sf EMC", "OCMD: empty", True),
             (500, "/OC /oc_on BDC /OC /oc_off BDC 1 0 0 rg %sf EMC EMC", "ON>OFF: empty", True)]
    for x, fmt, lab, _ in boxes:
        c.append("q 0.4 G 0.5 w [2 2] 0 d %sS Q\n" % rect(x, 230, 60, 60))
        c.append(fmt % rect(x + 5, 235, 50, 50) + "\n")
        c.append(label(x + 30, 214, lab, 8, anchor="center"))
    c.append("q 0.4 G 0.5 w [2 2] 0 d %sS Q q 1 0 0 1 300 100 cm /Fh Do Q\n" % rect(300, 100, 60, 60))
    c.append(label(330, 84, "XObject /OC OFF: empty", 8, anchor="center"))
    c.append(label(300, 175, "Optional content (dashed boxes marked empty must stay empty)", 9, anchor="center"))
    res = {"XObject": {"Fa": form_a, "Fb": form_b, "Fc": form_inherit, "Fh": form_hidden},
           "ColorSpace": {"CSpage": "/DeviceRGB"},
           "Properties": {"oc_off": off_ocg, "oc_on": on_ocg, "ocmd": ocmd}}
    doc.page("".join(c), res)
    return doc.write(path)


# ==================================================================== color

def s15(v):
    return struct.pack(">i", int(round(v * 65536)))


def icc_profile(kind):
    """A small but valid ICC v2 profile: 'gray' (gamma 2.2), 'rgb' (sRGB
    primaries, gamma 2.2 matrix/TRC) or 'cmyk' (naive CMYK -> XYZ lut16)."""
    d50 = (0.9642, 1.0, 0.8249)

    def xyz(v):
        return b"XYZ \0\0\0\0" + b"".join(s15(x) for x in v)

    def text_desc(s):
        s = s.encode() + b"\0"
        return b"desc\0\0\0\0" + struct.pack(">I", len(s)) + s + b"\0" * 8 + b"\0\0" + b"\0" + b"\0" * 67

    gamma = b"curv\0\0\0\0" + struct.pack(">IH", 1, int(2.2 * 256)) + b"\0\0"
    tags = [(b"desc", text_desc("pdftools test %s" % kind)), (b"cprt", b"text\0\0\0\0No copyright, test data\0"),
            (b"wtpt", xyz(d50))]
    if kind == "gray":
        space, cls = b"GRAY", b"mntr"
        tags.append((b"kTRC", gamma))
    elif kind == "rgb":
        space, cls = b"RGB ", b"mntr"
        tags += [(b"rXYZ", xyz((0.4361, 0.2225, 0.0139))), (b"gXYZ", xyz((0.3851, 0.7169, 0.0971))),
                 (b"bXYZ", xyz((0.1431, 0.0606, 0.7141))), (b"rTRC", gamma), (b"gTRC", gamma), (b"bTRC", gamma)]
    else:
        space, cls = b"CMYK", b"prtr"
        grid = 3
        clut = []
        steps = [i / float(grid - 1) for i in range(grid)]
        for cc in steps:
            for mm in steps:
                for yy in steps:
                    for kk in steps:
                        rgb = [(1 - v) * (1 - kk) for v in (cc, mm, yy)]
                        lin = [x ** 2.2 for x in rgb]
                        X = 0.4361 * lin[0] + 0.3851 * lin[1] + 0.1431 * lin[2]
                        Y = 0.2225 * lin[0] + 0.7169 * lin[1] + 0.0606 * lin[2]
                        Z = 0.0139 * lin[0] + 0.0971 * lin[1] + 0.7141 * lin[2]
                        clut += [min(65535, int(round(v * 32768))) for v in (X, Y, Z)]
        ident = b"".join(s15(v) for v in (1, 0, 0, 0, 1, 0, 0, 0, 1))
        lut = (b"mft2\0\0\0\0" + struct.pack(">BBBB", 4, 3, grid, 0) + ident + struct.pack(">HH", 2, 2) +
               struct.pack(">8H", *([0, 65535] * 4)) + struct.pack(">%dH" % len(clut), *clut) +
               struct.pack(">6H", *([0, 65535] * 3)))
        # The reverse direction (XYZ -> CMYK), coarse; lcms (poppler) wants
        # both directions in an output-class profile.
        inv = (3.1339, -1.6169, -0.4907, -0.9785, 1.9160, 0.0334, 0.0720, -0.2290, 1.4057)
        back = []
        for X in steps:
            for Y in steps:
                for Z in steps:
                    xyz_v = [v * 65535 / 32768.0 for v in (X, Y, Z)]
                    lin = [min(1, max(0, inv[3 * i] * xyz_v[0] + inv[3 * i + 1] * xyz_v[1] + inv[3 * i + 2] * xyz_v[2]))
                           for i in range(3)]
                    cmy = [1 - v ** (1 / 2.2) for v in lin]
                    k = min(cmy)
                    back += [int(round(v * 65535)) for v in [(v - k) / (1 - k) if k < 1 else 0 for v in cmy] + [k]]
        lut_b = (b"mft2\0\0\0\0" + struct.pack(">BBBB", 3, 4, grid, 0) + ident + struct.pack(">HH", 2, 2) +
                 struct.pack(">6H", *([0, 65535] * 3)) + struct.pack(">%dH" % len(back), *back) +
                 struct.pack(">8H", *([0, 65535] * 4)))
        tags += [(b"A2B0", lut), (b"B2A0", lut_b)]
    table = b""
    data = b""
    offset = 128 + 4 + 12 * len(tags)
    seen = {}
    for sig, body in tags:
        if body in seen:
            off = seen[body]
        else:
            off = offset + len(data)
            seen[body] = off
            data += body + b"\0" * (-len(body) % 4)
        table += sig + struct.pack(">II", off, len(body))
    size = offset + len(data)
    header = (struct.pack(">I", size) + b"lcms" + struct.pack(">I", 0x02100000) + cls + space + b"XYZ " +
              struct.pack(">6H", 2024, 1, 1, 0, 0, 0) + b"acsp" + b"APPL" + b"\0" * 4 + b"\0" * 8 + b"\0" * 8 +
              b"\0" * 4 + b"".join(s15(v) for v in d50) + b"\0" * 4 + b"\0" * 44)
    assert len(header) == 128
    return header + struct.pack(">I", len(tags)) + table + data


def swatch_row(y, items, cs_set, lab, x0=150, w=48, h=36, gap=6, border=True):
    """items: list of colour operand strings painted with cs_set (e.g. 'sc')."""
    out = [label(36, y + 12, lab, 9)]
    for i, col in enumerate(items):
        x = x0 + i * (w + gap)
        out.append("q %s %s%s Q\n" % (cs_set % col, rect(x, y, w, h), "f"))
        if border:
            out.append("q 0.5 G 0.5 w %sS Q\n" % rect(x, y, w, h))
    return "".join(out)


def sampled_fn(doc, size, samples, bits, domain, rng):
    """A type 0 function; samples are 0..1 floats, first input fastest."""
    maxv = (1 << bits) - 1
    vals = [int(round(v * maxv)) for v in samples]
    if bits == 8:
        data = bytes(vals)
    elif bits == 16:
        data = struct.pack(">%dH" % len(vals), *vals)
    else:
        raise ValueError(bits)
    return doc.stream(data, {"FunctionType": 0, "Domain": domain, "Range": rng, "Size": size, "BitsPerSample": bits})


def ps_fn(doc, code, domain, rng):
    return doc.stream(code, {"FunctionType": 4, "Domain": domain, "Range": rng}, compress=False)


def exp_fn(c0, c1, n=1):
    return {"FunctionType": 2, "Domain": [0, 1], "C0": list(c0), "C1": list(c1), "N": n}


def mesh_stream(doc, stype, data, d):
    base = {"ShadingType": stype, "ColorSpace": "/DeviceRGB"}
    base.update(d)
    return doc.stream(data, base)


def pack_coord(v, lo, hi, bits):
    return int(round((v - lo) / float(hi - lo) * ((1 << bits) - 1)))


def color(path):
    doc = Doc()
    icc_gray = doc.stream(icc_profile("gray"), {"N": 1, "Alternate": "/DeviceGray"})
    icc_rgb = doc.stream(icc_profile("rgb"), {"N": 3, "Alternate": "/DeviceRGB"})
    icc_cmyk = doc.stream(icc_profile("cmyk"), {"N": 4, "Alternate": "/DeviceCMYK"})
    wp = [0.9505, 1, 1.089]

    # ---- page 1: device, CIE-based and ICC colour spaces
    cs = {"CalG": ["/CalGray", {"WhitePoint": wp, "Gamma": 2.2}],
          "CalG1": ["/CalGray", {"WhitePoint": wp}],
          "CalRGB": ["/CalRGB", {"WhitePoint": wp, "Gamma": [2.2, 2.2, 2.2],
                                 "Matrix": [0.4124, 0.2126, 0.0193, 0.3576, 0.7152, 0.1192, 0.1805, 0.0722, 0.9505]}],
          "Lab": ["/Lab", {"WhitePoint": wp, "Range": [-100, 100, -100, 100]}],
          "IccG": ["/ICCBased", icc_gray], "IccRGB": ["/ICCBased", icc_rgb], "IccCMYK": ["/ICCBased", icc_cmyk]}
    rgbs = ["1 0 0", "0 1 0", "0 0 1", "0 1 1", "1 0 1", "1 1 0", "1 0.5 0", "0.5 0 0.5"]
    cmyks = ["1 0 0 0", "0 1 0 0", "0 0 1 0", "0 0 0 1", "1 1 0 0", "0 1 1 0", "1 0 1 0", "0.5 0.4 0.3 1"]
    grays = ["0", "0.2", "0.4", "0.6", "0.8", "1"]
    c = [title("color 1: Device, CalGray, CalRGB, Lab and ICCBased (N 1, 3, 4) colours")]
    y = 700
    rows = [(grays, "%s g", "DeviceGray g"),
            (rgbs, "%s rg", "DeviceRGB rg"),
            (cmyks, "%s k", "DeviceCMYK k"),
            (grays, "/DeviceGray cs %s sc", "/DeviceGray cs sc"),
            (["0", "0.25", "0.5", "0.75", "1"], "/CalG cs %s sc", "CalGray gamma 2.2"),
            (["0.5"], "/CalG1 cs %s sc", "CalGray gamma 1"),
            (rgbs[:6] + ["0.5 0.5 0.5"], "/CalRGB cs %s sc", "CalRGB (sRGB-like)"),
            (["50 0 0", "55 70 50", "80 -60 60", "35 30 -70", "90 0 90", "20 0 0", "70 40 -40"], "/Lab cs %s sc",
             "Lab"),
            (["0", "0.25", "0.5", "0.75", "1"], "/IccG cs %s sc", "ICCBased N 1"),
            (rgbs[:6] + ["0.5 0.5 0.5"], "/IccRGB cs %s scn", "ICCBased N 3"),
            (cmyks, "/IccCMYK cs %s scn", "ICCBased N 4"),
            ]
    for items, fmt, lab in rows:
        c.append(swatch_row(y, items, fmt, lab))
        y -= 52
    # Stroke colour operators.
    strokes = ["0.3 G", "0.8 0 0.2 RG", "0 0.6 0.9 0 K", "/CalRGB CS 0 0.5 0 SC", "/IccCMYK CS 0 0 0 0.7 SCN",
               "/Lab CS 60 -40 -40 SC", "/IccRGB CS 0.6 0.2 0.8 SCN"]
    c.append(label(36, y + 12, "stroke: G RG K CS/SC/SCN", 9))
    for i, s in enumerate(strokes):
        c.append("q %s 6 w %s S Q\n" % (s, circle(176 + 60 * i, y + 18, 18)))
    doc.page("".join(c), {"ColorSpace": cs})

    # ---- page 2: Indexed, Separation, DeviceN and function types
    lookup = doc.stream(bytes([0, 0, 0, 0, 255, 0, 0, 0, 0, 0, 255, 0, 0, 0, 0, 255]), compress=False)
    lookup_cmyk = doc.stream(bytes([0, 0, 0, 0, 255, 128, 0, 0, 0, 128, 255, 0, 64, 64, 64, 64]))
    f0 = sampled_fn(doc, [5], [1, 1, 1, 1, 1, 0, 0.2, 0.8, 0.2, 0, 0.3, 0.9, 0.3, 0, 0.3], 8, [0, 1], [0, 1] * 3)
    f0_2d = sampled_fn(doc, [2, 2], [1, 1, 1, 1, 0.5, 0, 0, 0.5, 0.5, 0.1, 0.2, 0.1], 16, [0, 1, 0, 1], [0, 1] * 3)
    f4 = ps_fn(doc, "{ dup dup 1 exch sub exch 0.5 gt { 1 } { 0 } ifelse }", [0, 1], [0, 1] * 3)
    f4_cmyk = ps_fn(doc, "{ 0 0 }", [0, 1, 0, 1], [0, 1] * 4)
    f4_none = ps_fn(doc, "{ pop 0 }", [0, 1], [0, 1])
    f4_all = ps_fn(doc, "{ 1 exch sub }", [0, 1], [0, 1])
    f3 = {"FunctionType": 3, "Domain": [0, 1], "Bounds": [0.4, 0.7], "Encode": [0, 1, 0, 1, 1, 0],
          "Functions": [exp_fn([1, 1, 0.8], [0.9, 0.1, 0.1]), exp_fn([0.2, 0.7, 0.2], [0.1, 0.2, 0.8]),
                        exp_fn([0.5, 0, 0.5], [1, 0.8, 0])]}
    cs = {"IdxRGB": ["/Indexed", "/DeviceRGB", 3, bytes.fromhex("FF0000 00A000 0000FF FFCC00".replace(" ", ""))],
          "IdxStr": ["/Indexed", "/DeviceRGB", 3, "(\\377\\000\\000\\000\\240\\000\\000\\000\\377\\377\\314\\000)"],
          "IdxCMYK": ["/Indexed", "/DeviceCMYK", 3, lookup_cmyk],
          "IdxGrayS": ["/Indexed", "/DeviceCMYK", 3, lookup],
          "Sep2": ["/Separation", "/Orange", "/DeviceRGB", exp_fn([1, 1, 1], [1, 0.5, 0])],
          "Sep2g": ["/Separation", "/Teal", "/DeviceCMYK", exp_fn([0, 0, 0, 0], [1, 0, 0.5, 0.2], 2.2)],
          "Sep0": ["/Separation", "/Sampled", "/DeviceRGB", f0],
          "DevN0": ["/DeviceN", ["/Orange", "/Blue"], "/DeviceRGB", f0_2d],
          "Sep3": ["/Separation", "/Stitched", "/DeviceRGB", f3],
          "Sep4": ["/Separation", "/Calc", "/DeviceRGB", f4],
          "DevNproc": ["/DeviceN", ["/Cyan", "/Magenta"], "/DeviceCMYK", f4_cmyk],
          "SepNone": ["/Separation", "/None", "/DeviceGray", f4_none],
          "SepAll": ["/Separation", "/All", "/DeviceGray", f4_all]}
    tints = ["0", "0.25", "0.5", "0.75", "1"]
    tints7 = ["0", "0.17", "0.33", "0.5", "0.67", "0.83", "1"]
    c = [title("color 2: Indexed, Separation and DeviceN (function types 0, 2, 3, 4)")]
    rows = [(["0", "1", "2", "3"], "/IdxRGB cs %s sc", "Indexed RGB, hex lookup"),
            (["0", "1", "2", "3"], "/IdxStr cs %s sc", "Indexed RGB, string"),
            (["0", "1", "2", "3"], "/IdxCMYK cs %s sc", "Indexed CMYK, stream"),
            (["0", "1", "2", "3"], "/IdxGrayS cs %s sc", "Indexed CMYK, uncompressed"),
            (tints, "/Sep2 cs %s sc", "Separation, type 2"),
            (tints, "/Sep2g cs %s sc", "Sep. type 2 N 2.2 CMYK"),
            (tints7, "/Sep0 cs %s scn", "Separation, type 0 (1-in)"),
            (["0 0", "1 0", "0 1", "1 1", "0.5 0.5", "1 0.3"], "/DevN0 cs %s scn", "DeviceN, type 0 2-in 16-bit"),
            (tints7, "/Sep3 cs %s sc", "Separation, type 3"),
            (tints7, "/Sep4 cs %s sc", "Separation, type 4"),
            (["1 0", "0 1", "1 1", "0.5 0.2"], "/DevNproc cs %s sc", "DeviceN /Cyan /Magenta"),
            ]
    y = 700
    for items, fmt, lab in rows:
        c.append(swatch_row(y, items, fmt, lab, x0=180))
        y -= 52
    c.append(label(36, y + 12, "Separation /None, /All", 9))
    c.append("q 0.5 G 0.5 w [3 3] 0 d %sS Q /SepNone cs 1 sc %sf\n" % (rect(180, y, 52, 36), rect(180, y, 52, 36)))
    c.append(label(206, y - 10, "None: empty", 8, anchor="center"))
    for i, t in enumerate(("0.3", "0.7", "1")):
        c.append("/SepAll cs %s sc %sf\n" % (t, rect(240 + 60 * i, y, 52, 36)))
    c.append(label(330, y - 10, "All: tints 0.3, 0.7, 1", 8, anchor="center"))
    doc.page("".join(c), {"ColorSpace": cs})

    # ---- page 3: tiling and shading patterns
    # Steps and origins are whole pixels at 100 dpi (multiples of 0.72 pt):
    # renderers snap tiles to device pixels, and fractional steps make the
    # references drift apart by whole tiles across the page.
    p_col = doc.stream("1 0.85 0.85 rg 0 0 21.6 21.6 re f 0.9 0.1 0.1 rg " + circle(7.5, 7.5, 6.5) +
                       "f 0.1 0.2 0.8 rg 13 13 7.5 7.5 re f\n",
                       {"Type": "/Pattern", "PatternType": 1, "PaintType": 1, "TilingType": 1, "BBox": [0, 0, 21.6, 21.6],
                        "XStep": 21.6, "YStep": 21.6, "Matrix": [0, 1, -1, 0, 36, 518.4], "Resources": {}})
    p_unc = doc.stream("2 w 0 0 m 14.4 14.4 l 14.4 0 m 0 14.4 l S\n",
                       {"Type": "/Pattern", "PatternType": 1, "PaintType": 2, "TilingType": 2, "BBox": [0, 0, 14.4, 14.4],
                        "XStep": 14.4, "YStep": 14.4, "Resources": {}})
    p_gap = doc.stream("0.2 0.6 0.2 rg -5 -5 20 20 re f 0 0 0.5 rg " + circle(5, 5, 4) + "f\n",
                       {"Type": "/Pattern", "PatternType": 1, "PaintType": 1, "TilingType": 1, "BBox": [0, 0, 10, 10],
                        "XStep": 14.4, "YStep": 19.2, "Matrix": [1.5, 0, 0, 1.5, 0, 0], "Resources": {}})
    sh_ax = {"ShadingType": 2, "ColorSpace": "/DeviceRGB", "Coords": [0, 0, 1, 0], "Extend": [True, True],
             "Function": exp_fn([1, 0.9, 0], [0.6, 0, 0.6])}
    p_sh = doc.add({"Type": "/Pattern", "PatternType": 2, "Matrix": [160, 100, -100, 160, 400, 330], "Shading": sh_ax})
    p_sh_rad = doc.add({"Type": "/Pattern", "PatternType": 2, "Matrix": [1, 0, 0, 1, 470, 150],
                        "Shading": {"ShadingType": 3, "ColorSpace": "/DeviceRGB", "Coords": [0, 0, 0, 0, 0, 80],
                                    "Extend": [False, True], "Function": exp_fn([1, 1, 1], [0, 0.3, 0.6])}})
    form_pat = doc.stream("/PU2 cs 0.8 0.3 0 /Pu scn 0 0 100 60 re f 0 G 0 0 100 60 re S\n",
                          {"Type": "/XObject", "Subtype": "/Form", "BBox": [0, 0, 100, 60],
                           "Resources": {"Pattern": {"Pu": p_unc}, "ColorSpace": {"PU2": ["/Pattern", "/DeviceRGB"]}}})
    c = [title("color 3: tiling patterns (coloured, uncoloured, spaced, in a form) and shading patterns")]
    c.append("/Pattern cs /Pc scn %sf\n" % rect(40, 520, 240, 190))
    c.append(label(160, 500, "coloured tiling, /Matrix rotates 90", 9, anchor="center"))
    c.append("/PU cs 0.9 0.2 0.2 /Pu scn %sf 0 0.4 0.9 /Pu scn %sf\n" % (circle(375, 615, 75), star(515, 610, 80)))
    c.append(label(450, 500, "uncoloured tiling in two colours", 9, anchor="center"))
    c.append("q /PU CS 0.1 0.6 0.1 /Pu SCN 22 w %s S Q\n" % circle(110, 380, 70))
    c.append(label(110, 280, "stroked with a pattern", 9, anchor="center"))
    c.append("/Pattern cs /Pg scn %sf\n" % rect(230, 310, 120, 140))
    c.append(label(290, 290, "XStep/YStep > BBox", 9, anchor="center"))
    c.append("/Pattern cs /Ps scn %sf\n" % star(480, 380, 90))
    c.append(label(480, 280, "axial shading pattern", 9, anchor="center"))
    c.append("q 1.6 0 0 1.6 50.4 108 cm /Fp Do Q q 0.8 0 0 0.8 237.6 129.6 cm /Fp Do Q\n")
    c.append(label(180, 75, "uncoloured pattern in a form drawn at x1.6 and x0.8", 9, anchor="center"))
    c.append("/Pattern cs /Pr scn %sf\n" % rect(400, 70, 140, 160))
    c.append(label(470, 50, "radial shading pattern", 9, anchor="center"))
    doc.page("".join(c), {"Pattern": {"Pc": p_col, "Pu": p_unc, "Pg": p_gap, "Ps": p_sh, "Pr": p_sh_rad},
                          "ColorSpace": {"PU": ["/Pattern", "/DeviceRGB"]}, "XObject": {"Fp": form_pat}})

    # ---- page 4: sh with shading types 1, 2 and 3
    rainbow = {"FunctionType": 3, "Domain": [0, 1], "Bounds": [0.25, 0.5, 0.75], "Encode": [0, 1] * 4,
               "Functions": [exp_fn([1, 0, 0], [1, 1, 0]), exp_fn([1, 1, 0], [0, 1, 0]),
                             exp_fn([0, 1, 0], [0, 0, 1]), exp_fn([0, 0, 1], [0.6, 0, 0.6])]}
    fn_xy = ps_fn(doc, "{ 2 copy mul 1 exch sub }", [0, 1, 0, 1], [0, 1] * 3)
    shadings = {
        "Ax": {"ShadingType": 2, "ColorSpace": "/DeviceRGB", "Coords": [80, 0, 200, 0],
               "Function": exp_fn([0, 0.3, 0.9], [1, 0.9, 0.2])},
        "AxE": {"ShadingType": 2, "ColorSpace": "/DeviceRGB", "Coords": [330, 0, 450, 0], "Extend": [True, True],
                "Function": exp_fn([0, 0.3, 0.9], [1, 0.9, 0.2])},
        "AxR": {"ShadingType": 2, "ColorSpace": "/DeviceRGB", "Coords": [40, 470, 290, 540], "Extend": [True, True],
                "Function": rainbow},
        "AxK": {"ShadingType": 2, "ColorSpace": "/DeviceCMYK", "Coords": [320, 0, 570, 0],
                "Function": exp_fn([1, 0, 0, 0], [0, 0.2, 1, 0.1]), "Extend": [False, False]},
        "Rc": {"ShadingType": 3, "ColorSpace": "/DeviceRGB", "Coords": [130, 340, 0, 130, 340, 70],
               "Extend": [False, True], "Function": exp_fn([1, 1, 0.6], [0.8, 0, 0])},
        "R2": {"ShadingType": 3, "ColorSpace": "/DeviceRGB", "Coords": [300, 320, 10, 330, 350, 70],
               "Function": exp_fn([1, 1, 1], [0, 0.4, 0.2])},
        "R2e": {"ShadingType": 3, "ColorSpace": "/DeviceRGB", "Coords": [450, 300, 8, 500, 360, 30],
                "Extend": [True, True], "Function": exp_fn([0.9, 0.2, 0.6], [0.1, 0.1, 0.5])},
        "F1": {"ShadingType": 1, "ColorSpace": "/DeviceRGB", "Domain": [0, 1, 0, 1],
               "Matrix": [200, 0, 0, 150, 60, 50], "Function": fn_xy},
        "F1r": {"ShadingType": 1, "ColorSpace": "/DeviceRGB", "Domain": [0, 1, 0, 1],
                "Matrix": [120, 80, -80, 120, 420, 40], "Function": fn_xy, "Background": [0, 0, 0]},
    }
    c = [title("color 4: sh with axial, radial and function-based shadings")]
    c.append("q %sW n /Ax sh Q q 0.5 G %sS Q\n" % (rect(40, 640, 200, 70), rect(40, 640, 200, 70)))
    c.append(label(140, 622, "axial, no Extend (white outside)", 9, anchor="center"))
    c.append("q %sW n /AxE sh Q\n" % rect(290, 640, 200, 70))
    c.append(label(390, 622, "axial, Extend both", 9, anchor="center"))
    c.append("q %sW n /AxR sh Q\n" % rect(40, 450, 250, 120))
    c.append(label(165, 432, "axial, stitched rainbow, diagonal", 9, anchor="center"))
    c.append("q %sW n /AxK sh Q q 0.5 G %sS Q\n" % (rect(320, 450, 250, 120), rect(320, 450, 250, 120)))
    c.append(label(445, 432, "axial in DeviceCMYK", 9, anchor="center"))
    c.append("q %sW n /Rc sh Q\n" % rect(40, 260, 180, 150))
    c.append(label(130, 242, "radial, concentric, Extend [false true]", 9, anchor="center"))
    c.append("q %sW n /R2 sh Q q 0.5 G %sS Q\n" % (rect(240, 260, 160, 150), rect(240, 260, 160, 150)))
    c.append(label(320, 242, "two circles, no Extend", 9, anchor="center"))
    c.append("q %sW n /R2e sh Q\n" % rect(420, 260, 160, 150))
    c.append(label(500, 242, "two circles (cone), Extend", 9, anchor="center"))
    c.append("q %sW n /F1 sh Q\n" % rect(40, 30, 240, 190))
    c.append(label(160, 14, "function-based (type 4 fn), /Matrix", 9, anchor="center"))
    c.append("q %sW n /F1r sh Q q 0.5 G %sS Q\n" % (rect(320, 30, 250, 190), rect(320, 30, 250, 190)))
    c.append(label(445, 14, "function-based, rotated /Matrix", 9, anchor="center"))
    doc.page("".join(c), {"Shading": shadings})

    # ---- page 5: mesh shadings (types 4-7)
    def tri_mesh(vertices, x0, x1, y0, y1):
        out = b""
        for flag, (x, y), (r, g, b) in vertices:
            out += struct.pack(">BHHBBB", flag, pack_coord(x, x0, x1, 16), pack_coord(y, y0, y1, 16),
                               int(r * 255), int(g * 255), int(b * 255))
        return out

    dec = [0, 612, 0, 792, 0, 1, 0, 1, 0, 1]
    t4 = tri_mesh([(0, (60, 520), (1, 0, 0)), (0, (260, 540), (0, 1, 0)), (0, (150, 700), (0, 0, 1)),
                   (1, (300, 690), (1, 1, 0)),     # flag 1: triangle B C D
                   (2, (320, 560), (1, 0, 1))],     # flag 2: triangle B D E
                  0, 612, 0, 792)
    sh4 = mesh_stream(doc, 4, t4, {"BitsPerCoordinate": 16, "BitsPerComponent": 8, "BitsPerFlag": 8, "Decode": dec})
    # Parametric (Function) triangle mesh with a 1-component t value.
    t4f = b""
    for flag, (x, y), t in ((0, (380, 520), 0), (0, (570, 540), 0.5), (0, (470, 700), 1), (1, (580, 690), 0.25)):
        t4f += struct.pack(">BHHH", flag, pack_coord(x, 0, 612, 16), pack_coord(y, 0, 792, 16), int(t * 65535))
    sh4f = mesh_stream(doc, 4, t4f, {"BitsPerCoordinate": 16, "BitsPerComponent": 16, "BitsPerFlag": 8,
                                     "Decode": [0, 612, 0, 792, 0, 1], "Function": rainbow})
    lat = b""
    for j in range(3):
        for i in range(4):
            x = 60 + 70 * i + (12 if j == 1 else 0)
            y = 290 + 70 * j + (15 if i % 2 else 0)
            rgb = ((i / 3.0), (j / 2.0), 1 - i / 3.0)
            lat += struct.pack(">HHBBB", pack_coord(x, 0, 612, 16), pack_coord(y, 0, 792, 16),
                               *[int(v * 255) for v in rgb])
    sh5 = mesh_stream(doc, 5, lat, {"BitsPerCoordinate": 16, "BitsPerComponent": 8, "VerticesPerRow": 4,
                                    "Decode": dec})

    def patch_points(x, y, w, h, wobble):
        """12 boundary points of a Coons patch, in the order the spec lists:
        p00 p01 p02 p03 p13 p23 p33 p32 p31 p30 p20 p10."""
        return [(x, y), (x - wobble, y + h / 3.0), (x + wobble, y + 2 * h / 3.0), (x, y + h),
                (x + w / 3.0, y + h + wobble), (x + 2 * w / 3.0, y + h - wobble), (x + w, y + h),
                (x + w + wobble, y + 2 * h / 3.0), (x + w - wobble, y + h / 3.0), (x + w, y),
                (x + 2 * w / 3.0, y - wobble), (x + w / 3.0, y + wobble)]

    def pack_pts(pts):
        return b"".join(struct.pack(">HH", pack_coord(px, 0, 612, 16), pack_coord(py, 0, 792, 16)) for px, py in pts)

    def pack_rgb(cols):
        return b"".join(struct.pack(">BBB", *[int(v * 255) for v in col]) for col in cols)

    p1 = patch_points(360, 300, 100, 120, 25)
    c1 = [(1, 0, 0), (1, 1, 0), (0, 0.8, 0), (0, 0, 1)]   # at p00, p03, p33, p30
    # Second patch continues across the first one's right edge p33..p30
    # (flag 2): its p00..p03 are the old p33, p32, p31, p30.
    p2 = [p1[6], p1[7], p1[8], p1[9]] + [(500, 290), (540, 310), (575, 300), (590, 340), (565, 380), (575, 420),
                                          (540, 435), (500, 410)]
    c2 = [c1[2], c1[3], (1, 0, 1), (0, 1, 1)]
    t6 = (b"\0" + pack_pts(p1) + pack_rgb(c1) +
          b"\2" + pack_pts(p2[4:]) + pack_rgb(c2[2:]))
    sh6 = mesh_stream(doc, 6, t6, {"BitsPerCoordinate": 16, "BitsPerComponent": 8, "BitsPerFlag": 8,
                                   "Decode": dec})
    p7 = patch_points(80, 60, 180, 150, 30)
    inner = [(140, 110), (150, 170), (210, 180), (200, 100)]  # p11 p12 p22 p21
    t7 = b"\0" + pack_pts(p7 + inner) + pack_rgb([(0.9, 0.1, 0.1), (0.1, 0.1, 0.9), (0.1, 0.8, 0.2), (1, 0.9, 0.1)])
    sh7 = mesh_stream(doc, 7, t7, {"BitsPerCoordinate": 16, "BitsPerComponent": 8, "BitsPerFlag": 8, "Decode": dec})
    p7b = patch_points(330, 60, 200, 150, 0)
    inner_b = [(330 + 200 / 3.0, 60 + 150 / 3.0), (330 + 200 / 3.0, 60 + 300 / 3.0),
               (330 + 400 / 3.0, 60 + 300 / 3.0), (330 + 400 / 3.0, 60 + 150 / 3.0)]
    inner_b = [inner_b[0], (inner_b[1][0] + 110, inner_b[1][1] + 40), inner_b[2], (inner_b[3][0] - 110, inner_b[3][1] - 40)]
    t7b = b"\0" + pack_pts(p7b + inner_b) + pack_rgb([(1, 1, 1), (0, 0, 0), (1, 1, 1), (0, 0, 0)])
    sh7b = mesh_stream(doc, 7, t7b, {"BitsPerCoordinate": 16, "BitsPerComponent": 8, "BitsPerFlag": 8,
                                     "Decode": dec})
    c = [title("color 5: mesh shadings: free-form, lattice, Coons and tensor patches")]
    c += ["/S4 sh\n", "/S4f sh\n", "/S5 sh\n", "/S6 sh\n", "/S7 sh\n", "/S7b sh\n"]
    c.append(label(190, 495, "type 4, flags 0/1/2", 9, anchor="center"))
    c.append(label(480, 495, "type 4 with /Function (t)", 9, anchor="center"))
    c.append(label(170, 265, "type 5 lattice, 4 x 3", 9, anchor="center"))
    c.append(label(470, 265, "type 6 Coons, second patch flag 2", 9, anchor="center"))
    c.append(label(170, 30, "type 7 tensor, moved inner points", 9, anchor="center"))
    c.append(label(430, 30, "type 7, twisted inner points", 9, anchor="center"))
    doc.page("".join(c), {"Shading": {"S4": sh4, "S4f": sh4f, "S5": sh5, "S6": sh6, "S7": sh7, "S7b": sh7b}})
    return doc.write(path)


# ============================================================= transparency

BLEND_MODES = ("Normal", "Multiply", "Screen", "Overlay", "Darken", "Lighten", "ColorDodge", "ColorBurn",
               "HardLight", "SoftLight", "Difference", "Exclusion", "Hue", "Saturation", "Color", "Luminosity")
PAGE_GROUP = {"Type": "/Group", "S": "/Transparency", "CS": "/DeviceRGB"}


def form(doc, content, bbox, resources=None, group=None, **extra):
    d = {"Type": "/XObject", "Subtype": "/Form", "BBox": list(bbox)}
    if resources is not None:
        d["Resources"] = resources
    if group is not None:
        g = {"Type": "/Group", "S": "/Transparency"}
        g.update(group)
        d["Group"] = g
    d.update(extra)
    return doc.stream(content, d)


def transparency(path):
    doc = Doc()
    gs_res = {"A10": {"ca": 0.1}, "A25": {"ca": 0.25}, "A50": {"ca": 0.5}, "A75": {"ca": 0.75},
              "S50": {"CA": 0.5}, "Mix": {"ca": 0.3, "CA": 0.8}, "Opaque": {"ca": 1, "CA": 1}}

    # ---- page 1: constant alpha
    c = [title("transparency 1: constant alpha (ca, CA) over a checkerboard")]
    c.append(checkerboard(36, 400, 540, 330, 20))
    for i, (col, cx, cy) in enumerate((("1 0 0", 160, 620), ("0 0.8 0", 230, 620), ("0 0 1", 195, 560))):
        c.append("q /A50 gs %s rg %sf Q\n" % (col, circle(cx, cy, 65)))
    c.append(label(195, 470, "three fills, ca 0.5", 10, anchor="center"))
    c.append("q /S50 gs 0.6 0 0.6 RG 22 w 330 500 m 560 700 l S 330 700 m 560 500 l S Q\n")
    c.append("q /S50 gs 0 0.4 0.7 RG 18 w 1 j 350 600 m 540 600 l 450 700 l 450 520 l S Q\n")
    c.append(label(445, 470, "strokes CA 0.5 (no self-overlap within one S)", 9, anchor="center"))
    c.append(checkerboard(36, 230, 254, 140, 20))
    c.append("q /Mix gs 1 0.8 0 rg 0.1 0.1 0.6 RG 16 w %sB Q\n" % rect(90, 240, 150, 120))
    c.append(label(165, 215, "B with ca 0.3, CA 0.8", 10, anchor="center"))
    c.append(checkerboard(300, 240, 276, 120, 15))
    for i, g in enumerate(("A10", "A25", "A50", "A75", "Opaque")):
        c.append("q /%s gs 0 0 0.3 rg %sf Q\n" % (g, rect(310 + 53 * i, 260, 45, 80)))
    c.append(label(438, 215, "ca 0.1, 0.25, 0.5, 0.75, 1", 10, anchor="center"))
    c.append(checkerboard(36, 40, 540, 140, 10, dark="0.2 0.2 0.2 rg", light="0.9 0.9 0.6 rg"))
    c.append("q /A50 gs 1 1 1 rg %sf Q\n" % rect(60, 60, 200, 100))
    c.append("q /A75 gs 1 0 0 rg %sf Q\n" % circle(420, 110, 60))
    doc.page("".join(c), {"ExtGState": gs_res}, Group=PAGE_GROUP)

    # ---- page 2: blend modes
    bm_res = dict(("BM%d" % i, {"BM": "/" + m}) for i, m in enumerate(BLEND_MODES))
    c = [title("transparency 2: blend modes (source bars over backdrop stripes)")]
    stripes = ("0.9 0.2 0.2", "0.95 0.85 0.2", "0.2 0.5 0.9", "0.3 0.3 0.3", "1 1 1")
    bars = ("0.1 0.6 0.9", "1 0.6 0.1", "0.5 0.5 0.5", "0.9 0.9 0.9")
    for i, mode in enumerate(BLEND_MODES):
        x = 40 + (i % 4) * 137
        y = 560 - (i // 4) * 172
        for k, col in enumerate(stripes):
            c.append("%s rg %sf\n" % (col, rect(x + 25 * k, y, 25, 140)))
        c.append("q 0.6 G 0.5 w %sS Q\n" % rect(x, y, 125, 140))
        c.append("q /BM%d gs\n" % i)
        for k, col in enumerate(bars):
            c.append("%s rg %sf\n" % (col, rect(x + 8, y + 10 + 33 * k, 109, 22)))
        c.append("Q\n")
        c.append(label(x + 62, y - 14, mode, 10, anchor="center"))
    doc.page("".join(c), {"ExtGState": bm_res}, Group=PAGE_GROUP)

    # ---- page 3: soft masks
    radial = {"ShadingType": 3, "ColorSpace": "/DeviceRGB", "Coords": [0, 0, 0, 0, 0, 1], "Extend": [False, True],
              "Function": exp_fn([1, 1, 1], [0, 0, 0])}

    def mask_form(content, bbox, res=None):
        return form(doc, content, bbox, res, {"CS": "/DeviceRGB"})

    m_rad = mask_form("q 90 0 0 90 160 600 cm /R sh Q\n", (36, 480, 290, 720), {"Shading": {"R": radial}})
    m_circle = mask_form("0.3 g " + circle(0, 0, 50) + "f\n", (-120, -70, 120, 70))
    m_alpha = form(doc, "/A20 gs 0 g 0 0 80 60 re f /A50 gs 80 0 80 60 re f /Opq gs 160 0 80 60 re f\n",
                   (0, 0, 240, 60), {"ExtGState": {"A20": {"ca": 0.2}, "A50": {"ca": 0.5}, "Opq": {"ca": 1}}},
                   {"CS": "/DeviceRGB"})
    invert = exp_fn([1], [0])
    ext = {"Rad": {"SMask": {"Type": "/Mask", "S": "/Luminosity", "G": m_rad}},
           "RadTR": {"SMask": {"Type": "/Mask", "S": "/Luminosity", "G": m_rad, "TR": invert}},
           "BC0": {"SMask": {"Type": "/Mask", "S": "/Luminosity", "G": m_circle, "BC": [0, 0, 0]}},
           "BC1": {"SMask": {"Type": "/Mask", "S": "/Luminosity", "G": m_circle, "BC": [1, 1, 1]}},
           "Alpha": {"SMask": {"Type": "/Mask", "S": "/Alpha", "G": m_alpha}},
           "NoMask": {"SMask": "/None"}}
    c = [title("transparency 3: soft masks (luminosity, /BC, /TR, alpha)")]
    c.append(checkerboard(36, 480, 540, 250, 20))
    c.append("q /Rad gs 0.85 0.1 0.1 rg %sf 0 0 0.6 RG 6 w %sS Q\n" % (rect(50, 490, 220, 220), star(160, 600, 100)))
    c.append(label(160, 462, "luminosity mask: radial white to black", 9, anchor="center"))
    c.append("q 1 0 0 1 270 0 cm /RadTR gs 0.1 0.3 0.85 rg %sf Q\n" % rect(50, 490, 220, 220))
    c.append(label(430, 462, "same mask with /TR inverting it", 9, anchor="center"))
    c.append(checkerboard(36, 230, 540, 200, 20))
    c.append("q 1 0 0 1 160 330 cm /BC0 gs 0 0.6 0.2 rg -110 -90 220 180 re f Q\n")
    c.append(label(160, 214, "/BC black: only a faint disc", 9, anchor="center"))
    c.append("q 1 0 0 1 440 330 cm /BC1 gs 0 0.6 0.2 rg -110 -90 220 180 re f Q\n")
    c.append(label(440, 214, "/BC white: opaque except the disc", 9, anchor="center"))
    c.append(checkerboard(36, 60, 540, 130, 20))
    c.append("q 1 0 0 1 60 95 cm /Alpha gs 0.5 0 0.7 rg -10 -20 260 100 re f Q\n")
    c.append(label(180, 44, "alpha mask: 0.2, 0.5, 1", 9, anchor="center"))
    c.append("q /Rad gs /NoMask gs 0.9 0.5 0 rg %sf Q\n" % rect(380, 80, 160, 90))
    c.append(label(460, 44, "/SMask /None: opaque", 9, anchor="center"))
    doc.page("".join(c), {"ExtGState": ext}, Group=PAGE_GROUP)

    # ---- page 4: transparency groups and an image with /SMask
    two = "1 0 0 rg " + circle(50, 60, 45) + "f 0 0 1 rg " + circle(110, 60, 45) + "f\n"
    g_plain = form(doc, two, (0, 0, 160, 120), None, {})
    mult = "/M gs 0 0.8 0.8 rg " + circle(60, 70, 50) + "f 0.9 0 0.9 rg " + circle(120, 70, 50) + "f " \
           "1 0.9 0 rg " + circle(90, 115, 50) + "f\n"
    g_nonisol = form(doc, mult, (0, 0, 180, 170), {"ExtGState": {"M": {"BM": "/Multiply"}}}, {})
    g_isol = form(doc, mult, (0, 0, 180, 170), {"ExtGState": {"M": {"BM": "/Multiply"}}}, {"I": True})
    three = "/H gs 1 0 0 rg " + circle(60, 70, 50) + "f 0 0.7 0 rg " + circle(120, 70, 50) + "f " \
            "0 0 1 rg " + circle(90, 115, 50) + "f\n"
    g_knock = form(doc, three, (0, 0, 180, 170), {"ExtGState": {"H": {"ca": 0.6}}}, {"K": True})
    g_noknock = form(doc, three, (0, 0, 180, 170), {"ExtGState": {"H": {"ca": 0.6}}}, {})
    g_gray = form(doc, two, (0, 0, 160, 120), None, {"CS": "/DeviceGray", "I": True})
    w, h = 32, 32
    rgb = bytearray()
    alpha = bytearray()
    for yy in range(h):
        for xx in range(w):
            rgb += bytes((xx * 255 // (w - 1), yy * 255 // (h - 1), 160))
            d = math.hypot(xx - 15.5, yy - 15.5) / 16.0
            alpha.append(max(0, min(255, int(255 * (1.2 - d)))))
    smask = doc.stream(bytes(alpha), {"Type": "/XObject", "Subtype": "/Image", "Width": w, "Height": h,
                                      "ColorSpace": "/DeviceGray", "BitsPerComponent": 8})
    img = doc.stream(bytes(rgb), {"Type": "/XObject", "Subtype": "/Image", "Width": w, "Height": h,
                                  "ColorSpace": "/DeviceRGB", "BitsPerComponent": 8, "SMask": smask})
    c = [title("transparency 4: group opacity, isolated groups and an image /SMask")]
    c.append(checkerboard(36, 560, 540, 170, 20))
    c.append("q /A50 gs 1 0 0 1 90 585 cm %s Q\n" % two.strip())
    c.append(label(170, 545, "two fills, each ca 0.5", 9, anchor="center"))
    c.append("q /A50 gs 1 0 0 1 340 585 cm /Gp Do Q\n")
    c.append(label(420, 545, "group painted with ca 0.5", 9, anchor="center"))
    for k, col in enumerate(("1 0.85 0.4", "0.6 0.9 1", "1 1 1", "0.8 0.6 0.9")):
        c.append("%s rg %sf\n" % (col, rect(36 + 135 * k, 330, 135, 190)))
    c.append("q 1 0 0 1 60 340 cm /Gn Do Q\n")
    c.append(label(150, 315, "non-isolated, Multiply inside", 9, anchor="center"))
    c.append("q 1 0 0 1 330 340 cm /Gi Do Q\n")
    c.append(label(420, 315, "isolated, Multiply inside", 9, anchor="center"))
    c.append("0.2 0.4 0.8 rg %sf 1 0.8 0 rg %sf\n" % (rect(200, 90, 212, 110), rect(200, 200, 212, 100)))
    c.append("q 180 0 0 180 216 105 cm /Im Do Q\n")
    c.append(label(306, 74, "RGB image with /SMask", 9, anchor="center"))
    doc.page("".join(c), {"ExtGState": gs_res, "XObject": {"Gp": g_plain, "Gn": g_nonisol, "Gi": g_isol,
                                                            "Im": img}}, Group=PAGE_GROUP)

    # ---- page 5: knockout and the group colour space. Ghostscript follows
    # the spec here; poppler (26.x) ignores both /K and the group /CS.
    c = [title("transparency 5: knockout group and group /CS (poppler ignores both)")]
    c.append(checkerboard(36, 430, 540, 280, 20))
    c.append("q 1.4 0 0 1.4 40 450 cm /Gk Do Q\n")
    c.append(label(170, 410, "knockout group, ca 0.6: no overlaps", 10, anchor="center"))
    c.append("q 1.4 0 0 1.4 320 450 cm /Gnk Do Q\n")
    c.append(label(450, 410, "non-knockout, ca 0.6", 10, anchor="center"))
    c.append(checkerboard(36, 130, 540, 220, 20))
    c.append("q 1.5 0 0 1.5 60 150 cm /Gg Do Q\n")
    c.append(label(180, 110, "isolated group, /CS /DeviceGray: grey", 10, anchor="center"))
    c.append("q 1.5 0 0 1.5 330 150 cm /Gp Do Q\n")
    c.append(label(450, 110, "same group without /CS: colour", 10, anchor="center"))
    doc.page("".join(c), {"XObject": {"Gk": g_knock, "Gnk": g_noknock, "Gg": g_gray, "Gp": g_plain}},
             Group=PAGE_GROUP)
    return doc.write(path)


# ==================================================================== pages

def orientation_page(box, text, extra=""):
    """Asymmetric content filling box: frame, corner tags, an up arrow, TOP."""
    x0, y0, x1, y1 = box
    w, h = x1 - x0, y1 - y0
    cx = x0 + w / 2.0
    cy = y0 + h / 2.0
    s = min(w, h) / 400.0
    c = ["q 0.2 0.2 0.2 RG 3 w %sS Q\n" % rect(x0 + 8, y0 + 8, w - 16, h - 16)]
    c.append("q 0.85 0.9 1 rg %sf Q\n" % rect(x0 + 8, y0 + 8, w / 3.0, h / 5.0))  # a lower-left block
    c.append(label(x0 + 16, y0 + 18, "LL", 16 * max(s, 0.6)))
    c.append(label(x1 - 16, y0 + 18, "LR", 16 * max(s, 0.6), anchor="right"))
    c.append(label(x0 + 16, y1 - 34, "UL", 16 * max(s, 0.6)))
    c.append(label(x1 - 16, y1 - 34, "UR", 16 * max(s, 0.6), anchor="right"))
    arrow = [(cx - 25 * s, cy - 100 * s), (cx + 25 * s, cy - 100 * s), (cx + 25 * s, cy + 20 * s), (cx + 60 * s, cy + 20 * s),
             (cx, cy + 100 * s), (cx - 60 * s, cy + 20 * s), (cx - 25 * s, cy + 20 * s)]
    c.append("q 0.85 0.15 0.1 rg %sf Q\n" % polygon(arrow))
    c.append(label(cx, cy + 115 * s, "TOP", 36 * s, anchor="center"))
    c.append(label(cx, cy - 118 * s, text, 11 * max(s, 0.8), anchor="center"))
    c.append(extra)
    return "".join(c)


def pages(path):
    doc = Doc()
    kids = []
    # 1: /Rotate 90
    box = (0, 0, 612, 792)
    kids.append(doc.page(orientation_page(box, "/Rotate 90: arrow points right"), {}, box, parent=doc.pages,
                         Rotate=90))
    # 2: /Rotate 180, /MediaBox and /Resources inherited from an intermediate node
    node = doc.alloc()
    box = (0, 0, 500, 400)
    p2 = doc.add({"Type": "/Page", "Parent": node, "Contents": doc.stream(orientation_page(
        box, "/Rotate 180 inherited: arrow points down"))})
    doc.add({"Type": "/Pages", "Parent": doc.pages, "Kids": [p2], "Count": 1, "Rotate": 180,
             "MediaBox": list(box), "Resources": {}}, node)
    kids.append(node)
    # 3: /Rotate 270, smaller page
    box = (0, 0, 400, 500)
    kids.append(doc.page(orientation_page(box, "/Rotate 270: arrow points left"), {}, box, parent=doc.pages,
                         Rotate=270))
    # 4: CropBox inside the MediaBox; a grid shows which part is visible
    box = (0, 0, 612, 792)
    crop = (100, 150, 500, 650)
    grid = ["q 0.7 G 0.5 w"]
    for gx in range(0, 613, 50):
        grid.append("%d 0 m %d 792 l" % (gx, gx))
    for gy in range(0, 793, 50):
        grid.append("0 %d m 612 %d l" % (gy, gy))
    grid.append("S Q\n")
    grid.append("q 0 0.5 0 RG 2 w [6 4] 0 d %sS Q\n" % rect(90, 140, 420, 520))
    grid.append(label(110, 680, "outside the CropBox: must not show", 12))
    grid.append(label(20, 20, "outside", 12))
    kids.append(doc.page(" ".join(grid) + orientation_page(crop, "CropBox [100 150 500 650]"), {}, box,
                         parent=doc.pages, CropBox=list(crop)))
    # 5: MediaBox with a non-zero origin
    box = (200, 300, 600, 800)
    kids.append(doc.page(orientation_page(box, "MediaBox [200 300 600 800]") +
                         "q 1 0 0 rg %sf Q\n" % rect(0, 0, 190, 290), {}, box, parent=doc.pages))
    # 6: /UserUnit 2
    box = (0, 0, 306, 396)
    kids.append(doc.page(orientation_page(box, "/UserUnit 2: 612 x 792 pt"), {}, box, parent=doc.pages,
                         UserUnit=2))
    # 7: /Rotate 90 together with a CropBox
    box = (0, 0, 612, 792)
    crop = (50, 100, 450, 600)
    kids.append(doc.page(" ".join(grid[:-3]) + "\n" + orientation_page(crop, "/Rotate 90 + CropBox"), {}, box,
                         parent=doc.pages, CropBox=list(crop), Rotate=90))
    # 8: /Rotate -90 (same as 270)
    box = (0, 0, 400, 300)
    kids.append(doc.page(orientation_page(box, "/Rotate -90: arrow points left"), {}, box, parent=doc.pages,
                         Rotate=-90))
    return doc.write(path, kids=kids, count=len(kids))


# =================================================================== annots

def annots(path):
    doc = Doc()
    helv = doc.add({"Type": "/Font", "Subtype": "/Type1", "BaseFont": "/Helvetica", "Encoding": "/WinAnsiEncoding"})
    zadb = doc.add({"Type": "/Font", "Subtype": "/Type1", "BaseFont": "/ZapfDingbats"})
    page1 = doc.alloc()
    page2 = doc.alloc()
    fields = []
    annots1 = []
    annots2 = []

    def ap(content, bbox, res=None, **extra):
        return form(doc, content, bbox, res, None, **extra)

    def widget(rect_, d, page=page1, field=True):
        base = {"Type": "/Annot", "Subtype": "/Widget", "Rect": list(rect_), "F": 4, "P": page}
        base.update(d)
        r = doc.add(base)
        (annots1 if page is page1 else annots2).append(r)
        if field:
            fields.append(r)
        return r

    # Text fields: one drawn with Helvetica (not embedded), one as paths.
    tx = ap("0.9 0.95 1 rg 0 0 200 24 re f 0 0 0.6 RG 1 w 0.5 0.5 199 23 re S\n"
            "/Tx BMC q 1 1 198 22 re W n BT /Helv 14 Tf 0 g 4 7 Td (Hello, form) Tj ET Q EMC\n",
            (0, 0, 200, 24), {"Font": {"Helv": helv}})
    widget((60, 680, 260, 704), {"FT": "/Tx", "T": "(name)", "V": "(Hello, form)", "DA": "(/Helv 14 Tf 0 g)",
                                 "AP": {"N": tx}})
    tx2 = ap("1 1 0.85 rg 0 0 200 24 re f 0.5 G 0.5 0.5 199 23 re S\n/Tx BMC\n" +
             label(4, 7, "Value drawn as paths", 13, "0 0 0.5 rg") + "EMC\n", (0, 0, 200, 24))
    widget((320, 680, 520, 704), {"FT": "/Tx", "T": "(city)", "V": "(Value drawn as paths)", "DA": "(/Helv 0 Tf 0 g)",
                                  "AP": {"N": tx2}})
    labels = [label(60, 712, "text field, Helvetica appearance", 9), label(320, 712, "text field, path appearance", 9)]

    # Check boxes: /AS picks the state.
    box_off = ap("1 g 0 0 30 30 re f 0 G 1 w 0.5 0.5 29 29 re S\n", (0, 0, 30, 30))
    box_on = ap("1 g 0 0 30 30 re f 0 G 1 w 0.5 0.5 29 29 re S 0 0.5 0 RG 4 w 1 J 1 j 6 15 m 12 7 l 24 24 l S\n",
                (0, 0, 30, 30))
    box_zadb = ap("1 g 0 0 30 30 re f 0 G 1 w 0.5 0.5 29 29 re S q BT 0 g /ZaDb 22 Tf 5 7 Td (4) Tj ET Q\n",
                  (0, 0, 30, 30), {"Font": {"ZaDb": zadb}})
    for i, (state, on) in enumerate((("/Yes", box_on), ("/Off", box_on), ("/Yes", box_zadb))):
        widget((60 + 90 * i, 600, 90 + 90 * i, 630), {"FT": "/Btn", "T": "(check%d)" % i, "V": state, "AS": state,
                                                      "AP": {"N": {"Yes": on, "Off": box_off},
                                                             "D": {"Yes": box_off, "Off": on}}})
    labels.append(label(60, 640, "check boxes: /AS /Yes, /Off, /Yes (ZapfDingbats)", 9))

    # Radio group: kids share a parent field, /AS picks the selected one.
    radio = doc.alloc()
    kids = []
    for i, name in enumerate(("S", "M", "L")):
        on = ap("1 g %sf 0 G 1 w %sS 0.8 0 0 rg %sf\n" % (circle(15, 15, 14), circle(15, 15, 14), circle(15, 15, 7)),
                (0, 0, 30, 30))
        off = ap("1 g %sf 0 G 1 w %sS\n" % (circle(15, 15, 14), circle(15, 15, 14)), (0, 0, 30, 30))
        kids.append(widget((340 + 60 * i, 600, 370 + 60 * i, 630),
                           {"Parent": radio, "AS": "/M" if name == "M" else "/Off",
                            "AP": {"N": {name: on, "Off": off}}}, field=False))
        labels.append(label(355 + 60 * i, 585, name, 10, anchor="center"))
    doc.add({"FT": "/Btn", "Ff": 49152, "T": "(size)", "V": "/M", "Kids": kids}, radio)
    fields.append(radio)
    labels.append(label(340, 640, "radio group: M selected", 9))

    # Appearance with a /Matrix (90 degrees) and a BBox away from the origin:
    # the transformed BBox is fitted to the /Rect.
    rot = ap("0.95 0.9 0.8 rg 100 100 100 50 re f 0.6 0.3 0 RG 2 w 101 101 98 48 re S\n"
             "0.8 0.1 0.1 rg 110 115 m 170 115 l 170 105 l 195 125 l 170 145 l 170 135 l 110 135 l h f\n",
             (100, 100, 200, 150), Matrix=[0, 1, -1, 0, 0, 0])
    widget((60, 340, 110, 540), {"FT": "/Btn", "Ff": 65536, "T": "(pushbutton)", "AP": {"N": rot}})
    labels.append(label(60, 325, "/Matrix rotates 90, BBox at (100,100):", 9))
    labels.append(label(60, 313, "arrow points up, fills the Rect", 9))

    # Square annotation with an appearance, plus a scaled appearance.
    sq = ap("0.7 0.9 0.7 rg 0 0.4 0 RG 3 w 1.5 1.5 117 87 re B\n", (0, 0, 120, 90))
    for r in ((220, 420, 340, 510), (380, 420, 560, 540)):
        a = doc.add({"Type": "/Annot", "Subtype": "/Square", "Rect": list(r), "F": 4, "C": [0, 0.4, 0],
                     "IC": [0.7, 0.9, 0.7], "BS": {"W": 3}, "AP": {"N": sq}, "P": page1})
        annots1.append(a)
    labels.append(label(220, 400, "Square, AP 120x90 into a 120x90 Rect", 9))
    labels.append(label(380, 400, "same AP stretched to 180x120", 9))

    # Annotations that must not show.
    red = ap("1 0 0 rg 0 0 100 60 re f\n", (0, 0, 100, 60))
    for i, (flags, text) in enumerate(((6, "/F 6 (Hidden + Print)"), (32, "/F 32 (NoView)"))):
        r = (220 + 170 * i, 300, 320 + 170 * i, 360)
        annots1.append(doc.add({"Type": "/Annot", "Subtype": "/Square", "Rect": list(r), "F": flags,
                                "AP": {"N": red}, "P": page1}))
        labels.append("q 0.4 G 0.5 w [3 3] 0 d %sS Q\n" % rect(r[0], r[1], 100, 60))
        labels.append(label(r[0], 285, text + ": empty", 9))
    # A link without a border and a closed popup: nothing drawn.
    annots1.append(doc.add({"Type": "/Annot", "Subtype": "/Link", "Rect": [60, 200, 260, 260], "Border": [0, 0, 0],
                            "F": 4, "A": {"S": "/URI", "URI": "(https://example.com/)"}}))
    note = doc.alloc()
    popup = doc.add({"Type": "/Annot", "Subtype": "/Popup", "Rect": [300, 150, 500, 260], "Parent": note,
                     "Open": False, "F": 4})
    icon = ap("1 0.9 0.3 rg 0 G 1 w 0.5 0.5 19 19 re B 0 G 4 14 m 16 14 l 4 10 m 16 10 l 4 6 m 12 6 l S\n",
              (0, 0, 20, 20))
    doc.add({"Type": "/Annot", "Subtype": "/Text", "Rect": [300, 230, 320, 250], "F": 4, "Contents": "(a note)",
             "Popup": popup, "AP": {"N": icon}, "Name": "/Note"}, note)
    annots1 += [note, popup]
    labels.append("q 0.4 G 0.5 w [3 3] 0 d %sS Q\n" % rect(60, 200, 200, 60))
    labels.append(label(60, 185, "Link, no border: empty", 9))
    labels.append(label(330, 236, "Text note icon (closed popup)", 9))
    c = title("annots 1: widgets and annotations drawn from their /AP /N streams") + "".join(labels)
    doc.page(c, {}, ref=page1, Annots=annots1)

    # ---- page 2: a rotated page with a widget whose appearance is rotated too
    tx_rot = ap("0.9 1 0.9 rg 0 0 160 24 re f 0 0.4 0 RG 1 w 0.5 0.5 159 23 re S\n"
                "/Tx BMC q 1 1 158 22 re W n BT /Helv 14 Tf 0 g 4 7 Td (Rotated page) Tj ET Q EMC\n",
                (0, 0, 160, 24), {"Font": {"Helv": helv}}, Matrix=[0, 1, -1, 0, 24, 0])
    widget((300, 300, 324, 460), {"FT": "/Tx", "T": "(rotated)", "V": "(Rotated page)", "DA": "(/Helv 14 Tf 0 g)",
                                  "MK": {"R": 90}, "AP": {"N": tx_rot}}, page=page2)
    annots2.append(doc.add({"Type": "/Annot", "Subtype": "/Square", "Rect": [100, 500, 220, 590], "F": 4,
                            "AP": {"N": sq}, "P": page2}))
    c = orientation_page((0, 0, 612, 792), "/Rotate 90 with a widget (/MK /R 90): field text reads upright")
    doc.page(c, {}, ref=page2, Rotate=90, Annots=annots2)
    doc.catalog["AcroForm"] = {"Fields": fields, "DA": "(/Helv 0 Tf 0 g)",
                               "DR": {"Font": {"Helv": helv, "ZaDb": zadb}}}
    return doc.write(path)


BUILDERS = {"vector": vector, "color": color, "transparency": transparency, "pages": pages, "annots": annots}


def main(names):
    import importlib
    targets = names or list(BUILDERS) + ["images", "fonts"]
    for name in targets:
        if name in BUILDERS:
            print(BUILDERS[name](os.path.join(HERE, name + ".pdf")))
        elif name in ("images", "scan"):
            for p in importlib.import_module("make_images").build(HERE):
                print(p)
        elif name in ("fonts", "text", "report"):
            for p in importlib.import_module("make_fonts").build(HERE):
                print(p)
        else:
            raise SystemExit("unknown fixture %r" % name)


if __name__ == "__main__":
    main(sys.argv[1:])
