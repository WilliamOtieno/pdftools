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


if __name__ == "__main__":
    os.makedirs(OUT, exist_ok=True)
    invoice()
    formats()
    order()
