#!/usr/bin/env python3
"""Generate the XFA fixtures in tests/fixtures/xfa/ (python3 stdlib only),
laid out the way Adobe LiveCycle / AEM Designer saves them.

hybrid.pdf: a static form. The XFA template is mirrored by AcroForm
fields named by SOM path (form1[0].Page1[0].Name[0]), and /XFA is an
array of packets: preamble, config, template, datasets, postamble.
  Name          text, prefilled "Jane Doe" in /V and in the datasets
  Address       named subform: Street, and an unnamed subform with City, Zip
  Agree         check box, items 1 / 0
  Color         radio group (exclGroup) red / green / blue
  Country       drop-down, display Kenya / Uganda / Tanzania, save KE / UG / TZ
  BirthDate     date field
  Notes         bind match="none" (not saved in the data)
  Email         bind match="dataRef" ref="$.Contact.Email"
The datasets packet already has data for Name and an empty Address group.

dynamic.pdf: an XFA-only form. The AcroForm has no fields, the catalog
has /NeedsRendering, the one page is the "Please wait" placeholder, and
/XFA is one XDP stream without a datasets packet.
  Applicant     FullName (text), Age (numeric), Member (check box),
                Plan (exclGroup basic / premium), Languages (multi-select list)
  Items.Item    repeating subform (occur initial 2): Description, Quantity

scripted.pdf: an XFA-only form with FormCalc and JavaScript scripts, laid
out like dynamic.pdf. Order has the customer (null test, format test,
script test), names and dates calculated in both languages, a repeating
Items.Item subform (Qty * Price = Amount), totals out of document order
(Total before Subtotal and Tax), a FormCalc function and foreach, a
JavaScript script object (Money), initialize and form:ready events, a
message box, calculations with override disabled, ignore and error, and
scripts that fail: a syntax error, an unknown function, an endless loop
(stopped by the step budget) and Get (refused). JavaScript's eval and
FormCalc's Eval("1 + 1") give 2.

scripted-hybrid.pdf: a static form with scripts, its AcroForm fields
named by SOM path: two order lines (Amount1 in FormCalc, Amount2 in
JavaScript), Total, Tax, a greeting and a code with a format test.

events.pdf: an XFA-only form with interactive events, laid out like
dynamic.pdf.
  Customer.Name     change (upper-cases what is typed through
                    xfa.event.change) and exit (sets Greeting)
  Customer.Code     maxChars 5, with a full event (a message)
  Items.Item        repeating subform (occur min 1, max 10, initial 1):
                    No (set by indexChange), Description, Qty, Price,
                    Amount (calculated) and a Remove button whose click
                    removes its row
  AddRow            button: click adds a row (Items._Item.addInstance)
  Rows              exit sets the number of rows (setInstances)
  Count, Total      calculated (Items._Item.count, Sum)
  Saved             set by a preSave event

events-hybrid.pdf: a static form with events, its AcroForm fields named
by SOM path: Name (exit sets Shout), a Copy button (click copies Name
into Copy) and an AddRow button whose addInstance is refused (the rows
of a static form are fixed).

actions.pdf: an XFA-only form whose buttons do what a viewer does
outside the form, with the events around it:
  Name              a value for the data
  Printed           set by prePrint and postPrint events
  Signed            set by preSign and postSign events
  Submitted         set by preSubmit and postSubmit events
  Send              button: submits the form (format xml) to a URL
  Print             button: xfa.host.print
  Export, Import    buttons: xfa.host.exportData (XML), importData
  Remerge           button: adds a row, merges the form with its data
                    again (xfa.form.remerge) and sets Merged
  Rows.Row          repeating subform (min 1) with a field A
and a docClose event with a message.

state.pdf: an XFA-only form saved with restoreState="auto", whose Change
button alters how the form looks:
  Name              its caption becomes "Full name", its fill yellow
  Extra             hidden
  Locked            read-only (access readOnly)
  Choice            drop-down One / Two; Three is added
  Note              not bound to the data (bind none): its value is kept
                    in the form state
  Seen              initialize: what the scripts find when the form opens

prototypes.pdf: an XFA-only form built from prototypes (use, usehref), as
Designer's fragments and styles are, with data in XML attributes:
  proto             TextBase (a text field with its font, border and
                    caption), Address (a subform with Street and City),
                    Big (a font) and Money (a numeric field using TextBase)
  Name, Email       usehref="#TextBase" and use="#TextBase"
  Home, Work        subforms from Address (use="$template.form1.#proto.
                    Address" and usehref=".#som(...)")
  Total             usehref="#Money" with its own font use="#Big"
  Customer.Id       bound to the data attribute id (dataRef $.id)
  Customer.Level    a global field, bound to the attribute Level
The datasets packet has <Customer id="C-42" Level="gold">.

fragments.pdf: an XFA-only form whose template takes its parts from
fragment files next to it, as Designer's fragment libraries are:
  Name          usehref="fragments/lib.xdp#TextBase" (by id)
  Home          usehref="fragments/lib.xdp#som($template.#subform.Address)"
                (by SOM): Street and City, which use TextBase in lib.xdp,
                and Contact from parts/contact.xdp#ContactId (a file in a
                subdirectory), whose Phone and Email use ../lib.xdp#TextBase
  Extra         usehref="fragments/missing.xdp#ExtraId", a file that does
                not exist: Extra keeps only its own field Note
fragments/lib.xdp is an XDP with a template, fragments/parts/contact.xdp a
bare template. The datasets packet has values for Name, Street and Phone.

Usage: python3 scripts/make_xfa_fixtures.py [out-dir]
"""
import os
import sys
import struct

OUT = sys.argv[1] if len(sys.argv) > 1 else "tests/fixtures/xfa"

PREAMBLE = '<xdp:xdp xmlns:xdp="http://ns.adobe.com/xdp/" timeStamp="2024-05-02T09:30:00Z" uuid="6c1f8a6e-3f0b-4a7d-9c42-1d2f3e4a5b6c">'
POSTAMBLE = "</xdp:xdp>"

CONFIG = """<config xmlns="http://www.xfa.org/schema/xci/3.1/">
<agent name="designer">
   <destination>pdf</destination>
   <pdf>
      <fontInfo/>
   </pdf>
</agent>
<present>
   <pdf>
      <version>1.7</version>
      <adobeExtensionLevel>8</adobeExtensionLevel>
   </pdf>
   <common/>
   <xdp>
      <packets>*</packets>
   </xdp>
</present>
</config>"""


def text_field(name, x, y, w, caption, extra="", ui="<textEdit><border><edge stroke=\"lowered\"/></border><margin/></textEdit>", reserve="25mm"):
    return f"""<field name="{name}" x="{x}" y="{y}" w="{w}" h="8mm">
   <ui>
      {ui}
   </ui>
   <font typeface="Helvetica"/>
   <margin topInset="1mm" bottomInset="1mm" leftInset="1mm" rightInset="1mm"/>
   <para vAlign="middle"/>
   <caption reserve="{reserve}">
      <para vAlign="middle"/>
      <value>
         <text>{caption}</text>
      </value>
   </caption>{extra}
</field>"""


def radio(caption, value, x):
    return f"""<field w="30mm" h="8mm" x="{x}">
      <ui>
         <checkButton shape="round">
            <border>
               <edge stroke="lowered"/>
               <fill/>
            </border>
         </checkButton>
      </ui>
      <font typeface="Helvetica"/>
      <margin leftInset="1mm" rightInset="1mm"/>
      <para vAlign="middle"/>
      <caption placement="right" reserve="20mm">
         <para vAlign="middle"/>
         <value>
            <text>{caption}</text>
         </value>
      </caption>
      <items>
         <text>{value}</text>
      </items>
   </field>"""


CHECK_UI = """<checkButton size="4mm">
         <border>
            <edge stroke="lowered"/>
            <fill/>
         </border>
      </checkButton>"""

HYBRID_TEMPLATE = f"""<template xmlns="http://www.xfa.org/schema/xfa-template/3.3/"><?formServer defaultPDFRenderFormat acrobat10.0static?>
<subform name="form1" layout="tb" locale="en_US" restoreState="auto">
<pageSet>
   <pageArea name="Page1" id="Page1">
      <contentArea x="0.25in" y="0.25in" w="8in" h="10.5in"/>
      <medium stock="letter" short="8.5in" long="11in"/>
   </pageArea>
</pageSet>
<subform w="8in" h="10.5in" name="Page1">
<draw name="Title" x="10mm" y="5mm" w="150mm" h="10mm">
   <ui>
      <textEdit/>
   </ui>
   <value>
      <text>Membership application</text>
   </value>
   <font typeface="Helvetica" size="14pt" weight="bold"/>
</draw>
{text_field("Name", "10mm", "20mm", "120mm", "Name", extra='''
   <assist>
      <toolTip>Full name</toolTip>
   </assist>''')}
<subform name="Address" x="10mm" y="32mm" w="180mm" h="22mm">
{text_field("Street", "0mm", "0mm", "120mm", "Street")}
<subform x="0mm" y="11mm" w="180mm" h="11mm">
{text_field("City", "0mm", "0mm", "80mm", "City")}
{text_field("Zip", "85mm", "0mm", "45mm", "ZIP", reserve="12mm")}
</subform>
</subform>
<field name="Agree" x="10mm" y="58mm" w="60mm" h="8mm">
   <ui>
      {CHECK_UI}
   </ui>
   <font typeface="Helvetica"/>
   <margin leftInset="1mm" rightInset="1mm"/>
   <para vAlign="middle"/>
   <caption placement="right" reserve="50mm">
      <para vAlign="middle"/>
      <value>
         <text>I agree to the terms</text>
      </value>
   </caption>
   <items>
      <integer>1</integer>
      <integer>0</integer>
   </items>
</field>
<exclGroup name="Color" x="10mm" y="70mm">
   {radio("Red", "red", "0mm")}
   {radio("Green", "green", "35mm")}
   {radio("Blue", "blue", "70mm")}
   <border>
      <edge presence="hidden"/>
   </border>
</exclGroup>
{text_field("Country", "10mm", "82mm", "90mm", "Country", ui='<choiceList><border><edge stroke="lowered"/></border><margin/></choiceList>', extra='''
   <items>
      <text>Kenya</text>
      <text>Uganda</text>
      <text>Tanzania</text>
   </items>
   <items save="1" presence="hidden">
      <text>KE</text>
      <text>UG</text>
      <text>TZ</text>
   </items>''')}
{text_field("BirthDate", "10mm", "94mm", "90mm", "Date of birth", ui='<dateTimeEdit><border><edge stroke="lowered"/></border><margin/></dateTimeEdit>', extra='''
   <value>
      <date/>
   </value>''')}
{text_field("Notes", "10mm", "106mm", "120mm", "Office notes", extra='''
   <bind match="none"/>''')}
{text_field("Email", "10mm", "118mm", "120mm", "Email", extra='''
   <bind match="dataRef" ref="$.Contact.Email"/>''')}
</subform>
<proto/>
</subform>
</template>"""

HYBRID_DATASETS = """<xfa:datasets xmlns:xfa="http://www.xfa.org/schema/xfa-data/1.0/">
<xfa:data>
<form1><Page1><Name>Jane Doe</Name><Address xfa:dataNode="dataGroup"/></Page1></form1>
</xfa:data>
</xfa:datasets>"""

DYNAMIC_TEMPLATE = f"""<template xmlns="http://www.xfa.org/schema/xfa-template/3.3/"><?formServer defaultPDFRenderFormat acrobat10.0dynamic?>
<subform name="form1" layout="tb" locale="en_US" restoreState="auto">
<pageSet>
   <pageArea name="Page1" id="Page1">
      <contentArea x="0.25in" y="0.25in" w="8in" h="10.5in"/>
      <medium stock="letter" short="8.5in" long="11in"/>
   </pageArea>
</pageSet>
<subform name="Applicant" layout="tb" w="8in">
{text_field("FullName", "0mm", "0mm", "120mm", "Full name")}
{text_field("Age", "0mm", "0mm", "60mm", "Age", ui='<numericEdit><border><edge stroke="lowered"/></border><margin/></numericEdit>', extra='''
   <value>
      <integer/>
   </value>''')}
<field name="Member" w="60mm" h="8mm">
   <ui>
      {CHECK_UI}
   </ui>
   <font typeface="Helvetica"/>
   <caption placement="right" reserve="50mm">
      <value>
         <text>Existing member</text>
      </value>
   </caption>
   <items>
      <integer>1</integer>
      <integer>0</integer>
   </items>
</field>
<exclGroup name="Plan" layout="lr-tb" w="120mm">
   {radio("Basic", "basic", "0mm")}
   {radio("Premium", "premium", "0mm")}
</exclGroup>
{text_field("Languages", "0mm", "0mm", "90mm", "Languages", ui='<choiceList open="multiSelect"><border><edge stroke="lowered"/></border><margin/></choiceList>', extra='''
   <items>
      <text>English</text>
      <text>Swahili</text>
      <text>French</text>
   </items>''').replace('h="8mm"', 'h="20mm"')}
</subform>
<subform name="Items" layout="tb" w="8in">
<subform name="Item" layout="lr-tb" w="8in">
   <occur min="1" max="-1" initial="2"/>
{text_field("Description", "0mm", "0mm", "120mm", "Item")}
{text_field("Quantity", "0mm", "0mm", "50mm", "Qty", ui='<numericEdit><border><edge stroke="lowered"/></border><margin/></numericEdit>', reserve="12mm")}
</subform>
</subform>
<proto/>
</subform>
</template>"""

def esc(code):
    return code.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")


def script(code, js=False):
    ct = ' contentType="application/x-javascript"' if js else ""
    return "<script%s>%s</script>" % (ct, esc(code))


def calc(code, js=False, override=None):
    o = ' override="%s"' % override if override else ""
    return "\n   <calculate%s>%s</calculate>" % (o, script(code, js))


def event(activity, code, js=False, ref=None):
    r = ' ref="%s"' % ref if ref else ""
    return '\n   <event activity="%s"%s>%s</event>' % (activity, r, script(code, js))


def validate(attrs, message=None, picture=None, code=None, js=False):
    body = ""
    if picture:
        body += "<picture>%s</picture>" % esc(picture)
    if code:
        body += script(code, js)
    if message:
        body += '<message><text name="%s">%s</text></message>' % message
    return "\n   <validate %s>%s</validate>" % (attrs, body)


NUMERIC = '<numericEdit><border><edge stroke="lowered"/></border><margin/></numericEdit>'
DATE = '<dateTimeEdit><border><edge stroke="lowered"/></border><margin/></dateTimeEdit>'


def value(kind, attrs=""):
    return "\n   <value><%s%s/></value>" % (kind, attrs)


def sfield(name, caption, extra="", ui=None, w="120mm"):
    """A field of a flowed (tb) subform."""
    if ui is None:
        return text_field(name, "0mm", "0mm", w, caption, extra=extra)
    return text_field(name, "0mm", "0mm", w, caption, extra=extra, ui=ui)


AMOUNT_FC = "if (HasValue(Qty) & HasValue(Price)) then Qty * Price else null endif"
LINES_FC = """func Filled(v) do
   if (HasValue(v)) then 1 else 0 endif
endfunc
var n = 0
foreach d in (Items.Item[*].Description) do
   n = n + Filled(d)
endfor
n"""
LEVEL_JS = """var t = this.resolveNode("Subtotal").rawValue;
if (t > 1000) "gold";
else if (t > 500) "silver";
else "bronze";"""
JS_SUBTOTAL = """var items = Items.resolveNodes("Item[*]");
var sum = 0;
for (var i = 0; i < items.length; i++) {
   var a = items.item(i).Amount.rawValue;
   if (a !== null) sum += a;
}
sum;"""
GREETING_JS = """var f = FirstName.rawValue;
f === null ? "" : "Dear " + f + (LastName.isNull ? "" : " " + LastName.rawValue) + ",";"""
DUE_JS = """if (OrderDate.isNull) {
   null;
} else {
   var d = util.scand("yyyy-mm-dd", OrderDate.rawValue);
   d.setDate(d.getDate() + 30);
   util.printd("yyyy-mm-dd", d);
}"""
MONEY_JS = """var taxRate = 0.16;
function round2(x) {
   return Math.round(x * 100) / 100;
}"""

