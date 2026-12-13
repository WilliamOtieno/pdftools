#!/usr/bin/env python3
"""Generate the transparency group fixture.

usage: make_transparency_fixtures.py

  tests/fixtures/render/transparency-groups.pdf

Pages exercise the transparency model of ISO 32000-2 section 11 as
src/pdf/render/canvas.zig, blendspace.zig and interp.zig implement it:

  1  isolated DeviceCMYK groups, the twelve separable blend modes (opaque
     and at ca 0.6), over backdrops with and without black
  2  the non-separable modes in DeviceCMYK groups (black from the backdrop
     or the source), and all sixteen modes in a DeviceGray group
  3  non-isolated groups whose objects blend with the page, at ca 0.5 and
     with a blend mode; knockout groups (isolated, non-isolated, nested in
     a non-isolated group); a /CS that a non-isolated group ignores
  4  soft masks: luminosity in DeviceCMYK, DeviceGray, DeviceRGB and CalRGB
     mask groups, /BC (black, ink, a colour), /TR, alpha masks, a
     non-isolated mask group that blends with its backdrop
  5  the alpha source flag (/AIS) in knockout groups, text knockout (/TK
     true and false, a Type 3 font with overlapping glyphs), paths filled
     and stroked (B) with transparency
  6  a page group in DeviceCMYK (the page uses transparency): CMYK and RGB
     colours at ca 0.5, blend modes over the empty page
  7  groups in CalRGB, CalGray and ICCBased spaces (a profile of
     make_icc_fixtures.py), images and shadings blended in a DeviceCMYK
     group, a CMYK image with a soft mask

Labels are glyph outlines (see tests/fixtures/render/pdfw.py), so this
needs fontTools.
"""
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(os.path.join(HERE, ".."))
RENDER_DIR = os.path.join(ROOT, "tests", "fixtures", "render")
ICC_DIR = os.path.join(ROOT, "tests", "fixtures", "icc")
sys.path.insert(0, RENDER_DIR)
sys.dont_write_bytecode = True

from pdfw import Doc, circle, label, num, rect  # noqa: E402

SEPARABLE = ["Normal", "Multiply", "Screen", "Overlay", "Darken", "Lighten", "ColorDodge",
             "ColorBurn", "HardLight", "SoftLight", "Difference", "Exclusion"]
NON_SEPARABLE = ["Hue", "Saturation", "Color", "Luminosity"]
ALL_MODES = SEPARABLE + NON_SEPARABLE


def title(text):
    return label(36, 760, text, 13)


def blend_states(doc, extra=None):
    """An ExtGState resource dictionary (one object, shared): a state per
    blend mode (B<mode>), opaque and at ca 0.6 (H<mode>), plus `extra`."""
    res = {}
    for m in ALL_MODES:
        res["B" + m] = {"BM": "/" + m}
        res["H" + m] = {"BM": "/" + m, "ca": 0.6}
    res.update(extra or {})
    return doc.add(res)


def group(doc, content, bbox, cs="/DeviceCMYK", isolated=True, knockout=False, resources=None):
    """A transparency group form XObject."""
    g = {"S": "/Transparency"}
    if cs:
        g["CS"] = cs
    if isolated:
        g["I"] = True
    if knockout:
        g["K"] = True
    d = {"Type": "/XObject", "Subtype": "/Form", "BBox": list(bbox), "Group": g,
         "Resources": resources if resources is not None else {}}
    return doc.stream(content, d)


def cmyk_cell(doc, x, y, mode, ext, alpha):
    """An isolated DeviceCMYK group at (x, y): two backdrop inks and a
    circle blended over both."""
    c = "0.7 0.1 0 0 k " + rect(x, y, 40, 70) + "f\n"
    c += "0 0.2 0.1 0.45 k " + rect(x + 40, y, 40, 70) + "f\n"
    c += "q /%s%s gs 0.05 0.65 0.55 0.05 k %sf Q\n" % ("H" if alpha else "B", mode, circle(x + 40, y + 35, 30))
    return group(doc, c, (x, y, x + 80, y + 70), resources={"ExtGState": ext})


