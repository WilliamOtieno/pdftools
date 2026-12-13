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
actions=$fx/xfa/actions.pdf
state=$fx/xfa/state.pdf
prototypes=$fx/xfa/prototypes.pdf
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
"$bin" fill "$out/state1.pdf" "$out/actions.json" -o "$out/state2.pdf" 2> /dev/null
expect "fill (form state restored)" "<Seen>hidden, readOnly, 3 choices, kept in the form state</Seen>" "$("$bin" xfa export "$out/state2.pdf" | grep -o '<Seen>[^<]*</Seen>')"

# Prototypes (use, usehref) and data in XML attributes.
expect "fields (XFA prototypes)" "form1[0].Name[0] form1[0].Email[0] form1[0].Home[0].Street[0] form1[0].Home[0].City[0] form1[0].Work[0].Street[0] form1[0].Work[0].City[0] form1[0].Total[0] form1[0].Customer[0].Id[0] form1[0].Customer[0].Level[0]" "$("$bin" fields "$prototypes" | tr -d '\r' | sed -n 's/^FieldName: //p' | tr '\n' ' ' | sed 's/ $//')"
printf '{"form1.Customer.Id": "C-7"}' > "$out/prototypes.json"
"$bin" fill "$prototypes" "$out/prototypes.json" -o "$out/prototypes.pdf" 2> /dev/null
expect "fill (data attributes)" '<Customer id="C-7" Level="gold"/>' "$("$bin" xfa export "$out/prototypes.pdf" | grep -o '<Customer [^>]*>')"

# XFA-only forms are laid out from their template: render and flatten
# draw the form's pages instead of its "Please wait..." page.
"$bin" render "$fx/xfa/layout-flow.pdf" --dpi 20 -o "$out/xfa_render_%d.png" 2> /dev/null
expect "render (XFA-only pages)" 3 "$(find "$out" -name 'xfa_render_*.png' | wc -l | tr -d ' ')"
"$bin" -density 20 "${dynamic}[0]" "$out/xfa_convert.png" 2> /dev/null
expect "convert (XFA-only)" 89504e470d0a1a0a "$(od -An -tx1 -N8 "$out/xfa_convert.png" | tr -d ' \r\n')"
expect "xfa layout" 3 "$("$bin" xfa layout "$fx/xfa/layout-flow.pdf" | grep -c '"pageArea"')"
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

# Web server
port=$((20000 + RANDOM % 20000))
"$bin" serve --port "$port" --quiet > "$out/serve.log" 2>&1 &
server=$!
trap 'kill $server 2>/dev/null || true' EXIT
url="http://127.0.0.1:$port"
status() { curl -s -o /dev/null -w '%{http_code}' "$@"; }
for _ in $(seq 1 100); do
	curl -sf "$url/api/version" > /dev/null && break
	sleep 0.1
done
grep -q '"pdftools"' <<< "$(curl -sf "$url/api/version")" || fail "serve: /api/version"
for path in / /docs; do
	code=$(curl -s -o /dev/null -w '%{http_code}' "$url$path")
	expect "serve GET $path" 200 "$code"
done
id=$(curl -sf --data-binary "@$book" "$url/api/docs?name=book.pdf" | sed -n 's/.*"id":"\([^"]*\)".*/\1/p')
[ -n "$id" ] || fail "serve: upload returned no id"
curl -sf -H 'Content-Type: application/json' -d '{"op":"delete","pages":[0,1]}' "$url/api/docs/$id/ops" > /dev/null
curl -sf "$url/api/docs/$id/pdf" -o "$out/served.pdf"
expect "serve edit" 8 "$(pages "$out/served.pdf")"
curl -sf "$url/api/docs/$id/render?page=0&dpi=50" -o "$out/served.png"
expect "serve render" 89504e470d0a1a0a "$(od -An -tx1 -N8 "$out/served.png" | tr -d ' \r\n')"
id=$(curl -sf --data-binary "@$sign/pyhanko-rsa.pdf" "$url/api/docs?name=signed.pdf" | sed -n 's/.*"id":"\([^"]*\)".*/\1/p')
sigjson=$(curl -sf "$url/api/docs/$id/signatures")
grep -q '"integrity":{"status":"ok"' <<< "$sigjson" || fail "serve: signatures"
grep -q '"revocation":{"status":"unknown","message":"not checked (no revocation data; use --online)"' <<< "$sigjson" || fail "serve: signatures revocation"
echo "ok   serve signatures"

# Page content: list objects, retype a line, delete one, undo both.
cid=$(curl -sf --data-binary "@$content" "$url/api/docs?name=edit.pdf" | sed -n 's/.*"id":"\([^"]*\)".*/\1/p')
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
id=$(curl -sf --data-binary "@$hybrid" "$url/api/docs?name=hybrid.pdf" | sed -n 's/.*"id":"\([^"]*\)".*/\1/p')
[ -n "$id" ] || fail "serve: XFA upload returned no id"
curl -sf -H 'Content-Type: application/json' -d '{"op":"fill","values":{"form1[0].Page1[0].Name[0]":"Served Name"}}' "$url/api/docs/$id/ops" > /dev/null
curl -sf "$url/api/docs/$id/pdf" -o "$out/served_xfa.pdf"
grep -q '<Name>Served Name</Name>' <<< "$("$bin" xfa export "$out/served_xfa.pdf")" || fail "serve fill: XFA data not updated"
echo "ok   serve fill (XFA)"

