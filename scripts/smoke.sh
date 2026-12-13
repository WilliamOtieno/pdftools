#!/usr/bin/env bash
# End-to-end checks of a built binary: native commands, pdftk, pdfjam and
# convert command lines, and the web server. Runs on Linux, macOS and
# Windows (Git Bash).
#
#   scripts/smoke.sh [path/to/pdftools]
set -euo pipefail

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
invoice=$fx/acroform/invoice.pdf
formats=$fx/acroform/formats.pdf
calc_order=$fx/acroform/order.pdf
events=$fx/acroform/events.pdf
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
cp "$events" "$out/forms dir/My Form.pdf"
printf '{"email": "bob"}' > "$out/events.json"
"$bin" fill "$out/forms dir/My Form.pdf" "$out/events.json" -o "$out/events_yes.pdf" 2> "$out/events_yes.err"
grep -q "Keep it? (answered Yes)" "$out/events_yes.err" || fail "fill: alert not answered Yes"
events_fields=$("$bin" fields "$out/events_yes.pdf" | tr -d '\r')
grep -q '^FieldValue: bob$' <<< "$events_fields" || fail "fill: value kept with Yes not set"
grep -q '^FieldValue: My Form.pdf$' <<< "$events_fields" || fail "fill: documentFileName is not the file's name"
"$bin" fill "$events" "$out/events.json" --answers '["No"]' -o "$out/events_no.pdf" 2> "$out/events_no.err"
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
PDFTOOLS_SMOKE_PW=secret "$bin" sign "$sign/unsigned.pdf" --key "$sign/signer-ec.p12" --key-password-env PDFTOOLS_SMOKE_PW -o "$out/p12.pdf"
expect "sign PKCS#12" 1 "$("$bin" signatures "$out/p12.pdf" --trust "$sign/ca.pem" | tr -d '\r' | grep -c "^  Trust: *ok - chain to trusted root 'pdftools Test CA'")"
printf 'secret\n' > "$out/key-pw.txt"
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

# Web server, on a free port that it picks and prints.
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
grep -q '^{"version":1,"edited":false,"rewritten":false,"decrypted":false,"needs_password":false,"online":false,"signatures":\[' <<< "$sigjson" || fail "serve: signatures state"
grep -q '"ltv":{"dss":false,"vri":false}' <<< "$sigjson" || fail "serve: signatures LTV"
# Online: the test certificates name no OCSP responder or CRL, so nothing is fetched.
sigjson=$(curl -sf "$url/api/docs/$id/signatures?online=1")
grep -q '"online":true' <<< "$sigjson" || fail "serve: signatures online"
grep -q '"message":"not checked (no revocation data in the document or from the CAs)"' <<< "$sigjson" || fail "serve: signatures online revocation"
echo "ok   serve signatures"

# Signing in the editor. Keys and certificates go as base64 in JSON.
b64() { base64 < "$1" | tr -d '\r\n'; }
sign_body() { # file key cert [more JSON members]
	printf '{"key":"%s","cert":"%s"%s}' "$(b64 "$2")" "$(b64 "$3")" "${4:-}" > "$1"
}
sign_req() { # id body-file; the reply goes to $out/sign-reply.json
	curl -s -o "$out/sign-reply.json" -w '%{http_code}' -H 'Content-Type: application/json' --data-binary "@$2" "$url/api/docs/$1/sign"
}
reply_code() { sed -n 's/.*"code":"\([^"]*\)".*/\1/p' "$out/sign-reply.json"; }
rsa_key=$(testkey signer-rsa.key)
sid=$(curl -sf --data-binary "@$sign/unsigned.pdf" "$url/api/docs?name=unsigned.pdf" | sed -n 's/.*"id":"\([^"]*\)".*/\1/p')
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
printf '{"key":"%s","key_password":"wrong-key-pw"}' "$(b64 "$sign/signer.p12")" > "$out/sign-p12-bad.json"
expect "serve sign PKCS#12 wrong password" "422 WrongKeyPassword" "$(sign_req "$sid" "$out/sign-p12-bad.json") $(reply_code)"
sign_body "$out/sign-old.json" "$rsa_key" "$sign/signer-rsa.pem" ',"version":99'
expect "serve sign version conflict" "409 VersionConflict" "$(sign_req "$sid" "$out/sign-old.json") $(reply_code)"
sign_body "$out/sign-ftp.json" "$rsa_key" "$sign/signer-rsa.pem" ',"tsa":"ftp://127.0.0.1/"'
expect "serve sign TSA URL" "422 BadTsaUrl" "$(sign_req "$sid" "$out/sign-ftp.json") $(reply_code)"
sign_body "$out/sign-tsa.json" "$rsa_key" "$sign/signer-rsa.pem" ',"tsa":"http://127.0.0.1:1/","tsa_user":"u","tsa_password":"tsa-secret-pw"'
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
lid=$(curl -sf --data-binary "@$letter" "$url/api/docs?name=letter.pdf" | sed -n 's/.*"id":"\([^"]*\)".*/\1/p')
sign_body "$out/sign-new.json" "$(testkey signer-ec.key)" "$sign/signer-ec.pem" ",\"chain\":\"$(b64 "$sign/intermediate.pem")\",\"page\":0"
expect "serve sign new field" 200 "$(sign_req "$lid" "$out/sign-new.json")"
grep -q '"signedField":"Signature1"' "$out/sign-reply.json" || fail "serve sign: new field name"
report=$(curl -sf "$url/api/docs/$lid/signatures")
grep -q '"chain":\["O=pdftools tests, CN=Grace Hopper","O=pdftools tests, CN=pdftools Test Intermediate"' <<< "$report" || fail "serve sign: chain: $report"
# A visible signature with an image, from a legacy PKCS#12 file and its
# password (the certificates come from the file); an encrypted PEM key.
printf '{"key":"%s","key_password":"secret","page":0,"rect":[300,100,480,160],"field":"Visible","image":"%s"}' \
	"$(b64 "$sign/signer-legacy.p12")" "$(b64 "$fx/images/go/go_opaque.png")" > "$out/sign-visible.json"
