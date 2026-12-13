#!/usr/bin/env python3
"""Generate the AcroForm JavaScript fixtures in tests/fixtures/acroform/
(python3 stdlib only): plain AcroForm forms (no XFA) whose fields have
the keystroke, validate, calculate and format scripts Acrobat runs,
written the way Acrobat's field properties dialog writes them.

invoice.pdf: two order lines and the totals.
  qty1, qty2        AFNumber_Keystroke(0, ...) whole numbers
  price1, price2    currency: AFNumber_Keystroke / AFNumber_Format(2, 0, 0,
                    0, "$", true)
  amount1, amount2  custom calculate: qty * price, currency format
  subtotal          AFSimple_Calculate("SUM", ["amount1", "amount2"])
  tax               custom calculate: 16% of subtotal (a doc-level rate)
  total             custom calculate with the document-level function
                    sumOf(), currency format with red brackets for
                    negative amounts
  The /Fields order puts total first; /CO gives the right order. The
  document-level script "init" defines sumOf() and TAX_RATE.

formats.pdf: one field for each AForm format.
  date              AFDate_KeystrokeEx / AFDate_FormatEx("mm/dd/yyyy")
  longdate          AFDate_FormatEx("dd mmmm yyyy")
  time              AFTime_Keystroke / AFTime_Format(1) (h:MM tt)
  zip, zip4, phone, ssn
                    AFSpecial_Keystroke / AFSpecial_Format(0, 1, 2, 3)
  rate              AFPercent_Keystroke / AFPercent_Format(1, 0)
  balance           AFNumber_Format(2, 0, 2, 0, "", true) (brackets)
  age               AFRange_Validate(true, 0, true, 120)
  code              custom keystroke: capital letters only, with an alert
  email             custom validate: needs an @, with an alert
  agree, agreedOn   a check box whose mouse-up script fills agreedOn
  The document-level script "welcome" alerts and calls submitForm (a
  note; nothing is sent).

order.pdf: calculation order. a is given; c = b + 1 and b = a * 2 are
in /Fields as c, b but /CO lists b, c; d = c * 10 has a calculate
script and is not in /CO (it runs after those that are).

events.pdf: the events of the editor's Fill form tool, on two pages.
  Page 1:
  qty, price        live keystrokes (AFNumber_Keystroke: letters are
                    refused as they are typed); focus and blur scripts
                    write into status
  calc              push button "Calculate" (/A JavaScript): total =
                    qty * price, the caption becomes "Recalculate" and the
                    background green; mouse enter and exit write into
                    status
  reset             push button "Reset form" (/A /ResetForm, no script);
                    mouse down writes into status
  hello             push button "Say hello": app.response, then a Yes/No
                    alert; Yes puts the name into name
  email             its validate script asks (Yes/No) whether to keep an
                    address without an @; No rejects it
  star              push button: the check box agree turns to a red star
  clock             push button: a timer (app.setInterval) ticks into
                    ticks five times, once a second
  next              push button: the Named action NextPage
  saved             set by the document's WillSave script; DidSave alerts
                    the file name (doc.documentFileName)
  printed           set by the document's WillPrint and DidPrint scripts,
                    which count the prints in a variable
  count, counted    push button: counts its clicks with an object of the
                    document's scripts made by a constructor (Tally) and
                    writes the count into counted with the function label
                    (undo takes the object back with the field)
  shout             push button: defines label again, to shout the count
                    (undo puts the first label back)
  The document-level script "init" alerts a welcome (once per editor
  session) and counts its runs into runs.
  Page 2: its open action counts visits and sets a timer (setTimeOut,
  2 s) that fills later; its close action fills left; file shows the
  document's file name (calculated); prev goes back.
  size              editable combo box: its keystroke script refuses
                    digits typed and writes an item picked from the list
                    into picked; validate refuses "Huge"; format shows
                    "Size: " before the value
  color             list box (export values R, G, B): picking Green is
                    refused with an alert; another goes into picked, with
                    its export value (event.changeEx)
  toppings          list box that takes several items (Ctrl/Cmd-click,
                    Shift-click): its keystroke script refuses more than
                    three, and writes the items into picked (event.change
                    an array for several); validate refuses anchovies
                    with cheese (event.value an array of export values)

Usage: python3 scripts/make_acroform_js_fixtures.py [out-dir]
"""
import os
import sys