def page_cmyk_separable(doc):
    ext = blend_states(doc)
    c = [title("transparency groups 1: separable blend modes in DeviceCMYK groups")]
    xo = {}
    for i, m in enumerate(SEPARABLE):
        col, row = i % 6, i // 6
        for alpha in (False, True):
            x = 30 + col * 95
            y = 610 - row * 300 - (150 if alpha else 0)
            name = "G%d%s" % (i, "a" if alpha else "")
            xo[name] = cmyk_cell(doc, x, y, m, ext, alpha)
            c.append("/%s Do\n" % name)
            c.append(label(x, y - 12, m + (" 0.6" if alpha else ""), 8))
    return doc.page("".join(c), {"XObject": xo})


def page_cmyk_nonseparable(doc):
    ext = blend_states(doc)
    c = [title("transparency groups 2: non-separable modes in DeviceCMYK, all modes in DeviceGray")]
    xo = {}
    variants = [
        ("0.7 0.1 0 0", "0.05 0.65 0.55 0.05"),
        ("0.2 0.6 0 0.5", "0.6 0 0.8 0"),
        ("0 0.3 0.9 0", "0.3 0.3 0 0.7"),
    ]
    for i, m in enumerate(NON_SEPARABLE):
        for j, (bd, src) in enumerate(variants):
            x = 30 + i * 140
            y = 620 - j * 95
            gc = "%s k %sf\n%s k %sf\n" % (bd, rect(x, y, 60, 60), "0 0 0 0.25", rect(x + 60, y, 50, 60))
            gc += "q /B%s gs %s k %sf Q\n" % (m, src, circle(x + 60, y + 30, 28))
            name = "N%d_%d" % (i, j)
            xo[name] = group(doc, gc, (x, y, x + 110, y + 60), resources={"ExtGState": ext})
            c.append("/%s Do\n" % name)
        c.append(label(30 + i * 140, 395, m, 9))
    # DeviceGray group, every mode.
    for i, m in enumerate(ALL_MODES):
        col, row = i % 8, i // 8
        x = 30 + col * 70
        y = 240 - row * 120
        gc = "0.8 g %sf 0.3 g %sf\n" % (rect(x, y, 30, 70), rect(x + 30, y, 30, 70))
        gc += "q /H%s gs 0.55 g %sf Q\n" % (m, circle(x + 30, y + 35, 24))
        name = "Y%d" % i
        xo[name] = group(doc, gc, (x, y, x + 60, y + 70), cs="/DeviceGray", resources={"ExtGState": ext})
        c.append("/%s Do\n" % name)
        c.append(label(x, y - 11, m, 7))
    return doc.page("".join(c), {"XObject": xo})


