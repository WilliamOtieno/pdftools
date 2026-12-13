#!/usr/bin/env bash
# End-to-end checks of a built binary: native commands, pdftk, pdfjam and
# convert command lines, and the web server. Runs on Linux, macOS and
# Windows (Git Bash).
#
#   scripts/smoke.sh [path/to/pdftools]
set -euo pipefail
# Characters no bundled font has are drawn as boxes, as on any machine.
export PDFTOOLS_NO_SYSTEM_FONTS=1

bin=${1:-zig-out/bin/pdftools}
[ -f "$bin.exe" ] && bin="$bin.exe"
fx=tests/fixtures
book=$fx/server/book10.pdf
letter=$fx/server/letter.pdf
form=$fx/forms/form.pdf
content=$fx/content/edit.pdf
hybrid=$fx/xfa/hybrid.pdf
dynamic=$fx/xfa/dynamic.pdf
scripted=$fx/xfa/scripted.pdf
scripted_hybrid=$fx/xfa/scripted-hybrid.pdf
events=$fx/xfa/events.pdf
events_hybrid=$fx/xfa/events-hybrid.pdf
hybrid_actions=$fx/xfa/hybrid-actions.pdf
actions=$fx/xfa/actions.pdf
state=$fx/xfa/state.pdf
prototypes=$fx/xfa/prototypes.pdf
fragments=$fx/xfa/fragments.pdf
invoice=$fx/acroform/invoice.pdf
formats=$fx/acroform/formats.pdf
calc_order=$fx/acroform/order.pdf
acro_events=$fx/acroform/events.pdf
sign=$fx/sign
# Fixture keys are stored as "TESTING KEY" PEM blocks (tests/fixtures/sign/make.sh).
testkey() { sed 's/TESTING KEY-----/PRIVATE KEY-----/' "$sign/$1" > "$out/$1" && echo "$out/$1"; }
out=zig-out/smoke
rm -rf "$out"
mkdir -p "$out"

fail() { echo "FAIL $*"; exit 1; }
expect() { # name expected actual
	[ "$2" = "$3" ] || fail "$1: expected '$2', got '$3'"
	echo "ok   $1"
}
pages() { "$bin" info "$1" | tr -d '\r' | sed -n 's/^Pages: //p'; }

grep -q '^pdftools ' <<< "$("$bin" version)" || fail version
echo "ok   version"

# Output appended to a file goes after what is already there.
echo kept > "$out/append.txt"
"$bin" version >> "$out/append.txt"
"$bin" no-such-command 2>> "$out/append.txt" || true
expect "appended output" "kept|pdftools|pdftools:" "$(tr -d '\r' < "$out/append.txt" | cut -d' ' -f1 | paste -sd'|' -)"

# Native commands
"$bin" merge -o "$out/merge.pdf" "$book:1-3" "$letter"
expect merge 4 "$(pages "$out/merge.pdf")"

"$bin" split "$book" --every 4 -o "$out/part_%02d.pdf"
expect split "part_01.pdf part_02.pdf part_03.pdf" "$(cd "$out" && echo part_*.pdf)"

"$bin" rotate "$book" 90 --pages 2-end -o "$out/rot.pdf"
expect rotate 9 "$("$bin" pdftk "$out/rot.pdf" dump_data | grep -c 'PageMediaRotation: 90')"

"$bin" pages "$book" 3,1 -o "$out/sel.pdf"
expect pages 2 "$(pages "$out/sel.pdf")"

"$bin" encrypt "$book" -o "$out/enc.pdf" --user secret --method aes256
if "$bin" info "$out/enc.pdf" >/dev/null 2>&1; then fail "encrypt: opened without password"; fi
"$bin" decrypt "$out/enc.pdf" --password secret -o "$out/dec.pdf"
expect "encrypt/decrypt" 10 "$(pages "$out/dec.pdf")"

"$bin" text "$book" --pages 1 > "$out/p1.txt"
grep -q 'Contents' "$out/p1.txt" || fail "text: page 1 has no 'Contents'"
echo "ok   text"

# CJK fonts without ToUnicode: predefined CMaps, vertical forms, TrueType cmaps.
# Compared in the shell: the package tests' containers may lack cmp and diff.
for f in cid-h cid-v truetype cff-ros; do
	[ "$("$bin" text "$fx/cjk/$f.pdf" | tr -d '\r')" = "$(tr -d '\r' < "$fx/cjk/$f.txt")" ] ||
		fail "text: $f.pdf does not give $f.txt"
done
echo "ok   text (CJK)"

expect fields 14 "$("$bin" fields "$form" | grep -c '^FieldName:')"

printf '{"name": "Ada Lovelace", "agree": true}' > "$out/data.json"
"$bin" fill "$form" "$out/data.json" -o "$out/filled.pdf" --flatten
grep -q 'Ada Lovelace' <<< "$("$bin" text "$out/filled.pdf")" || fail "fill: value not in flattened text"
expect "fill --flatten" 0 "$("$bin" fields "$out/filled.pdf" | grep -c '^FieldName:' || true)"

# XFA forms: filling writes the XFA form data too.
printf '{"form1[0].Page1[0].Name[0]": "Ada Lovelace", "form1[0].Page1[0].Country[0]": "Kenya"}' > "$out/xfa.json"
"$bin" fill "$hybrid" "$out/xfa.json" -o "$out/hybrid_filled.pdf"
"$bin" xfa export "$out/hybrid_filled.pdf" -o "$out/hybrid_data.xml"
grep -q '<Name>Ada Lovelace</Name>' "$out/hybrid_data.xml" || fail "fill: XFA name not written"
grep -q '<Country>KE</Country>' "$out/hybrid_data.xml" || fail "fill: XFA choice save value not written"
echo "ok   fill (XFA data)"

"$bin" fill "$hybrid" "$out/xfa.json" --drop-xfa -o "$out/hybrid_dropped.pdf"
if "$bin" xfa export "$out/hybrid_dropped.pdf" > /dev/null 2>&1; then fail "fill --drop-xfa: XFA kept"; fi
echo "ok   fill --drop-xfa"

expect "fields (XFA-only)" 9 "$("$bin" fields "$dynamic" | grep -c '^FieldName:')"
printf '{"form1": {"Applicant": {"FullName": "Grace Hopper"}}}' > "$out/dyn.json"
"$bin" fill "$dynamic" "$out/dyn.json" -o "$out/dynamic_filled.pdf"
expect "fill (XFA-only)" "FieldValue: Grace Hopper" "$("$bin" fields "$out/dynamic_filled.pdf" | tr -d '\r' | grep '^FieldValue:')"

"$bin" xfa export "$out/dynamic_filled.pdf" -o "$out/dyn_data.xml"
LC_ALL=C sed 's|Grace Hopper|Katherine Johnson|' "$out/dyn_data.xml" > "$out/dyn_data2.xml"
"$bin" xfa import "$out/dynamic_filled.pdf" "$out/dyn_data2.xml" -o "$out/dynamic_imported.pdf"
grep -q 'FieldValue: Katherine Johnson' <<< "$("$bin" fields "$out/dynamic_imported.pdf")" || fail "xfa import: value not read back"
echo "ok   xfa export/import"

# XFA scripts: filling runs the form's calculations and validations.
printf '{"form1.Order.FirstName": "Ada", "form1.Order.Items.Item[0].Qty": "3", "form1.Order.Items.Item[0].Price": "120.5", "form1.Order.Items.Item[1].Qty": "2", "form1.Order.Items.Item[1].Price": "99.99"}' > "$out/order.json"
"$bin" fill "$scripted" "$out/order.json" -o "$out/scripted_filled.pdf" 2> "$out/scripted.err"
"$bin" xfa export "$out/scripted_filled.pdf" -o "$out/scripted_data.xml"
grep -q '<Subtotal>561.48</Subtotal><Tax>89.84</Tax>' "$out/scripted_data.xml" || fail "fill: FormCalc totals not calculated"
grep -q '<JsTotal>651.32</JsTotal>' "$out/scripted_data.xml" || fail "fill: JavaScript total not calculated"
grep -q 'warning: script error in form1\[0\].Order\[0\].Spin\[0\]' "$out/scripted.err" || fail "fill: endless script not reported"
grep -q 'validation error: Enter the customer' "$out/scripted.err" || fail "fill: failed validation not reported"
"$bin" fill "$scripted" "$out/order.json" --no-scripts -o "$out/scripted_plain.pdf" 2> "$out/scripted_plain.err"
if grep -q '<Subtotal>' <<< "$("$bin" xfa export "$out/scripted_plain.pdf")"; then fail "fill --no-scripts: scripts ran"; fi
[ ! -s "$out/scripted_plain.err" ] || fail "fill --no-scripts: notes printed"
echo "ok   fill (XFA scripts)"

printf '<form1><Order><Items><Item><Qty>2</Qty><Price>5</Price></Item></Items></Order></form1>' > "$out/order.xml"
"$bin" xfa import "$scripted" "$out/order.xml" -o "$out/scripted_imported.pdf" 2> /dev/null
grep -q '<Total>11.6</Total>' <<< "$("$bin" xfa export "$out/scripted_imported.pdf")" || fail "xfa import: scripts not run"
echo "ok   xfa import (XFA scripts)"

printf '{"form1[0].Page1[0].Qty1[0]": "2", "form1[0].Page1[0].Price1[0]": "10.25", "form1[0].Page1[0].Qty2[0]": "3", "form1[0].Page1[0].Price2[0]": "1.5"}' > "$out/hyb.json"
"$bin" fill "$scripted_hybrid" "$out/hyb.json" -o "$out/scripted_hybrid.pdf" 2> /dev/null
total=$("$bin" fields "$out/scripted_hybrid.pdf" | tr -d '\r' | awk '/^FieldName: form1\[0\].Page1\[0\].Total\[0\]$/ { f = 1 } f && /^FieldValue:/ { print; exit }')
expect "fill (hybrid XFA scripts)" "FieldValue: 25" "$total"

# XFA events: values are entered as a user would (change, exit events),
# records add rows, buttons are clicked, preSave runs before saving.
printf '{"form1.Customer.Name": "ann", "form1.Items.Item[0].Qty": "2", "form1.Items.Item[0].Price": "1.5", "form1.Items.Item[2].Qty": "1", "form1.Items.Item[2].Price": "4"}' > "$out/events.json"
"$bin" fill "$events" "$out/events.json" -o "$out/events1.pdf" 2> "$out/events1.err"
events_data=$("$bin" xfa export "$out/events1.pdf")
grep -q '<Name>ANN</Name>' <<< "$events_data" || fail "fill: change event not run"
grep -q '<Greeting>Hello, ANN!</Greeting>' <<< "$events_data" || fail "fill: exit event not run"
grep -q '<Total>7</Total>' <<< "$events_data" || fail "fill: rows for the values given not added"
grep -q '<Saved>saved with 3 item(s)</Saved>' <<< "$events_data" || fail "fill: preSave event not run"
grep -q 'added 2 subform instance' "$out/events1.err" || fail "fill: added rows not noted"
echo "ok   fill (XFA events)"
printf '{}' > "$out/none.json"
"$bin" fill "$out/events1.pdf" "$out/none.json" --click form1.AddRow -o "$out/events2.pdf" 2> /dev/null
expect "fill --click (add a row)" 4 "$("$bin" xfa export "$out/events2.pdf" | grep -o '<No>[0-9]*</No>' | wc -l | tr -d ' ')"
"$bin" fill "$out/events2.pdf" "$out/none.json" --click 'form1.Items.Item[0].Remove' -o "$out/events3.pdf" 2> /dev/null
expect "fill --click (remove a row)" "<No>1</No><No>2</No><No>3</No><Total>4</Total>" "$("$bin" xfa export "$out/events3.pdf" | grep -o '<No>[0-9]*</No>\|<Total>[0-9.]*</Total>' | tr -d '\n\r')"
if "$bin" fill "$events" "$out/none.json" --click form1.NoSuchButton -o "$out/events4.pdf" 2> /dev/null; then fail "fill --click: unknown field accepted"; fi
printf '{"form1[0].Page1[0].Name[0]": "bob"}' > "$out/events_hybrid.json"
"$bin" fill "$events_hybrid" "$out/events_hybrid.json" --click form1.Page1.CopyName -o "$out/events_hybrid.pdf" 2> /dev/null
expect "fill --click (hybrid)" "FieldValue: BOB FieldValue: bob" "$("$bin" fields "$out/events_hybrid.pdf" | tr -d '\r' | awk '/^FieldName: form1\[0\].Page1\[0\].(Shout|Copy)\[0\]$/ { f = 1; next } f && /^FieldValue:/ { printf "%s%s", sep, $0; sep = " "; f = 0 }')"
"$bin" fill "$events_hybrid" "$out/none.json" --click form1.Page1.AddRow -o "$out/events_static.pdf" 2> "$out/events_static.err"
# A hybrid form runs its AcroForm document scripts as well as its XFA's.
"$bin" fill "$hybrid_actions" "$out/none.json" -o "$out/hybrid_actions.pdf" 2> /dev/null
expect "fill (hybrid document script)" "FieldValue: doc js" "$("$bin" fields "$out/hybrid_actions.pdf" | tr -d '\r' | awk '/^FieldName: form1\[0\].Page1\[0\].Doc\[0\]$/ { f = 1; next } f && /^FieldValue:/ { print; f = 0 }')"
# Merge modes, data descriptions and the data DOM (XFA 3.3).
printf '{"root.#subform[1].Name": "Bea"}' > "$out/merge.json"
"$bin" fill "$fx/xfa/merge.pdf" "$out/merge.json" -o "$out/merge.pdf" 2> /dev/null
expect "fill (matchTemplate)" "item1 item2 item1 item2 Bea Bea" "$("$bin" fields "$out/merge.pdf" | tr -d '\r' | sed -n 's/^FieldValue: //p' | tr '\n' ' ' | sed 's/ $//')"
printf '{"order.orderid": "A1", "order.customer.phone": "555", "order.customer.email": "w@e", "order.note": "", "order.memo": ""}' > "$out/datadesc.json"
"$bin" fill "$fx/xfa/datadesc.pdf" "$out/datadesc.json" -o "$out/datadesc.pdf" 2> /dev/null
expect "fill (data description)" '<order><orderid>A1</orderid><phone>555</phone><customer custid=""><lastname>Coyote</lastname><email xmlns="urn:mail">w@e</email></customer><note xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance" xsi:nil="true"/></order>' "$("$bin" xfa export "$out/datadesc.pdf" | tr -d '\r' | grep -o '<order>.*</order>')"
"$bin" fill "$fx/xfa/datadom.pdf" "$out/none.json" --click form1.Build -o "$out/datadom.pdf" 2> /dev/null
expect "fill --click (data DOM)" '<Extra><Note>made</Note></Extra><Batch><X>x1</X><X>x2</X></Batch><Copy id="7"><Note>made</Note></Copy></form1>' "$("$bin" xfa export "$out/datadom.pdf" | tr -d '\r' | grep -o '<Extra>.*</form1>')"
grep -q 'cannot be added, removed or moved in a static form' "$out/events_static.err" || fail "fill --click: static form's rows changed"
echo "ok   fill --click (static form)"