SCRIPTED_TEMPLATE = f"""<template xmlns="http://www.xfa.org/schema/xfa-template/3.3/"><?formServer defaultPDFRenderFormat acrobat10.0dynamic?>
<subform name="form1" layout="tb" locale="en_US" restoreState="auto">
<pageSet>
   <pageArea name="Page1" id="Page1">
      <contentArea x="0.25in" y="0.25in" w="8in" h="10.5in"/>
      <medium stock="letter" short="8.5in" long="11in"/>
   </pageArea>
</pageSet>
<subform name="Order" layout="tb" w="8in">
<variables>
   <script name="Money" contentType="application/x-javascript">{esc(MONEY_JS)}</script>
</variables>
{sfield("Customer", "Customer", validate('nullTest="error"', ("nullTest", "Enter the customer's name")))}
{sfield("FirstName", "First name")}
{sfield("LastName", "Last name")}
{sfield("FullName", "Full name", calc('if (HasValue(FirstName) | HasValue(LastName)) then Ltrim(Rtrim(Concat(FirstName, " ", LastName))) else null endif'))}
{sfield("Phone", "Phone", validate('formatTest="error"', ("formatTest", "Phone numbers have ten digits"), picture="text{999-999-9999}"))}
{sfield("Email", "Email", validate('scriptTest="warning"', ("scriptTest", "An email address needs an @"), code='At($, "@") > 1'))}
{sfield("OrderDate", "Order date", value("date") + event("initialize", 'if (HasValue($) == 0) then $ = "2024-03-01" endif'), ui=DATE)}
{sfield("DueDate", "Due date", value("date") + calc('if (HasValue(OrderDate)) then Num2Date(Date2Num(OrderDate, "YYYY-MM-DD") + 30, "YYYY-MM-DD") else null endif'), ui=DATE)}
{sfield("DueDateJs", "Due date (JS)", calc(DUE_JS, js=True))}
{sfield("Status", "Status", event("initialize", 'if (this.isNull) this.rawValue = "new";', js=True))}
<subform name="Items" layout="tb" w="8in">
<subform name="Item" layout="lr-tb" w="8in">
   <occur min="1" max="-1" initial="3"/>
{sfield("Description", "Item", w="80mm")}
{sfield("Qty", "Qty", value("integer") + validate('scriptTest="error"', ("scriptTest", "Quantities must be more than zero"), code="this.isNull || this.rawValue > 0", js=True), ui=NUMERIC, w="30mm")}
{sfield("Price", "Price", value("decimal", ' fracDigits="2"'), ui=NUMERIC, w="40mm")}
{sfield("Amount", "Amount", value("decimal", ' fracDigits="2"') + calc(AMOUNT_FC), ui=NUMERIC, w="40mm")}
</subform>
</subform>
{sfield("Total", "Total", value("decimal") + calc("Subtotal + Tax"), ui=NUMERIC)}
{sfield("Subtotal", "Subtotal", value("decimal") + calc("Sum(Items.Item[*].Amount)"), ui=NUMERIC)}
{sfield("Tax", "Tax", value("decimal") + calc("Round(Subtotal * 0.16, 2)"), ui=NUMERIC)}
{sfield("Discount", "Discount", value("decimal") + calc("if (Subtotal > 1000) then Round(Subtotal * 0.1, 2) elseif (Subtotal > 500) then Round(Subtotal * 0.05, 2) else 0 endif"), ui=NUMERIC)}
{sfield("LineCount", "Lines", value("integer") + calc(LINES_FC), ui=NUMERIC)}
{sfield("Level", "Level", calc(LEVEL_JS, js=True))}
{sfield("JsSubtotal", "Subtotal (JS)", value("decimal") + calc(JS_SUBTOTAL, js=True), ui=NUMERIC)}
{sfield("JsTotal", "Total (JS)", value("decimal") + calc("Money.round2(JsSubtotal.rawValue * (1 + Money.taxRate));", js=True), ui=NUMERIC)}
{sfield("ItemCount", "Items (JS)", value("integer") + calc("Items._Item.count;", js=True), ui=NUMERIC)}
{sfield("Greeting", "Greeting", calc(GREETING_JS, js=True))}
{sfield("Shipping", "Shipping", value("decimal") + calc("25", override="disabled"), ui=NUMERIC)}
{sfield("Handling", "Handling", value("decimal") + calc("5", override="ignore"), ui=NUMERIC)}
{sfield("Insurance", "Insurance", value("decimal") + calc("2"), ui=NUMERIC)}
{sfield("Ready", "Ready", event("ready", 'this.rawValue = "ready";', js=True, ref="$form"))}
{sfield("Welcome", "Welcome", event("initialize", 'xfa.host.messageBox("Welcome to the order form");', js=True))}
{sfield("Broken", "Broken", calc("1 +"))}
{sfield("BrokenJs", "Broken (JS)", calc("noSuchFunction(1);", js=True))}
{sfield("Spin", "Spin", calc("var i = 0;\nwhile (true) {\n   i++;\n}", js=True))}
{sfield("Sneaky", "Eval", calc('Eval("1 + 1")'))}
{sfield("Fetch", "Get", calc('Get("http://example.com/")'))}
{sfield("SneakyJs", "eval (JS)", calc('eval("1 + 1");', js=True))}
</subform>
<proto/>
</subform>
</template>"""

SCRIPTED_HYBRID_FIELDS = [
    # name, caption, template extra, x, y, w
    ("Name", "Name", "", 10, 20, 120),
    ("Greeting", "Greeting", calc('if (HasValue(Name)) then Concat("Hello, ", Name, "!") else null endif'), 10, 30, 120),
    ("Qty1", "Qty 1", value("integer"), 10, 45, 50),
    ("Price1", "Price 1", value("decimal", ' fracDigits="2"'), 65, 45, 60),
    ("Amount1", "Amount 1", value("decimal", ' fracDigits="2"') + calc("Qty1 * Price1"), 130, 45, 60),
    ("Qty2", "Qty 2", value("integer"), 10, 55, 50),
    ("Price2", "Price 2", value("decimal", ' fracDigits="2"'), 65, 55, 60),
    ("Amount2", "Amount 2", value("decimal", ' fracDigits="2"') + calc("Qty2.rawValue * Price2.rawValue;", js=True), 130, 55, 60),
    ("Total", "Total", value("decimal", ' fracDigits="2"') + calc("Sum(Amount1, Amount2)"), 130, 70, 60),
    ("Tax", "Tax", value("decimal", ' fracDigits="2"') + calc("Math.round(Total.rawValue * 16) / 100;", js=True), 130, 80, 60),
    ("Code", "Code", validate('formatTest="error"', ("formatTest", "Codes are two letters and three digits, like AB123"), picture="text{AA-999}"), 10, 95, 80),
]


def scripted_hybrid_template():
    fields = []
    for name, caption, extra, x, y, w in SCRIPTED_HYBRID_FIELDS:
        ui = NUMERIC if value("integer") in extra or "<decimal" in extra else '<textEdit><border><edge stroke="lowered"/></border><margin/></textEdit>'
        fields.append(text_field(name, "%dmm" % x, "%dmm" % y, "%dmm" % w, caption, extra=extra, ui=ui))
    body = "\n".join(fields)
    return f"""<template xmlns="http://www.xfa.org/schema/xfa-template/3.3/"><?formServer defaultPDFRenderFormat acrobat10.0static?>
<subform name="form1" layout="tb" locale="en_US" restoreState="auto">
<pageSet>
   <pageArea name="Page1" id="Page1">
      <contentArea x="0.25in" y="0.25in" w="8in" h="10.5in"/>
      <medium stock="letter" short="8.5in" long="11in"/>
   </pageArea>
</pageSet>
<subform w="8in" h="10.5in" name="Page1">
{body}
</subform>
<proto/>
</subform>
</template>"""


SCRIPTED_HYBRID_DATASETS = """<xfa:datasets xmlns:xfa="http://www.xfa.org/schema/xfa-data/1.0/">
<xfa:data>
<form1><Page1/></form1>
</xfa:data>
</xfa:datasets>"""

BUTTON_UI = '<button highlight="inverted"/>'


def button(name, caption, code, x="0mm", y="0mm", w="30mm", js=True):
    # The caption's reserve spares PDF.js from measuring its text (which
    # it cannot without the font).
    return f"""<field name="{name}" x="{x}" y="{y}" w="{w}" h="8mm">
   <ui>
      {BUTTON_UI}
   </ui>
   <font typeface="Helvetica"/>
   <border hand="right">
      <edge stroke="raised"/>
      <fill>
         <color value="212,208,200"/>
      </fill>
   </border>
   <bind match="none"/>
   <caption reserve="{w}" placement="inline">
      <para hAlign="center" vAlign="middle"/>
      <value>
         <text>{caption}</text>
      </value>
   </caption>{event("click", code, js=js)}
</field>"""


NAME_CHANGE_JS = "xfa.event.change = xfa.event.change.toUpperCase();"
NAME_EXIT_JS = 'Greeting.rawValue = this.isNull ? null : "Hello, " + this.rawValue + "!";'
ROWS_EXIT_JS = "if (!this.isNull) Items._Item.setInstances(Math.max(1, Math.min(10, this.rawValue)));"
REMOVE_JS = "var m = Items._Item;\nif (m.count > m.min) m.removeInstance(this.parent.index);"
SAVED_JS = 'this.rawValue = "saved with " + Count.rawValue + " item(s)";'

EVENTS_TEMPLATE = f"""<template xmlns="http://www.xfa.org/schema/xfa-template/3.3/"><?formServer defaultPDFRenderFormat acrobat10.0dynamic?>
<subform name="form1" layout="tb" locale="en_US" restoreState="auto">
<pageSet>
   <pageArea name="Page1" id="Page1">
      <contentArea x="0.25in" y="0.25in" w="8in" h="10.5in"/>
      <medium stock="letter" short="8.5in" long="11in"/>
   </pageArea>
</pageSet>
<subform name="Customer" layout="tb" w="8in">
{sfield("Name", "Name", event("change", NAME_CHANGE_JS, js=True) + event("exit", NAME_EXIT_JS, js=True))}
{sfield("Greeting", "Greeting")}
{sfield("Code", "Code", value("text", ' maxChars="5"') + event("full", 'xfa.host.messageBox("Codes have five characters");', js=True))}
</subform>
<subform name="Items" layout="tb" w="8in">
<subform name="Item" layout="lr-tb" w="8in">
   <occur min="1" max="10" initial="1"/>{event("indexChange", "No.rawValue = this.index + 1;", js=True)}
{sfield("No", "No", value("integer"), ui=NUMERIC, w="20mm")}
{sfield("Description", "Item", w="60mm")}
{sfield("Qty", "Qty", value("integer"), ui=NUMERIC, w="25mm")}
{sfield("Price", "Price", value("decimal", ' fracDigits="2"'), ui=NUMERIC, w="30mm")}
{sfield("Amount", "Amount", value("decimal", ' fracDigits="2"') + calc(AMOUNT_FC), ui=NUMERIC, w="30mm")}
{button("Remove", "Remove", REMOVE_JS, w="20mm")}
</subform>
</subform>
{button("AddRow", "Add row", "Items._Item.addInstance(true);")}
{sfield("Rows", "Rows", value("integer") + event("exit", ROWS_EXIT_JS, js=True), ui=NUMERIC, w="50mm")}
{sfield("Count", "Rows now", value("integer") + calc("Items._Item.count"), ui=NUMERIC, w="50mm")}
{sfield("Total", "Total", value("decimal", ' fracDigits="2"') + calc("Sum(Items.Item[*].Amount)"), ui=NUMERIC, w="60mm")}
{sfield("Saved", "Saved", event("preSave", SAVED_JS, js=True, ref="$host"))}
<proto/>
</subform>
</template>"""

EVENTS_HYBRID_FIELDS = [
    # name, caption, template extra, x, y, w (buttons have no caption cell)
    ("Name", "Name", event("exit", 'Shout.rawValue = this.isNull ? null : this.rawValue.toUpperCase();', js=True), 10, 20, 120),
    ("Shout", "Shout", "", 10, 30, 120),
    ("Copy", "Copy", "", 10, 40, 120),
]


def events_hybrid_template():
    fields = [text_field(name, "%dmm" % x, "%dmm" % y, "%dmm" % w, caption, extra=extra) for name, caption, extra, x, y, w in EVENTS_HYBRID_FIELDS]
    fields.append(button("CopyName", "Copy name", "Copy.rawValue = Name.rawValue;", x="10mm", y="52mm"))
    fields.append(button("AddRow", "Add row", "_Row.addInstance();", x="45mm", y="52mm"))
    body = "\n".join(fields)
    return f"""<template xmlns="http://www.xfa.org/schema/xfa-template/3.3/"><?formServer defaultPDFRenderFormat acrobat10.0static?>
<subform name="form1" layout="tb" locale="en_US" restoreState="auto">
<pageSet>
   <pageArea name="Page1" id="Page1">
      <contentArea x="0.25in" y="0.25in" w="8in" h="10.5in"/>
      <medium stock="letter" short="8.5in" long="11in"/>
   </pageArea>
</pageSet>
<subform w="8in" h="10.5in" name="Page1">
{body}
<subform name="Row" x="10mm" y="64mm" w="120mm" h="8mm">
   <occur min="1" max="3" initial="1"/>
{text_field("A", "0mm", "0mm", "120mm", "Row")}
</subform>
</subform>
<proto/>
</subform>
</template>"""


PLEASE_WAIT = [
    "Please wait...",
    "",
    "If this message is not eventually replaced by the proper contents of the document, your PDF",
    "viewer may not be able to display this type of document.",
]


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
            data = data.encode("utf-8")
        return ("<< %s /Length %d >>\nstream\n" % (extra.strip(), len(data))).encode("latin-1") + data + b"\nendstream"

    def write(self, path, root, title):
        info = self.add("<< /Title %s /Producer (pdftools make_xfa_fixtures.py) >>" % pstr(title))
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
    return "(" + s.replace("\\", "\\\\").replace("(", "\\(").replace(")", "\\)") + ")"


MM = 72 / 25.4


def rect(x_mm, y_mm, w_mm, h_mm):
    """Designer coordinates (mm from the content area's top left, 0.25in
    margins on letter paper) to a PDF rectangle."""
    left = 18 + x_mm * MM
    top = 792 - 18 - y_mm * MM
    return [round(left, 2), round(top - h_mm * MM, 2), round(left + w_mm * MM, 2), round(top, 2)]


def hybrid():
    p = Pdf()
    cat = p.add()
    pages = p.add()
    page = p.add()
    helv = p.add("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding /Name /Helv >>")
    zadb = p.add("<< /Type /Font /Subtype /Type1 /BaseFont /ZapfDingbats /Name /ZaDb >>")
    annots = []

    def node(name, parent=None):
        n = p.add()
        return {"num": n, "name": name, "parent": parent, "kids": []}

    def finish(nd):
        d = "<< /T %s" % pstr(nd["name"])
        if nd["parent"]:
            d += " /Parent %d 0 R" % nd["parent"]["num"]
        d += " /Kids [%s] >>" % " ".join("%d 0 R" % k for k in nd["kids"])
        p.set(nd["num"], d)

    def widget(parent, name, r, ft, extra, ap):
        n = p.add()
        d = "<< /Type /Annot /Subtype /Widget /FT /%s /T %s /Parent %d 0 R /Rect [%s] /F 4 /P %d 0 R %s /AP %s >>" % (
            ft, pstr(name), parent["num"], " ".join(str(v) for v in r), page, extra, ap)
        p.set(n, d)
        parent["kids"].append(n)
        annots.append(n)
        return n

    def text_ap(r, value=""):
        w = r[2] - r[0]
        h = r[3] - r[1]
        body = "0.5 0.5 0.5 RG 0.5 0.5 %g %g re s\n/Tx BMC\n" % (w - 1, h - 1)
        if value:
            body += "q BT /Helv 10 Tf 0 g 2 %g Td %s Tj ET Q\n" % (h / 2 - 3.5, pstr(value))
        body += "EMC\n"
        s = p.add(p.stream(body, "/Type /XObject /Subtype /Form /BBox [0 0 %g %g] /Resources << /Font << /Helv %d 0 R >> >>" % (w, h, helv)))
        return "<< /N %d 0 R >>" % s

    def check_ap(r, on_name, round_=False):
        w = r[2] - r[0]
        h = r[3] - r[1]
        if round_:
            mark = "q 0 g %g %g m %g %g l %g %g l h f Q\n" % (w / 2 - 2, h / 2 - 2, w / 2 + 2, h / 2 - 2, w / 2, h / 2 + 2)
        else:
            mark = "q BT 0 g /ZaDb %g Tf %g %g Td (4) Tj ET Q\n" % (h * 0.8, w * 0.15, h * 0.2)
        frame = "0.5 0.5 0.5 RG 0.5 0.5 %g %g re s\n" % (w - 1, h - 1)
        res = "/Resources << /Font << /ZaDb %d 0 R >> >>" % zadb
        on = p.add(p.stream(frame + mark, "/Type /XObject /Subtype /Form /BBox [0 0 %g %g] %s" % (w, h, res)))
        off = p.add(p.stream(frame, "/Type /XObject /Subtype /Form /BBox [0 0 %g %g]" % (w, h)))
        return "<< /N << /%s %d 0 R /Off %d 0 R >> /D << /%s %d 0 R /Off %d 0 R >> >>" % (on_name, on, off, on_name, on, off)

    form1 = node("form1[0]")
    page1 = node("Page1[0]", form1)
    form1["kids"].append(page1["num"])
    tx = "/DA (/Helv 10 Tf 0 g) /Ff 0"

    labels = []

    def text(parent, name, x, y, w, caption, reserve=25, value=None, ff=0, tu=None):
        r = rect(x + reserve, y, w - reserve, 8)
        extra = "/DA (/Helv 10 Tf 0 g) /Ff %d" % ff
        if tu:
            extra += " /TU %s" % pstr(tu)
        if value is not None:
            extra += " /V %s" % pstr(value)
        widget(parent, name, r, "Tx", extra, text_ap(r, value or ""))
        labels.append((rect(x, y, reserve, 8), caption))

    text(page1, "Name[0]", 10, 20, 120, "Name", value="Jane Doe", tu="Full name")
    address = node("Address[0]", page1)
    page1["kids"].append(address["num"])
    text(address, "Street[0]", 10, 32, 120, "Street")
    unnamed = node("#subform[0]", address)
    address["kids"].append(unnamed["num"])
    text(unnamed, "City[0]", 10, 43, 80, "City")
    text(unnamed, "Zip[0]", 95, 43, 45, "ZIP", reserve=12)

    r = rect(10, 60, 4, 4)
    widget(page1, "Agree[0]", r, "Btn", "/DA (/ZaDb 0 Tf 0 g) /Ff 0 /V /Off /AS /Off /MK << /CA (4) >>", check_ap(r, "1"))
    labels.append((rect(16, 58, 50, 8), "I agree to the terms"))

    color = p.add()
    kids = []
    for i, (cap, val) in enumerate([("Red", "red"), ("Green", "green"), ("Blue", "blue")]):
        r = rect(11 + 35 * i, 72, 4, 4)
        k = p.add("<< /Type /Annot /Subtype /Widget /Parent %d 0 R /Rect [%s] /F 4 /P %d 0 R /AS /Off /MK << /CA (l) >> /AP %s >>" % (
            color, " ".join(str(v) for v in r), page, check_ap(r, val, round_=True)))
        kids.append(k)
        annots.append(k)
        labels.append((rect(17 + 35 * i, 70, 20, 8), cap))
    p.set(color, "<< /FT /Btn /T (Color[0]) /Parent %d 0 R /Ff 49152 /V /Off /DA (/ZaDb 0 Tf 0 g) /Kids [%s] >>" % (
        page1["num"], " ".join("%d 0 R" % k for k in kids)))
    page1["kids"].append(color)

    r = rect(35, 82, 65, 8)
    widget(page1, "Country[0]", r, "Ch", "/DA (/Helv 10 Tf 0 g) /Ff 131072 /Opt [[(KE) (Kenya)] [(UG) (Uganda)] [(TZ) (Tanzania)]]", text_ap(r))
    labels.append((rect(10, 82, 25, 8), "Country"))
    text(page1, "BirthDate[0]", 10, 94, 90, "Date of birth")
    text(page1, "Notes[0]", 10, 106, 120, "Office notes")
    text(page1, "Email[0]", 10, 118, 120, "Email")

    for nd in (form1, page1, address, unnamed):
        finish(nd)

    content = "BT /Helv 14 Tf 0 g %g %g Td (Membership application) Tj ET\n" % (rect(10, 5, 150, 10)[0], rect(10, 5, 150, 10)[1] + 8)
    for r, cap in labels:
        content += "BT /Helv 10 Tf 0 g %g %g Td %s Tj ET\n" % (r[0], r[1] + 8, pstr(cap))
    contents = p.add(p.stream(content))
    p.set(page, "<< /Type /Page /Parent %d 0 R /MediaBox [0 0 612 792] /Resources << /Font << /Helv %d 0 R >> >> /Contents %d 0 R /Annots [%s] >>" % (
        pages, helv, contents, " ".join("%d 0 R" % a for a in annots)))
    p.set(pages, "<< /Type /Pages /Kids [%d 0 R] /Count 1 >>" % page)

    packets = [("preamble", PREAMBLE), ("config", CONFIG), ("template", HYBRID_TEMPLATE), ("datasets", HYBRID_DATASETS), ("postamble", POSTAMBLE)]
    xfa = " ".join("%s %d 0 R" % (pstr(name), p.add(p.stream(body))) for name, body in packets)
    af = p.add("<< /Fields [%d 0 R] /DR << /Font << /Helv %d 0 R /ZaDb %d 0 R >> >> /DA (/Helv 0 Tf 0 g) /XFA [%s] >>" % (form1["num"], helv, zadb, xfa))
    p.set(cat, "<< /Type /Catalog /Pages %d 0 R /AcroForm %d 0 R >>" % (pages, af))
    p.write(os.path.join(OUT, "hybrid.pdf"), cat, "Hybrid XFA form")


