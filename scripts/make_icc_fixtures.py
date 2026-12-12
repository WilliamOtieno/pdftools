#!/usr/bin/env python3
"""Generate the ICC colour management fixtures: synthetic ICC profiles and
the PDFs that use them.

usage: make_icc_fixtures.py [--profiles-only]

Every profile is computed here from a simple model (a set of primaries and
a tone curve, or a CMYK ink model built on the DeviceCMYK conversion of
src/pdf/render/color.zig) and written by the ICC writer below, so the
fixtures can be committed: no vendor profile is copied.

  tests/fixtures/icc/*.icc          the profiles (unit tests, fuzz seeds)
  tests/fixtures/icc/expected.txt   sRGB of sample inputs through each
                                    profile and intent, as Little CMS (the
                                    engine of Ghostscript and poppler)
                                    computes it; the unit tests of
                                    src/pdf/render/icc.zig compare with it.
                                    Needs transicc (lcms2 utilities).
  tests/fixtures/render/icc.pdf     ICCBased colours, images, Indexed,
                                    Separation/DeviceN alternates,
                                    shadings, rendering intents, broken
                                    profiles, JPEG with an APP2 profile,
                                    a five-channel profile
  tests/fixtures/render/icc-defaults.pdf  DefaultGray/RGB/CMYK resources
  tests/fixtures/render/icc-intent.pdf    a PDF/X output intent (CMYK)

The damaged profiles are unfiltered streams in the PDFs; the others are
Flate-compressed to keep the fixtures small (scripts/fuzz.py mutates
uncompressed copies too, so byte mutation reaches the profile parser).
Labels are glyph outlines (see pdfw.py), so --profiles-only aside this
needs fontTools.

Profiles (all v2 unless noted, PCS XYZ unless noted):
  rgb-wide.icc      matrix/TRC, wide-gamut primaries, gamma 2.2 (curv)
  rgb-p3-v4.icc     v4 matrix/TRC, P3-like primaries, sRGB-type para type 3
  rgb-pro-table.icc matrix/TRC, very wide primaries (D50 white), 1024-entry
                    curv tables (gamma 1.8 with a linear toe)
  rgb-srgb-v4.icc   v4 matrix/TRC with the sRGB primaries and curve (pdftools
                    treats it as sRGB itself)
  gray-18.icc       gray TRC, gamma 1.8
  gray-v4-para.icc  v4 gray TRC, para type 2 with a raised black (Y = 0.04 at
                    0, so black point compensation matters; b > 0, since
                    lcms gives 0 where aX + b = 0)
  gray-para4-v4.icc v4 gray TRC, para type 4
  rgb-lut16-lab.icc lut16 RGB -> Lab (11 grid points, input and output
                    tables), scanner class
  rgb-lut8-xyz.icc  lut8 RGB -> XYZ (9 grid points)
  rgb-mab-lab-v4.icc v4 lutAtoB RGB -> Lab: A curves (para), a CLUT with 9,
                    13 and 11 grid points, 16-bit, B curves; A2B1 with an
                    8-bit CLUT and more chroma (rendering intent selection)
  rgb-mab-xyz-v4.icc v4 lutAtoB RGB -> XYZ: M curves, matrix with offsets
                    and B curves, no CLUT
  cmyk-lut16.icc    output class CMYK -> Lab, lut16: A2B0 perceptual (black
                    at L* 0, less chroma, 5 grid points), A2B1 colorimetric
                    (black at L* 6, 7 grid points), A2B2 saturation (more
                    chroma), B2A0/B2A1 (Lab -> CMYK; lcms wants them)
  cmyk-mab-v4.icc   v4 output class CMYK -> Lab, lutAtoB with A curves and
                    a 5x6x5x7 CLUT, lutBtoA B2A0
  5clr-lut16.icc    output class 5-channel (CMYK + orange) -> Lab, lut16
  broken-*.icc      damaged profiles (truncated, bad offsets, huge counts)
"""
import os
import struct
import subprocess
import sys

sys.dont_write_bytecode = True
HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.abspath(os.path.join(HERE, ".."))
RENDER_DIR = os.path.join(ROOT, "tests", "fixtures", "render")
ICC_DIR = os.path.join(ROOT, "tests", "fixtures", "icc")

# ================================================================ colour math

D50 = (0.9642, 1.0, 0.8249)
D65_XY = (0.3127, 0.3290)
D50_XY = (0.3457, 0.3585)

BRADFORD = ((0.8951, 0.2664, -0.1614), (-0.7502, 1.7135, 0.0367), (0.0389, -0.0685, 1.0296))


def mat_mul(a, b):
    return tuple(tuple(sum(a[i][k] * b[k][j] for k in range(3)) for j in range(3)) for i in range(3))


def mat_vec(m, v):
    return tuple(m[i][0] * v[0] + m[i][1] * v[1] + m[i][2] * v[2] for i in range(3))


def mat_inv(m):
    a, b, c = m[0]
    d, e, f = m[1]
    g, h, i = m[2]
    det = a * (e * i - f * h) - b * (d * i - f * g) + c * (d * h - e * g)
    return ((( e * i - f * h) / det, -(b * i - c * h) / det, (b * f - c * e) / det),
            (-(d * i - f * g) / det, (a * i - c * g) / det, -(a * f - c * d) / det),
            (( d * h - e * g) / det, -(a * h - b * g) / det, (a * e - b * d) / det))


def xy_to_xyz(x, y):
    return (x / y, 1.0, (1 - x - y) / y)


def adapt_to_d50(white_xyz):
    """Bradford matrix from white_xyz to the D50 PCS white."""
    src = mat_vec(BRADFORD, white_xyz)
    dst = mat_vec(BRADFORD, D50)
    scale = ((dst[0] / src[0], 0, 0), (0, dst[1] / src[1], 0), (0, 0, dst[2] / src[2]))
    return mat_mul(mat_inv(BRADFORD), mat_mul(scale, BRADFORD))


def rgb_to_xyz_matrix(primaries, white_xy):
    """Linear RGB -> XYZ (relative to white_xy, Y of white 1), adapted to D50.
    Columns are the colorants (rXYZ, gXYZ, bXYZ)."""
    cols = [xy_to_xyz(*p) for p in primaries]
    w = xy_to_xyz(*white_xy)
    m = tuple(tuple(cols[j][i] for j in range(3)) for i in range(3))
    s = mat_vec(mat_inv(m), w)
    m = tuple(tuple(m[i][j] * s[j] for j in range(3)) for i in range(3))
    return mat_mul(adapt_to_d50(w), m)


# sRGB, D50-adapted (Bradford), and its inverse: the PCS -> sRGB step.
SRGB_PRIMARIES = ((0.64, 0.33), (0.30, 0.60), (0.15, 0.06))
SRGB_TO_PCS = rgb_to_xyz_matrix(SRGB_PRIMARIES, D65_XY)
PCS_TO_SRGB = mat_inv(SRGB_TO_PCS)


def srgb_decode(v):
    return v / 12.92 if v <= 0.04045 else ((v + 0.055) / 1.055) ** 2.4


def srgb_encode(v):
    v = min(1.0, max(0.0, v))
    return 12.92 * v if v <= 0.0031308 else 1.055 * v ** (1 / 2.4) - 0.055


def lab_f(t):
    return t ** (1 / 3.0) if t > (6 / 29.0) ** 3 else t / (3 * (6 / 29.0) ** 2) + 4 / 29.0


def lab_finv(t):
    return t ** 3 if t > 6 / 29.0 else 3 * (6 / 29.0) ** 2 * (t - 4 / 29.0)