# ... and runs its scripts, with their notes in the response.
id=$(curl -sf --data-binary "@$scripted_hybrid" "$url/api/docs?name=scripted.pdf" | sed -n 's/.*"id":"\([^"]*\)".*/\1/p')
[ -n "$id" ] || fail "serve: scripted upload returned no id"
resp=$(curl -sf -H 'Content-Type: application/json' -d '{"op":"fill","values":{"form1[0].Page1[0].Qty1[0]":"4","form1[0].Page1[0].Price1[0]":"2.5"}}' "$url/api/docs/$id/ops")
grep -q 'scripts set' <<< "$resp" || fail "serve fill: no script notes"
curl -sf "$url/api/docs/$id/pdf" -o "$out/served_scripted.pdf"
grep -q '<Total>10</Total>' <<< "$("$bin" xfa export "$out/served_scripted.pdf")" || fail "serve fill: XFA scripts not run"
echo "ok   serve fill (XFA scripts)"

# The editor lists an XFA form's fields and buttons, and clicks them.
id=$(curl -sf --data-binary "@$events" "$url/api/docs?name=events.pdf" | sed -n 's/.*"id":"\([^"]*\)".*/\1/p')
[ -n "$id" ] || fail "serve: events upload returned no id"
grep -q '"name":"form1\[0\].AddRow\[0\]","kind":"button"' <<< "$(curl -sf "$url/api/docs/$id")" || fail "serve: XFA buttons not listed"
resp=$(curl -sf -H "$json" -d '{"op":"xfa_click","name":"form1.AddRow"}' "$url/api/docs/$id/ops")
grep -q 'scripts added 1 and removed 0 subform instance' <<< "$resp" || fail "serve xfa_click: no row added"
grep -q '"name":"form1\[0\].Items\[0\].Item\[1\].Qty\[0\]"' <<< "$resp" || fail "serve xfa_click: the new row is not listed"
resp=$(curl -sf -H "$json" -d '{"op":"fill","values":{"form1.Customer.Name":"zed"}}' "$url/api/docs/$id/ops")
grep -q '"value":"Hello, ZED!"' <<< "$resp" || fail "serve fill: XFA events not run"
expect "serve xfa_click (unknown field)" 422 "$(status -H "$json" -d '{"op":"xfa_click","name":"form1.Nope"}' "$url/api/docs/$id/ops")"

# Form events, requests from scripts, data import and export, docClose.
id=$(curl -sf --data-binary "@$actions" "$url/api/docs?name=actions.pdf" | sed -n 's/.*"id":"\([^"]*\)".*/\1/p')
[ -n "$id" ] || fail "serve: actions upload returned no id"
curl -sf -H "$json" -d '{"op":"xfa_event","event":"prePrint"}' "$url/api/docs/$id/ops" > /dev/null || fail "serve xfa_event failed"
grep -q '<Printed>printing</Printed>' <<< "$(curl -sf "$url/api/docs/$id/xfa")" || fail "serve xfa_event: prePrint not run"
resp=$(curl -sf -H "$json" -d '{"op":"xfa_click","name":"form1.Import"}' "$url/api/docs/$id/ops")
grep -q '"requests":\[{"kind":"import_data"' <<< "$resp" || fail "serve xfa_click: importData not requested"
printf '<form1><Name>Imported</Name></form1>' > "$out/import.xml"
blob=$(curl -sf --data-binary "@$out/import.xml" "$url/api/blobs?name=import.xml" | sed -n 's/.*"id":"\([^"]*\)".*/\1/p')
curl -sf -H "$json" -d "{\"op\":\"xfa_import\",\"blob\":\"$blob\"}" "$url/api/docs/$id/ops" > /dev/null || fail "serve xfa_import failed"
grep -q '<Name>Imported</Name>' <<< "$(curl -sf "$url/api/docs/$id/xfa?xdp=1")" || fail "serve xfa_import: data not imported"
grep -q 'message: Goodbye' <<< "$(curl -sf -X DELETE "$url/api/docs/$id")" || fail "serve close: docClose not run"
echo "ok   serve XFA form events, import and export"

# Images an uploaded XFA form names by file are listed as missing; an
# upload stands in for one. URLs and absolute paths are never read.
fills=$fx/xfa/layout-fills.pdf
id=$(curl -sf --data-binary "@$fills" "$url/api/docs?name=fills.pdf" | sed -n 's/.*"id":"\([^"]*\)".*/\1/p')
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
echo "ok   serve XFA images"

# The Form panel's fields follow presence and access as the scripts left them.
id=$(curl -sf --data-binary "@$state" "$url/api/docs?name=state.pdf" | sed -n 's/.*"id":"\([^"]*\)".*/\1/p')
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

echo "all smoke tests passed"