def dynamic():
    p = Pdf()
    cat = p.add()
    pages = p.add()
    page = p.add()
    helv = p.add("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>")
    content = "BT /F1 12 Tf 0 g 1 0 0 1 36 740 Tm 14 TL\n" + "".join("%s Tj T*\n" % pstr(line) for line in PLEASE_WAIT) + "ET\n"
    contents = p.add(p.stream(content))
    p.set(page, "<< /Type /Page /Parent %d 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 %d 0 R >> >> /Contents %d 0 R >>" % (pages, helv, contents))
    p.set(pages, "<< /Type /Pages /Kids [%d 0 R] /Count 1 >>" % page)
    xdp = '<?xml version="1.0" encoding="UTF-8"?>\n' + PREAMBLE + "\n" + CONFIG + "\n" + DYNAMIC_TEMPLATE + "\n" + POSTAMBLE + "\n"
    xfa = p.add(p.stream(xdp))
    af = p.add("<< /Fields [] /XFA %d 0 R >>" % xfa)
    p.set(cat, "<< /Type /Catalog /Pages %d 0 R /AcroForm %d 0 R /NeedsRendering true >>" % (pages, af))
    p.write(os.path.join(OUT, "dynamic.pdf"), cat, "Dynamic XFA form")


def scripted():
    p = Pdf()
    cat = p.add()
    pages = p.add()
    page = p.add()
    helv = p.add("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>")
    content = "BT /F1 12 Tf 0 g 1 0 0 1 36 740 Tm 14 TL\n" + "".join("%s Tj T*\n" % pstr(line) for line in PLEASE_WAIT) + "ET\n"
    contents = p.add(p.stream(content))
    p.set(page, "<< /Type /Page /Parent %d 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 %d 0 R >> >> /Contents %d 0 R >>" % (pages, helv, contents))
    p.set(pages, "<< /Type /Pages /Kids [%d 0 R] /Count 1 >>" % page)
    xdp = '<?xml version="1.0" encoding="UTF-8"?>\n' + PREAMBLE + "\n" + CONFIG + "\n" + SCRIPTED_TEMPLATE + "\n" + POSTAMBLE + "\n"
    xfa = p.add(p.stream(xdp))
    af = p.add("<< /Fields [] /XFA %d 0 R >>" % xfa)
    p.set(cat, "<< /Type /Catalog /Pages %d 0 R /AcroForm %d 0 R /NeedsRendering true >>" % (pages, af))
    p.write(os.path.join(OUT, "scripted.pdf"), cat, "Scripted XFA form")


def scripted_hybrid():
    p = Pdf()
    cat = p.add()
    pages = p.add()
    page = p.add()
    helv = p.add("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding /Name /Helv >>")
    form1 = p.add()
    page1 = p.add()
    kids = []
    content = ""
    for name, caption, _extra, x, y, w in SCRIPTED_HYBRID_FIELDS:
        reserve = 25
        r = rect(x + reserve, y, w - reserve, 8)
        fw = r[2] - r[0]
        fh = r[3] - r[1]
        ap = p.add(p.stream("0.5 0.5 0.5 RG 0.5 0.5 %g %g re s\n/Tx BMC\nEMC\n" % (fw - 1, fh - 1),
                            "/Type /XObject /Subtype /Form /BBox [0 0 %g %g] /Resources << /Font << /Helv %d 0 R >> >>" % (fw, fh, helv)))
        k = p.add("<< /Type /Annot /Subtype /Widget /FT /Tx /T %s /Parent %d 0 R /Rect [%s] /F 4 /P %d 0 R /DA (/Helv 10 Tf 0 g) /Ff 0 /AP << /N %d 0 R >> >>" % (
            pstr(name + "[0]"), page1, " ".join(str(v) for v in r), page, ap))
        kids.append(k)
        lr = rect(x, y, reserve, 8)
        content += "BT /Helv 10 Tf 0 g %g %g Td %s Tj ET\n" % (lr[0], lr[1] + 8, pstr(caption))
    p.set(form1, "<< /T (form1[0]) /Kids [%d 0 R] >>" % page1)
    p.set(page1, "<< /T (Page1[0]) /Parent %d 0 R /Kids [%s] >>" % (form1, " ".join("%d 0 R" % k for k in kids)))
    contents = p.add(p.stream(content))
    p.set(page, "<< /Type /Page /Parent %d 0 R /MediaBox [0 0 612 792] /Resources << /Font << /Helv %d 0 R >> >> /Contents %d 0 R /Annots [%s] >>" % (
        pages, helv, contents, " ".join("%d 0 R" % k for k in kids)))
    p.set(pages, "<< /Type /Pages /Kids [%d 0 R] /Count 1 >>" % page)
    packets = [("preamble", PREAMBLE), ("config", CONFIG), ("template", scripted_hybrid_template()), ("datasets", SCRIPTED_HYBRID_DATASETS), ("postamble", POSTAMBLE)]
    xfa = " ".join("%s %d 0 R" % (pstr(name), p.add(p.stream(body))) for name, body in packets)
    af = p.add("<< /Fields [%d 0 R] /DR << /Font << /Helv %d 0 R >> >> /DA (/Helv 0 Tf 0 g) /XFA [%s] >>" % (form1, helv, xfa))
    p.set(cat, "<< /Type /Catalog /Pages %d 0 R /AcroForm %d 0 R >>" % (pages, af))
    p.write(os.path.join(OUT, "scripted-hybrid.pdf"), cat, "Scripted hybrid XFA form")


def events():
    p = Pdf()
    cat = p.add()
    pages = p.add()
    page = p.add()
    helv = p.add("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>")
    content = "BT /F1 12 Tf 0 g 1 0 0 1 36 740 Tm 14 TL\n" + "".join("%s Tj T*\n" % pstr(line) for line in PLEASE_WAIT) + "ET\n"
    contents = p.add(p.stream(content))
    p.set(page, "<< /Type /Page /Parent %d 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 %d 0 R >> >> /Contents %d 0 R >>" % (pages, helv, contents))
    p.set(pages, "<< /Type /Pages /Kids [%d 0 R] /Count 1 >>" % page)
    xdp = '<?xml version="1.0" encoding="UTF-8"?>\n' + PREAMBLE + "\n" + CONFIG + "\n" + EVENTS_TEMPLATE + "\n" + POSTAMBLE + "\n"
    xfa = p.add(p.stream(xdp))
    af = p.add("<< /Fields [] /XFA %d 0 R >>" % xfa)
    p.set(cat, "<< /Type /Catalog /Pages %d 0 R /AcroForm %d 0 R /NeedsRendering true >>" % (pages, af))
    p.write(os.path.join(OUT, "events.pdf"), cat, "XFA form with events")


REMERGE_JS = """Rows._Row.addInstance(true);
xfa.form.remerge();
Merged.rawValue = "merged again with " + Rows._Row.count + " row(s)";"""

ACTIONS_TEMPLATE = f"""<template xmlns="http://www.xfa.org/schema/xfa-template/3.3/"><?formServer defaultPDFRenderFormat acrobat10.0dynamic?>
<subform name="form1" layout="tb" locale="en_US" restoreState="auto">{event("docClose", 'xfa.host.messageBox("Goodbye");', js=True, ref="$host")}
<pageSet>
   <pageArea name="Page1" id="Page1">
      <contentArea x="0.25in" y="0.25in" w="8in" h="10.5in"/>
      <medium stock="letter" short="8.5in" long="11in"/>
   </pageArea>
</pageSet>
{sfield("Name", "Name")}
{sfield("Printed", "Printed", event("prePrint", 'this.rawValue = "printing";', js=True, ref="$host") + event("postPrint", 'this.rawValue = "printed";', js=True, ref="$host"))}
{sfield("Signed", "Signed", event("preSign", 'this.rawValue = "signing";', js=True, ref="$host") + event("postSign", 'this.rawValue = "signed";', js=True, ref="$host"))}
{sfield("Submitted", "Submitted", event("preSubmit", 'this.rawValue = "submitting " + Name.rawValue;', js=True, ref="$form") + event("postSubmit", 'this.rawValue += ", done";', js=True, ref="$form"))}
<field name="Send" w="30mm" h="8mm">
   <ui>
      {BUTTON_UI}
   </ui>
   <bind match="none"/>
   <caption reserve="30mm" placement="inline">
      <para hAlign="center" vAlign="middle"/>
      <value>
         <text>Send</text>
      </value>
   </caption>
   <event activity="click" name="event__click">
      <submit format="xml" target="https://forms.example.com/submit" textEncoding="UTF-8"/>
   </event>
</field>
{button("Print", "Print", 'xfa.host.print(1, "0", String(xfa.host.numPages - 1), 0, 1, 0, 0, 0);')}
{button("Export", "Export data", 'xfa.host.exportData("", 0);')}
{button("Import", "Import data", "xfa.host.importData();")}
<subform name="Rows" layout="tb" w="8in">
<subform name="Row" layout="tb" w="8in">
   <occur min="1" max="-1" initial="1"/>
{sfield("A", "A")}
</subform>
</subform>
{button("Remerge", "Merge again", REMERGE_JS)}
{sfield("Merged", "Merged")}
<proto/>
</subform>
</template>"""


def xfa_only_pdf(filename, template, title, datasets=""):
    """An XFA-only PDF: the Please wait page and one XDP stream."""
    p = Pdf()
    cat = p.add()
    pages = p.add()
    page = p.add()
    helv = p.add("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>")
    content = "BT /F1 12 Tf 0 g 1 0 0 1 36 740 Tm 14 TL\n" + "".join("%s Tj T*\n" % pstr(line) for line in PLEASE_WAIT) + "ET\n"
    contents = p.add(p.stream(content))
    p.set(page, "<< /Type /Page /Parent %d 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 %d 0 R >> >> /Contents %d 0 R >>" % (pages, helv, contents))
    p.set(pages, "<< /Type /Pages /Kids [%d 0 R] /Count 1 >>" % page)
    xdp = '<?xml version="1.0" encoding="UTF-8"?>\n' + PREAMBLE + "\n" + CONFIG + "\n" + template + "\n" + (datasets + "\n" if datasets else "") + POSTAMBLE + "\n"
    xfa = p.add(p.stream(xdp))
    af = p.add("<< /Fields [] /XFA %d 0 R >>" % xfa)
    p.set(cat, "<< /Type /Catalog /Pages %d 0 R /AcroForm %d 0 R /NeedsRendering true >>" % (pages, af))
    p.write(os.path.join(OUT, filename), cat, title)


def actions():
    xfa_only_pdf("actions.pdf", ACTIONS_TEMPLATE, "XFA form with actions")


CHANGE_JS = """Name.caption.value.text.value = "Full name";
Name.fillColor = "255,255,200";
Extra.presence = "hidden";
Locked.access = "readOnly";
Choice.addItem("Three");
Note.rawValue = "kept in the form state";"""
SEEN_JS = """this.rawValue = Extra.presence + ", " + Locked.access + ", " + Choice.length + " choices, " + (Note.isNull ? "no note" : Note.rawValue);"""
CHOICE_UI = '<choiceList><border><edge stroke="lowered"/></border><margin/></choiceList>'
CHOICE_ITEMS = """
   <items>
      <text>One</text>
      <text>Two</text>
   </items>"""

STATE_TEMPLATE = f"""<template xmlns="http://www.xfa.org/schema/xfa-template/3.3/"><?formServer defaultPDFRenderFormat acrobat10.0dynamic?>
<subform name="form1" layout="tb" locale="en_US" restoreState="auto">
<pageSet>
   <pageArea name="Page1" id="Page1">
      <contentArea x="0.25in" y="0.25in" w="8in" h="10.5in"/>
      <medium stock="letter" short="8.5in" long="11in"/>
   </pageArea>
</pageSet>
{sfield("Name", "Name")}
{sfield("Extra", "Extra")}
{sfield("Locked", "Locked")}
{sfield("Choice", "Choice", CHOICE_ITEMS, ui=CHOICE_UI)}
{sfield("Note", "Note", chr(10) + '   <bind match="none"/>')}
{button("Change", "Change", CHANGE_JS)}
{sfield("Seen", "Seen", event("initialize", SEEN_JS, js=True))}
<proto/>
</subform>
</template>"""


def state():
    xfa_only_pdf("state.pdf", STATE_TEMPLATE, "XFA form that keeps its state")


# merge.pdf: mergeMode="matchTemplate" (XFA 3.3 p.200). Two subforms bind
# $.section[*] (each gets both sections, where consumeData would give the
# second none); two unnamed subforms each have a Name field, which share
# the one Name value.
# datadesc.pdf: a data description: phone is placed in the order (the
# template has it in customer), new elements take its order and
# namespace, customer requires custid, note is null as xsi:nil and memo
# is left out when null.
# datadom.pdf: a Build button whose click changes the data DOM: createNode
# and nodes.append, insert and remove, loadXML, saveXML, resolveNodes,
# clone and setAttribute.
PAGESET = """<pageSet>
   <pageArea name="Page1" id="Page1">
      <contentArea x="0.25in" y="0.25in" w="8in" h="10.5in"/>
      <medium stock="letter" short="8.5in" long="11in"/>
   </pageArea>
</pageSet>"""


def plain(name):
    return '<field name="%s" w="80mm" h="9mm"><ui><textEdit/></ui></field>' % name


MERGE_TEMPLATE = f"""<template xmlns="http://www.xfa.org/schema/xfa-template/3.3/"><?formServer defaultPDFRenderFormat acrobat10.0dynamic?>
<subform name="root" layout="tb" locale="en_US" mergeMode="matchTemplate">
{PAGESET}
<subform name="section" layout="tb"><occur min="0" max="-1"/><bind match="dataRef" ref="$.section[*]"/>{plain("item")}</subform>
<subform name="section" layout="tb"><occur min="0" max="-1"/><bind match="dataRef" ref="$.section[*]"/>{plain("item")}</subform>
<subform layout="tb">{plain("Name")}</subform>
<subform layout="tb">{plain("Name")}</subform>
</subform>
</template>"""

