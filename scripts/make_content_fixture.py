#!/usr/bin/env python3
"""Generate tests/fixtures/content/edit.pdf for the page content editor
(pdftools content, the editor's "Edit content" tool). Python stdlib only.

Page 1 is laid out like a typical office form:
  - a logo: a marked-content sequence of filled paths in q..Q blocks whose
    outer q is closed only in the next sequence (as Acrobat writes it)
  - a three-line title in one tagged text object (one marked-content
    sequence per line), in an embedded TrueType subset of Liberation Sans
    Bold that has outlines only for the title's characters
  - address lines and a two-line paragraph in Helvetica (not embedded)
  - a grey heading bar, rules drawn as q 1 0 0 1 x y cm ... S Q, labels,
    checkboxes with Yes/No, a label and value on one baseline
  - an image XObject, an inline image and a form XObject stamp
Page 2 has /Rotate 90 and a MediaBox that does not start at 0 0.

Liberation Sans (GPLv2 with the font embedding exception) comes from
src/server/assets/pdfjs/standard_fonts; the subset keeps the outlines of
the glyphs the title uses and empties the others.

Usage: python3 scripts/make_content_fixture.py [out.pdf]
"""
import os
import struct
import sys
import zlib

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
OUT = sys.argv[1] if len(sys.argv) > 1 else os.path.join(ROOT, "tests", "fixtures", "content", "edit.pdf")
FONT = os.path.join(ROOT, "src", "server", "assets", "pdfjs", "standard_fonts", "LiberationSans-Bold.ttf")

TITLE = ["Example Health Plan", "Service Request", "Order Form"]


# ------------------------------------------------------------- TrueType

def tables(data):
    n = struct.unpack(">H", data[4:6])[0]
    out = {}
    for i in range(n):
        tag, _, off, length = struct.unpack(">4sIII", data[12 + 16 * i:28 + 16 * i])
        out[tag.decode("latin-1")] = data[off:off + length]
    return out


def cmap31(t):
    """Unicode -> glyph id from the (3,1) format 4 subtable."""
    c = t["cmap"]
    n = struct.unpack(">H", c[2:4])[0]
    for i in range(n):
        pid, eid, off = struct.unpack(">HHI", c[4 + 8 * i:12 + 8 * i])
        if (pid, eid) != (3, 1):
            continue
        s = c[off:]
        assert struct.unpack(">H", s[0:2])[0] == 4
        segs = struct.unpack(">H", s[6:8])[0] // 2
        ends = struct.unpack(">%dH" % segs, s[14:14 + 2 * segs])
        p = 16 + 2 * segs
        starts = struct.unpack(">%dH" % segs, s[p:p + 2 * segs])
        deltas = struct.unpack(">%dh" % segs, s[p + 2 * segs:p + 4 * segs])
        ro_at = p + 4 * segs
        ros = struct.unpack(">%dH" % segs, s[ro_at:ro_at + 2 * segs])
        out = {}
        for k in range(segs):
            for ch in range(starts[k], min(ends[k], 0xFFFE) + 1):
                if ros[k] == 0:
                    g = (ch + deltas[k]) & 0xFFFF
                else:
                    at = ro_at + 2 * k + ros[k] + 2 * (ch - starts[k])
                    g = struct.unpack(">H", s[at:at + 2])[0]
                    if g:
                        g = (g + deltas[k]) & 0xFFFF
                if g:
                    out[ch] = g
        return out
    raise ValueError("no (3,1) cmap")