# Buttons that submit, print, export or merge again: the events around
# them run, and what would leave the form is noted.
printf '{"form1.Name": "ann"}' > "$out/actions.json"
"$bin" fill "$actions" "$out/actions.json" --click form1.Send -o "$out/actions1.pdf" 2> "$out/actions1.err"
grep -q 'submitting the form (xml) to https://forms.example.com/submit was not done' "$out/actions1.err" || fail "fill --click: submission not noted"
expect "fill --click (submit events)" "<Submitted>submitting ann, done</Submitted>" "$("$bin" xfa export "$out/actions1.pdf" | grep -o '<Submitted>[^<]*</Submitted>')"
"$bin" fill "$actions" "$out/actions.json" --click form1.Export --export-data "$out/exported.xml" -o "$out/actions2.pdf" 2> "$out/actions2.err"
grep -q 'asks to export its data' "$out/actions2.err" || fail "fill --click: exportData not noted"
grep -q '<Name>ann</Name>' "$out/exported.xml" || fail "fill --export-data: data not written"
printf '<form1><Name>Imported</Name></form1>' > "$out/imported.xml"
"$bin" fill "$actions" "$out/none.json" --click form1.Import --import-data "$out/imported.xml" -o "$out/actions4.pdf" 2> /dev/null
expect "fill --import-data" "<Name>Imported</Name>" "$("$bin" xfa export "$out/actions4.pdf" | grep -o '<Name>[^<]*</Name>')"
"$bin" fill "$actions" "$out/none.json" --click form1.Remerge -o "$out/actions3.pdf" 2> /dev/null
expect "fill --click (remerge)" "<Merged>merged again with 2 row(s)</Merged>" "$("$bin" xfa export "$out/actions3.pdf" | grep -o '<Merged>[^<]*</Merged>')"

# What scripts change in how the form looks is kept (restoreState auto)
# and is back when the form opens again.
"$bin" fill "$state" "$out/none.json" --click form1.Change -o "$out/state1.pdf" 2> /dev/null
# (grep -o: the XDP's lines are long, and a pattern that starts with .*
# takes FreeBSD's sed time quadratic in their length.)
sum=$("$bin" xfa export "$out/state1.pdf" --xdp | grep -o '<form checksum="[A-Za-z0-9+/=]*"' | head -n 1 | cut -d'"' -f2)
expect "fill (form state checksum)" 28 "${#sum}"
"$bin" fill "$out/state1.pdf" "$out/actions.json" -o "$out/state2.pdf" 2> /dev/null
expect "fill (form state restored)" "<Seen>hidden, readOnly, 3 choices, kept in the form state</Seen>" "$("$bin" xfa export "$out/state2.pdf" | grep -o '<Seen>[^<]*</Seen>')"
# New data without scripts gets a new checksum: the state is still restored.
printf '{"form1.Name": "bob"}' > "$out/state.json"
"$bin" fill "$out/state2.pdf" "$out/state.json" --no-scripts -o "$out/state3.pdf" 2> /dev/null
"$bin" fill "$out/state3.pdf" "$out/none.json" -o "$out/state4.pdf" 2> /dev/null
expect "fill (form state after new data)" "<Seen>hidden, readOnly, 3 choices, kept in the form state</Seen>" "$("$bin" xfa export "$out/state4.pdf" | grep -o '<Seen>[^<]*</Seen>')"

# Prototypes (use, usehref) and data in XML attributes.
expect "fields (XFA prototypes)" "form1[0].Name[0] form1[0].Email[0] form1[0].Home[0].Street[0] form1[0].Home[0].City[0] form1[0].Work[0].Street[0] form1[0].Work[0].City[0] form1[0].Total[0] form1[0].Customer[0].Id[0] form1[0].Customer[0].Level[0]" "$("$bin" fields "$prototypes" | tr -d '\r' | sed -n 's/^FieldName: //p' | tr '\n' ' ' | sed 's/ $//')"
printf '{"form1.Customer.Id": "C-7"}' > "$out/prototypes.json"
"$bin" fill "$prototypes" "$out/prototypes.json" -o "$out/prototypes.pdf" 2> /dev/null
expect "fill (data attributes)" '<Customer id="C-7" Level="gold"/>' "$("$bin" xfa export "$out/prototypes.pdf" | grep -o '<Customer [^>]*>')"

# Template fragments in other files: read under the PDF's directory or
# --fragments DIR; each file that cannot be read is warned about once.
field_names() { tr -d '\r' | sed -n 's/^FieldName: //p' | tr '\n' ' ' | sed 's/ $//'; }
fragment_fields="form1[0].Name[0] form1[0].Home[0].Street[0] form1[0].Home[0].City[0] form1[0].Home[0].Contact[0].Phone[0] form1[0].Home[0].Contact[0].Email[0] form1[0].Extra[0].Note[0]"
expect "fields (XFA fragments)" "$fragment_fields" "$("$bin" fields "$fragments" 2> "$out/fragments.err" | field_names)"
expect "fields (missing fragment warned once)" "fragments/missing.xdp" "$(tr -d '\r' < "$out/fragments.err" | sed -n "s/.*XFA fragment '\([^']*\)'.*/\1/p" | paste -sd' ' -)"
mkdir -p "$out/elsewhere"
cp "$fragments" "$out/elsewhere/form.pdf"
expect "fields (fragments not found)" "form1[0].Name[0] form1[0].Extra[0].Note[0]" "$("$bin" fields "$out/elsewhere/form.pdf" 2> "$out/fragments.err" | field_names)"
expect "fields (fragments not found warned)" "fragments/lib.xdp fragments/missing.xdp" "$(tr -d '\r' < "$out/fragments.err" | sed -n "s/.*XFA fragment '\([^']*\)'.*/\1/p" | paste -sd' ' -)"
expect "fields --fragments DIR" "$fragment_fields" "$("$bin" fields "$out/elsewhere/form.pdf" --fragments "$fx/xfa" 2> /dev/null | field_names)"
expect "fields - --fragments DIR" "$fragment_fields" "$("$bin" fields - --fragments "$fx/xfa" < "$fragments" 2> /dev/null | field_names)"
grep -q '"path":"form1.Home.Contact.Phone"' <<< "$("$bin" xfa layout "$out/elsewhere/form.pdf" --fragments "$fx/xfa" 2> /dev/null)" || fail "xfa layout --fragments DIR: no fragment field"
# A link inside the fragment root that points outside it is not followed
# (checked on real paths); where ln -s makes no links, this is skipped.
mkdir -p "$out/linked/fragments" "$out/linkout"
cp "$fragments" "$out/linked/form.pdf"
cp "$fx/xfa/fragments/lib.xdp" "$out/linkout/lib.xdp"
mkdir -p "$out/linkout/parts" && cp "$fx/xfa/fragments/parts/contact.xdp" "$out/linkout/parts/contact.xdp"
if ln -s "../../linkout/lib.xdp" "$out/linked/fragments/lib.xdp" 2> /dev/null && [ -L "$out/linked/fragments/lib.xdp" ] &&
	ln -s "../../linkout/parts" "$out/linked/fragments/parts" 2> /dev/null; then
	expect "fields (link out of the fragment root)" "form1[0].Name[0] form1[0].Extra[0].Note[0]" "$("$bin" fields "$out/linked/form.pdf" 2> "$out/linked.err" | field_names)"
	grep -q "XFA fragment 'fragments/lib.xdp' is a link under .* to a file outside it" "$out/linked.err" || fail "fields: no note for a link out of the fragment root"
	expect "fields --fragments (link inside the root)" "$fragment_fields" "$("$bin" fields "$out/linked/form.pdf" --fragments "$out" 2> /dev/null | field_names)"
else
	echo "skip fields (link out of the fragment root): no symbolic links here"
fi
# The pdftk syntax: fragments DIR.
printf '{"form1.Home.Street": "2 High St"}' > "$out/street.json"
"$bin" pdftk "$out/elsewhere/form.pdf" fill_form "$out/street.json" output "$out/pk_frag.pdf" fragments "$fx/xfa" 2> /dev/null
grep -q '<Street>2 High St</Street>' <<< "$("$bin" xfa export "$out/pk_frag.pdf")" || fail "pdftk fill_form fragments DIR: the fragment's field was not filled"
echo "ok   pdftk fragments DIR"

# XFA-only forms are laid out from their template: render and flatten
# draw the form's pages instead of its "Please wait..." page.
"$bin" render "$fx/xfa/layout-flow.pdf" --dpi 20 -o "$out/xfa_render_%d.png" 2> /dev/null
expect "render (XFA-only pages)" 3 "$(find "$out" -name 'xfa_render_*.png' | wc -l | tr -d ' ')"
"$bin" -density 20 "${dynamic}[0]" "$out/xfa_convert.png" 2> /dev/null
expect "convert (XFA-only)" 89504e470d0a1a0a "$(od -An -tx1 -N8 "$out/xfa_convert.png" | tr -d ' \r\n')"
expect "xfa layout" 3 "$("$bin" xfa layout "$fx/xfa/layout-flow.pdf" | grep -c '"pageArea"')"
# Blank pages for occur minimums and duplex parity; text split over pages.
expect "xfa layout (blank pages)" 2 "$("$bin" xfa layout "$fx/xfa/layout-duplex.pdf" | grep -c '"blank":true')"
"$bin" flatten "$fx/xfa/layout-split.pdf" -o "$out/split_flat.pdf" 2> /dev/null
expect "flatten (XFA split text)" 1 "$("$bin" text "$out/split_flat.pdf" | grep -c 'Remark line 7')"
"$bin" flatten "$dynamic" -o "$out/dynamic_flat.pdf" 2> /dev/null
flat_text=$("$bin" text "$out/dynamic_flat.pdf")
grep -q 'Full name' <<< "$flat_text" || fail "flatten (XFA-only): captions not drawn"
if grep -q 'Please wait' <<< "$flat_text"; then fail "flatten (XFA-only): placeholder page kept"; fi
if "$bin" xfa export "$out/dynamic_flat.pdf" > /dev/null 2>&1; then fail "flatten (XFA-only): XFA kept"; fi
echo "ok   flatten (XFA-only)"
"$bin" fill "$dynamic" "$out/dyn.json" --flatten -o "$out/dynamic_fill_flat.pdf" 2> /dev/null
grep -q 'Grace Hopper' <<< "$("$bin" text "$out/dynamic_fill_flat.pdf")" || fail "fill --flatten (XFA-only): value not drawn"
echo "ok   fill --flatten (XFA-only)"
"$bin" "$out/dynamic_filled.pdf" output "$out/dynamic_pdftk_flat.pdf" flatten 2> /dev/null
grep -q 'Grace Hopper' <<< "$("$bin" text "$out/dynamic_pdftk_flat.pdf")" || fail "pdftk flatten (XFA-only): value not drawn"
echo "ok   pdftk flatten (XFA-only)"
# AcroForm JavaScript: calculations in /CO order, formats, keystroke and
# validate scripts, and the actions that are never performed.
printf '{"qty1": "3", "price1": "12.5", "qty2": "2", "price2": "1,000.25"}' > "$out/invoice.json"
"$bin" fill "$invoice" "$out/invoice.json" -o "$out/invoice_filled.pdf" 2> "$out/invoice.err"
invoice_fields=$("$bin" fields "$out/invoice_filled.pdf" | tr -d '\r')
grep -q 'FieldValue: 2364.08' <<< "$invoice_fields" || fail "fill: AcroForm total not calculated"
grep -q 'FieldValue: 1000.25' <<< "$invoice_fields" || fail "fill: AcroForm keystroke script did not read the price"
"$bin" flatten "$out/invoice_filled.pdf" -o "$out/invoice_flat.pdf"
grep -qF "Total \$2,364.08" <<< "$("$bin" text "$out/invoice_flat.pdf")" || fail "fill: AcroForm format not drawn"
grep -q 'scripts set 5 field(s)' "$out/invoice.err" || fail "fill: AcroForm script notes missing"
echo "ok   fill (AcroForm calculations and formats)"

printf '{"a": "5"}' > "$out/calc_order.json"
"$bin" fill "$calc_order" "$out/calc_order.json" -o "$out/calc_order.pdf" 2> /dev/null
expect "fill (AcroForm calculation order)" "5 11 10 110" "$("$bin" fields "$out/calc_order.pdf" | tr -d '\r' | sed -n 's/^FieldValue: //p' | tr '\n' ' ' | sed 's/ $//')"
"$bin" fill "$calc_order" "$out/calc_order.json" --no-scripts -o "$out/calc_order_plain.pdf" 2> "$out/calc_order_plain.err"
expect "fill --no-scripts (AcroForm)" "5" "$("$bin" fields "$out/calc_order_plain.pdf" | tr -d '\r' | sed -n 's/^FieldValue: //p' | tr '\n' ' ' | sed 's/ $//')"
[ ! -s "$out/calc_order_plain.err" ] || fail "fill --no-scripts: AcroForm notes printed"

