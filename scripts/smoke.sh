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
sign=$fx/sign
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

# Signatures (made by pyHanko); a changed byte breaks one.
"$bin" signatures "$sign/pyhanko-two.pdf" --trust "$sign/ca.pem" | tr -d '\r' > "$out/sigs.txt"
expect signatures "2 signature field(s), 2 signed, 0 broken" "$(tail -n 1 "$out/sigs.txt")"
expect "signatures trust" 2 "$(grep -c '^  Trust: *ok' "$out/sigs.txt")"
cp "$sign/pyhanko-rsa.pdf" "$out/tampered.pdf"
printf 'X' | dd of="$out/tampered.pdf" bs=1 seek=300 conv=notrunc 2> /dev/null
if "$bin" signatures "$out/tampered.pdf" > "$out/tampered.txt" 2>&1; then fail "signatures: tampered file passed"; fi
grep -q '^  Integrity: *failed' <<< "$(tr -d '\r' < "$out/tampered.txt")" || fail "signatures: tampering not reported"
echo "ok   signatures tampered"

# Without --field the only empty field (Approval) is signed; --page makes a new one.
"$bin" sign "$sign/unsigned.pdf" --cert "$sign/signer-ec.pem" --chain "$sign/intermediate.pem" \
	--key "$sign/signer-ec.key" --reason Smoke -o "$out/signed1.pdf"
"$bin" sign "$out/signed1.pdf" --rect '300 50 200 60' --page 1 --cert "$sign/signer-rsa.pem" \
	--key "$sign/signer-rsa.key" --name 'Smoke Test' -o "$out/signed2.pdf"
"$bin" signatures "$out/signed2.pdf" --trust "$sign/ca.pem" | tr -d '\r' > "$out/signed.txt"
expect sign "2 signature field(s), 2 signed, 0 broken" "$(tail -n 1 "$out/signed.txt")"
expect "sign integrity" 2 "$(grep -c '^  Integrity: *ok' "$out/signed.txt")"
expect "sign earlier signature" 1 "$(grep -c '^  Coverage: *warning.*1 incremental update' "$out/signed.txt")"
expect "sign the empty field" "Signature field: Approval (page 1)" "$(head -n 1 "$out/signed.txt")"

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

# convert command lines
"$bin" - -alpha off pdf:- < "$fx/images/go/go_rgba.png" > "$out/sig.pdf"
expect "convert stdin" 1 "$(pages "$out/sig.pdf")"

"$bin" "$fx/images/jpeg/gs_rgb.jpg" "$out/photo.pdf"
expect "convert image" 1 "$(pages "$out/photo.pdf")"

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
id=$(curl -sf --data-binary "@$sign/pyhanko-rsa.pdf" "$url/api/docs?name=signed.pdf" | sed -n 's/.*"id":"\([^"]*\)".*/\1/p')
grep -q '"integrity":{"status":"ok"' <<< "$(curl -sf "$url/api/docs/$id/signatures")" || fail "serve: signatures"
echo "ok   serve signatures"

# Requests for other host names (DNS rebinding) and from other sites (CSRF)
# are refused; the editor's own requests, which browsers mark as same-origin,
# pass.
status() { curl -s -o /dev/null -w '%{http_code}' "$@"; }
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

echo "all smoke tests passed"
