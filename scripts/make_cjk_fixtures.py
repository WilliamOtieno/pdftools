#!/usr/bin/env python3
"""Generate tests/fixtures/cjk/: PDFs with CJK fonts that have no ToUnicode
CMap, and the text each should extract to.

  cid-h.pdf, cid-v.pdf  non-embedded CIDFontType0 fonts of the Adobe-Japan1,
      -GB1, -CNS1 and -Korea1 collections, one page per collection: a line
      (cid-h) or column (cid-v) of text per predefined CMap of ISO 32000-1
      table 118, plus Identity-H/V.
  truetype.pdf  a subset of Noto Sans JP, embedded without an Adobe
      ordering: CIDFontType2 with Identity-H, with a CIDToGIDMap stream, with
      Identity-V, and as a symbolic simple TrueType font.
  cff-ros.pdf  a CID-keyed CFF font whose ROS is Adobe-Japan1 while its
      CIDSystemInfo says Adobe-Identity.
  *.txt  the expected text: one line per line or column, each page ended by
      a form feed, as `pdftools text` writes it.

Codes and expected text come from Adobe's CMaps and CID -> Unicode maps,
read by gen_cjk_tables.py (same pinned archives). The expected text reads
each code the way poppler does: code -> CID through the full CMap, then the
CID's Unicode.

The subset font, NotoSansJP-subset.ttf, is committed. --subset remakes it
from the pinned Noto Sans JP (SIL Open Font License 1.1, OFL.txt), which
needs fontTools (the committed subset was made with fonttools 4.69.1).

usage: python3 scripts/make_cjk_fixtures.py [--cache DIR] [--subset]
"""
import hashlib
import os
import struct
import sys
import tempfile
import urllib.request
import zlib

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import gen_cjk_tables as tables  # noqa: E402

OUT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "tests", "fixtures", "cjk")
NOTO_COMMIT = "66a36c8c94b1a5d992ee4e7f392fccfe4945767c"
NOTO_URL = "https://raw.githubusercontent.com/google/fonts/%s/ofl/notosansjp/" % NOTO_COMMIT
NOTO = [
    ("NotoSansJP%5Bwght%5D.ttf", "c2f3b4d463500a2ddcd3849cded1fceeb9fd6d1c32e6cbecd568453ba50fc68f"),
    ("OFL.txt", "1c05c68c34f9708415aada51f17e1b0092d2cea709bf4a94cd38114f9e73d7d9"),
]

# Per collection: sample text, CJK only and with Latin letters (used when
# the CMap can encode them), the CMaps, and a font name of the Adobe Asian
# font packs.
SAMPLES = {
    "Japan1": ("日本語のテキスト抽出、「縦書き」テスト。", "PDF日本語テキスト、「抽出」。", "HeiseiMin-W3"),
    "GB1": ("中文文本提取，“竖排”测试。", "PDF中文文本，“提取”测试。", "STSong-Light"),
    "CNS1": ("中文文字擷取，「直書」測試。", "PDF中文文字，「擷取」測試。", "MSung-Light"),
    "Korea1": ("한국어텍스트추출，「세로쓰기」시험。", "PDF한국어텍스트，「추출」시험。", "HYSMyeongJo-Medium"),
}
CMAPS_H = {
    "Japan1": "90ms-RKSJ-H 90msp-RKSJ-H 83pv-RKSJ-H 90pv-RKSJ-H Add-RKSJ-H Ext-RKSJ-H EUC-H H "
    "UniJIS-UCS2-H UniJIS-UCS2-HW-H UniJIS-UTF16-H Identity-H",
    "GB1": "GB-EUC-H GBpc-EUC-H GBK-EUC-H GBKp-EUC-H GBK2K-H UniGB-UCS2-H UniGB-UTF16-H Identity-H",
    "CNS1": "B5pc-H ETen-B5-H ETenms-B5-H HKscs-B5-H CNS-EUC-H UniCNS-UCS2-H UniCNS-UTF16-H Identity-H",
    "Korea1": "KSC-EUC-H KSCms-UHC-H KSCms-UHC-HW-H KSCpc-EUC-H UniKS-UCS2-H UniKS-UTF16-H Identity-H",
}
CMAPS_V = {
    "Japan1": "90ms-RKSJ-V 90msp-RKSJ-V Add-RKSJ-V Ext-RKSJ-V EUC-V V UniJIS-UCS2-V UniJIS-UCS2-HW-V "
    "UniJIS-UTF16-V Identity-V",
    "GB1": "GB-EUC-V GBpc-EUC-V GBK-EUC-V GBKp-EUC-V GBK2K-V UniGB-UCS2-V UniGB-UTF16-V Identity-V",
    "CNS1": "B5pc-V ETen-B5-V ETenms-B5-V HKscs-B5-V CNS-EUC-V UniCNS-UCS2-V UniCNS-UTF16-V Identity-V",
    "Korea1": "KSC-EUC-V KSCms-UHC-V KSCms-UHC-HW-V UniKS-UCS2-V UniKS-UTF16-V Identity-V",
}
BLANKS = {0x20, 0x09, 0xA0, 0x2002, 0x2003, 0x2009}


