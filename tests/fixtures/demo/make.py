#!/usr/bin/env python3
"""Writes membership.pdf, the demonstration document of the README's
screenshots: a rowing club's membership application (an AcroForm with text
fields, radio buttons, drop-downs, check boxes and a signature field), an
invoice and the club's rules.

Text is set in the standard Helvetica fonts; widths for alignment come from
Liberation Sans (metric-compatible), read from the copy that ships with
pdf.js in src/server/assets. Needs only the Python standard library.

    python3 tests/fixtures/demo/make.py
"""
import os
import struct
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, "..", "render"))
import pdfw  # noqa: E402

FONTS = pdfw.FONT_DIR
W, H = 612, 792
LEFT, RIGHT = 54, 558

NAVY = (0.114, 0.188, 0.361)
TEAL = (0.0, 0.494, 0.545)
INK = (0.13, 0.15, 0.19)
GREY = (0.42, 0.45, 0.50)
LINE = (0.80, 0.82, 0.86)
PALE = (0.95, 0.96, 0.98)
SKY = (0.74, 0.81, 0.92)


# --------------------------------------------------------------- metrics

def ttf_widths(path):
    """Advance widths (per 1000 em) of the Windows-1252 characters."""
    data = open(path, "rb").read()
    tables = {}
    for i in range(struct.unpack(">H", data[4:6])[0]):
        tag, _, off, length = struct.unpack(">4sIII", data[12 + 16 * i:28 + 16 * i])
        tables[tag.decode("latin-1")] = off
    upem = struct.unpack(">H", data[tables["head"] + 18:tables["head"] + 20])[0]
    nhm = struct.unpack(">H", data[tables["hhea"] + 34:tables["hhea"] + 36])[0]
    hmtx = tables["hmtx"]
    adv = [struct.unpack(">H", data[hmtx + 4 * i:hmtx + 4 * i + 2])[0] for i in range(nhm)]
    cmap = tables["cmap"]
    sub = None
    for i in range(struct.unpack(">H", data[cmap + 2:cmap + 4])[0]):
        pid, eid, off = struct.unpack(">HHI", data[cmap + 4 + 8 * i:cmap + 12 + 8 * i])
        if (pid, eid) == (3, 1):
            sub = cmap + off
    assert sub is not None and struct.unpack(">H", data[sub:sub + 2])[0] == 4
    segx2 = struct.unpack(">H", data[sub + 6:sub + 8])[0]
    seg = segx2 // 2
    ends = struct.unpack(">%dH" % seg, data[sub + 14:sub + 14 + segx2])
    starts = struct.unpack(">%dH" % seg, data[sub + 16 + segx2:sub + 16 + 2 * segx2])
    deltas = struct.unpack(">%dh" % seg, data[sub + 16 + 2 * segx2:sub + 16 + 3 * segx2])
    ro = sub + 16 + 3 * segx2
    offsets = struct.unpack(">%dH" % seg, data[ro:ro + segx2])

    def glyph(c):
        for i in range(seg):
            if starts[i] <= c <= ends[i]:
                if offsets[i] == 0:
                    return (c + deltas[i]) & 0xFFFF
                at = ro + 2 * i + offsets[i] + 2 * (c - starts[i])
                g = struct.unpack(">H", data[at:at + 2])[0]
                return (g + deltas[i]) & 0xFFFF if g else 0
        return 0

    widths = {}
    for b in range(32, 256):
        ch = bytes([b]).decode("cp1252", errors="ignore")
        if ch:
            widths[b] = adv[min(glyph(ord(ch)), nhm - 1)] * 1000 / upem
    return widths


METRICS = {
    "F1": ttf_widths(os.path.join(FONTS, "LiberationSans-Regular.ttf")),
    "F2": ttf_widths(os.path.join(FONTS, "LiberationSans-Bold.ttf")),
}


def width(s, size, font="F1"):
    return sum(METRICS[font].get(b, 500) for b in s.encode("cp1252")) * size / 1000