OUT = sys.argv[1] if len(sys.argv) > 1 else "tests/fixtures/acroform"


class Pdf:
    def __init__(self):
        self.objs = {}
        self.next = 1

    def add(self, body=None):
        n = self.next
        self.next += 1
        if body is not None:
            self.objs[n] = body
        return n

    def set(self, n, body):
        self.objs[n] = body

    def stream(self, data, extra=""):
        # Uncompressed, so the output is the same with any zlib.
        if isinstance(data, str):
            data = data.encode("latin-1")
        return ("<< %s /Length %d >>\nstream\n" % (extra.strip(), len(data))).encode("latin-1") + data + b"\nendstream"

    def write(self, path, root, title):
        info = self.add("<< /Title %s /Producer (pdftools make_acroform_js_fixtures.py) >>" % pstr(title))
        out = bytearray(b"%PDF-1.7\n%\xe2\xe3\xcf\xd3\n")
        offsets = {}
        for n in sorted(self.objs):
            offsets[n] = len(out)
            body = self.objs[n]
            if isinstance(body, str):
                body = body.encode("latin-1")
            out += b"%d 0 obj\n" % n + body + b"\nendobj\n"
        xref = len(out)
        size = max(self.objs) + 1
        out += b"xref\n0 %d\n0000000000 65535 f \n" % size
        for n in range(1, size):
            out += (b"%010d 00000 n \n" % offsets[n]) if n in offsets else b"0000000000 65535 f \n"
        out += b"trailer\n<< /Size %d /Root %d 0 R /Info %d 0 R >>\nstartxref\n%d\n%%%%EOF\n" % (size, root, info, xref)
        with open(path, "wb") as f:
            f.write(out)
        print("wrote", path, len(out), "bytes")


def pstr(s):
    return "(" + s.replace("\\", "\\\\").replace("(", "\\(").replace(")", "\\)").replace("\n", "\\n") + ")"


def js(code):
    return "<< /S /JavaScript /JS %s >>" % pstr(code)