MERGE_DATASETS = """<xfa:datasets xmlns:xfa="http://www.xfa.org/schema/xfa-data/1.0/"><xfa:data><root><section><item>item1</item></section><section><item>item2</item></section><Name>Ann</Name></root></xfa:data></xfa:datasets>"""

DATADESC_TEMPLATE = f"""<template xmlns="http://www.xfa.org/schema/xfa-template/3.3/"><?formServer defaultPDFRenderFormat acrobat10.0dynamic?>
<subform name="order" layout="tb" locale="en_US">
{PAGESET}
{plain("orderid")}
<subform name="customer" layout="tb">{plain("lastname")}{plain("phone")}{plain("email")}</subform>
{plain("note")}{plain("memo")}
</subform>
</template>"""

DATADESC_DATASETS = """<xfa:datasets xmlns:xfa="http://www.xfa.org/schema/xfa-data/1.0/">
<dd:dataDescription xmlns:dd="http://ns.adobe.com/data-description/" name="order">
<order>
 <orderid/>
 <phone/>
 <customer dd:reqAttrs="custid"><lastname/><email xmlns="urn:mail"/></customer>
 <note dd:nullType="xsi"/>
 <memo dd:nullType="exclude"/>
</order>
</dd:dataDescription>
<xfa:data><order><customer><lastname>Coyote</lastname></customer></order></xfa:data>
</xfa:datasets>"""

DATADOM_BUILD = """var root = xfa.datasets.data.form1;
var g = xfa.datasets.createNode("dataGroup", "Extra");
var v = xfa.datasets.createNode("dataValue", "Note");
v.value = "made";
g.nodes.append(v);
root.nodes.append(g);
var first = xfa.datasets.createNode("dataValue", "First");
first.value = "1";
root.nodes.insert(first, root.nodes.item(0));
root.loadXML("<Batch><X>x1</X><X>x2</X></Batch>", false, false);
root.nodes.remove(root.resolveNode("Drop"));
var c = g.clone(true);
c.name = "Copy";
c.setAttribute("7", "id");
root.nodes.append(c);
Count.rawValue = root.resolveNodes("Batch.X[*]").length + " " + root.nodes.length;
Saved.rawValue = g.saveXML();"""

DATADOM_TEMPLATE = f"""<template xmlns="http://www.xfa.org/schema/xfa-template/3.3/"><?formServer defaultPDFRenderFormat acrobat10.0dynamic?>
<subform name="form1" layout="tb" locale="en_US">
{PAGESET}
{plain("A")}
<field name="Build" w="30mm" h="9mm"><ui><button/></ui><caption><value><text>Build</text></value></caption>{event("click", DATADOM_BUILD, js=True)}</field>
{plain("Count")}{plain("Saved")}
</subform>
</template>"""

DATADOM_DATASETS = """<xfa:datasets xmlns:xfa="http://www.xfa.org/schema/xfa-data/1.0/"><xfa:data><form1><A>a</A><Drop>gone</Drop></form1></xfa:data></xfa:datasets>"""


def merge():
    xfa_only_pdf("merge.pdf", MERGE_TEMPLATE, "XFA form merged with matchTemplate", MERGE_DATASETS)


def datadesc():
    xfa_only_pdf("datadesc.pdf", DATADESC_TEMPLATE, "XFA form with a data description", DATADESC_DATASETS)


def datadom():
    xfa_only_pdf("datadom.pdf", DATADOM_TEMPLATE, "XFA form whose script changes the data DOM", DATADOM_DATASETS)


PROTOTYPES_TEMPLATE = f"""<template xmlns="http://www.xfa.org/schema/xfa-template/3.3/"><?formServer defaultPDFRenderFormat acrobat10.0dynamic?>
<subform name="form1" layout="tb" locale="en_US" restoreState="auto">
<pageSet>
   <pageArea name="Page1" id="Page1">
      <contentArea x="0.25in" y="0.25in" w="8in" h="10.5in"/>
      <medium stock="letter" short="8.5in" long="11in"/>
   </pageArea>
</pageSet>
<proto>
   <field id="TextBase" w="120mm" h="8mm">
      <ui>
         <textEdit><border><edge stroke="lowered"/></border><margin/></textEdit>
      </ui>
      <font typeface="Helvetica" size="10pt"/>
      <margin topInset="1mm" bottomInset="1mm" leftInset="1mm" rightInset="1mm"/>
      <para vAlign="middle"/>
      <caption reserve="25mm">
         <para vAlign="middle"/>
         <value>
            <text>Text</text>
         </value>
      </caption>
   </field>
   <subform name="Address" id="AddressProto" layout="tb" w="8in">
      <field name="Street" usehref="#TextBase"><caption><value><text>Street</text></value></caption></field>
      <field name="City" usehref="#TextBase"><caption><value><text>City</text></value></caption></field>
   </subform>
   <font id="Big" typeface="Helvetica" size="14pt" weight="bold"/>
   <field id="Money" use="#TextBase">
      <ui>
         <numericEdit><border><edge stroke="lowered"/></border><margin/></numericEdit>
      </ui>
      <value><decimal fracDigits="2"/></value>
   </field>
</proto>
<field name="Name" usehref="#TextBase"><caption><value><text>Name</text></value></caption></field>
<field name="Email" use="#TextBase"><caption><value><text>Email</text></value></caption></field>
<subform name="Home" use="$template.form1.#proto.Address"/>
<subform name="Work" usehref=".#som($template.form1.#proto.Address)"/>
<field name="Total" usehref="#Money">
   <font use="#Big"/>
   <caption><value><text>Total</text></value></caption>
   <calculate><script contentType="application/x-javascript">12.5 * 2</script></calculate>
</field>
<subform name="Customer" layout="tb" w="8in">
   <field name="Id" usehref="#TextBase"><bind match="dataRef" ref="$.id"/><caption><value><text>Customer</text></value></caption></field>
   <field name="Level" usehref="#TextBase"><bind match="global"/><caption><value><text>Level</text></value></caption></field>
</subform>
</subform>
</template>"""

PROTOTYPES_DATASETS = """<xfa:datasets xmlns:xfa="http://www.xfa.org/schema/xfa-data/1.0/">
<xfa:data>
<form1><Name>Ann</Name><Customer id="C-42" Level="gold"/></form1>
</xfa:data>
</xfa:datasets>"""


def prototypes():
    xfa_only_pdf("prototypes.pdf", PROTOTYPES_TEMPLATE, "XFA form built from prototypes", PROTOTYPES_DATASETS)


# hybrid-actions.pdf: a static form whose widgets have actions too
# (ISO 32000-1 12.7.8 gives a hybrid form's events to its XFA form). Name
# has an XFA enter script and a widget focus action, which does not run;
# Other has only a widget focus action, which does; a document-level
# script fills Doc.
HYBRID_ACTIONS_FIELDS = [
    ("Name", "Name", event("enter", 'Log.rawValue = "xfa enter Name";', js=True), 10, 20, 120),
    ("Other", "Other", "", 10, 30, 120),
    ("Log", "Log", "", 10, 40, 120),
    ("Doc", "Doc", "", 10, 50, 120),
]


def hybrid_actions_template():
    body = "\n".join(text_field(name, "%dmm" % x, "%dmm" % y, "%dmm" % w, caption, extra=extra) for name, caption, extra, x, y, w in HYBRID_ACTIONS_FIELDS)
    return f"""<template xmlns="http://www.xfa.org/schema/xfa-template/3.3/"><?formServer defaultPDFRenderFormat acrobat10.0static?>
<subform name="form1" layout="tb" locale="en_US">
<pageSet>
   <pageArea name="Page1" id="Page1">
      <contentArea x="0.25in" y="0.25in" w="8in" h="10.5in"/>
      <medium stock="letter" short="8.5in" long="11in"/>
   </pageArea>
</pageSet>
<subform w="8in" h="10.5in" name="Page1">
{body}
</subform>
<proto/>
</subform>
</template>"""


def hybrid_actions():
    p = Pdf()
    cat = p.add()
    pages = p.add()
    page = p.add()
    helv = p.add("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding /Name /Helv >>")
    form1 = p.add()
    page1 = p.add()
    kids = []
    content = ""
    log = "this.getField(\"form1[0].Page1[0].Log[0]\").value = \"acro focus %s\";"
    for name, caption, _extra, x, y, w in HYBRID_ACTIONS_FIELDS:
        r = rect(x + 25, y, w - 25, 8)
        fw, fh = r[2] - r[0], r[3] - r[1]
        ap = p.add(p.stream("0.5 0.5 0.5 RG 0.5 0.5 %g %g re s\n/Tx BMC\nEMC\n" % (fw - 1, fh - 1), "/Type /XObject /Subtype /Form /BBox [0 0 %g %g] /Resources << /Font << /Helv %d 0 R >> >>" % (fw, fh, helv)))
        aa = ""
        if name in ("Name", "Other"):
            aa = " /AA << /Fo << /S /JavaScript /JS %s >> >>" % pstr(log % name)
        kids.append(p.add("<< /Type /Annot /Subtype /Widget /FT /Tx /T %s /Parent %d 0 R /Rect [%s] /F 4 /P %d 0 R /DA (/Helv 10 Tf 0 g) /Ff 0 /AP << /N %d 0 R >>%s >>" % (
            pstr(name + "[0]"), page1, " ".join(str(v) for v in r), page, ap, aa)))
        lr = rect(x, y, 25, 8)
        content += "BT /Helv 10 Tf 0 g %g %g Td %s Tj ET\n" % (lr[0], lr[1] + 8, pstr(caption))
    p.set(form1, "<< /T (form1[0]) /Kids [%d 0 R] >>" % page1)
    p.set(page1, "<< /T (Page1[0]) /Parent %d 0 R /Kids [%s] >>" % (form1, " ".join("%d 0 R" % k for k in kids)))
    contents = p.add(p.stream(content))
    p.set(page, "<< /Type /Page /Parent %d 0 R /MediaBox [0 0 612 792] /Resources << /Font << /Helv %d 0 R >> >> /Contents %d 0 R /Annots [%s] >>" % (
        pages, helv, contents, " ".join("%d 0 R" % k for k in kids)))
    p.set(pages, "<< /Type /Pages /Kids [%d 0 R] /Count 1 >>" % page)
    packets = [("preamble", PREAMBLE), ("config", CONFIG), ("template", hybrid_actions_template()), ("postamble", POSTAMBLE)]
    xfa = " ".join("%s %d 0 R" % (pstr(name), p.add(p.stream(body))) for name, body in packets)
    af = p.add("<< /Fields [%d 0 R] /DR << /Font << /Helv %d 0 R >> >> /DA (/Helv 0 Tf 0 g) /XFA [%s] >>" % (form1, helv, xfa))
    doc_js = p.add("<< /S /JavaScript /JS %s >>" % pstr("this.getField(\"form1[0].Page1[0].Doc[0]\").value = \"doc js\";"))
    names = p.add("<< /JavaScript << /Names [(init) %d 0 R] >> >>" % doc_js)
    p.set(cat, "<< /Type /Catalog /Pages %d 0 R /AcroForm %d 0 R /Names %d 0 R >>" % (pages, af, names))
    p.write(os.path.join(OUT, "hybrid-actions.pdf"), cat, "Hybrid XFA form with widget actions")


FRAGMENTS_TEMPLATE = """<template xmlns="http://www.xfa.org/schema/xfa-template/3.3/">
<subform name="form1" layout="tb" locale="en_US">
<pageSet>
   <pageArea name="Page1" id="Page1">
      <contentArea x="0.25in" y="0.25in" w="8in" h="10.5in"/>
      <medium stock="letter" short="8.5in" long="11in"/>
   </pageArea>
</pageSet>
<field name="Name" usehref="fragments/lib.xdp#TextBase"><caption><value><text>Name</text></value></caption></field>
<subform name="Home" usehref="fragments/lib.xdp#som($template.#subform.Address)"/>
<subform name="Extra" layout="tb" w="8in" usehref="fragments/missing.xdp#ExtraId">
   <field name="Note" w="120mm" h="8mm">
      <ui>
         <textEdit><border><edge stroke="lowered"/></border><margin/></textEdit>
      </ui>
      <caption reserve="25mm"><value><text>Note</text></value></caption>
   </field>
</subform>
</subform>
</template>"""

FRAGMENTS_DATASETS = """<xfa:datasets xmlns:xfa="http://www.xfa.org/schema/xfa-data/1.0/">
<xfa:data>
<form1><Name>Ann</Name><Home><Street>1 Main Street</Street><Contact><Phone>555-0100</Phone></Contact></Home></form1>
</xfa:data>
</xfa:datasets>"""

FRAGMENT_LIBRARY = """<?xml version="1.0" encoding="UTF-8"?>
<xdp:xdp xmlns:xdp="http://ns.adobe.com/xdp/">
<template xmlns="http://www.xfa.org/schema/xfa-template/3.3/">
<subform name="Library" layout="tb">
<proto>
   <field id="TextBase" w="120mm" h="8mm">
      <ui>
         <textEdit><border><edge stroke="lowered"/></border><margin/></textEdit>
      </ui>
      <font typeface="Helvetica" size="10pt"/>
      <margin topInset="1mm" bottomInset="1mm" leftInset="1mm" rightInset="1mm"/>
      <para vAlign="middle"/>
      <caption reserve="25mm">
         <para vAlign="middle"/>
         <value>
            <text>Text</text>
         </value>
      </caption>
   </field>
</proto>
<subform name="Address" layout="tb" w="8in">
   <field name="Street" usehref="#TextBase"><caption><value><text>Street</text></value></caption></field>
   <field name="City" usehref="#TextBase"><caption><value><text>City</text></value></caption></field>
   <subform name="Contact" usehref="parts/contact.xdp#ContactId"/>
</subform>
</subform>
</template>
</xdp:xdp>
"""

FRAGMENT_CONTACT = """<?xml version="1.0" encoding="UTF-8"?>
<template xmlns="http://www.xfa.org/schema/xfa-template/3.3/">
<subform name="Parts" layout="tb">
<subform id="ContactId" layout="tb" w="8in">
   <field name="Phone" usehref="../lib.xdp#TextBase"><caption><value><text>Phone</text></value></caption></field>
   <field name="Email" usehref="../lib.xdp#TextBase"><caption><value><text>Email</text></value></caption></field>
</subform>
</subform>
</template>
"""


def fragments():
    xfa_only_pdf("fragments.pdf", FRAGMENTS_TEMPLATE, "XFA form built from fragment files", FRAGMENTS_DATASETS)
    for name, text in (("fragments/lib.xdp", FRAGMENT_LIBRARY), ("fragments/parts/contact.xdp", FRAGMENT_CONTACT)):
        path = os.path.join(OUT, name)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w", encoding="utf-8", newline="\n") as f:
            f.write(text)
        print("wrote", path, len(text.encode("utf-8")), "bytes")


def events_hybrid():
    p = Pdf()
    cat = p.add()
    pages = p.add()
    page = p.add()
    helv = p.add("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding /Name /Helv >>")
    form1 = p.add()
    page1 = p.add()
    row = p.add()
    kids = []
    annots = []
    content = ""

    def appearance(r, body):
        fw = r[2] - r[0]
        fh = r[3] - r[1]
        return p.add(p.stream(body % (fw - 1, fh - 1), "/Type /XObject /Subtype /Form /BBox [0 0 %g %g] /Resources << /Font << /Helv %d 0 R >> >>" % (fw, fh, helv)))

    def text_widget(parent, name, r):
        ap = appearance(r, "0.5 0.5 0.5 RG 0.5 0.5 %g %g re s\n/Tx BMC\nEMC\n")
        k = p.add("<< /Type /Annot /Subtype /Widget /FT /Tx /T %s /Parent %d 0 R /Rect [%s] /F 4 /P %d 0 R /DA (/Helv 10 Tf 0 g) /Ff 0 /AP << /N %d 0 R >> >>" % (
            pstr(name), parent, " ".join(str(v) for v in r), page, ap))
        annots.append(k)
        return k

    for name, caption, _extra, x, y, w in EVENTS_HYBRID_FIELDS:
        reserve = 25
        kids.append(text_widget(page1, name + "[0]", rect(x + reserve, y, w - reserve, 8)))
        lr = rect(x, y, reserve, 8)
        content += "BT /Helv 10 Tf 0 g %g %g Td %s Tj ET\n" % (lr[0], lr[1] + 8, pstr(caption))
    for name, caption, x in (("CopyName", "Copy name", 10), ("AddRow", "Add row", 45)):
        r = rect(x, 52, 30, 8)
        ap = appearance(r, "0.83 0.82 0.78 rg 0.5 0.5 %g %g re f\n")
        k = p.add("<< /Type /Annot /Subtype /Widget /FT /Btn /T %s /Parent %d 0 R /Rect [%s] /F 4 /P %d 0 R /Ff 65536 /DA (/Helv 10 Tf 0 g) /MK << /CA %s >> /AP << /N %d 0 R >> >>" % (
            pstr(name + "[0]"), page1, " ".join(str(v) for v in r), page, pstr(caption), ap))
        kids.append(k)
        annots.append(k)
        content += "BT /Helv 10 Tf 0 g %g %g Td %s Tj ET\n" % (r[0] + 6, r[1] + 7, pstr(caption))
    row_a = text_widget(row, "A[0]", rect(35, 64, 95, 8))
    lr = rect(10, 64, 25, 8)
    content += "BT /Helv 10 Tf 0 g %g %g Td (Row) Tj ET\n" % (lr[0], lr[1] + 8)
    kids.append(row)
    p.set(row, "<< /T (Row[0]) /Parent %d 0 R /Kids [%d 0 R] >>" % (page1, row_a))
    p.set(form1, "<< /T (form1[0]) /Kids [%d 0 R] >>" % page1)
    p.set(page1, "<< /T (Page1[0]) /Parent %d 0 R /Kids [%s] >>" % (form1, " ".join("%d 0 R" % k for k in kids)))
    contents = p.add(p.stream(content))
    p.set(page, "<< /Type /Page /Parent %d 0 R /MediaBox [0 0 612 792] /Resources << /Font << /Helv %d 0 R >> >> /Contents %d 0 R /Annots [%s] >>" % (
        pages, helv, contents, " ".join("%d 0 R" % k for k in annots)))
    p.set(pages, "<< /Type /Pages /Kids [%d 0 R] /Count 1 >>" % page)
    packets = [("preamble", PREAMBLE), ("config", CONFIG), ("template", events_hybrid_template()), ("datasets", SCRIPTED_HYBRID_DATASETS), ("postamble", POSTAMBLE)]
    xfa = " ".join("%s %d 0 R" % (pstr(name), p.add(p.stream(body))) for name, body in packets)
    af = p.add("<< /Fields [%d 0 R] /DR << /Font << /Helv %d 0 R >> >> /DA (/Helv 0 Tf 0 g) /XFA [%s] >>" % (form1, helv, xfa))
    p.set(cat, "<< /Type /Catalog /Pages %d 0 R /AcroForm %d 0 R >>" % (pages, af))
    p.write(os.path.join(OUT, "events-hybrid.pdf"), cat, "Hybrid XFA form with events")


