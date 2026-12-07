#!/usr/bin/env python3
"""Generate the text and font render fixtures: text.pdf, fonts.pdf, report.pdf.

text.pdf
  1  the standard 14 fonts, not embedded (Helvetica, Helvetica-Bold,
     Helvetica-Oblique, Times-Roman with WinAnsi + /Differences,
     Times-Italic with its built-in StandardEncoding, Times-Bold with
     /Differences on no base, Courier, Courier-BoldOblique, Symbol,
     ZapfDingbats) and a non-embedded TrueType /Arial,Bold with /Widths and
     a descriptor; WinAnsi codes above 127 included
  2  text state: Tc, Tw, Tz, TL with T*, ' and ", Ts, TJ kerning numbers,
     Tc/Tw/Tz combined, TJ under Tz, against grey baseline guides
  3  every text render mode Tr 0-7; the clip modes (4-7) are followed by a
     striped rectangle and a stroke that must only show inside the glyphs
     (mode 7 accumulates two Tj calls), and text after Q is unclipped
  4  text matrices and sizes: rotated (Tm, then Td along the rotated axes),
     90 degrees, skewed, sheared, mirrored, CTM-rotated, 1 Tf scaled by Tm,
     anisotropic Tm, a negative font size, 4 to 160 point text
  Pages 2-4 use embedded subsets of Liberation Sans (TrueType, no hinting),
  so both reference renderers draw the same glyph shapes there.

fonts.pdf (every block has a label drawn as paths, which shows even when the
font under test fails)
  1  Type 1 (FontFile, binary eexec, Length1/2/3, WinAnsi, accented letters
     as seac composites); Type 1 with a custom built-in encoding (symbolic,
     no /Encoding) and the same font with /Differences; Type1C (FontFile3
     /Type1C subset keeping the original hints and subroutines); OpenType
     CFF (FontFile3 /OpenType) as a simple /Type1 font; Type 1 with a
     hexadecimal eexec section
  2  TrueType: non-symbolic with a (3,1) cmap, WinAnsi and hinting; symbolic
     with only a (3,0) cmap at 0xF0xx that maps the codes to other letters;
     symbolic with only a (1,0) cmap, likewise; non-symbolic with
     /Differences (incl. /uni20AC) resolved through the (3,1) cmap;
     CIDFontType2 with Identity-H and /CIDToGIDMap /Identity
  3  CIDFontType2 with a /CIDToGIDMap stream (CIDs are Unicode values, no
     cmap table); CID-keyed CFF (FontFile3 /CIDFontType0C) with two FDs whose
     local subroutines share numbers, Identity-H; a Type0 font with an
     embedded CMap mixing 1-byte and 2-byte codes (Tw widens only the 1-byte
     space); vertical writing with Identity-V at two sizes and with +-Tc
  4  Type 3 fonts: d0 glyphs with their own colours and an image, d1 glyphs
     with a path and an inline stencil mask in the current fill colour, at
     several sizes and colours, and one with a skewed /FontMatrix; the
     OpenType CFF program used as a CIDFontType0 (CID = glyph id)

report.pdf
  Two pages of a text-heavy report (headings, justified paragraphs, a table
  with rules, a code listing, footers) written as a PostScript program and
  converted by Ghostscript's pdfwrite, so it looks like real-world output
  (Type1C subsets, compressed streams, object streams). The PostScript
  defines its own Type 1 fonts converted from the Foxit fonts, so no
  Ghostscript font ends up in the file.

Fonts come from src/server/assets/pdfjs/standard_fonts: the Foxit fonts
(BSD licence, bare CFF) for every converted format, and Liberation Sans 1.x
(GPLv2 with the font embedding exception) only as unaltered TrueType subsets.

Needs a Python with fontTools (e.g. python3 -m venv /tmp/venv &&
/tmp/venv/bin/pip install fonttools), and Ghostscript for report.pdf:

  /tmp/venv/bin/python tests/fixtures/render/make_fonts.py
"""
import io
import math
import os
import struct
import subprocess
import sys
import tempfile

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import pdfw  # noqa: E402
from pdfw import Doc, label, num, pdf_string, rect  # noqa: E402

from fontTools import subset as ftsubset  # noqa: E402
from fontTools.agl import AGL2UV, UV2AGL  # noqa: E402
from fontTools.encodings.StandardEncoding import StandardEncoding  # noqa: E402
from fontTools.cffLib import (CFFFontSet, CharStrings, FDArrayIndex, FDSelect, FontDict, GlobalSubrsIndex,  # noqa: E402
                              PrivateDict, SubrsIndex, TopDict, TopDictIndex)
from fontTools.fontBuilder import FontBuilder  # noqa: E402
from fontTools.misc import eexec  # noqa: E402
from fontTools.misc.psCharStrings import T2CharString  # noqa: E402
from fontTools.pens.boundsPen import BoundsPen  # noqa: E402
from fontTools.pens.recordingPen import RecordingPen  # noqa: E402
from fontTools.pens.t2CharStringPen import T2CharStringPen  # noqa: E402
from fontTools.ttLib import TTFont, newTable  # noqa: E402
from fontTools.ttLib.tables._c_m_a_p import CmapSubtable  # noqa: E402

FONT_DIR = pdfw.FONT_DIR
FIXED_TIME = 3786825600  # 2024-01-01 in the 1904-based seconds of the head table


# ----------------------------------------------------------- font sources

_cff_cache = {}


def foxit(name):
    """The top dict of a Foxit font (bare CFF), e.g. foxit("FoxitSerif")."""
    if name not in _cff_cache:
        cff = CFFFontSet()
        with open(os.path.join(FONT_DIR, name + ".pfb"), "rb") as fh:
            cff.decompile(io.BytesIO(fh.read()), None)
        _cff_cache[name] = cff
    cff = _cff_cache[name]
    return cff[cff.fontNames[0]]


def cff_glyph(top, gname):
    """(advance width, RecordingPen value, bounds) of a CFF glyph."""
    cs = top.CharStrings[gname]
    pen = RecordingPen()
    cs.draw(pen)
    bp = BoundsPen(None)
    pen.replay(bp)
    return cs.width, pen.value, bp.bounds


def glyph_name(ch):
    name = UV2AGL.get(ord(ch))
    if name is None:
        name = "uni%04X" % ord(ch)
    return name


def winansi(text):
    return text.encode("cp1252")


def winansi_names(text):
    """Glyph names for the WinAnsi codes of text, in order."""
    return [glyph_name(bytes([b]).decode("cp1252")) for b in winansi(text)]


def unique(seq):
    out = []
    for x in seq:
        if x not in out:
            out.append(x)
    return out


def tag(n):
    """A deterministic six-letter subset tag."""
    s = ""
    for _ in range(6):
        s = chr(65 + n % 26) + s
        n //= 26
    return "PT" + s[2:]


# ------------------------------------------------------------ Type 1

def t1_num(v):
    v = int(round(v))
    if -107 <= v <= 107:
        return bytes([v + 139])
    if 108 <= v <= 1131:
        v -= 108
        return bytes([(v >> 8) + 247, v & 255])
    if -1131 <= v <= -108:
        v = -v - 108
        return bytes([(v >> 8) + 251, v & 255])
    return b"\xff" + struct.pack(">i", v)


def t1_charstring(width, rec):
    """A Type 1 charstring (unencrypted) from recorded outlines, no hints."""
    out = bytearray(t1_num(0) + t1_num(width) + b"\x0d")  # 0 width hsbw
    cx = cy = 0
    for op, args in rec:
        pts = [(int(round(x)), int(round(y))) for x, y in args]
        if op == "moveTo":
            x, y = pts[0]
            out += t1_num(x - cx) + t1_num(y - cy) + b"\x15"  # rmoveto
            cx, cy = x, y
        elif op == "lineTo":
            x, y = pts[0]
            out += t1_num(x - cx) + t1_num(y - cy) + b"\x05"  # rlineto
            cx, cy = x, y
        elif op == "curveTo":
            for x, y in pts:
                out += t1_num(x - cx) + t1_num(y - cy)
                cx, cy = x, y
            out += b"\x08"  # rrcurveto
        elif op in ("closePath", "endPath"):
            out += b"\x09"  # closepath (the current point stays put)
        else:
            raise ValueError("unexpected outline operator " + op)
    out += b"\x0e"  # endchar
    return bytes(out)


T1_SUBRS = [  # the standard flex / hint replacement subroutines 0-3
    bytes([142, 139, 12, 16, 12, 17, 12, 17, 12, 33, 11]),
    bytes([139, 140, 12, 16, 11]),
    bytes([139, 141, 12, 16, 11]),
    bytes([11]),
]


def charstring_encrypt(data):
    return eexec.encrypt(b"\x00\x00\x00\x00" + data, 4330)[0]


def contours(rec):
    out = []
    for op, args in rec:
        if op == "moveTo":
            out.append([])
        if args:
            out[-1].append((op, tuple((int(round(x)), int(round(y))) for x, y in args)))
    return out


def seac_offset(top, comp, base, accent):
    """(adx, ady) when glyph comp is drawn as base plus a shifted accent.

    The composite's last contours must be the accent's, all moved by the
    same offset (within a unit of rounding); the base contours may differ
    a little (hinted rounding in the original), which seac smooths over.
    """
    cc = contours(cff_glyph(top, comp)[1])
    bc = contours(cff_glyph(top, base)[1])
    ac = contours(cff_glyph(top, accent)[1])
    if not ac or len(cc) != len(bc) + len(ac):
        return None
    tail = cc[-len(ac):]
    dx = tail[0][0][1][0][0] - ac[0][0][1][0][0]
    dy = tail[0][0][1][0][1] - ac[0][0][1][0][1]
    for c, a in zip(tail, ac):
        if len(c) != len(a):
            return None
        for (op1, p1), (op2, p2) in zip(c, a):
            if op1 != op2 or any(abs(x1 - x2 - dx) > 1 or abs(y1 - y2 - dy) > 1 for (x1, y1), (x2, y2) in zip(p1, p2)):
                return None
    return dx, dy


SEAC = {"eacute": ("e", "acute"), "idieresis": ("dotlessi", "dieresis"), "odieresis": ("o", "dieresis"),
        "Aring": ("A", "ring"), "aacute": ("a", "acute"), "udieresis": ("u", "dieresis")}