printf '{"date": "3/5/2024", "phone": "5551234567", "rate": "0.075", "age": "130", "code": "abc", "agree": true}' > "$out/formats.json"
"$bin" fill "$formats" "$out/formats.json" -o "$out/formats_filled.pdf" 2> "$out/formats.err"
grep -q "warning: age: '130' was rejected by its validate script (Invalid value: must be greater than or equal to 0 and less than or equal to 120.)" "$out/formats.err" || fail "fill: AcroForm validate rejection not reported"
grep -q "warning: code: 'abc' was rejected by its keystroke script (Use capital letters only.)" "$out/formats.err" || fail "fill: AcroForm keystroke rejection not reported"
grep -q "submitForm (https://example.com/submit) was not performed" "$out/formats.err" || fail "fill: submitForm not reported"
"$bin" flatten "$out/formats_filled.pdf" -o "$out/formats_flat.pdf"
formats_text=$("$bin" text "$out/formats_flat.pdf" | tr -d '\r')
grep -q '(555) 123-4567' <<< "$formats_text" || fail "fill: AFSpecial_Format not drawn"
grep -q 'Rate 7.5%' <<< "$formats_text" || fail "fill: AFPercent_Format not drawn"
grep -q 'Agreement agreed' <<< "$formats_text" || fail "fill: check box mouse-up script not run"
if grep -q 'FieldValue: 130' <<< "$("$bin" fields "$out/formats_filled.pdf")"; then fail "fill: rejected value set"; fi
echo "ok   fill (AcroForm keystroke and validate scripts)"

"$bin" "$calc_order" fill_form "$out/calc_order.json" output "$out/calc_order_pdftk.pdf"
expect "pdftk fill_form (AcroForm scripts)" "5 11 10 110" "$("$bin" fields "$out/calc_order_pdftk.pdf" | tr -d '\r' | sed -n 's/^FieldValue: //p' | tr '\n' ' ' | sed 's/ $//')"

# A fill is not interactive: an alert's answer is its first button (Yes),
# or the one --answers gives; scripts see the file's name, not its folder.
mkdir -p "$out/forms dir"
cp "$acro_events" "$out/forms dir/My Form.pdf"
printf '{"email": "bob"}' > "$out/acro_events.json"
"$bin" fill "$out/forms dir/My Form.pdf" "$out/acro_events.json" -o "$out/events_yes.pdf" 2> "$out/events_yes.err"
grep -q "Keep it? (answered Yes)" "$out/events_yes.err" || fail "fill: alert not answered Yes"
events_fields=$("$bin" fields "$out/events_yes.pdf" | tr -d '\r')
grep -q '^FieldValue: bob$' <<< "$events_fields" || fail "fill: value kept with Yes not set"
grep -q '^FieldValue: My Form.pdf$' <<< "$events_fields" || fail "fill: documentFileName is not the file's name"
"$bin" fill "$acro_events" "$out/acro_events.json" --answers '["No"]' -o "$out/events_no.pdf" 2> "$out/events_no.err"
grep -qF "rejected by its validate script ('bob' has no @. Keep it? (answered No))" "$out/events_no.err" || fail "fill --answers: No not taken"
if grep -q '^FieldValue: bob$' <<< "$("$bin" fields "$out/events_no.pdf" | tr -d '\r')"; then fail "fill --answers: rejected value set"; fi
echo "ok   fill (AcroForm alerts, --answers, file name)"

# Signatures (made by pyHanko); a changed byte breaks one.
"$bin" signatures "$sign/pyhanko-two.pdf" --trust "$sign/ca.pem" | tr -d '\r' > "$out/sigs.txt"
expect signatures "2 signature field(s), 2 signed, 0 broken" "$(tail -n 1 "$out/sigs.txt")"
expect "signatures trust" 2 "$(grep -c '^  Trust: *ok' "$out/sigs.txt")"
cp "$sign/pyhanko-rsa.pdf" "$out/tampered.pdf"
printf 'X' | dd of="$out/tampered.pdf" bs=1 seek=300 conv=notrunc 2> /dev/null
if "$bin" signatures "$out/tampered.pdf" > "$out/tampered.txt" 2>&1; then fail "signatures: tampered file passed"; fi
grep -q '^  Integrity: *failed' <<< "$(tr -d '\r' < "$out/tampered.txt")" || fail "signatures: tampering not reported"
echo "ok   signatures tampered"

# Revocation data in the document (offline): good, revoked after the
# time stamp (valid), revoked before it (invalid, exit status 1).
"$bin" signatures "$sign/revocation-archival.pdf" --no-system-trust --trust "$sign/ca.pem" | tr -d '\r' > "$out/rev.txt"
grep -q '^  Revocation: *ok - not revoked at 2026-11-01 10:00:00 UTC (signature time stamp)' "$out/rev.txt" || fail "revocation: good not reported"
grep -q '^ *Revocable Signer: good (OCSP, from the document' "$out/rev.txt" || fail "revocation: certificate line"
"$bin" signatures "$sign/revocation-dss.pdf" --no-system-trust --trust "$sign/ca.pem" | tr -d '\r' > "$out/rev-dss.txt"
grep -q '^  Revocation: *ok - .*the signature stays valid' "$out/rev-dss.txt" || fail "revocation: DSS"
if "$bin" signatures "$sign/revocation-revoked.pdf" --no-system-trust --trust "$sign/ca.pem" > "$out/rev-bad.txt" 2>&1; then
	fail "revocation: a revoked certificate passed"
fi
grep -q '^  Revocation: *failed - .Revoked Signer. was revoked on 2026-06-01' <<< "$(tr -d '\r' < "$out/rev-bad.txt")" || fail "revocation: revoked not reported"
json=$("$bin" signatures "$sign/revocation-revoked.pdf" --no-system-trust --trust "$sign/ca.pem" --json 2> /dev/null || true)
for field in '"revoked": true' '"revocation": {' '"status": "failed"' '"timeTrusted": true' '"status": "revoked"' '"source": "document"' '"revokedAt": "2026-06-01T00:00:00Z"'; do
	grep -qF "$field" <<< "$json" || fail "revocation JSON: $field missing"
done
expect "revocation not checked" 1 "$("$bin" signatures "$sign/pyhanko-rsa.pdf" --trust "$sign/ca.pem" | tr -d '\r' | grep -c '^  Revocation: *unknown - not checked (no revocation data; use --online)')"
echo "ok   signatures revocation"

# Without --field the only empty field (Approval) is signed; --page makes a new one.
"$bin" sign "$sign/unsigned.pdf" --cert "$sign/signer-ec.pem" --chain "$sign/intermediate.pem" \
	--key "$(testkey signer-ec.key)" --reason Smoke -o "$out/signed1.pdf"
"$bin" sign "$out/signed1.pdf" --rect '300 50 200 60' --page 1 --cert "$sign/signer-rsa.pem" \
	--key "$(testkey signer-rsa.key)" --name 'Smoke Test' -o "$out/signed2.pdf"
"$bin" signatures "$out/signed2.pdf" --trust "$sign/ca.pem" | tr -d '\r' > "$out/signed.txt"
expect sign "2 signature field(s), 2 signed, 0 broken" "$(tail -n 1 "$out/signed.txt")"
expect "sign integrity" 2 "$(grep -c '^  Integrity: *ok' "$out/signed.txt")"
expect "sign earlier signature" 1 "$(grep -c '^  Coverage: *warning.*1 incremental update' "$out/signed.txt")"
expect "sign the empty field" "Signature field: Approval (page 1)" "$(head -n 1 "$out/signed.txt")"
# Without trusted roots (a system with no root store) the chain is still
# named, from the signature's certificates.
json=$("$bin" signatures "$out/signed1.pdf" --no-system-trust --json 2> /dev/null | tr -d '\r\n' | tr -s ' ' || true)
grep -qF '"trust": { "status": "unknown", "message": "no trusted root certificates given", "chain": [ "O=pdftools tests, CN=Grace Hopper", "O=pdftools tests, CN=pdftools Test Intermediate" ] }' <<< "$json" || fail "signatures without roots: no chain: $json"
echo "ok   signatures without roots"

# Password-protected keys: PKCS #12 (OpenSSL 3 and legacy) and encrypted
# PEM, the password from the environment or a file, never the command line.
# The test keys and pyhanko-encrypted.pdf have the password
# tests/fixtures/sign/make.sh gives them. The wrong passwords and the
# time-stamp login the checks send are made up on each run, so that no
# credential-like value is written in this script.
fixture_pw=secret
made_up() { printf '%s-%s-%s' "$1" "$$" "$RANDOM"; }
bad_key_pw=$(made_up key)
bad_doc_pw=$(made_up doc)
tsa_pw=$(made_up tsa)
PDFTOOLS_SMOKE_PW=$fixture_pw "$bin" sign "$sign/unsigned.pdf" --key "$sign/signer-ec.p12" --key-password-env PDFTOOLS_SMOKE_PW -o "$out/p12.pdf"
expect "sign PKCS#12" 1 "$("$bin" signatures "$out/p12.pdf" --trust "$sign/ca.pem" | tr -d '\r' | grep -c "^  Trust: *ok - chain to trusted root 'pdftools Test CA'")"
printf '%s\n' "$fixture_pw" > "$out/key-pw.txt"
"$bin" sign "$sign/unsigned.pdf" --key "$sign/signer-legacy.p12" --key-password-file "$out/key-pw.txt" -o "$out/p12-legacy.pdf"
"$bin" sign "$sign/unsigned.pdf" --key "$(testkey encrypted-rsa-aes128.key)" --cert "$sign/signer-rsa.pem" --key-password-file "$out/key-pw.txt" -o "$out/enc-key.pdf"
for f in p12-legacy enc-key; do
	expect "sign $f" "1 signature field(s), 1 signed, 0 broken" "$("$bin" signatures "$out/$f.pdf" --trust "$sign/ca.pem" | tr -d '\r' | tail -n 1)"
done
printf 'Secret\n' > "$out/key-bad.txt"
if "$bin" sign "$sign/unsigned.pdf" --key "$sign/signer-ec.p12" --key-password-file "$out/key-bad.txt" -o "$out/no.pdf" < /dev/null 2> "$out/key-bad.log"; then fail "sign: a wrong key password passed"; fi
grep -q 'wrong password' "$out/key-bad.log" || fail "sign: wrong password not reported"
if "$bin" sign "$sign/unsigned.pdf" --key "$sign/signer-ec.p12" -o "$out/no.pdf" < /dev/null 2> "$out/key-none.log"; then fail "sign: a PKCS#12 file without a password passed"; fi
echo "ok   sign with protected keys"

# Changes after a certification (DocMDP) or a field lock (FieldMDP).
mdp_check() { # name fixture exit-status pattern
	local rc=0
	"$bin" signatures "$sign/$2" --trust "$sign/ca.pem" > "$out/mdp.txt" 2>&1 || rc=$?
	expect "$1 exit status" "$3" "$rc"
	grep -q "$4" <<< "$(tr -d '\r' < "$out/mdp.txt")" || fail "$1: '$4' not reported"
}
mdp_check "certified P=2, filled in" mdp-p2-fill.pdf 0 '^  Changes: *ok - changed since signing in ways the certification permits'
mdp_check "certified P=2, rotated" mdp-p2-rotate.pdf 1 '^  Changes: *failed - the document was modified in a way the certification does not permit (it allows form filling and signing): page 1 rotated'
mdp_check "certified P=2, commented" mdp-p2-annot.pdf 1 'page 1: a comment added'
mdp_check "certified P=3, commented" mdp-p3-annot.pdf 0 '^  Changes: *ok'
mdp_check "certified P=1, time stamped" mdp-p1-timestamp.pdf 0 '^  Changes: *ok - since signing, only validation data'
mdp_check "field lock" mdp-lock.pdf 1 '^  Changes: *failed - a field locked by this signature changed: Name'
mdp_check "field lock, other field" mdp-lock-other.pdf 0 '^  Locks: *the fields Name'
json=$("$bin" signatures "$sign/mdp-p2-rotate.pdf" --trust "$sign/ca.pem" --json 2> /dev/null || true)
for field in '"modifications": {' '"level": "other"' '"permitted": "formFilling"' '"notPermitted": [' '"page 1 rotated"'; do
	grep -qF "$field" <<< "$json" || fail "modifications JSON: $field missing"
done
echo "ok   signatures changes after signing"

# Signatures that verify on documents that are not what was signed, and
# forged, weak or misattributed ones (tests/fixtures/sign/make_attacks.sh).
for f in repair objstm encrypt root-swap xref-quirk rollback dangling sigdict forged-ts weak-rsa512 esscert no-content-type; do
	if "$bin" signatures "$sign/attack/attack-$f.pdf" --trust "$sign/ca.pem" --no-system-trust > "$out/attack.txt" 2>&1; then
		fail "signatures: attack-$f.pdf passed: $(cat "$out/attack.txt")"
	fi
	if grep -q '^  Changes: *ok - no changes since signing' <<< "$(tr -d '\r' < "$out/attack.txt")"; then fail "signatures: attack-$f.pdf unchanged"; fi
done
"$bin" signatures "$sign/attack/attack-certified.pdf" --trust "$sign/ca.pem" --no-system-trust > "$out/attack.txt" 2>&1 || fail "signatures: the unattacked certification failed"
expect "signatures weak RSA" 1 "$("$bin" signatures "$sign/attack/attack-weak-rsa1024.pdf" --trust "$sign/ca.pem" --no-system-trust | tr -d '\r' | grep -c '^  Integrity: *warning - .*an RSA key of 1024 bits, which is weak')"
expect "signatures SHA-1" 1 "$("$bin" signatures "$sign/openssl-sha1.pdf" --trust "$sign/ca.pem" --no-system-trust | tr -d '\r' | grep -c '^  Integrity: *warning - .*SHA-1, which is weak')"
echo "ok   signatures attacks"