def page_groups(doc):
    ext = blend_states(doc, {"A50": {"ca": 0.5}, "Mul": {"BM": "/Multiply"}, "Dif": {"BM": "/Difference"}})
    c = [title("transparency groups 3: non-isolated and knockout groups")]
    xo = {}
    # Page backdrop: stripes.
    for i, col in enumerate(("1 0.85 0.2", "0.2 0.7 1", "0.9 0.3 0.5", "0.3 0.8 0.3")):
        c.append("%s rg %sf\n" % (col, rect(30, 430 + i * 75, 550, 75)))
    # Non-isolated groups with Multiply inside, drawn normally, at ca 0.5
    # and with Difference.
    inner = "q /Mul gs 0.1 0.3 0.9 rg %sf 0.9 0.2 0.1 rg %sf Q\n" % (circle(0, 0, 45), circle(40, 0, 45))
    for k, how in enumerate(("", "/A50 gs", "/Dif gs")):
        x = 110 + k * 170
        name = "M%d" % k
        xo[name] = group(doc, "1 0 0 1 %d 650 cm " % x + inner, (x - 50, 600, x + 90, 700), cs=None,
                         isolated=False, resources={"ExtGState": ext})
        c.append("q %s /%s Do Q\n" % (how, name))
        # The same, isolated.
        name = "I%d" % k
        xo[name] = group(doc, "1 0 0 1 %d 510 cm " % x + inner, (x - 50, 460, x + 90, 560), cs=None,
                         isolated=True, resources={"ExtGState": ext})
        c.append("q %s /%s Do Q\n" % (how, name))
    c.append(label(36, 590, "non-isolated (top) and isolated (bottom): Multiply inside; Normal, ca 0.5, Difference", 8))
    # Knockout groups: three circles at ca 0.5.
    kc = "".join("q /A50 gs %s rg %sf Q\n" % (col, circle(cx, 0, 38)) for col, cx in
                 (("1 0 0", 0), ("0 0.7 0", 40), ("0 0 1", 80)))
    kc_mul = "".join("q /HMultiply gs %s rg %sf Q\n" % (col, circle(cx, 0, 38)) for col, cx in
                     (("1 0.8 0", 0), ("0 0.8 1", 40), ("1 0 0.8", 80)))
    specs = [("K0", kc, True, True), ("K1", kc, False, True), ("K2", kc_mul, False, True), ("K3", kc_mul, True, False)]
    c.append("0.85 g %sf 0.45 g %sf\n" % (rect(30, 250, 275, 150), rect(305, 250, 275, 150)))
    for k, (name, body, iso, ko) in enumerate(specs):
        x = 75 + k * 140
        xo[name] = group(doc, "1 0 0 1 %d 330 cm " % x + body, (x - 45, 285, x + 125, 375), cs=None,
                         isolated=iso, knockout=ko, resources={"ExtGState": ext})
        c.append("/%s Do\n" % name)
    c.append(label(36, 262, "knockout: isolated, non-isolated, non-isolated with Multiply; isolated non-knockout", 8))
    # A non-isolated group with a /CS it must ignore, and a knockout group
    # nested in a non-isolated group with Multiply.
    c.append("0.2 0.6 0.9 rg %sf\n" % rect(30, 60, 550, 170))
    ign = group(doc, "q /Mul gs 0 0.6 0.6 0 k %sf 0.5 0 0.8 0 k %sf Q\n" % (circle(120, 145, 50), circle(180, 145, 50)),
                (60, 85, 240, 205), cs="/DeviceCMYK", isolated=False, resources={"ExtGState": ext})
    xo["CSI"] = ign
    c.append("/CSI Do\n")
    nested_k = group(doc, "1 0 0 1 380 145 cm " + kc_mul, (330, 100, 510, 190), cs=None, isolated=False, knockout=True,
                     resources={"ExtGState": ext})
    outer = group(doc, "q /Mul gs 1 1 0 rg %sf Q /KN Do\n" % rect(320, 80, 220, 60), (300, 70, 560, 220), cs=None,
                  isolated=False, resources={"ExtGState": ext, "XObject": {"KN": nested_k}})
    xo["OUT"] = outer
    c.append("q /A50 gs /OUT Do Q\n")
    c.append(label(36, 40, "a non-isolated group ignores its /CS; a knockout group inside a non-isolated group at ca 0.5", 8))
    return doc.page("".join(c), {"XObject": xo, "ExtGState": ext})


def mask_group(doc, content, bbox, cs, isolated=True, resources=None):
    return group(doc, content, bbox, cs=cs, isolated=isolated, resources=resources)