def type1_program(top, glyphs, encoding, font_name, hex_eexec=False, info=None, seac=()):
    """A Type 1 font program converted from a CFF font.

    glyphs: glyph names to include; encoding: {code: glyph name} (the
    font's built-in encoding) or "StandardEncoding"; seac: glyph names to
    write as seac composites when the outlines allow it. Returns (data,
    length1, length2, length3).
    """
    info = info or {}
    composites = {}
    for g in seac:
        if g in glyphs and g in SEAC:
            off = seac_offset(top, g, *SEAC[g])
            if off:
                composites[g] = off
    glyphs = unique([".notdef"] + list(glyphs) + [p for g in composites for p in SEAC[g]])
    priv = top.Private
    bbox = " ".join(num(v) for v in top.FontBBox)
    fixed = "true" if info.get("fixed") else "false"
    lines = [
        "%%!PS-AdobeFont-1.0: %s 001.001" % font_name,
        "%%%%Title: %s" % font_name,
        "%% Converted from the Foxit fonts of PDFium (BSD licence).",
        "11 dict begin",
        "/FontInfo 9 dict dup begin",
        "/version (001.001) readonly def",
        "/Notice (Converted from the Foxit fonts, BSD licence) readonly def",
        "/FullName (%s) readonly def" % font_name,
        "/FamilyName (%s) readonly def" % info.get("family", font_name),
        "/Weight (%s) readonly def" % getattr(top, "Weight", "Regular"),
        "/ItalicAngle %s def" % num(getattr(top, "ItalicAngle", 0)),
        "/isFixedPitch %s def" % fixed,
        "/UnderlinePosition -100 def",
        "/UnderlineThickness 50 def",
        "end readonly def",
        "/FontName /%s def" % font_name,
    ]
    if encoding == "StandardEncoding":
        lines.append("/Encoding StandardEncoding def")
    else:
        lines.append("/Encoding 256 array")
        lines.append("0 1 255 {1 index exch /.notdef put} for")
        for code in sorted(encoding):
            lines.append("dup %d /%s put" % (code, encoding[code]))
        lines.append("readonly def")
    lines += [
        "/PaintType 0 def",
        "/FontType 1 def",
        "/FontMatrix [0.001 0 0 0.001 0 0] readonly def",
        "/FontBBox {%s} readonly def" % bbox,
        "currentdict end",
        "currentfile eexec",
    ]
    clear = ("\n".join(lines) + "\n").encode("latin-1")

    def arr(key):
        v = getattr(priv, key, None)
        if v is None:
            return None
        if not isinstance(v, (list, tuple)):
            v = [v]
        return "/%s [%s] def" % (key, " ".join(num(x) for x in v))

    p = [b"dup /Private 12 dict dup begin",
         b"/RD{string currentfile exch readstring pop}executeonly def",
         b"/ND{noaccess def}executeonly def",
         b"/NP{noaccess put}executeonly def"]
    for key in ("BlueValues", "OtherBlues", "StdHW", "StdVW", "StemSnapH", "StemSnapV"):
        a = arr(key)
        if a:
            p.append(a.encode())
    p.append(b"/BlueScale %s def" % num(getattr(priv, "BlueScale", 0.039625)).encode())
    if getattr(priv, "ForceBold", 0):
        p.append(b"/ForceBold true def")
    p += [b"/MinFeature{16 16}def", b"/password 5839 def", b"/Subrs %d array" % len(T1_SUBRS)]
    for i, s in enumerate(T1_SUBRS):
        enc = charstring_encrypt(s)
        p.append(b"dup %d %d RD " % (i, len(enc)) + enc + b" NP")
    p.append(b"ND")
    p.append(b"2 index /CharStrings %d dict dup begin" % len(glyphs))
    for g in glyphs:
        width, rec, _ = cff_glyph(top, g)
        if g in composites:
            base, accent = SEAC[g]
            adx, ady = composites[g]
            cs = (t1_num(0) + t1_num(width) + b"\x0d" + t1_num(0) + t1_num(adx) + t1_num(ady)
                  + t1_num(StandardEncoding.index(base)) + t1_num(StandardEncoding.index(accent)) + b"\x0c\x06")
        else:
            cs = t1_charstring(width, rec)
        enc = charstring_encrypt(cs)
        p.append(b"/%s %d RD " % (g.encode(), len(enc)) + enc + b" ND")
    p += [b"end", b"end", b"readonly put", b"noaccess put", b"dup/FontName get exch definefont pop",
          b"mark currentfile closefile", b""]
    private = b"\n".join(p)
    # Four leading bytes are thrown away by the decryption; pick ones whose
    # cipher text is not all hex digits, so readers see binary eexec.
    for seed in range(256):
        cipher = eexec.encrypt(bytes([seed, 0x5A, 0xA5, seed]) + private, 55665)[0]
        if hex_eexec or any(chr(c) not in "0123456789abcdefABCDEF" for c in cipher[:4]):
            break
    if hex_eexec:
        h = cipher.hex()
        cipher = ("\n".join(h[i:i + 64] for i in range(0, len(h), 64)) + "\n").encode()
    trailer = ("0" * 64 + "\n") * 8 + "cleartomark\n"
    trailer = trailer.encode()
    type1_program.composites = sorted(composites)
    return clear + cipher + trailer, len(clear), len(cipher), len(trailer)


# ------------------------------------------------------------ CFF / OpenType

def foxit_otf(name, ps_name):
    """The whole Foxit font wrapped as an OpenType CFF font (TTFont)."""
    top = foxit(name)
    order = list(top.charset)
    fb = FontBuilder(1000, isTTF=False)
    fb.setupGlyphOrder(order)
    fb.setupCharacterMap({AGL2UV[g]: g for g in order if g in AGL2UV and isinstance(AGL2UV[g], int)})
    metrics = {}
    for g in order:
        width, _, bounds = cff_glyph(top, g)
        metrics[g] = (int(round(width)), int(bounds[0]) if bounds else 0)
    fb.setupHorizontalMetrics(metrics)
    bbox = top.FontBBox
    fb.setupHorizontalHeader(ascent=int(bbox[3]), descent=int(bbox[1]))
    fb.setupNameTable({"familyName": ps_name, "styleName": "Regular", "psName": ps_name})
    fb.setupOS2(sTypoAscender=int(bbox[3]), sTypoDescender=int(bbox[1]), usWinAscent=int(bbox[3]),
                usWinDescent=-int(bbox[1]))
    fb.setupPost()
    fb.setupHead(unitsPerEm=1000, created=FIXED_TIME, modified=FIXED_TIME)
    fb.font.recalcTimestamp = False
    fb.font.sfntVersion = "OTTO"
    # A fresh copy of the CFF data, renamed, so the cached font stays intact.
    copy = CFFFontSet()
    with open(os.path.join(FONT_DIR, name + ".pfb"), "rb") as fh:
        copy.decompile(io.BytesIO(fh.read()), None)
    copy.fontNames = [ps_name]
    table = newTable("CFF ")
    table.cff = copy
    copy.otFont = fb.font
    fb.font["CFF "] = table
    fb.setupMaxp()
    out = io.BytesIO()
    fb.font.save(out)
    out.seek(0)
    return TTFont(out, recalcTimestamp=False)


def subset_font(font, glyphs=None, unicodes=None, hinting=True, keep_cmap=True):
    opts = ftsubset.Options()
    opts.hinting = hinting
    opts.desubroutinize = False
    opts.notdef_outline = True
    opts.glyph_names = True
    opts.layout_features = []
    opts.name_IDs = [0, 1, 2, 3, 4, 5, 6]
    opts.drop_tables += ["GSUB", "GPOS", "GDEF", "kern", "FFTM", "gasp", "DSIG"]
    opts.recalc_timestamp = False
    s = ftsubset.Subsetter(opts)
    s.populate(glyphs=glyphs or [], unicodes=unicodes or [])
    s.subset(font)
    if not keep_cmap and "cmap" in font:
        del font["cmap"]
    return font


def cff_subset(name, ps_name, glyphs):
    """A bare name-keyed CFF subset that keeps the original hints and subrs."""
    font = subset_font(foxit_otf(name, ps_name), glyphs=glyphs)
    return font["CFF "].compile(font)


def otf_subset(name, ps_name, glyphs):
    font = subset_font(foxit_otf(name, ps_name), glyphs=glyphs)
    out = io.BytesIO()
    font.save(out)
    return out.getvalue(), font


def cid_cff(ps_name, parts):
    """A CID-keyed CFF font with one FD per part.

    parts: list of (foxit font name, {cid: glyph name}). Each glyph keeps
    its first moveto in the charstring and calls a local subroutine for the
    rest of its outline; every FD numbers its subroutines from 0, so a
    renderer that picks the wrong FD draws the wrong shapes.
    """
    fontset = CFFFontSet()
    fontset.major, fontset.minor = 1, 0
    fontset.fontNames = [ps_name]
    fontset.topDictIndex = TopDictIndex()
    gsubrs = GlobalSubrsIndex()
    fontset.GlobalSubrs = gsubrs
    top = TopDict()
    top.GlobalSubrs = gsubrs
    top.ROS = ("Adobe", "Identity", 0)
    top.FontMatrix = [0.001, 0, 0, 0.001, 0, 0]
    top.FullName = ps_name
    fdarray = FDArrayIndex()
    fdselect = FDSelect(format=3)
    entries = [(0, 0, ".notdef", None)]  # (cid, fd, glyph name, source)
    for fd, (src, cids) in enumerate(parts):
        for cid in sorted(cids):
            entries.append((cid, fd, cids[cid], src))
    entries.sort()
    charset = []
    charstrings = CharStrings(None, None, gsubrs, None, fdselect, fdarray)
    privates = []
    subr_lists = []
    for fd, (src, _) in enumerate(parts):
        stop = foxit(src)
        priv = PrivateDict()
        for key in ("BlueValues", "OtherBlues", "StdHW", "StdVW", "BlueScale"):
            if hasattr(stop.Private, key):
                setattr(priv, key, getattr(stop.Private, key))
        priv.defaultWidthX = 0
        priv.nominalWidthX = 0 if fd == 0 else 500  # widths are coded differently per FD
        subrs = SubrsIndex()
        priv.Subrs = subrs
        fd_dict = FontDict()
        fd_dict.FontName = "%s-FD%d" % (ps_name, fd)
        fd_dict.Private = priv
        fdarray.append(fd_dict)
        privates.append(priv)
        subr_lists.append(subrs)
    for cid, fd, gname, src in entries:
        name = ".notdef" if cid == 0 else "cid%05d" % cid
        charset.append(name)
        fdselect.append(fd)
        priv = privates[fd]
        if cid == 0:
            program = [0 - priv.nominalWidthX, "endchar"]
        else:
            width, rec, _ = cff_glyph(foxit(src), gname)
            pen = T2CharStringPen(None, None)
            recording = RecordingPen()
            recording.value = rec
            recording.replay(pen)
            body = pen.getCharString().program
            assert body[-1] == "endchar"
            body = body[:-1]
            head = [int(round(width)) - priv.nominalWidthX]
            moves = [i for i, op in enumerate(body) if op in ("rmoveto", "hmoveto", "vmoveto")]
            if moves:
                head += body[:moves[0] + 1]
                rest = body[moves[0] + 1:]
            else:
                rest = []
            if rest:
                subrs = subr_lists[fd]
                subrs.append(T2CharString(program=rest + ["return"], private=priv, globalSubrs=gsubrs))
                head += [len(subrs) - 1 - 107, "callsubr"]
            program = head + ["endchar"]
        cs = T2CharString(program=program, private=priv, globalSubrs=gsubrs)
        cs.fdSelectIndex = fd
        charstrings.charStrings[name] = cs
    top.charset = charset
    top.CIDCount = max(e[0] for e in entries) + 1
    top.FDArray = fdarray
    top.FDSelect = fdselect
    top.CharStrings = charstrings
    bboxes = [cff_glyph(foxit(src), g)[2] for _, _, g, src in entries[1:]]
    bboxes = [b for b in bboxes if b]
    top.FontBBox = [int(min(b[0] for b in bboxes)), int(min(b[1] for b in bboxes)),
                    int(max(b[2] for b in bboxes)) + 1, int(max(b[3] for b in bboxes)) + 1]
    fontset.topDictIndex.append(top)
    fontset.strings = None
    out = io.BytesIO()
    fontset.compile(out, _NoOTFont())
    return out.getvalue()