class Pdf:
    def __init__(self):
        self.objs = []

    def add(self, body):
        self.objs.append(body.encode("latin-1") if isinstance(body, str) else body)
        return len(self.objs)

    def stream(self, data, extra=""):
        if isinstance(data, str):
            data = data.encode("latin-1")
        z = zlib.compress(data, 9)
        return self.add(b"<< %s /Filter /FlateDecode /Length %d >>\nstream\n" % (extra.encode(), len(z)) + z + b"\nendstream")

    def write(self, path, pages):
        """pages: [(content bytes, {font name: obj number})]"""
        kids = []
        pages_num = len(self.objs) + 2 * len(pages) + 1
        for data, fonts in pages:
            c = self.stream(data)
            res = " ".join("/%s %d 0 R" % (k, v) for k, v in fonts.items())
            kids.append(self.add("<< /Type /Page /Parent %d 0 R /MediaBox [0 0 612 792] /Contents %d 0 R "
                                 "/Resources << /Font << %s >> >> >>" % (pages_num, c, res)))
        assert self.add("<< /Type /Pages /Kids [%s] /Count %d >>" % (" ".join("%d 0 R" % k for k in kids), len(kids))) == pages_num
        root = self.add("<< /Type /Catalog /Pages %d 0 R >>" % pages_num)
        out = bytearray(b"%PDF-1.7\n%\xe2\xe3\xcf\xd3\n")
        offsets = []
        for i, body in enumerate(self.objs):
            offsets.append(len(out))
            out += b"%d 0 obj\n" % (i + 1) + body + b"\nendobj\n"
        xref = len(out)
        out += b"xref\n0 %d\n0000000000 65535 f \n" % (len(self.objs) + 1)
        for o in offsets:
            out += b"%010d 00000 n \n" % o
        out += b"trailer\n<< /Size %d /Root %d 0 R >>\nstartxref\n%d\n%%%%EOF\n" % (len(self.objs) + 1, root, xref)
        with open(path, "wb") as f:
            f.write(out)


def hexstr(b):
    return "<" + b.hex().upper() + ">"


def widths(cids, width_of):
    """A /W array giving `width_of(cid)` for the CIDs whose width is not 1000."""
    items = ["%d [%d]" % (c, width_of(c)) for c in sorted(set(cids)) if width_of(c) != 1000]
    return "[" + " ".join(items) + "]"


def text_of(cps):
    """How `pdftools text` writes a glyph's Unicode."""
    if not cps:
        return ""
    if len(cps) == 1 and cps[0] in BLANKS:
        return " "
    return "".join(chr(c) for c in cps)