def xyz_to_lab(xyz):
    fx, fy, fz = (lab_f(xyz[i] / D50[i]) for i in range(3))
    return (116 * fy - 16, 500 * (fx - fy), 200 * (fy - fz))


def lab_to_xyz(lab):
    L, a, b = lab
    fy = (L + 16) / 116.0
    return (D50[0] * lab_finv(fy + a / 500.0), D50[1] * lab_finv(fy), D50[2] * lab_finv(fy - b / 200.0))


def xyz_to_srgb(xyz):
    return tuple(srgb_encode(v) for v in mat_vec(PCS_TO_SRGB, xyz))


def srgb_to_xyz(rgb):
    return mat_vec(SRGB_TO_PCS, tuple(srgb_decode(v) for v in rgb))


def clamp01(v):
    return min(1.0, max(0.0, v))


# ================================================================ ICC writer

def s15(v):
    return struct.pack(">i", int(round(v * 65536)))


def q16(v):
    return int(round(clamp01(v) * 65535))


def pad4(b):
    return b + b"\0" * (-len(b) % 4)


def xyz_tag(v):
    return b"XYZ \0\0\0\0" + b"".join(s15(x) for x in v)


def curv_identity():
    return b"curv\0\0\0\0" + struct.pack(">I", 0)


def curv_gamma(g):
    return b"curv\0\0\0\0" + struct.pack(">IH", 1, int(round(g * 256))) + b"\0\0"


def curv_table(vals):
    return b"curv\0\0\0\0" + struct.pack(">I", len(vals)) + struct.pack(">%dH" % len(vals), *[q16(v) for v in vals])


def para(ftype, params):
    return b"para\0\0\0\0" + struct.pack(">HH", ftype, 0) + b"".join(s15(p) for p in params)


def text_v2(s):
    return b"text\0\0\0\0" + s.encode() + b"\0"


def desc_v2(s):
    s = s.encode() + b"\0"
    return b"desc\0\0\0\0" + struct.pack(">I", len(s)) + s + b"\0" * 8 + b"\0\0" + b"\0" + b"\0" * 67


def mluc(s):
    u = s.encode("utf-16-be")
    return b"mluc\0\0\0\0" + struct.pack(">II", 1, 12) + b"enUS" + struct.pack(">II", len(u), 28) + u


def profile(version, cls, space, pcs, tags, intent=0):
    """Assemble a profile. tags: [(signature, body)]; identical bodies are
    written once and shared, as profile tools do."""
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
            data += pad4(body)
        table += sig + struct.pack(">II", off, len(body))
    size = offset + len(data)
    ver = 0x04300000 if version >= 4 else 0x02100000
    header = (struct.pack(">I", size) + b"\0\0\0\0" + struct.pack(">I", ver) + cls + space + pcs +
              struct.pack(">6H", 2026, 1, 1, 0, 0, 0) + b"acsp" + b"\0" * 4 + b"\0" * 4 + b"\0" * 8 +
              b"\0" * 8 + struct.pack(">I", intent) + b"".join(s15(v) for v in D50) + b"\0" * 4 +
              b"\0" * 16 + b"\0" * 28)
    assert len(header) == 128
    return header + struct.pack(">I", len(tags)) + table + data


def info_tags(version, name):
    if version >= 4:
        return [(b"desc", mluc(name)), (b"cprt", mluc("No copyright, synthetic test data")), (b"wtpt", xyz_tag(D50))]
    return [(b"desc", desc_v2(name)), (b"cprt", text_v2("No copyright, synthetic test data")), (b"wtpt", xyz_tag(D50))]


def grid_points(grid):
    """All CLUT grid points (as fractions), first input slowest."""
    pts = [()]
    for g in grid:
        pts = [p + (i / float(g - 1),) for p in pts for i in range(g)]
    return pts


def lut16(n_in, n_out, grid, fn, in_curve=None, out_curve=None, n_in_entries=256, n_out_entries=256,
          matrix=((1, 0, 0), (0, 1, 0), (0, 0, 1))):
    """lut16Type. fn maps the CLUT input (after the input tables, 0..1) to
    n_out encoded outputs (0..1, before the output tables). in_curve and
    out_curve are functions on 0..1 (identity when None); the CLUT stores
    out_curve^-1 of fn, so the whole table computes out = fn(in_curve(x))
    up to interpolation... callers pass matching pairs."""
    body = b"mft2\0\0\0\0" + struct.pack(">BBBB", n_in, n_out, grid, 0)
    body += b"".join(s15(matrix[i][j]) for i in range(3) for j in range(3))
    body += struct.pack(">HH", n_in_entries, n_out_entries)
    for _ in range(n_in):
        vals = [(in_curve or (lambda v: v))(i / float(n_in_entries - 1)) for i in range(n_in_entries)]
        body += struct.pack(">%dH" % n_in_entries, *[q16(v) for v in vals])
    clut = []
    for p in grid_points([grid] * n_in):
        clut += [q16(v) for v in fn(p)]
    body += struct.pack(">%dH" % len(clut), *clut)
    for _ in range(n_out):
        vals = [(out_curve or (lambda v: v))(i / float(n_out_entries - 1)) for i in range(n_out_entries)]
        body += struct.pack(">%dH" % n_out_entries, *[q16(v) for v in vals])
    return body


def lut8(n_in, n_out, grid, fn, in_curve=None, out_curve=None):
    body = b"mft1\0\0\0\0" + struct.pack(">BBBB", n_in, n_out, grid, 0)
    body += b"".join(s15(v) for v in (1, 0, 0, 0, 1, 0, 0, 0, 1))
    q8 = lambda v: int(round(clamp01(v) * 255))  # noqa: E731
    for _ in range(n_in):
        body += bytes(q8((in_curve or (lambda v: v))(i / 255.0)) for i in range(256))
    for p in grid_points([grid] * n_in):
        body += bytes(q8(v) for v in fn(p))
    for _ in range(n_out):
        body += bytes(q8((out_curve or (lambda v: v))(i / 255.0)) for i in range(256))
    return body


def lut_ab(sig, n_in, n_out, b_curves, matrix=None, m_curves=None, clut=None, a_curves=None):
    """lutAtoBType (sig b'mAB ') or lutBtoAType (b'mBA '). Curves are lists
    of curv/para bodies; matrix is 12 numbers (3x3 then offsets); clut is
    (grid list, precision 1|2, fn) with fn giving encoded outputs 0..1."""
    elems = []
    off = 32

    def place(blob):
        nonlocal off
        if blob is None:
            return 0
        at = off
        elems.append(pad4(blob))
        off += len(pad4(blob))
        return at

    b_off = place(b"".join(pad4(c) for c in b_curves))
    m_off = place(b"".join(s15(v) for v in matrix) if matrix else None)
    mc_off = place(b"".join(pad4(c) for c in m_curves) if m_curves else None)
    c_blob = None
    if clut:
        grid, prec, fn = clut
        c_blob = bytes(list(grid) + [0] * (16 - len(grid))) + bytes([prec, 0, 0, 0])
        vals = []
        for p in grid_points(grid):
            vals += list(fn(p))
        if prec == 2:
            c_blob += struct.pack(">%dH" % len(vals), *[q16(v) for v in vals])
        else:
            c_blob += bytes(int(round(clamp01(v) * 255)) for v in vals)
    c_off = place(c_blob)
    a_off = place(b"".join(pad4(c) for c in a_curves) if a_curves else None)
    head = sig + b"\0\0\0\0" + struct.pack(">BBH", n_in, n_out, 0) + struct.pack(">5I", b_off, m_off, mc_off, c_off, a_off)
    return head + b"".join(elems)