class _NoOTFont:
    """Stands in for the TTFont that cffLib consults when compiling."""
    recalcBBoxes = False


# ------------------------------------------------------------ TrueType

def liberation(style):
    return TTFont(os.path.join(FONT_DIR, "LiberationSans-%s.ttf" % style), recalcTimestamp=False)


def tt_bytes(font):
    out = io.BytesIO()
    font.save(out)
    return out.getvalue()


def tt_metrics(font):
    """(scale, {glyph: advance in 1/1000 em})."""
    scale = 1000.0 / font["head"].unitsPerEm
    return scale, {g: int(round(adv * scale)) for g, (adv, _) in font["hmtx"].metrics.items()}


def tt_descriptor_values(font):
    scale = 1000.0 / font["head"].unitsPerEm
    head, os2, hhea = font["head"], font["OS/2"], font["hhea"]
    return {
        "FontBBox": [int(head.xMin * scale), int(head.yMin * scale), int(head.xMax * scale), int(head.yMax * scale)],
        "ItalicAngle": font["post"].italicAngle,
        "Ascent": int(round(hhea.ascent * scale)),
        "Descent": int(round(hhea.descent * scale)),
        "CapHeight": int(round(getattr(os2, "sCapHeight", 1409) * scale)),
        "StemV": 80 if os2.usWeightClass < 600 else 140,
    }


# ------------------------------------------------------------ PDF helpers

def descriptor(doc, name, flags, values, file_key=None, file_ref=None, extra=None):
    d = {"Type": "/FontDescriptor", "FontName": "/" + name, "Flags": flags}
    for key in ("FontBBox", "ItalicAngle", "Ascent", "Descent", "CapHeight", "StemV"):
        d[key] = values[key]
    if file_ref is not None:
        d[file_key] = file_ref
    d.update(extra or {})
    return doc.add(d)


def cff_descriptor_values(top, stemv=None):
    def ymax(g):
        return cff_glyph(top, g)[2][3] if g in top.CharStrings else 0

    def ymin(g):
        return cff_glyph(top, g)[2][1] if g in top.CharStrings else 0

    return {
        "FontBBox": [int(v) for v in top.FontBBox],
        "ItalicAngle": getattr(top, "ItalicAngle", 0),
        "Ascent": int(max(ymax("d"), ymax("h"))),
        "Descent": int(min(ymin("p"), ymin("g"))),
        "CapHeight": int(ymax("H")),
        "StemV": stemv or getattr(top.Private, "StdVW", 80),
    }


def tounicode(mapping, nbytes=2):
    """A ToUnicode CMap stream body: {code: text}."""
    lines = ["/CIDInit /ProcSet findresource begin", "12 dict begin", "begincmap",
             "/CIDSystemInfo << /Registry (Adobe) /Ordering (UCS) /Supplement 0 >> def",
             "/CMapName /Adobe-Identity-UCS def", "/CMapType 2 def", "1 begincodespacerange",
             "<%s> <%s>" % ("00" * nbytes, "FF" * nbytes), "endcodespacerange"]
    items = sorted(mapping.items())
    for i in range(0, len(items), 100):
        chunk = items[i:i + 100]
        lines.append("%d beginbfchar" % len(chunk))
        for code, text in chunk:
            lines.append("<%0*X> <%s>" % (2 * nbytes, code, text.encode("utf-16-be").hex().upper()))
        lines.append("endbfchar")
    lines += ["endcmap", "CMapName currentdict /CMap defineresource pop", "end", "end"]
    return "\n".join(lines) + "\n"


def w_array(widths):
    """A CIDFont /W array from {cid: width}, grouping consecutive CIDs."""
    out = []
    run = []
    for cid in sorted(widths):
        if run and cid == run[-1] + 1:
            run.append(cid)
        else:
            if run:
                out += [run[0], [widths[c] for c in run]]
            run = [cid]
    if run:
        out += [run[0], [widths[c] for c in run]]
    return out


def simple_widths(names_by_code, widths):
    codes = sorted(names_by_code)
    first, last = codes[0], codes[-1]
    return first, last, [widths.get(names_by_code.get(c), 0) if c in names_by_code else 0
                         for c in range(first, last + 1)]


def hexstr(data):
    return "<" + data.hex().upper() + ">"


def show(font, size, x, y, string, extra=""):
    """BT ... ET with a literal (str/bytes) or hex (bytes via hexstr) string."""
    if isinstance(string, str) and not string.startswith("<"):
        string = pdf_string(winansi(string))
    elif isinstance(string, bytes):
        string = pdf_string(string)
    return "BT /%s %s Tf %s%s %s Td %s Tj ET\n" % (font, num(size), extra, num(x), num(y), string)


# ------------------------------------------------------------ fonts.pdf

class Sheet:
    """Stacks framed, labelled test blocks down a page."""

    def __init__(self):
        self.y = 770
        self.parts = []
        self.fonts = {}

    def block(self, title, height):
        top = self.y
        self.parts.append("q 0.85 G 0.5 w %s S Q\n" % rect(36, top - height, 540, height).strip())
        self.parts.append(label(44, top - 14, title, 9))
        self.y = top - height - 8
        return top

    def add(self, text):
        self.parts.append(text)

    def note(self, x, y, text):
        self.parts.append(label(x, y, text, 8, "0.35 g"))

    def page(self, doc):
        doc.page("".join(self.parts), {"Font": self.fonts})


def simple_font(doc, name, subtype, font_file, file_key, flags, values, codes, widths, encoding=None,
                file_dict=None):
    """A simple font with its descriptor; codes: {code: glyph name}."""
    fc, lc, ws = simple_widths(codes, widths)
    ff = doc.stream(font_file, file_dict or {})
    fd = descriptor(doc, name, flags, values, file_key, ff)
    d = {"Type": "/Font", "Subtype": "/" + subtype, "BaseFont": "/" + name, "FirstChar": fc, "LastChar": lc,
         "Widths": ws}
    if encoding is not None:
        d["Encoding"] = encoding
    d["FontDescriptor"] = fd
    return doc.add(d), ff, d


def winansi_codes(*texts):
    codes = {}
    for t in texts:
        for b, g in zip(winansi(t), winansi_names(t)):
            codes[b] = g
    return codes


def cid_hex(cids):
    return hexstr(b"".join(struct.pack(">H", c) for c in cids))


IDENTITY = {"Registry": "(Adobe)", "Ordering": "(Identity)", "Supplement": 0}