# Online checks contact no local address a document names, unless
# allowed: a second server on port 18081 logs what reaches it.
grep -q -- '--online-private' <<< "$("$bin" serve --help)" || fail "serve: no --online-private"
if ! curl -s -o /dev/null "http://127.0.0.1:18081/" 2> /dev/null; then
	: > "$out/probe.log"
	"$bin" serve --host 127.0.0.1 --port 18081 > "$out/probe.log" 2>&1 &
	probe=$!
	for _ in $(seq 1 100); do
		curl -s -o /dev/null "http://127.0.0.1:18081/api/version" && break
		sleep 0.1
	done
	"$bin" signatures "$sign/attack/attack-ssrf.pdf" --trust "$sign/ca.pem" --no-system-trust --online > "$out/ssrf.txt" 2>&1 || true
	# The server logs a request after answering it: give a slow one time.
	sleep 1
	if grep -q 'probe' "$out/probe.log"; then kill $probe; fail "signatures --online: a local address was contacted: $(cat "$out/probe.log")"; fi
	grep -q 'the online check failed for 127.0.0.1' "$out/ssrf.txt" || { kill $probe; fail "signatures --online: no refusal in $(cat "$out/ssrf.txt")"; }
	"$bin" signatures "$sign/attack/attack-ssrf.pdf" --trust "$sign/ca.pem" --no-system-trust --online --online-private > "$out/ssrf-private.txt" 2>&1 || true
	for _ in $(seq 1 100); do
		grep -q 'ocsp-probe' "$out/probe.log" && break
		sleep 0.1
	done
	grep -q 'ocsp-probe' "$out/probe.log" || { kill $probe; fail "signatures --online-private: the local CA was not asked: $(cat "$out/ssrf-private.txt") (server: $(cat "$out/probe.log"))"; }
	kill $probe
	wait $probe 2> /dev/null || true
	echo "ok   signatures online addresses"
else
	echo "skip signatures online addresses (port 18081 in use)"
fi

# Page content: list, retype, delete and move what a page draws.
listing=$("$bin" content "$content" | tr -d '\r')
grep -q '^  l3 LiberationSans-Bold 18.0pt: Example Health Plan$' <<< "$listing" || fail "content: title line not listed"
expect "content list" "o0 group [40.0 712.0 120.0 768.0]" "$(head -1 <<< "$listing")"
"$bin" content "$content" --set-text l3 'Example Health Plan 2027 (draft)' -o "$out/content-text.pdf" 2> "$out/content-text.log"
grep -q 'Helvetica-Bold' "$out/content-text.log" || fail "content --set-text: the standard font was not reported"
text_after=$("$bin" text "$out/content-text.pdf" --pages 1)
grep -q 'Example Health Plan 2027 (draft)' <<< "$text_after" || fail "content --set-text: new text not extracted"
grep -q 'Service Request' <<< "$text_after" || fail "content --set-text: the next line is gone"
"$bin" content "$content" --delete l5,o25 -o "$out/content-del.pdf"
if grep -q 'Order Form' <<< "$("$bin" text "$out/content-del.pdf" --pages 1)"; then fail "content --delete: line kept"; fi
expect "content --delete" 0 "$("$bin" content "$out/content-del.pdf" | grep -c ' image \[500')"
"$bin" content "$content" --move o0 100 -10 -o "$out/content-move.pdf"
expect "content --move" "o0 group [140.0 702.0 220.0 758.0]" "$("$bin" content "$out/content-move.pdf" | head -1 | tr -d '\r')"
echo "ok   content"

# pdftk command lines
"$bin" "$book" cat 1-3 output "$out/cat.pdf"
expect "pdftk cat" 3 "$(pages "$out/cat.pdf")"

"$bin" A="$book" B="$letter" cat B A2-end output "$out/handles.pdf"
expect "pdftk handles" 10 "$(pages "$out/handles.pdf")"

"$bin" - cat 2 output - < "$book" > "$out/stdio.pdf"
expect "pdftk stdin/stdout" 1 "$(pages "$out/stdio.pdf")"

"$bin" "$form" generate_fdf output "$out/form.fdf"
LC_ALL=C sed 's|/V ()|/V (Grace Hopper)|' "$out/form.fdf" > "$out/fill.fdf"
"$bin" "$form" fill_form - output - flatten < "$out/fill.fdf" > "$out/fdf_filled.pdf"
grep -q 'Grace Hopper' <<< "$("$bin" text "$out/fdf_filled.pdf")" || fail "pdftk fill_form: value not in text"
echo "ok   pdftk fill_form"

"$bin" "$hybrid" fill_form "$out/xfa.json" output "$out/hybrid_pdftk.pdf"
grep -q '<Name>Ada Lovelace</Name>' <<< "$("$bin" xfa export "$out/hybrid_pdftk.pdf")" || fail "pdftk fill_form: XFA data not updated"
"$bin" "$hybrid" fill_form "$out/xfa.json" output "$out/hybrid_pdftk_drop.pdf" drop_xfa
if "$bin" xfa export "$out/hybrid_pdftk_drop.pdf" > /dev/null 2>&1; then fail "pdftk drop_xfa: XFA kept"; fi
echo "ok   pdftk fill_form (XFA)"

# Passwords from the environment or a file instead of the command line
# (made up on each run). A decrypted file is its owner's only.
doc_pw=$(made_up doc)
printf '%s\n' "$doc_pw" > "$out/doc-pw.txt"
PDFTOOLS_SMOKE_DOC_PW=$doc_pw "$bin" encrypt "$book" -o "$out/enc-env.pdf" --user-env PDFTOOLS_SMOKE_DOC_PW
expect "encrypt --user-env, info --password-file" 10 "$("$bin" info "$out/enc-env.pdf" --password-file "$out/doc-pw.txt" | tr -d '\r' | sed -n 's/^Pages: //p')"
"$bin" encrypt "$book" -o "$out/enc-file.pdf" --user-file "$out/doc-pw.txt" --owner-file "$out/doc-pw.txt"
PDFTOOLS_SMOKE_DOC_PW=$doc_pw "$bin" decrypt "$out/enc-file.pdf" --password-env PDFTOOLS_SMOKE_DOC_PW -o "$out/dec-env.pdf"
expect "encrypt --user-file, decrypt --password-env" 10 "$(pages "$out/dec-env.pdf")"
if "$bin" info "$out/enc-env.pdf" --password-env PDFTOOLS_SMOKE_UNSET > /dev/null 2>&1; then fail "--password-env: an unset variable passed"; fi
case "$(uname -s)" in
MINGW* | MSYS* | CYGWIN*) ;;
*) [ -n "$(find "$out/dec-env.pdf" -perm 0600)" ] || fail "decrypt: the output is not its owner's only" ;;
esac

# pdftk's PROMPT asks on the terminal: without one it fails, and does not
# encrypt with the password "PROMPT". A password without encrypt_* is AES-256.
if "$bin" "$letter" output "$out/prompt.pdf" user_pw PROMPT < /dev/null 2> "$out/prompt.log"; then fail "pdftk user_pw PROMPT: passed without a terminal"; fi
grep -q 'user_pw PROMPT asks for the password on the terminal' "$out/prompt.log" || fail "pdftk user_pw PROMPT: no error"
[ ! -e "$out/prompt.pdf" ] || fail "pdftk user_pw PROMPT: output written"
if "$bin" "$letter" input_pw PROMPT cat output "$out/prompt.pdf" < /dev/null 2> /dev/null; then fail "pdftk input_pw PROMPT: passed without a terminal"; fi
"$bin" "$letter" output "$out/pdftk-enc.pdf" owner_pw "$doc_pw"
grep -aq '/AESV3' "$out/pdftk-enc.pdf" || fail "pdftk owner_pw: not AES-256"
echo "ok   pdftk PROMPT and encryption"

# Unpacking never replaces a file unless asked to (--force, pdftk's
# dont_ask); a refused unpack writes nothing.
mkdir -p "$out/att" "$out/unpacked"
printf 'attached\n' > "$out/att/.bashrc"
printf 'notes\n' > "$out/att/notes.txt"
"$bin" attach "$letter" "$out/att/.bashrc" "$out/att/notes.txt" -o "$out/dotfile.pdf"
printf '# mine\n' > "$out/unpacked/.bashrc"
if "$bin" unpack "$out/dotfile.pdf" -d "$out/unpacked" 2> "$out/unpack.log"; then fail "unpack: replaced an existing file"; fi
grep -q 'exists already' "$out/unpack.log" || fail "unpack: no error for an existing file"
expect "unpack keeps existing files" "# mine|no" "$(tr -d '\r' < "$out/unpacked/.bashrc")|$([ -e "$out/unpacked/notes.txt" ] && echo yes || echo no)"
if "$bin" "$out/dotfile.pdf" unpack_files output "$out/unpacked" 2> /dev/null; then fail "pdftk unpack_files: replaced an existing file"; fi
"$bin" "$out/dotfile.pdf" unpack_files output "$out/unpacked" dont_ask
expect "pdftk unpack_files dont_ask" "attached" "$(tr -d '\r' < "$out/unpacked/.bashrc")"
printf '# mine\n' > "$out/unpacked/.bashrc"
"$bin" unpack "$out/dotfile.pdf" -d "$out/unpacked" --force > /dev/null
expect "unpack --force" "attached|notes" "$(tr -d '\r' < "$out/unpacked/.bashrc")|$(tr -d '\r' < "$out/unpacked/notes.txt")"

# convert command lines
"$bin" - -alpha off pdf:- < "$fx/images/go/go_rgba.png" > "$out/sig.pdf"
expect "convert stdin" 1 "$(pages "$out/sig.pdf")"

"$bin" "$fx/images/jpeg/gs_rgb.jpg" "$out/photo.pdf"
expect "convert image" 1 "$(pages "$out/photo.pdf")"

"$bin" convert "$fx/images/raster/g89_trans.gif" "$fx/images/raster/b32_alpha.bmp" \
    "$fx/images/raster/t_g4.tif" "$fx/images/raster/t_jpeg.tif" -o "$out/raster.pdf"
expect "convert gif bmp tiff" 4 "$(pages "$out/raster.pdf")"

# Rendering: PNG signature and IHDR size (US Letter at 50 dpi is 425x550).
png_head() { od -An -tx1 -N24 "$1" | tr -d ' \r\n'; }
letter50=89504e470d0a1a0a0000000d49484452000001a900000226
"$bin" render "$fx/render/vector.pdf" --pages 2 --dpi 50 -o "$out/render.png"
expect "render" "$letter50" "$(png_head "$out/render.png")"
"$bin" -density 50 "$fx/render/vector.pdf[0]" "$out/convert-render.png"
expect "convert pdf to png" "$letter50" "$(png_head "$out/convert-render.png")"

# pdfjam command lines
"$bin" --paper letterpaper --scale 0.3 --offset '1cm 2cm' "$out/sig.pdf" --outfile "$out/scaled.pdf"
expect "pdfjam scale" "Page 1: 612.00 x 792.00 pt" "$("$bin" info "$out/scaled.pdf" | tr -d '\r' | grep '^Page 1:')"

"$bin" --nup 2x1 --landscape "$book" --outfile "$out/nup.pdf"
expect "pdfjam nup" 5 "$(pages "$out/nup.pdf")"

"$bin" "$letter" background "$out/scaled.pdf" output "$out/signed.pdf"
expect "pdftk background" 1 "$(pages "$out/signed.pdf")"

# serve --password-file opens a preloaded encrypted file. Its log exists
# before the server starts, as below.
: > "$out/serve-pw.log"
"$bin" serve --host 127.0.0.1 --port 0 --quiet --password-file "$out/doc-pw.txt" "$out/enc-env.pdf" > "$out/serve-pw.log" 2>&1 &
pw_server=$!
trap 'kill $pw_server 2>/dev/null || true' EXIT
for _ in $(seq 1 100); do
	grep -q 'running at' "$out/serve-pw.log" && break
	sleep 0.1
done
kill $pw_server 2>/dev/null || true
wait $pw_server 2>/dev/null || true
grep -q 'loaded .*enc-env.pdf (id ' "$out/serve-pw.log" || fail "serve --password-file: '$(cat "$out/serve-pw.log")'"
echo "ok   serve --password-file"

# Web server, on a free port that it picks and prints. The log exists
# before the loop reads it: the server's shell creates it only once it runs.
: > "$out/serve.log"
"$bin" serve --host 127.0.0.1 --port 0 --quiet > "$out/serve.log" 2>&1 &
server=$!
trap 'kill $server 2>/dev/null || true' EXIT
port=
for _ in $(seq 1 100); do
	port=$(tr -d '\r' < "$out/serve.log" | sed -n 's|.*running at http://[^ ]*:\([0-9][0-9]*\)/.*|\1|p')
	[ -n "$port" ] && break
	sleep 0.1
done
[ -n "$port" ] || fail "serve: no port in '$(cat "$out/serve.log")'"
url="http://127.0.0.1:$port"
status() { curl -s -o /dev/null -w '%{http_code}' "$@"; }
# The first string member $1 of the JSON on stdin. The members go on lines
# of their own first: on the whole reply, a pattern that starts with .*
# takes FreeBSD's sed time quadratic in the reply's length, seconds for an
# upload's 20 KB reply and minutes under emulation.
json_str() { tr ',' '\n' | tr '{' '\n' | sed -n "s/^\"$1\":\"\([^\"]*\)\".*/\1/p" | sed -n 1p; }
for _ in $(seq 1 100); do
	curl -sf "$url/api/version" > /dev/null && break
	sleep 0.1
done
grep -q '"pdftools"' <<< "$(curl -sf "$url/api/version")" || fail "serve: /api/version"
for path in / /docs; do
	code=$(curl -s -o /dev/null -w '%{http_code}' "$url$path")
	expect "serve GET $path" 200 "$code"