class Collection:
    def __init__(self, name, folder, uni_prefix, res, maps):
        self.name = name
        self.res = res
        self.folder = folder
        ucs2 = tables.parse_cmap(maps["pdf2unicode/Adobe-%s-UCS2" % name])
        utf32_h = tables.parse_cmap(res["%s/CMap/%s-UTF32-H" % (folder, uni_prefix)])
        utf32_v = tables.parse_cmap(res["%s/CMap/%s-UTF32-V" % (folder, uni_prefix)])
        self.cid2uni = tables.cid_to_unicode(ucs2, utf32_h)
        self.inverse = {}
        for cid, cps in sorted(self.cid2uni.items()):
            if len(cps) == 1:
                self.inverse.setdefault(cps[0], []).append(cid)
        self.utf32 = {"H": {code: cid for (_, code), cid in utf32_h.cids.items()}}
        self.utf32["V"] = {**self.utf32["H"], **{code: cid for (_, code), cid in utf32_v.cids.items()}}
        self.cmaps = {}

    def full(self, name):
        if name not in self.cmaps:
            self.cmaps[name] = tables.parse_cmap(self.res["%s/CMap/%s" % (self.folder, name)])
            m = self.cmaps[name]
            if m.parent:
                self.full(m.parent)
        return tables.full_map(name, self.cmaps)

    def encode(self, cmap, text):
        """Codes and CIDs of `text` in `cmap`, or None if it cannot be encoded."""
        wmode = "V" if cmap == "V" or cmap.endswith("-V") else "H"
        codes, cids = [], []
        if cmap.startswith("Identity"):
            for ch in text:
                cid = self.utf32[wmode].get(ord(ch))
                if cid is None:
                    return None
                codes.append(struct.pack(">H", cid))
                cids.append(cid)
            return codes, cids
        full = self.full(cmap)
        if cmap.startswith("Uni"):
            for ch in text:
                b = ch.encode("utf-16-be")
                cid = full.get((len(b), int.from_bytes(b, "big")))
                if cid is None or ("UCS2" in cmap and len(b) != 2):
                    return None
                codes.append(b)
                cids.append(cid)
            return codes, cids
        by_cid = {}
        for (n, code), cid in sorted(full.items()):
            by_cid.setdefault(cid, (n, code))
        for ch in text:
            want = [self.utf32[wmode].get(ord(ch))] + self.inverse.get(ord(ch), [])
            hit = next((by_cid[c] for c in want if c in by_cid), None)
            if hit is None:
                return None
            n, code = hit
            codes.append(code.to_bytes(n, "big"))
            cids.append(full[(n, code)])
        return codes, cids

    def expected(self, cids):
        return "".join(text_of(self.cid2uni.get(c)) for c in cids)


def cid_pages(pdf, colls, vertical):
    pages = []
    expected = []
    for coll in colls.values():
        name = coll.name
        cjk_only, mixed, base_font = SAMPLES[name]
        cmaps = (CMAPS_V if vertical else CMAPS_H)[name].split()
        content = []
        fonts = {}
        lines = []
        desc = pdf.add("<< /Type /FontDescriptor /FontName /%s /Flags 6 /FontBBox [-150 -150 1100 1100] "
                       "/ItalicAngle 0 /Ascent 880 /Descent -120 /CapHeight 700 /StemV 80 >>" % base_font)
        for i, cmap in enumerate(cmaps):
            enc = coll.encode(cmap, mixed) or coll.encode(cmap, cjk_only)
            if enc is None:
                sys.exit("%s: cannot encode the sample text" % cmap)
            codes, cids = enc
            ascii_cids = [c for c in cids if coll.cid2uni.get(c, [0])[0] < 0x80]
            w = widths(cids, lambda c: 500 if c in ascii_cids else 1000)
            cidfont = pdf.add("<< /Type /Font /Subtype /CIDFontType0 /BaseFont /%s /CIDSystemInfo << /Registry (Adobe) "
                              "/Ordering (%s) /Supplement 0 >> /FontDescriptor %d 0 R /DW 1000 /W %s >>"
                              % (base_font, name, desc, w))
            font = pdf.add("<< /Type /Font /Subtype /Type0 /BaseFont /%s-%s /Encoding /%s /DescendantFonts [%d 0 R] >>"
                           % (base_font, cmap, cmap, cidfont))
            fonts["F%d" % i] = font
            if vertical:
                content.append("BT /F%d 14 Tf 1 0 0 1 %d 760 Tm %s Tj ET" % (i, 560 - 30 * i, hexstr(b"".join(codes))))
            else:
                content.append("BT /F%d 14 Tf 1 0 0 1 40 %d Tm %s Tj ET" % (i, 750 - 26 * i, hexstr(b"".join(codes))))
            lines.append(coll.expected(cids))
        pages.append(("\n".join(content).encode(), fonts))
        expected.append("\n".join(lines) + "\n\f")
    return pages, "".join(expected)


def fetch_noto(cache):
    out = {}
    for name, sha in NOTO:
        path = os.path.join(cache, "noto-" + NOTO_COMMIT[:12] + "-" + name.replace("%5B", "[").replace("%5D", "]"))
        if not os.path.exists(path):
            print("downloading", NOTO_URL + name, file=sys.stderr)
            with urllib.request.urlopen(NOTO_URL + name) as r:
                data = r.read()
            with open(path, "wb") as f:
                f.write(data)
        data = open(path, "rb").read()
        if hashlib.sha256(data).hexdigest() != sha:
            sys.exit("%s: SHA-256 mismatch" % path)
        out[name] = data
    return out


TT_TEXT = "一二三日本語のテキスト抽出"
# Kangxi radicals that share a glyph with 一 and 日: extraction must
# prefer the unified ideographs.
TT_EXTRA = "⼀⽇"