class Form:
    """One page with labelled fields in rows."""

    def __init__(self, title):
        self.p = Pdf()
        self.title = title
        self.cat = self.p.add()
        self.pages = self.p.add()
        self.page = self.p.add()
        self.helv = self.p.add("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding /Name /Helv >>")
        self.zadb = self.p.add("<< /Type /Font /Subtype /Type1 /BaseFont /ZapfDingbats /Name /ZaDb >>")
        self.fields = []
        self.by_name = {}
        self.labels = []
        self.y = 700

    def box(self, w, h):
        return self.p.add(self.p.stream("0.5 0.5 0.5 RG 0.5 0.5 %g %g re s\n/Tx BMC\nEMC\n" % (w - 1, h - 1),
                                        "/Type /XObject /Subtype /Form /BBox [0 0 %g %g] /Resources << /Font << /Helv %d 0 R >> >>" % (w, h, self.helv)))

    def text(self, name, label, aa=None, value=None, w=160, extra=""):
        r = [160, self.y, 160 + w, self.y + 18]
        d = "<< /Type /Annot /Subtype /Widget /FT /Tx /T %s /Rect [%s] /F 4 /P %d 0 R /DA (/Helv 10 Tf 0 g)" % (
            pstr(name), " ".join(str(v) for v in r), self.page)
        if value is not None:
            d += " /V %s" % pstr(value)
        if aa:
            d += " /AA << %s >>" % " ".join("/%s %s" % (k, js(v)) for k, v in aa.items())
        d += " %s /AP << /N %d 0 R >> >>" % (extra, self.box(w, 18))
        n = self.p.add(d)
        self.fields.append(n)
        self.by_name[name] = n
        self.labels.append((40, self.y + 5, label))
        self.y -= 26
        return n

    def check(self, name, label, mouse_up=None):
        r = [160, self.y + 2, 174, self.y + 16]
        frame = "0.5 0.5 0.5 RG 0.5 0.5 13 13 re s\n"
        on = self.p.add(self.p.stream(frame + "q BT 0 g /ZaDb 11 Tf 2 2.5 Td (4) Tj ET Q\n",
                                      "/Type /XObject /Subtype /Form /BBox [0 0 14 14] /Resources << /Font << /ZaDb %d 0 R >> >>" % self.zadb))
        off = self.p.add(self.p.stream(frame, "/Type /XObject /Subtype /Form /BBox [0 0 14 14]"))
        d = "<< /Type /Annot /Subtype /Widget /FT /Btn /T %s /Rect [%s] /F 4 /P %d 0 R /DA (/ZaDb 0 Tf 0 g) /V /Off /AS /Off /MK << /CA (4) >>" % (
            pstr(name), " ".join(str(v) for v in r), self.page)
        if mouse_up:
            d += " /AA << /U %s >>" % js(mouse_up)
        d += " /AP << /N << /Yes %d 0 R /Off %d 0 R >> >> >>" % (on, off)
        n = self.p.add(d)
        self.fields.append(n)
        self.by_name[name] = n
        self.labels.append((40, self.y + 5, label))
        self.y -= 26
        return n

    def write(self, path, co=None, doc_scripts=None, order=None):
        p = self.p
        content = "BT /Helv 14 Tf 0 g 40 740 Td %s Tj ET\n" % pstr(self.title)
        for x, y, label in self.labels:
            content += "BT /Helv 10 Tf 0 g %g %g Td %s Tj ET\n" % (x, y, pstr(label))
        contents = p.add(p.stream(content))
        p.set(self.page, "<< /Type /Page /Parent %d 0 R /MediaBox [0 0 612 792] /Resources << /Font << /Helv %d 0 R >> >> /Contents %d 0 R /Annots [%s] >>" % (
            self.pages, self.helv, contents, " ".join("%d 0 R" % n for n in self.fields)))
        p.set(self.pages, "<< /Type /Pages /Kids [%d 0 R] /Count 1 >>" % self.page)
        fields = [self.by_name[n] for n in order] if order else self.fields
        af = "<< /Fields [%s] /DR << /Font << /Helv %d 0 R /ZaDb %d 0 R >> >> /DA (/Helv 0 Tf 0 g)" % (
            " ".join("%d 0 R" % n for n in fields), self.helv, self.zadb)
        if co:
            af += " /CO [%s]" % " ".join("%d 0 R" % self.by_name[n] for n in co)
        af = p.add(af + " >>")
        cat = "<< /Type /Catalog /Pages %d 0 R /AcroForm %d 0 R" % (self.pages, af)
        if doc_scripts:
            names = " ".join("%s %d 0 R" % (pstr(k), p.add(js(v))) for k, v in sorted(doc_scripts.items()))
            cat += " /Names << /JavaScript << /Names [%s] >> >>" % names
        p.set(self.cat, cat + " >>")
        p.write(os.path.join(OUT, os.path.basename(path)), self.cat, self.title)


CURRENCY_K = 'AFNumber_Keystroke(2, 0, 0, 0, "$", true);'
CURRENCY_F = 'AFNumber_Format(2, 0, 0, 0, "$", true);'