def page_masks(doc):
    c = [title("transparency groups 4: soft masks")]
    xo = {}
    ext = {}
    # A gradient-like mask content per space: bars of increasing value.
    def bars(x, y, space):
        out = []
        for i in range(6):
            v = i / 5.0
            if space == "cmyk":
                col = "0 0 0 %s k" % num(1 - v)
            elif space == "cmyk-ink":
                col = "%s %s 0 0 k" % (num(1 - v), num(0.5 * (1 - v)))
            elif space == "gray":
                col = "%s g" % num(v)
            elif space == "rgb":
                col = "%s %s %s rg" % (num(v), num(v * 0.5), num(1 - v))
            else:  # cal
                col = "/Cal cs %s %s %s sc" % (num(v), num(v), num(v))
            out.append("%s %sf\n" % (col, rect(x + i * 20, y + 10, 20, 70)))
        return "".join(out)

    cal = ["/CalRGB", {"WhitePoint": [0.9505, 1, 1.089], "Gamma": [2.2, 2.2, 2.2],
                       "Matrix": [0.4124, 0.2126, 0.0193, 0.3576, 0.7152, 0.1192, 0.1805, 0.0722, 0.9505]}]
    cal_ref = doc.add(cal)
    tr = {"FunctionType": 2, "Domain": [0, 1], "C0": [1], "C1": [0], "N": 1}
    tr_curve = {"FunctionType": 2, "Domain": [0, 1], "C0": [0], "C1": [1], "N": 3}
    cases = [
        ("cmyk", "/DeviceCMYK", None, None, "CMYK, BC black"),
        ("cmyk-ink", "/DeviceCMYK", [0, 0, 0, 0.3], None, "CMYK ink, BC k .3"),
        ("gray", "/DeviceGray", [0.5], None, "Gray, BC .5"),
        ("rgb", "/DeviceRGB", [1, 0, 0], None, "RGB, BC red"),
        ("cal", cal_ref, None, None, "CalRGB"),
        ("gray", "/DeviceGray", None, tr, "Gray, TR invert"),
        ("cmyk", "/DeviceCMYK", None, tr_curve, "CMYK, TR cube"),
    ]
    c.append("0.85 g %sf\n" % rect(30, 60, 550, 680))
    for i, (kind, cs, bc, trf, text) in enumerate(cases):
        col, row = i % 3, i // 3
        x = 50 + col * 180
        y = 590 - row * 160
        # The mask group covers part of the object; outside it the mask is
        # the backdrop's luminosity (through the transfer function).
        mg = mask_group(doc, bars(x, y, kind), (x, y, x + 120, y + 90), cs,
                        resources={"ColorSpace": {"Cal": cal_ref}})
        sm = {"Type": "/Mask", "S": "/Luminosity", "G": mg}
        if bc is not None:
            sm["BC"] = bc
        if trf is not None:
            sm["TR"] = trf
        ext["M%d" % i] = {"SMask": sm}
        c.append("q /M%d gs 0.1 0.2 0.8 rg %sf Q\n" % (i, rect(x - 10, y, 160, 90)))
        c.append(label(x - 10, y - 14, text, 8))
    # Alpha mask, and a non-isolated luminosity mask group with Multiply
    # against its backdrop colour.
    x, y = 410, 270
    am = mask_group(doc, "q /A50 gs 0 g %sf Q 0 g %sf\n" % (circle(x + 40, y + 45, 40), circle(x + 90, y + 45, 30)),
                    (x, y, x + 140, y + 90), None, resources={"ExtGState": {"A50": {"ca": 0.5}}})
    ext["MA"] = {"SMask": {"Type": "/Mask", "S": "/Alpha", "G": am}}
    c.append("q /MA gs 0.8 0.1 0.1 rg %sf Q\n" % rect(x - 10, y, 160, 90))
    c.append(label(x - 10, y - 14, "Alpha mask", 8))
    x, y = 50, 110
    nm = mask_group(doc, "q /Mul gs 0 0 0 0.5 k %sf Q\n" % rect(x + 10, y + 10, 100, 70), (x, y, x + 140, y + 90),
                    "/DeviceCMYK", isolated=False, resources={"ExtGState": {"Mul": {"BM": "/Multiply"}}})
    ext["MN"] = {"SMask": {"Type": "/Mask", "S": "/Luminosity", "G": nm, "BC": [0, 0, 0, 0.2]}}
    c.append("q /MN gs 0.1 0.6 0.2 rg %sf Q\n" % rect(x - 10, y, 160, 90))
    c.append(label(x - 10, y - 14, "non-isolated mask, Multiply over BC", 8))
    # A luminosity mask whose group draws an image and a shading.
    x, y = 230, 110
    img = doc.stream(bytes(range(0, 256, 16)) * 2, {"Type": "/XObject", "Subtype": "/Image", "Width": 16, "Height": 2,
                                                       "ColorSpace": "/DeviceGray", "BitsPerComponent": 8})
    sh = {"ShadingType": 2, "ColorSpace": "/DeviceCMYK", "Coords": [x, 0, x + 140, 0],
          "Function": {"FunctionType": 2, "Domain": [0, 1], "C0": [0, 0, 0, 1], "C1": [0, 0, 0, 0], "N": 1}}
    ig = mask_group(doc, "q 140 0 0 40 %d %d cm /Im Do Q q %s W n /Sh sh Q\n" % (x, y + 50, rect(x, y, 140, 50)),
                    (x, y, x + 140, y + 90), "/DeviceCMYK", resources={"XObject": {"Im": img}, "Shading": {"Sh": sh}})
    ext["MI"] = {"SMask": {"Type": "/Mask", "S": "/Luminosity", "G": ig}}
    c.append("q /MI gs 0.6 0.1 0.6 rg %sf Q\n" % rect(x - 10, y, 160, 90))
    c.append(label(x - 10, y - 14, "image and shading in a CMYK mask", 8))
    ext["A50"] = {"ca": 0.5}
    return doc.page("".join(c), {"ExtGState": ext, "XObject": xo})