def make_subset(cache):
    from fontTools import subset
    from fontTools.ttLib import TTFont
    from fontTools.ttLib.tables._c_m_a_p import cmap_format_4
    from fontTools.varLib import instancer

    files = fetch_noto(cache)
    tmp = os.path.join(cache, "noto-full.ttf")
    with open(tmp, "wb") as f:
        f.write(files["NotoSansJP%5Bwght%5D.ttf"])
    font = TTFont(tmp)
    font = instancer.instantiateVariableFont(font, {"wght": 400})
    opts = subset.Options()
    opts.layout_features = []
    opts.name_IDs = [0, 13, 14]
    opts.notdef_outline = True
    opts.glyph_names = False
    opts.hinting = False
    sub = subset.Subsetter(opts)
    sub.populate(unicodes=[ord(c) for c in TT_TEXT + TT_EXTRA])
    sub.subset(font)
    # A new name (the Reserved Font Name rules of the OFL), and a (3,0)
    # symbol cmap for the simple-font case: code 0x21 + i is glyph i + 1.
    names = font["name"]
    for nid, value in [(1, "CJK Test Subset"), (2, "Regular"), (4, "CJK Test Subset Regular"), (6, "CJKTestSubset-Regular")]:
        names.setName(value, nid, 3, 1, 0x409)
    sym = cmap_format_4(4)
    sym.platformID, sym.platEncID, sym.language = 3, 0, 0
    order = font.getGlyphOrder()
    sym.cmap = {0xF021 + i: g for i, g in enumerate(order[1:])}
    font["cmap"].tables = [t for t in font["cmap"].tables if t.platformID == 3] + [sym]
    path = os.path.join(OUT, "NotoSansJP-subset.ttf")
    font.save(path)
    with open(os.path.join(OUT, "OFL.txt"), "wb") as f:
        f.write(files["OFL.txt"])


def sfnt_tables(data):
    n = struct.unpack(">H", data[4:6])[0]
    out = {}
    for i in range(n):
        tag, _, off, length = struct.unpack(">4sIII", data[12 + 16 * i:28 + 16 * i])
        out[tag.decode()] = data[off:off + length]
    return out


def best_cmap(t):
    """Unicode -> glyph id from the (3,1) format 4 subtable."""
    cm = t["cmap"]
    n = struct.unpack(">H", cm[2:4])[0]
    for i in range(n):
        pid, eid, off = struct.unpack(">HHI", cm[4 + 8 * i:12 + 8 * i])
        if (pid, eid) != (3, 1):
            continue
        sub = cm[off:]
        segs = struct.unpack(">H", sub[6:8])[0] // 2
        ends = struct.unpack(">%dH" % segs, sub[14:14 + 2 * segs])
        starts = struct.unpack(">%dH" % segs, sub[16 + 2 * segs:16 + 4 * segs])
        deltas = struct.unpack(">%dh" % segs, sub[16 + 4 * segs:16 + 6 * segs])
        ro = 16 + 6 * segs
        offs = struct.unpack(">%dH" % segs, sub[ro:ro + 2 * segs])
        m = {}
        for s in range(segs):
            for c in range(starts[s], ends[s] + 1):
                if c == 0xFFFF:
                    continue
                if offs[s] == 0:
                    g = (c + deltas[s]) & 0xFFFF
                else:
                    p = ro + 2 * s + offs[s] + 2 * (c - starts[s])
                    g = struct.unpack(">H", sub[p:p + 2])[0]
                    g = (g + deltas[s]) & 0xFFFF if g else 0
                if g:
                    m[c] = g
        return m
    sys.exit("subset font has no (3,1) cmap")


