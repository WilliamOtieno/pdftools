#!/usr/bin/env bash
# Compares pdftools with pdftk-java: report output must be identical, and
# documents produced by both must render to identical pixels (Ghostscript).
# Needs pdftk and gs on PATH, and openssl and python3 for the signature
# checks.
#
#   scripts/compat.sh [path/to/pdftools]
set -euo pipefail

bin=${1:-zig-out/bin/pdftools}
fx=tests/fixtures
out=zig-out/compat
rm -rf "$out"
mkdir -p "$out/ours" "$out/ref"
failures=0

fail() { echo "FAIL $*"; failures=$((failures + 1)); }
# All pages as one PPM stream. Ghostscript writes to stdout so it never opens
# an output file itself (Ubuntu's build refuses some output paths).
render() { gs -q -dNOPAUSE -dBATCH -dSAFER -sstdout=%stderr -sDEVICE=ppmraw -r50 -sOutputFile=- "$1" > "$2"; }
page_count() { pdftk "$1" dump_data 2> /dev/null | sed -n 's/^NumberOfPages: //p'; }

# Run the same pdftk arguments through both tools (OUT is replaced by the
# output path) and compare the rendered pages.
same_render() {
	local name=$1
	shift
	local args_ours=() args_ref=()
	for a in "$@"; do
		args_ours+=("${a//OUT/$out/ours/$name.pdf}")
		args_ref+=("${a//OUT/$out/ref/$name.pdf}")
	done
	"$bin" "${args_ours[@]}"
	pdftk "${args_ref[@]}"
	local n_ours n_ref
	n_ours=$(page_count "$out/ours/$name.pdf")
	n_ref=$(page_count "$out/ref/$name.pdf")
	if [ "$n_ours" != "$n_ref" ]; then
		fail "$name: $n_ours pages, pdftk $n_ref"
		return
	fi
	render "$out/ours/$name.pdf" "$out/ours/$name.ppm"
	render "$out/ref/$name.pdf" "$out/ref/$name.ppm"
	if [ ! -s "$out/ref/$name.ppm" ]; then
		fail "$name: Ghostscript rendered nothing"
		return
	fi
	if ! cmp -s "$out/ref/$name.ppm" "$out/ours/$name.ppm"; then
		fail "$name: rendered pages differ"
		return
	fi
	echo "ok   $name ($n_ref pages)"
}

pdfs=("$fx/forms/form.pdf" "$fx/server/book10.pdf" "$fx/server/letter.pdf" "$fx/crypt/plain.pdf"
	"$fx/xfa/hybrid.pdf" "$fx/xfa/dynamic.pdf"
	"$fx/sign/unsigned.pdf" "$fx/sign/pyhanko-two.pdf")

for f in "${pdfs[@]}"; do
	for op in dump_data dump_data_utf8 dump_data_fields dump_data_fields_utf8 dump_data_annots; do
		if diff <("$bin" "$f" "$op") <(pdftk "$f" "$op") > /dev/null; then
			echo "ok   $op $(basename "$f")"
		else
			fail "$op $(basename "$f")"
		fi
	done
done

book=$fx/server/book10.pdf
letter=$fx/server/letter.pdf
form=$fx/forms/form.pdf

"$bin" - -alpha off pdf:- < "$fx/images/go/go_rgba.png" > "$out/sig.pdf"
"$bin" --paper letterpaper --scale 0.3 --offset '1cm -8cm' "$out/sig.pdf" --outfile "$out/scaled.pdf" 2> /dev/null

same_render cat "$book" cat 3-1 8-end output OUT
same_render rotate "$book" cat 1east 2south 3-4left output OUT
same_render handles A="$book" B="$letter" cat B1 A2 B1west output OUT
same_render shuffle A="$book" shuffle A1-3 A8-10 output OUT
same_render background "$letter" background "$out/scaled.pdf" output OUT
same_render stamp "$book" stamp "$out/scaled.pdf" output OUT
same_render multistamp "$book" multistamp "$letter" output OUT

"$bin" "$form" generate_fdf output "$out/form.fdf"
LC_ALL=C sed 's|/V ()|/V (Grace\\rHopper)|' "$out/form.fdf" > "$out/fill.fdf"
same_render fill "$form" fill_form "$out/fill.fdf" output OUT
same_render fill_flatten "$form" fill_form "$out/fill.fdf" output OUT flatten