def wrap(s, size, max_width, font="F1"):
    lines, line = [], ""
    for word in s.split():
        trial = (line + " " + word).strip()
        if line and width(trial, size, font) > max_width:
            lines.append(line)
            line = word
        else:
            line = trial
    if line:
        lines.append(line)
    return lines


# --------------------------------------------------------------- drawing

def rgb(c):
    return "%.3f %.3f %.3f" % c


def esc(s):
    return s.replace("\\", "\\\\").replace("(", "\\(").replace(")", "\\)")


def text(x, y, s, size=10.0, font="F1", colour=INK, anchor="left"):
    if anchor == "right":
        x -= width(s, size, font)
    elif anchor == "center":
        x -= width(s, size, font) / 2
    return "BT /%s %g Tf %s rg %.2f %.2f Td (%s) Tj ET\n" % (font, size, rgb(colour), x, y, esc(s))


def fill_rect(x, y, w, h, colour):
    return "%s rg %.2f %.2f %.2f %.2f re f\n" % (rgb(colour), x, y, w, h)


def stroke_rect(x, y, w, h, colour=LINE, lw=0.75):
    return "%s RG %g w %.2f %.2f %.2f %.2f re S\n" % (rgb(colour), lw, x, y, w, h)


def hline(x0, x1, y, colour=LINE, lw=0.75):
    return "%s RG %g w %.2f %.2f m %.2f %.2f l S\n" % (rgb(colour), lw, x0, y, x1, y)


def circle_path(cx, cy, r):
    k = 0.5523 * r
    return ("%.2f %.2f m " % (cx + r, cy) +
            "%.2f %.2f %.2f %.2f %.2f %.2f c " % (cx + r, cy + k, cx + k, cy + r, cx, cy + r) +
            "%.2f %.2f %.2f %.2f %.2f %.2f c " % (cx - k, cy + r, cx - r, cy + k, cx - r, cy) +
            "%.2f %.2f %.2f %.2f %.2f %.2f c " % (cx - r, cy - k, cx - k, cy - r, cx, cy - r) +
            "%.2f %.2f %.2f %.2f %.2f %.2f c h " % (cx + k, cy - r, cx + r, cy - k, cx + r, cy))


def header(title, right):
    out = fill_rect(0, 672, W, 120, NAVY)
    out += fill_rect(0, 668, W, 4, TEAL)
    out += text(LEFT, 736, "NORTHWIND ROWING CLUB", 9.5, "F2", SKY)
    out += text(LEFT, 704, title, 26, "F2", (1, 1, 1))
    out += text(RIGHT, 736, right, 9.5, "F1", SKY, "right")
    return out


def section(y, title):
    return text(LEFT, y, title, 9.5, "F2", TEAL) + hline(LEFT, RIGHT, y - 7)


def footer(page):
    return (hline(LEFT, RIGHT, 52) +
            text(LEFT, 38, "Northwind Rowing Club \xb7 Boathouse Road, Port Ellis 4410 \xb7 members@northwind.example", 7.5, "F1", GREY) +
            text(RIGHT, 38, "Page %d of 3" % page, 7.5, "F1", GREY, "right"))


# --------------------------------------------------------------- document

doc = pdfw.Doc()
helv = doc.add({"Type": "/Font", "Subtype": "/Type1", "BaseFont": "/Helvetica", "Encoding": "/WinAnsiEncoding"})
helv_bold = doc.add({"Type": "/Font", "Subtype": "/Type1", "BaseFont": "/Helvetica-Bold", "Encoding": "/WinAnsiEncoding"})
zadb = doc.add({"Type": "/Font", "Subtype": "/Type1", "BaseFont": "/ZapfDingbats"})
resources = {"Font": {"F1": helv, "F2": helv_bold}}

fields = []
page_refs = [doc.alloc() for _ in range(3)]
annots = [[] for _ in range(3)]


def appearance(content, w, h, res=None):
    d = {"Type": "/XObject", "Subtype": "/Form", "BBox": [0, 0, w, h]}
    if res:
        d["Resources"] = res
    return doc.stream(content, d)