# PCS encodings of normalised (0..1) table outputs.
def lab_enc_v4(lab):
    L, a, b = lab
    return (clamp01(L / 100.0), clamp01((a + 128) / 255.0), clamp01((b + 128) / 255.0))


def lab_enc_v2(lab):
    L, a, b = lab
    return (clamp01(L / 100.0 * 65280 / 65535), clamp01((a + 128) * 256 / 65535.0), clamp01((b + 128) * 256 / 65535.0))


def xyz_enc(xyz):
    return tuple(clamp01(v * 32768 / 65535.0) for v in xyz)


# ================================================================ models

def matrix_model(primaries, white_xy, trc):
    m = rgb_to_xyz_matrix(primaries, white_xy)
    return m, (lambda rgb: mat_vec(m, tuple(trc(v) for v in rgb)))


WIDE = ((0.64, 0.33), (0.21, 0.71), (0.15, 0.06))
P3 = ((0.680, 0.320), (0.265, 0.690), (0.150, 0.060))
PRO = ((0.7347, 0.2653), (0.1596, 0.8404), (0.0366, 0.0001))
SRGB_PARA = (2.4, 1 / 1.055, 0.055 / 1.055, 1 / 12.92, 0.04045)


def gamma_toe(v, g=1.8):
    """Gamma 1.8 with a linear toe (ProPhoto-like)."""
    return v / 16.0 if v < 1 / 32.0 else v ** g


# DeviceCMYK as pdftools converts it (color.zig): sRGB of the 16 ink
# combinations, index c*8 + m*4 + y*2 + k, blended multilinearly.
CMYK_CORNERS = ((255, 255, 255), (35, 31, 32), (255, 242, 0), (27, 26, 0),
                (236, 0, 140), (35, 0, 0), (237, 28, 36), (34, 0, 0),
                (0, 174, 239), (0, 14, 35), (0, 166, 80), (0, 18, 0),
                (46, 48, 146), (0, 0, 1), (54, 54, 57), (0, 0, 0))


def cmyk_srgb(c, m, y, k):
    v = (c, m, y, k)
    out = [0.0, 0.0, 0.0]
    for idx, col in enumerate(CMYK_CORNERS):
        w = 1.0
        for bit in range(4):
            on = (idx >> (3 - bit)) & 1
            w *= v[bit] if on else 1 - v[bit]
        for i in range(3):
            out[i] += w * col[i] / 255.0
    return tuple(clamp01(x) for x in out)


def cmyk_lab(cmyk, intent):
    """The CMYK printer model: perceptual (0) keeps black at L* 0 and has
    less chroma, colorimetric (1) has its black at L* 6, saturation (2)
    more chroma."""
    L, a, b = xyz_to_lab(srgb_to_xyz(cmyk_srgb(*cmyk)))
    if intent == 0:
        return (L, a * 0.85, b * 0.85)
    if intent == 2:
        return (6 + L * 0.94, a * 1.2, b * 1.2)
    return (6 + L * 0.94, a, b)


def lab_to_cmyk(lab):
    """Rough inverse for the B2A tables: CMY = 1 - sRGB, with black ink
    added from 50% gray down (so Lab 0 is 400%)."""
    cmy = [1 - clamp01(v) for v in xyz_to_srgb(lab_to_xyz(lab))]
    return tuple(cmy + [clamp01(2 * min(cmy) - 1)])


def clr5_srgb(c, m, y, k, o):
    r, g, b = cmyk_srgb(c, m, y, k)
    return (r * (1 - 0.05 * o), g * (1 - 0.45 * o), b * (1 - 0.9 * o))


# ================================================================ profiles

PROFILES = {}