def type3_font(doc):
    """A Type 3 font whose glyph A is a square and B a triangle (d1: the
    text colour paints them)."""
    procs = {
        "A": doc.stream("600 0 0 0 600 600 d1 0 0 600 600 re f\n"),
        "B": doc.stream("600 0 0 0 600 600 d1 0 0 m 600 0 l 300 600 l h f\n"),
    }
    return doc.add({"Type": "/Font", "Subtype": "/Type3", "FontBBox": [0, 0, 600, 600],
                    "FontMatrix": [0.001, 0, 0, 0.001, 0, 0], "CharProcs": procs,
                    "Encoding": {"Type": "/Encoding", "Differences": [65, "/A", "/B"]},
                    "FirstChar": 65, "LastChar": 66, "Widths": [600, 600], "Resources": {}})


def page_flags(doc):
    ext = {"A50": {"ca": 0.5}, "Mix": {"ca": 0.3, "CA": 0.8}, "TKoff": {"TK": False, "ca": 0.5},
           "TKon": {"TK": True, "ca": 0.5}, "AIS": {"AIS": True, "ca": 0.5}, "AISoff": {"AIS": False, "ca": 0.5},
           "Mul": {"BM": "/Multiply", "ca": 0.7}, "TKmul": {"TK": True, "BM": "/Multiply"},
           "TKmuloff": {"TK": False, "BM": "/Multiply"}}
    font = type3_font(doc)
    c = [title("transparency groups 5: alpha source flag, text knockout, fill and stroke")]
    xo = {}
    c.append("1 0.9 0.5 rg %sf 0.5 0.8 1 rg %sf\n" % (rect(30, 420, 550, 320), rect(30, 60, 550, 340)))
    # Text: overlapping glyphs (negative character spacing) at ca 0.5 and
    # with Multiply, TK true and false.
    rows = [("TKon", "0 0 1 rg", "TK true, ca 0.5"), ("TKoff", "0 0 1 rg", "TK false, ca 0.5"),
            ("TKmul", "0.9 0.2 0.2 rg", "TK true, Multiply"), ("TKmuloff", "0.9 0.2 0.2 rg", "TK false, Multiply")]
    for i, (gsn, col, text) in enumerate(rows):
        y = 680 - i * 62
        c.append("q /%s gs %s BT /F1 40 Tf -14 Tc 60 %d Td (AAAABBBB) Tj ET Q\n" % (gsn, col, y))
        c.append(label(330, y + 12, text, 9))
    # Text render mode 2 (fill and stroke) with ca 0.3 / CA 0.8.
    c.append("q /Mix gs 0 0.6 0 rg 0.6 0 0.6 RG 4 w 2 Tr BT /F1 40 Tf -10 Tc 60 440 Td (ABAB) Tj ET Q\n")
    c.append(label(330, 452, "render mode 2, ca 0.3, CA 0.8", 9))
    # Paths filled and stroked: B, b*, with transparency.
    c.append("q /Mix gs 0 0 1 rg 1 0 0 RG 16 w %sB Q\n" % rect(60, 290, 100, 80))
    c.append("q /Mix gs 0 0.6 0.3 rg 0.9 0.6 0 RG 20 w %sb* Q\n" % circle(240, 330, 45))
    c.append("q /Mul gs 0.2 0.5 1 rg 1 0.3 0.3 RG 14 w %sB Q\n" % rect(320, 290, 100, 80))
    c.append(label(60, 270, "B ca 0.3 CA 0.8, b* ca 0.3 CA 0.8, B Multiply ca 0.7", 8))
    # AIS in knockout groups: constant alpha as shape knocks out, as
    # opacity it doesn't.
    for k, gsn in enumerate(("AIS", "AISoff")):
        x = 80 + k * 260
        body = "1 0 0 rg %sf q /%s gs 0 0 1 rg %sf Q\n" % (rect(x, 120, 100, 100), gsn, rect(x + 50, 90, 100, 100))
        name = "A%d" % k
        xo[name] = group(doc, body, (x - 10, 80, x + 170, 230), cs=None, knockout=True,
                         resources={"ExtGState": ext})
        c.append("/%s Do\n" % name)
        c.append(label(x, 70, "knockout group, AIS %s, ca 0.5" % ("true" if k == 0 else "false"), 8))
    return doc.page("".join(c), {"Font": {"F1": font}, "ExtGState": ext, "XObject": xo})