def build_fonts_pdf(path):
    doc = Doc()
    tags = iter(range(1, 100))
    serif, bold, ital = foxit("FoxitSerif"), foxit("FoxitSerifBold"), foxit("FoxitSerifItalic")
    fixed, bolditalic = foxit("FoxitFixed"), foxit("FoxitSerifBoldItalic")

    def cff_widths(top, names):
        return {g: int(round(cff_glyph(top, g)[0])) for g in names}

    # ---- page 1: Type 1, Type1C, OpenType CFF
    sh = Sheet()

    # 1a. Type 1, binary eexec, WinAnsi, accented letters as seac composites
    s1 = "Type 1 Hamburgefonstiv 0123"
    s1b = "caf\xe9 na\xefve Œuvre — \xa9 \xbd \xc5ngstr\xf6m"
    codes = winansi_codes(s1, s1b)
    fname = tag(next(tags)) + "+FoxitSerif-Type1"
    data, l1, l2, l3 = type1_program(serif, list(codes.values()), "StandardEncoding", fname[7:],
                                     seac=list(SEAC))
    seacs = type1_program.composites
    sh.fonts["T1"], _, _ = simple_font(doc, fname, "Type1", data, "FontFile", 34, cff_descriptor_values(serif), codes,
                                    cff_widths(serif, codes.values()), "/WinAnsiEncoding",
                                    {"Length1": l1, "Length2": l2, "Length3": l3})
    top = sh.block("1a  Type 1 (FontFile, binary eexec, Length1/2/3), Foxit Serif subset, /WinAnsiEncoding; "
                   "%s are seac composites" % "/".join(seacs), 104)
    sh.add(show("T1", 26, 50, top - 44, s1))
    sh.add(show("T1", 18, 50, top - 70, s1b))
    sh.add(show("T1", 8, 50, top - 90, s1 + "  " + s1b))

    # 1b. Type 1 with a custom built-in encoding (codes 1..n), symbolic, then /Differences on top
    s2 = "Built-in encoding"
    gl = unique(winansi_names(s2))
    builtin = {i + 1: g for i, g in enumerate(gl)}
    code_of = {g: c for c, g in builtin.items()}
    fname = tag(next(tags)) + "+FoxitFixed-Builtin"
    data, l1, l2, l3 = type1_program(fixed, gl + ["Z", "exclam"], builtin, fname[7:], info={"fixed": True})
    allcodes = dict(builtin)
    allcodes.update({200: "Z", 201: "exclam"})
    sh.fonts["T1B"], _, font_b = simple_font(doc, fname, "Type1", data, "FontFile", 4 | 1, cff_descriptor_values(fixed),
                                      allcodes, cff_widths(fixed, allcodes.values()), None,
                                      {"Length1": l1, "Length2": l2, "Length3": l3})
    sh.fonts["T1D"] = doc.add(dict(font_b, Encoding={"Type": "/Encoding", "Differences": [200, "/Z", "/exclam"]}))
    enc2 = bytes(code_of[g] for g in winansi_names(s2))
    top = sh.block("1b  Type 1, Foxit Fixed: codes 1-15 through the font's built-in /Encoding (no PDF /Encoding)", 100)
    sh.note(50, top - 26, "second line: the same codes plus <C8C9>, which /Differences maps to Z and exclam")
    sh.add("BT /T1B 24 Tf 50 %s Td %s Tj ET\n" % (num(top - 54), hexstr(enc2)))
    sh.add("BT /T1D 24 Tf 50 %s Td %s Tj ET\n" % (num(top - 84), hexstr(enc2 + b"\xc8\xc9")))

    # 1c. Type1C (FontFile3 /Type1C): Foxit Serif Bold subset keeping hints and subroutines
    s3 = "Type1C Hamburgefonstiv 4567"
    s3b = "CFF: hintmasks, local & global subrs"
    codes = winansi_codes(s3, s3b)
    fname = tag(next(tags)) + "+FoxitSerif-Bold"
    data = cff_subset("FoxitSerifBold", fname[7:], list(codes.values()))
    sh.fonts["C1"], _, _ = simple_font(doc, fname, "Type1", data, "FontFile3", 34 | 262144, cff_descriptor_values(bold),
                                    codes, cff_widths(bold, codes.values()), "/WinAnsiEncoding",
                                    {"Subtype": "/Type1C"})
    top = sh.block("1c  Type1C (FontFile3 /Type1C), Foxit Serif Bold subset with the original hints and subroutines", 84)
    sh.add(show("C1", 26, 50, top - 44, s3))
    sh.add(show("C1", 16, 50, top - 70, s3b))

    # 1d. OpenType CFF (FontFile3 /OpenType) as a simple /Type1 font
    s4 = "OpenType CFF Hamburgefonstiv 89"
    codes = winansi_codes(s4)
    fname = tag(next(tags)) + "+FoxitSerif-Italic"
    data, otf_font = otf_subset("FoxitSerifItalic", fname[7:], list(codes.values()))
    otf_name = fname
    sh.fonts["O1"], otf_ff, _ = simple_font(doc, fname, "Type1", data, "FontFile3", 34 | 64, cff_descriptor_values(ital),
                                         codes, cff_widths(ital, codes.values()), "/WinAnsiEncoding",
                                         {"Subtype": "/OpenType"})
    top = sh.block("1d  OpenType (FontFile3 /OpenType, CFF outlines), Foxit Serif Italic subset, simple /Type1 font", 76)
    sh.add(show("O1", 26, 50, top - 44, s4))
    sh.add(show("O1", 12, 50, top - 64, s4))

    # 1e. Type 1 with a hexadecimal eexec section
    s5 = "Type 1 hex eexec: Hamburgefonstiv"
    codes = winansi_codes(s5)
    fname = tag(next(tags)) + "+FoxitSerif-BoldItalic"
    data, l1, l2, l3 = type1_program(bolditalic, list(codes.values()), "StandardEncoding", fname[7:], hex_eexec=True)
    sh.fonts["T1H"], _, _ = simple_font(doc, fname, "Type1", data, "FontFile", 34 | 64 | 262144,
                                     cff_descriptor_values(bolditalic), codes, cff_widths(bolditalic, codes.values()),
                                     "/WinAnsiEncoding", {"Length1": l1, "Length2": l2, "Length3": l3})
    top = sh.block("1e  Type 1 (FontFile) whose eexec section is hexadecimal (PFA style), Foxit Serif Bold Italic", 76)
    sh.add(show("T1H", 26, 50, top - 46, s5))
    sh.page(doc)

    # ---- page 2: TrueType
    sh = Sheet()

    # 2a. non-symbolic, (3,1) cmap, WinAnsi, hinting kept
    s6 = "TrueType Hamburgefonstiv 0123"
    s6b = "WinAnsi: caf\xe9 € 12 \xbd \xae ‘quotes’ …"
    font = subset_font(liberation("Regular"), unicodes=[ord(c) for c in set(s6 + s6b)], hinting=True)
    fname = tag(next(tags)) + "+LiberationSans"
    data = tt_bytes(font)
    cmap = font.getBestCmap()
    codes = {b: cmap[ord(bytes([b]).decode("cp1252"))] for b in winansi(s6 + s6b)}
    sh.fonts["TT"], _, _ = simple_font(doc, fname, "TrueType", data, "FontFile2", 32, tt_descriptor_values(font), codes,
                                    tt_metrics(font)[1], "/WinAnsiEncoding", {"Length1": len(data)})
    top = sh.block("2a  TrueType (FontFile2), non-symbolic, (3,1) cmap, /WinAnsiEncoding, subset keeps the hinting", 84)
    sh.add(show("TT", 26, 50, top - 44, s6))
    sh.add(show("TT", 18, 50, top - 70, s6b))

    # 2b. symbolic, only a (3,0) cmap at 0xF0xx that maps the codes A.. to other letters
    target = "Symbolic (3,0)!"
    code_str = "ABCDEFGHIJKLMNO"[:len(target)]
    font = subset_font(liberation("Bold"), unicodes=[ord(c) for c in target], hinting=False)
    cmap = font.getBestCmap()
    st = CmapSubtable.newSubtable(4)
    st.platformID, st.platEncID, st.language = 3, 0, 0
    st.cmap = {0xF000 + ord(c): cmap[ord(t)] for c, t in zip(code_str, target)}
    font["cmap"].tables = [st]
    data = tt_bytes(font)
    fname = tag(next(tags)) + "+LiberationSans-Bold"
    codes = {ord(c): st.cmap[0xF000 + ord(c)] for c in code_str}
    sh.fonts["TS"], _, _ = simple_font(doc, fname, "TrueType", data, "FontFile2", 4, tt_descriptor_values(font), codes,
                                    tt_metrics(font)[1], None, {"Length1": len(data)})
    top = sh.block("2b  TrueType symbolic (flag 4), only a (3,0) cmap at 0xF041..; no /Encoding", 84)
    sh.note(50, top - 26, "the codes are (%s) and must read 'Symbolic (3,0)!'" % code_str)
    sh.add(show("TS", 26, 50, top - 60, code_str.encode()))

    # 2c. symbolic, only a (1,0) Mac cmap (format 0) mapping a.. to other letters
    target = "Mac (1,0) cmap"
    code_str = "abcdefghijklmn"[:len(target)]
    font = subset_font(liberation("BoldItalic"), unicodes=[ord(c) for c in target], hinting=False)
    cmap = font.getBestCmap()
    st = CmapSubtable.newSubtable(0)
    st.platformID, st.platEncID, st.language = 1, 0, 0
    st.cmap = {ord(c): cmap[ord(t)] for c, t in zip(code_str, target)}
    font["cmap"].tables = [st]
    data = tt_bytes(font)
    fname = tag(next(tags)) + "+LiberationSans-BoldItalic"
    codes = {ord(c): st.cmap[ord(c)] for c in code_str}
    sh.fonts["TM"], _, _ = simple_font(doc, fname, "TrueType", data, "FontFile2", 4 | 64, tt_descriptor_values(font),
                                    codes, tt_metrics(font)[1], None, {"Length1": len(data)})
    top = sh.block("2c  TrueType symbolic, only a (1,0) Macintosh cmap (format 0); no /Encoding", 84)
    sh.note(50, top - 26, "the codes are (%s) and must read 'Mac (1,0) cmap'" % code_str)
    sh.add(show("TM", 26, 50, top - 60, code_str.encode()))

    # 2d. non-symbolic with /Differences: code -> glyph name -> Unicode -> (3,1) cmap
    target = "Differences €"
    font = subset_font(liberation("Regular"), unicodes=[ord(c) for c in set(target + " via names")], hinting=False)
    data = tt_bytes(font)
    cmap = font.getBestCmap()
    names = unique(glyph_name(c) for c in target)
    names = ["uni20AC" if n == "Euro" else n for n in names]
    diff_codes = {i + 1: n for i, n in enumerate(names)}
    rev = {n: c for c, n in diff_codes.items()}
    text_codes = bytes(rev["uni20AC" if glyph_name(c) == "Euro" else glyph_name(c)] for c in target)
    codes = {c: cmap[0x20AC] if n == "uni20AC" else cmap[AGL2UV[n]] for c, n in diff_codes.items()}
    codes.update({b: cmap[b] for b in b" via names"})
    sh.fonts["TD"], _, _ = simple_font(doc, tag(next(tags)) + "+LiberationSans", "TrueType", data, "FontFile2", 32,
                                    tt_descriptor_values(font), codes, tt_metrics(font)[1],
                                    {"Type": "/Encoding", "BaseEncoding": "/WinAnsiEncoding",
                                     "Differences": [1] + ["/" + n for n in names]},
                                    {"Length1": len(data)})
    top = sh.block("2d  TrueType non-symbolic, /Differences names codes 1-%d (incl. /uni20AC), "
                   "then the (3,1) cmap" % len(names), 76)
    sh.add("BT /TD 26 Tf 50 %s Td %s Tj ET\n" % (num(top - 48), hexstr(text_codes + b" via names")))

    # 2e. CIDFontType2, Identity-H, CIDToGIDMap /Identity (CID = GID)
    s8 = "CIDFontType2 Identity: Hamburgefonstiv"
    font = subset_font(liberation("Italic"), unicodes=[ord(c) for c in s8], hinting=False)
    order = font.getGlyphOrder()
    cmap = font.getBestCmap()
    data = tt_bytes(font)
    fname = tag(next(tags)) + "+LiberationSans-Italic"
    ff = doc.stream(data, {"Length1": len(data)})
    adv = tt_metrics(font)[1]
    gids = [order.index(cmap[ord(c)]) for c in s8]
    fd = descriptor(doc, fname, 32 | 64, tt_descriptor_values(font), "FontFile2", ff)
    cidfont = doc.add({"Type": "/Font", "Subtype": "/CIDFontType2", "BaseFont": "/" + fname,
                       "CIDSystemInfo": IDENTITY, "FontDescriptor": fd, "DW": 1000,
                       "W": w_array({g: adv[order[g]] for g in set(gids)}), "CIDToGIDMap": "/Identity"})
    tu = doc.stream(tounicode({g: c for g, c in zip(gids, s8)}))
    sh.fonts["CT"] = doc.add({"Type": "/Font", "Subtype": "/Type0", "BaseFont": "/" + fname,
                              "Encoding": "/Identity-H", "DescendantFonts": [cidfont], "ToUnicode": tu})
    top = sh.block("2e  CIDFontType2 (TrueType), Identity-H, /CIDToGIDMap /Identity, /W, ToUnicode", 84)
    sh.add("BT /CT 24 Tf 50 %s Td %s Tj ET\n" % (num(top - 44), cid_hex(gids)))
    sh.add("BT /CT 12 Tf 50 %s Td %s Tj ET\n" % (num(top - 66), cid_hex(gids)))
    sh.page(doc)

    # ---- page 3: CID fonts
    sh = Sheet()

    # 3a. CIDFontType2 with a CIDToGIDMap stream; CID = Unicode value, no cmap in the font
    s9 = "CIDToGIDMap stream: CID = U+"
    font = subset_font(liberation("Bold"), unicodes=[ord(c) for c in s9], hinting=False)
    cmap = font.getBestCmap()
    order = font.getGlyphOrder()
    del font["cmap"]
    data = tt_bytes(font)
    c2g = bytearray(2 * (max(ord(c) for c in s9) + 1))
    for c in set(s9):
        struct.pack_into(">H", c2g, 2 * ord(c), order.index(cmap[ord(c)]))
    fname = tag(next(tags)) + "+LiberationSans-Bold"
    ff = doc.stream(data, {"Length1": len(data)})
    adv = tt_metrics(font)[1]
    fd = descriptor(doc, fname, 32 | 262144, tt_descriptor_values(font), "FontFile2", ff)
    cidfont = doc.add({"Type": "/Font", "Subtype": "/CIDFontType2", "BaseFont": "/" + fname,
                       "CIDSystemInfo": IDENTITY, "FontDescriptor": fd, "DW": 500,
                       "W": w_array({ord(c): adv[cmap[ord(c)]] for c in set(s9)}),
                       "CIDToGIDMap": doc.stream(bytes(c2g))})
    sh.fonts["CM"] = doc.add({"Type": "/Font", "Subtype": "/Type0", "BaseFont": "/" + fname,
                              "Encoding": "/Identity-H", "DescendantFonts": [cidfont]})
    top = sh.block("3a  CIDFontType2, /CIDToGIDMap stream (CIDs are Unicode values), font without a cmap table", 70)
    sh.add("BT /CM 24 Tf 50 %s Td %s Tj ET\n" % (num(top - 48), hexstr(s9.encode("utf-16-be"))))

    # 3b. CID-keyed CFF with two FDs (FontFile3 /CIDFontType0C), Identity-H
    serif_part, fixed_part = "CID-keyed CFF FD0 serif ", "FD1 fixed"
    k1, k2 = "Mixed 1-byte ", "and 2-byte codes"
    vert = "VERTICAL"
    part0 = {1000 + ord(c): glyph_name(c) for c in set(serif_part + k1 + vert)}
    part1 = {2000 + ord(c): glyph_name(c) for c in set(fixed_part + k2)}
    fname = tag(next(tags)) + "+FoxitCID"
    data = cid_cff(fname[7:], [("FoxitSerif", part0), ("FoxitFixed", part1)])
    ff = doc.stream(data, {"Subtype": "/CIDFontType0C"})
    widths = {cid: int(round(cff_glyph(serif, g)[0])) for cid, g in part0.items()}
    widths.update({cid: int(round(cff_glyph(fixed, g)[0])) for cid, g in part1.items()})
    fd = descriptor(doc, fname, 4 | 2, cff_descriptor_values(serif), "FontFile3", ff)
    cidcff = doc.add({"Type": "/Font", "Subtype": "/CIDFontType0", "BaseFont": "/" + fname,
                      "CIDSystemInfo": IDENTITY, "FontDescriptor": fd, "DW": 1000, "W": w_array(widths)})
    uni = {cid: chr(cid - 1000) for cid in part0}
    uni.update({cid: chr(cid - 2000) for cid in part1})
    sh.fonts["CC"] = doc.add({"Type": "/Font", "Subtype": "/Type0", "BaseFont": "/" + fname,
                              "Encoding": "/Identity-H", "DescendantFonts": [cidcff],
                              "ToUnicode": doc.stream(tounicode(uni))})
    cids = [1000 + ord(c) for c in serif_part] + [2000 + ord(c) for c in fixed_part]
    top = sh.block("3b  CID-keyed CFF (FontFile3 /CIDFontType0C), FDSelect with 2 FDs, each with its own local subrs", 70)
    sh.add("BT /CC 26 Tf 50 %s Td %s Tj ET\n" % (num(top - 50), cid_hex(cids)))

    # 3c. Type0 with an embedded CMap: <00>-<7F> 1 byte (FD0 glyphs), <8000>-<FFFF> 2 bytes (FD1 glyphs)
    cmap_name = "PDFTools-Mixed-H"
    cmap_body = "\n".join([
        "%!PS-Adobe-3.0 Resource-CMap",
        "%%DocumentNeededResources: ProcSet (CIDInit)",
        "%%IncludeResource: ProcSet (CIDInit)",
        "%%BeginResource: CMap (" + cmap_name + ")",
        "/CIDInit /ProcSet findresource begin",
        "12 dict begin",
        "begincmap",
        "/CIDSystemInfo << /Registry (Adobe) /Ordering (Identity) /Supplement 0 >> def",
        "/CMapName /" + cmap_name + " def",
        "/CMapVersion 1.0 def",
        "/CMapType 1 def",
        "/WMode 0 def",
        "2 begincodespacerange",
        "<00> <7F>",
        "<8000> <FFFF>",
        "endcodespacerange",
        "2 begincidrange",
        "<20> <7E> 1032",
        "<8020> <807E> 2032",
        "endcidrange",
        "1 begincidchar",
        "<FFFF> 1077",
        "endcidchar",
        "endcmap",
        "CMapName currentdict /CMap defineresource pop",
        "end",
        "end",
        "%%EndResource",
        "%%EOF",
    ]) + "\n"
    cm = doc.stream(cmap_body, {"Type": "/CMap", "CMapName": "/" + cmap_name, "CIDSystemInfo": IDENTITY,
                                "WMode": 0})
    sh.fonts["CX"] = doc.add({"Type": "/Font", "Subtype": "/Type0", "BaseFont": "/" + fname,
                              "Encoding": cm, "DescendantFonts": [cidcff]})
    mixed = k1.encode("ascii") + b"".join(b"\x80" + bytes([ord(c)]) for c in k2) + b"\xff\xff"
    top = sh.block("3c  Type0 with an embedded CMap stream: 1-byte <00>-<7F> and 2-byte <8000>-<FFFF> codes", 112)
    sh.note(50, top - 26, "serif = 1-byte codes, fixed = 2-byte codes, the final M is <FFFF> (cidchar); "
                          "line 2 adds 20 Tw: only the 1-byte spaces widen")
    sh.add("BT /CX 24 Tf 50 %s Td %s Tj ET\n" % (num(top - 56), hexstr(mixed)))
    sh.add("BT /CX 24 Tf 20 Tw 50 %s Td %s Tj ET\n" % (num(top - 92), hexstr(mixed)))

    # 3d. vertical writing, Identity-V, same CID-keyed CFF font
    sh.fonts["CV"] = doc.add({"Type": "/Font", "Subtype": "/Type0", "BaseFont": "/" + fname + "-V",
                              "Encoding": "/Identity-V", "DescendantFonts": [cidcff]})
    vcids = [1000 + ord(c) for c in vert]
    top = sh.block("3d  Vertical writing: Identity-V, default /DW2 [880 -1000]; red dots mark the text origins", 300)
    y0 = top - 30
    for x, size, extra, note in ((120, 28, "", "28 pt"), (220, 16, "", "16 pt"), (300, 16, "-6 Tc ", "16 pt, -6 Tc"),
                                 (400, 16, "6 Tc ", "16 pt, 6 Tc")):
        sh.add("q 0.8 G 0.5 w %s %s m %s %s l S Q\n" % (num(x), num(y0 + 5), num(x), num(top - 290)))
        sh.add("BT /CV %s Tf %s%s %s Td %s Tj ET\n" % (num(size), extra, num(x), num(y0), cid_hex(vcids)))
        sh.add("q 1 0 0 rg %sf Q\n" % pdfw.circle(x, y0, 2.5))
        sh.note(x + 6, y0 + 4, note)
    sh.page(doc)

    # ---- page 4: Type 3 fonts and OpenType as CIDFontType0
    sh = Sheet()
    im = doc.stream(bytes([255, 0, 0, 255, 255, 0, 0, 160, 0, 0, 0, 255,
                           0, 0, 255, 255, 255, 255, 255, 0, 255, 0, 160, 0]),
                    {"Type": "/XObject", "Subtype": "/Image", "Width": 3, "Height": 2, "ColorSpace": "/DeviceRGB",
                     "BitsPerComponent": 8})
    mask_bits = bytes([0x18, 0x3C, 0x7E, 0xFF, 0xFF, 0x7E, 0x3C, 0x18])
    procs = {
        # d0: the glyph sets its own colours
        "sq": "110 0 d0\n1 0 0 rg 5 0 45 45 re f\n0 0 1 rg 55 0 m 100 0 l 77 45 l f\n"
              "0 0.6 0 RG 6 w 10 70 m 100 70 l S\n",
        # d1: shape only, painted in the current fill colour (even-odd hole)
        "tri": "100 0 0 0 95 90 d1\n5 0 m 95 0 l 50 88 l h 35 15 m 65 15 l 50 50 l h f*\n",
        # d0 with an image XObject from the font's resources
        "img": "110 0 d0\nq 100 0 0 70 5 0 cm /Im1 Do Q\n",
        # d1 with an inline stencil mask (current fill colour)
        "msk": b"100 0 0 0 95 95 d1\nq 90 0 0 90 5 0 cm BI /IM true /W 8 /H 8 /BPC 1 ID " + mask_bits
               + b"\nEI Q\n",
    }
    charprocs = {k: doc.stream(v) for k, v in procs.items()}
    t3 = {"Type": "/Font", "Subtype": "/Type3", "FontBBox": [0, 0, 110, 100],
          "FontMatrix": [0.01, 0, 0, 0.01, 0, 0], "CharProcs": charprocs,
          "Encoding": {"Type": "/Encoding", "Differences": [97, "/sq", "/tri", "/img", "/msk"]},
          "FirstChar": 97, "LastChar": 100, "Widths": [110, 100, 110, 100],
          "Resources": {"XObject": {"Im1": im}}}
    sh.fonts["T3"] = doc.add(t3)
    t3s = dict(t3)
    t3s["FontMatrix"] = [0.01, 0, 0.004, 0.01, 0, 0]
    sh.fonts["T3S"] = doc.add(t3s)
    top = sh.block("4a  Type 3: a = d0 with own colours, b = d1 path (f*), c = d0 image, d = d1 stencil mask", 240)
    sh.note(50, top - 26, "b and d take the current fill colour: green, then purple and orange, then dark blue")
    sh.add("q 0 0.5 0 rg BT /T3 40 Tf 50 %s Td (abcdabcd) Tj ET Q\n" % num(top - 76))
    sh.add("q 0.8 0 0.8 rg BT /T3 20 Tf 50 %s Td (abcd) Tj 1 0.5 0 rg (abcd) Tj ET Q\n" % num(top - 114))
    sh.add("q 0 0 0.6 rg BT /T3 60 Tf 50 %s Td (dcba) Tj ET Q\n" % num(top - 196))
    sh.note(330, top - 136, "skewed /FontMatrix [0.01 0 0.004 0.01 0 0]")
    sh.add("q 0.2 0.2 0.2 rg BT /T3S 40 Tf 330 %s Td (abcd) Tj ET Q\n" % num(top - 186))

    # 4b. OpenType CFF as a CIDFontType0: a name-keyed CFF inside, so CID = GID
    s10 = "OpenType CFF Hamburgefonstiv 89"
    order = otf_font.getGlyphOrder()
    cmap = otf_font.getBestCmap()
    gids = [order.index(cmap[ord(c)]) for c in s10]
    w = {g: int(round(cff_glyph(ital, order[g])[0])) for g in set(gids)}
    fd = descriptor(doc, otf_name, 32 | 64, cff_descriptor_values(ital), "FontFile3", otf_ff)
    cidot = doc.add({"Type": "/Font", "Subtype": "/CIDFontType0", "BaseFont": "/" + otf_name,
                     "CIDSystemInfo": IDENTITY, "FontDescriptor": fd, "DW": 1000, "W": w_array(w)})
    sh.fonts["OC"] = doc.add({"Type": "/Font", "Subtype": "/Type0", "BaseFont": "/" + otf_name,
                              "Encoding": "/Identity-H", "DescendantFonts": [cidot]})
    top = sh.block("4b  OpenType CFF (FontFile3 /OpenType, same stream as 1d) as CIDFontType0, Identity-H, CID = GID", 76)
    sh.add("BT /OC 26 Tf 50 %s Td %s Tj ET\n" % (num(top - 48), cid_hex(gids)))
    sh.page(doc)
    return doc.write(path)