# Layout fixtures: XFA-only forms for the layout engine (pdftools render,
# flatten, xfa layout), compared with PDF.js by scripts/xfa_layout.mjs.
# PDF.js measures text without the font as one em per character, so
# everything whose size would come from its text has a fixed size here.
#
# layout-flow.pdf: two page areas, "First" (occur max 1, two content
# areas side by side, a header draw and a rule) and "Rest" (one content
# area, a footer). Intro is positioned (anchorType topLeft, middleCenter,
# bottomRight); Grid is lr-tb (five cells, two per line); Mirror is
# rl-tb; List repeats Entry 20 times, running over both columns of the
# first page onto a "Rest" page; Notes breaks to a new "Rest" page and
# has a hidden field (no space) and an invisible one (space, not drawn).
#
# layout-table.pdf: what PDF.js 6.5 lays out otherwise (a -1 column is
# "-1px" wide to it, and it gives minH, minW and maxH no effect outside
# positioned subforms; xfa_layout.mjs gets it past its failure on table
# rows and text): a table with columnWidths (one -1), a header row of
# draws, three Row instances, and a total row whose first cell spans two
# columns; draws and subforms grown to their text, minH, minW and maxW.
# The unit tests have every box of it worked out by hand; layout-rows.pdf
# is a table PDF.js lays out as XFA 3.3 has it.
#
# layout-draws.pdf: one page of draws (text, rectangle with round corners
# and a fill, line, arc, PNG image, rich text, a border with two colours)
# and fields with their data: captions left, top, right and bottom, a
# multi-line value, check boxes on and off, a radio group, a choice list,
# a password and a button.


def lfield(name, w, h, caption=None, reserve="0.8in", placement="left", x=None, y=None, extra="", ui=None, attrs=""):
    """A field of a fixed size, its caption given room by its reserve."""
    pos = (' x="%s" y="%s"' % (x, y)) if x is not None else ""
    ui = ui or '<textEdit><border><edge stroke="lowered"/></border><margin/></textEdit>'
    cap = ""
    if caption is not None:
        cap = ('<caption placement="%s" reserve="%s"><para vAlign="middle"/><value><text>%s</text></value></caption>'
               % (placement, reserve, caption))
    return ('<field name="%s" w="%s" h="%s"%s%s><ui>%s</ui><font typeface="Helvetica" size="9pt"/>'
            '<margin topInset="0.5mm" bottomInset="0.5mm" leftInset="0.5mm" rightInset="0.5mm"/>'
            '<para vAlign="middle"/>%s%s</field>' % (name, w, h, pos, attrs, ui, cap, extra))


def ldraw(name, w, h, value, x=None, y=None, extra="", attrs=""):
    pos = (' x="%s" y="%s"' % (x, y)) if x is not None else ""
    return '<draw name="%s" w="%s" h="%s"%s%s>%s<value>%s</value></draw>' % (name, w, h, pos, attrs, extra, value)


def ltext(s):
    return "<text>%s</text>" % s


LHELV = '<font typeface="Helvetica" size="9pt"/>'

LAYOUT_FLOW_TEMPLATE = (
    '<template xmlns="http://www.xfa.org/schema/xfa-template/3.3/"><?formServer defaultPDFRenderFormat acrobat10.0dynamic?>\n'
    '<subform name="form1" layout="tb" locale="en_US">\n'
    '<pageSet>\n'
    '<pageArea name="First" id="First"><occur max="1"/><medium stock="letter" short="8.5in" long="11in"/>\n'
    + ldraw("Header", "7.5in", "0.4in", ltext("Layout fixture: flows, tables and pages"), x="0.5in", y="0.3in",
            extra='<font typeface="Helvetica" size="14pt" weight="bold"/>') + "\n"
    + ldraw("Rule", "7.5in", "0in", '<line><edge thickness="1pt"/></line>', x="0.5in", y="0.8in") + "\n"
    + '<contentArea name="Left" x="0.5in" y="1in" w="3.5in" h="4.5in"/>\n'
    '<contentArea name="Right" x="4.5in" y="1in" w="3.5in" h="4.5in"/>\n'
    '</pageArea>\n'
    '<pageArea name="Rest" id="Rest"><medium stock="letter" short="8.5in" long="11in"/>\n'
    '<contentArea name="Body" x="0.5in" y="0.5in" w="7.5in" h="9.5in"/>\n'
    + ldraw("Footer", "7.5in", "0.3in", ltext("Continued"), x="0.5in", y="10.4in", extra=LHELV + '<para hAlign="center"/>') + "\n"
    + '</pageArea>\n'
    '</pageSet>\n'
    # PDF.js sizes a positioned subform by where its children would be
    # without their anchorType: here that stays within its h.
    '<subform name="Intro" w="3.5in" h="1.5in"><border><edge thickness="0.5pt"/></border>\n'
    + lfield("TopLeft", "1.2in", "0.3in", x="0.1in", y="0.1in")
    + lfield("Centre", "1.2in", "0.3in", x="1.75in", y="0.6in", attrs=' anchorType="middleCenter"')
    + lfield("BottomRight", "1.2in", "0.3in", x="3.4in", y="1.1in", attrs=' anchorType="bottomRight"')
    + '</subform>\n'
    '<subform name="Grid" layout="lr-tb" w="3.5in">'
    + "".join(lfield("Cell", "1.6in", "0.3in", "Cell %d" % i, reserve="0.5in") for i in range(1, 6))
    + '</subform>\n'
    '<subform name="Mirror" layout="rl-tb" w="3.5in">'
    + "".join(lfield("Cell", "1.1in", "0.3in") for _ in range(3))
    + '</subform>\n'
    '<subform name="List" layout="tb">'
    '<subform name="Entry" layout="lr-tb" w="3.5in"><occur min="1" max="-1" initial="18"/>'
    + lfield("Item", "2.5in", "0.4in", "Item", reserve="0.5in") + lfield("Qty", "1in", "0.4in", "Qty", reserve="0.4in")
    + '</subform>'
    '</subform>\n'
    '<subform name="Notes" layout="tb"><breakBefore targetType="pageArea" target="Rest" startNew="1"/>\n'
    + ldraw("Note", "7.5in", "0.5in", ltext("Notes start a new page."), extra=LHELV)
    + lfield("Hidden", "2in", "0.3in", "Hidden", attrs=' presence="hidden"')
    + lfield("Invisible", "2in", "0.3in", "Invisible", attrs=' presence="invisible"')
    + lfield("Last", "2in", "0.3in", "Last")
    + '</subform>\n'
    '</subform>\n'
    '</template>'
)


LAYOUT_TABLE_TEMPLATE = (
    '<template xmlns="http://www.xfa.org/schema/xfa-template/3.3/"><?formServer defaultPDFRenderFormat acrobat10.0dynamic?>\n'
    '<subform name="form1" layout="tb" locale="en_US">\n'
    '<pageSet><pageArea name="Page1" id="Page1"><medium stock="letter" short="8.5in" long="11in"/>'
    '<contentArea x="0.5in" y="0.5in" w="7.5in" h="10in"/></pageArea></pageSet>\n'
    '<subform name="Table" layout="table" columnWidths="1in 3in -1">\n'
    '<subform name="Head" layout="row">'
    + "".join(ldraw("H", "1in", "0.25in", ltext(t), extra=LHELV + '<border><edge/></border>') for t in ("Code", "Description", "Amount"))
    + '</subform>\n'
    '<subform name="Row" layout="row"><occur min="1" max="-1" initial="3"/>'
    + lfield("Code", "1in", "0.3in") + lfield("Description", "1in", "0.3in") + lfield("Amount", "1.25in", "0.3in")
    + '</subform>\n'
    '<subform name="Total" layout="row">'
    + ldraw("Label", "1in", "0.4in", ltext("Total"), extra=LHELV + '<para hAlign="right" vAlign="middle"/>', attrs=' colSpan="2"')
    + lfield("Sum", "1in", "0.3in")
    + '</subform>\n'
    '</subform>\n'
    '<draw name="Wrapped" w="2in">' + LHELV + '<value><text>A draw without a height grows to hold its text, '
    'which wraps to its width.</text></value></draw>\n'
    '<draw name="Tall" w="2in" minH="0.5in">' + LHELV + '<value><text>Short</text></value></draw>\n'
    '<subform name="Narrow" layout="tb" minW="3in"><border><edge/></border>' + lfield("A", "1in", "0.3in") + '</subform>\n'
    '<subform name="Capped" layout="lr-tb" w="4in" maxH="0.5in"><border><edge/></border>'
    + "".join(lfield("B", "1.5in", "0.3in") for _ in range(4)) + '</subform>\n'
    '</subform>\n'
    '</template>'
)


def tiny_png():
    """A 4 x 4 checker board: red and blue squares, red at the top left."""
    import struct
    import zlib
    rows = b""
    for y in range(4):
        rows += b"\x00"
        for x in range(4):
            rows += b"\xff\x00\x00" if (x // 2 + y // 2) % 2 == 0 else b"\x00\x00\xff"

    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data) & 0xFFFFFFFF)
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", 4, 4, 8, 2, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(rows, 9)) + chunk(b"IEND", b""))


def lcheck(size="4mm", shape="square"):
    return ('<checkButton size="%s" shape="%s"><border><edge stroke="lowered"/><fill/></border></checkButton>' % (size, shape))


def layout_draws_template():
    import base64
    png = base64.b64encode(tiny_png()).decode("ascii")
    radios = "".join(
        '<field w="1in" h="0.3in"><ui>%s</ui>%s<caption placement="right" reserve="0.7in"><para vAlign="middle"/>'
        '<value><text>%s</text></value></caption><items><text>%s</text></items></field>' % (lcheck("4mm", "round"), LHELV, label, v)
        for label, v in (("Small", "s"), ("Medium", "m"), ("Large", "l")))
    return (
        '<template xmlns="http://www.xfa.org/schema/xfa-template/3.3/"><?formServer defaultPDFRenderFormat acrobat10.0dynamic?>\n'
        '<subform name="form1" locale="en_US">\n'
        '<pageSet><pageArea name="Page1" id="Page1"><medium stock="letter" short="8.5in" long="11in"/>'
        '<contentArea x="0.5in" y="0.5in" w="7.5in" h="10in"/></pageArea></pageSet>\n'
        + ldraw("Title", "7.5in", "0.5in", ltext("Draws and fields"), x="0in", y="0in",
                extra='<font typeface="Times New Roman" size="18pt" weight="bold"/><para hAlign="center" vAlign="middle"/>') + "\n"
        + ldraw("Box", "2in", "1in", '<rectangle><edge thickness="2pt"><color value="0,0,255"/></edge>'
                '<corner join="round" radius="0.15in"/><fill><color value="255,255,0"/></fill></rectangle>', x="0in", y="0.6in") + "\n"
        + ldraw("Diagonal", "1in", "1in", '<line slope="/"><edge thickness="2pt"><color value="255,0,0"/></edge></line>',
                x="2.2in", y="0.6in") + "\n"
        + ldraw("Circle", "1in", "1in", '<arc circular="1"><edge thickness="2pt"><color value="0,128,0"/></edge>'
                '<fill><color value="200,255,200"/></fill></arc>', x="3.4in", y="0.6in") + "\n"
        + ldraw("Logo", "1in", "1in", '<image contentType="image/png">%s</image>' % png, x="4.6in", y="0.6in") + "\n"
        + ldraw("Rich", "3.5in", "0.8in", '<exData contentType="text/html"><body xmlns="http://www.w3.org/1999/xhtml">'
                '<p>First <b>bold</b> paragraph.</p><p>Second paragraph.</p></body></exData>', x="0in", y="1.8in",
                extra='<font typeface="Helvetica" size="10pt"/>') + "\n"
        + ldraw("Framed", "3.5in", "0.8in", ltext("Right aligned"), x="3.7in", y="1.8in",
                extra='<border><edge thickness="1pt"><color value="255,0,0"/></edge><edge thickness="1pt"><color value="0,0,255"/></edge>'
                '<fill><color value="230,230,230"/></fill></border><margin topInset="2mm" rightInset="2mm"/>'
                '<para hAlign="right"/><font typeface="Courier" size="10pt" posture="italic"/>') + "\n"
        + lfield("Name", "3.5in", "0.3in", "Name", x="0in", y="2.8in") + "\n"
        + lfield("Town", "3.5in", "0.5in", "Town", reserve="0.2in", placement="top", x="3.7in", y="2.8in") + "\n"
        + lfield("Code", "3.5in", "0.3in", "Code", placement="right", x="0in", y="3.4in") + "\n"
        + lfield("Notes", "3.5in", "0.9in", "Notes", reserve="0.2in", placement="bottom", x="3.7in", y="3.4in",
                 ui='<textEdit multiLine="1"><border><edge stroke="lowered"/></border><margin/></textEdit>') + "\n"
        + lfield("Agree", "2in", "0.3in", "I agree", reserve="1.5in", placement="right", x="0in", y="4in", ui=lcheck(),
                 extra="<items><integer>1</integer><integer>0</integer></items>") + "\n"
        + lfield("Refuse", "2in", "0.3in", "I refuse", reserve="1.5in", placement="right", x="0in", y="4.4in", ui=lcheck(),
                 extra="<items><integer>1</integer><integer>0</integer></items>") + "\n"
        + '<exclGroup name="Size" layout="lr-tb" x="0in" y="4.8in" w="3.5in">' + radios + "</exclGroup>\n"
        + lfield("Country", "3.5in", "0.3in", "Country", x="3.7in", y="4.4in", ui='<choiceList><border><edge stroke="lowered"/></border></choiceList>',
                 extra="<items><text>Kenya</text><text>Tanzania</text><text>Uganda</text></items>") + "\n"
        + lfield("Secret", "3.5in", "0.3in", "Password", x="3.7in", y="4.8in",
                 ui='<passwordEdit><border><edge stroke="lowered"/></border></passwordEdit>') + "\n"
        + '<field name="Go" x="0in" y="5.3in" w="1.2in" h="0.35in"><ui>' + BUTTON_UI + '</ui>' + LHELV
        + '<border hand="right"><edge stroke="raised"/><fill><color value="212,208,200"/></fill></border><bind match="none"/>'
        '<caption reserve="1.2in" placement="inline"><para hAlign="center" vAlign="middle"/><value><text>Go</text></value></caption></field>\n'
        '</subform>\n'
        '</template>'
    )


LAYOUT_DRAWS_DATASETS = (
    '<xfa:datasets xmlns:xfa="http://www.xfa.org/schema/xfa-data/1.0/"><xfa:data><form1>'
    '<Name>Ada Lovelace</Name><Town>Nairobi</Town><Code>KE-01</Code>'
    '<Notes>The notes run over more than one line of this multi-line field.</Notes>'
    '<Agree>1</Agree><Refuse>0</Refuse><Size>m</Size><Country>Kenya</Country><Secret>hunter2</Secret>'
    '</form1></xfa:data></xfa:datasets>'
)