def widget(page, rect, **entries):
    d = {"Type": "/Annot", "Subtype": "/Widget", "F": 4, "P": page_refs[page], "Rect": list(rect)}
    d.update(entries)
    return d


def text_field(page, name, x, y, w, h, tooltip, multiline=False):
    d = widget(page, (x, y, x + w, y + h), FT="/Tx", T="(%s)" % name, TU="(%s)" % esc(tooltip),
               DA="(/Helv %d Tf 0 g)" % (10 if multiline else 11))
    if multiline:
        d["Ff"] = 4096
    ref = doc.add(d)
    fields.append(ref)
    annots[page].append(ref)


def combo(page, name, x, y, w, h, options, tooltip):
    opts = "[" + " ".join("[(%s) (%s)]" % (esc(e), esc(s)) if e != s else "(%s)" % esc(s) for e, s in options) + "]"
    ref = doc.add(widget(page, (x, y, x + w, y + h), FT="/Ch", Ff=131072, T="(%s)" % name,
                         TU="(%s)" % esc(tooltip), DA="(/Helv 11 Tf 0 g)", Opt=opts))
    fields.append(ref)
    annots[page].append(ref)


def check_box(page, name, x, y, tooltip, size=11):
    box = appearance("1 g 0 0 %g %g re f %s RG 0.75 w 0.5 0.5 %g %g re S\n" % (size, size, rgb(GREY), size - 1, size - 1), size, size)
    tick = appearance("1 g 0 0 %g %g re f %s RG 0.75 w 0.5 0.5 %g %g re S\nq BT /ZaDb 9 Tf 0 g 1.6 2.2 Td (4) Tj ET Q\n"
                      % (size, size, rgb(GREY), size - 1, size - 1), size, size, {"Font": {"ZaDb": zadb}})
    ref = doc.add(widget(page, (x, y, x + size, y + size), FT="/Btn", T="(%s)" % name, TU="(%s)" % esc(tooltip),
                         DA="(/ZaDb 0 Tf 0 g)", MK="<< /CA (4) >>", AS="/Off",
                         AP={"N": {"Yes": tick, "Off": box}}))
    fields.append(ref)
    annots[page].append(ref)


def radio_group(page, name, choices, y, tooltip, size=12):
    parent = doc.alloc()
    kids = []
    for state, x in choices:
        r = size / 2
        ring = "%s RG 0.9 w %s S\n" % (rgb(GREY), circle_path(r, r, r - 0.6))
        off = appearance("1 g %s f\n" % circle_path(r, r, r - 0.6) + ring, size, size)
        on = appearance("1 g %s f\n" % circle_path(r, r, r - 0.6) + ring + "%s rg %s f\n" % (rgb(NAVY), circle_path(r, r, r * 0.45)), size, size)
        kid = doc.add(widget(page, (x, y, x + size, y + size), Parent=parent, AS="/Off",
                             MK="<< /CA (l) >>", AP={"N": {state: on, "Off": off}}))
        kids.append(kid)
        annots[page].append(kid)
    doc.add({"FT": "/Btn", "Ff": 49152, "T": "(%s)" % name, "TU": "(%s)" % esc(tooltip), "Kids": kids}, parent)
    fields.append(parent)


def signature_field(page, name, x, y, w, h):
    ref = doc.add(widget(page, (x, y, x + w, y + h), FT="/Sig", T="(%s)" % name, TU="(Applicant's signature)"))
    fields.append(ref)
    annots[page].append(ref)


def labelled_box(x, y, w, h, label):
    return text(x, y + h + 6, label, 8.5, "F1", GREY) + stroke_rect(x, y, w, h)


# Page 1: the application form.
c = header("Membership application", "Season 2027  -  Form M-1")
c += text(LEFT, 636, "Please complete all sections. Fields marked * are required.", 10, "F1", GREY)

