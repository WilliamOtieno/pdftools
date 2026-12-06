#!/usr/bin/env python3
"""Generate tests/fixtures/forms/form.pdf: a small AcroForm exercising the
field types pdftools' forms module must handle (python3 stdlib only).

Fields:
  name            single-line text, /TU, Helvetica 12, left
  address         multiline text, Helvetica 10
  zip             comb text, MaxLen 5, centered
  amount          right-aligned text, blue text colour, auto font size
  pin             password text
  agree           checkbox, on-state /Yes
  subscribe       checkbox, on-state /On (tests "Yes" -> on-state mapping)
  color           radio group with 3 kids: /Red /Green /Blue
  country         combo box with plain and [export display] options
  langs           multi-select list box
  person.name.first, person.name.last   hierarchical names
  city            non-ASCII value (UTF-16BE) and default value
  notes           text field on page 2, NoView-free, with a border/background

Usage: python3 scripts/make_form_fixture.py [out.pdf]
"""
import sys

OUT = sys.argv[1] if len(sys.argv) > 1 else "tests/fixtures/forms/form.pdf"


def utf16(s):
    return "<FEFF" + s.encode("utf-16-be").hex().upper() + ">"


def pstr(s):
    return "(" + s.replace("\\", "\\\\").replace("(", "\\(").replace(")", "\\)") + ")"

objs = {}


def obj(num, body):
    objs[num] = body


def stream(num, dict_extra, data):
    if isinstance(data, str):
        data = data.encode("latin-1")
    objs[num] = ("<< " + dict_extra + " /Length %d >>\nstream\n" % len(data)).encode("latin-1") + data + b"\nendstream"

# 1 catalog, 2 pages, 3 page1, 4 content1, 5 Helv, 6 ZaDb, 7 AcroForm, 8 page2, 9 content2
obj(1, "<< /Type /Catalog /Pages 2 0 R /AcroForm 7 0 R >>")
obj(2, "<< /Type /Pages /Kids [3 0 R 8 0 R] /Count 2 >>")
obj(5, "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding /Name /Helv >>")
obj(6, "<< /Type /Font /Subtype /Type1 /BaseFont /ZapfDingbats /Name /ZaDb >>")

next_num = [20]
fields = []
page1_annots = []
page2_annots = []


def new_num():
    n = next_num[0]
    next_num[0] += 1
    return n


def empty_tx_ap(w, h, extra=""):
    n = new_num()
    stream(n, "/Type /XObject /Subtype /Form /BBox [0 0 %g %g] /Resources << /Font << /Helv 5 0 R >> >>" % (w, h),
           extra + "/Tx BMC\nEMC\n")
    return n


def text_field(name, rect, da, ff=0, q=0, extra="", page=1, tu=None, value=None, dv=None, parent=None, mk=None):
    n = new_num()
    w = rect[2] - rect[0]
    h = rect[3] - rect[1]
    bg = ""
    if mk:
        bg = "0.9 0.95 1 rg 0 0 %g %g re f 0 0 1 RG 0.5 0.5 %g %g re s\n" % (w, h, w - 1, h - 1)
    ap = empty_tx_ap(w, h, bg)
    d = "<< /Type /Annot /Subtype /Widget /FT /Tx /T %s /Rect [%g %g %g %g] /F 4 /DA %s /Ff %d /Q %d /AP << /N %d 0 R >> /P %d 0 R" % (
        pstr(name), rect[0], rect[1], rect[2], rect[3], pstr(da), ff, q, ap, 3 if page == 1 else 8)
    if tu:
        d += " /TU " + (pstr(tu) if tu.isascii() else utf16(tu))
    if value is not None:
        d += " /V " + value
    if dv is not None:
        d += " /DV " + dv
    if parent:
        d += " /Parent %d 0 R" % parent
    if mk:
        d += " /MK " + mk + " /BS << /W 1 /S /S >>"
    d += extra + " >>"
    obj(n, d)
    (page1_annots if page == 1 else page2_annots).append(n)
    if not parent:
        fields.append(n)
    return n