done
# HEAD requests with a body header once stopped the server.
curl -s -m 10 -o /dev/null -I -H 'Content-Length: 0' "$url/api/version" || true
curl -s -m 10 -o /dev/null -I -H 'Transfer-Encoding: chunked' "$url/" || true
grep -q '"pdftools"' <<< "$(curl -sf "$url/api/version")" || fail "serve: HEAD with a body header stopped the server"
echo "ok   serve HEAD with a body header"
id=$(curl -sf --data-binary "@$book" "$url/api/docs?name=book.pdf" | json_str id)
[ -n "$id" ] || fail "serve: upload returned no id"
curl -sf -H 'Content-Type: application/json' -d '{"op":"delete","pages":[0,1]}' "$url/api/docs/$id/ops" > /dev/null
curl -sf "$url/api/docs/$id/pdf" -o "$out/served.pdf"
expect "serve edit" 8 "$(pages "$out/served.pdf")"
curl -sf "$url/api/docs/$id/render?page=0&dpi=50" -o "$out/served.png"
expect "serve render" 89504e470d0a1a0a "$(od -An -tx1 -N8 "$out/served.png" | tr -d ' \r\n')"
id=$(curl -sf --data-binary "@$sign/pyhanko-rsa.pdf" "$url/api/docs?name=signed.pdf" | json_str id)
sigjson=$(curl -sf "$url/api/docs/$id/signatures")
grep -q '"integrity":{"status":"ok"' <<< "$sigjson" || fail "serve: signatures"
grep -q '"revocation":{"status":"unknown","message":"not checked (no revocation data; use --online)"' <<< "$sigjson" || fail "serve: signatures revocation"
grep -q '^{"version":1,"edited":false,"rewritten":false,"decrypted":false,"needs_password":false,"online":false,"signatures":\[' <<< "$sigjson" || fail "serve: signatures state"
grep -q '"ltv":{"dss":false,"vri":false}' <<< "$sigjson" || fail "serve: signatures LTV"
# Online: the test CA is not a trusted root here, so its CAs are not asked.
sigjson=$(curl -sf "$url/api/docs/$id/signatures?online=1")
grep -q '"online":true' <<< "$sigjson" || fail "serve: signatures online"
grep -q '"message":"not checked (no revocation data in the document; the CAs are asked only about chains to a trusted root)"' <<< "$sigjson" || fail "serve: signatures online revocation"
echo "ok   serve signatures"

# Signing in the editor. Keys and certificates go as base64 in JSON.
b64() { base64 < "$1" | tr -d '\r\n'; }
sign_body() { # file key cert [more JSON members]
	printf '{"key":"%s","cert":"%s"%s}' "$(b64 "$2")" "$(b64 "$3")" "${4:-}" > "$1"
}
sign_req() { # id body-file; the reply goes to $out/sign-reply.json
	curl -s -o "$out/sign-reply.json" -w '%{http_code}' -H 'Content-Type: application/json' --data-binary "@$2" "$url/api/docs/$1/sign"
}
reply_code() { json_str code < "$out/sign-reply.json"; }
rsa_key=$(testkey signer-rsa.key)
sid=$(curl -sf --data-binary "@$sign/unsigned.pdf" "$url/api/docs?name=unsigned.pdf" | json_str id)
[ -n "$sid" ] || fail "serve sign: upload returned no id"
grep -q '"signatures":{"fields":1,"signed":0,"timestamps":0}' <<< "$(curl -sf "$url/api/docs/$sid")" || fail "serve sign: signature counts"
expect "serve unsigned report" '{"version":1,"edited":false,"rewritten":false,"decrypted":false,"needs_password":false,"online":false,"signatures":[{"field":"Approval","page":0,"visible":true,"signed":false}]}' \
	"$(curl -sf "$url/api/docs/$sid/signatures")"
# Refusals, each with its code; the document stays as it was.
printf '{"cert":"%s"}' "$(b64 "$sign/signer-rsa.pem")" > "$out/sign-nokey.json"
expect "serve sign without a key" "400 MissingKey" "$(sign_req "$sid" "$out/sign-nokey.json") $(reply_code)"
sign_body "$out/sign-mismatch.json" "$(testkey signer-ec.key)" "$sign/signer-rsa.pem"
expect "serve sign with another key" "422 KeyDoesNotMatchCertificate" "$(sign_req "$sid" "$out/sign-mismatch.json") $(reply_code)"
sign_body "$out/sign-encrypted.json" "$(testkey encrypted.key)" "$sign/signer-ec.pem"
expect "serve sign encrypted key" "422 KeyPasswordRequired" "$(sign_req "$sid" "$out/sign-encrypted.json") $(reply_code)"
printf '{"key":"%s","key_password":"%s"}' "$(b64 "$sign/signer.p12")" "$bad_key_pw" > "$out/sign-p12-bad.json"
expect "serve sign PKCS#12 wrong password" "422 WrongKeyPassword" "$(sign_req "$sid" "$out/sign-p12-bad.json") $(reply_code)"
sign_body "$out/sign-old.json" "$rsa_key" "$sign/signer-rsa.pem" ',"version":99'
expect "serve sign version conflict" "409 VersionConflict" "$(sign_req "$sid" "$out/sign-old.json") $(reply_code)"
sign_body "$out/sign-ftp.json" "$rsa_key" "$sign/signer-rsa.pem" ',"tsa":"ftp://127.0.0.1/"'
expect "serve sign TSA URL" "400 BadTsaUrl" "$(sign_req "$sid" "$out/sign-ftp.json") $(reply_code)"
sign_body "$out/sign-tsa-http.json" "$rsa_key" "$sign/signer-rsa.pem" ',"tsa":"http://127.0.0.1:1/","tsa_user":"u","tsa_password":"'"$tsa_pw"'"'
expect "serve sign TSA login over http" "400 TsaNeedsHttps" "$(sign_req "$sid" "$out/sign-tsa-http.json") $(reply_code)"
sign_body "$out/sign-tsa.json" "$rsa_key" "$sign/signer-rsa.pem" ',"tsa":"https://127.0.0.1:1/","tsa_user":"u","tsa_password":"'"$tsa_pw"'"'
expect "serve sign TSA down" "502 TimeStampFailed" "$(sign_req "$sid" "$out/sign-tsa.json") $(reply_code)"
grep -q '"version":1,' <<< "$(curl -sf "$url/api/docs/$sid")" || fail "serve sign: a refused request changed the document"
# Sign the empty field, as the editor does.
sign_body "$out/sign-ok.json" "$rsa_key" "$sign/signer-rsa.pem" ',"field":"Approval","reason":"Smoke","location":"Here","ltv":true,"version":1'
expect "serve sign Approval" 200 "$(sign_req "$sid" "$out/sign-ok.json")"
reply=$(cat "$out/sign-reply.json")
grep -q '"signedField":"Approval"' <<< "$reply" || fail "serve sign: no signedField"
grep -q '"signatures":{"fields":1,"signed":1,"timestamps":0}' <<< "$reply" || fail "serve sign: counts not updated"
grep -q 'no revocation data could be fetched' <<< "$reply" || fail "serve sign --ltv: no note"
grep -q '"undoLabel":"Digital signature"' <<< "$reply" || fail "serve sign: not an undo step"
report=$(curl -sf "$url/api/docs/$sid/signatures")
grep -q '^{"version":2,"edited":true,"rewritten":false,' <<< "$report" || fail "serve sign: report state"
grep -q '"integrity":{"status":"ok"' <<< "$report" || fail "serve sign: integrity"
grep -q '"wholeFile":true' <<< "$report" || fail "serve sign: coverage"
grep -q '"reason":"Smoke","location":"Here"' <<< "$report" || fail "serve sign: reason and location"
sign_body "$out/sign-again.json" "$rsa_key" "$sign/signer-rsa.pem" ',"field":"Approval"'
expect "serve sign twice" "409 FieldAlreadySigned" "$(sign_req "$sid" "$out/sign-again.json") $(reply_code)"
# An edit is appended: the signature stays valid and lists it.
resp=$(curl -sf -H 'Content-Type: application/json' -d '{"op":"rotate","pages":[0],"angle":90}' "$url/api/docs/$sid/ops")
grep -q 'added as an incremental update' <<< "$resp" || fail "serve sign: edit not incremental"
report=$(curl -sf "$url/api/docs/$sid/signatures")
grep -q '"broken":false' <<< "$report" || fail "serve sign: the edit broke the signature"
grep -q '"laterUpdates":1,"laterChanges":\["1 page"\]' <<< "$report" || fail "serve sign: later changes"
curl -sf "$url/api/docs/$sid/pdf" -o "$out/served-signed.pdf"
expect "serve signed download" "1 signature field(s), 1 signed, 0 broken" \
	"$("$bin" signatures "$out/served-signed.pdf" --trust "$sign/ca.pem" | tr -d '\r' | tail -n 1)"
# Undo both: the file as opened.
for _ in 1 2; do curl -sf -X POST "$url/api/docs/$sid/undo" > /dev/null; done
curl -sf "$url/api/docs/$sid/pdf" -o "$out/served-unsigned.pdf"
expect "serve sign undo" "$(cksum < "$sign/unsigned.pdf")" "$(cksum < "$out/served-unsigned.pdf")"
# A new invisible signature, with an EC key and its intermediate.
lid=$(curl -sf --data-binary "@$letter" "$url/api/docs?name=letter.pdf" | json_str id)
sign_body "$out/sign-new.json" "$(testkey signer-ec.key)" "$sign/signer-ec.pem" ",\"chain\":\"$(b64 "$sign/intermediate.pem")\",\"page\":0"
expect "serve sign new field" 200 "$(sign_req "$lid" "$out/sign-new.json")"
grep -q '"signedField":"Signature1"' "$out/sign-reply.json" || fail "serve sign: new field name"
report=$(curl -sf "$url/api/docs/$lid/signatures")
grep -q '"chain":\["O=pdftools tests, CN=Grace Hopper","O=pdftools tests, CN=pdftools Test Intermediate"' <<< "$report" || fail "serve sign: chain: $report"
# A visible signature with an image, from a legacy PKCS#12 file and its
# password (the certificates come from the file); an encrypted PEM key.
printf '{"key":"%s","key_password":"%s","page":0,"rect":[300,100,480,160],"field":"Visible","image":"%s"}' \
	"$(b64 "$sign/signer-legacy.p12")" "$fixture_pw" "$(b64 "$fx/images/go/go_opaque.png")" > "$out/sign-visible.json"
expect "serve sign visible PKCS#12" 200 "$(sign_req "$lid" "$out/sign-visible.json")"
grep -q '"signedField":"Visible"' "$out/sign-reply.json" || fail "serve sign: visible field"
sign_body "$out/sign-enc-ok.json" "$(testkey encrypted-p384-aes256.key)" "$sign/signer-p384.pem" ',"key_password":"'"$fixture_pw"'","page":0'
expect "serve sign encrypted PEM" 200 "$(sign_req "$lid" "$out/sign-enc-ok.json")"
report=$(curl -sf "$url/api/docs/$lid/signatures")
expect "serve sign visible report" 3 "$(grep -o '"integrity":{"status":"ok"' <<< "$report" | wc -l | tr -d ' ')"
grep -q '"field":"Visible","page":0,"visible":true,"signed":true' <<< "$report" || fail "serve sign: visible field not visible"
# An edit a certification does not permit is made, with a warning.
cert_id=$(curl -sf --data-binary "@$sign/mdp-p2-fill.pdf" "$url/api/docs?name=certified.pdf" | json_str id)
resp=$(curl -sf -H 'Content-Type: application/json' -d '{"op":"rotate","pages":[0],"angle":90}' "$url/api/docs/$cert_id/ops")
grep -q "\"warnings\":\[\"This edit invalidates a signature: the certification 'Approval' allows only form filling and signing (page 1 rotated)" <<< "$resp" || fail "serve: no certification warning"
grep -q '"modifications":{"status":"failed"' <<< "$(curl -sf "$url/api/docs/$cert_id/signatures")" || fail "serve: certification not failed"
curl -sf -X POST "$url/api/docs/$cert_id/undo" > /dev/null
grep -q '"modifications":{"status":"ok"' <<< "$(curl -sf "$url/api/docs/$cert_id/signatures")" || fail "serve: undo did not restore the certification"
# A damaged signed file can only be rewritten: the edit warns, undo restores.
{ cat "$sign/pyhanko-rsa.pdf"; printf 'startxref\n999999999\n%%%%EOF\n'; } > "$out/damaged-signed.pdf"
did=$(curl -sf --data-binary "@$out/damaged-signed.pdf" "$url/api/docs?name=damaged.pdf" | json_str id)
resp=$(curl -sf -H 'Content-Type: application/json' -d '{"op":"rotate","pages":[0],"angle":90}' "$url/api/docs/$did/ops")
grep -q '"warnings":\["the document.s cross-reference data is damaged' <<< "$resp" || fail "serve sign: no rewrite warning"
grep -q '"rewritten":true' <<< "$(curl -sf "$url/api/docs/$did/signatures")" || fail "serve sign: rewritten not reported"
curl -sf -X POST "$url/api/docs/$did/undo" > /dev/null
# The file had to be repaired: its signature's coverage fails.
grep -q '"rewritten":false.*"broken":true' <<< "$(curl -sf "$url/api/docs/$did/signatures")" || fail "serve sign: undo did not restore"
# An encrypted signed file is reported as opened; checking it online
# needs its password again.
expect "serve password in the URL" 400 "$(status --data-binary "@$sign/pyhanko-encrypted.pdf" "$url/api/docs?name=enc.pdf&password=$bad_doc_pw")"
eid=$(curl -sf -H "X-PDF-Password: $fixture_pw" --data-binary "@$sign/pyhanko-encrypted.pdf" "$url/api/docs?name=enc.pdf" | json_str id)
grep -q '"decrypted":true,"needs_password":true' <<< "$(curl -sf "$url/api/docs/$eid/signatures")" || fail "serve sign: decrypted not reported"
expect "serve online on encrypted" 401 "$(status "$url/api/docs/$eid/signatures?online=1")"
expect "serve online, wrong password" 401 "$(status -H 'Content-Type: application/json' -d "$(printf '{"password":"%s"}' "$bad_doc_pw")" "$url/api/docs/$eid/signatures?online=1")"
online=$(curl -sf -H 'Content-Type: application/json' -d "$(printf '{"password":"%s"}' "$fixture_pw")" "$url/api/docs/$eid/signatures?online=1")
grep -q '"online":true,"note":"checked on the encrypted file as opened' <<< "$online" || fail "serve: encrypted file not checked online"
grep -q '"integrity":{"status":"ok"' <<< "$online" || fail "serve: encrypted file online integrity"
# Nothing of the keys or the passwords reaches the log.
for secret in 'PRIVATE KEY' 'LS0tLS1CRUdJTi' "$tsa_pw" "$bad_key_pw" "$bad_doc_pw" "$fixture_pw\"" "$(b64 "$rsa_key" | cut -c 40-80)" "$(b64 "$sign/signer-legacy.p12" | cut -c 40-80)"; do
	if grep -q -- "$secret" "$out/serve.log"; then fail "serve sign: '$secret' in the log"; fi