def xfa_only(name, title, packets):
    """An XFA-only PDF: the "Please wait" page and one XDP stream."""
    p = Pdf()
    cat = p.add()
    pages = p.add()
    page = p.add()
    helv = p.add("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>")
    content = "BT /F1 12 Tf 0 g 1 0 0 1 36 740 Tm 14 TL\n" + "".join("%s Tj T*\n" % pstr(line) for line in PLEASE_WAIT) + "ET\n"
    contents = p.add(p.stream(content))
    p.set(page, "<< /Type /Page /Parent %d 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 %d 0 R >> >> /Contents %d 0 R >>" % (pages, helv, contents))
    p.set(pages, "<< /Type /Pages /Kids [%d 0 R] /Count 1 >>" % page)
    xdp = '<?xml version="1.0" encoding="UTF-8"?>\n' + PREAMBLE + "\n" + CONFIG + "\n" + "\n".join(packets) + "\n" + POSTAMBLE + "\n"
    xfa = p.add(p.stream(xdp))
    af = p.add("<< /Fields [] /XFA %d 0 R >>" % xfa)
    p.set(cat, "<< /Type /Catalog /Pages %d 0 R /AcroForm %d 0 R /NeedsRendering true >>" % (pages, af))
    p.write(os.path.join(OUT, name), cat, title)


def layout_flow():
    xfa_only("layout-flow.pdf", "XFA layout: flows, tables and pages", [LAYOUT_FLOW_TEMPLATE])


def layout_table():
    xfa_only("layout-table.pdf", "XFA layout: tables and growth", [LAYOUT_TABLE_TEMPLATE])


def layout_draws():
    xfa_only("layout-draws.pdf", "XFA layout: draws and fields", [layout_draws_template(), LAYOUT_DRAWS_DATASETS])



# layout-text.pdf: text as XFA draws it. Typefaces (the PDF's own font
# for Arial, held in the AcroForm /DR as a TrueType program; the bundled
# substitutes for the others, Symbol and ZapfDingbats included), Unicode
# beyond WinAnsi, the nine hAlign/vAlign combinations, justify and
# justifyAll, radix alignment, font properties (underline, double and
# by word, line-through, overline, baselineShift, letterSpacing,
# horizontal and vertical scale, pair kerning), tab stops, rich text
# (paragraph margins, indent, line height, alignment, spans with family,
# size, weight, style, colour, decorations, super- and subscript, tabs, a
# field reference), comb fields and an unsigned signature field.
#
# layout-barcodes.pdf: a barcode field of each type drawn, with its value.
#
# layout-fills.pdf: linear, radial, pattern and stipple fills, and images
# by href (a data: URI, an image the PDF holds under /XFAImages, a file
# next to the PDF) and inline GIF, BMP and TIFF images.

def tdraw(name, w, h, text, x, y, font='<font typeface="Helvetica" size="10pt"/>', para="", extra=""):
    hh = (' h="%s"' % h) if h else ""
    return ('<draw name="%s" x="%s" y="%s" w="%s"%s>%s%s%s<value><text>%s</text></value></draw>'
            % (name, x, y, w, hh, font, para, extra, text))


BOX = '<border><edge thickness="0.5pt"><color value="160,160,160"/></edge></border>'

LOREM = ("The quick brown fox jumps over the lazy dog while the five boxing wizards "
         "jump quickly and a sphinx of black quartz judges my vow.")