c += section(604, "APPLICANT")
c += labelled_box(LEFT, 556, 300, 20, "Full name *")
text_field(0, "full_name", LEFT, 556, 300, 20, "Your full name")
c += labelled_box(378, 556, 180, 20, "Date of birth *")
text_field(0, "date_of_birth", 378, 556, 180, 20, "Day/month/year")
c += labelled_box(LEFT, 508, 300, 20, "Email *")
text_field(0, "email", LEFT, 508, 300, 20, "Where we send your receipt")
c += labelled_box(378, 508, 180, 20, "Phone")
text_field(0, "phone", 378, 508, 180, 20, "A number to reach you on outings")
c += labelled_box(LEFT, 420, 504, 56, "Postal address")
text_field(0, "address", LEFT, 420, 504, 56, "Street, town and postcode", multiline=True)

c += section(384, "MEMBERSHIP")
c += text(LEFT, 360, "Membership type *", 8.5, "F1", GREY)
plans = [("adult", "Adult", "$420 / year", LEFT), ("student", "Student", "$180 / year", 222), ("family", "Family", "$760 / year", 390)]
for _, title, price, x in plans:
    c += text(x + 19, 337, title, 11, "F2", INK)
    c += text(x + 19, 322, price, 8.5, "F1", GREY)
radio_group(0, "membership", [(s, x) for s, _, _, x in plans], 335, "Membership type")
c += labelled_box(LEFT, 268, 220, 20, "Preferred boat class")
combo(0, "boat_class", LEFT, 268, 220, 20,
      [("1x", "Single scull"), ("2x", "Double scull"), ("4-", "Coxless four"), ("8+", "Eight")], "The boat you mostly row")
c += labelled_box(298, 268, 120, 20, "Sessions per week")
combo(0, "sessions", 298, 268, 120, 20, [(n, n) for n in "12345"], "Outings a week")

c += section(232, "DECLARATIONS")
declarations = [
    ("can_swim", "I can swim at least 200 metres in light clothing."),
    ("rules", "I have read and agree to the club rules (page 3)."),
    ("newsletter", "Send me the monthly newsletter."),
]
for i, (name, label) in enumerate(declarations):
    y = 204 - i * 21
    c += text(LEFT + 19, y + 2, label, 10, "F1", INK)
    check_box(0, name, LEFT, y, label)

c += section(140, "SIGNATURE")
c += labelled_box(LEFT, 72, 240, 40, "Signature")
signature_field(0, "signature", LEFT, 72, 240, 40)
c += labelled_box(318, 72, 140, 20, "Date")
text_field(0, "sign_date", 318, 72, 140, 20, "The date you sign")
c += footer(1)
doc.page(c, resources, ref=page_refs[0], Annots=annots[0])

# Page 2: the invoice.
c = header("Invoice", "No. 2027-014")
c += text(LEFT, 636, "BILL TO", 9.5, "F2", TEAL)
c += text(LEFT, 618, "Ada Lovelace", 12, "F2", INK)
c += text(LEFT, 602, "3 Analytical Lane", 11, "F1", INK)
c += text(LEFT, 587, "Port Ellis 4410", 11, "F1", INK)
c += text(360, 636, "DETAILS", 9.5, "F2", TEAL)
for i, (k, v) in enumerate([("Invoice date", "12 Jan 2027"), ("Due date", "11 Feb 2027"), ("Member no.", "NW-3318")]):
    c += text(360, 618 - i * 16, k, 10, "F1", GREY)
    c += text(450, 618 - i * 16, v, 10, "F1", INK)

top = 548
c += fill_rect(LEFT, top, RIGHT - LEFT, 24, NAVY)
c += text(LEFT + 12, top + 8, "Description", 9.5, "F2", (1, 1, 1))
c += text(372, top + 8, "Qty", 9.5, "F2", (1, 1, 1), "center")
c += text(462, top + 8, "Unit", 9.5, "F2", (1, 1, 1), "right")
c += text(RIGHT - 10, top + 8, "Amount", 9.5, "F2", (1, 1, 1), "right")
items = [
    ("Adult membership, season 2027", 1, 420.00),
    ("Boat storage, single scull rack", 1, 95.00),
    ("Coaching block, 8 sessions", 2, 64.00),
    ("Club kit: racing suit", 1, 58.00),
    ("Safety course (RYA Level 1)", 1, 40.00),
]
subtotal = 0.0
for i, (desc, qty, unit) in enumerate(items):
    y = top - 28 * (i + 1)
    if i % 2 == 0:
        c += fill_rect(LEFT, y, RIGHT - LEFT, 28, PALE)
    c += text(LEFT + 12, y + 10, desc, 10, "F1", INK)
    c += text(372, y + 10, str(qty), 10, "F1", INK, "center")
    c += text(462, y + 10, "%.2f" % unit, 10, "F1", INK, "right")
    c += text(RIGHT - 10, y + 10, "%.2f" % (qty * unit), 10, "F1", INK, "right")
    subtotal += qty * unit