# ------------------------------------------------------------ text.pdf

class EmbeddedTT:
    """A Liberation Sans style subset as a simple WinAnsi TrueType font;
    lit() records the characters used, embed() subsets once all are known."""

    def __init__(self, style):
        self.style = style
        self.chars = set()

    def lit(self, text):
        self.chars.update(text)
        return pdf_string(winansi(text))

    def embed(self, doc, n):
        font = subset_font(liberation(self.style), unicodes=[ord(c) for c in self.chars], hinting=False)
        data = tt_bytes(font)
        cmap = font.getBestCmap()
        codes = {b: cmap[ord(bytes([b]).decode("cp1252"))] for b in winansi("".join(sorted(self.chars)))}
        flags = 32 | (262144 if "Bold" in self.style else 0)
        name = tag(n) + "+LiberationSans-" + self.style
        return simple_font(doc, name, "TrueType", data, "FontFile2", flags, tt_descriptor_values(font), codes,
                           tt_metrics(font)[1], "/WinAnsiEncoding", {"Length1": len(data)})[0]


def std_codes(names):
    """Bytes for glyph names through StandardEncoding."""
    return bytes(StandardEncoding.index(n) for n in names)


def text_page1(doc):
    """The standard 14 fonts (and an Arial,Bold TrueType name), not embedded."""
    fonts = {}
    parts = []
    y = [760]

    def line(note, font, size, string):
        parts.append(label(50, y[0], note, 8, "0.35 g"))
        parts.append("BT /%s %s Tf 50 %s Td %s Tj ET\n" % (font, num(size), num(y[0] - size - 4), string))
        y[0] -= size + 30

    def std(key, base, encoding="/WinAnsiEncoding"):
        d = {"Type": "/Font", "Subtype": "/Type1", "BaseFont": "/" + base}
        if encoding is not None:
            d["Encoding"] = encoding
        fonts[key] = doc.add(d)

    sample = "The quick brown fox jumps over the lazy dog 0123 \xe9\xfc\xdf\xe7 € \xa9 — “quotes”"
    std("H", "Helvetica")
    line("Helvetica, /WinAnsiEncoding (euro, accents, em dash, curly quotes are codes above 127)", "H", 16,
         pdf_string(winansi(sample)))
    std("HB", "Helvetica-Bold")
    line("Helvetica-Bold, /WinAnsiEncoding", "HB", 16, pdf_string(winansi(sample)))
    std("TR", "Times-Roman", {"Type": "/Encoding", "BaseEncoding": "/WinAnsiEncoding",
                              "Differences": [1, "/fi", "/fl", "/Lslash", "/dotlessi", 39, "/quoteright"]})
    line("Times-Roman, WinAnsi + /Differences [1 /fi /fl /Lslash /dotlessi 39 /quoteright]", "TR", 18,
         pdf_string(b"Differences: \x01nd \x02ow, \x03ukasz, \x04, it's" + winansi(" ‘WinAnsi’ \xbd")))
    std("TI", "Times-Italic", None)
    std_text = (b"StandardEncoding: `quoted' " + std_codes(["fi", "fl", "section", "dagger", "bullet", "AE", "oslash",
                                                           "germandbls", "guillemotleft", "endash", "guillemotright"]))
    line("Times-Italic, no /Encoding: the font's StandardEncoding (0x27/0x60 are curly quotes, 0xAE is fi)", "TI", 18,
         pdf_string(std_text))
    std("TB", "Times-Bold", {"Type": "/Encoding", "Differences": [128, "/eacute", "/adieresis", "/Oslash"]})
    line("Times-Bold, /Differences without /BaseEncoding (StandardEncoding base) [128 /eacute /adieresis /Oslash]",
         "TB", 18, pdf_string(b"Times-Bold caf\x80 \x81 \x82 `std'"))
    std("C", "Courier")
    line("Courier, /WinAnsiEncoding", "C", 16, pdf_string(winansi("Courier: monospaced iiii WWWW 0123 {}[] \xe9")))
    std("S", "Symbol", None)
    line("Symbol, built-in encoding", "S", 20,
         pdf_string(b"abgdepqlmW \xe5\xf2\xa5 \xb1\xb9\xa3\xb3 \xae\xde \xd6\xc6"))
    std("Z", "ZapfDingbats", None)
    line("ZapfDingbats, built-in encoding", "Z", 20, pdf_string(b"3456789 lmnopq HIJKL u v w \xac\xad\xae"))
    lib = liberation("Bold")
    scale, adv = tt_metrics(lib)
    cmap = lib.getBestCmap()
    widths = []
    for code in range(32, 256):
        ch = bytes([code]).decode("cp1252", "replace")
        g = cmap.get(ord(ch))
        widths.append(adv[g] if g else 0)
    fd = descriptor(doc, "Arial,Bold", 32 | 262144, tt_descriptor_values(lib))
    fonts["A"] = doc.add({"Type": "/Font", "Subtype": "/TrueType", "BaseFont": "/Arial,Bold", "FirstChar": 32,
                          "LastChar": 255, "Widths": widths, "Encoding": "/WinAnsiEncoding", "FontDescriptor": fd})
    line("/TrueType /Arial,Bold, not embedded: /Widths and a descriptor without a font file", "A", 16,
         pdf_string(winansi("Arial,Bold: The quick brown fox 0123 \xe9\xfc €")))
    std("HO", "Helvetica-Oblique")
    std("CB", "Courier-BoldOblique")
    line("Helvetica-Oblique 9 pt, then Courier-BoldOblique 9 pt", "HO", 9, pdf_string(winansi(sample)))
    line("", "CB", 9, pdf_string(winansi("Courier-BoldOblique: " + sample)))
    doc.page("".join(parts), {"Font": fonts})