done
echo "ok   serve sign"

# Page content: list objects, retype a line, delete one, undo both.
cid=$(curl -sf --data-binary "@$content" "$url/api/docs?name=edit.pdf" | json_str id)
curl -sf "$url/api/docs/$cid/pdf" -o "$out/served-content0.pdf"
grep -q '"id":"l3","text":"Example Health Plan"' <<< "$(curl -sf "$url/api/docs/$cid/content?page=0")" || fail "serve content: title line not listed"
json='Content-Type: application/json'
curl -sf -H "$json" -d '{"op":"content_set_text","page":0,"id":"l3","text":"Retyped title"}' "$url/api/docs/$cid/ops" > /dev/null
curl -sf -H "$json" -d '{"op":"content_delete","page":0,"ids":["l5"]}' "$url/api/docs/$cid/ops" > /dev/null
expect "serve content_transform" 200 "$(status -H "$json" -d '{"op":"content_transform","page":0,"ids":["o0"],"matrix":[1,0,0,1,20,0]}' "$url/api/docs/$cid/ops")"
expect "serve content refusal" 422 "$(status -H "$json" -d '{"op":"content_set_text","page":0,"id":"l3","text":"\u65e5"}' "$url/api/docs/$cid/ops")"
curl -sf "$url/api/docs/$cid/pdf" -o "$out/served-content.pdf"
served_text=$("$bin" text "$out/served-content.pdf" --pages 1)
grep -q 'Retyped title' <<< "$served_text" || fail "serve content_set_text: text not changed"
if grep -q 'Order Form' <<< "$served_text"; then fail "serve content_delete: line kept"; fi
expect "serve content moved" "o0 group [60.0 712.0 140.0 768.0]" "$("$bin" content "$out/served-content.pdf" | head -1 | tr -d '\r')"
for _ in 1 2 3; do curl -sf -X POST "$url/api/docs/$cid/undo" > /dev/null; done
curl -sf "$url/api/docs/$cid/pdf" -o "$out/served-content-undone.pdf"
expect "serve content undo" "$(cksum < "$out/served-content0.pdf")" "$(cksum < "$out/served-content-undone.pdf")"
echo "ok   serve content"

# Requests for other host names (DNS rebinding) and from other sites (CSRF)
# are refused; the editor's own requests, which browsers mark as same-origin,
# pass.
same=(-H "Origin: $url" -H 'Sec-Fetch-Site: same-origin')
expect "serve foreign Host" 403 "$(status -H 'Host: rebind.example:80' "$url/api/docs")"
expect "serve cross-site read" 403 "$(status -H 'Sec-Fetch-Site: cross-site' "$url/api/docs")"
expect "serve foreign Origin" 403 "$(status -H 'Origin: http://evil.example' -H 'Content-Type: text/plain' -d x "$url/api/docs/$id/undo")"
expect "serve cross-site form" 403 "$(status -H 'Sec-Fetch-Site: cross-site' -d a=b "$url/api/blobs")"
expect "serve other local origin" 403 "$(status -H 'Origin: http://localhost:1' -X DELETE "$url/api/docs/$id")"
expect "serve same-origin open" 201 "$(status "${same[@]}" -H 'Content-Type: application/pdf' --data-binary "@$letter" "$url/api/docs?name=ui.pdf")"
expect "serve same-origin edit" 200 "$(status "${same[@]}" -H 'Content-Type: application/json' -d '{"op":"rotate","pages":[0]}' "$url/api/docs/$id/ops")"
# An op that reads the edited document itself (this used to deadlock it).
self_insert='{"op":"insert","doc":"'$id'","source_pages":[0]}'
expect "serve insert from itself" 200 "$(status -m 20 -H 'Content-Type: application/json' -d "$self_insert" "$url/api/docs/$id/ops")"
expect "serve same-origin close" 200 "$(status "${same[@]}" -X DELETE "$url/api/docs/$id")"
headers=$(curl -s -D - -o /dev/null -H 'Origin: http://evil.example' "$url/" | tr -d '\r')
grep -qi "^content-security-policy: default-src 'self'; script-src 'self';" <<< "$headers" || fail "serve: no Content-Security-Policy"
grep -qi '^x-frame-options: deny' <<< "$headers" || fail "serve: no X-Frame-Options"
if grep -qi '^access-control-' <<< "$headers"; then fail "serve: CORS header sent"; fi
echo "ok   serve headers"

# The editor's fill op updates the XFA form data too.
id=$(curl -sf --data-binary "@$hybrid" "$url/api/docs?name=hybrid.pdf" | json_str id)
[ -n "$id" ] || fail "serve: XFA upload returned no id"
curl -sf -H 'Content-Type: application/json' -d '{"op":"fill","values":{"form1[0].Page1[0].Name[0]":"Served Name"}}' "$url/api/docs/$id/ops" > /dev/null
curl -sf "$url/api/docs/$id/pdf" -o "$out/served_xfa.pdf"
grep -q '<Name>Served Name</Name>' <<< "$("$bin" xfa export "$out/served_xfa.pdf")" || fail "serve fill: XFA data not updated"
echo "ok   serve fill (XFA)"

# ... and runs its scripts, with their notes in the response.
id=$(curl -sf --data-binary "@$scripted_hybrid" "$url/api/docs?name=scripted.pdf" | json_str id)
[ -n "$id" ] || fail "serve: scripted upload returned no id"
resp=$(curl -sf -H 'Content-Type: application/json' -d '{"op":"fill","values":{"form1[0].Page1[0].Qty1[0]":"4","form1[0].Page1[0].Price1[0]":"2.5"}}' "$url/api/docs/$id/ops")
grep -q 'scripts set' <<< "$resp" || fail "serve fill: no script notes"
curl -sf "$url/api/docs/$id/pdf" -o "$out/served_scripted.pdf"
grep -q '<Total>10</Total>' <<< "$("$bin" xfa export "$out/served_scripted.pdf")" || fail "serve fill: XFA scripts not run"
echo "ok   serve fill (XFA scripts)"

# The editor lists an XFA form's fields and buttons, and clicks them.
id=$(curl -sf --data-binary "@$events" "$url/api/docs?name=events.pdf" | json_str id)
[ -n "$id" ] || fail "serve: events upload returned no id"
grep -q '"name":"form1\[0\].AddRow\[0\]","kind":"button"' <<< "$(curl -sf "$url/api/docs/$id")" || fail "serve: XFA buttons not listed"
resp=$(curl -sf -H "$json" -d '{"op":"xfa_click","name":"form1.AddRow"}' "$url/api/docs/$id/ops")
grep -q 'scripts added 1 and removed 0 subform instance' <<< "$resp" || fail "serve xfa_click: no row added"
grep -q '"name":"form1\[0\].Items\[0\].Item\[1\].Qty\[0\]"' <<< "$resp" || fail "serve xfa_click: the new row is not listed"
resp=$(curl -sf -H "$json" -d '{"op":"fill","values":{"form1.Customer.Name":"zed"}}' "$url/api/docs/$id/ops")
grep -q '"value":"Hello, ZED!"' <<< "$resp" || fail "serve fill: XFA events not run"
expect "serve xfa_click (unknown field)" 422 "$(status -H "$json" -d '{"op":"xfa_click","name":"form1.Nope"}' "$url/api/docs/$id/ops")"

# Form events, requests from scripts, data import and export, docClose.
id=$(curl -sf --data-binary "@$actions" "$url/api/docs?name=actions.pdf" | json_str id)
[ -n "$id" ] || fail "serve: actions upload returned no id"
curl -sf -H "$json" -d '{"op":"xfa_event","event":"prePrint"}' "$url/api/docs/$id/ops" > /dev/null || fail "serve xfa_event failed"
grep -q '<Printed>printing</Printed>' <<< "$(curl -sf "$url/api/docs/$id/xfa")" || fail "serve xfa_event: prePrint not run"
resp=$(curl -sf -H "$json" -d '{"op":"xfa_click","name":"form1.Import"}' "$url/api/docs/$id/ops")
grep -q '"requests":\[{"kind":"import_data"' <<< "$resp" || fail "serve xfa_click: importData not requested"
printf '<form1><Name>Imported</Name></form1>' > "$out/import.xml"
blob=$(curl -sf --data-binary "@$out/import.xml" "$url/api/blobs?name=import.xml" | json_str id)
curl -sf -H "$json" -d "{\"op\":\"xfa_import\",\"blob\":\"$blob\"}" "$url/api/docs/$id/ops" > /dev/null || fail "serve xfa_import failed"
grep -q '<Name>Imported</Name>' <<< "$(curl -sf "$url/api/docs/$id/xfa?xdp=1")" || fail "serve xfa_import: data not imported"
grep -qi '^cache-control: no-store' <<< "$(curl -sf -D - -o /dev/null "$url/api/docs/$id/xfa")" || fail "serve xfa export: the form's data may be cached"
grep -q 'message: Goodbye' <<< "$(curl -sf -X DELETE "$url/api/docs/$id")" || fail "serve close: docClose not run"
echo "ok   serve XFA form events, import and export"

# Images an uploaded XFA form names by file are listed as missing; an
# upload stands in for one. URLs and absolute paths are never read.
fills=$fx/xfa/layout-fills.pdf
id=$(curl -sf --data-binary "@$fills" "$url/api/docs?name=fills.pdf" | json_str id)
[ -n "$id" ] || fail "serve: fills upload returned no id"
grep -q '"missing_images":\["layout-fills-image.png","http://example.org/never-fetched.png"\]' <<< "$(curl -sf "$url/api/docs/$id")" || fail "serve: missing images not listed"
resp=$(curl -sf --data-binary "@$fx/xfa/layout-fills-image.png" "$url/api/docs/$id/images?name=layout-fills-image.png")
grep -q '"missing_images":\["http://example.org/never-fetched.png"\]' <<< "$resp" || fail "serve images: upload not used"
expect "serve images (URL)" 400 "$(status --data-binary "@$fx/xfa/layout-fills-image.png" "$url/api/docs/$id/images?name=http://example.org/never-fetched.png")"
expect "serve images (outside)" 400 "$(status --data-binary "@$fx/xfa/layout-fills-image.png" "$url/api/docs/$id/images?name=../x.png")"
expect "serve images (not an image)" 422 "$(status --data-binary "@$book" "$url/api/docs/$id/images?name=layout-fills-image.png")"
curl -sf "$url/api/docs/$id/render?page=0&dpi=72" -o "$out/served-fills.png"
"$bin" render "$fills" -o "$out/fills.png"
expect "serve images drawn" "$(cksum < "$out/fills.png")" "$(cksum < "$out/served-fills.png")"
# The copy for PDF.js's XFA layer (the editor's live view) has the images
# put in, those of image fields' data too, once they can be read: PDF.js
# fetches nothing, and draws image fields' images only when embedded.
views=$fx/xfa/view-images.pdf
id=$(curl -sf --data-binary "@$views" "$url/api/docs?name=views.pdf" | json_str id)
info=$(curl -sf "$url/api/docs/$id")
grep -q '"missing_images":\["layout-fills-image.png"\]' <<< "$info" || fail "serve images: data images not listed as missing"
grep -q '"view_images":true' <<< "$info" || fail "serve images: no view copy asked for"
curl -sf "$url/api/docs/$id/pdf?xfa_view=1" -o "$out/view_images0.pdf"
curl -sf --data-binary "@$fx/xfa/layout-fills-image.png" "$url/api/docs/$id/images?name=layout-fills-image.png" > /dev/null
curl -sf "$url/api/docs/$id/pdf?xfa_view=1" -o "$out/view_images.pdf"
expect "serve images: view copy names no files" 0 "$("$bin" xfa export "$out/view_images.pdf" --xdp | grep -c 'href=' || true)"
curl -sf "$url/api/docs/$id/pdf" -o "$out/served_views.pdf"
expect "serve images: the PDF unchanged" "$(cksum < "$views")" "$(cksum < "$out/served_views.pdf")"
if command -v node > /dev/null; then
	drawn=$(node scripts/xfahtml.mjs "$out/view_images.pdf" 2> /dev/null | tr -d '\r') && status_drawn=0 || status_drawn=$?
	if [ "$status_drawn" = 2 ]; then
		echo "skip serve images: drawn by PDF.js (${drawn#skip })"
	else
		expect "serve images: drawn by PDF.js" "Logo Photo Shot Inline Default" "$(sed -n 's/^image //p' <<< "$drawn" | paste -sd' ' -)"
		drawn=$(node scripts/xfahtml.mjs "$out/view_images0.pdf" 2> /dev/null | tr -d '\r') || fail "serve images: PDF.js fails on the copy without the file"
		expect "serve images: drawn by PDF.js without the file" "Inline Default" "$(sed -n 's/^image //p' <<< "$drawn" | paste -sd' ' -)"
	fi
else
	echo "skip serve images: drawn by PDF.js (node is not installed)"
fi
echo "ok   serve XFA images"