def build_profiles():
    P = PROFILES

    # Matrix/TRC RGB, v2, gamma 2.2.
    m, _ = matrix_model(WIDE, D65_XY, None)
    P["rgb-wide"] = profile(2, b"mntr", b"RGB ", b"XYZ ", info_tags(2, "pdftools wide gamut RGB, gamma 2.2") + [
        (b"rXYZ", xyz_tag(col(m, 0))), (b"gXYZ", xyz_tag(col(m, 1))), (b"bXYZ", xyz_tag(col(m, 2))),
        (b"rTRC", curv_gamma(2.2)), (b"gTRC", curv_gamma(2.2)), (b"bTRC", curv_gamma(2.2))])

    # v4 matrix/TRC, P3 primaries, sRGB-type parametric curve.
    m, _ = matrix_model(P3, D65_XY, None)
    P["rgb-p3-v4"] = profile(4, b"mntr", b"RGB ", b"XYZ ", info_tags(4, "pdftools P3-like RGB, v4") + [
        (b"rXYZ", xyz_tag(col(m, 0))), (b"gXYZ", xyz_tag(col(m, 1))), (b"bXYZ", xyz_tag(col(m, 2))),
        (b"rTRC", para(3, SRGB_PARA)), (b"gTRC", para(3, SRGB_PARA)), (b"bTRC", para(3, SRGB_PARA))])

    # Very wide primaries with a D50 white, 1024-entry curve tables.
    m, _ = matrix_model(PRO, D50_XY, None)
    table = [gamma_toe(i / 1023.0) for i in range(1024)]
    P["rgb-pro-table"] = profile(2, b"mntr", b"RGB ", b"XYZ ", info_tags(2, "pdftools very wide RGB, curve tables") + [
        (b"rXYZ", xyz_tag(col(m, 0))), (b"gXYZ", xyz_tag(col(m, 1))), (b"bXYZ", xyz_tag(col(m, 2))),
        (b"rTRC", curv_table(table)), (b"gTRC", curv_table(table)), (b"bTRC", curv_table(table))])

    # sRGB itself.
    m = SRGB_TO_PCS
    P["rgb-srgb-v4"] = profile(4, b"mntr", b"RGB ", b"XYZ ", info_tags(4, "pdftools sRGB-equivalent, v4") + [
        (b"rXYZ", xyz_tag(col(m, 0))), (b"gXYZ", xyz_tag(col(m, 1))), (b"bXYZ", xyz_tag(col(m, 2))),
        (b"rTRC", para(3, SRGB_PARA)), (b"gTRC", para(3, SRGB_PARA)), (b"bTRC", para(3, SRGB_PARA))])

    # Gray.
    gam = round(1.8 * 256) / 256.0
    P["gray-18"] = profile(2, b"mntr", b"GRAY", b"XYZ ", info_tags(2, "pdftools gray, gamma 1.8") + [
        (b"kTRC", curv_gamma(1.8))])
    gp = (2.2, 0.98, 0.0005, 0.04)
    P["gray-v4-para"] = profile(4, b"mntr", b"GRAY", b"XYZ ", info_tags(4, "pdftools gray, raised black, v4") + [
        (b"kTRC", para(2, gp))])
    gp4 = (2.4, 0.9, 0.1, 0.05, 0.1, 0.0, 0.0)
    P["gray-para4-v4"] = profile(4, b"mntr", b"GRAY", b"XYZ ", info_tags(4, "pdftools gray, para type 4, v4") + [
        (b"kTRC", para(4, gp4))])

    # lut16 RGB -> Lab: input tables v^1.3, output tables v^0.8; the CLUT
    # holds the wide-gamut model in between.
    m_wide, model = matrix_model(WIDE, D65_XY, lambda v: v ** 2.2)

    def lab16(p):
        rgb = tuple(v ** (1 / 1.3) for v in p)
        return tuple(v ** (1 / 0.8) for v in lab_enc_v2(xyz_to_lab(model(rgb))))
    P["rgb-lut16-lab"] = profile(2, b"scnr", b"RGB ", b"Lab ", info_tags(2, "pdftools RGB to Lab, lut16") + [
        (b"A2B0", lut16(3, 3, 11, lab16, in_curve=lambda v: v ** 1.3, out_curve=lambda v: v ** 0.8,
                        n_in_entries=256, n_out_entries=1024))])

    # lut8 RGB -> XYZ, 9 grid points.
    P["rgb-lut8-xyz"] = profile(2, b"scnr", b"RGB ", b"XYZ ", info_tags(2, "pdftools RGB to XYZ, lut8") + [
        (b"A2B0", lut8(3, 3, 9, lambda p: xyz_enc(model(p))))])

    # v4 lutAtoB RGB -> Lab with A curves, an uneven CLUT and B curves; A2B1
    # with an 8-bit CLUT and 15% more chroma.
    a_par = (0.8,)

    def labv4(more):
        def f(p):
            rgb = tuple(v ** (1 / 0.8) for v in p)
            L, a, b = xyz_to_lab(model(rgb))
            return lab_enc_v4((L, a * more, b * more))
        return f
    b_id = [para(0, (1.0,))] * 3
    P["rgb-mab-lab-v4"] = profile(4, b"scnr", b"RGB ", b"Lab ", info_tags(4, "pdftools RGB to Lab, lutAtoB, v4") + [
        (b"A2B0", lut_ab(b"mAB ", 3, 3, b_id, clut=((9, 13, 11), 2, labv4(1.0)), a_curves=[para(0, a_par)] * 3)),
        (b"A2B1", lut_ab(b"mAB ", 3, 3, b_id, clut=((9, 9, 9), 1, labv4(1.15)), a_curves=[para(0, a_par)] * 3))])


    # v4 lutAtoB RGB -> XYZ: M curves (linearise), matrix with a small
    # offset, B curves (identity tables).
    scale = 32768 / 65535.0
    mm = [m_wide[i][j] * scale for i in range(3) for j in range(3)] + [0.002, 0.002, 0.002]
    P["rgb-mab-xyz-v4"] = profile(4, b"mntr", b"RGB ", b"XYZ ", info_tags(4, "pdftools RGB to XYZ, matrix, v4") + [
        (b"A2B0", lut_ab(b"mAB ", 3, 3, [curv_identity()] * 3, matrix=mm, m_curves=[para(0, (2.2,))] * 3))])


    # CMYK, v2 output class, lut16 per intent plus B2A tables.
    def a2b(intent):
        return lambda p: lab_enc_v2(cmyk_lab(p, intent))
    b2a = lut16(3, 4, 7, lambda p: lab_to_cmyk(lab_dec_v2(p)))
    P["cmyk-lut16"] = profile(2, b"prtr", b"CMYK", b"Lab ", info_tags(2, "pdftools CMYK printer model, lut16") + [
        (b"A2B0", lut16(4, 3, 5, a2b(0), n_in_entries=2, n_out_entries=2)),
        (b"A2B1", lut16(4, 3, 7, a2b(1), n_in_entries=2, n_out_entries=2)),
        (b"A2B2", lut16(4, 3, 5, a2b(2), n_in_entries=2, n_out_entries=2)),
        (b"B2A0", b2a), (b"B2A1", b2a), (b"B2A2", b2a)])

    # CMYK, v4 lutAtoB with A curves and an uneven grid, lutBtoA B2A0.
    a_curves = [para(0, (1.0,)), curv_table([i / 255.0 for i in range(256)]), para(0, (1.0,)), curv_identity()]

    def a2b4(p):
        return lab_enc_v4(cmyk_lab(p, 1))
    b2a4 = lut_ab(b"mBA ", 3, 4, [curv_identity()] * 3, clut=((9, 9, 9), 2, lambda p: lab_to_cmyk(lab_dec_v4(p))),
                  a_curves=[curv_identity()] * 4)
    P["cmyk-mab-v4"] = profile(4, b"prtr", b"CMYK", b"Lab ", info_tags(4, "pdftools CMYK printer model, lutAtoB, v4") + [
        (b"A2B0", lut_ab(b"mAB ", 4, 3, [curv_identity()] * 3, clut=((5, 6, 5, 7), 2, a2b4), a_curves=a_curves)),
        (b"B2A0", b2a4)])

    # Five channels: CMYK plus an orange ink.
    P["5clr-lut16"] = profile(2, b"prtr", b"5CLR", b"Lab ", info_tags(2, "pdftools CMYK + orange, lut16") + [
        (b"A2B0", lut16(5, 3, 4, lambda p: lab_enc_v2(xyz_to_lab(srgb_to_xyz(clr5_srgb(*p)))), n_in_entries=2,
                        n_out_entries=2))])

    # Damaged profiles.
    good = P["rgb-wide"]
    P["broken-truncated"] = good[:200]
    P["broken-magic"] = good[:36] + b"xxxx" + good[40:]
    bad_off = bytearray(good)
    struct.pack_into(">I", bad_off, 132 + 12 * 3 + 4, 0x7FFFFFF0)  # rXYZ offset far beyond the end
    P["broken-offset"] = bytes(bad_off)
    huge = bytearray(good)
    struct.pack_into(">I", huge, 128, 0x10000000)  # tag count
    P["broken-count"] = bytes(huge)
    # A lut16 whose grid needs more data than the tag holds.
    lut = bytearray(profile(2, b"scnr", b"RGB ", b"Lab ", info_tags(2, "pdftools broken lut16") + [
        (b"A2B0", lut16(3, 3, 3, lambda p: (p[0], 0.5, 0.5), n_in_entries=2, n_out_entries=2))]))
    at = lut.find(b"mft2")
    lut[at + 10] = 255
    P["broken-grid"] = bytes(lut)


def col(m, j):
    return (m[0][j], m[1][j], m[2][j])


def lab_dec_v2(p):
    return (p[0] * 65535 / 65280.0 * 100, p[1] * 65535 / 256.0 - 128, p[2] * 65535 / 256.0 - 128)


def lab_dec_v4(p):
    return (p[0] * 100, p[1] * 255 - 128, p[2] * 255 - 128)


def write_profiles():
    os.makedirs(ICC_DIR, exist_ok=True)
    for name, data in sorted(PROFILES.items()):
        with open(os.path.join(ICC_DIR, name + ".icc"), "wb") as fh:
            fh.write(data)


# ================================================================ expected values

# Inputs per channel count, as fractions; the expected sRGB comes from
# lcms (transicc), which Ghostscript and poppler use.
SAMPLES = {
    1: [(0,), (0.2,), (0.35,), (0.5,), (0.73,), (1,)],
    3: [(0, 0, 0), (1, 1, 1), (1, 0, 0), (0, 1, 0), (0, 0, 1), (0.5, 0.5, 0.5), (0.2, 0.4, 0.6),
        (0.9, 0.6, 0.3), (0.05, 0.1, 0.15), (0.33, 0.77, 0.12), (0.61, 0.07, 0.95)],
    4: [(0, 0, 0, 0), (1, 1, 1, 1), (0, 0, 0, 1), (1, 0, 0, 0), (0, 1, 0, 0), (0, 0, 1, 0), (0.2, 0.4, 0.6, 0.1),
        (0.5, 0.5, 0.5, 0.5), (0.07, 0.93, 0.41, 0.26), (0.8, 0.15, 0.05, 0.6)],
    5: [(0, 0, 0, 0, 0), (0, 0, 0, 0, 1), (1, 0, 0, 0, 0.5), (0.2, 0.2, 0.2, 0.2, 0.2), (0.6, 0.1, 0.3, 0.05, 0.9)],
}


