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

expect fields 14 "$("$bin" fields "$form" | grep -c '^FieldName:')"

printf '{"name": "Ada Lovelace", "agree": true}' > "$out/data.json"
"$bin" fill "$form" "$out/data.json" -o "$out/filled.pdf" --flatten
grep -q 'Ada Lovelace' <<< "$("$bin" text "$out/filled.pdf")" || fail "fill: value not in flattened text"
expect "fill --flatten" 0 "$("$bin" fields "$out/filled.pdf" | grep -c '^FieldName:' || true)"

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

echo "all smoke tests passed"