expect "serve sign visible PKCS#12" 200 "$(sign_req "$lid" "$out/sign-visible.json")"
grep -q '"signedField":"Visible"' "$out/sign-reply.json" || fail "serve sign: visible field"
sign_body "$out/sign-enc-ok.json" "$(testkey encrypted-p384-aes256.key)" "$sign/signer-p384.pem" ',"key_password":"secret","page":0'
expect "serve sign encrypted PEM" 200 "$(sign_req "$lid" "$out/sign-enc-ok.json")"
report=$(curl -sf "$url/api/docs/$lid/signatures")
expect "serve sign visible report" 3 "$(grep -o '"integrity":{"status":"ok"' <<< "$report" | wc -l | tr -d ' ')"
grep -q '"field":"Visible","page":0,"visible":true,"signed":true' <<< "$report" || fail "serve sign: visible field not visible"
# An edit a certification does not permit is made, with a warning.
cert_id=$(curl -sf --data-binary "@$sign/mdp-p2-fill.pdf" "$url/api/docs?name=certified.pdf" | sed -n 's/.*"id":"\([^"]*\)".*/\1/p')
resp=$(curl -sf -H 'Content-Type: application/json' -d '{"op":"rotate","pages":[0],"angle":90}' "$url/api/docs/$cert_id/ops")
grep -q "\"warnings\":\[\"This edit invalidates a signature: the certification 'Approval' allows only form filling and signing (page 1 rotated)" <<< "$resp" || fail "serve: no certification warning"
grep -q '"modifications":{"status":"failed"' <<< "$(curl -sf "$url/api/docs/$cert_id/signatures")" || fail "serve: certification not failed"
curl -sf -X POST "$url/api/docs/$cert_id/undo" > /dev/null
grep -q '"modifications":{"status":"ok"' <<< "$(curl -sf "$url/api/docs/$cert_id/signatures")" || fail "serve: undo did not restore the certification"
# A damaged signed file can only be rewritten: the edit warns, undo restores.
{ cat "$sign/pyhanko-rsa.pdf"; printf 'startxref\n999999999\n%%%%EOF\n'; } > "$out/damaged-signed.pdf"
did=$(curl -sf --data-binary "@$out/damaged-signed.pdf" "$url/api/docs?name=damaged.pdf" | sed -n 's/.*"id":"\([^"]*\)".*/\1/p')
resp=$(curl -sf -H 'Content-Type: application/json' -d '{"op":"rotate","pages":[0],"angle":90}' "$url/api/docs/$did/ops")
grep -q '"warnings":\["the document.s cross-reference data is damaged' <<< "$resp" || fail "serve sign: no rewrite warning"
grep -q '"rewritten":true' <<< "$(curl -sf "$url/api/docs/$did/signatures")" || fail "serve sign: rewritten not reported"
curl -sf -X POST "$url/api/docs/$did/undo" > /dev/null
grep -q '"rewritten":false.*"broken":false' <<< "$(curl -sf "$url/api/docs/$did/signatures")" || fail "serve sign: undo did not restore"
# An encrypted signed file is reported as opened; checking it online
# needs its password again.
eid=$(curl -sf --data-binary "@$sign/pyhanko-encrypted.pdf" "$url/api/docs?name=enc.pdf&password=secret" | sed -n 's/.*"id":"\([^"]*\)".*/\1/p')
grep -q '"decrypted":true,"needs_password":true' <<< "$(curl -sf "$url/api/docs/$eid/signatures")" || fail "serve sign: decrypted not reported"
expect "serve online on encrypted" 422 "$(status "$url/api/docs/$eid/signatures?online=1")"
expect "serve online, wrong password" 422 "$(status -H 'Content-Type: application/json' -d '{"password":"wrong-doc-pw"}' "$url/api/docs/$eid/signatures?online=1")"
online=$(curl -sf -H 'Content-Type: application/json' -d '{"password":"secret"}' "$url/api/docs/$eid/signatures?online=1")
grep -q '"online":true,"note":"checked on the encrypted file as opened' <<< "$online" || fail "serve: encrypted file not checked online"
grep -q '"integrity":{"status":"ok"' <<< "$online" || fail "serve: encrypted file online integrity"
# Nothing of the keys or the passwords reaches the log.
for secret in 'PRIVATE KEY' 'LS0tLS1CRUdJTi' 'tsa-secret-pw' 'wrong-key-pw' 'wrong-doc-pw' 'secret"' "$(b64 "$rsa_key" | cut -c 40-80)" "$(b64 "$sign/signer-legacy.p12" | cut -c 40-80)"; do
	if grep -q -- "$secret" "$out/serve.log"; then fail "serve sign: '$secret' in the log"; fi