def transicc(path, intent, inputs, n):
    """sRGB (0..255, clipped) for device inputs (fractions) through lcms:
    relative colorimetric with black point compensation, as poppler asks."""
    scale = 100.0 if n >= 4 else 255.0
    text = "".join(" ".join("%.6f" % (v * scale) for v in inp) + "\n" for inp in inputs)
    cmd = ["transicc", "-n", "-s", "-c0", "-t%d" % intent, "-i" + path, "-o*sRGB"]
    if intent != 3:
        cmd.insert(1, "-b")
    r = subprocess.run(cmd, input=text.encode(), capture_output=True)
    if r.returncode:
        raise SystemExit("transicc failed: %s" % r.stderr.decode(errors="replace"))
    out = []
    for line in r.stdout.decode().splitlines():
        vals = line.split()
        if len(vals) == 3:
            out.append(tuple(float(v) for v in vals))
    if len(out) != len(inputs):
        raise SystemExit("transicc: unexpected output for %s" % path)
    return out


def write_expected():
    lines = ["# sRGB (0-255) of sample inputs through the fixture profiles, computed",
             "# by Little CMS (transicc -b -s -c0, relative colorimetric with black",
             "# point compensation unless absolute). Written by make_icc_fixtures.py.",
             "# profile intent inputs... -> r g b"]
    for name in sorted(PROFILES):
        if name.startswith("broken"):
            continue
        path = os.path.join(ICC_DIR, name + ".icc")
        n = {b"GRAY": 1, b"RGB ": 3, b"CMYK": 4, b"5CLR": 5}[PROFILES[name][16:20]]
        intents = (0, 1, 2, 3)
        for intent in intents:
            for inp, rgb in zip(SAMPLES[n], transicc(path, intent, SAMPLES[n], n)):
                lines.append("%s %d %s -> %s" % (name, intent, " ".join("%g" % v for v in inp),
                                                 " ".join("%.3f" % v for v in rgb)))
    with open(os.path.join(ICC_DIR, "expected.txt"), "w") as fh:
        fh.write("\n".join(lines) + "\n")


# ================================================================ PDFs

def pdfw():
    sys.path.insert(0, RENDER_DIR)
    import pdfw as mod  # noqa: E402
    return mod


def icc_stream(doc, name, n=None, alt=None, extra=None):
    """An ICCBased colour space array for a profile, as an unfiltered stream."""
    data = PROFILES[name]
    d = {"N": n or {b"GRAY": 1, b"RGB ": 3, b"CMYK": 4, b"5CLR": 5}.get(data[16:20], 3) if len(data) >= 20 else n}
    if alt:
        d["Alternate"] = alt
    if extra:
        d.update(extra)
    return ["/ICCBased", doc.stream(data, d, compress=not name.startswith("broken"))]


RGB_SWATCHES = ["1 0 0", "0 1 0", "0 0 1", "1 1 0", "0.5 0.5 0.5", "0.2 0.4 0.6", "0.9 0.6 0.3", "0.05 0.1 0.15"]
CMYK_SWATCHES = ["0 0 0 0", "1 0 0 0", "0 1 0 0", "0 0 1 0", "0 0 0 1", "1 1 1 1", "0.2 0.4 0.6 0.1", "0.7 0.1 0.9 0.3"]
GRAY_SWATCHES = ["0", "0.15", "0.3", "0.45", "0.6", "0.75", "0.9", "1"]


def swatches(w, y, title, setter, values, x0=170, size=46, gap=8, stroke=None):
    out = [w.label(36, y + 16, title, 9)]
    for i, v in enumerate(values):
        x = x0 + i * (size + gap)
        out.append("q %s %sf Q\n" % (setter % v, w.rect(x, y, size, size)))
        if stroke:
            out.append("q 3 w %s %sS Q\n" % (stroke % v, w.rect(x + 6, y + 6, size - 12, size - 12)))
    return "".join(out)


def title(w, text):
    return w.label(36, 760, text, 13)


def image_samples(width, height, n, bpc, fn):
    """Packed samples of fn(x, y) -> n fractions."""
    top = (1 << bpc) - 1
    out = bytearray()
    for y in range(height):
        acc = 0
        bits = 0
        row = bytearray()
        for x in range(width):
            for v in fn(x / float(max(width - 1, 1)), y / float(max(height - 1, 1))):
                q = int(round(clamp01(v) * top))
                if bpc == 16:
                    row += struct.pack(">H", q)
                elif bpc == 8:
                    row.append(q)
                else:
                    acc = (acc << bpc) | q
                    bits += bpc
                    while bits >= 8:
                        bits -= 8
                        row.append((acc >> bits) & 255)
        if bits:
            row.append((acc << (8 - bits)) & 255)
        out += row
    return bytes(out)


def rgb_ramp(x, y):
    return (x, y, 1 - 0.6 * x)


def gray_ramp(x, y):
    return (x,)


def cmyk_ramp(x, y):
    return (x, y, 0.3 * (1 - x), 0.15 * y)


def image(doc, w, h, cs, n, bpc, fn, extra=None):
    d = {"Type": "/XObject", "Subtype": "/Image", "Width": w, "Height": h, "ColorSpace": cs, "BitsPerComponent": bpc}
    if extra:
        d.update(extra)
    return doc.stream(image_samples(w, h, n, bpc, fn), d)


def place(name, x, y, w, h):
    return "q %s 0 0 %s %s %s cm /%s Do Q\n" % (w, h, x, y, name)