def check_aps(w, h, on_name):
    on = new_num()
    off = new_num()
    stream(on, "/Type /XObject /Subtype /Form /BBox [0 0 %g %g] /Resources << /Font << /ZaDb 6 0 R >> >>" % (w, h),
           "0 0 0 RG 0.5 0.5 %g %g re s\nq BT 0 g /ZaDb %g Tf %g %g Td (4) Tj ET Q\n" % (w - 1, h - 1, h * 0.8, w * 0.15, h * 0.22))
    stream(off, "/Type /XObject /Subtype /Form /BBox [0 0 %g %g]" % (w, h), "0 0 0 RG 0.5 0.5 %g %g re s\n" % (w - 1, h - 1))
    return "<< /N << /%s %d 0 R /Off %d 0 R >> /D << /%s %d 0 R /Off %d 0 R >> >>" % (on_name, on, off, on_name, on, off)


def circle(cx, cy, r):
    k = 0.5523 * r
    return ("%g %g m %g %g %g %g %g %g c %g %g %g %g %g %g c %g %g %g %g %g %g c %g %g %g %g %g %g c" % (
        cx + r, cy,
        cx + r, cy + k, cx + k, cy + r, cx, cy + r,
        cx - k, cy + r, cx - r, cy + k, cx - r, cy,
        cx - r, cy - k, cx - k, cy - r, cx, cy - r,
        cx + k, cy - r, cx + r, cy - k, cx + r, cy))


def checkbox(name, rect, on_name, checked=False):
    n = new_num()
    w = rect[2] - rect[0]
    h = rect[3] - rect[1]
    ap = check_aps(w, h, on_name)
    st = on_name if checked else "Off"
    obj(n, "<< /Type /Annot /Subtype /Widget /FT /Btn /T %s /Rect [%g %g %g %g] /F 4 /Ff 0 /V /%s /AS /%s /DA (/ZaDb 0 Tf 0 g) /MK << /CA (4) >> /AP %s /P 3 0 R >>" % (
        pstr(name), rect[0], rect[1], rect[2], rect[3], st, st, ap))
    page1_annots.append(n)
    fields.append(n)

# Page 1 widgets
text_field("name", (150, 700, 400, 720), "/Helv 12 Tf 0 g", tu="Full name")
text_field("address", (150, 610, 400, 680), "/Helv 10 Tf 0 g", ff=4096, tu="Postal address")
text_field("zip", (150, 570, 250, 590), "/Helv 12 Tf 0 g", ff=(1 << 24) | (1 << 23) | (1 << 22), q=1, extra=" /MaxLen 5")
text_field("amount", (150, 530, 300, 550), "/Helv 0 Tf 0 0 1 rg", q=2)
text_field("pin", (150, 490, 250, 510), "/Helv 12 Tf 0 g", ff=8192)
checkbox("agree", (150, 450, 165, 465), "Yes")
checkbox("subscribe", (250, 450, 265, 465), "On", checked=True)

# Radio group: parent field + 3 widget kids.
radio = new_num()
kids = []
for i, st in enumerate(["Red", "Green", "Blue"]):
    k = new_num()
    x = 150 + i * 60
    on = new_num()
    off = new_num()
    stream(on, "/Type /XObject /Subtype /Form /BBox [0 0 14 14]",
           "0 0 0 RG 0.8 w " + circle(7, 7, 6.5) + " s 0 g " + circle(7, 7, 3) + " f\n")
    stream(off, "/Type /XObject /Subtype /Form /BBox [0 0 14 14]",
           "0 0 0 RG 0.8 w " + circle(7, 7, 6.5) + " s\n")
    obj(k, "<< /Type /Annot /Subtype /Widget /Rect [%d 410 %d 424] /F 4 /Parent %d 0 R /AS /%s /MK << /CA (l) >> /AP << /N << /%s %d 0 R /Off %d 0 R >> >> /P 3 0 R >>" % (
        x, x + 14, radio, "Green" if st == "Green" else "Off", st, on, off))
    page1_annots.append(k)
    kids.append(k)
obj(radio, "<< /FT /Btn /T (color) /TU (Favourite colour) /Ff 49152 /V /Green /DA (/ZaDb 0 Tf 0 g) /Kids [%s] >>" % " ".join("%d 0 R" % k for k in kids))
fields.append(radio)