def text_page2(f1, guides):
    """Text state operators; returns content."""
    p = []
    y = 750

    def row(note, ops, size=18, height=None, drop=0):
        nonlocal y
        p.append(label(50, y, note, 8, "0.35 g"))
        base = y - size - 2 - drop
        guides.append("50 %s m 560 %s l\n" % (num(base), num(base)))
        p.append("q BT /F1 %s Tf 50 %s Td %s ET Q\n" % (num(size), num(base), ops))  # Tc etc. persist until Q
        y -= height or (size + 24)

    t = "Character spacing"
    row("Tc 0 (reference)", "%s Tj" % f1.lit(t))
    row("3 Tc: 3 units after every glyph", "3 Tc %s Tj" % f1.lit(t))
    row("-1 Tc", "-1 Tc %s Tj" % f1.lit(t))
    t = "Word spacing widens every space"
    row("Tw 0 (reference)", "%s Tj" % f1.lit(t))
    row("10 Tw", "10 Tw %s Tj" % f1.lit(t))
    t = "Horizontal scaling"
    row("50 Tz", "50 Tz %s Tj" % f1.lit(t))
    row("150 Tz", "150 Tz %s Tj" % f1.lit(t))
    row("16 TL; Tj T* Tj; ' (move, show); \" (aw = 4 Tw, ac = 1 Tc, move, show)",
        "16 TL %s Tj T* %s Tj %s ' 4 1 %s \" %s Tj" % (f1.lit("First line, then T*"), f1.lit("second line after T*"),
                                                      f1.lit("third line by '"), f1.lit("fourth line by \" (4 Tw, 1 Tc)"),
                                                      f1.lit(" still 4 Tw")),
        14, 84)
    row("Ts: text rise for superscript and subscript",
        "%s Tj 7 Ts %s Tj 0 Ts %s Tj -5 Ts %s Tj 0 Ts %s Tj" % (f1.lit("E = mc"), f1.lit("2"), f1.lit(" and H"),
                                                             f1.lit("2"), f1.lit("O, baseline again")),
        drop=6, height=48)
    row("TJ with kerning numbers: [(A) 120 (V) 120 (A) -500 (W) (A) 250 (Y)] then [( gap) -2000 (back) 1500 (overlap)]",
        "[%s 120 %s 120 %s -500 %s %s 250 %s] TJ [%s -2000 %s 1500 %s] TJ" % (
            f1.lit("A"), f1.lit("V"), f1.lit("A"), f1.lit("W"), f1.lit("A"), f1.lit("Y"), f1.lit(" gap"),
            f1.lit("back"), f1.lit("overlap")))
    row("2 Tc 6 Tw 80 Tz together (Tz scales Tc and Tw as well)", "2 Tc 6 Tw 80 Tz %s Tj" % f1.lit(
        "Spacing and scaling combined"))
    row("TJ numbers under 150 Tz and a 3 Tc", "150 Tz 3 Tc [%s -1000 %s] TJ" % (f1.lit("Wide"), f1.lit("kerned")))
    return "".join(p)