def truetype_pdf():
    data = open(os.path.join(OUT, "NotoSansJP-subset.ttf"), "rb").read()
    t = sfnt_tables(data)
    cmap = best_cmap(t)
    upem = struct.unpack(">H", t["head"][18:20])[0]
    nhm = struct.unpack(">H", t["hhea"][34:36])[0]

    def adv(g):
        g = min(g, nhm - 1)
        return round(struct.unpack(">H", t["hmtx"][4 * g:4 * g + 2])[0] * 1000 / upem)

    gids = [cmap[ord(c)] for c in TT_TEXT]
    pdf = Pdf()
    ff = pdf.stream(data, "/Length1 %d" % len(data))
    desc = pdf.add("<< /Type /FontDescriptor /FontName /AAAAAA+CJKTestSubset-Regular /Flags 4 /FontBBox [-500 -300 1500 1200] "
                   "/ItalicAngle 0 /Ascent 880 /Descent -120 /CapHeight 733 /StemV 80 /FontFile2 %d 0 R >>" % ff)

    def type0(enc, cid_of, extra=""):
        w = "[" + " ".join("%d [%d]" % (cid_of(g), adv(g)) for g in sorted(set(gids))) + "]"
        cf = pdf.add("<< /Type /Font /Subtype /CIDFontType2 /BaseFont /AAAAAA+CJKTestSubset-Regular /CIDSystemInfo "
                     "<< /Registry (Adobe) /Ordering (Identity) /Supplement 0 >> /FontDescriptor %d 0 R /DW 1000 /W %s %s >>"
                     % (desc, w, extra))
        return pdf.add("<< /Type /Font /Subtype /Type0 /BaseFont /AAAAAA+CJKTestSubset-Regular /Encoding /%s "
                       "/DescendantFonts [%d 0 R] >>" % (enc, cf))

    pages = []
    # 1. Identity-H, CID = glyph id.
    f1 = type0("Identity-H", lambda g: g)
    codes = b"".join(struct.pack(">H", g) for g in gids)
    pages.append((("BT /F1 16 Tf 1 0 0 1 40 700 Tm %s Tj ET" % hexstr(codes)).encode(), {"F1": f1}))
    # 2. A CIDToGIDMap stream: CID = glyph id + 100.
    m = bytearray(2 * (max(gids) + 101))
    for g in gids:
        m[2 * (g + 100):2 * (g + 101)] = struct.pack(">H", g)
    gmap = pdf.stream(bytes(m))
    f2 = type0("Identity-H", lambda g: g + 100, "/CIDToGIDMap %d 0 R" % gmap)
    codes = b"".join(struct.pack(">H", g + 100) for g in gids)
    pages.append((("BT /F1 16 Tf 1 0 0 1 40 700 Tm %s Tj ET" % hexstr(codes)).encode(), {"F1": f2}))
    # 3. Identity-V: one column.
    f3 = type0("Identity-V", lambda g: g)
    codes = b"".join(struct.pack(">H", g) for g in gids)
    pages.append((("BT /F1 16 Tf 1 0 0 1 300 760 Tm %s Tj ET" % hexstr(codes)).encode(), {"F1": f3}))
    # 4. Symbolic simple TrueType font without /Encoding: code 0x20 + g is
    # glyph g through the (3,0) cmap.
    order_codes = bytes(0x20 + g for g in gids)
    first = 0x21
    last = 0x20 + max(gids)
    ws = " ".join(str(adv(c - 0x20)) for c in range(first, last + 1))
    f4 = pdf.add("<< /Type /Font /Subtype /TrueType /BaseFont /AAAAAA+CJKTestSubset-Regular /FirstChar %d /LastChar %d "
                 "/Widths [%s] /FontDescriptor %d 0 R >>" % (first, last, ws, desc))
    pages.append((("BT /F1 16 Tf 1 0 0 1 40 700 Tm %s Tj ET" % hexstr(order_codes)).encode(), {"F1": f4}))
    pdf.write(os.path.join(OUT, "truetype.pdf"), pages)
    with open(os.path.join(OUT, "truetype.txt"), "w", encoding="utf-8") as f:
        f.write((TT_TEXT + "\n\f") * len(pages))


def cff_index(items):
    if not items:
        return b"\0\0"
    offs = [1]
    for it in items:
        offs.append(offs[-1] + len(it))
    size = 1 if offs[-1] < 0x100 else 2 if offs[-1] < 0x10000 else 4
    out = struct.pack(">HB", len(items), size)
    for o in offs:
        out += o.to_bytes(size, "big")
    return out + b"".join(items)


def cff_int(v):
    return b"\x1d" + struct.pack(">i", v)