def page_cmyk_page_group(doc):
    ext = blend_states(doc, {"A50": {"ca": 0.5}})
    c = [title("transparency groups 6: a DeviceCMYK page group")]
    c.append("0.6 0.1 0 0 k %sf\n" % rect(30, 520, 550, 200))
    for i, col in enumerate(("0 1 1 0 k", "1 0 0 rg", "0.5 g", "0 0 0 1 k", "0.2 0.8 0.4 rg")):
        c.append("q /A50 gs %s %sf Q\n" % (col, rect(50 + i * 105, 470, 90, 160)))
    c.append(label(36, 450, "ca 0.5: CMYK red, RGB red, gray, black ink, RGB green", 8))
    for i, m in enumerate(SEPARABLE + NON_SEPARABLE):
        col, row = i % 8, i // 8
        x = 40 + col * 68
        y = 320 - row * 140
        # The left half over the empty page (the page group is isolated),
        # the right half over a CMYK patch.
        c.append("0.1 0.5 0 0.1 k %sf\n" % rect(x + 30, y, 30, 80))
        c.append("q /B%s gs 0 0.3 0.9 0.1 k %sf Q\n" % (m, circle(x + 30, y + 40, 26)))
        c.append(label(x, y - 12, m, 7))
    # A CMYK page group needs transparency: here, ca 0.5.
    return doc.page("".join(c), {"ExtGState": ext},
                    Group={"Type": "/Group", "S": "/Transparency", "CS": "/DeviceCMYK"})