def text_page3(f2):
    """Every text rendering mode; returns content."""
    p = []
    names = ["fill", "stroke", "fill + stroke", "invisible", "fill + clip", "stroke + clip", "fill + stroke + clip",
             "clip only (two Tj calls add up)"]
    stripes = []
    for i in range(0, 260, 8):
        stripes.append("%d 0 4 150 re" % i)
    stripe_ops = " ".join(stripes)
    for mode in range(8):
        col, row = mode % 2, mode // 2
        x0, y0 = 40 + col * 280, 588 - row * 184
        p.append("q 0.85 G 0.5 w %s S Q\n" % rect(x0, y0, 266, 170).strip())
        p.append(label(x0 + 8, y0 + 156, "%d Tr: %s" % (mode, names[mode]), 9))
        text = "Clip" if mode != 7 else None
        p.append("q 0 0 0.85 rg 0.9 0 0 RG 2 w\n")
        if mode == 7:
            p.append("BT /F2 80 Tf 7 Tr %s %s Td %s Tj %s Tj ET\n" % (num(x0 + 14), num(y0 + 40), f2.lit("Cl"),
                                                                     f2.lit("ip")))
        else:
            p.append("BT /F2 80 Tf %d Tr %s %s Td %s Tj ET\n" % (mode, num(x0 + 14), num(y0 + 40), f2.lit(text)))
        if mode >= 4:
            # Only inside the glyphs: yellow and green stripes, then a black diagonal stroke.
            p.append("1 0.8 0 rg %s %s %s re f 0 0.6 0 rg q 1 0 0 1 %s %s cm %s f Q\n" % (
                num(x0), num(y0), "266 150", num(x0), num(y0), stripe_ops))
            p.append("0 G 3 w %s %s m %s %s l S\n" % (num(x0), num(y0 + 40), num(x0 + 266), num(y0 + 110)))
        p.append("Q\n")
        if mode == 3:
            p.append(label(x0 + 10, y0 + 8, "(nothing must show)", 8, "0.35 g"))
        if mode >= 4:
            p.append(label(x0 + 10, y0 + 8, "stripes only inside the letters", 8, "0.35 g"))
        p.append("BT /F2 10 Tf 0 Tr 0 g %s %s Td %s Tj ET\n" % (num(x0 + 180), num(y0 + 8), f2.lit("after Q")))
    p.insert(0, label(40, 770, "Text render modes 0-7 (80 pt Liberation Sans Bold, blue fill, red 2 pt stroke); "
                               "the clip lasts until Q", 9))
    return "".join(p)


def text_page4(f1):
    """Text matrices and sizes; returns content."""
    p = []

    def note(x, y, text):
        p.append(label(x, y, text, 8, "0.35 g"))

    def origin(x, y):
        p.append("q 1 0 0 rg %sf Q\n" % pdfw.circle(x, y, 2))

    c, s = math.cos(math.radians(30)), math.sin(math.radians(30))
    note(40, 770, "red dots mark the text origins")
    p.append("BT /F1 16 Tf %s %s %s %s 60 640 Tm %s Tj 0 -20 Td %s Tj ET\n" % (
        num(c), num(s), num(-s), num(c), f1.lit("Rotated 30 degrees by Tm"), f1.lit("then 0 -20 Td")))
    origin(60, 640)
    p.append("BT /F1 16 Tf 0 1 -1 0 330 520 Tm %s Tj ET\n" % f1.lit("Rotated 90 by Tm"))
    origin(330, 520)
    p.append("BT /F1 16 Tf 1 0 0.5 1 360 740 Tm %s Tj ET\n" % f1.lit("Skewed: 1 0 0.5 1 Tm"))
    origin(360, 740)
    p.append("BT /F1 16 Tf 1 0.3 0 1 360 650 Tm %s Tj ET\n" % f1.lit("Sheared: 1 0.3 0 1 Tm"))
    origin(360, 650)
    p.append("BT /F1 16 Tf -1 0 0 1 560 620 Tm %s Tj ET\n" % f1.lit("Mirrored: -1 0 0 1 Tm"))
    origin(560, 620)
    p.append("q 0.7071 -0.7071 0.7071 0.7071 360 600 cm BT /F1 14 Tf 0 0 Td %s Tj ET Q\n" % f1.lit(
        "CTM rotated -45 by cm"))
    origin(360, 600)
    p.append("BT /F1 1 Tf 30 0 0 30 60 470 Tm %s Tj ET\n" % f1.lit("1 Tf, 30 0 0 30 Tm"))
    origin(60, 470)
    p.append("BT /F1 -24 Tf 300 440 Td %s Tj ET\n" % f1.lit("-24 Tf: upside down"))
    origin(300, 440)
    p.append("BT /F1 20 Tf 0.5 0 0 2 380 400 Tm %s Tj ET\n" % f1.lit("0.5 0 0 2 Tm"))
    origin(380, 400)
    y = 380
    for size in (4, 5, 6, 7, 8, 10, 12):
        p.append("BT /F1 %d Tf 60 %d Td %s Tj ET\n" % (size, y, f1.lit("%d pt: The quick brown fox jumps over the "
                                                                       "lazy dog 0123456789" % size)))
        y -= size + 6
    p.append("BT /F1 24 Tf 60 262 Td %s Tj ET\n" % f1.lit("24 pt Hamburg"))
    p.append("BT /F1 48 Tf 60 208 Td %s Tj ET\n" % f1.lit("48 pt Hamburg"))
    p.append("BT /F1 96 Tf 60 70 Td %s Tj ET\n" % f1.lit("96 pt"))
    p.append("BT /F1 160 Tf 380 60 Td %s Tj ET\n" % f1.lit("Ag"))
    note(380, 36, "160 pt")
    return "".join(p)


def build_text_pdf(path):
    doc = Doc()
    text_page1(doc)
    f1 = EmbeddedTT("Regular")
    f2 = EmbeddedTT("Bold")
    guides = []
    page2 = text_page2(f1, guides)
    page2 = "q 0.8 G 0.4 w %sS Q\n" % "".join(guides) + page2
    page3 = text_page3(f2)
    page4 = text_page4(f1)
    fonts = {"F1": f1.embed(doc, 40), "F2": f2.embed(doc, 41)}
    page2 = label(50, 770, "Text state operators, 18 pt embedded Liberation Sans; grey lines are the baselines", 9) + page2
    for content in (page2, page3, page4):
        doc.page(content, {"Font": fonts})
    return doc.write(path)


# ------------------------------------------------------------ report.pdf

REPORT_FONTS = {  # PostScript name: Foxit source
    "PdftoolsSerif": "FoxitSerif",
    "PdftoolsSerif-Bold": "FoxitSerifBold",
    "PdftoolsSerif-Italic": "FoxitSerifItalic",
    "PdftoolsMono": "FoxitFixed",
}

INTRO = [
    "Rendering a page means turning its content stream into pixels: the interpreter walks the operators, keeps "
    "the graphics state on a stack, builds paths and fills them with the current colour, decodes images, and "
    "draws glyphs from the fonts the document embeds. Each step has room for small differences, which is why "
    "two careful renderers rarely agree on every pixel of a page.",
    "This report compares the output of the new renderer with two established references at a resolution of "
    "100 dots per inch. A page counts as matching when the mean difference over all colour channels stays below "
    "a threshold and only a small share of its pixels differs by more than a quarter of the full range. "
    "Anti-aliased edges, font hinting and the rounding of image scaling account for most of the remaining noise.",
]

RESULTS = [
    "The table below lists the fixture files with their page counts and the agreement between the references. "
    "Values are averages over the pages of each file; the last column gives the share of pixels that differ "
    "by more than 64 levels in at least one channel.",
]

METHOD = [
    "Every fixture is generated from a short program that writes the PDF objects directly, so each feature can be "
    "exercised in isolation and the files stay small enough to keep in the repository. The generator is "
    "deterministic: running it twice produces identical bytes, which makes changes easy to review.",
    "Pages are rendered with anti-aliasing enabled in every renderer, since aliased edges would turn each outline "
    "into a line of differing pixels. When two renderers produce pages whose sizes differ by a single pixel, "
    "which happens when the page width in pixels is not a whole number, the common area is compared.",
]

STEPS = [
    "render each page with the candidate and with both references;",
    "crop the images to their common size and note any mismatch;",
    "compute the mean absolute difference and the share of differing pixels;",
    "compare both numbers with the limits for the page and report failures.",
]

CONCLUSION = [
    "Vector graphics and embedded fonts agree closely across renderers, while pages that depend on substituted "
    "fonts, smooth shadings or heavy image resampling show larger but stable differences. The thresholds for "
    "continuous integration are therefore set per page, a little above the disagreement between the two "
    "references, so that real regressions stand out without flagging the inherent noise.",
]

TABLE = [
    ("File", "Pages", "Mean", "Differing"),
    ("vector.pdf", "4", "0.41", "0.30 %"),
    ("color.pdf", "5", "0.87", "0.52 %"),
    ("images.pdf", "6", "1.92", "1.10 %"),
    ("text.pdf", "4", "3.15", "2.48 %"),
    ("fonts.pdf", "4", "0.62", "0.44 %"),
    ("transparency.pdf", "3", "1.08", "0.71 %"),
]

CODE = [
    "def compare(a, b, threshold):",
    "    diff = abs_diff(a, b)",
    "    mean = sum(diff) / len(diff)",
    "    over = count_over(diff, threshold)",
    "    return mean, 100.0 * over / pixels",
]