def cid_cff(cids):
    """A CID-keyed CFF font, ROS Adobe-Japan1-6, with empty glyphs for `cids`."""
    cids = sorted(set(cids))
    strings = [b"Adobe", b"Japan1", b"CJKTestCID-Regular"]
    sid = {s: 391 + i for i, s in enumerate(strings)}
    name = cff_index([b"CJKTestCID-Regular"])
    string_index = cff_index(strings)
    gsubrs = cff_index([])
    charstrings = cff_index([b"\x0e"] * (len(cids) + 1))
    charset = b"\x00" + b"".join(struct.pack(">H", c) for c in cids)
    fdselect = b"\x00" + b"\x00" * (len(cids) + 1)
    private = cff_int(1000) + b"\x14"  # defaultWidthX

    def top(offsets):
        cs, chs, fds, fda = offsets
        return (cff_int(sid[b"Adobe"]) + cff_int(sid[b"Japan1"]) + cff_int(6) + b"\x0c\x1e"
                + cff_int(cids[-1] + 1) + b"\x0c\x22"
                + cff_int(cs) + b"\x0f" + cff_int(chs) + b"\x11" + cff_int(fds) + b"\x0c\x25" + cff_int(fda) + b"\x0c\x24")

    header = b"\x01\x00\x04\x04"
    top_len = len(cff_index([top((0, 0, 0, 0))]))
    pos = len(header) + len(name) + top_len + len(string_index) + len(gsubrs)
    cs_off = pos
    pos += len(charset)
    fds_off = pos
    pos += len(fdselect)
    chs_off = pos
    pos += len(charstrings)
    fda_off = pos
    font_dict = cff_int(sid[b"CJKTestCID-Regular"]) + b"\x0c\x26" + cff_int(len(private)) + cff_int(0) + b"\x12"
    fdarray = cff_index([font_dict])
    priv_off = fda_off + len(fdarray)
    font_dict = cff_int(sid[b"CJKTestCID-Regular"]) + b"\x0c\x26" + cff_int(len(private)) + cff_int(priv_off) + b"\x12"
    fdarray = cff_index([font_dict])
    out = (header + name + cff_index([top((cs_off, chs_off, fds_off, fda_off))]) + string_index + gsubrs
           + charset + fdselect + charstrings + fdarray + private)
    assert len(cff_index([top((cs_off, chs_off, fds_off, fda_off))])) == top_len
    return out


def cff_pdf(coll):
    text = "日本語のテキスト抽出、「縦書き」テスト。"
    cids = [coll.utf32["H"][ord(c)] for c in text]
    pdf = Pdf()
    ff = pdf.stream(cid_cff(cids), "/Subtype /CIDFontType0C")
    desc = pdf.add("<< /Type /FontDescriptor /FontName /BBBBBB+CJKTestCID-Regular /Flags 4 /FontBBox [0 -120 1000 880] "
                   "/ItalicAngle 0 /Ascent 880 /Descent -120 /CapHeight 700 /StemV 80 /FontFile3 %d 0 R >>" % ff)
    cf = pdf.add("<< /Type /Font /Subtype /CIDFontType0 /BaseFont /BBBBBB+CJKTestCID-Regular /CIDSystemInfo "
                 "<< /Registry (Adobe) /Ordering (Identity) /Supplement 0 >> /FontDescriptor %d 0 R /DW 1000 >>" % desc)
    font = pdf.add("<< /Type /Font /Subtype /Type0 /BaseFont /BBBBBB+CJKTestCID-Regular /Encoding /Identity-H "
                   "/DescendantFonts [%d 0 R] >>" % cf)
    codes = b"".join(struct.pack(">H", c) for c in cids)
    pdf.write(os.path.join(OUT, "cff-ros.pdf"), [(("BT /F1 16 Tf 1 0 0 1 40 700 Tm %s Tj ET" % hexstr(codes)).encode(), {"F1": font})])
    with open(os.path.join(OUT, "cff-ros.txt"), "w", encoding="utf-8") as f:
        f.write(coll.expected(cids) + "\n\f")


def main():
    args = sys.argv[1:]
    cache = None
    if "--cache" in args:
        cache = args[args.index("--cache") + 1]
        os.makedirs(cache, exist_ok=True)
    tmp = None
    if cache is None:
        tmp = tempfile.TemporaryDirectory()
        cache = tmp.name
    os.makedirs(OUT, exist_ok=True)
    src = tables.fetch(cache)
    colls = {name: Collection(name, folder, prefix, src["cmap-resources"], src["mapping-resources-pdf"])
             for name, folder, prefix in tables.COLLECTIONS}
    for vertical, name in [(False, "cid-h"), (True, "cid-v")]:
        pdf = Pdf()
        pages, expected = cid_pages(pdf, colls, vertical)
        pdf.write(os.path.join(OUT, name + ".pdf"), pages)
        with open(os.path.join(OUT, name + ".txt"), "w", encoding="utf-8") as f:
            f.write(expected)
    if "--subset" in args:
        make_subset(cache)
    truetype_pdf()
    cff_pdf(colls["Japan1"])
    if tmp:
        tmp.cleanup()


if __name__ == "__main__":
    main()