def subset(data, chars):
    """The font with empty outlines for every glyph `chars` do not need."""
    t = tables(data)
    long_loca = struct.unpack(">h", t["head"][50:52])[0] == 1
    nglyphs = struct.unpack(">H", t["maxp"][4:6])[0]
    if long_loca:
        loca = struct.unpack(">%dI" % (nglyphs + 1), t["loca"][:4 * (nglyphs + 1)])
    else:
        loca = [2 * v for v in struct.unpack(">%dH" % (nglyphs + 1), t["loca"][:2 * (nglyphs + 1)])]
    glyf = t["glyf"]
    cmap = cmap31(t)
    keep = {0} | {cmap[ord(c)] for c in chars if ord(c) in cmap}
    todo = list(keep)
    while todo:  # components of composite glyphs
        g = todo.pop()
        d = glyf[loca[g]:loca[g + 1]]
        if len(d) < 10 or struct.unpack(">h", d[0:2])[0] >= 0:
            continue
        p = 10
        while True:
            flags, comp = struct.unpack(">HH", d[p:p + 4])
            if comp not in keep:
                keep.add(comp)
                todo.append(comp)
            p += 4 + (4 if flags & 1 else 2)
            p += 2 if flags & 8 else 4 if flags & 0x40 else 8 if flags & 0x80 else 0
            if not flags & 0x20:
                break
    new_glyf = bytearray()
    new_loca = []
    for g in range(nglyphs):
        new_loca.append(len(new_glyf))
        if g in keep:
            new_glyf += glyf[loca[g]:loca[g + 1]]
            while len(new_glyf) % 4:
                new_glyf += b"\0"
    new_loca.append(len(new_glyf))
    t["glyf"] = bytes(new_glyf)
    t["loca"] = struct.pack(">%dI" % len(new_loca), *new_loca)
    head = bytearray(t["head"])
    head[50:52] = struct.pack(">h", 1)
    head[8:12] = b"\0\0\0\0"
    t["head"] = bytes(head)
    t["post"] = struct.pack(">I", 0x00030000) + t["post"][4:32]
    for tag in ("GPOS", "GSUB", "GDEF", "kern", "DSIG", "hdmx", "LTSH", "VDMX", "gasp", "FFTM", "PCLT"):
        t.pop(tag, None)
    tags = sorted(t)
    out = bytearray(struct.pack(">IHHHH", 0x00010000, len(tags), 16 * 8, 4, len(tags) * 16 - 128))
    off = 12 + 16 * len(tags)
    body = bytearray()
    for tag in tags:
        d = t[tag]
        csum = sum(struct.unpack(">%dI" % ((len(d) + 3) // 4), d + b"\0" * (-len(d) % 4))) & 0xFFFFFFFF
        out += struct.pack(">4sIII", tag.encode("latin-1"), csum, off + len(body), len(d))
        body += d + b"\0" * (-len(d) % 4)
    return bytes(out + body), t, cmap


def advance_widths(t, cmap, first, last):
    upem = struct.unpack(">H", t["head"][18:20])[0]
    nhm = struct.unpack(">H", t["hhea"][34:36])[0]
    hmtx = t["hmtx"]
    out = []
    for code in range(first, last + 1):
        g = cmap.get(code, 0)
        g = min(g, nhm - 1)
        aw = struct.unpack(">H", hmtx[4 * g:4 * g + 2])[0]
        out.append(round(aw * 1000 / upem))
    return out


# ------------------------------------------------------------- PDF

objs = {}


def obj(n, body):
    objs[n] = body.encode("latin-1") if isinstance(body, str) else body


def stream(n, d, data, compress=True):
    if isinstance(data, str):
        data = data.encode("latin-1")
    if compress:
        data = zlib.compress(data, 9)
        d += " /Filter /FlateDecode"
    objs[n] = ("<< %s /Length %d >>\nstream\n" % (d, len(data))).encode("latin-1") + data + b"\nendstream"


def pstr(s):
    return "(" + s.replace("\\", "\\\\").replace("(", "\\(").replace(")", "\\)") + ")"


def circle(cx, cy, r):
    k = 0.5523 * r
    return ("%g %g m %g %g %g %g %g %g c %g %g %g %g %g %g c %g %g %g %g %g %g c %g %g %g %g %g %g c h" % (
        cx + r, cy, cx + r, cy + k, cx + k, cy + r, cx, cy + r,
        cx - k, cy + r, cx - r, cy + k, cx - r, cy,
        cx - r, cy - k, cx - k, cy - r, cx, cy - r,
        cx + k, cy - r, cx + r, cy - k, cx + r, cy))


def main():
    font_data, t, cmap = subset(open(FONT, "rb").read(), "".join(TITLE))
    widths = advance_widths(t, cmap, 32, 126)

    # 1 catalog, 2 pages, 3 page 1, 4 content 1, 5 Helvetica, 6 title font,
    # 7 descriptor, 8 font file, 9 image, 10 stamp form, 11 page 2,
    # 12 content 2, 13 Times
    obj(1, "<< /Type /Catalog /Pages 2 0 R /MarkInfo << /Marked true >> >>")
    obj(2, "<< /Type /Pages /Kids [3 0 R 11 0 R] /Count 2 >>")
    obj(3, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Contents 4 0 R "
           "/Resources << /Font << /F1 5 0 R /T1 6 0 R /F2 13 0 R >> /XObject << /Im1 9 0 R /Fm1 10 0 R >> "
           "/ExtGState << /GS0 << /Type /ExtGState /ca 1 /CA 1 >> >> >> >>")
    obj(5, "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>")
    obj(13, "<< /Type /Font /Subtype /Type1 /BaseFont /Times-Roman /Encoding /WinAnsiEncoding >>")
    obj(6, "<< /Type /Font /Subtype /TrueType /BaseFont /PTFIXT+LiberationSans-Bold /FirstChar 32 /LastChar 126 "
           "/Widths [%s] /Encoding /WinAnsiEncoding /FontDescriptor 7 0 R >>" % " ".join(str(w) for w in widths))
    obj(7, "<< /Type /FontDescriptor /FontName /PTFIXT+LiberationSans-Bold /Flags 32 /FontBBox [-184 -300 1062 1033] "
           "/ItalicAngle 0 /Ascent 905 /Descent -212 /CapHeight 729 /StemV 140 /FontWeight 700 /FontFile2 8 0 R >>")
    stream(8, "/Length1 %d" % len(font_data), font_data)
    # A 4x4 RGB gradient.
    px = b"".join(bytes((40 + 50 * x, 90 + 30 * y, 200 - 30 * x)) for y in range(4) for x in range(4))
    stream(9, "/Type /XObject /Subtype /Image /Width 4 /Height 4 /ColorSpace /DeviceRGB /BitsPerComponent 8", px)
    stream(10, "/Type /XObject /Subtype /Form /BBox [0 0 100 40]",
           "q 0.8 0 0 RG 2 w 1 1 98 38 re S BT /F1 14 Tf 0.8 0 0 rg 12 14 Td (APPROVED) Tj ET Q")

    c = []
    # Logo: the outer q opens in this sequence and closes in the next one.
    c.append("/Artifact <</Type /Pagination /Subtype /Header>> BDC")
    c.append("q 0 0 612 792 re W n")
    c.append("q 1 0 0 1 40 712 cm 0.1 0.3 0.6 rg 0 0 m 60 0 l 80 30 l 40 56 l 0 40 l h f Q")
    c.append("0 0 0 0 k /GS0 gs")
    c.append("q 1 0 0 1 40 712 cm %s f Q" % circle(40, 26, 14))
    c.append("0 0 0 1 K 1.5 w")
    c.append("q 1 0 0 1 40 712 cm 4 4 m 76 4 l S Q")
    c.append("EMC")
    c.append("/P <</MCID 0>> BDC Q")
    y = 762
    for line in ("Example Health Department", "Office of Services", "www.example.org"):
        c.append("BT /F1 8 Tf 1 0 0 1 140 %d Tm %s Tj ET" % (y, pstr(line)))
        y -= 14
    c.append("EMC")
    c.append("q 0.5 w 0 0 0 RG 1 0 0 1 300 704 cm 0 0 m 0 70 l S Q")
    # Title: one text object, a marked-content sequence per line, 1 Tf scaled by Tm.
    c.append("BT")
    c.append("/H1 <</MCID 1>> BDC /T1 1 Tf 18 0 0 18 312 756 Tm %s Tj EMC" % pstr(TITLE[0]))
    c.append("/H1 <</MCID 2>> BDC 0 -1.333 TD %s Tj EMC" % pstr(TITLE[1]))
    c.append("/H1 <</MCID 3>> BDC T* %s Tj EMC" % pstr(TITLE[2]))
    c.append("ET")
    c.append("BT /F2 12 Tf 14 TL 49.5 684 Td (This form is completed by the provider and reviewed by the member's) Tj "
             "T* (doctor before the request is approved.) Tj ET")
    # Heading bar and rules.
    c.append("q 0.88 g 25 636 562 22 re f Q")
    c.append("BT /F1 11 Tf 40.5 643 Td (Member Information) Tj ET")
    rows = ["Member's Name", "ID Number", "Address", "Telephone"]
    y = 613
    for label in rows:
        c.append("q 0.5 w 0 0 0 RG 1 0 0 1 36 %g cm 0 0 m 541.95 0 l S Q" % (y - 5))
        c.append("BT /F1 10 Tf 40.5 %g Td %s Tj ET" % (y, pstr(label)))
        y -= 23
    # Label and value on one baseline, far apart: two lines.
    c.append("BT /F1 10 Tf 40.5 %g Td [(Date of Birth) -24000] TJ (01/02/1990) Tj ET" % y)
    y -= 30
    # Checkboxes.
    for x, label in ((300, "Yes"), (352, "No")):
        c.append("q 0.75 w 0 0 0 RG %g %g 10 10 re S Q" % (x, y))
        c.append("BT /F1 10 Tf %g %g Td %s Tj ET" % (x + 14, y + 1, pstr(label)))
    c.append("BT /F1 10 Tf 54 %g Td (Help needed with daily activities?) Tj ET" % (y + 1))
    # Images and a stamp.
    c.append("q 60 0 0 60 500 80 cm /Im1 Do Q")
    c.append("q 30 0 0 30 420 80 cm BI /W 2 /H 2 /CS /G /BPC 8 ID \x20\x80\xc0\xff EI Q")
    c.append("q 1 0 0 1 40 80 cm /Fm1 Do Q")
    stream(4, "", "\n".join(c) + "\n")

    obj(11, "<< /Type /Page /Parent 2 0 R /MediaBox [50 50 662 842] /Rotate 90 /Contents 12 0 R "
            "/Resources << /Font << /F1 5 0 R >> >> >>")
    stream(12, "", "q 0.2 0.5 0.2 rg 100 100 120 60 re f Q\n"
                   "BT /F1 16 Tf 100 700 Td (Rotated page) Tj ET\n"
                   "BT /F1 10 Tf 0 1 -1 0 400 300 Tm (Upward text) Tj ET\n")

    out = bytearray(b"%PDF-1.7\n%\xe2\xe3\xcf\xd3\n")
    offsets = {}
    for n in sorted(objs):
        offsets[n] = len(out)
        out += b"%d 0 obj\n" % n + objs[n] + b"\nendobj\n"
    size = max(objs) + 1
    xref = len(out)
    out += b"xref\n0 %d\n0000000000 65535 f \n" % size
    for n in range(1, size):
        out += b"%010d 00000 n \n" % offsets[n]
    out += b"trailer\n<< /Size %d /Root 1 0 R /ID [<5054434F4E54454E54> <5054434F4E54454E54>] >>\nstartxref\n%d\n%%%%EOF\n" % (size, xref)
    os.makedirs(os.path.dirname(OUT), exist_ok=True)
    with open(OUT, "wb") as fh:
        fh.write(out)


if __name__ == "__main__":
    main()