# Choice fields.
combo = new_num()
cap = empty_tx_ap(150, 20)
obj(combo, "<< /Type /Annot /Subtype /Widget /FT /Ch /T (country) /Ff 131072 /Rect [150 370 300 390] /F 4 /DA (/Helv 11 Tf 0 g) "
    "/Opt [(Kenya) (Uganda) [(TZ) (Tanzania)]] /V (Kenya) /AP << /N %d 0 R >> /P 3 0 R >>" % cap)
page1_annots.append(combo)
fields.append(combo)

lst = new_num()
lap = empty_tx_ap(150, 60)
obj(lst, "<< /Type /Annot /Subtype /Widget /FT /Ch /T (langs) /Ff 2097152 /Rect [150 290 300 350] /F 4 /DA (/Helv 10 Tf 0 g) "
    "/Opt [(English) (French) (Swahili) (German)] /V [(English) (Swahili)] /I [0 2] /AP << /N %d 0 R >> /P 3 0 R >>" % lap)
page1_annots.append(lst)
fields.append(lst)

# Hierarchical names: person -> name -> first / last (terminal fields are merged widgets).
person = new_num()
pname = new_num()
first = text_field("first", (150, 250, 280, 270), "/Helv 12 Tf 0 g", parent=pname)
last = text_field("last", (290, 250, 420, 270), "/Helv 12 Tf 0 g", parent=pname)
obj(pname, "<< /T (name) /Parent %d 0 R /Kids [%d 0 R %d 0 R] >>" % (person, first, last))
obj(person, "<< /T (person) /Kids [%d 0 R] >>" % pname)
fields.append(person)

# Non-ASCII value and default value.
text_field("city", (150, 210, 400, 230), "/Helv 12 Tf 0 g", tu="City – Stadt",
           value=utf16("Zürich – Ωmega"), dv=pstr("M\xfcnchen"))

# Page 2
text_field("notes", (72, 600, 540, 700), "/Helv 11 Tf 0 g", ff=4096, page=2,
           mk="<< /BC [0 0 1] /BG [0.9 0.95 1] >>", tu="Notes (page 2)")

labels = [
    (700, "Name"), (660, "Address"), (575, "ZIP (comb)"), (535, "Amount"), (495, "PIN"),
    (452, "Agree / Subscribe"), (412, "Colour"), (375, "Country"), (330, "Languages"),
    (255, "First / Last"), (215, "City"),
]
c1 = "BT /F1 11 Tf\n" + "".join("1 0 0 1 40 %d Tm %s Tj\n" % (y + 5, pstr(t)) for y, t in labels) + "ET\n"
c1 += "BT /F1 16 Tf 1 0 0 1 40 750 Tm (pdftools form fixture) Tj ET\n"
stream(4, "", c1)
stream(9, "", "BT /F1 16 Tf 1 0 0 1 72 720 Tm (Page 2) Tj ET\n")

obj(3, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 5 0 R >> >> /Contents 4 0 R /Annots [%s] >>" % " ".join("%d 0 R" % a for a in page1_annots))
obj(8, "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 5 0 R >> >> /Contents 9 0 R /Annots [%s] >>" % " ".join("%d 0 R" % a for a in page2_annots))
obj(7, "<< /Fields [%s] /DR << /Font << /Helv 5 0 R /ZaDb 6 0 R >> >> /DA (/Helv 0 Tf 0 g) >>" % " ".join("%d 0 R" % f for f in fields))

# Serialize
out = bytearray(b"%PDF-1.7\n%\xe2\xe3\xcf\xd3\n")
offsets = {}
maxnum = max(objs)
for n in sorted(objs):
    offsets[n] = len(out)
    body = objs[n]
    if isinstance(body, str):
        body = body.encode("latin-1")
    out += b"%d 0 obj\n" % n + body + b"\nendobj\n"
xref = len(out)
out += b"xref\n0 %d\n" % (maxnum + 1)
out += b"0000000000 65535 f \n"
for n in range(1, maxnum + 1):
    if n in offsets:
        out += b"%010d 00000 n \n" % offsets[n]
    else:
        out += b"0000000000 65535 f \n"
out += b"trailer\n<< /Size %d /Root 1 0 R >>\nstartxref\n%d\n%%%%EOF\n" % (maxnum + 1, xref)
with open(OUT, "wb") as f:
    f.write(out)
print("wrote", OUT, len(out), "bytes")