def page_spaces(doc):
    ext = blend_states(doc)
    c = [title("transparency groups 7: CIE and ICC group spaces, images and shadings")]
    xo = {}
    cal_rgb = doc.add(["/CalRGB", {"WhitePoint": [0.9642, 1, 0.8249], "Gamma": [1.8, 1.8, 1.8],
                                   "Matrix": [0.4497, 0.2446, 0.0252, 0.3163, 0.672, 0.1412, 0.1845, 0.0833, 0.9227]}])
    cal_gray = doc.add(["/CalGray", {"WhitePoint": [0.9505, 1, 1.089], "Gamma": 2.2}])
    with open(os.path.join(ICC_DIR, "rgb-wide.icc"), "rb") as fh:
        wide = doc.stream(fh.read(), {"N": 3})
    icc_rgb = doc.add(["/ICCBased", wide])
    with open(os.path.join(ICC_DIR, "cmyk-mab-v4.icc"), "rb") as fh:
        cmyk_prof = doc.stream(fh.read(), {"N": 4})
    icc_cmyk = doc.add(["/ICCBased", cmyk_prof])
    spaces = [(cal_rgb, "CalRGB"), (cal_gray, "CalGray"), (icc_rgb, "ICC RGB"), (icc_cmyk, "ICC CMYK")]
    modes = ["Multiply", "Screen", "Overlay", "Difference", "Hue", "Luminosity"]
    for j, (cs, name) in enumerate(spaces):
        for i, m in enumerate(modes):
            x = 40 + i * 92
            y = 640 - j * 80
            body = "0.2 0.6 0.9 rg %sf 0.9 0.8 0.1 rg %sf\n" % (rect(x, y, 40, 60), rect(x + 40, y, 40, 60))
            body += "q /B%s gs 0.8 0.2 0.4 rg %sf Q\n" % (m, circle(x + 40, y + 30, 24))
            n = "S%d_%d" % (j, i)
            xo[n] = group(doc, body, (x, y, x + 80, y + 60), cs=cs, resources={"ExtGState": ext})
            c.append("/%s Do\n" % n)
        c.append(label(40 + 6 * 92 - 30, 665 - j * 80, name, 7))
    for i, m in enumerate(modes):
        c.append(label(40 + i * 92, 708, m, 8))
    # Images and shadings in DeviceCMYK groups with blend modes.
    w, h = 16, 8
    cmyk_px = bytearray()
    rgb_px = bytearray()
    for yy in range(h):
        for xx in range(w):
            cmyk_px += bytes((xx * 16, yy * 32, 255 - xx * 16, 64 if (xx + yy) % 2 else 0))
            rgb_px += bytes((xx * 16, 128, yy * 32))
    alpha = bytes(int(255 * xx / (w - 1)) for yy in range(h) for xx in range(w))
    smask = doc.stream(alpha, {"Type": "/XObject", "Subtype": "/Image", "Width": w, "Height": h,
                               "ColorSpace": "/DeviceGray", "BitsPerComponent": 8})
    im_cmyk = doc.stream(bytes(cmyk_px), {"Type": "/XObject", "Subtype": "/Image", "Width": w, "Height": h,
                                          "ColorSpace": "/DeviceCMYK", "BitsPerComponent": 8})
    im_soft = doc.stream(bytes(cmyk_px), {"Type": "/XObject", "Subtype": "/Image", "Width": w, "Height": h,
                                          "ColorSpace": "/DeviceCMYK", "BitsPerComponent": 8, "SMask": smask})
    im_rgb = doc.stream(bytes(rgb_px), {"Type": "/XObject", "Subtype": "/Image", "Width": w, "Height": h,
                                        "ColorSpace": "/DeviceRGB", "BitsPerComponent": 8})
    sh_cmyk = {"ShadingType": 2, "ColorSpace": "/DeviceCMYK", "Coords": [0, 0, 1, 0],
               "Function": {"FunctionType": 2, "Domain": [0, 1], "C0": [1, 0, 0, 0], "C1": [0, 0.8, 0.4, 0.3], "N": 1}}
    sh_rgb = {"ShadingType": 3, "ColorSpace": "/DeviceRGB", "Coords": [0.5, 0.5, 0, 0.5, 0.5, 0.5],
              "Function": {"FunctionType": 2, "Domain": [0, 1], "C0": [1, 1, 0], "C1": [0.2, 0, 0.6], "N": 1}}
    items = [("Im", "/Im1 Do", "CMYK image"), ("Im", "/Im2 Do", "CMYK image, SMask"), ("Im", "/Im3 Do", "RGB image"),
             ("Sh", "/Sh1 sh", "CMYK axial"), ("Sh", "/Sh2 sh", "RGB radial")]
    for k, (kind, op, text) in enumerate(items):
        for r, m in enumerate(("Multiply", "Difference", "Luminosity")):
            x = 40 + k * 110
            y = 250 - r * 85
            body = "0.6 0 0.1 0 k %sf 0 0 0 0.6 k %sf\n" % (rect(x, y, 45, 65), rect(x + 45, y, 45, 65))
            body += "q /B%s gs %d 0 0 45 %d %d cm %s Q\n" % (m, 80, x + 5, y + 10, op if kind == "Im" else
                                                          "0 0 m 1 0 l 1 1 l 0 1 l h W n " + op)
            n = "P%d_%d" % (k, r)
            xo[n] = group(doc, body, (x, y, x + 90, y + 65), resources={
                "ExtGState": ext, "XObject": {"Im1": im_cmyk, "Im2": im_soft, "Im3": im_rgb},
                "Shading": {"Sh1": sh_cmyk, "Sh2": sh_rgb}})
            c.append("/%s Do\n" % n)
        c.append(label(40 + k * 110, 325, text, 8))
    c.append(label(36, 50, "rows: Multiply, Difference, Luminosity in DeviceCMYK groups", 8))
    return doc.page("".join(c), {"XObject": xo})


def main():
    doc = Doc()
    page_cmyk_separable(doc)
    page_cmyk_nonseparable(doc)
    page_groups(doc)
    page_masks(doc)
    page_flags(doc)
    page_cmyk_page_group(doc)
    page_spaces(doc)
    path = doc.write(os.path.join(RENDER_DIR, "transparency-groups.pdf"))
    print(path)


if __name__ == "__main__":
    main()