y = top - 28 * len(items) - 34
discount = round(subtotal * 0.05, 2)
c += text(384, y, "Subtotal", 10, "F1", INK)
c += text(RIGHT - 10, y, "%.2f" % subtotal, 10, "F1", INK, "right")
c += text(384, y - 22, "Early renewal discount (5%)", 10, "F1", GREY)
c += text(RIGHT - 10, y - 22, "-%.2f" % discount, 10, "F1", GREY, "right")
c += hline(384, RIGHT, y - 34, INK, 1)
c += text(384, y - 52, "Total due", 12, "F2", INK)
c += text(RIGHT - 10, y - 52, "$%.2f" % (subtotal - discount), 12, "F2", INK, "right")
c += hline(384, RIGHT, y - 60, INK, 1)

c += section(150, "PAYMENT")
c += text(LEFT, 124, "Pay at the boathouse office, or by bank transfer quoting reference 2027-014.", 10, "F1", INK)
c += text(LEFT, 108, "Payment is due within 30 days. Thank you for rowing with us!", 10, "F1", GREY)
c += footer(2)
doc.page(c, resources, ref=page_refs[1])

# Page 3: the rules.
c = header("Club rules", "Approved by the committee, Dec 2026")
rules = [
    ("Safety first", "Every member passes the club safety course before rowing without a coach. Juniors, and anyone in a single scull between November and March, wear a life jacket on the water."),
    ("Booking boats", "Book club boats on the board in the boathouse at least a day ahead. Outings longer than two hours need the captain's agreement."),
    ("Weather and light", "No outings in fog, after sunset or when the red flag is up. The duty coach may close the river at any time, and their word is final."),
    ("Looking after equipment", "Wash and dry every boat after use and return oars to their racks. Report any damage in the logbook, however small."),
    ("Coaching", "Coached sessions start on time from the pontoon. Tell the coach by the evening before if you cannot come, so that crews can be changed."),
    ("Juniors", "Members under 18 row only in coached sessions, with a parent's consent on file, and are collected from the boathouse."),
    ("Visitors", "Members may bring a visitor twice a season. Visitors sign the visitors' book and row in a crew with the member who invited them."),
    ("Fees", "Fees are due at the start of the season. Members who renew before 31 January receive a 5% early renewal discount."),
]
y = 628
for i, (title, body) in enumerate(rules):
    c += text(LEFT, y, "%d.  %s" % (i + 1, title), 11, "F2", NAVY)
    y -= 15
    for line in wrap(body, 9.5, RIGHT - LEFT - 18):
        c += text(LEFT + 18, y, line, 9.5, "F1", INK)
        y -= 13
    y -= 11
c += fill_rect(LEFT, y - 40, RIGHT - LEFT, 44, PALE)
c += fill_rect(LEFT, y - 40, 3, 44, TEAL)
c += text(LEFT + 16, y - 15, "Questions about the rules?", 10, "F2", INK)
c += text(LEFT + 16, y - 30, "Ask the duty coach, or write to the captain at captain@northwind.example.", 9.5, "F1", GREY)
c += footer(3)
doc.page(c, resources, ref=page_refs[2])

doc.catalog["AcroForm"] = {
    "Fields": fields,
    "DR": {"Font": {"Helv": helv, "ZaDb": zadb}},
    "DA": "(/Helv 0 Tf 0 g)",
    "NeedAppearances": True,
}
out = doc.write(os.path.join(HERE, "membership.pdf"))
print(out)
