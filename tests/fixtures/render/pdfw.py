"""Minimal PDF writer shared by the render fixture generators (make*.py).

Objects are Python values serialised by ser(): dict -> dictionary, list ->
array, Ref -> indirect reference, bytes -> hex string, bool/None/numbers as
expected, and str -> raw PDF syntax (so '/Name', '(text)' and '[0 0 1 1]'
are written as given). Doc collects numbered objects and writes a classic
xref table with a fixed /ID, so the output is byte-for-byte reproducible.

label() draws text as filled paths (glyph outlines of the BSD-licensed Foxit
Serif font that ships with pdf.js in src/server/assets), so fixture labels
need no font support from the renderer. It needs fontTools.
"""
import hashlib
import io
import math
import os
import zlib

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..", ".."))
FONT_DIR = os.path.join(ROOT, "src", "server", "assets", "pdfjs", "standard_fonts")


class Ref:
    def __init__(self, num):
        self.num = num

    def __repr__(self):
        return "%d 0 R" % self.num


def num(v):
    """Compact number formatting without exponents."""
    if isinstance(v, bool):
        raise TypeError("bool is not a number")
    if isinstance(v, int) or float(v).is_integer():
        return "%d" % int(v)
    s = ("%.4f" % v).rstrip("0").rstrip(".")
    return "0" if s in ("-0", "") else s


def pdf_string(s):
    """A literal string; str is encoded as Latin-1."""
    if isinstance(s, str):
        s = s.encode("latin-1")
    out = []
    for b in s:
        c = chr(b)
        if c in "()\\":
            out.append("\\" + c)
        elif 32 <= b < 127:
            out.append(c)
        else:
            out.append("\\%03o" % b)
    return "(" + "".join(out) + ")"


def ser(v):
    if isinstance(v, Ref):
        return "%d 0 R" % v.num
    if isinstance(v, dict):
        return "<<" + "".join(" /%s %s" % (k, ser(x)) for k, x in v.items()) + " >>"
    if isinstance(v, (list, tuple)):
        return "[" + " ".join(ser(x) for x in v) + "]"
    if v is True:
        return "true"
    if v is False:
        return "false"
    if v is None:
        return "null"
    if isinstance(v, (int, float)):
        return num(v)
    if isinstance(v, bytes):
        return "<" + v.hex().upper() + ">"
    return v


class Doc:
    def __init__(self, version="1.7"):
        self.version = version
        self.objects = {}
        self.next = 1
        self.pages = self.alloc()
        self.page_refs = []
        self.catalog = {}

    def alloc(self):
        r = Ref(self.next)
        self.next += 1
        return r

    def add(self, value, ref=None):
        ref = ref or self.alloc()
        body = ser(value)
        self.objects[ref.num] = body.encode("latin-1") if isinstance(body, str) else body
        return ref

    def stream(self, data, d=None, compress=True, ref=None):
        """A stream object; Flate-compressed unless compress is False or
        the dictionary names its own /Filter (then data is used as is)."""
        if isinstance(data, str):
            data = data.encode("latin-1")
        d = dict(d or {})
        if compress and "Filter" not in d:
            data = zlib.compress(data, 9)
            d["Filter"] = "/FlateDecode"
        d["Length"] = len(data)
        ref = ref or self.alloc()
        self.objects[ref.num] = ser(d).encode("latin-1") + b"\nstream\n" + data + b"\nendstream"
        return ref

    def page(self, content, resources=None, mediabox=(0, 0, 612, 792), parent=None, ref=None, compress=True, **extra):
        """Add a page; content is a str/bytes or a list of them (one stream each)."""
        if isinstance(content, (list, tuple)):
            contents = [self.stream(c, compress=compress) for c in content]
        else:
            contents = self.stream(content, compress=compress)
        d = {"Type": "/Page", "Parent": parent or self.pages, "MediaBox": list(mediabox)}
        if resources is not None:
            d["Resources"] = resources
        d["Contents"] = contents
        d.update(extra)
        ref = self.add(d, ref)
        if parent is None:
            self.page_refs.append(ref)
        return ref

    def write(self, path, kids=None, count=None):
        """Write the file. kids/count override the root page tree node."""
        root = self.alloc()
        self.add({"Type": "/Pages", "Kids": kids or self.page_refs, "Count": count or len(self.page_refs)}, self.pages)
        cat = {"Type": "/Catalog", "Pages": self.pages}
        cat.update(self.catalog)
        self.add(cat, root)
        out = io.BytesIO()
        out.write(b"%%PDF-%s\n%%\xe2\xe3\xcf\xd3\n" % self.version.encode())
        offsets = {}
        for n in sorted(self.objects):
            offsets[n] = out.tell()
            out.write(b"%d 0 obj\n" % n + self.objects[n] + b"\nendobj\n")
        size = max(self.objects) + 1
        xref = out.tell()
        out.write(b"xref\n0 %d\n0000000000 65535 f \n" % size)
        for n in range(1, size):
            if n in offsets:
                out.write(b"%010d 00000 n \n" % offsets[n])
            else:
                out.write(b"0000000000 65535 f \n")
        fid = hashlib.md5(os.path.basename(path).encode()).hexdigest().upper()
        out.write(b"trailer\n<< /Size %d /Root %d 0 R /ID [<%s> <%s>] >>\nstartxref\n%d\n%%%%EOF\n" % (
            size, root.num, fid.encode(), fid.encode(), xref))
        with open(path, "wb") as fh:
            fh.write(out.getvalue())
        return path


# ------------------------------------------------------------------ shapes