def icc_pdf(path):
    w = pdfw()
    doc = w.Doc()

    cs = {}
    for name in ("rgb-wide", "rgb-p3-v4", "rgb-pro-table", "rgb-srgb-v4", "rgb-lut16-lab", "rgb-lut8-xyz",
                 "rgb-mab-lab-v4", "rgb-mab-xyz-v4", "gray-18", "gray-v4-para", "gray-para4-v4", "cmyk-lut16",
                 "cmyk-mab-v4"):
        n = {b"GRAY": 1, b"RGB ": 3, b"CMYK": 4}[PROFILES[name][16:20]]
        cs["P" + name.replace("-", "")] = icc_stream(doc, name, n, {1: "/DeviceGray", 3: "/DeviceRGB", 4: "/DeviceCMYK"}[n])
    res = {"ColorSpace": cs}

    # ---- page 1: vector colours
    c = [title(w, "icc 1: ICCBased fills and strokes through each profile")]
    y = 700
    c.append(swatches(w, y, "DeviceRGB", "%s rg", RGB_SWATCHES))
    rows = [("rgb-wide", "matrix/TRC, gamma 2.2"), ("rgb-p3-v4", "v4 matrix/TRC, para 3"),
            ("rgb-pro-table", "matrix/TRC, curve tables"), ("rgb-srgb-v4", "v4 sRGB (as DeviceRGB)"),
            ("rgb-lut16-lab", "lut16 RGB -> Lab"), ("rgb-lut8-xyz", "lut8 RGB -> XYZ"),
            ("rgb-mab-lab-v4", "v4 lutAtoB -> Lab"), ("rgb-mab-xyz-v4", "v4 lutAtoB, matrix")]
    for name, lab in rows:
        y -= 58
        key = "P" + name.replace("-", "")
        c.append(swatches(w, y, lab, "/" + key + " cs %s sc", RGB_SWATCHES, stroke="/" + key + " CS %s SC"))
    for name, lab in (("gray-18", "gray TRC, gamma 1.8"), ("gray-v4-para", "v4 gray, para 2"),
                      ("gray-para4-v4", "v4 gray, para 4")):
        y -= 58
        key = "P" + name.replace("-", "")
        c.append(swatches(w, y, lab, "/" + key + " cs %s scn", GRAY_SWATCHES))
    for name, lab in (("cmyk-lut16", "CMYK lut16"), ("cmyk-mab-v4", "v4 CMYK lutAtoB")):
        y -= 58
        key = "P" + name.replace("-", "")
        c.append(swatches(w, y, lab, "/" + key + " cs %s scn", CMYK_SWATCHES, stroke="/" + key + " CS %s SCN"))
    doc.page("".join(c), res)

    # ---- page 2: images
    xo = {}
    xo["Iwide8"] = image(doc, 128, 32, cs["Prgbwide"], 3, 8, rgb_ramp)
    xo["Ilut16"] = image(doc, 128, 32, cs["Prgblut16lab"], 3, 8, rgb_ramp)
    xo["Imab"] = image(doc, 128, 32, cs["Prgbmablabv4"], 3, 8, rgb_ramp)
    xo["Ip3_16"] = image(doc, 64, 16, cs["Prgbp3v4"], 3, 16, rgb_ramp)
    xo["Ipro4"] = image(doc, 64, 16, cs["Prgbprotable"], 3, 4, rgb_ramp)
    xo["Ig18"] = image(doc, 128, 16, cs["Pgray18"], 1, 8, gray_ramp)
    xo["Ig16"] = image(doc, 128, 16, cs["Pgray18"], 1, 16, gray_ramp)
    xo["Igpara"] = image(doc, 128, 16, cs["Pgrayv4para"], 1, 8, gray_ramp)
    xo["Icmyk"] = image(doc, 128, 32, cs["Pcmyklut16"], 4, 8, cmyk_ramp)
    xo["Icmyk16"] = image(doc, 64, 16, cs["Pcmykmabv4"], 4, 16, cmyk_ramp)
    xo["Idecode"] = image(doc, 128, 32, cs["Prgbwide"], 3, 8, rgb_ramp, {"Decode": [1, 0, 1, 0, 1, 0]})
    c = [title(w, "icc 2: images in ICCBased spaces (8, 16 and 4 bits, gray, RGB, CMYK)")]
    items = [("Iwide8", "RGB 8-bit, matrix/TRC"), ("Ilut16", "RGB 8-bit, lut16 -> Lab"), ("Imab", "RGB 8-bit, v4 lutAtoB"),
             ("Ip3_16", "RGB 16-bit, v4 matrix/TRC"), ("Ipro4", "RGB 4-bit, curve tables"),
             ("Idecode", "RGB 8-bit, /Decode [1 0 ...]"), ("Icmyk", "CMYK 8-bit, lut16"), ("Icmyk16", "CMYK 16-bit, v4 lutAtoB")]
    y = 690
    for i, (name, lab) in enumerate(items):
        x = 36 + (i % 2) * 280
        if i % 2 == 0 and i:
            y -= 110
        c.append(w.label(x, y + 76, lab, 9))
        c.append(place(name, x, y, 256, 64))
    y -= 90
    for i, (name, lab) in enumerate((("Ig18", "gray 8-bit, gamma 1.8"), ("Ig16", "gray 16-bit, gamma 1.8"),
                                     ("Igpara", "gray 8-bit, v4 para 2"))):
        c.append(w.label(36, y - i * 50 + 36, lab, 9))
        c.append(place(name, 200, y - i * 50, 256, 32))
    # Inline image with a named ICCBased space.
    data = image_samples(16, 4, 3, 8, rgb_ramp)
    c.append(w.label(36, 136, "inline image, named ICCBased space", 9))
    c.append("q 256 0 0 32 200 100 cm BI /W 16 /H 4 /CS /Prgbwide /BPC 8 /I true ID\n")
    c.append(data.decode("latin-1") + "\nEI Q\n")
    doc.page("".join(c), {"ColorSpace": cs, "XObject": xo})

    # ---- page 3: Indexed, Separation, DeviceN, shadings
    lookup = b"".join(bytes(int(round(v * 255)) for v in map(float, sw.split())) for sw in RGB_SWATCHES)
    cs3 = dict(cs)
    cs3["Idx"] = ["/Indexed", cs["Prgbwide"], 7, lookup]
    cs3["Sep"] = ["/Separation", "/Spot", cs["Prgbwide"],
                  {"FunctionType": 2, "Domain": [0, 1], "C0": [1, 1, 1], "C1": [0.1, 0.5, 0.3], "N": 1}]
    tint = doc.stream("{}", {"FunctionType": 4, "Domain": [0, 1] * 4, "Range": [0, 1] * 4}, compress=False)
    cs3["DevN"] = ["/DeviceN", ["/Cyan", "/Magenta", "/Yellow", "/Black"], cs["Pcmyklut16"], tint]
    xo3 = {"Iidx": image(doc, 8, 1, cs3["Idx"], 1, 8, lambda x, y: (x * 7 / 255.0,))}
    shd = {
        "Ax": {"ShadingType": 2, "ColorSpace": cs["Prgbwide"], "Coords": [36, 0, 300, 0],
               "Function": {"FunctionType": 2, "Domain": [0, 1], "C0": [1, 0, 0], "C1": [0, 0.3, 1], "N": 1}},
        "Rad": {"ShadingType": 3, "ColorSpace": cs["Pcmyklut16"], "Coords": [450, 330, 0, 450, 330, 70],
                "Function": {"FunctionType": 2, "Domain": [0, 1], "C0": [0, 0, 0, 0], "C1": [0.9, 0.2, 0, 0.1], "N": 1},
                "Extend": [False, True]},
        "Fn": {"ShadingType": 1, "ColorSpace": cs["Prgbmablabv4"], "Domain": [0, 1, 0, 1],
               "Matrix": [264, 0, 0, 60, 36, 160],
               "Function": doc.stream("{ 2 copy mul 3 1 roll }", {"FunctionType": 4, "Domain": [0, 1, 0, 1],
                                                                 "Range": [0, 1, 0, 1, 0, 1]}, compress=False)},
    }
    c = [title(w, "icc 3: Indexed, Separation and DeviceN over ICCBased; shadings")]
    c.append(swatches(w, 690, "Indexed over ICCBased", "/Idx cs %s sc", [str(i) for i in range(8)]))
    c.append(swatches(w, 630, "Separation, ICC alternate", "/Sep cs %s scn", ["0", "0.15", "0.3", "0.45", "0.6", "0.75", "0.9", "1"]))
    c.append(swatches(w, 570, "DeviceN, ICC CMYK alternate", "/DevN cs %s scn", CMYK_SWATCHES))
    c.append(w.label(36, 536, "Indexed image", 9))
    c.append(place("Iidx", 170, 500, 424, 30))
    c.append(w.label(36, 470, "axial shading, ICCBased RGB", 9))
    c.append("q %sW n /Ax sh Q\n" % w.rect(36, 400, 264, 60))
    c.append(w.label(330, 470, "radial shading, ICCBased CMYK", 9))
    c.append("q %sW n /Rad sh Q\n" % w.rect(330, 260, 240, 200))
    c.append(w.label(36, 230, "function shading, v4 lutAtoB", 9))
    c.append("q %sW n /Fn sh Q\n" % w.rect(36, 160, 264, 60))
    c.append(w.label(36, 130, "shading pattern fill", 9))
    pat = {"P0": {"PatternType": 2, "Shading": shd["Ax"], "Matrix": [1, 0, 0, 1, 0, -340]}}
    c.append("q /Pattern cs /P0 scn %sf Q\n" % w.rect(36, 60, 264, 60))
    doc.page("".join(c), {"ColorSpace": cs3, "XObject": xo3, "Shading": shd, "Pattern": pat})

    # ---- page 4: rendering intents
    gsd = {"GP": {"RI": "/Perceptual"}, "GR": {"RI": "/RelativeColorimetric"}, "GS": {"RI": "/Saturation"},
           "GA": {"RI": "/AbsoluteColorimetric"}}
    xo4 = {}
    for ri in ("Perceptual", "RelativeColorimetric", "Saturation", "AbsoluteColorimetric"):
        xo4["I" + ri] = image(doc, 128, 16, cs["Pcmyklut16"], 4, 8, cmyk_ramp, {"Intent": "/" + ri})
    c = [title(w, "icc 4: rendering intents (ri, ExtGState /RI, image /Intent)")]
    y = 700
    for ri in ("Perceptual", "RelativeColorimetric", "Saturation", "AbsoluteColorimetric"):
        c.append(swatches(w, y, "CMYK lut16, %s ri" % ri, "/" + ri + " ri /Pcmyklut16 cs %s scn", CMYK_SWATCHES))
        y -= 58
    for key, ri in (("GP", "Perceptual"), ("GR", "RelativeColorimetric")):
        c.append(swatches(w, y, "lutAtoB, /RI %s" % ri, "/" + key + " gs /Prgbmablabv4 cs %s sc", RGB_SWATCHES))
        y -= 58
    c.append(swatches(w, y, "CMYK v4, /RI Perceptual", "/GP gs /Pcmykmabv4 cs %s scn", CMYK_SWATCHES))
    y -= 58
    c.append(swatches(w, y, "DeviceRGB, /RI Perceptual", "/GP gs %s rg", RGB_SWATCHES))
    y -= 40
    for ri in ("Perceptual", "RelativeColorimetric", "Saturation", "AbsoluteColorimetric"):
        c.append(w.label(36, y + 4, "image /Intent /" + ri, 9))
        c.append(place("I" + ri, 220, y, 340, 18))
        y -= 26
    doc.page("".join(c), {"ColorSpace": cs, "ExtGState": gsd, "XObject": xo4})

    # ---- page 5: unusable profiles fall back
    cs5 = {
        "Btrunc": icc_stream(doc, "broken-truncated", 3, "/DeviceRGB"),
        "Bmagic": icc_stream(doc, "broken-magic", 3),
        "Boffset": icc_stream(doc, "broken-offset", 3, ["/CalRGB", {"WhitePoint": [0.9505, 1, 1.089], "Gamma": [1.8, 1.8, 1.8]}]),
        "Bcount": icc_stream(doc, "broken-count", 3, "/DeviceRGB"),
        "Bgrid": icc_stream(doc, "broken-grid", 3, "/DeviceRGB"),
        "Bn4": icc_stream(doc, "rgb-wide", 4, "/DeviceCMYK"),
        "Bgray": icc_stream(doc, "rgb-wide", 1),
    }
    c = [title(w, "icc 5: unusable profiles fall back to /Alternate or the device space")]
    y = 690
    for key, lab, vals in (("Btrunc", "truncated, /Alternate RGB", RGB_SWATCHES),
                           ("Bmagic", "bad signature, no /Alternate", RGB_SWATCHES),
                           ("Boffset", "tag beyond the end, /Alternate CalRGB", RGB_SWATCHES),
                           ("Bcount", "huge tag count", RGB_SWATCHES),
                           ("Bgrid", "lut16 grid past the data", RGB_SWATCHES),
                           ("Bn4", "/N 4 with an RGB profile", CMYK_SWATCHES),
                           ("Bgray", "/N 1 with an RGB profile", GRAY_SWATCHES)):
        c.append(swatches(w, y, lab, "/" + key + " cs %s scn", vals))
        y -= 58
    doc.page("".join(c), {"ColorSpace": cs5})

    # ---- page 6: JPEG
    jpeg_dir = os.path.join(ROOT, "tests", "fixtures", "images", "jpeg")
    with open(os.path.join(jpeg_dir, "cj_rgb.jpg"), "rb") as fh:
        jpg = fh.read()
    app2 = b"ICC_PROFILE\0" + bytes([1, 1]) + PROFILES["rgb-pro-table"]
    jpg_icc = jpg[:2] + b"\xff\xe2" + struct.pack(">H", len(app2) + 2) + app2 + jpg[2:]
    with open(os.path.join(jpeg_dir, "im_cmyk.jpg"), "rb") as fh:
        cmyk_jpg = fh.read()
    jd = {"Type": "/XObject", "Subtype": "/Image", "Width": 30, "Height": 22, "BitsPerComponent": 8, "Filter": "/DCTDecode"}
    xo6 = {
        "Jplain": doc.stream(jpg, dict(jd, ColorSpace="/DeviceRGB")),
        "Japp2": doc.stream(jpg_icc, dict(jd, ColorSpace="/DeviceRGB")),
        "Jicc": doc.stream(jpg_icc, dict(jd, ColorSpace=cs["Prgbwide"])),
        "Jcmyk": doc.stream(cmyk_jpg, {"Type": "/XObject", "Subtype": "/Image", "Width": 60, "Height": 30,
                                       "BitsPerComponent": 8, "Filter": "/DCTDecode", "ColorSpace": cs["Pcmyklut16"],
                                       "Decode": [1, 0, 1, 0, 1, 0, 1, 0]}),
    }
    c = [title(w, "icc 6: JPEG images: an APP2 profile is ignored, /ColorSpace wins")]
    for i, (name, lab) in enumerate((("Jplain", "DeviceRGB"), ("Japp2", "DeviceRGB, APP2 profile in the JPEG"),
                                     ("Jicc", "ICCBased RGB, APP2 profile in the JPEG"),
                                     ("Jcmyk", "Adobe CMYK JPEG, ICCBased CMYK"))):
        y = 600 - i * 150
        c.append(w.label(36, y + 128, lab, 9))
        c.append(place(name, 36, y, 240, 120 if name != "Jcmyk" else 120))
    doc.page("".join(c), {"XObject": xo6})

    # ---- page 7: more than four channels
    p5 = icc_stream(doc, "5clr-lut16", 5)
    tint5 = doc.stream("{}", {"FunctionType": 4, "Domain": [0, 1] * 5, "Range": [0, 1] * 5}, compress=False)
    cs7 = {"Five": p5, "DevN5": ["/DeviceN", ["/Cyan", "/Magenta", "/Yellow", "/Black", "/Orange"], p5, tint5]}
    vals = ["0 0 0 0 0", "0 0 0 0 1", "1 0 0 0 0.5", "0.2 0.2 0.2 0.2 0.2", "0.6 0.1 0.3 0.05 0.9", "0 1 0 0 0.5",
            "0 0 1 0 1", "0.3 0.3 0 0.2 0.4"]
    c = [title(w, "icc 7: a five-channel profile (Ghostscript and poppler don't support it)")]
    c.append(swatches(w, 690, "ICCBased /N 5", "/Five cs %s scn", vals))
    c.append(swatches(w, 630, "DeviceN, 5-channel ICC alternate", "/DevN5 cs %s scn", vals))
    doc.page("".join(c), {"ColorSpace": cs7})
    doc.write(path)