# A hybrid XFA form: pdftools also writes the XFA form data (which pdftk
# leaves stale); the AcroForm side must still match.
hybrid=$fx/xfa/hybrid.pdf
"$bin" "$hybrid" generate_fdf output "$out/hybrid.fdf"
LC_ALL=C sed -e 's|/V ()|/V (Ada Lovelace)|' -e 's|/V /Off|/V /1|' "$out/hybrid.fdf" > "$out/fill_xfa.fdf"
same_render fill_xfa "$hybrid" fill_form "$out/fill_xfa.fdf" output OUT
same_render fill_xfa_flatten "$hybrid" fill_form "$out/fill_xfa.fdf" output OUT flatten
same_render fill_xfa_drop "$hybrid" fill_form "$out/fill_xfa.fdf" output OUT drop_xfa

# pdftk must open what we encrypt.
for method in encrypt_40bit encrypt_128bit encrypt_aes128 encrypt_aes256; do
	"$bin" "$book" output "$out/$method.pdf" "$method" owner_pw own user_pw usr
	if [ "$method" = encrypt_aes256 ]; then
		# pdftk-java cannot open AES-256 files; check with Ghostscript instead.
		n=$(gs -q -dNODISPLAY -dNOSAFER -sPDFPassword=usr -c "($out/$method.pdf) (r) file runpdfbegin pdfpagecount = quit" 2> /dev/null || true)
	else
		n=$(pdftk "$out/$method.pdf" input_pw usr dump_data | sed -n 's/^NumberOfPages: //p')
	fi
	if [ "$n" = 10 ]; then echo "ok   $method"; else fail "$method: page count '$n'"; fi
done

# Signed files: pdftk reads them as before, Ghostscript renders them, and
# openssl verifies each CMS signature over its byte ranges.
sign=$fx/sign
# Fixture keys are stored as "TESTING KEY" PEM blocks (tests/fixtures/sign/make.sh).
testkey() { sed 's/TESTING KEY-----/PRIVATE KEY-----/' "$sign/$1" > "$out/$1" && echo "$out/$1"; }
"$bin" sign "$sign/unsigned.pdf" --field Approval --cert "$sign/signer-rsa.pem" --chain "$sign/ca.pem" \
	--key "$(testkey signer-rsa.key)" --reason Compatibility -o "$out/signed1.pdf"
"$bin" sign "$out/signed1.pdf" --field Visible --rect '300 50 200 60' --cert "$sign/signer-ec.pem" \
	--chain "$sign/intermediate.pem" --chain "$sign/ca.pem" --key "$(testkey signer-ec.key)" -o "$out/signed.pdf"
for op in dump_data dump_data_fields dump_data_annots; do
	if diff <("$bin" "$out/signed.pdf" "$op") <(pdftk "$out/signed.pdf" "$op") > /dev/null; then
		echo "ok   $op signed.pdf"
	else
		fail "$op signed.pdf"
	fi
done
render "$out/signed.pdf" "$out/signed.ppm"
if [ -s "$out/signed.ppm" ]; then echo "ok   gs renders signed.pdf"; else fail "gs: signed.pdf rendered nothing"; fi
for i in 0 1; do
	python3 - "$out/signed.pdf" "$i" "$out/sig$i" << 'PY'
import re
import sys

data = open(sys.argv[1], "rb").read()
found = re.findall(rb"/ByteRange\s*\[\s*(\d+)\s+(\d+)\s+(\d+)\s+(\d+)", data)
a, b, c, d = (int(x) for x in found[int(sys.argv[2])])
open(sys.argv[3] + ".bin", "wb").write(data[a:a + b] + data[c:c + d])
open(sys.argv[3] + ".p7s", "wb").write(bytes.fromhex(data[a + b + 1:c - 1].decode()))
PY
	if openssl cms -verify -binary -inform DER -in "$out/sig$i.p7s" -content "$out/sig$i.bin" \
		-CAfile "$sign/ca.pem" -purpose any -out /dev/null 2> "$out/sig$i.log"; then
		echo "ok   openssl verifies signature $((i + 1))"
	else
		fail "openssl cms -verify, signature $((i + 1)): $(cat "$out/sig$i.log")"
	fi
done

if [ "$failures" -gt 0 ]; then
	echo "$failures compatibility failures"
	exit 1
fi
echo "all compatibility checks passed"