def rect(x, y, w, h):
    return "%s %s %s %s re\n" % (num(x), num(y), num(w), num(h))


def circle(cx, cy, r, ry=None):
    """A closed circle (or ellipse) path from four Bezier arcs."""
    ry = r if ry is None else ry
    k = 0.5523
    out = ["%s %s m" % (num(cx + r), num(cy))]
    for (x0, y0), (x1, y1) in (((1, 0), (0, 1)), ((0, 1), (-1, 0)), ((-1, 0), (0, -1)), ((0, -1), (1, 0))):
        c1 = (cx + r * (x0 + k * x1), cy + ry * (y0 + k * y1))
        c2 = (cx + r * (x1 + k * x0), cy + ry * (y1 + k * y0))
        e = (cx + r * x1, cy + ry * y1)
        out.append("%s %s %s %s %s %s c" % tuple(num(v) for v in c1 + c2 + e))
    return " ".join(out) + " h\n"


def star(cx, cy, r, points=5):
    """A self-intersecting star polygon ({points/2} pentagram for 5)."""
    step = 2
    pts = []
    for i in range(points):
        a = math.pi / 2 + 2 * math.pi * (i * step % points) / points
        pts.append((cx + r * math.cos(a), cy + r * math.sin(a)))
    s = "%s %s m " % (num(pts[0][0]), num(pts[0][1]))
    s += " ".join("%s %s l" % (num(x), num(y)) for x, y in pts[1:])
    return s + " h\n"


def polygon(pts):
    s = "%s %s m " % (num(pts[0][0]), num(pts[0][1]))
    return s + " ".join("%s %s l" % (num(x), num(y)) for x, y in pts[1:]) + " h\n"


def checkerboard(x, y, w, h, cell, dark="0.75 g", light="1 g"):
    """A checkerboard backdrop (useful under transparency)."""
    out = ["q %s %s Q\n" % (light, rect(x, y, w, h) + "f")]
    rows = int(math.ceil(h / float(cell)))
    cols = int(math.ceil(w / float(cell)))
    out.append("q " + dark + "\n")
    for j in range(rows):
        for i in range(cols):
            if (i + j) % 2 == 0:
                cw = min(cell, w - i * cell)
                ch = min(cell, h - j * cell)
                out.append(rect(x + i * cell, y + j * cell, cw, ch))
    out.append("f Q\n")
    return "".join(out)


# ------------------------------------------------------------------ labels

_label_font = None
_glyph_cache = {}


def _font():
    global _label_font
    if _label_font is None:
        from fontTools.cffLib import CFFFontSet
        cff = CFFFontSet()
        with open(os.path.join(FONT_DIR, "FoxitSerif.pfb"), "rb") as fh:
            cff.decompile(io.BytesIO(fh.read()), None)
        _label_font = cff[cff.fontNames[0]]
    return _label_font


GLYPH_NAMES = {" ": "space", "!": "exclam", '"': "quotedbl", "#": "numbersign", "$": "dollar", "%": "percent",
               "&": "ampersand", "'": "quoteright", "(": "parenleft", ")": "parenright", "*": "asterisk",
               "+": "plus", ",": "comma", "-": "hyphen", ".": "period", "/": "slash", ":": "colon",
               ";": "semicolon", "<": "less", "=": "equal", ">": "greater", "?": "question", "@": "at",
               "[": "bracketleft", "\\": "backslash", "]": "bracketright", "^": "asciicircum",
               "_": "underscore", "`": "quoteleft", "{": "braceleft", "|": "bar", "}": "braceright",
               "~": "asciitilde", "0": "zero", "1": "one", "2": "two", "3": "three", "4": "four", "5": "five",
               "6": "six", "7": "seven", "8": "eight", "9": "nine"}


def _glyph(ch):
    """(advance width, path operators in font units) for a character."""
    if ch not in _glyph_cache:
        from fontTools.pens.recordingPen import RecordingPen
        cs = _font().CharStrings
        name = GLYPH_NAMES.get(ch, ch)
        if name not in cs:
            name = "question"
        pen = RecordingPen()
        cs[name].draw(pen)
        ops = []
        for op, args in pen.value:
            pts = tuple(int(round(v)) for pt in args for v in pt)
            if op == "moveTo":
                ops.append("%d %d m" % pts)
            elif op == "lineTo":
                ops.append("%d %d l" % pts)
            elif op == "curveTo":
                ops.append("%d %d %d %d %d %d c" % pts)
            elif op in ("closePath", "endPath"):
                ops.append("h")
        _glyph_cache[ch] = (cs[name].width, " ".join(ops))
    return _glyph_cache[ch]


def text_width(text, size):
    return sum(_glyph(c)[0] for c in text) * size / 1000.0


def label(x, y, text, size=10, colour="0 g", anchor="left"):
    """Text drawn as filled glyph outlines, baseline at (x, y). Every glyph
    is drawn in its own coordinates (moved along with cm), so repeated
    glyphs are identical strings and Flate compresses them well."""
    if anchor == "center":
        x -= text_width(text, size) / 2
    elif anchor == "right":
        x -= text_width(text, size)
    s = size / 1000.0
    out = ["q %s %s 0 0 %s %s %s cm\n" % (colour, num(s), num(s), num(x), num(y))]
    advance = 0
    for c in text:
        width, path = _glyph(c)
        if path:
            if advance:
                out.append("1 0 0 1 %d 0 cm\n" % advance)
                advance = 0
            out.append(path + " f\n")
        advance += width
    out.append("Q\n")
    return "".join(out)