def defaults_pdf(path):
    w = pdfw()
    doc = w.Doc()
    dcs = {"DefaultRGB": icc_stream(doc, "rgb-wide", 3), "DefaultGray": icc_stream(doc, "gray-18", 1),
           "DefaultCMYK": icc_stream(doc, "cmyk-lut16", 4)}
    dcs["Idx"] = ["/Indexed", "/DeviceRGB", 7, b"".join(bytes(int(round(v * 255)) for v in map(float, sw.split()))
                                                       for sw in RGB_SWATCHES)]
    dcs["Sep"] = ["/Separation", "/Spot", "/DeviceCMYK",
                  {"FunctionType": 2, "Domain": [0, 1], "C0": [0, 0, 0, 0], "C1": [0.8, 0.1, 0.6, 0.1], "N": 1}]
    xo = {
        "Irgb": image(doc, 128, 32, "/DeviceRGB", 3, 8, rgb_ramp),
        "Icmyk": image(doc, 128, 32, "/DeviceCMYK", 4, 8, cmyk_ramp),
        "Igray": image(doc, 128, 16, "/DeviceGray", 1, 8, gray_ramp),
    }
    # A form with resources of its own (no Default*: device colours stay
    # device colours) and one without (the page's apply).
    own = doc.stream(swatches(w, 0, "form, own resources", "%s rg", RGB_SWATCHES, x0=134),
                     {"Type": "/XObject", "Subtype": "/Form", "BBox": [0, 0, 612, 60], "Resources": {}})
    inherit = doc.stream(swatches(w, 0, "form, page resources", "%s rg", RGB_SWATCHES, x0=134),
                         {"Type": "/XObject", "Subtype": "/Form", "BBox": [0, 0, 612, 60]})
    xo["Fown"] = own
    xo["Finh"] = inherit
    shd = {"Ax": {"ShadingType": 2, "ColorSpace": "/DeviceRGB", "Coords": [170, 0, 600, 0],
                  "Function": {"FunctionType": 2, "Domain": [0, 1], "C0": [0.9, 0.1, 0.1], "C1": [0.1, 0.2, 0.9], "N": 1}}}
    c = [title(w, "icc-defaults 1: DefaultRGB, DefaultGray and DefaultCMYK resources")]
    y = 690
    for setter, lab, vals in (("%s rg", "rg", RGB_SWATCHES), ("/DeviceRGB cs %s sc", "/DeviceRGB cs", RGB_SWATCHES),
                              ("%s g", "g", GRAY_SWATCHES), ("%s k", "k", CMYK_SWATCHES),
                              ("/DeviceCMYK cs %s sc", "/DeviceCMYK cs", CMYK_SWATCHES),
                              ("/Idx cs %s sc", "Indexed, base DeviceRGB", [str(i) for i in range(8)]),
                              ("/Sep cs %s scn", "Separation, DeviceCMYK alternate", GRAY_SWATCHES)):
        c.append(swatches(w, y, lab, setter, vals, stroke=None))
        y -= 58
    c.append("q 1 0 0 1 36 %d cm /Fown Do Q\n" % y)
    y -= 58
    c.append("q 1 0 0 1 36 %d cm /Finh Do Q\n" % y)
    y -= 50
    c.append(w.label(36, y + 12, "DeviceRGB shading", 9))
    c.append("q %sW n /Ax sh Q\n" % w.rect(170, y, 430, 30))
    y -= 50
    for name, lab in (("Irgb", "DeviceRGB image"), ("Icmyk", "DeviceCMYK image"), ("Igray", "DeviceGray image")):
        c.append(w.label(36, y + 12, lab, 9))
        c.append(place(name, 170, y, 256, 32))
        y -= 40
    data = image_samples(16, 4, 3, 8, rgb_ramp)
    c.append(w.label(36, y + 12, "inline image /CS /RGB", 9))
    c.append("q 256 0 0 32 170 %d cm BI /W 16 /H 4 /CS /RGB /BPC 8 ID\n" % y)
    c.append(data.decode("latin-1") + "\nEI Q\n")
    doc.page("".join(c), {"ColorSpace": dcs, "XObject": xo, "Shading": shd})

    # Page 2: defaults that don't apply.
    bad = {"DefaultRGB": icc_stream(doc, "gray-18", 1), "DefaultCMYK": "/DeviceCMYK",
           "DefaultGray": ["/CalGray", {"WhitePoint": [0.9505, 1, 1.089], "Gamma": 2.2}]}
    c = [title(w, "icc-defaults 2: a 1-component DefaultRGB is ignored; CalGray DefaultGray")]
    y = 690
    for setter, lab, vals in (("%s rg", "rg", RGB_SWATCHES), ("%s k", "k", CMYK_SWATCHES), ("%s g", "g", GRAY_SWATCHES)):
        c.append(swatches(w, y, lab, setter, vals))
        y -= 58
    doc.page("".join(c), {"ColorSpace": bad})
    doc.write(path)