def invoice():
    f = Form("Invoice")
    f.text("total", "Total", {
        "C": "event.value = sumOf([\"subtotal\", \"tax\"]);",
        "F": 'AFNumber_Format(2, 0, 3, 0, "$", true);',
    })
    for n in ("1", "2"):
        f.text("qty" + n, "Quantity " + n, {
            "K": 'AFNumber_Keystroke(0, 0, 0, 0, "", true);',
            "F": 'AFNumber_Format(0, 0, 0, 0, "", true);',
        })
        f.text("price" + n, "Unit price " + n, {"K": CURRENCY_K, "F": CURRENCY_F})
        f.text("amount" + n, "Amount " + n, {
            "C": 'var q = this.getField("qty%s").value;\nvar p = this.getField("price%s").value;\nevent.value = q * p;' % (n, n),
            "F": CURRENCY_F,
        }, extra="/Ff 1")
    f.text("subtotal", "Subtotal", {
        "C": 'AFSimple_Calculate("SUM", new Array("amount1", "amount2"));',
        "F": CURRENCY_F,
    }, extra="/Ff 1")
    f.text("tax", "Tax (16%)", {
        "C": 'event.value = Math.round(this.getField("subtotal").value * TAX_RATE * 100) / 100;',
        "F": CURRENCY_F,
    }, extra="/Ff 1")
    init = """var TAX_RATE = 0.16;
// The sum of fields, as a number.
function sumOf(names) {
  var t = 0;
  for (var i = 0; i < names.length; i++) {
    var v = this.getField(names[i]).value;
    t += Number(v) || 0;
  }
  return t;
}"""
    f.write("invoice.pdf", co=["amount1", "amount2", "subtotal", "tax", "total"], doc_scripts={"init": init},
            order=["total", "qty1", "price1", "amount1", "qty2", "price2", "amount2", "subtotal", "tax"])


def formats():
    f = Form("Formats")
    f.text("date", "Date (mm/dd/yyyy)", {"K": 'AFDate_KeystrokeEx("mm/dd/yyyy");', "F": 'AFDate_FormatEx("mm/dd/yyyy");'})
    f.text("longdate", "Date (long)", {"K": 'AFDate_KeystrokeEx("dd mmmm yyyy");', "F": 'AFDate_FormatEx("dd mmmm yyyy");'})
    f.text("time", "Time", {"K": "AFTime_Keystroke(1);", "F": "AFTime_Format(1);"})
    for i, (n, label) in enumerate([("zip", "ZIP code"), ("zip4", "ZIP+4"), ("phone", "Phone"), ("ssn", "SSN")]):
        f.text(n, label, {"K": "AFSpecial_Keystroke(%d);" % i, "F": "AFSpecial_Format(%d);" % i})
    f.text("rate", "Rate", {"K": "AFPercent_Keystroke(1, 0);", "F": "AFPercent_Format(1, 0);"})
    f.text("balance", "Balance", {"K": 'AFNumber_Keystroke(2, 0, 2, 0, "", true);', "F": 'AFNumber_Format(2, 0, 2, 0, "", true);'})
    f.text("age", "Age", {"K": 'AFNumber_Keystroke(0, 0, 0, 0, "", true);', "V": "AFRange_Validate(true, 0, true, 120);"})
    f.text("code", "Code", {"K": """if (event.willCommit && !/^[A-Z]*$/.test(event.value)) {
  app.alert("Use capital letters only.");
  event.rc = false;
}"""})
    f.text("email", "Email", {"V": """if (event.value != "" && event.value.indexOf("@") < 0) {
  app.alert("Not an email address: " + event.value);
  event.rc = false;
}"""})
    f.check("agree", "I agree", mouse_up='this.getField("agreedOn").value = event.target.value == "Off" ? "" : "agreed";')
    f.text("agreedOn", "Agreement")
    welcome = """app.alert("Welcome to the form.");
this.submitForm({cURL: "https://example.com/submit", cSubmitAs: "PDF"});"""
    f.write("formats.pdf", doc_scripts={"welcome": welcome})