# The Form panel's fields follow presence and access as the scripts left them.
id=$(curl -sf --data-binary "@$state" "$url/api/docs?name=state.pdf" | json_str id)
[ -n "$id" ] || fail "serve: state upload returned no id"
curl -sf -H "$json" -d '{"op":"xfa_click","name":"form1.Change"}' "$url/api/docs/$id/ops" > /dev/null || fail "serve xfa_click (state) failed"
info=$(curl -sf "$url/api/docs/$id")
grep -q '"name":"form1\[0\].Extra\[0\]"[^}]*"hidden":true' <<< "$info" || fail "serve info: hidden field not hidden"
grep -q '"name":"form1\[0\].Locked\[0\]"[^}]*"read_only":true' <<< "$info" || fail "serve info: read-only field not read-only"
grep -q '"label":"Full name"' <<< "$info" || fail "serve info: caption not changed"
curl -sf "$url/api/docs/$id/pdf?print=1" -o "$out/state-print.pdf" || fail "serve pdf?print=1 failed"
grep -q 'Full name' <<< "$("$bin" text "$out/state-print.pdf")" || fail "serve pdf?print=1: XFA pages not drawn"
curl -sf -X DELETE "$url/api/docs/$id" > /dev/null
echo "ok   serve XFA form state"

# The editor runs the scripts a viewer runs when the form opens, once.
id=$(curl -sf --data-binary "@$out/state1.pdf" "$url/api/docs?name=state1.pdf" | json_str id)
[ -n "$id" ] || fail "serve: state1 upload returned no id"
resp=$(curl -sf -H "$json" -d '{"op":"xfa_open"}' "$url/api/docs/$id/ops")
grep -q '"value":"hidden, readOnly, 3 choices, kept in the form state"' <<< "$resp" || fail "serve xfa_open: open scripts not run"
grep -q '"version":2' <<< "$resp" || fail "serve xfa_open: no revision"
grep -q '"version":2' <<< "$(curl -sf -H "$json" -d '{"op":"xfa_open"}' "$url/api/docs/$id/ops")" || fail "serve xfa_open: ran twice"
curl -sf -X DELETE "$url/api/docs/$id" > /dev/null
echo "ok   serve xfa_open"
# The editor's fill op runs AcroForm JavaScript: a rejected value, then a
# value that is calculated on, and the same without scripts.
id=$(curl -sf --data-binary "@$invoice" "$url/api/docs?name=invoice.pdf" | json_str id)
[ -n "$id" ] || fail "serve: invoice upload returned no id"
resp=$(curl -sf -H 'Content-Type: application/json' -d '{"op":"fill","values":{"qty1":"lots"}}' "$url/api/docs/$id/ops")
grep -q "qty1: 'lots' was rejected by its keystroke script" <<< "$resp" || fail "serve fill: AcroForm rejection not in notes"
resp=$(curl -sf -H 'Content-Type: application/json' -d '{"op":"fill","values":{"qty1":"4","price1":"2.5"}}' "$url/api/docs/$id/ops")
grep -q 'scripts set' <<< "$resp" || fail "serve fill: no AcroForm script notes"
curl -sf "$url/api/docs/$id/pdf" -o "$out/served_invoice.pdf"
grep -q 'FieldValue: 11.6$' <<< "$("$bin" fields "$out/served_invoice.pdf" | tr -d '\r')" || fail "serve fill: AcroForm total not calculated"
curl -sf -H 'Content-Type: application/json' -d '{"op":"fill","values":{"qty2":"1"},"scripts":false}' "$url/api/docs/$id/ops" > /dev/null
curl -sf "$url/api/docs/$id/pdf" -o "$out/served_invoice2.pdf"
grep -q 'FieldValue: 11.6$' <<< "$("$bin" fields "$out/served_invoice2.pdf" | tr -d '\r')" || fail "serve fill: scripts ran with scripts false"
echo "ok   serve fill (AcroForm scripts)"

# Form events in the editor: the document's scripts once a session, a
# keystroke refused, a button's action, a question asked then answered,
# a timer, saving, and a fill that asks.
id=$(curl -sf --data-binary "@$acro_events" "$url/api/docs?name=events.pdf" | json_str id)
[ -n "$id" ] || fail "serve: events upload returned no id"
event() { curl -sf -H "$json" -d "$1" "$url/api/docs/$id/events"; }
event_fields() { curl -sf "$url/api/docs/$id/pdf" -o "$out/served_events.pdf" && "$bin" fields "$out/served_events.pdf" | tr -d '\r'; }
grep -q '"dialogs":\[{"kind":"alert","message":"This form runs its scripts in the editor.","title":"Welcome"' <<< "$(event '{"event":"Open"}')" || fail "serve events: no welcome alert on open"
if grep -q 'Welcome' <<< "$(event '{"event":"Open"}')"; then fail "serve events: the document scripts ran twice"; fi
grep -q '"event":{"rc":false,"value":"12","selStart":2,"selEnd":2}' <<< "$(event '{"event":"Keystroke","field":"qty","value":"12","change":"a","selStart":2,"selEnd":2}')" || fail "serve events: keystroke not refused"
grep -q '"event":{"rc":true,"value":"123"' <<< "$(event '{"event":"Keystroke","field":"qty","value":"12","change":"3","selStart":2,"selEnd":2}')" || fail "serve events: keystroke refused"
# What format scripts show: the editor shows it in fields out of focus.
grep -qF "\"display\":{\"price\":\"\$2.50\"}" <<< "$(curl -sf -H "$json" -d '{"op":"fill","values":{"qty":"3","price":"2.50"}}' "$url/api/docs/$id/ops")" || fail "serve fill: no formatted text"
resp=$(event '{"event":"MouseUp","field":"calc","page":0,"index":4}')
grep -q '"changed":true' <<< "$resp" || fail "serve events: button changed nothing"
grep -qF "\"display\":{\"price\":\"\$2.50\",\"total\":\"\$7.50\"}" <<< "$resp" || fail "serve events: no formatted text of a calculated field"
grep -q '^FieldValue: 7.5$' <<< "$(event_fields)" || fail "serve events: Calculate did not set the total"
grep -q '"ask":{"kind":"response","message":"What is your name?","title":"Hello","default":"World"' <<< "$(event '{"event":"MouseUp","field":"hello"}')" || fail "serve events: no question"
grep -q '"ask":{"kind":"alert","message":"Put Ada into the Name field?"' <<< "$(event '{"event":"MouseUp","field":"hello","answers":["Ada"]}')" || fail "serve events: no second question"
event '{"event":"MouseUp","field":"hello","answers":["Ada",4]}' > /dev/null
grep -q '^FieldValue: Ada$' <<< "$(event_fields)" || fail "serve events: the answers were not used"
grep -q '"timers":\[{"id":1,"ms":1000,"repeat":true}\]' <<< "$(event '{"event":"MouseUp","field":"clock"}')" || fail "serve events: no timer"
event '{"event":"Timer","timer":1}' > /dev/null
grep -q '^FieldValue: tick 1$' <<< "$(event_fields)" || fail "serve events: the timer did not run"
event '{"event":"WillSave"}' > /dev/null
grep -q '^FieldValue: Saved on ' <<< "$(event_fields)" || fail "serve events: WillSave did not run"
grep -q '"message":"Saved as events.pdf (/events.pdf)."' <<< "$(event '{"event":"DidSave"}')" || fail "serve events: DidSave alert"
# Printing (More > Print in the editor): the WillPrint and DidPrint scripts.
grep -q '"formScripts":{"open":true,"actions":\["WS","DS","WP","DP"\]}' <<< "$(curl -sf "$url/api/docs/$id")" || fail "serve events: no print actions in the info"
event '{"event":"WillPrint"}' > /dev/null
grep -q '^FieldValue: Print 1 started$' <<< "$(event_fields)" || fail "serve events: WillPrint did not run"
event '{"event":"DidPrint"}' > /dev/null
grep -q '^FieldValue: Printed 1 time(s)$' <<< "$(event_fields)" || fail "serve events: DidPrint did not run"
# Combo and list boxes: keystrokes typed, and items picked from the list
# (their export value is event.changeEx); the commit validates and formats.
grep -q '"event":{"rc":false' <<< "$(event '{"event":"Keystroke","field":"size","value":"Sm","change":"1","selStart":2,"selEnd":2}')" || fail "serve events: a digit typed into the combo box was taken"
resp=$(event '{"event":"Keystroke","field":"color","value":"","change":"Green","changeEx":"G","selStart":0,"selEnd":0}')
grep -q '"event":{"rc":false' <<< "$resp" || fail "serve events: the list box took Green"
grep -q '"message":"Green is sold out."' <<< "$resp" || fail "serve events: no alert for Green"
event '{"event":"Keystroke","field":"color","value":"","change":"Blue","changeEx":"B","selStart":0,"selEnd":0}' > /dev/null
grep -q '^FieldValue: Colour picked: Blue (B)$' <<< "$(event_fields)" || fail "serve events: the item picked was not seen with its export value"
resp=$(curl -sf -H "$json" -d '{"op":"fill","values":{"size":"Huge"}}' "$url/api/docs/$id/ops")
grep -q "size: 'Huge' was rejected by its validate script" <<< "$resp" || fail "serve fill: the combo box's validate script did not run"
grep -qF '"size":"Size: Medium"' <<< "$(curl -sf -H "$json" -d '{"op":"fill","values":{"size":"Medium"}}' "$url/api/docs/$id/ops")" || fail "serve fill: the combo box's format script did not run"
# A list box that takes several items: the selection is an array, in the
# events (texts and export values) and in the fill (/V an array, /I).
resp=$(event '{"event":"Keystroke","field":"toppings","value":["Cheese"],"change":["Cheese","Olives","Peppers","Anchovies"],"changeEx":["ch","ol","pe","an"]}')
grep -q '"event":{"rc":false' <<< "$resp" || fail "serve events: the list box took four items"
grep -q '"message":"Three toppings at most."' <<< "$resp" || fail "serve events: no alert for four items"
event '{"event":"Keystroke","field":"toppings","value":["Cheese"],"change":["Cheese","Olives"],"changeEx":["ch","ol"]}' > /dev/null
grep -q '^FieldValue: Toppings: Cheese,Olives$' <<< "$(event_fields)" || fail "serve events: the items selected were not seen as an array"
resp=$(curl -sf -H "$json" -d '{"op":"fill","values":{"toppings":["ch","an"]}}' "$url/api/docs/$id/ops")
grep -q "toppings: 'ch,an' was rejected by its validate script" <<< "$resp" || fail "serve fill: the list box's validate script did not see the array"
resp=$(curl -sf -H "$json" -d '{"op":"fill","values":{"toppings":["ch","ol"]}}' "$url/api/docs/$id/ops")
grep -q '"name":"toppings","kind":"list","flags":2097152,"value":"ch","values":\["ch","ol"\]' <<< "$resp" || fail "serve fill: the list box's items were not set"
[ "$(event_fields | grep -A3 '^FieldName: toppings$' | grep -cE '^FieldValue: (ch|ol)$')" = 2 ] || fail "serve fill: /V of the list box is not the array"
expect "serve events: an object as the change" 400 "$(status -H "$json" -d '{"event":"Keystroke","field":"toppings","change":{"a":1}}' "$url/api/docs/$id/events")"
expect "serve events: unknown field" 404 "$(status -H "$json" -d '{"event":"Focus","field":"nope"}' "$url/api/docs/$id/events")"
expect "serve events: unknown event" 400 "$(status -H "$json" -d '{"event":"Nope"}' "$url/api/docs/$id/events")"
resp=$(curl -sf -H "$json" -d '{"ops":[{"op":"fill","values":{"email":"bob"}}],"interactive":true}' "$url/api/docs/$id/ops")
grep -q '"ask":{"kind":"alert","message":"'"'"'bob'"'"' has no @. Keep it?"' <<< "$resp" || fail "serve fill: no question"
resp=$(curl -sf -H "$json" -d '{"ops":[{"op":"fill","values":{"email":"bob"}}],"interactive":true,"answers":[3]}' "$url/api/docs/$id/ops")
grep -q "email: 'bob' was rejected by its validate script" <<< "$resp" || fail "serve fill: the answer No was not used"
# A hybrid form's widget action runs only for events its XFA field has no
# script for: Name's focus is its XFA enter script's, Other's its own.
hid=$(curl -sf --data-binary "@$hybrid_actions" "$url/api/docs?name=hybrid-actions.pdf" | json_str id)
[ -n "$hid" ] || fail "serve: hybrid-actions upload returned no id"
curl -sf -H "$json" -d '{"event":"Focus","field":"form1[0].Page1[0].Name[0]"}' "$url/api/docs/$hid/events" > /dev/null || fail "serve events: hybrid focus failed"
curl -sf "$url/api/docs/$hid/pdf" -o "$out/hybrid_focus1.pdf"
if grep -q 'acro focus' <<< "$("$bin" fields "$out/hybrid_focus1.pdf" | tr -d '\r')"; then fail "serve events: a widget action ran for an XFA enter script"; fi
curl -sf -H "$json" -d '{"event":"Focus","field":"form1[0].Page1[0].Other[0]"}' "$url/api/docs/$hid/events" > /dev/null || fail "serve events: hybrid focus failed"
curl -sf "$url/api/docs/$hid/pdf" -o "$out/hybrid_focus2.pdf"
grep -q '^FieldValue: acro focus Other$' <<< "$("$bin" fields "$out/hybrid_focus2.pdf" | tr -d '\r')" || fail "serve events: a hybrid widget's own action did not run"
echo "ok   serve hybrid widget actions"
# Undo takes the scripts' variables and timers back with the document.
id=$(curl -sf --data-binary "@$acro_events" "$url/api/docs?name=events.pdf" | json_str id)
event '{"event":"Open"}' > /dev/null
event '{"event":"MouseUp","field":"count"}' > /dev/null
curl -sf -H "$json" -d '{"op":"fill","values":{"name":"Ann"}}' "$url/api/docs/$id/ops" > /dev/null
event '{"event":"MouseUp","field":"count"}' > /dev/null
grep -q '^FieldValue: clicked 2 time(s)$' <<< "$(event_fields)" || fail "serve events: the counter did not count"
curl -sf -X POST "$url/api/docs/$id/undo" > /dev/null
grep -q '^FieldValue: clicked 1 time(s)$' <<< "$(event_fields)" || fail "serve undo: the counter's field was not undone"
event '{"event":"MouseUp","field":"count"}' > /dev/null
grep -q '^FieldValue: clicked 2 time(s)$' <<< "$(event_fields)" || fail "serve undo: the scripts' variable was not taken back"
grep -q '"timers":\[{"id":1,"ms":1000,"repeat":true}\]' <<< "$(event '{"event":"MouseUp","field":"clock"}')" || fail "serve events: no timer"
grep -q '"script":{"dialogs":\[\],"timers":\[\],"cleared":\[1\]}' <<< "$(curl -sf -X POST "$url/api/docs/$id/undo")" || fail "serve undo: the timer set since was not cleared"
grep -q '"script":{"dialogs":\[\],"timers":\[{"id":1,"ms":1000,"repeat":true}\],"cleared":\[\]}' <<< "$(curl -sf -X POST "$url/api/docs/$id/redo")" || fail "serve redo: the timer was not set again"
# ... and their functions: one defined again is the first again.
curl -sf -H "$json" -d '{"op":"fill","values":{"name":"Bob"}}' "$url/api/docs/$id/ops" > /dev/null
event '{"event":"MouseUp","field":"shout"}' > /dev/null
grep -q '^FieldValue: CLICKED 2 TIMES$' <<< "$(event_fields)" || fail "serve events: the function was not defined again"
curl -sf -X POST "$url/api/docs/$id/undo" > /dev/null
event '{"event":"MouseUp","field":"count"}' > /dev/null
grep -q '^FieldValue: clicked 3 time(s)$' <<< "$(event_fields)" || fail "serve undo: the function defined again was not put back"
# A first event that is not Open: the document's scripts run before it, and
# the answers are the event's.
id=$(curl -sf --data-binary "@$acro_events" "$url/api/docs?name=events.pdf" | json_str id)
resp=$(event '{"event":"MouseUp","field":"hello","answers":["Ada",4]}')
grep -q '"dialogs":\[{"kind":"alert","message":"This form runs its scripts in the editor.","title":"Welcome"' <<< "$resp" || fail "serve events: no welcome alert before the first event"
grep -q '^FieldValue: Ada$' <<< "$(event_fields)" || fail "serve events: the answers of a first event were not used"
printf '{"price": "1234.5"}' > "$out/price.json"
"$bin" fill "$acro_events" "$out/price.json" -o "$out/events_price.pdf" 2> /dev/null
id=$(curl -sf --data-binary "@$out/events_price.pdf" "$url/api/docs?name=price.pdf" | json_str id)
grep -qF "\"display\":{\"price\":\"\$1,234.50\"}" <<< "$(event '{"event":"Open"}')" || fail "serve events: Open did not format the fields"
echo "ok   serve form events"