def intent_pdf(path):
    w = pdfw()
    doc = w.Doc()
    oi = doc.stream(PROFILES["cmyk-lut16"], {"N": 4}, compress=False)
    doc.catalog["OutputIntents"] = [{"Type": "/OutputIntent", "S": "/GTS_PDFX", "OutputConditionIdentifier": "(Custom)",
                                     "Info": "(pdftools synthetic CMYK printer)", "DestOutputProfile": oi}]
    black = "0 0 0 1 k"

    def lab(x, y, text, size=9):
        return w.label(x, y, text, size, colour=black)
    xo = {"Icmyk": image(doc, 128, 32, "/DeviceCMYK", 4, 8, cmyk_ramp),
          "Icmyk16": image(doc, 64, 16, "/DeviceCMYK", 4, 16, cmyk_ramp)}
    shd = {"Ax": {"ShadingType": 2, "ColorSpace": "/DeviceCMYK", "Coords": [170, 0, 600, 0],
                  "Function": {"FunctionType": 2, "Domain": [0, 1], "C0": [0, 0, 0, 0], "C1": [1, 0.5, 0, 0.2], "N": 1}}}
    cs = {"Sep": ["/Separation", "/Spot", "/DeviceCMYK",
                  {"FunctionType": 2, "Domain": [0, 1], "C0": [0, 0, 0, 0], "C1": [0.8, 0.1, 0.6, 0.1], "N": 1}]}
    c = [w.label(36, 760, "icc-intent 1: DeviceCMYK through a PDF/X output intent", 13, colour=black)]
    y = 690

    def row(y, text, setter, vals):
        out = [lab(36, y + 16, text)]
        for i, v in enumerate(vals):
            out.append("q %s %sf Q\n" % (setter % v, w.rect(170 + i * 54, y, 46, 46)))
        return "".join(out)
    c.append(row(y, "k", "%s k", CMYK_SWATCHES))
    y -= 58
    c.append(row(y, "/DeviceCMYK cs", "/DeviceCMYK cs %s sc", CMYK_SWATCHES))
    y -= 58
    c.append(row(y, "k, ri Perceptual", "/Perceptual ri %s k", CMYK_SWATCHES))
    y -= 58
    c.append(row(y, "k, ri Saturation", "/Saturation ri %s k", CMYK_SWATCHES))
    y -= 58
    c.append(row(y, "Separation, CMYK alt", "/Sep cs %s scn", GRAY_SWATCHES))
    y -= 50
    c.append(lab(36, y + 12, "DeviceCMYK shading"))
    c.append("q %sW n /Ax sh Q\n" % w.rect(170, y, 430, 30))
    y -= 50
    for name, text in (("Icmyk", "DeviceCMYK image"), ("Icmyk16", "DeviceCMYK image, 16-bit")):
        c.append(lab(36, y + 12, text))
        c.append(place(name, 170, y, 256, 32))
        y -= 40
    doc.page("".join(c), {"XObject": xo, "Shading": shd, "ColorSpace": cs})
    doc.write(path)


def main():
    build_profiles()
    write_profiles()
    if "--profiles-only" in sys.argv:
        return
    write_expected()
    icc_pdf(os.path.join(RENDER_DIR, "icc.pdf"))
    defaults_pdf(os.path.join(RENDER_DIR, "icc-defaults.pdf"))
    intent_pdf(os.path.join(RENDER_DIR, "icc-intent.pdf"))


if __name__ == "__main__":
    main()