def order():
    f = Form("Calculation order")
    f.text("a", "a")
    f.text("c", "c = b + 1", {"C": 'event.value = this.getField("b").value + 1;'})
    f.text("b", "b = a * 2", {"C": 'event.value = this.getField("a").value * 2;'})
    f.text("d", "d = c * 10", {"C": 'event.value = this.getField("c").value * 10;'})
    f.write("order.pdf", co=["b", "c"])


class Pages:
    """Fields on several pages, placed by row."""

    def __init__(self, title, n):
        self.p = Pdf()
        self.title = title
        self.cat = self.p.add()
        self.pages = self.p.add()
        self.page_objs = [self.p.add() for _ in range(n)]
        self.helv = self.p.add("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding /Name /Helv >>")
        self.zadb = self.p.add("<< /Type /Font /Subtype /Type1 /BaseFont /ZapfDingbats /Name /ZaDb >>")
        self.fields = []
        self.annots = [[] for _ in range(n)]
        self.labels = [[] for _ in range(n)]
        self.page_aa = [None] * n
        self.y = [700] * n

    def _place(self, page, w, h, label, down=False):
        """The next row of `page`: a widget `h` high, its label on its
        first line. A list box (`down`) grows down from the top of a text
        field's row, so that it keeps the gap to the rows around it."""
        y = self.y[page]
        self.y[page] -= h + 12
        if label:
            self.labels[page].append((40, y + 5, label))
        if down:
            return [160, y + 18 - h, 160 + w, y + 18]
        return [160, y, 160 + w, y + h]

    def _add(self, page, d):
        n = self.p.add(d)
        self.fields.append(n)
        self.annots[page].append(n)
        return n

    def text(self, page, name, label, aa=None, w=200, extra=""):
        r = self._place(page, w, 18, label)
        ap = self.p.add(self.p.stream("0.5 0.5 0.5 RG 0.5 0.5 %g 17 re s\n/Tx BMC\nEMC\n" % (w - 1),
                                      "/Type /XObject /Subtype /Form /BBox [0 0 %g 18] /Resources << /Font << /Helv %d 0 R >> >>" % (w, self.helv)))
        d = "<< /Type /Annot /Subtype /Widget /FT /Tx /T %s /Rect [%s] /F 4 /P %d 0 R /DA (/Helv 10 Tf 0 g)" % (
            pstr(name), " ".join(str(v) for v in r), self.page_objs[page])
        if aa:
            d += " /AA << %s >>" % " ".join("/%s %s" % (k, js(v)) for k, v in aa.items())
        return self._add(page, d + " %s /AP << /N %d 0 R >> >>" % (extra, ap))

    def button(self, page, name, caption, action, aa=None, w=120):
        r = self._place(page, w, 22, None)
        tw = len(caption) * 5.0
        ap = self.p.add(self.p.stream(
            "q 0.85 g 0 0 %g 22 re f 0.4 G 1 w 0.5 0.5 %g 21 re S Q\nBT /Helv 10 Tf 0 g %g 7 Td %s Tj ET\n" % (w, w - 1, max(2, (w - tw) / 2), pstr(caption)),
            "/Type /XObject /Subtype /Form /BBox [0 0 %g 22] /Resources << /Font << /Helv %d 0 R >> >>" % (w, self.helv)))
        d = "<< /Type /Annot /Subtype /Widget /FT /Btn /Ff 65536 /T %s /Rect [%s] /F 4 /P %d 0 R /DA (/Helv 10 Tf 0 g)" % (
            pstr(name), " ".join(str(v) for v in r), self.page_objs[page])
        d += " /MK << /CA %s /BG [0.85] /BC [0.4] >> /BS << /W 1 /S /S >> /H /P /A %s" % (pstr(caption), action)
        if aa:
            d += " /AA << %s >>" % " ".join("/%s %s" % (k, js(v)) for k, v in aa.items())
        return self._add(page, d + " /AP << /N %d 0 R >> >>" % ap)

    def check(self, page, name, label):
        r = self._place(page, 14, 14, label)
        frame = "0.5 0.5 0.5 RG 0.5 0.5 13 13 re s\n"
        on = self.p.add(self.p.stream(frame + "q BT 0 g /ZaDb 11 Tf 2 2.5 Td (4) Tj ET Q\n",
                                      "/Type /XObject /Subtype /Form /BBox [0 0 14 14] /Resources << /Font << /ZaDb %d 0 R >> >>" % self.zadb))
        off = self.p.add(self.p.stream(frame, "/Type /XObject /Subtype /Form /BBox [0 0 14 14]"))
        d = "<< /Type /Annot /Subtype /Widget /FT /Btn /T %s /Rect [%s] /F 4 /P %d 0 R /DA (/ZaDb 0 Tf 0 g) /V /Off /AS /Off /MK << /CA (4) /BC [0.5] >> /BS << /W 1 >>" % (
            pstr(name), " ".join(str(v) for v in r), self.page_objs[page])
        return self._add(page, d + " /AP << /N << /Yes %d 0 R /Off %d 0 R >> >> >>" % (on, off))

    def choice(self, page, name, label, options, combo=True, edit=False, aa=None, w=200, multi=False):
        """A combo box (edit: one that can be typed into) or list box
        (multi: one that takes several items); options are texts or
        (export, text) pairs."""
        h = 18 if combo else 14 * len(options) + 4
        r = self._place(page, w, h, label, down=not combo)
        ap = self.p.add(self.p.stream("0.5 0.5 0.5 RG 0.5 0.5 %g %g re s\n/Tx BMC\nEMC\n" % (w - 1, h - 1),
                                      "/Type /XObject /Subtype /Form /BBox [0 0 %g %g] /Resources << /Font << /Helv %d 0 R >> >>" % (w, h, self.helv)))
        opt = " ".join("[%s %s]" % (pstr(o[0]), pstr(o[1])) if isinstance(o, tuple) else pstr(o) for o in options)
        ff = (131072 if combo else 0) | (262144 if edit else 0) | (2097152 if multi else 0)
        d = "<< /Type /Annot /Subtype /Widget /FT /Ch /Ff %d /T %s /Opt [%s] /Rect [%s] /F 4 /P %d 0 R /DA (/Helv 10 Tf 0 g)" % (
            ff, pstr(name), opt, " ".join(str(v) for v in r), self.page_objs[page])
        if aa:
            d += " /AA << %s >>" % " ".join("/%s %s" % (k, js(v)) for k, v in aa.items())
        return self._add(page, d + " /AP << /N %d 0 R >> >>" % ap)

    def write(self, path, doc_scripts=None, doc_aa=None):
        p = self.p
        for i, page in enumerate(self.page_objs):
            content = "BT /Helv 14 Tf 0 g 40 740 Td %s Tj ET\n" % pstr("%s, page %d" % (self.title, i + 1))
            for x, y, label in self.labels[i]:
                content += "BT /Helv 10 Tf 0 g %g %g Td %s Tj ET\n" % (x, y, pstr(label))
            contents = p.add(p.stream(content))
            d = "<< /Type /Page /Parent %d 0 R /MediaBox [0 0 612 792] /Resources << /Font << /Helv %d 0 R >> >> /Contents %d 0 R /Annots [%s]" % (
                self.pages, self.helv, contents, " ".join("%d 0 R" % n for n in self.annots[i]))
            if self.page_aa[i]:
                d += " /AA << %s >>" % " ".join("/%s %s" % (k, js(v)) for k, v in self.page_aa[i].items())
            p.set(page, d + " >>")
        p.set(self.pages, "<< /Type /Pages /Kids [%s] /Count %d >>" % (" ".join("%d 0 R" % n for n in self.page_objs), len(self.page_objs)))
        af = p.add("<< /Fields [%s] /DR << /Font << /Helv %d 0 R /ZaDb %d 0 R >> >> /DA (/Helv 0 Tf 0 g) >>" % (
            " ".join("%d 0 R" % n for n in self.fields), self.helv, self.zadb))
        cat = "<< /Type /Catalog /Pages %d 0 R /AcroForm %d 0 R" % (self.pages, af)
        if doc_scripts:
            names = " ".join("%s %d 0 R" % (pstr(k), p.add(js(v))) for k, v in sorted(doc_scripts.items()))
            cat += " /Names << /JavaScript << /Names [%s] >> >>" % names
        if doc_aa:
            cat += " /AA << %s >>" % " ".join("/%s %s" % (k, js(v)) for k, v in doc_aa.items())
        p.set(self.cat, cat + " >>")
        p.write(os.path.join(OUT, os.path.basename(path)), self.cat, self.title)