# Scripts that say a megabyte of text over and over, or give a value of
# hundreds of megabytes: each run stays small and quick (a note, a script
# error), and the server goes on. The form: one field, f, with the
# document script $1 and the calculate script $2.
js_form() {
	printf '%%PDF-1.7\n1 0 obj << /Type /Catalog /Pages 2 0 R /AcroForm << /Fields [4 0 R] /DA (/Helv 0 Tf 0 g) >> /Names << /JavaScript << /Names [(init) << /S /JavaScript /JS (%s) >>] >> >> >> endobj\n2 0 obj << /Type /Pages /Kids [3 0 R] /Count 1 >> endobj\n3 0 obj << /Type /Page /Parent 2 0 R /MediaBox [0 0 300 300] /Annots [4 0 R] >> endobj\n4 0 obj << /Type /Annot /Subtype /Widget /FT /Tx /T (f) /Rect [10 10 200 30] /P 3 0 R /DA (/Helv 10 Tf 0 g) /AA << /C << /S /JavaScript /JS (%s) >> >> >> endobj\ntrailer << /Root 1 0 R >>\n%%%%EOF\n' "$1" "$2" > "$3"
}
js_form "var s = 'x'.repeat((1 << 20) - 100); for (var i = 0; i < 600; i++) { app.alert(s); this.submitForm(s); }" \
	"var s = 'y'.repeat((1 << 20) - 100), a = []; for (var i = 0; i < 100; i++) a.push(s); event.value = a;" "$out/limits.pdf"
printf '{"f": "1"}' > "$out/limits.json"
"$bin" fill "$out/limits.pdf" "$out/limits.json" -o "$out/limits_out.pdf" 2> "$out/limits.err"
grep -q "a value's text grew too long" "$out/limits.err" || fail "fill: a value of hundreds of megabytes not refused"
expect "fill: one note for an alert said over and over" 1 "$(grep -c 'message: xxxx' "$out/limits.err")"
id=$(curl -sf --data-binary "@$out/limits.pdf" "$url/api/docs?name=limits.pdf" | json_str id)
[ -n "$id" ] || fail "serve: limits upload returned no id"
expect "serve events: alerts of a megabyte over and over" 200 "$(status -m 60 -H "$json" -d '{"event":"Open"}' "$url/api/docs/$id/events")"
expect "serve fill: a value of hundreds of megabytes" 200 "$(status -m 60 -H "$json" -d '{"op":"fill","values":{"f":"2"},"scripts":true}' "$url/api/docs/$id/ops")"
grep -q '"pdftools"' <<< "$(curl -sf "$url/api/version")" || fail "serve: down after scripts that flood"
echo "ok   serve scripts within their limits"

# A change the form's scripts make to a signed document is an incremental
# update: the signature stays valid for what it signed.
"$bin" sign "$acro_events" --rect '300 20 150 40' --page 1 --cert "$sign/signer-ec.pem" --key "$(testkey signer-ec.key)" -o "$out/events-signed.pdf"
id=$(curl -sf --data-binary "@$out/events-signed.pdf" "$url/api/docs?name=events-signed.pdf" | json_str id)
[ -n "$id" ] || fail "serve: signed events upload returned no id"
event '{"event":"Open"}' > /dev/null
grep -q '"changed":true' <<< "$(event '{"event":"MouseUp","field":"hello","answers":["Ada",4]}')" || fail "serve events: the signed form did not change"
grep -q '^FieldValue: Ada$' <<< "$(event_fields)" || fail "serve events: the answers were not used on the signed form"
expect "serve form events on a signed document" "1 signature field(s), 1 signed, 0 broken" "$("$bin" signatures "$out/served_events.pdf" --trust "$sign/ca.pem" | tr -d '\r' | tail -n 1)"

# The editor's signature report logic, when node is there.
if command -v node > /dev/null; then
	node --test tests/js/sigreport.test.mjs > "$out/node-tests.txt" 2>&1 || { cat "$out/node-tests.txt"; fail "node tests"; }
	echo "ok   node tests ($(tr -d '\r' < "$out/node-tests.txt" | sed -n 's/^[^ ]* pass \([0-9][0-9]*\)$/\1/p') passed)"
fi

# XFA template fragments of an uploaded document: listed as missing, then
# uploaded for the session.
id=$(curl -sf --data-binary "@$fragments" "$url/api/docs?name=fragments.pdf" | json_str id)
grep -q '"missing_fragments":\["fragments/lib.xdp","fragments/missing.xdp"\]' <<< "$(curl -sf "$url/api/docs/$id")" || fail "serve fragments: not listed as missing"
expect "serve fragments: URL refused" 400 "$(status --data-binary "@$fx/xfa/fragments/lib.xdp" "$url/api/docs/$id/fragments?name=http://example.com/lib.xdp")"
expect "serve fragments: not a template" 422 "$(status --data-binary 'not a template' "$url/api/docs/$id/fragments?name=fragments/lib.xdp")"
curl -sf --data-binary "@$fx/xfa/fragments/lib.xdp" "$url/api/docs/$id/fragments?name=fragments/lib.xdp" > /dev/null
resp=$(curl -sf --data-binary "@$fx/xfa/fragments/parts/contact.xdp" "$url/api/docs/$id/fragments?name=parts/contact.xdp")
grep -q '"missing_fragments":\["fragments/missing.xdp"\]' <<< "$resp" || fail "serve fragments: still listed as missing"
grep -q '"name":"form1\[0\].Home\[0\].Contact\[0\].Phone\[0\]"' <<< "$(curl -sf "$url/api/docs/$id")" || fail "serve fragments: no fragment field"
curl -sf "$url/api/docs/$id/pdf" -o "$out/served_fragments.pdf"
expect "serve fragments: the PDF unchanged" "$(wc -c < "$fragments")" "$(wc -c < "$out/served_fragments.pdf")"
# The copy for PDF.js's XFA layer: the fragments' parts put in, and no
# references to files left (PDF.js fails on those).
curl -sf "$url/api/docs/$id/pdf?xfa_view=1" -o "$out/view_fragments.pdf"
expect "serve fragments: view copy has no references" 0 "$("$bin" xfa export "$out/view_fragments.pdf" --xdp | grep -c usehref || true)"
expect "serve fragments: view copy needs no files" "$fragment_fields" "$("$bin" fields "$out/view_fragments.pdf" 2> /dev/null | field_names)"
if command -v node > /dev/null; then
	drawn=$(node scripts/xfahtml.mjs "$out/view_fragments.pdf" 2>&1 | tr -d '\r') && status_drawn=0 || status_drawn=$?
	if [ "$status_drawn" = 2 ]; then
		echo "skip serve fragments: drawn by PDF.js (${drawn#skip })"
	else
		fields=$(sed -n 's/^field //p' <<< "$drawn" | paste -sd' ' -)
		[ "$fields" = "Name Street City Phone Email Note" ] || printf 'xfahtml.mjs (exit %s):\n%s\n' "$status_drawn" "$drawn" >&2
		expect "serve fragments: drawn by PDF.js" "Name Street City Phone Email Note" "$fields"
	fi
else
	echo "skip serve fragments: drawn by PDF.js (node is not installed)"
fi
# Without the fragment files: the fields whose prototypes are missing get
# a size in the view copy, so PDF.js still draws the form.
id=$(curl -sf --data-binary "@$fragments" "$url/api/docs?name=fragments.pdf" | json_str id)
curl -sf "$url/api/docs/$id/pdf?xfa_view=1" -o "$out/view_lacking.pdf"
expect "serve fragments: view copy without the files has no references" 0 "$("$bin" xfa export "$out/view_lacking.pdf" --xdp | grep -c usehref || true)"
if command -v node > /dev/null; then
	drawn=$(node scripts/xfahtml.mjs "$out/view_lacking.pdf" 2>&1 | tr -d '\r') && status_drawn=0 || status_drawn=$?
	if [ "$status_drawn" = 2 ]; then
		echo "skip serve fragments: drawn by PDF.js without the files (${drawn#skip })"
	else
		fields=$(sed -n 's/^field //p' <<< "$drawn" | paste -sd' ' -)
		[ "$fields" = "Name Note" ] || printf 'xfahtml.mjs (exit %s):\n%s\n' "$status_drawn" "$drawn" >&2
		expect "serve fragments: drawn by PDF.js without the files" "Name Note" "$fields"
	fi
fi
echo "ok   serve XFA fragments"
# The memory of all documents' scripts (--script-memory, MB): past it, the
# scripts of the document used least recently are unloaded, and loaded
# again with their variables when it needs them; its reply says so.
: > "$out/serve2.log"
"$bin" serve --port 0 --quiet --script-memory 1 > "$out/serve2.log" 2>&1 &
server2=$!
trap 'kill $server $server2 2>/dev/null || true' EXIT
url2=
for _ in $(seq 1 100); do
	url2=$(sed -n 's|.*running at \(http://[^ ]*\)/$|\1|p' "$out/serve2.log")
	[ -n "$url2" ] && curl -sf "$url2/api/version" > /dev/null && break
	sleep 0.1
done
[ -n "$url2" ] || fail "serve --script-memory: did not start"
up2() { curl -sf --data-binary "@$acro_events" "$url2/api/docs?name=$1" | json_str id; }
event2() { curl -sf -H "$json" -d "$2" "$url2/api/docs/$1/events"; }
a=$(up2 a.pdf)
b=$(up2 b.pdf)
event2 "$a" '{"event":"Open"}' > /dev/null
event2 "$a" '{"event":"MouseUp","field":"count"}' > /dev/null
event2 "$b" '{"event":"Open"}' > /dev/null
resp=$(event2 "$a" '{"event":"MouseUp","field":"count"}')
grep -q "unloaded to save memory" <<< "$resp" || fail "serve --script-memory: no note of the scripts loaded again"
curl -sf "$url2/api/docs/$a/pdf" -o "$out/served_a.pdf"
grep -q '^FieldValue: clicked 2 time(s)$' <<< "$("$bin" fields "$out/served_a.pdf" | tr -d '\r')" || fail "serve --script-memory: the variables were not kept"
if grep -q "unloaded to save memory" <<< "$(event2 "$a" '{"event":"MouseUp","field":"count"}')"; then fail "serve --script-memory: unloaded while in use"; fi
# The states undo keeps count too: the oldest are dropped first (here when
# the other document's scripts are loaded again), and undo says so.
curl -sf -H "$json" -d '{"op":"fill","values":{"name":"Ann"}}' "$url2/api/docs/$a/ops" > /dev/null
event2 "$a" '{"event":"MouseUp","field":"count"}' > /dev/null
event2 "$b" '{"event":"MouseUp","field":"count"}' > /dev/null
grep -q "dropped to keep their memory within --script-memory" <<< "$(curl -sf -X POST "$url2/api/docs/$a/undo")" || fail "serve --script-memory: undo did not say the state was dropped"
kill "$server2" 2>/dev/null || true
wait "$server2" 2>/dev/null || true
echo "ok   serve --script-memory"

echo "all smoke tests passed"