done
echo "ok   serve sign"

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

# The editor's fill op runs AcroForm JavaScript: a rejected value, then a
# value that is calculated on, and the same without scripts.
id=$(curl -sf --data-binary "@$invoice" "$url/api/docs?name=invoice.pdf" | sed -n 's/.*"id":"\([^"]*\)".*/\1/p')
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
id=$(curl -sf --data-binary "@$events" "$url/api/docs?name=events.pdf" | sed -n 's/.*"id":"\([^"]*\)".*/\1/p')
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
expect "serve events: unknown field" 404 "$(status -H "$json" -d '{"event":"Focus","field":"nope"}' "$url/api/docs/$id/events")"
expect "serve events: unknown event" 400 "$(status -H "$json" -d '{"event":"Nope"}' "$url/api/docs/$id/events")"
resp=$(curl -sf -H "$json" -d '{"ops":[{"op":"fill","values":{"email":"bob"}}],"interactive":true}' "$url/api/docs/$id/ops")
grep -q '"ask":{"kind":"alert","message":"'"'"'bob'"'"' has no @. Keep it?"' <<< "$resp" || fail "serve fill: no question"
resp=$(curl -sf -H "$json" -d '{"ops":[{"op":"fill","values":{"email":"bob"}}],"interactive":true,"answers":[3]}' "$url/api/docs/$id/ops")
grep -q "email: 'bob' was rejected by its validate script" <<< "$resp" || fail "serve fill: the answer No was not used"
printf '{"price": "1234.5"}' > "$out/price.json"
"$bin" fill "$events" "$out/price.json" -o "$out/events_price.pdf" 2> /dev/null
id=$(curl -sf --data-binary "@$out/events_price.pdf" "$url/api/docs?name=price.pdf" | sed -n 's/.*"id":"\([^"]*\)".*/\1/p')
grep -qF "\"display\":{\"price\":\"\$1,234.50\"}" <<< "$(event '{"event":"Open"}')" || fail "serve events: Open did not format the fields"
echo "ok   serve form events"

# A change the form's scripts make to a signed document is an incremental
# update: the signature stays valid for what it signed.
"$bin" sign "$events" --rect '300 20 150 40' --page 1 --cert "$sign/signer-ec.pem" --key "$(testkey signer-ec.key)" -o "$out/events-signed.pdf"
id=$(curl -sf --data-binary "@$out/events-signed.pdf" "$url/api/docs?name=events-signed.pdf" | sed -n 's/.*"id":"\([^"]*\)".*/\1/p')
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

echo "all smoke tests passed"