def events():
    f = Pages("Form events", 2)
    focus = lambda what: {"Fo": 'this.getField("status").value = "Editing the %s";' % what, "Bl": 'this.getField("status").value = "";'}
    qty = dict(focus("quantity"), K='AFNumber_Keystroke(0, 0, 0, 0, "", true);')
    f.text(0, "qty", "Quantity", qty)
    price = dict(focus("price"), K=CURRENCY_K, F=CURRENCY_F)
    f.text(0, "price", "Unit price", price)
    f.text(0, "total", "Total", {"F": CURRENCY_F}, extra="/Ff 1")
    f.text(0, "status", "Status", extra="/Ff 1")
    f.button(0, "calc", "Calculate", js("""var q = this.getField("qty").value, p = this.getField("price").value;
this.getField("total").value = q * p;
var b = this.getField("calc");
b.buttonSetCaption("Recalculate");
b.fillColor = ["RGB", 0.75, 0.9, 0.75];"""), aa={
        "E": 'this.getField("status").value = "Click to calculate the total";',
        "X": 'this.getField("status").value = "";',
    })
    f.button(0, "reset", "Reset form", "<< /S /ResetForm >>", aa={"D": 'this.getField("status").value = "Resetting";'})
    f.text(0, "name", "Name")
    f.button(0, "hello", "Say hello", js("""var n = app.response({cQuestion: "What is your name?", cTitle: "Hello", cDefault: "World"});
if (n !== null) {
  var r = app.alert({cMsg: "Put " + n + " into the Name field?", cTitle: "Hello", nIcon: 2, nType: 2});
  if (r == 4) this.getField("name").value = n;
}"""))
    f.text(0, "email", "Email", {"V": """if (event.value && event.value.indexOf("@") < 0 &&
    app.alert("'" + event.value + "' has no @. Keep it?", 2, 2, "Email") != 4) event.rc = false;"""})
    f.check(0, "agree", "I agree")
    f.button(0, "star", "Star check box", js("""var c = this.getField("agree");
c.style = style.st;
c.strokeColor = color.red;
c.textColor = color.red;"""))
    f.text(0, "ticks", "Clock", extra="/Ff 1")
    f.button(0, "clock", "Start clock", js("""if (!clock) {
  ticks = 0;
  clock = app.setInterval("ticks++; this.getField('ticks').value = 'tick ' + ticks; if (ticks >= 5) { app.clearInterval(clock); clock = null; }", 1000);
}"""))
    f.text(0, "saved", "Saved", extra="/Ff 1")
    f.text(0, "runs", "Document scripts", extra="/Ff 1")
    f.button(0, "next", "Next page", "<< /S /Named /N /NextPage >>")
    f.text(0, "printed", "Printing", extra="/Ff 1")
    f.button(0, "count", "Count clicks", js('count = tally.up();\nthis.getField("counted").value = label(count);'))
    f.text(0, "counted", "Clicks", extra="/Ff 1")
    f.button(0, "shout", "Shout the count", js('label = function (n) { return "CLICKED " + n + " TIMES"; };\nthis.getField("counted").value = label(count);'))
    f.text(1, "visits", "Visits to this page", extra="/Ff 1")
    f.text(1, "later", "Two seconds later", extra="/Ff 1")
    f.text(1, "left", "Left at", extra="/Ff 1")
    f.text(1, "file", "File name", {"C": "event.value = this.documentFileName;"}, extra="/Ff 1")
    f.button(1, "prev", "Previous page", "<< /S /Named /N /PrevPage >>")
    f.choice(1, "size", "Size (type or pick)", ["Small", "Medium", "Large"], edit=True, aa={
        "K": """if (!event.willCommit) {
  if (!event.changeEx && /[0-9]/.test(event.change)) event.rc = false;
  else if (event.changeEx) this.getField("picked").value = "Size picked: " + event.change;
}""",
        "V": 'if (/^huge$/i.test(event.value)) { app.alert("There is no huge size.", 1, 0, "Size"); event.rc = false; }',
        "F": 'if (event.value) event.value = "Size: " + event.value;',
    })
    f.choice(1, "color", "Colour", [("R", "Red"), ("G", "Green"), ("B", "Blue")], combo=False, aa={
        "K": """if (!event.willCommit) {
  if (event.change == "Green") { app.alert("Green is sold out.", 1, 0, "Colour"); event.rc = false; }
  else this.getField("picked").value = "Colour picked: " + event.change + " (" + event.changeEx + ")";
}""",
    })
    f.choice(1, "toppings", "Toppings (several)", [("ch", "Cheese"), ("ol", "Olives"), ("pe", "Peppers"), ("an", "Anchovies")],
             combo=False, multi=True, aa={
        "K": """if (!event.willCommit) {
  var n = typeof event.changeEx == "object" ? event.changeEx.length : (event.changeEx ? 1 : 0);
  if (n > 3) { app.alert("Three toppings at most.", 1, 0, "Toppings"); event.rc = false; }
  else this.getField("picked").value = "Toppings: " + event.change;
}""",
        "V": """var v = [].concat(event.value);
if (v.indexOf("an") >= 0 && v.indexOf("ch") >= 0) { app.alert("No anchovies with cheese.", 1, 0, "Toppings"); event.rc = false; }""",
    })
    f.text(1, "picked", "Picked", extra="/Ff 1")
    f.page_aa[1] = {
        "O": """this.getField("visits").value = Number(this.getField("visits").value) + 1;
this.getField("later").value = "";
app.setTimeOut("this.getField('later').value = 'Filled 2 seconds after page 2 opened';", 2000);""",
        "C": 'this.getField("left").value = "Page " + (this.pageNum + 1) + " was left at " + util.printd("HH:MM:ss", new Date());',
    }
    init = """var ticks = 0, clock = null, prints = 0, count = 0;
function Tally() { this.n = 0; }
Tally.prototype.up = function () { return ++this.n; };
var tally = new Tally();
function label(n) { return "clicked " + n + " time(s)"; }
var runs = (typeof runs == "number" ? runs : 0) + 1;
this.getField("runs").value = "ran " + runs + " time(s)";
app.alert("This form runs its scripts in the editor.", 3, 0, "Welcome");"""
    f.write("events.pdf", doc_scripts={"init": init}, doc_aa={
        "WS": 'this.getField("saved").value = "Saved on " + util.printd("yyyy-mm-dd HH:MM", new Date());',
        "DS": 'app.alert("Saved as " + this.documentFileName + " (" + this.path + ").", 3);',
        "WP": 'prints++;\nthis.getField("printed").value = "Print " + prints + " started";',
        "DP": 'this.getField("printed").value = "Printed " + prints + " time(s)";',
    })


if __name__ == "__main__":
    os.makedirs(OUT, exist_ok=True)
    invoice()
    formats()
    order()
    events()