def layout_text_template():
    t = []
    t.append(tdraw("Title", "7.5in", "0.4in", "Text, fonts and rich text", "0in", "0in",
                   font='<font typeface="Times New Roman" size="16pt" weight="bold"/>', para='<para hAlign="center"/>'))
    faces = [
        ("Helv", '<font typeface="Helvetica" size="11pt"/>', "Helvetica AVATAR"),
        ("TimesBI", '<font typeface="Times New Roman" size="11pt" weight="bold" posture="italic"/>', "Times bold italic"),
        ("CourierI", '<font typeface="Courier New" size="11pt" posture="italic"/>', "Courier New italic"),
        ("Arial", '<font typeface="Arial" size="11pt"/>', "Arial from the PDF"),
        ("Myriad", '<font typeface="Myriad Pro" size="11pt" weight="bold"/>', "Myriad Pro bold"),
        ("Sym", '<font typeface="Symbol" size="11pt"/>', "abgdp &#x2211;&#x221E;"),
        ("Zapf", '<font typeface="ZapfDingbats" size="11pt"/>', "&#x2714;&#x2718;&#x2605;&#x260E;"),
        ("Uni", '<font typeface="Helvetica" size="11pt"/>', "&#x0395;&#x03BB;&#x03BB;&#x03B7;&#x03BD;&#x03B9;&#x03BA;&#x03AC; "
         "&#x041A;&#x0438;&#x0440;&#x0438;&#x043B;&#x043B;&#x0438;&#x0446;&#x0430; &#x20AC;&#x2030; &#x2014; &#x4E2D;"),
    ]
    for i, (name, font, text) in enumerate(faces):
        t.append(tdraw(name, "1.8in", None, text, "%.2fin" % (1.9 * (i % 4)), "%.2fin" % (0.5 + 0.35 * (i // 4)), font=font))
    # The nine alignments.
    for i, v in enumerate(("top", "middle", "bottom")):
        for j, h in enumerate(("left", "center", "right")):
            t.append(tdraw("Al%s%s" % (v[0], h[0]), "1.2in", "0.55in", "%s %s" % (v, h), "%.2fin" % (1.25 * j), "%.2fin" % (1.3 + 0.6 * i),
                           para='<para hAlign="%s" vAlign="%s"/>' % (h, v), extra=BOX))
    t.append(tdraw("Justify", "3.6in", None, LOREM, "3.9in", "1.3in", para='<para hAlign="justify"/>', extra=BOX))
    t.append(tdraw("JustifyAll", "3.6in", None, "Spread all of these lines, the last as well.", "3.9in", "2.05in",
                   para='<para hAlign="justifyAll"/>', extra=BOX))
    for k, v in enumerate(("12.5", "1234.75", "7")):
        t.append('<field name="Amount%d" x="3.9in" y="%.2fin" w="1.6in" h="0.22in"><ui><numericEdit><border><edge/></border></numericEdit></ui>'
                 '<font typeface="Helvetica" size="10pt"/><para hAlign="radix" radixOffset="0.4in"/><value><decimal>%s</decimal></value></field>'
                 % (k, 2.45 + 0.24 * k, v))
    props = [
        ("Under", 'underline="1"', "Underlined text"),
        ("Double", 'underline="2"', "Double underline"),
        ("Words", 'underline="1" underlinePeriod="word"', "Words only underlined"),
        ("Strike", 'lineThrough="1"', "Struck through"),
        ("Over", 'overline="1"', "Overlined text"),
        ("Shift", 'baselineShift="4pt"', "Raised by 4pt"),
        ("Spaced", 'letterSpacing="2pt"', "Letter spacing"),
        ("Wide", 'fontHorizontalScale="150"', "Wide 150%"),
        ("Tall", 'fontVerticalScale="150"', "Tall 150%"),
        ("Kerned", 'kerningMode="pair"', "AVATAR WAVE To"),
    ]
    for i, (name, attrs, text) in enumerate(props):
        t.append(tdraw(name, "1.8in", "0.3in", text, "%.2fin" % (1.9 * (i % 4)), "%.2fin" % (3.3 + 0.32 * (i // 4)),
                       font='<font typeface="Helvetica" size="11pt" %s/>' % attrs))
    t.append(tdraw("Tabs", "7.5in", "0.3in", "Left\tCentre\tRight\t12.75", "0in", "4.35in",
                   para='<para tabStops="left 0.5in center 2.5in right 4.5in decimal 6in"/>', extra=BOX))
    rich = ('<exData contentType="text/html"><body xmlns="http://www.w3.org/1999/xhtml" '
            'xmlns:xfa="http://www.xfa.org/schema/xfa-data/1.0/" xfa:APIVersion="Acroform:2.7.0.0" xfa:spec="2.1">'
            '<p style="margin-top:2pt;margin-bottom:4pt;text-align:center;font-size:12pt">'
            'Dear <span xfa:embed="Name" xfa:embedType="som" xfa:embedMode="formatted"/>, this is <b>bold</b>, '
            '<i>italic</i>, <span style="color:#c00000">red</span> and '
            '<span style="font-family:\'Times New Roman\';font-size:14pt">Times 14pt</span>.</p>'
            '<p style="margin-left:0.3in;text-indent:-0.2in;line-height:15pt;text-align:justify">'
            + LOREM + ' <span style="text-decoration:underline">Underlined</span>, '
            '<span style="text-decoration:line-through">struck</span>, E = mc<sup>2</sup> and H<sub>2</sub>O.</p>'
            '<p style="tab-stops:right 3in;text-align:left">Total<span style="xfa-tab-count:1"/>42.00</p>'
            '<p style="text-align:right;letter-spacing:1pt"><span style="font-weight:bold">Right</span> aligned last paragraph</p>'
            '</body></exData>')
    t.append('<draw name="Rich" x="0in" y="4.75in" w="4.4in" h="1.9in"><font typeface="Helvetica" size="10pt"/>'
             + BOX + '<margin topInset="1mm" leftInset="1mm" rightInset="1mm" bottomInset="1mm"/><value>' + rich + '</value></draw>')
    t.append('<field name="Name" x="4.6in" y="4.75in" w="2.9in" h="0.3in"><ui><textEdit><border><edge/></border></textEdit></ui>'
             '<font typeface="Helvetica" size="10pt"/><para vAlign="middle"/><caption reserve="0.6in"><para vAlign="middle"/>'
             '<value><text>Name</text></value></caption></field>')
    t.append('<field name="Memo" x="4.6in" y="5.15in" w="2.9in" h="0.6in"><ui><textEdit multiLine="1" allowRichText="1">'
             '<border><edge/></border></textEdit></ui><font typeface="Helvetica" size="10pt"/><value><exData contentType="text/html">'
             '<body xmlns="http://www.w3.org/1999/xhtml"><p>A rich <b>default</b> value in <span style="color:#0000ff">blue</span>.</p></body>'
             '</exData></value></field>')
    t.append('<field name="Code" x="0in" y="6.8in" w="2.4in" h="0.35in"><ui><textEdit><border><edge/></border><comb numberOfCells="8"/></textEdit></ui>'
             '<font typeface="Courier New" size="14pt"/><para hAlign="left" vAlign="middle"/></field>')
    t.append('<field name="Pin" x="2.6in" y="6.8in" w="1.5in" h="0.35in"><ui><textEdit><border><edge thickness="1pt"><color value="0,0,160"/></edge></border>'
             '<comb/></textEdit></ui><font typeface="Helvetica" size="12pt"/><para hAlign="right" vAlign="middle"/>'
             '<value><text maxChars="6"/></value></field>')
    t.append('<field name="Signature" x="4.3in" y="6.8in" w="3.2in" h="0.6in"><ui><signature><border><edge stroke="lowered"/></border></signature></ui>'
             '<font typeface="Helvetica" size="9pt"/><caption reserve="0.8in"><para vAlign="middle"/><value><text>Sign here</text></value></caption></field>')
    return ('<template xmlns="http://www.xfa.org/schema/xfa-template/3.3/"><?formServer defaultPDFRenderFormat acrobat10.0dynamic?>\n'
            '<subform name="form1" locale="en_US">\n'
            '<pageSet><pageArea name="Page1" id="Page1"><medium stock="letter" short="8.5in" long="11in"/>'
            '<contentArea x="0.5in" y="0.5in" w="7.5in" h="10in"/></pageArea></pageSet>\n'
            + "\n".join(t) + '\n</subform>\n</template>')


LAYOUT_TEXT_DATASETS = (
    '<xfa:datasets xmlns:xfa="http://www.xfa.org/schema/xfa-data/1.0/"><xfa:data><form1>'
    '<Name>Ada Lovelace</Name><Code>KE123</Code><Pin>4711</Pin>'
    '</form1></xfa:data></xfa:datasets>'
)

BARCODES = [
    ("code128", "PDFTOOLS-128"), ("code128A", "ABC123"), ("code128B", "Hello 128"), ("code128C", "12345678"),
    ("code3Of9", "CODE39"), ("code3Of9extended", "Code39ext"), ("codabar", "40156"), ("code2Of5Interleaved", "1234567890"),
    ("ean8", "9638507"), ("ean13", "590123412345"), ("upcA", "03600029145"), ("upcE", "0425261"),
    ("QRCode", "https://example.org/pdftools"), ("dataMatrix", "pdftools data matrix"), ("pdf417", "PDF417 test 1234567890"),
    ("aztec", "Aztec pdftools"), ("ean13add5", "978020137962+51995"), ("postUSIMB", "01234567094987654321"),
]


def layout_barcodes_template():
    t = []
    for i, (kind, _) in enumerate(BARCODES):
        square = kind in ("QRCode", "dataMatrix", "aztec")
        extra = ' startChar="A" endChar="B"' if kind == "codabar" else ""
        w, h = ("1.4in", "1.4in") if square else ("2.3in", "1.1in")
        if kind == "pdf417":
            w, h = "3in", "1.1in"
        if kind.startswith("post"):
            h = "0.5in"
        x = "%.2fin" % (2.5 * (i % 3))
        y = "%.2fin" % (0.4 + 1.6 * (i // 3))
        t.append('<field name="B%d" x="%s" y="%s" w="%s" h="%s"><ui><barcode type="%s"%s/></ui>'
                 '<font typeface="Courier New" size="8pt"/><caption placement="top" reserve="0.2in"><font typeface="Helvetica" size="8pt"/>'
                 '<value><text>%s</text></value></caption></field>' % (i, x, y, w, h, kind, extra, kind))
    return ('<template xmlns="http://www.xfa.org/schema/xfa-template/3.3/"><?formServer defaultPDFRenderFormat acrobat10.0dynamic?>\n'
            '<subform name="form1" locale="en_US">\n'
            '<pageSet><pageArea name="Page1" id="Page1"><medium stock="letter" short="8.5in" long="11in"/>'
            '<contentArea x="0.5in" y="0.5in" w="7.5in" h="10in"/></pageArea></pageSet>\n'
            + tdraw("Title", "7.5in", "0.3in", "Barcodes", "0in", "0in", font='<font typeface="Helvetica" size="14pt" weight="bold"/>')
            + "\n" + "\n".join(t) + '\n</subform>\n</template>')


def layout_barcodes_datasets():
    return ('<xfa:datasets xmlns:xfa="http://www.xfa.org/schema/xfa-data/1.0/"><xfa:data><form1>'
            + "".join("<B%d>%s</B%d>" % (i, v, i) for i, (_, v) in enumerate(BARCODES))
            + '</form1></xfa:data></xfa:datasets>')


# layout-barcodes2.pdf: stacked symbols, DataBar Expanded, MaxiCode (one
# UPS carrier message made by a script, as its control characters cannot
# be in XML) and a linear symbol with a moduleHeight.
UPS_SCRIPT = ('<calculate><script contentType="application/x-javascript">'
              '"[)&gt;\\u001e01\\u001d96152382802\\u001d840\\u001d001\\u001d1Z12345678\\u001dUPSN\\u001e\\u0004"'
              '</script></calculate>')
BARCODES2 = [
    # caption, kind, value, x, y, w, h, barcode attributes, field children
    ("code49", "code49", "CODE 49 pdftools", 0, 0.4, 2.3, 1.1, "", ""),
    ("rss14Stacked", "rss14Stacked", "0950110153000", 2.5, 0.4, 2.3, 1.1, "", ""),
    ("rss14StackedOmni", "rss14StackedOmni", "0950110153000", 5.0, 0.4, 2.3, 1.1, "", ""),
    ("rss14Expanded", "rss14Expanded", "(01)98898765432106(3202)012345(15)991231", 0, 2.0, 4.8, 0.9, "", ""),
    ("codabar, moduleHeight 0.4in", "codabar", "40156", 5.0, 2.0, 2.3, 1.1, ' startChar="A" endChar="B" moduleHeight="0.4in"', ""),
    ("maxicode", "maxicode", "MaxiCode pdftools 0123456789", 0, 3.6, 1.4, 1.4, "", ""),
    ("upsMaxicode standard", "upsMaxicode", "UPS standard symbol", 2.5, 3.6, 1.4, 1.4, ' upsMode="standardSymbol"', ""),
    ("upsMaxicode usCarrier", "upsMaxicode", "", 5.0, 3.6, 1.4, 1.4, "", UPS_SCRIPT),
]


def layout_barcodes2_template():
    t = []
    for i, (label, kind, _, x, y, w, h, attrs, children) in enumerate(BARCODES2):
        t.append('<field name="B%d" x="%.2fin" y="%.2fin" w="%.2fin" h="%.2fin"><ui><barcode type="%s"%s/></ui>'
                 '<font typeface="Courier New" size="8pt"/><caption placement="top" reserve="0.2in"><font typeface="Helvetica" size="8pt"/>'
                 '<value><text>%s</text></value></caption>%s</field>' % (i, x, y, w, h, kind, attrs, label, children))
    return ('<template xmlns="http://www.xfa.org/schema/xfa-template/3.3/"><?formServer defaultPDFRenderFormat acrobat10.0dynamic?>\n'
            '<subform name="form1" locale="en_US">\n'
            '<pageSet><pageArea name="Page1" id="Page1"><medium stock="letter" short="8.5in" long="11in"/>'
            '<contentArea x="0.5in" y="0.5in" w="7.5in" h="10in"/></pageArea></pageSet>\n'
            + tdraw("Title", "7.5in", "0.3in", "Barcodes 2", "0in", "0in", font='<font typeface="Helvetica" size="14pt" weight="bold"/>')
            + "\n" + "\n".join(t) + '\n</subform>\n</template>')


def layout_barcodes2_datasets():
    return ('<xfa:datasets xmlns:xfa="http://www.xfa.org/schema/xfa-data/1.0/"><xfa:data><form1>'
            + "".join("<B%d>%s</B%d>" % (i, b[2], i) for i, b in enumerate(BARCODES2) if b[2])
            + '</form1></xfa:data></xfa:datasets>')


def tiny_bmp():
    """A 2 x 2 24-bit BMP: green, white / white, green (bottom-up rows)."""
    import struct
    rows = b""
    for y in range(2):
        row = b""
        for x in range(2):
            row += b"\x00\xc0\x00" if (x + y) % 2 == 0 else b"\xff\xff\xff"
        rows += row + b"\x00\x00"
    header = struct.pack("<IiiHHIIiiII", 40, 2, 2, 1, 24, 0, len(rows), 2835, 2835, 0, 0)
    return b"BM" + struct.pack("<IHHI", 14 + len(header) + len(rows), 0, 0, 14 + len(header)) + header + rows


def tiny_gif():
    """A 2 x 2 GIF: orange, white / white, orange (LZW, 2-bit codes)."""
    # Clear=4, end=5. Every pixel goes out as its own code; the table the
    # decoder builds reaches 8 entries before the last pixel, which with
    # the end code is written 4 bits wide.
    codes = [(4, 3), (0, 3), (1, 3), (1, 3), (0, 4), (5, 4)]
    bits = 0
    n = 0
    out = bytearray()
    for c, width in codes:
        bits |= c << n
        n += width
        while n >= 8:
            out.append(bits & 0xFF)
            bits >>= 8
            n -= 8
    if n:
        out.append(bits & 0xFF)
    return (b"GIF89a" + b"\x02\x00\x02\x00" + b"\x80\x00\x00" + b"\xff\x80\x00" + b"\xff\xff\xff"
            + b"," + b"\x00\x00\x00\x00\x02\x00\x02\x00\x00" + b"\x02" + bytes([len(out)]) + bytes(out) + b"\x00;")


def tiny_tiff():
    """A 2 x 2 uncompressed RGB TIFF: purple, white / white, purple."""
    import struct
    data = b"\x80\x00\x80\xff\xff\xff\xff\xff\xff\x80\x00\x80"
    entries = [(256, 3, 1, 2), (257, 3, 1, 2), (258, 3, 1, 8), (259, 3, 1, 1), (262, 3, 1, 2),
               (273, 4, 1, 8), (277, 3, 1, 3), (278, 3, 1, 2), (279, 4, 1, len(data))]
    # BitsPerSample with 3 values needs an offset; 8 for each sample is the
    # default reading of a single value by most readers, so give all three.
    ifd_off = 8 + len(data)
    bps_off = ifd_off + 2 + 12 * len(entries) + 4
    out = b"II*\x00" + struct.pack("<I", ifd_off) + data
    ifd = struct.pack("<H", len(entries))
    for tag, typ, count, val in entries:
        if tag == 258:
            ifd += struct.pack("<HHII", tag, typ, 3, bps_off)
        elif typ == 3:
            ifd += struct.pack("<HHIHH", tag, typ, count, val, 0)
        else:
            ifd += struct.pack("<HHII", tag, typ, count, val)
    ifd += struct.pack("<I", 0)
    return out + ifd + struct.pack("<HHH", 8, 8, 8)


def layout_fills_template():
    import base64
    png = base64.b64encode(tiny_png()).decode("ascii")
    t = [tdraw("Title", "7.5in", "0.3in", "Fills and images", "0in", "0in", font='<font typeface="Helvetica" size="14pt" weight="bold"/>')]
    fills = [
        ("LinRight", '<linear type="toRight"><color value="0,0,255"/></linear>'),
        ("LinLeft", '<linear type="toLeft"><color value="0,0,255"/></linear>'),
        ("LinTop", '<linear type="toTop"><color value="0,160,0"/></linear>'),
        ("LinBottom", '<linear type="toBottom"><color value="0,160,0"/></linear>'),
        ("RadEdge", '<radial type="toEdge"><color value="200,0,0"/></radial>'),
        ("RadCenter", '<radial type="toCenter"><color value="200,0,0"/></radial>'),
        ("Cross", '<pattern type="crossHatch"><color value="0,0,0"/></pattern>'),
        ("CrossDiag", '<pattern type="crossDiagonal"><color value="0,0,128"/></pattern>'),
        ("DiagLeft", '<pattern type="diagonalLeft"><color value="128,0,0"/></pattern>'),
        ("DiagRight", '<pattern type="diagonalRight"><color value="0,128,0"/></pattern>'),
        ("Horizontal", '<pattern type="horizontal"><color value="0,0,0"/></pattern>'),
        ("Vertical", '<pattern type="vertical"><color value="0,0,0"/></pattern>'),
        ("Stipple", '<stipple rate="30"><color value="0,0,0"/></stipple>'),
    ]
    for i, (name, f) in enumerate(fills):
        t.append(ldraw(name, "1.7in", "0.9in", '<rectangle><edge thickness="1pt"/><fill><color value="255,255,255"/>%s</fill></rectangle>' % f,
                       x="%.2fin" % (1.9 * (i % 4)), y="%.2fin" % (0.4 + 1.0 * (i // 4))))
    t.append(ldraw("Oval", "1.7in", "0.9in", '<arc><edge thickness="1pt"/><fill><color value="255,255,0"/>'
                   '<radial type="toEdge"><color value="255,128,0"/></radial></fill></arc>', x="1.9in", y="3.4in"))
    images = [
        ("DataUri", '<image contentType="image/png" href="data:image/png;base64,%s"/>' % png),
        ("Named", '<image contentType="image/png" href="checker.png"/>'),
        ("File", '<image contentType="image/png" href="layout-fills-image.png"/>'),
        ("Gif", '<image contentType="image/gif">%s</image>' % base64.b64encode(tiny_gif()).decode("ascii")),
        ("Bmp", '<image contentType="image/bmp">%s</image>' % base64.b64encode(tiny_bmp()).decode("ascii")),
        ("Tiff", '<image contentType="image/tiff">%s</image>' % base64.b64encode(tiny_tiff()).decode("ascii")),
        ("Remote", '<image contentType="image/png" href="http://example.org/never-fetched.png"/>'),
    ]
    for i, (name, img) in enumerate(images):
        t.append(ldraw(name, "1in", "1in", img, x="%.2fin" % (1.05 * i), y="4.6in", extra=BOX))
    return ('<template xmlns="http://www.xfa.org/schema/xfa-template/3.3/"><?formServer defaultPDFRenderFormat acrobat10.0dynamic?>\n'
            '<subform name="form1" locale="en_US">\n'
            '<pageSet><pageArea name="Page1" id="Page1"><medium stock="letter" short="8.5in" long="11in"/>'
            '<contentArea x="0.5in" y="0.5in" w="7.5in" h="10in"/></pageArea></pageSet>\n'
            + "\n".join(t) + '\n</subform>\n</template>')


def solid_png(r, g, b):
    """A 3 x 3 PNG of one colour."""
    import struct
    import zlib
    rows = b"".join(b"\x00" + bytes([r, g, b]) * 3 for _ in range(3))

    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data) & 0xFFFFFFFF)
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", 3, 3, 8, 2, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(rows, 9)) + chunk(b"IEND", b""))


def xfa_only_extra(name, title, packets, fonts=None, images=None):
    """xfa_only, with fonts in the AcroForm /DR (name -> font dictionary
    body using %(file)d for its font file object) and images in the
    /XFAImages name tree (name -> bytes)."""
    p = Pdf()
    cat = p.add()
    pages = p.add()
    page = p.add()
    helv = p.add("<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>")
    content = "BT /F1 12 Tf 0 g 1 0 0 1 36 740 Tm 14 TL\n" + "".join("%s Tj T*\n" % pstr(line) for line in PLEASE_WAIT) + "ET\n"
    contents = p.add(p.stream(content))
    p.set(page, "<< /Type /Page /Parent %d 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 %d 0 R >> >> /Contents %d 0 R >>" % (pages, helv, contents))
    p.set(pages, "<< /Type /Pages /Kids [%d 0 R] /Count 1 >>" % page)
    xdp = '<?xml version="1.0" encoding="UTF-8"?>\n' + PREAMBLE + "\n" + CONFIG + "\n" + "\n".join(packets) + "\n" + POSTAMBLE + "\n"
    xfa = p.add(p.stream(xdp))
    dr = " /DR << /Font << >> >>"
    if fonts:
        entries = []
        for fname, (body, data) in fonts.items():
            ff = p.add(p.stream(data, "/Length1 %d" % len(data)))
            entries.append("/%s %d 0 R" % (fname, p.add(body % {"file": ff})))
        dr = " /DR << /Font << %s >> >>" % " ".join(entries)
    af = p.add("<< /Fields [] /XFA %d 0 R%s >>" % (xfa, dr))
    names = ""
    if images:
        kids = " ".join("%s %d 0 R" % (pstr(n), p.add(p.stream(data))) for n, data in sorted(images.items()))
        names = " /Names << /XFAImages << /Names [%s] >> >>" % kids
    p.set(cat, "<< /Type /Catalog /Pages %d 0 R /AcroForm %d 0 R /NeedsRendering true%s >>" % (pages, af, names))
    p.write(os.path.join(OUT, name), cat, title)


def liberation_sans():
    path = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "src", "server", "assets", "pdfjs", "standard_fonts", "LiberationSans-Regular.ttf")
    with open(path, "rb") as f:
        return f.read()


def ttf_winansi_widths(data):
    """The /Widths of codes 32..255 of a TrueType font under WinAnsi, from
    its cmap (format 4) and hmtx tables."""
    num = struct.unpack(">H", data[4:6])[0]
    tables = {}
    for i in range(num):
        tag, _, off, ln = struct.unpack(">4sIII", data[12 + 16 * i:28 + 16 * i])
        tables[tag] = (off, ln)
    upem = struct.unpack(">H", data[tables[b"head"][0] + 18:tables[b"head"][0] + 20])[0]
    hhea = tables[b"hhea"][0]
    nmetrics = struct.unpack(">H", data[hhea + 34:hhea + 36])[0]
    hmtx = tables[b"hmtx"][0]
    cmap = tables[b"cmap"][0]
    sub = None
    for i in range(struct.unpack(">H", data[cmap + 2:cmap + 4])[0]):
        plat, enc, off = struct.unpack(">HHI", data[cmap + 4 + 8 * i:cmap + 12 + 8 * i])
        if plat == 3 and enc == 1:
            sub = cmap + off
    segs = struct.unpack(">H", data[sub + 6:sub + 8])[0] // 2
    arr = lambda k: struct.unpack(">%dH" % segs, data[sub + 14 + k * 2 * segs + (2 if k else 0):sub + 14 + (k + 1) * 2 * segs + (2 if k else 0)])
    ends, starts, deltas, ranges = arr(0), arr(1), arr(2), arr(3)
    ro = sub + 16 + 6 * segs

    def gid(cp):
        for i in range(segs):
            if starts[i] <= cp <= ends[i]:
                if ranges[i] == 0:
                    return (cp + deltas[i]) & 0xFFFF
                at = ro + 2 * i + ranges[i] + 2 * (cp - starts[i])
                g = struct.unpack(">H", data[at:at + 2])[0]
                return (g + deltas[i]) & 0xFFFF if g else 0
        return 0

    out = []
    for code in range(32, 256):
        ch = bytes([code]).decode("cp1252", errors="ignore")
        g = gid(ord(ch)) if ch else 0
        g = min(g, nmetrics - 1)
        adv = struct.unpack(">H", data[hmtx + 4 * g:hmtx + 4 * g + 2])[0] if ch else 0
        out.append(str(round(adv * 1000 / upem)))
    return " ".join(out)


def layout_text():
    # Arial as Designer embeds it: TrueType, WinAnsi, the program in FontFile2
    # (here Liberation Sans, which has Arial's metrics).
    program = liberation_sans()
    widths = ttf_winansi_widths(program)
    arial = ("<< /Type /Font /Subtype /TrueType /BaseFont /Arial /FirstChar 32 /LastChar 255 /Widths [%s] "
             "/Encoding /WinAnsiEncoding /FontDescriptor << /Type /FontDescriptor /FontName /Arial /FontFamily (Arial) "
             "/FontWeight 400 /FontStretch /Normal /Flags 32 "
             "/FontBBox [-1166 -638 2260 1050] /ItalicAngle 0 /Ascent 905 /Descent -212 /CapHeight 716 /StemV 80 "
             "/FontFile2 %%(file)d 0 R >> >>" % widths)
    xfa_only_extra("layout-text.pdf", "XFA layout: text, fonts and rich text", [layout_text_template(), LAYOUT_TEXT_DATASETS],
                   fonts={"Arial": (arial, program)})


def layout_barcodes():
    xfa_only_extra("layout-barcodes.pdf", "XFA layout: barcodes", [layout_barcodes_template(), layout_barcodes_datasets()])
    xfa_only_extra("layout-barcodes2.pdf", "XFA layout: barcodes 2", [layout_barcodes2_template(), layout_barcodes2_datasets()])


def layout_fills():
    xfa_only_extra("layout-fills.pdf", "XFA layout: fills and images", [layout_fills_template()],
                   images={"checker.png": tiny_png()})
    with open(os.path.join(OUT, "layout-fills-image.png"), "wb") as f:
        f.write(solid_png(0, 128, 255))
    print("wrote", os.path.join(OUT, "layout-fills-image.png"))


# view-images.pdf: images named by href in a form PDF.js can lay out, for
# the editor's live view (the copy /api/docs/:id/pdf?xfa_view=1 serves
# PDF.js has them put in): a draw whose image is the file
# layout-fills-image.png, image fields bound to data that names it (by
# href, and as content), one whose data holds a PNG, and one with a PNG
# as its default value.
def view_images():
    import base64
    png = base64.b64encode(tiny_png()).decode("ascii")

    def ifield(name, x, value=""):
        return ('<field name="%s" x="%s" y="0.5in" w="1in" h="1in"><ui><imageEdit/></ui>%s%s</field>'
                % (name, x, value, BOX))
    t = ('<template xmlns="http://www.xfa.org/schema/xfa-template/3.3/">\n'
         '<subform name="form1" locale="en_US">\n'
         '<pageSet><pageArea name="Page1" id="Page1"><medium stock="letter" short="8.5in" long="11in"/>'
         '<contentArea x="0.5in" y="0.5in" w="7.5in" h="10in"/></pageArea></pageSet>\n'
         + ldraw("Logo", "1in", "1in", '<image contentType="image/png" href="layout-fills-image.png"/>', x="0in", y="0in", extra=BOX)
         + ifield("Photo", "1.2in") + ifield("Shot", "2.4in") + ifield("Inline", "3.6in")
         + ifield("Default", "4.8in", '<value><image contentType="image/png">%s</image></value>' % png)
         + '\n</subform>\n</template>')
    d = ('<xfa:datasets xmlns:xfa="http://www.xfa.org/schema/xfa-data/1.0/"><xfa:data><form1>'
         '<Photo xfa:contentType="image/png" href="layout-fills-image.png"/><Shot>layout-fills-image.png</Shot>'
         '<Inline xfa:contentType="image/png">%s</Inline></form1></xfa:data></xfa:datasets>' % png)
    xfa_only("view-images.pdf", "XFA images named by href", [t, d])


# Pagination and placement fixtures (XFA 3.3 chapters 8 and 9). Sizes are
# fixed, and multi-line text is set in lines of its own, so that where
# things go can be worked out by hand.
#
# layout-overflow.pdf: an overflow leader (PDF.js handles these): Orders
# repeats Order 24 times over three pages (one 3in content area each; PDF.js
# goes to a new page on overflow, not to the next content area); the
# OrdersHead subform (in a proto) heads each part after the first.
#
# layout-leaders.pdf: overflow trailers and leaders, bookends, and the
# leader and trailer of a break, on a 4in content area. List has an
# overflow leader and trailer (Foot, used once: occur max 1) and a bookend
# leader and trailer; Terms breaks to a new page with a leader (Title) and
# trailer (Sign); its Body inherits Terms' overflow leader; Plain blocks
# inheritance with leader="".
#
# layout-split.pdf: content split over content areas (two columns of 3in
# a page), each part from a new page: a draw's paragraphs (orphans and
# widows 2: Story splits after the second line of its second paragraph,
# not after the third; Story2 after its first paragraph, not after the
# first line of the second), a multi-line field split by lines, a draw kept whole (draws
# keep intact by default), a positioned subform split where its children
# allow, keep intact contentArea and pageArea, lr-tb lines split and kept
# with keep next, a keep chain in tb, table rows split (keep intact none)
# and kept whole (the default for rows), and an open border.
#
# layout-rotate.pdf: fields and draws turned 90, 180 and 270 degrees in a
# positioned subform (about their anchor, as PDF.js has them); Flowed (not
# compared with PDF.js, which flows them unturned) has turned fields in tb
# and lr-tb flow, a turned subform and rotate="-90".
#
# layout-pages.pdf: ordered page areas with minimum occurrences: Cover
# (min 1), Body (min 3), Back (min 1, no content area); a break to an odd
# page adds a blank page; blank pages fill the minimums at the end.
#
# layout-duplex.pdf: duplexPaginated, XFA 3.3 example 8.27 with a first,
# a last and a blank page area: Y three times, a break to a new odd page
# (a blank page first), Z on the last page, and a blank back.
#
# layout-rows.pdf: a table PDF.js can lay out (fixed column widths): a
# header row that is also the table's overflow leader, 14 rows over two
# pages, a cell spanning two columns, one spanning the rest and an rl-row.

LH10 = '<font typeface="Helvetica" size="10pt"/>'


def mfield(name, w, value, h=None, x=None, y=None, extra="", attrs=""):
    """A multi-line text field with no margins or border: 10pt lines whose
    bottoms are 10pt, then 12pt apart, from its top."""
    pos = (' x="%s" y="%s"' % (x, y)) if x is not None else ""
    size = (' h="%s"' % h) if h is not None else ""
    return ('<field name="%s" w="%s"%s%s%s><ui><textEdit multiLine="1"><margin/></textEdit></ui>%s'
            '<para vAlign="top"/>%s<value><text>%s</text></value></field>' % (name, w, size, pos, attrs, LH10, extra, value))


def lines(prefix, n):
    return "\n".join("%s line %d" % (prefix, i) for i in range(1, n + 1))


def gap(name, h):
    return ldraw(name, "3.5in", h, ltext(""), extra=LHELV)


def page_areas_2col(name="Page"):
    return ('<pageArea name="%s" id="%s"><medium stock="letter" short="8.5in" long="11in"/>\n'
            '<contentArea name="Left" x="0.5in" y="0.5in" w="3.5in" h="3in"/>\n'
            '<contentArea name="Right" x="4.5in" y="0.5in" w="3.5in" h="3in"/>\n'
            '</pageArea>\n' % (name, name))


def tmpl(body, page_set, root_attrs=' layout="tb"'):
    return ('<template xmlns="http://www.xfa.org/schema/xfa-template/3.3/"><?formServer defaultPDFRenderFormat acrobat10.0dynamic?>\n'
            '<subform name="form1"%s locale="en_US">\n' % root_attrs + page_set + body + '</subform>\n</template>')


def layout_overflow_template():
    head = ('<subform name="OrdersHead" id="OrdersHead" layout="lr-tb" w="3.5in">'
            + ldraw("H", "2.5in", "0.25in", ltext("Item"), extra=LHELV + '<border><edge/></border>')
            + ldraw("H", "1in", "0.25in", ltext("Qty"), extra=LHELV + '<border><edge/></border>')
            + '</subform>')
    return tmpl(
        ldraw("Title", "3.5in", "0.4in", ltext("Orders"), extra='<font typeface="Helvetica" size="14pt" weight="bold"/>') + "\n"
        '<subform name="Orders" layout="tb" w="3.5in"><overflow leader="#OrdersHead"/>\n'
        '<subform name="Order" layout="lr-tb" w="3.5in"><occur min="1" max="-1" initial="24"/>'
        + lfield("Item", "2.5in", "0.3in") + lfield("Qty", "1in", "0.3in") + '</subform>\n'
        '</subform>\n'
        '<proto>' + head + '</proto>\n',
        '<pageSet><pageArea name="Page" id="Page"><medium stock="letter" short="8.5in" long="11in"/>'
        '<contentArea name="Body" x="0.5in" y="0.5in" w="3.5in" h="3in"/></pageArea></pageSet>\n')


def band(name, h, text, extra=""):
    """A subform holding one draw the width of the page's content area."""
    return ('<subform name="%s" id="%s" layout="tb" w="7.5in">%s' % (name, name, extra)
            + ldraw("Text", "7.5in", h, ltext(text), extra=LHELV + '<border><edge/></border>') + '</subform>')


def layout_leaders_template():
    clauses = lambda n: "".join(ldraw("Clause", "7.5in", "0.5in", ltext("Clause %d" % i), extra=LHELV) for i in range(1, n + 1))
    return tmpl(
        '<subform name="List" layout="tb" w="7.5in"><overflow leader="#Head" trailer="#Foot"/>'
        '<bookend leader="#Start" trailer="#End"/>\n'
        '<subform name="Entry" layout="tb" w="7.5in"><occur min="1" max="-1" initial="10"/>'
        + lfield("Name", "4in", "0.5in", "Name") + '</subform>\n'
        '</subform>\n'
        '<subform name="Terms" layout="tb" w="7.5in"><overflow leader="#Head"/>'
        '<breakBefore targetType="pageArea" startNew="1" leader="#Title" trailer="#Sign"/>\n'
        '<subform name="Body" layout="tb" w="7.5in">' + clauses(10) + '</subform>\n'
        '<subform name="Plain" layout="tb" w="7.5in"><overflow leader=""/>' + clauses(8) + '</subform>\n'
        '</subform>\n'
        '<proto>\n'
        + band("Head", "0.3in", "Continued from the page before") + "\n"
        + band("Foot", "0.25in", "Continued on the next page", '<occur max="1"/>') + "\n"
        + band("Start", "0.3in", "Start of the list") + "\n"
        + band("End", "0.3in", "End of the list") + "\n"
        + band("Title", "0.5in", "Terms and conditions") + "\n"
        + band("Sign", "0.4in", "Signed") + "\n"
        + '</proto>\n',
        '<pageSet><pageArea name="Page" id="Page"><medium stock="letter" short="8.5in" long="11in"/>'
        '<contentArea name="Body" x="0.5in" y="0.5in" w="7.5in" h="4in"/></pageArea></pageSet>\n')


STORY = ("The layout processor splits text between its lines, at the bottom of a line. Orphan and widow controls "
         "ask for a number of a paragraph's lines above and below the split, and a paragraph moves on when it "
         "cannot have them.\n"
         "This second paragraph has four lines here, so it may split after its second line, but not after its "
         "first or third, with two lines of it wanted on each side of the split. It goes on long enough for that.")


def story(name):
    """A draw of two paragraphs of four lines that may split (orphans and
    widows 2)."""
    return ('<draw name="%s" w="3.5in">%s<para orphans="2" widows="2"/><keep intact="none"/><value>%s</value></draw>'
            % (name, LH10, ltext(STORY)))


def section(name, body, attrs=' layout="tb" w="3.5in"', first=False):
    brk = '' if first else '<breakBefore targetType="pageArea" startNew="1"/>'
    return '<subform name="%s"%s>%s\n%s</subform>\n' % (name, attrs, brk, body)


def layout_split_template():
    keep_next = '<keep next="contentArea"/>'
    return tmpl(
        section("Text", gap("Gap", "1.8in") + story("Story") + gap("Gap2", "130.8pt") + story("Story2"), first=True)
        + section("Field", gap("Gap", "2in") + mfield("Remarks", "3.5in", lines("Remark", 8))
                  + gap("Gap2", "2in") + ldraw("Whole", "3.5in", "1.5in", ltext("A draw is kept whole"), extra=LHELV + '<border><edge/></border>'))
        + section("Panel", '<subform name="Board" layout="position" w="3.5in" h="4in">'
                  + mfield("A", "3.5in", lines("A", 3), x="0in", y="0in")
                  + ldraw("Box", "3.5in", "1in", '<rectangle><edge/></rectangle>', x="0in", y="2.5in")
                  + lfield("C", "3.5in", "0.4in", x="0in", y="3.6in")
                  + '</subform>')
        + section("Keep", gap("Gap", "2in")
                  + '<subform name="Kept" layout="tb" w="3.5in"><keep intact="contentArea"/>' + mfield("K", "3.5in", lines("Kept", 8)) + '</subform>'
                  + '<subform name="PageKept" layout="tb" w="3.5in"><keep intact="pageArea"/>'
                  + "".join(lfield("P", "3.5in", "0.5in") for _ in range(8)) + '</subform>')
        + section("Lines", gap("Gap", "2in")
                  + '<subform name="Tiles" layout="lr-tb" w="3.5in">'
                  + lfield("T", "1.75in", "0.5in") + lfield("T", "1.75in", "0.5in")
                  + mfield("Long", "3.5in", lines("Long", 6))
                  + lfield("T", "1.75in", "0.5in") + lfield("T", "1.75in", "0.5in")
                  + '</subform>')
        + section("Chain", ldraw("Gap", "3.5in", "2.3in", ltext(""), extra=LHELV)
                  + ldraw("Heading", "3.5in", "0.3in", ltext("Heading kept with what follows"), extra=LHELV + keep_next)
                  + lfield("Detail", "3.5in", "0.5in", "Detail")
                  + gap("Gap2", "1.5in")
                  + '<subform name="Strip" layout="lr-tb" w="3.5in">'
                  + lfield("S", "1.75in", "0.4in") + lfield("S", "1.75in", "0.4in", extra=keep_next)
                  + lfield("S", "1.75in", "0.4in") + lfield("S", "1.75in", "0.4in")
                  + '</subform>')
        + section("Rows", gap("Gap", "2.5in")
                  + '<subform name="Grid" layout="table" columnWidths="1.75in 1.75in">'
                  + '<subform name="Split" layout="row"><keep intact="none"/>'
                  + mfield("L", "1in", lines("Left", 4)) + mfield("R", "1in", lines("Right", 4)) + '</subform>'
                  + ldraw("Pad", "3.5in", "2.4in", ltext(""), extra=LHELV)
                  + '<subform name="Whole" layout="row">'
                  + mfield("L", "1in", lines("Left", 4)) + mfield("R", "1in", lines("Right", 4)) + '</subform>'
                  + '</subform>')
        + section("Open", gap("Gap", "2.5in")
                  + '<subform name="Framed" layout="tb" w="3.5in"><border break="open"><edge/></border>'
                  + "".join(lfield("F", "3.5in", "0.5in") for _ in range(3)) + '</subform>'),
        '<pageSet>\n' + page_areas_2col() + '</pageSet>\n')


def layout_rotate_template():
    def turned(kind, name, x, y, w, h, rot, anchor=None):
        attrs = ' rotate="%s"' % rot + (' anchorType="%s"' % anchor if anchor else '')
        if kind == "field":
            return lfield(name, w, h, x=x, y=y, attrs=attrs)
        return ldraw(name, w, h, ltext(name), x=x, y=y, extra=LHELV + '<border><edge/></border>', attrs=attrs)
    return tmpl(
        '<subform name="Board" layout="position" w="7.5in" h="4in"><border><edge/></border>\n'
        + turned("field", "F0", "0.5in", "0.5in", "1.5in", "0.3in", "0")
        + turned("field", "F90", "1in", "2.5in", "1.5in", "0.3in", "90")
        + turned("field", "F180", "4in", "1in", "1.5in", "0.3in", "180")
        + turned("field", "F270", "5in", "0.5in", "1.5in", "0.3in", "270")
        + turned("draw", "D90", "2.5in", "3in", "1in", "0.5in", "90", "middleCenter")
        + turned("draw", "D180", "4in", "3.5in", "1in", "0.5in", "180", "bottomRight")
        + turned("draw", "D270", "6.5in", "2in", "1in", "0.5in", "270", "topRight")
        + '</subform>\n'
        '<subform name="Flowed" layout="tb" w="7.5in">\n'
        + lfield("Up", "1.5in", "0.3in", attrs=' rotate="90"')
        + lfield("Down", "1.5in", "0.3in", attrs=' rotate="-90"')
        + '<subform name="Row" layout="lr-tb" w="7.5in">'
        + lfield("A", "1in", "0.3in") + lfield("B", "1in", "0.3in", attrs=' rotate="90"') + lfield("C", "1in", "0.3in")
        + '</subform>'
        + '<subform name="Turned" layout="position" w="2in" h="1in" rotate="90"><border><edge/></border>'
        + lfield("In", "1.5in", "0.3in", x="0.25in", y="0.25in") + '</subform>\n'
        + '</subform>\n',
        '<pageSet><pageArea name="Page" id="Page"><medium stock="letter" short="8.5in" long="11in"/>'
        '<contentArea x="0.5in" y="0.5in" w="7.5in" h="10in"/></pageArea></pageSet>\n',
        # The root's size does not depend on Flowed.
        ' layout="tb" w="7.5in" h="10in"')


def master(text, y="10.3in"):
    return ldraw("Mark", "7.5in", "0.3in", ltext(text), x="0.5in", y=y, extra=LHELV)


def layout_pages_template():
    full = lambda name: lfield(name, "7.5in", "9.5in", name)
    return tmpl(
        ldraw("Title", "7.5in", "1in", ltext("Cover"), extra='<font typeface="Helvetica" size="24pt"/>') + "\n"
        '<subform name="Intro" layout="tb" w="7.5in"><breakBefore targetType="pageArea" target="Body"/>'
        + full("One") + full("Two") + '</subform>\n'
        '<subform name="Chapter" layout="tb" w="7.5in"><breakBefore targetType="pageOdd" startNew="1"/>'
        + lfield("Start", "7.5in", "0.5in", "Chapter") + '</subform>\n',
        '<pageSet>\n'
        '<pageArea name="Cover" id="Cover"><occur min="1" max="1"/><medium stock="letter" short="8.5in" long="11in"/>'
        '<contentArea x="0.5in" y="0.5in" w="7.5in" h="9.5in"/>' + master("Cover page") + '</pageArea>\n'
        '<pageArea name="Body" id="Body"><occur min="3" max="-1"/><medium stock="letter" short="8.5in" long="11in"/>'
        '<contentArea x="0.5in" y="0.5in" w="7.5in" h="9.5in"/>' + master("Body page") + '</pageArea>\n'
        '<pageArea name="Back" id="Back"><occur min="1" max="1"/><medium stock="letter" short="8.5in" long="11in"/>'
        + master("Back cover", "5in") + '</pageArea>\n'
        '</pageSet>\n')


def layout_duplex_template():
    area = '<contentArea x="0.5in" y="0.5in" w="7.5in" h="3in"/>'
    pa = lambda name, attrs, text, content=True: (
        '<pageArea name="%s" id="%s"%s><medium stock="letter" short="8.5in" long="11in"/>%s%s</pageArea>\n'
        % (name, name, attrs, area if content else "", master(text)))
    return tmpl(
        '<subform name="X" layout="tb" w="7.5in">'
        '<subform name="Y" layout="tb" w="7.5in"><occur min="3" max="-1" initial="3"/>' + lfield("Field", "7.5in", "3in", "Y") + '</subform>'
        '<breakAfter targetType="pageOdd" startNew="1"/></subform>\n'
        '<subform name="Z" layout="tb" w="7.5in">' + lfield("Field", "7.5in", "1in", "Z") + '</subform>\n',
        '<pageSet relation="duplexPaginated">\n'
        + pa("First", ' pagePosition="first" oddOrEven="odd"', "First page")
        + pa("Blank", ' blankOrNotBlank="blank"', "This page is left blank", content=False)
        + pa("Odd", ' pagePosition="rest" oddOrEven="odd"', "Odd page")
        + pa("Even", ' pagePosition="rest" oddOrEven="even"', "Even page")
        + pa("Last", ' pagePosition="last"', "Last page")
        + '</pageSet>\n')


def layout_rows_template():
    cell = lambda name, text: ldraw(name, "1in", "0.3in", ltext(text), extra=LHELV + '<border><edge/></border>')
    return tmpl(
        '<subform name="Table" layout="table" columnWidths="1.5in 4in 2in"><overflow leader="Head"/>\n'
        '<subform name="Head" layout="row">' + cell("H", "Code") + cell("H", "Description") + cell("H", "Amount") + '</subform>\n'
        '<subform name="Row" layout="row"><occur min="1" max="-1" initial="14"/>'
        + lfield("Code", "1in", "0.3in") + lfield("Description", "1in", "0.3in") + lfield("Amount", "1in", "0.3in") + '</subform>\n'
        '<subform name="Note" layout="row">' + cell("Label", "Note") + lfield("Text", "1in", "0.3in", attrs=' colSpan="2"') + '</subform>\n'
        '<subform name="Wide" layout="row">' + cell("Label", "Wide") + lfield("Rest", "1in", "0.3in", attrs=' colSpan="-1"')
        + '</subform>\n'
        '<subform name="Back" layout="rl-row">' + cell("C", "One") + cell("C", "Two") + cell("C", "Three") + '</subform>\n'
        '</subform>\n',
        '<pageSet><pageArea name="Page" id="Page"><medium stock="letter" short="8.5in" long="11in"/>'
        '<contentArea x="0.5in" y="0.5in" w="7.5in" h="3in"/></pageArea></pageSet>\n')


def layout_overflow():
    xfa_only("layout-overflow.pdf", "XFA layout: overflow leaders", [layout_overflow_template()])


def layout_leaders():
    xfa_only("layout-leaders.pdf", "XFA layout: leaders and trailers", [layout_leaders_template()])


def layout_split():
    xfa_only("layout-split.pdf", "XFA layout: content split over content areas", [layout_split_template()])


def layout_rotate():
    xfa_only("layout-rotate.pdf", "XFA layout: rotation", [layout_rotate_template()])


def layout_pages():
    xfa_only("layout-pages.pdf", "XFA layout: page occurrences", [layout_pages_template()])


def layout_duplex():
    xfa_only("layout-duplex.pdf", "XFA layout: duplex pagination", [layout_duplex_template()])


def layout_rows():
    xfa_only("layout-rows.pdf", "XFA layout: table rows over pages", [layout_rows_template()])


os.makedirs(OUT, exist_ok=True)
hybrid()
dynamic()
scripted()
scripted_hybrid()
events()
events_hybrid()
hybrid_actions()
merge()
datadesc()
datadom()
actions()
state()
prototypes()
layout_flow()
layout_table()
layout_draws()
layout_text()
layout_barcodes()
layout_fills()
view_images()
fragments()
layout_overflow()
layout_leaders()
layout_split()
layout_rotate()
layout_pages()
layout_duplex()
layout_rows()