class PSWriter:
    """Lays out text with Foxit metrics and writes PostScript operators."""

    def __init__(self):
        self.out = []
        self.widths = {}
        for ps, src in REPORT_FONTS.items():
            top = foxit(src)
            self.widths[ps] = {}
            for code in range(32, 256):
                try:
                    ch = bytes([code]).decode("cp1252")
                except UnicodeDecodeError:
                    continue
                g = glyph_name(ch)
                if g in top.CharStrings:
                    self.widths[ps][code] = cff_glyph(top, g)[0]

    def width(self, font, size, text):
        return sum(self.widths[font].get(b, 500) for b in winansi(text)) * size / 1000.0

    def ps(self, line):
        self.out.append(line)

    def text(self, font, size, x, y, text):
        self.ps("/%s %s selectfont %s %s moveto %s show" % (font, num(size), num(x), num(y), pdf_string(winansi(text))))

    def paragraph(self, font, size, x, y, width, text, leading, indent=0):
        """Justified paragraph; returns the y below it."""
        words = text.split()
        lines = []
        cur = []
        for w in words:
            trial = " ".join(cur + [w])
            avail = width - (indent if not lines else 0)
            if cur and self.width(font, size, trial) > avail:
                lines.append(cur)
                cur = [w]
            else:
                cur.append(w)
        lines.append(cur)
        self.ps("/%s %s selectfont" % (font, num(size)))
        for i, ws in enumerate(lines):
            s = " ".join(ws)
            x0 = x + (indent if i == 0 else 0)
            avail = width - (indent if i == 0 else 0)
            if i < len(lines) - 1 and len(ws) > 1:
                extra = (avail - self.width(font, size, s)) / (len(ws) - 1)
                self.ps("%s %s moveto %s 0 32 %s widthshow" % (num(x0), num(y), num(round(extra, 3)),
                                                              pdf_string(winansi(s))))
            else:
                self.ps("%s %s moveto %s show" % (num(x0), num(y), pdf_string(winansi(s))))
            y -= leading
        return y

    def rule(self, x0, y0, x1, y1, width=0.5, gray=0):
        self.ps("%s setgray %s setlinewidth newpath %s %s moveto %s %s lineto stroke 0 setgray" % (
            num(gray), num(width), num(x0), num(y0), num(x1), num(y1)))

    def box(self, x, y, w, h, rgb):
        self.ps("%s setrgbcolor %s %s %s %s rectfill 0 setgray" % (" ".join(num(c) for c in rgb), num(x), num(y),
                                                                   num(w), num(h)))


def report_ps():
    w = PSWriter()
    left, right = 72, 540
    width = right - left
    serif, bold, ital, mono = "PdftoolsSerif", "PdftoolsSerif-Bold", "PdftoolsSerif-Italic", "PdftoolsMono"

    def footer(n):
        w.rule(left, 54, right, 54, 0.4, 0.5)
        w.text(ital, 8, left, 42, "Render comparison report")
        num_text = "Page %d of 2" % n
        w.text(serif, 8, right - w.width(serif, 8, num_text), 42, num_text)

    # page 1
    w.ps("%%Page: 1 1")
    w.text(bold, 22, left, 720, "Render Comparison Report")
    w.text(ital, 11, left, 700, "Fixtures, references and thresholds — a worked example")
    w.rule(left, 690, right, 690, 1.2)
    y = 662
    w.text(bold, 13, left, y, "1  Introduction")
    y -= 20
    for para in INTRO:
        y = w.paragraph(serif, 10.5, left, y, width, para, 13.5, indent=14) - 4
    y -= 10
    w.text(bold, 13, left, y, "2  Results")
    y -= 20
    for para in RESULTS:
        y = w.paragraph(serif, 10.5, left, y, width, para, 13.5, indent=14) - 4
    # table
    y -= 8
    cols = [left, left + 200, left + 280, left + 370, right]
    row_h = 17
    top = y + 4
    w.box(left, top - row_h, width, row_h, (0.85, 0.89, 0.95))
    for r, row in enumerate(TABLE):
        base = top - (r + 1) * row_h + 5
        for c, cell in enumerate(row):
            font = bold if r == 0 else (mono if c == 0 else serif)
            size = 9.5
            if c == 0:
                w.text(font, size, cols[c] + 6, base, cell)
            else:
                w.text(font, size, cols[c + 1] - 8 - w.width(font, size, cell), base, cell)
    bottom = top - len(TABLE) * row_h
    w.rule(left, top, right, top, 1)
    w.rule(left, top - row_h, right, top - row_h, 0.6)
    for r in range(2, len(TABLE)):
        w.rule(left, top - r * row_h, right, top - r * row_h, 0.3, 0.6)
    w.rule(left, bottom, right, bottom, 1)
    for x in cols[1:-1]:
        w.rule(x, top, x, bottom, 0.3, 0.6)
    w.text(ital, 9, left, bottom - 14, "Table 1. Illustrative values (made up for this example document).")
    # bar chart
    y = bottom - 40
    chart_h = 110
    w.rule(left + 30, y - chart_h, left + 30, y, 0.8)
    w.rule(left + 30, y - chart_h, left + 330, y - chart_h, 0.8)
    colours = [(0.25, 0.45, 0.75), (0.85, 0.45, 0.2), (0.3, 0.65, 0.35), (0.75, 0.25, 0.3), (0.5, 0.4, 0.7),
               (0.9, 0.75, 0.2)]
    for i, row in enumerate(TABLE[1:]):
        h = float(row[2]) / 3.5 * (chart_h - 10)
        bx = left + 45 + i * 47
        w.box(bx, y - chart_h, 32, h, colours[i])
        name = row[0].replace(".pdf", "")
        w.text(serif, 7, bx + 16 - w.width(serif, 7, name) / 2, y - chart_h - 10, name)
    for v in (1, 2, 3):
        ty = y - chart_h + v / 3.5 * (chart_h - 10)
        w.rule(left + 26, ty, left + 30, ty, 0.6)
        w.text(serif, 7, left + 14, ty - 2.5, str(v))
    w.text(ital, 9, left + 350, y - 40, "Figure 1. Mean difference")
    w.text(ital, 9, left + 350, y - 52, "per file (0–255 scale).")
    footer(1)
    w.ps("showpage")

    # page 2
    w.ps("%%Page: 2 2")
    y = 720
    w.text(bold, 13, left, y, "3  Method")
    y -= 20
    for para in METHOD:
        y = w.paragraph(serif, 10.5, left, y, width, para, 13.5, indent=14) - 4
    y -= 4
    w.text(serif, 10.5, left, y, "For every page the comparison script proceeds in four steps:")
    y -= 16
    for i, step in enumerate(STEPS):
        w.text(serif, 10.5, left + 14, y, "•")
        y = w.paragraph(serif, 10.5, left + 26, y, width - 26, step, 13.5) - 2
    y -= 8
    code_h = len(CODE) * 12 + 12
    w.box(left, y - code_h + 10, width, code_h, (0.94, 0.94, 0.94))
    w.rule(left, y + 10, left, y - code_h + 10, 2, 0.6)
    yy = y - 4
    for line in CODE:
        w.text(mono, 9, left + 10, yy, line)
        yy -= 12
    y = y - code_h - 6
    w.text(ital, 9, left, y, "Listing 1. The heart of the comparison, in outline.")
    y -= 28
    w.text(bold, 13, left, y, "4  Conclusion")
    y -= 20
    for para in CONCLUSION:
        y = w.paragraph(serif, 10.5, left, y, width, para, 13.5, indent=14) - 4
    footer(2)
    w.ps("showpage")

    # Font programs: only the glyphs this document uses, WinAnsi-encoded.
    used = {ps: set() for ps in REPORT_FONTS}
    current = None
    for line in w.out:
        if " selectfont" in line:
            current = line.split()[0][1:]
        if "(" in line and current:
            start = line.index("(")
            end = line.rindex(")")
            raw = line[start + 1:end]
            used[current].update(_ps_string_bytes(raw))
    header = ["%!PS-Adobe-3.0", "%%Title: Render comparison report", "%%Pages: 2", "%%BoundingBox: 0 0 612 792",
              "%%EndComments", "%%BeginProlog"]
    fonts = []
    for ps, src in REPORT_FONTS.items():
        top = foxit(src)
        enc = {}
        for code in sorted(used[ps] | {32}):
            g = glyph_name(bytes([code]).decode("cp1252"))
            if g in top.CharStrings:
                enc[code] = g
        data, _, _, _ = type1_program(top, list(enc.values()), enc, ps, hex_eexec=True,
                                      info={"fixed": src == "FoxitFixed"})
        fonts.append(data.decode("latin-1"))
    body = ["%%EndProlog", "%%BeginSetup", "<< /PageSize [612 792] >> setpagedevice",
            "[ /Title (Render comparison report) /Author (pdftools fixtures) /DOCINFO pdfmark", "%%EndSetup"]
    return "\n".join(header) + "\n" + "".join(fonts) + "\n".join(body + w.out + ["%%EOF", ""])


def _ps_string_bytes(raw):
    """Byte values of a string body written by pdf_string()."""
    out = set()
    i = 0
    while i < len(raw):
        c = raw[i]
        if c == "\\":
            nxt = raw[i + 1]
            if nxt.isdigit():
                out.add(int(raw[i + 1:i + 4], 8))
                i += 4
                continue
            out.add(ord(nxt))
            i += 2
            continue
        out.add(ord(c))
        i += 1
    return out


def build_report_pdf(path):
    ps = report_ps()
    with tempfile.TemporaryDirectory() as tmp:
        src = os.path.join(tmp, "report.ps")
        with open(src, "w", encoding="latin-1") as fh:
            fh.write(ps)
        env = dict(os.environ, SOURCE_DATE_EPOCH="1700000000")
        subprocess.run(["gs", "-q", "-dNOPAUSE", "-dBATCH", "-dSAFER", "-sDEVICE=pdfwrite", "-dCompatibilityLevel=1.7",
                        "-dOmitInfoDate", "-dOmitID", "-dOmitXMP", "-dAutoRotatePages=/None",
                        "-sOutputFile=" + path, src], check=True, env=env)
    return path


def build(outdir):
    paths = [build_text_pdf(os.path.join(outdir, "text.pdf")),
             build_fonts_pdf(os.path.join(outdir, "fonts.pdf")),
             build_report_pdf(os.path.join(outdir, "report.pdf"))]
    return paths


if __name__ == "__main__":
    build(os.path.dirname(os.path.abspath(__file__)))
